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
# escalation stuck in a silent parent: a needs-decision, blocked, or failed
# line on its parent channel (bin/fm-parent-channel-lib.sh), at least the window
# old, past the parent's read position, with no later line closing its key,
# while the parent is silent by the same conditions. That files no hold, whose
# only way out is the same parent; it is pushed once per stall, and not at all
# when the parent's own alert or another listed home already reported that stall
# (state/.silence-alert-parent, with .silence-alert-parent-seen dating a parent
# that never beat). The parent need not have opted in and is only read. A run
# that finds such an escalation with no channel to push it through fails.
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
# the same plain-words alert is pushed through them at most once per episode,
# before the hold is filed, so nothing the filing needs can hold it back. The
# push is recorded before it is sent, so a run stopped mid-send never sends it
# again, and a send that fails is not retried. A secondmate home with no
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
# overlap), hold, push record, escalation push, or close could not be completed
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

# Sets PARENT_HOME to the parent of a local secondmate home, empty otherwise.
resolve_parent() {  # <home>
  PARENT_HOME=
  fm_parent_channel_destination "$1" "$1/state" >/dev/null || return 0
  [ "$FM_PARENT_CHANNEL_ROUTE" = local ] || return 0
  PARENT_HOME=$FM_SECONDMATE_PARENT_HOME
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

record_write() {  # <record> <since> <task> <pushed> <filed>
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  printf 'since=%s\ntask=%s\npushed=%s\nfiled=%s\n' "$2" "$3" "$4" "$5" > "$tmp" && mv -f "$tmp" "$1" && return 0
  rm -f "$tmp"
  return 1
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

# The epoch of this home's oldest escalation that its parent has not read, empty
# when there is none: a needs-decision, blocked, or failed line past the
# parent's read position that no later line closed, paired by key as the
# parent's open-decision fold pairs them (bin/fm-classify-lib.sh), so a keyless
# line is the default key. A line deferred by an [until=] date still in the
# future, and the silence check's own holds, are skipped, the latter because
# that silence has its own push. A line without a time tag is dated by the
# file. Reads the parent's files and writes nothing.
unread_escalation() {  # <parent's status file for this home>
  local file=$1 offset shown line key at mtime today until resolve held deferred
  local _FM_FOLD_ACTION _FM_FOLD_KEY _FM_FOLD_VERB _FM_FOLD_NOTE
  [ -f "$file" ] && [ ! -L "$file" ] || return 0
  # A drain moves the first position past status lines it shows and the second
  # past decisions it lists; both readers only read.
  offset=$(status_presentation_cursor_offset "$file") || return 1
  shown=$(FM_STATUS_CURSOR_SNAPSHOT_FILE='' status_open_decisions_cursor_offset "$file") || return 1
  [ "$shown" -le "$offset" ] || offset=$shown
  mtime=$(fm_sup_stat_mtime "$file")
  today=$(date -u +%Y-%m-%d) || return 1
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  tail -c "+$((offset + 1))" "$file" | while IFS= read -r line || [ -n "$line" ]; do
    _fm_decision_fold_action "$line" "$resolve" "$held" secondmate
    case "$_FM_FOLD_ACTION" in
      close) printf 'closed\t\t%s\n' "$_FM_FOLD_KEY"; continue ;;
      open) key=$_FM_FOLD_KEY ;;
      *)
        case "$_FM_FOLD_VERB" in
          done) _fm_decision_key "$line" default key && printf 'closed\t\t%s\n' "$key"; continue ;;
          failed) _fm_decision_key "$line" default key || key= ;;
          needs-decision|blocked) key= ;;
          *) continue ;;
        esac
        ;;
    esac
    case "$key" in captain-hold-silence-*) continue ;; esac
    at=$(status_line_at_epoch "$line") || at=$mtime
    deferred=0
    if _fm_status_until_date "$line" until && [[ "$until" > "$today" ]]; then deferred=1; fi
    printf 'open\t%s\t%s\t%s\n' "$at" "$key" "$deferred"
  done | awk -F '\t' '
    $1 == "closed" { delete at[$3]; delete deferred[$3]; next }
    { k = ($3 == "" ? "line " NR : $3); if (!(k in at)) at[k] = $2; deferred[k] = $4 }
    END { for (k in at) if (deferred[k] != 1 && (m == "" || at[k] + 0 < m + 0)) m = at[k]; if (m != "") print m }
  '
}

# Whether the owner was already alerted to this stall of PARENT_HOME: by the
# parent's own alert, or by another listed home with the same parent. Reads only.
parent_stall_pushed() {  # <this home>
  local other
  [ "$(record_get "$PARENT_HOME/state/.silence-alert" pushed)" != 1 ] || return 0
  for other in "${HOMES[@]}"; do
    [ -f "$other/state/.silence-alert-parent" ] && [ ! "$other" -ef "$1" ] || continue
    ( parent=$PARENT_HOME; resolve_parent "$other"; [ -n "$PARENT_HOME" ] && [ "$PARENT_HOME" -ef "$parent" ] ) && return 0
  done
  return 1
}

# A secondmate's escalation travels only through its parent, so one its silent
# parent has not read is pushed from here. The parent need not have opted in.
# Uses check_home's variables.
check_unread_escalation() {
  local channel at parent_label parent_record="$state/.silence-alert-parent"
  [ -n "$PARENT_HOME" ] || return 0
  channel=$(fm_parent_channel_destination "$home" "$state") || return 0
  if ! at=$(unread_escalation "$channel"); then
    printf '%s: could not read what its parent has seen; retrying next run\n' "$label" >&2
    return 1
  fi
  measure_silence "$PARENT_HOME/state" "$state/.silence-alert-parent-seen" || return 1
  if [ -z "$at" ] || [ $((now - at)) -lt "$WINDOW" ] || [ -z "$silent_since" ]; then
    [ "$DRY" -eq 1 ] || rm -f "$parent_record"
    return 0
  fi
  [ ! -f "$parent_record" ] || return 0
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
  # Recorded first, so a run stopped mid-send never sends it a second time.
  printf 'since=%s\n' "$at" > "$parent_record" || return 1
  printf '%s\n' "$directives" | fm_alert_notify "$text"
}

check_home() {  # <home>
  local home=$1 state config label directives now beat_m oldest beat_stale queue_stale silent_since
  local since what text title task pushed filed record evidence evfile lock seen open_rc rc=0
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
  resolve_parent "$home"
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
  if [ "$pushed" != 1 ] && [ -n "$directives" ]; then
    pushed=1
    # Recorded first, so a run stopped mid-send never sends it a second time.
    record_write "$record" "$(record_get "$record" since)" "$task" 1 "$filed" || return 1
    printf '%s\n' "$directives" | fm_alert_notify "$text"
  fi
  if [ "$filed" != 1 ]; then
    if [ -z "$task" ]; then
      if ! task=$(episode_task "$home" "$now"); then
        printf '%s: could not choose a task for the held call; retrying next run\n' "$label" >&2
        return 1
      fi
      record_write "$record" "$(record_get "$record" since)" "$task" "$pushed" 0 || return 1
    fi
    if ! captain "$home" hold "$task" --title "$title" --reason "$text" >/dev/null; then
      printf '%s: could not file the held call; retrying next run\n' "$label" >&2
      return 1
    fi
    record_write "$record" "$(record_get "$record" since)" "$task" "$pushed" 1 || return 1
  fi
  return 0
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
