#!/usr/bin/env bash
# fm-silence-check.sh - session-independent dead-man check for Firstmate homes.
#
# Usage: fm-silence-check.sh [--dry-run] <home>...
#
# Run by a timer outside any agent session (docs/silence-alert.md owns the
# opt-in and the timer example). For each listed home that opted in with
# config/silence-alert, it reads that home's supervision need and watcher beat
# through bin/fm-supervision-lib.sh and the age of its oldest unacknowledged
# wake (the oldest row of state/.wake-queue, wherever it sits). A home is silent while it needs
# supervision and either its watcher beat or its oldest unacknowledged wake is
# at least FM_SILENCE_WINDOW_SECONDS (900) old. A home that does not need
# supervision is never silent. A home with no watcher beat at all is dated from
# the first run that found none (state/.silence-alert-seen).
#
# An opted-in secondmate on its parent's machine is also checked for an
# escalation stuck in a silent parent: on its parent channel
# (bin/fm-parent-channel-lib.sh), past the parent's read position and at least
# the window old, a decision that the shared fold (bin/fm-classify-lib.sh) holds
# open, or a failed: line no later resolution with its key closed, which opens
# no decision and is pushed as an event of its own, while the parent is silent
# by the same conditions. That files no
# hold, whose only way out is the same parent; it is pushed once per stall, and
# not at all when
# the parent's own alert or another listed home already reported that stall.
# state/.silence-alert-parent records a push a channel took, with the parent's
# read position; it counts only for a silence that began before it was written
# and while that position stands. .silence-alert-parent-seen dates a parent that
# never beat. The parent need not have opted in and is only read. A run that
# finds such an escalation with no channel to push it through, or a secondmate
# whose parent binding cannot be read, fails.
#
# One silence episode files one captain hold in the affected home through
# bin/fm-captain-hold.sh, in plain words, under a task id no earlier episode
# used (silence-<epoch of filing>, suffixed when that id exists). The episode
# record state/.silence-alert is written before the hold is filed and marked
# filed after, so a run stopped between the two retries the same task instead
# of filing a second one. The records named here and the check lock
# are this script's only state; while the record exists no second hold is
# filed, even if the owner closed the first one. When
# the home is healthy again (or no longer needs supervision), the episode ends:
# a still-open hold is closed through the hold owner's evidence-backed
# reconcile close under the bound source id silence-check, never through an
# answer, because the owner did not speak; then the record is removed.
#
# config/silence-alert: an optional label=<words> line names the home in the
# alert (default: the home directory's name). Every other non-empty,
# non-comment line is an active-alert channel directive in the grammar of
# bin/fm-alert-notify-lib.sh (for example command:<cmd>); when any is present,
# the same plain-words alert is pushed through them once per episode, before
# the hold is filed, so nothing the filing needs can hold it back. The attempt
# is recorded (pushed=sending) before it is sent, so a run stopped mid-send
# never sends it again; pushed=1 means a channel took it, and one no channel
# took is retried next run. A secondmate home with no
# directive uses those in its same-machine parent's file. With no directive in
# either, the hold is all there is.
#
# --dry-run prints what each home would file, push, or close, and whether the
# hold owner can run here (jq and a compatible tasks-axi on PATH, the backlog
# readable), and
# changes nothing: no hold, no push, no record, no lock. It exits 1 when the hold
# owner cannot run, because real runs would then fail to file.
#
# Each home's check holds state/.silence-alert.lock, the wake library's
# owner-verified lock (bin/fm-wake-lib.sh fm_lock_try_acquire), which reclaims
# a lock only once its recorded owner is gone. A home whose check is already
# running in another process is skipped, so overlapping timer runs are
# idempotent. Exit status: 0, or 1 when any home's lock (other than that
# overlap), hold, push, push record, parent binding, or close could not be completed
# (the next run retries).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-alert-notify-lib.sh
. "$SCRIPT_DIR/fm-alert-notify-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# The wake library supplies the owner-verified lock. Its default state directory
# is never used here, so point it at one that exists and sourcing creates none.
STATE=${TMPDIR:-/tmp}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
SILENCE_LOCK=

WINDOW=${FM_SILENCE_WINDOW_SECONDS:-900}
case "$WINDOW" in ''|0|*[!0-9]*) WINDOW=900 ;; esac
SOURCE_ID=silence-check
FM_ALERT_TITLE="Firstmate is not responding"
FM_ALERT_LOG_PREFIX="silence alert"
DRY=0
if [ "${1:-}" = --dry-run ]; then
  DRY=1
  shift
fi
[ "$#" -gt 0 ] || { printf 'usage: fm-silence-check.sh [--dry-run] <home>...\n' >&2; exit 2; }

utc() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u -r "$1" '+%Y-%m-%d %H:%M UTC'; }

# The hold owner, addressed at one home regardless of the caller's environment.
captain() {  # <home> <args...>
  local home=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$home" \
    "$SCRIPT_DIR/fm-captain-hold.sh" "$@"
}

home_label() {  # <home>
  local label
  label=$(sed -n 's/^label=//p' "$1/config/silence-alert" 2>/dev/null | head -n 1)
  [ -n "$label" ] || { label=${1%/}; label=${label##*/}; }
  printf '%s\n' "$label"
}

# The channel directives of one home's config/silence-alert, one per line.
home_channels() {  # <home>
  fm_alert_channels "$1/config/silence-alert" | grep -v '^label=' || true
}

# Sets PARENT_HOME and PARENT_CHANNEL to the parent of a local secondmate home
# and that home's status file there, empty for a main home or a remote parent.
# Non-zero when a secondmate's identity or parent binding cannot be read.
resolve_parent() {  # <home>
  local rc=0
  PARENT_HOME=
  PARENT_CHANNEL=
  fm_parent_channel_destination "$1" "$1/state" >/dev/null || rc=$?
  [ "$rc" -ne 1 ] || return 0
  [ "$rc" -eq 0 ] || return 1
  [ "$FM_PARENT_CHANNEL_ROUTE" = local ] || return 0
  PARENT_HOME=$FM_SECONDMATE_PARENT_HOME
  PARENT_CHANNEL="$PARENT_HOME/state/$FM_PARENT_CHANNEL_ID.status"
}

# Whether the hold owner can file here, without filing: an absent task reads 3.
probe_home() {  # <home>
  local label rc
  [ -f "$1/config/silence-alert" ] || return 0
  label=$(home_label "$1")
  if ! command -v jq >/dev/null 2>&1; then
    printf '%s: cannot file a held call: jq is not on PATH\n' "$label"
    return 1
  fi
  if ! fm_tasks_axi_compatible; then
    printf '%s: cannot file a held call: no compatible tasks-axi is on PATH\n' "$label"
    return 1
  fi
  captain "$1" open silence-probe --distinguish-absent >/dev/null
  rc=$?
  case "$rc" in
    0|1|3) printf '%s: the hold owner can file here\n' "$label" ;;
    *) printf '%s: cannot file a held call: the hold owner could not run here\n' "$label"; return 1 ;;
  esac
}

record_get() {  # <record> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

# Replaces <record> whole, one line per argument, or leaves it as it was.
record_replace() {  # <record> <line>...
  local record=$1 tmp
  shift
  tmp=$(mktemp "$record.XXXXXX") || return 1
  printf '%s\n' "$@" > "$tmp" && mv -f "$tmp" "$record" && return 0
  rm -f "$tmp"
  return 1
}

record_write() {  # <record> <since> <task> <pushed> <filed>
  record_replace "$1" "since=$2" "task=$3" "pushed=$4" "filed=$5"
}

# Whether <record> was written during the silence measure_silence last measured.
# One from an earlier silence can outlive it when no run saw the recovery.
recorded_in_this_silence() {  # <record>
  local written
  written=$(fm_sup_stat_mtime "$1")
  case "$written" in ''|*[!0-9]*) return 1 ;; esac
  [ "$written" -ge "$silent_since" ]
}

# A task id no earlier episode in this home used: an absent task reads 3.
episode_task() {  # <home> <epoch>
  local task="silence-$2" n=1 rc
  while [ "$n" -le 20 ]; do
    captain "$1" open "$task" --distinguish-absent >/dev/null
    rc=$?
    case "$rc" in
      3) printf '%s\n' "$task"; return 0 ;;
      0|1) n=$((n + 1)); task="silence-$2-$n" ;;
      *) return 1 ;;
    esac
  done
  return 1
}

# The oldest unacknowledged wake's epoch, from any queue row.
oldest_wake() {  # <queue>
  [ -s "$1" ] || return 0
  awk -F '\t' '$1 ~ /^[0-9]+$/ && (m == "" || $1 + 0 < m + 0) { m = $1 } END { if (m != "") print m }' "$1" 2>/dev/null
}

# Sets beat_stale, queue_stale, beat_m, oldest, and silent_since (empty while
# neither is stale) for <state>. Reads only, except the caller's own <seen>
# file, which dates a home with no beat at all from the first run that found none.
measure_silence() {  # <state> <seen>
  local anchored=0
  beat_stale=0 queue_stale=0 beat_m='' oldest='' silent_since=''
  fm_supervision_status "$1" "$WINDOW"
  if [ "$FM_SUP_NEEDED" = true ]; then
    if [ "$FM_SUP_WATCHER_FRESH" = false ]; then
      beat_m=$(fm_sup_stat_mtime "$1/.last-watcher-beat")
      case "$beat_m" in
        ''|*[!0-9]*)
          anchored=1
          beat_m=$(cat "$2" 2>/dev/null)
          case "$beat_m" in
            ''|*[!0-9]*)
              beat_m=$now
              [ "$DRY" -eq 1 ] || printf '%s\n' "$now" > "$2" || return 1
              ;;
          esac
          ;;
      esac
      [ $((now - beat_m)) -lt "$WINDOW" ] || beat_stale=1
    fi
    oldest=$(oldest_wake "$1/.wake-queue")
    case "$oldest" in
      ''|*[!0-9]*) ;;
      *) [ $((now - oldest)) -lt "$WINDOW" ] || queue_stale=1 ;;
    esac
  fi
  [ "$DRY" -eq 1 ] || [ "$anchored" -eq 1 ] || rm -f "$2"
  [ "$beat_stale" -eq 0 ] || silent_since=$beat_m
  [ "$queue_stale" -eq 0 ] || { [ -n "$silent_since" ] && [ "$silent_since" -le "$oldest" ]; } || silent_since=$oldest
  return 0
}

# The parent's read position in <status file>: the later of the two a drain
# moves, past status lines it shows and past decisions it lists. Only reads.
parent_read_position() {  # <status file>
  local offset shown
  offset=$(status_presentation_cursor_offset "$1") || return 1
  shown=$(FM_STATUS_CURSOR_SNAPSHOT_FILE='' status_open_decisions_cursor_offset "$1") || return 1
  [ "$shown" -le "$offset" ] || offset=$shown
  printf '%s\n' "$offset"
}

# The epoch of this home's oldest escalation that its parent has not read, empty
# when there is none: a decision still open past <read position>, opened, closed,
# and dated as the shared fold (bin/fm-classify-lib.sh) does it, so a changed
# line dates its key anew and a repeated one does not. A line deferred by an
# [until=] date still in the future, and the silence check's own holds, are
# skipped, the latter because that silence has its own push. A failed: line past
# <read position> opens no decision but counts as an event dated by its first
# line under its key (default when keyless), until a later resolution with that
# key closes it. A line without a time tag is dated by the file. Reads the
# parent's files and writes nothing.
unread_escalation() {  # <parent's status file for this home> <read position>
  local file=$1 line key at mtime today until resolve held deferred
  local _FM_FOLD_ACTION _FM_FOLD_KEY _FM_FOLD_VERB _FM_FOLD_NOTE
  mtime=$(fm_sup_stat_mtime "$file")
  today=$(date -u +%Y-%m-%d) || return 1
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  tail -c "+$(($2 + 1))" "$file" | while IFS= read -r line || [ -n "$line" ]; do
    _fm_decision_fold_action "$line" "$resolve" "$held" secondmate
    case "$_FM_FOLD_ACTION" in
      close) printf 'close\t%s\n' "$_FM_FOLD_KEY"; continue ;;
      open) ;;
      *)
        [ "$_FM_FOLD_VERB" = failed ] || continue
        _fm_decision_key "$line" default key || continue
        at=$(status_line_at_epoch "$line") || at=$mtime
        printf 'failed\t%s\t%s\n' "$key" "$at"
        continue
        ;;
    esac
    case "$_FM_FOLD_KEY" in captain-hold-silence-*) continue ;; esac
    at=$(status_line_at_epoch "$line") || at=$mtime
    deferred=0
    if _fm_status_until_date "$line" until && [[ "$until" > "$today" ]]; then deferred=1; fi
    printf 'open\t%s\t%s\t%s\t%s %s\n' "$_FM_FOLD_KEY" "$at" "$deferred" "$_FM_FOLD_VERB" "${_FM_FOLD_NOTE//$'\t'/ }"
  done | awk -F '\t' '
    $1 == "failed" { if (!($2 in failed)) failed[$2] = $3; next }
    $1 == "close" { delete at[$2]; delete deferred[$2]; delete said[$2]; delete failed[$2]; next }
    { if (!($2 in at) || said[$2] != $5) at[$2] = $3; deferred[$2] = $4; said[$2] = $5 }
    END {
      for (k in failed) if (m == "" || failed[k] + 0 < m + 0) m = failed[k]
      for (k in at) if (deferred[k] != 1 && (m == "" || at[k] + 0 < m + 0)) m = at[k]
      if (m != "") print m
    }
  '
}

# Whether <home>'s own push about its parent still covers the parent's silence:
# sent during it, with nothing from that home read by the parent since.
parent_push_covers() {  # <home>
  local record="$1/state/.silence-alert-parent" position
  [ -f "$record" ] && recorded_in_this_silence "$record" || return 1
  position=$(parent_read_position "$PARENT_CHANNEL") || return 1
  [ "$(record_get "$record" read)" = "$position" ]
}

# Whether the owner was already alerted to this silence of PARENT_HOME: by the
# parent's own alert, or by another listed home with the same parent. Reads only.
parent_stall_pushed() {  # <this home>
  local other record="$PARENT_HOME/state/.silence-alert"
  if [ "$(record_get "$record" pushed)" = 1 ] && recorded_in_this_silence "$record"; then return 0; fi
  for other in "${HOMES[@]}"; do
    [ -f "$other/state/.silence-alert-parent" ] && [ ! "$other" -ef "$1" ] || continue
    (
      parent=$PARENT_HOME
      resolve_parent "$other" && [ -n "$PARENT_HOME" ] && [ "$PARENT_HOME" -ef "$parent" ] && parent_push_covers "$other"
    ) && return 0
  done
  return 1
}

# A secondmate's escalation travels only through its parent, so one its silent
# parent has not read is pushed from here. The parent need not have opted in.
# Uses check_home's variables.
check_unread_escalation() {
  local at='' position=0 parent_label parent_record="$state/.silence-alert-parent"
  [ -n "$PARENT_HOME" ] || return 0
  if [ -f "$PARENT_CHANNEL" ] && [ ! -L "$PARENT_CHANNEL" ]; then
    if ! position=$(parent_read_position "$PARENT_CHANNEL") || ! at=$(unread_escalation "$PARENT_CHANNEL" "$position"); then
      printf '%s: could not read what its parent has seen; retrying next run\n' "$label" >&2
      return 1
    fi
  fi
  measure_silence "$PARENT_HOME/state" "$state/.silence-alert-parent-seen" || return 1
  if [ -z "$at" ] || [ $((now - at)) -lt "$WINDOW" ] || [ -z "$silent_since" ]; then
    [ "$DRY" -eq 1 ] || rm -f "$parent_record"
    return 0
  fi
  ! parent_push_covers "$home" || return 0
  ! parent_stall_pushed "$home" || return 0
  parent_label=$(home_label "$PARENT_HOME")
  text="Firstmate $label raised something for you at $(utc "$at") ($(( (now - at) / 60 )) minutes ago), and it is still unread: it reports to Firstmate $parent_label, which has not handled anything since $(utc "$silent_since"). Open the session of Firstmate $parent_label and restart it if it does not respond."
  if [ "$DRY" -eq 1 ]; then
    printf '%s: would push: %s\n' "$label" "$text"
    return 0
  fi
  if [ -z "$directives" ]; then
    printf '%s: its escalation is unread and no push channel is configured here or in its parent\n' "$label" >&2
    return 1
  fi
  send_push "$text" || return 1
  [ "$PUSHED" != 1 ] || record_replace "$parent_record" "since=$at" "read=$position"
}

# Sends <text> through the home's channels. Sets PUSHED to 1 only when one took
# it; non-zero when none did, unless the home turned its push off.
send_push() {  # <text>
  local rc=0
  PUSHED=0
  printf '%s\n' "$directives" | fm_alert_notify "$1" || rc=$?
  case "$rc" in
    0) PUSHED=1 ;;
    2) ;;
    *) printf '%s: could not push its alert through any channel; retrying next run\n' "$label" >&2; return 1 ;;
  esac
}

check_home() {  # <home>
  local home=$1 state config label directives now beat_m oldest beat_stale queue_stale silent_since
  local since what text title task pushed filed record started evidence evfile lock seen open_rc rc=0
  state="$home/state"
  config="$home/config/silence-alert"
  label=${home%/}
  label=${label##*/}
  if [ ! -f "$config" ]; then
    [ "$DRY" -eq 0 ] || printf '%s: not enabled (no config/silence-alert)\n' "$label"
    return 0
  fi
  [ -d "$state" ] || { printf '%s: no state directory; skipped\n' "$label" >&2; return 1; }
  label=$(home_label "$home")
  if ! resolve_parent "$home"; then
    printf '%s: cannot tell which home it reports to, so an escalation stuck there goes unnoticed; repair its parent binding\n' "$label" >&2
    rc=1
  fi
  directives=$(home_channels "$home")
  [ -n "$directives" ] || [ -z "$PARENT_HOME" ] || directives=$(home_channels "$PARENT_HOME")
  [ "$DRY" -eq 0 ] || [ -n "$directives" ] || [ -z "$PARENT_HOME" ] \
    || printf '%s: no push channel here or in its parent, so its alerts reach only the two homes\047 held calls\n' "$label"
  record="$state/.silence-alert"
  seen="$state/.silence-alert-seen"
  lock="$state/.silence-alert.lock"
  now=$(date +%s)
  if [ "$DRY" -eq 0 ]; then
    if ! fm_lock_try_acquire "$lock"; then
      # Another live run is checking this home: that run owns this check.
      [ -z "${FM_LOCK_HELD_PID:-}" ] || return 0
      printf '%s: could not take the check lock; retrying next run\n' "$label" >&2
      return 1
    fi
    # Each home runs in its own subshell, so this releases exactly its lock.
    SILENCE_LOCK=$lock
    trap 'fm_lock_release "$SILENCE_LOCK"' EXIT
  fi

  check_silence || rc=1
  check_unread_escalation || rc=1
  return "$rc"
}

# The home's own silence. Uses check_home's variables.
check_silence() {
  measure_silence "$state" "$seen" || return 1
  if [ "$beat_stale" -eq 0 ] && [ "$queue_stale" -eq 0 ]; then
    [ -f "$record" ] || { [ "$DRY" -eq 0 ] || printf '%s: healthy\n' "$label"; return 0; }
    task=$(record_get "$record" task)
    if [ "$FM_SUP_NEEDED" = true ]; then
      evidence="The silence check found Firstmate $label healthy again at $(utc "$now"): its monitoring is running and no notification has waited longer than $((WINDOW / 60)) minutes."
    else
      evidence="The silence check found at $(utc "$now") that Firstmate $label no longer has work it needs to watch."
    fi
    if [ "$DRY" -eq 1 ]; then
      printf '%s: would close the held call %s: %s\n' "$label" "$task" "$evidence"
      return 0
    fi
    open_rc=1
    if [ -n "$task" ]; then
      captain "$home" open "$task" >/dev/null
      open_rc=$?
    fi
    case "$open_rc" in
      0|1) ;;
      *)
        printf '%s: could not tell whether the held call %s is still open; retrying next run\n' "$label" "$task" >&2
        return 1
        ;;
    esac
    if [ "$open_rc" -eq 0 ]; then
      evfile=$(mktemp "$state/.silence-alert-evidence.XXXXXX") || return 1
      printf '%s\n' "$evidence" > "$evfile"
      if ! captain "$home" bind "$SOURCE_ID" >/dev/null \
        || ! printf '%s\n' "$task" | captain "$home" reconcile-requests --source-id "$SOURCE_ID" \
          --source "silence check: home healthy again" >/dev/null \
        || ! captain "$home" reconcile close "$task" --evidence-file "$evfile" >/dev/null; then
        rm -f "$evfile"
        printf '%s: could not close the held call %s; retrying next run\n' "$label" "$task" >&2
        return 1
      fi
      rm -f "$evfile"
    fi
    rm -f "$record"
    return 0
  fi

  since=$silent_since
  if [ "$beat_stale" -eq 1 ] && [ "$queue_stale" -eq 1 ]; then
    what="its monitoring has stopped and a notification is waiting unhandled"
  elif [ "$beat_stale" -eq 1 ]; then
    what="its monitoring has stopped"
  else
    what="a notification has been waiting unhandled"
  fi
  text="Firstmate $label has not handled anything since $(utc "$since") ($(( (now - since) / 60 )) minutes): $what. Work already in progress continues, but nothing new is being started or merged. Restart its session."
  title="Firstmate $label is not responding"

  if [ -f "$record" ]; then
    task=$(record_get "$record" task)
    pushed=$(record_get "$record" pushed)
    filed=$(record_get "$record" filed)
    started=$(record_get "$record" since)
    if ! recorded_in_this_silence "$record"; then
      pushed=0
      started=$since
    fi
    # A record written before filing was tracked was written after its hold.
    [ -n "$filed" ] || filed=1
    if [ "$DRY" -eq 1 ]; then
      if [ "$filed" = 1 ]; then
        printf '%s: silent; already filed %s\n' "$label" "$task"
      else
        printf '%s: would retry filing the held call %s: %s - %s\n' "$label" "$task" "$title" "$text"
      fi
      return 0
    fi
  else
    pushed=0
    filed=0
    started=$since
    if [ "$DRY" -eq 1 ]; then
      printf '%s: would file a held call: %s - %s\n' "$label" "$title" "$text"
      [ -z "$directives" ] || printf '%s: would push: %s\n' "$label" "$text"
      return 0
    fi
    task=
    record_write "$record" "$since" "" 0 0 || return 1
  fi
  # The push comes first: it needs no backlog tool, agent session, or parent,
  # and any of those can be what is stuck.
  if [ "$pushed" != 1 ] && [ "$pushed" != sending ] && [ -n "$directives" ]; then
    # Recorded first, so a run stopped mid-send never sends it a second time.
    record_write "$record" "$started" "$task" sending "$filed" || return 1
    send_push "$text" || rc=1
    pushed=$PUSHED
    record_write "$record" "$started" "$task" "$pushed" "$filed" || return 1
  fi
  if [ "$filed" != 1 ]; then
    if [ -z "$task" ]; then
      if ! task=$(episode_task "$home" "$now"); then
        printf '%s: could not choose a task for the held call; retrying next run\n' "$label" >&2
        return 1
      fi
      record_write "$record" "$started" "$task" "$pushed" 0 || return 1
    fi
    if ! captain "$home" hold "$task" --title "$title" --reason "$text" >/dev/null; then
      printf '%s: could not file the held call; retrying next run\n' "$label" >&2
      return 1
    fi
    record_write "$record" "$started" "$task" "$pushed" 1 || return 1
  fi
  return "$rc"
}

# Secondmates last, so a silent parent listed with them has sent its own alert
# before one of them would report its stall.
HOMES=()
for home in "$@"; do [ -f "$home/.fm-secondmate-home" ] || HOMES+=("$home"); done
for home in "$@"; do [ ! -f "$home/.fm-secondmate-home" ] || HOMES+=("$home"); done

rc=0
for home in "${HOMES[@]}"; do
  ( check_home "$home" ) || rc=1
  [ "$DRY" -eq 0 ] || probe_home "$home" || rc=1
done
exit "$rc"
