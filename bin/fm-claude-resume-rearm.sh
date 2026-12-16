#!/usr/bin/env bash
# fm-claude-resume-rearm.sh - restart a broken watcher cycle at a Claude resume.
#
# Usage: fm-claude-resume-rearm.sh   (no arguments)
#
# bin/fm-sessionstart-run.sh runs this for a resume or reload session open,
# after its own gate and primary-scope checks. Claude's Stop hook is the routine
# re-arm owner, but it needs a turn to end: a session that lost its parked hook
# without a turn, as an in-place /restart does, keeps the session lock and stays
# unwatched until someone types. When this Claude session already holds the
# lock, this checks that its watcher cycle is still owned and, if not, starts
# the existing hand-back owner to restart it (bin/fm-supervision-handoff.sh
# --recover), detached because a session-open hook cannot own a park.
#
# It stays silent and changes nothing when the session does not hold the lock,
# the lock holder is not Claude, away mode owns the watcher, nothing needs
# supervision, or the cycle is owned (fm_claude_cycle_owned) and beating. On a
# home that opted out of the supervision host, where a handling successor has no
# owner by design, a live watcher with a fresh beacon is enough.
#
# Otherwise it prints one operational line, which the hook adds to the session's
# context: the cycle was restarted and main should drain first, it could not be
# restarted, or it is owned while its beacon stays stale, where a second cycle
# would only wait on the lock the first one holds. It opens no turn, so it
# restores watching, not delivery: queued wakes wait for the session's next
# turn. Always exits 0, as every session-open path must.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"

GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}

fm_session_lock_owned_by_self "$STATE" || exit 0
SESSION=$(sed -n '1p' "$STATE/.lock" 2>/dev/null)
fm_harness_pid_alive "$SESSION" && [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || exit 0
[ ! -e "$STATE/.afk" ] || exit 0
fm_supervision_needed "$STATE" "$GRACE" || exit 0

say() {  # <text>
  local line=
  fm_operational_input_encode session-start "$1" line && printf '%s\n' "$line"
}

READY_TIMEOUT=${FM_SUPERVISION_HOST_READY_TIMEOUT:-25}
if fm_claude_cycle_owned "$STATE" "$GRACE"; then
  # A cycle that is only starting refreshes the beacon within its ready bound.
  deadline=$((SECONDS + READY_TIMEOUT))
  while [ "$(fm_path_age "$STATE/.last-watcher-beat")" -ge "$GRACE" ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      # shellcheck disable=SC2016 # Backticks are literal command names.
      say 'The watcher of this home is owned but has stopped reporting, so new events may not be seen. Run `bin/fm-wake-drain.sh` first on your next turn, then inspect the watcher before relying on it.'
      break
    fi
    sleep 1
  done
  exit 0
fi
if ! fm_supervision_host_enabled "$CONFIG" claude \
  && fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
  exit 0
fi

# shellcheck disable=SC2016 # Backticks are literal command names.
FAILED='Nothing was keeping the watcher of this home running when this session resumed, and it could not be restarted. Run `bin/fm-wake-drain.sh` first on your next turn; the end of that turn re-arms monitoring.'

# The lost cycle's arm, so the new one is its handling successor and does not
# announce again what main was already told.
predecessor=$(cut -f1 "$STATE/.supervision-host-left" 2>/dev/null)
case "$predecessor" in ''|*[!0-9]*) predecessor=$$ ;; esac
out=$(mktemp "$STATE/.supervision-handoff-start.XXXXXX") || { say "$FAILED"; exit 0; }
set -m
FM_HOME="$FM_HOME" FM_GUARD_GRACE="$GRACE" \
  nohup "$SCRIPT_DIR/fm-supervision-handoff.sh" --recover "$predecessor" > "$out" 2>&1 < /dev/null &
owner=$!
set +m
# The owner bounds its own arm start (FM_SUPERVISION_HOST_READY_TIMEOUT) and
# exits when it cannot verify one, so this only has to outlast that.
deadline=$((SECONDS + READY_TIMEOUT + 10))
while ! grep -Eq '^watcher: (started|attached) pid=[0-9]+' "$out" && fm_pid_alive "$owner" && [ "$SECONDS" -lt "$deadline" ]; do
  sleep 0.2
done
if grep -Eq '^watcher: (started|attached) pid=[0-9]+' "$out"; then
  # shellcheck disable=SC2016 # Backticks are literal command names.
  say 'Nothing was keeping the watcher of this home running when this session resumed; it is running and kept again. Run `bin/fm-wake-drain.sh` first on your next turn: wakes queued meanwhile were not delivered.'
elif ! fm_claude_cycle_owned "$STATE" "$GRACE"; then
  say "$FAILED"
fi
disown "$owner" 2>/dev/null || true
rm -f "$out"
exit 0
