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
# One silence episode files one captain hold in the affected home through
# bin/fm-captain-hold.sh, in plain words, under a task id no earlier episode
# used (silence-<epoch of filing>, suffixed when that id exists). The episode
# record state/.silence-alert is written before the hold is filed and marked
# filed after, so a run stopped between the two retries the same task instead
# of filing a second one. That record, the first-seen date, and the check lock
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
# the same plain-words alert is pushed through them at most once per episode:
# the push is recorded before it is sent, so a run stopped mid-send never sends
# it again, and a send that fails is not retried.
# An empty file files the hold only.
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
# overlap), hold, push record, or close could not be completed (the next run
# retries).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-alert-notify-lib.sh
. "$SCRIPT_DIR/fm-alert-notify-lib.sh"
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

check_home() {  # <home>
  local home=$1 state config label directives now beat_m oldest beat_stale=0 queue_stale=0
  local since what text title task pushed filed record evidence evfile lock seen anchored=0 open_rc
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
  directives=$(fm_alert_channels "$config" | grep -v '^label=' || true)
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

  fm_supervision_status "$state" "$WINDOW"
  if [ "$FM_SUP_NEEDED" = true ]; then
    if [ "$FM_SUP_WATCHER_FRESH" = false ]; then
      beat_m=$(fm_sup_stat_mtime "$state/.last-watcher-beat")
      case "$beat_m" in
        ''|*[!0-9]*)
          anchored=1
          beat_m=$(cat "$seen" 2>/dev/null)
          case "$beat_m" in
            ''|*[!0-9]*)
              beat_m=$now
              [ "$DRY" -eq 1 ] || printf '%s\n' "$now" > "$seen" || return 1
              ;;
          esac
          ;;
      esac
      [ $((now - beat_m)) -lt "$WINDOW" ] || beat_stale=1
    fi
    oldest=$(oldest_wake "$state/.wake-queue")
    case "$oldest" in
      ''|*[!0-9]*) ;;
      *) [ $((now - oldest)) -lt "$WINDOW" ] || queue_stale=1 ;;
    esac
  fi
  [ "$DRY" -eq 1 ] || [ "$anchored" -eq 1 ] || rm -f "$seen"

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

  since=$now
  [ "$beat_stale" -eq 0 ] || [ "$beat_m" -ge "$since" ] || since=$beat_m
  [ "$queue_stale" -eq 0 ] || [ "$oldest" -ge "$since" ] || since=$oldest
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
    if ! task=$(episode_task "$home" "$now"); then
      printf '%s: could not choose a task for the held call; retrying next run\n' "$label" >&2
      return 1
    fi
    record_write "$record" "$since" "$task" 0 0 || return 1
  fi
  if [ "$filed" != 1 ]; then
    if ! captain "$home" hold "$task" --title "$title" --reason "$text" >/dev/null; then
      printf '%s: could not file the held call; retrying next run\n' "$label" >&2
      return 1
    fi
    record_write "$record" "$(record_get "$record" since)" "$task" "$pushed" 1 || return 1
  fi
  if [ "$pushed" != 1 ] && [ -n "$directives" ]; then
    # Recorded first, so a run stopped mid-send never sends it a second time.
    record_write "$record" "$(record_get "$record" since)" "$task" 1 1 || return 1
    printf '%s\n' "$directives" | fm_alert_notify "$text"
  fi
  return 0
}

rc=0
for home in "$@"; do
  ( check_home "$home" ) || rc=1
  [ "$DRY" -eq 0 ] || probe_home "$home" || rc=1
done
exit "$rc"
