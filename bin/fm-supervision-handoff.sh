#!/usr/bin/env bash
# fm-supervision-handoff.sh <token> <predecessor-arm-pid>
# fm-supervision-handoff.sh --keep <left-arm-pid>
# fm-supervision-handoff.sh --sweep <predecessor-arm-pid>
# Private Claude host hand-back owner. It keeps the home watched between a host
# hand-back and the next park, so a lost hand-back never leaves it unwatched.
#
# Keep mode (--keep, every Claude host hand-back that leaves a successor for
# main): the host records its successor arm in .supervision-host-left and
# starts this detached child on that arm. Whenever the recorded arm closes on a
# wake (its .watch-cycle-exits.log row records an actionable reason), this
# owner starts one replacement arm naming the closed arm as its predecessor,
# records it in .supervision-host-left, and keeps watching it. The replacement
# is a handling successor, so it never re-announces an already-announced
# recovery episode; the next park's take-over starts the fresh cycle that
# surfaces queued work to main. Keeping ends, leaving the current arm for its
# next owner, when this session no longer owns the home, away mode begins, the
# home no longer needs supervision, another owner rewrites the left record, or
# FM_SUPERVISION_KEEP_FAST_LIMIT (5) consecutive replacements each closed
# within FM_SUPERVISION_KEEP_FAST_SECONDS (10); the durable queue keeps the work.
# An arm that ends without a recorded wake (a deliberate --stop, a kill) is
# left as it was and keeping ends, logged as keep-left.
# Keep mode validates the left arm before it publishes its owner record: a live
# arm is adopted, and one that already closed on a wake is replaced at once, so
# the host's proof that the hand-back is kept is never ahead of the keeping. An
# arm whose record is published is never stopped by this owner's cleanup, and a
# replacement starts only while the record still names the arm it replaces.
#
# Acknowledged mode (<token>, enabled by config/supervision-handoff-ack): the
# host queues check: supervision-handoff:<token> and starts this detached child
# before returning its close. Only main's sequence-bound wake-drain ack removes
# .supervision-handoff-pending. Until then this owner replaces each closed
# one-shot arm and retries a record-backed watcher doorbell every 300s
# (FM_SUPERVISION_HANDOFF_RETRY_SECONDS). A retry never consumes queued work.
# The acknowledgement, or removing the opt-in, ends the retries and continues
# in keep mode.
#
# Sweep mode (--sweep, enabled by config/supervision-midturn-sweep): the host
# starts it at a main-only pass-through in place of keep mode, so check sweeps
# keep running while main's turn lasts. It has no pending token and delivers
# nothing: it starts its own arm, replaces each closed arm whether or not it
# closed on a wake, writes nothing to the hand-back log, and leaves every result
# in the durable wake queue. It stops, leaving its current arm for the next
# park's take-over, when this session no longer owns the home, away mode
# begins, the opt-in is removed, or the home no longer runs the supervision host
# on Claude; it never continues in keep mode.
#
# .supervision-handoff-owner records this process's pid and identity. The next
# host stops it before taking over the arm recorded in .supervision-host-left.
# Every exit, TERM included, leaves that verified arm for the next park, not a
# second arm.
#
# Automatic delivery is restricted to the inherited pane on Claude, proven
# through the transport the pane itself declares: TMUX_PANE for tmux, or
# HERDR_ENV+HERDR_PANE_ID+HERDR_SESSION for herdr (a named session's pane,
# including the fm-remote session remote homes run under). On tmux the pane's
# pid must be an ancestor of the pinned session-lock pid and that session must
# still be in the terminal's foreground group; on herdr the pane's own
# process-info must show the same ancestor-or-self and foreground-group facts
# for the pinned pid, and the pane's registered agent identity must be claude.
# In both transports the agent must read idle and the composer must be
# positively empty. All other endpoints retain the queued wake and keep
# watching but need a normal turn or human message to resume main. No terminal
# text proves acknowledgement. Busy, unknown, or pending input is never
# overwritten. The existing backend submit primitive owns Enter retries.
# Removing the opt-in, losing the pinned session, or entering daemon-backed
# away mode stops retries and leaves the current arm for its next owner.
set -u
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:?}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
fm_backend_source tmux || exit 1
# Delivery transport: only the pane identity the pane runtime injected is
# trusted, mirroring bin/fm-supervisor-target-lib.sh's discovery order. An
# explicit target variable is deliberately NOT honored - the handoff must
# never deliver to a pane another home or a stray environment configured.
TRANSPORT=
HERDR_TARGET=
if [ -n "${TMUX_PANE:-}" ]; then
  TRANSPORT=tmux
elif [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ] && [ -n "${HERDR_SESSION:-}" ]; then
  fm_backend_source herdr || exit 1
  TRANSPORT=herdr
  HERDR_TARGET="$HERDR_SESSION:$HERDR_PANE_ID"
fi
MODE=ack
TOKEN=${1:-}
PREDECESSOR=${2:-}
case "$TOKEN" in
  --keep) MODE=keep; TOKEN= ;;
  --sweep) MODE=sweep; TOKEN= ;;
  ''|*[!A-Za-z0-9._-]*) exit 2 ;;
esac
case "$PREDECESSOR" in ''|*[!0-9]*) exit 2 ;; esac
PENDING="$STATE/.supervision-handoff-pending"
OWNER="$STATE/.supervision-handoff-owner"
LEFT="$STATE/.supervision-host-left"
LOG="$STATE/.supervision-handoff.log"
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
RETRY=${FM_SUPERVISION_HANDOFF_RETRY_SECONDS:-300}
case "$RETRY" in ''|0*|*[!0-9]*) RETRY=300 ;; esac
FAST_SECONDS=${FM_SUPERVISION_KEEP_FAST_SECONDS:-10}
case "$FAST_SECONDS" in ''|*[!0-9]*) FAST_SECONDS=10 ;; esac
FAST_LIMIT=${FM_SUPERVISION_KEEP_FAST_LIMIT:-5}
case "$FAST_LIMIT" in ''|0|*[!0-9]*) FAST_LIMIT=5 ;; esac
fm_session_lock_owned_by_self "$STATE" || exit 1
[ "$MODE" != ack ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || exit 1
SESSION=$(cat "$STATE/.lock" 2>/dev/null) || exit 1
SESSION_ID=$(fm_pid_identity "$SESSION") || exit 1
[ -n "$SESSION_ID" ] || exit 1
ARM=
ARM_IDENTITY=
OUT=
ARM_RECORDED=0
READY_PRINTED=0
LAUNCHED_AT=
FAST=0
PRED_IDENTITY=
IDENTITY=$(fm_pid_identity "$$") || exit 1

# The owner record is how the next park finds and stops this owner, and how the
# host proves the hand-back is kept. Keep mode publishes it only once the arm it
# keeps is validated (bin/fm-supervision-host.sh keep_left_successor).
publish_owner() {
  local tmp
  tmp=$(mktemp "$OWNER.XXXXXX") || return 1
  printf '%s\t%s\n' "$$" "$IDENTITY" > "$tmp" && mv -f "$tmp" "$OWNER" && return 0
  rm -f "$tmp"
  return 1
}
[ "$MODE" = keep ] || publish_owner || exit 1

# Whether .supervision-host-left names exactly this arm and identity.
left_names() {  # <arm-pid> <identity>
  [ -n "$2" ] && [ "$(cat "$LEFT" 2>/dev/null)" = "$1"$'\t'"$2" ]
}

# shellcheck disable=SC2329 # EXIT trap.
cleanup() {
  if [ -n "$ARM" ]; then
    # An arm whose record is already published belongs to the next owner, even
    # when this owner stops before noting that it published it.
    if [ "$ARM_RECORDED" -eq 1 ] || left_names "$ARM" "$ARM_IDENTITY"; then
      disown "$ARM" 2>/dev/null || true
    else
      kill -TERM "$ARM" 2>/dev/null || true
      wait "$ARM" 2>/dev/null || true
    fi
  fi
  [ -z "$OUT" ] || rm -f "$OUT"
  [ "$(cut -f1 "$OWNER" 2>/dev/null)" != "$$" ] || rm -f "$OWNER"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

session_owned() {
  [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$SESSION" ] \
    && fm_pid_alive "$SESSION" \
    && [ "$(fm_pid_identity "$SESSION" 2>/dev/null)" = "$SESSION_ID" ]
}

retry_delivery() {
  local pane_pid ancestor message verdict=deferred tmp pgid tpgid
  local target proven=0 agent_out h_session h_pane
  # No fallback target: a guessed pane can belong to another home.
  if session_owned; then
    case "$TRANSPORT" in
      tmux)
        target=$TMUX_PANE
        pane_pid=$(tmux display-message -p -t "$TMUX_PANE" '#{pane_pid}' 2>/dev/null) || pane_pid=
        ancestor=$SESSION
        case "$pane_pid" in ''|*[!0-9]*) ancestor= ;; esac
        while [ -n "$ancestor" ] && [ "$ancestor" != 1 ] && [ "$ancestor" != "$pane_pid" ]; do
          ancestor=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d ' ')
        done
        read -r pgid tpgid < <(ps -o pgid=,tpgid= -p "$SESSION" 2>/dev/null) || pgid=
        if [ -n "$ancestor" ] && [ "$ancestor" = "$pane_pid" ] \
          && [ -n "$pgid" ] && [ "$pgid" = "$tpgid" ] && [ "$pgid" -gt 0 ] 2>/dev/null \
          && fm_harness_pid_alive "$SESSION" \
          && [ "$(fm_pane_busy_state "$TMUX_PANE" claude 2>/dev/null)" = idle ] \
          && [ "$(fm_backend_composer_state tmux "$TMUX_PANE" 2>/dev/null)" = empty ]; then
          proven=1
        fi
        ;;
      herdr)
        target=$HERDR_TARGET
        if fm_backend_herdr_parse_target "$target" \
          && [ "$(fm_backend_herdr_server_running_state "$FM_BACKEND_HERDR_SESSION")" = running ]; then
          h_session=$FM_BACKEND_HERDR_SESSION
          h_pane=$FM_BACKEND_HERDR_PANE
          # One read carries both halves of the registered-identity proof: the
          # pane's agent must be claude, and any session binding it carries
          # must be claude's own - a foreign label or binding never delivers.
          agent_out=$(fm_backend_herdr_cli "$h_session" agent get "$h_pane" 2>/dev/null) || agent_out=
          if fm_backend_herdr_pane_owns_session "$h_session" "$h_pane" "$SESSION" \
            && [ "$(printf '%s' "$agent_out" | jq -r '.result.agent.agent // empty' 2>/dev/null)" = claude ] \
            && printf '%s' "$agent_out" | jq -er '(.result.agent.agent_session.agent // "claude") == "claude"' >/dev/null 2>&1 \
            && fm_harness_pid_alive "$SESSION" \
            && [ "$(fm_backend_herdr_busy_state "$target" 2>/dev/null)" = idle ] \
            && [ "$(fm_backend_herdr_rendered_busy_state "$target" claude 2>/dev/null)" = idle ] \
            && [ "$(fm_backend_composer_state herdr "$target" 2>/dev/null)" = empty ]; then
            proven=1
          fi
        fi
        ;;
    esac
  fi
  if [ "$proven" -eq 1 ] \
    && session_owned && [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ]; then
    if fm_operational_record_write "$STATE" watcher \
      'check: supervision-handoff - the host hand-back is still unacknowledged. Run bin/fm-wake-drain.sh, handle its queued work, and run its exact WAKE_ACK_REQUIRED command. This is automatic supervision, not a captain return.' message; then
      verdict=$(fm_backend_send_text_submit "$TRANSPORT" "$target" "$message" 2 0.2 0.2 2>/dev/null) || verdict=unconfirmed
    fi
  fi
  printf '%s\tretry\t%s\t%s\n' "$(date +%s)" "$TOKEN" "$verdict" >> "$LOG"
  if [ "$(wc -l < "$LOG")" -gt 200 ]; then
    tmp=$(mktemp "$LOG.XXXXXX") || return 0
    tail -100 "$LOG" > "$tmp" && mv -f "$tmp" "$LOG"
  fi
}

# Whether this owner keeps the home watched. An acknowledgement, or removing
# the opt-in, ends the acknowledged hand-back and continues in keep mode. The
# mid-turn sweep lasts only while its opt-in and the Claude host stay on.
owner_wanted() {
  session_owned && [ ! -e "$STATE/.afk" ] || return 1
  case "$MODE" in
    sweep)
      [ -e "$CONFIG/supervision-midturn-sweep" ] && fm_supervision_host_enabled "$CONFIG" claude
      return ;;
    ack)
      [ -e "$CONFIG/supervision-handoff-ack" ] && [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] && return 0
      MODE=keep ;;
  esac
  fm_supervision_needed "$STATE"
}

# Whether the arm's cycle ledger row records an actionable close. The arm
# writes that row as it ends, so a short wait covers the gap before it lands.
closed_on_a_wake() {  # <arm-pid>
  local tries=0 reason
  while [ "$tries" -lt 30 ]; do
    reason=$(awk -F '\t' -v arm="arm_pid=$1" '$1 == arm { r = $0 } END { print r }' "$STATE/.watch-cycle-exits.log" 2>/dev/null \
      | tr '\t' '\n' | sed -n 's/^reason=//p')
    case "$reason" in
      actionable-*) return 0 ;;
      '') ;;
      *) return 1 ;;
    esac
    sleep 0.1
    tries=$((tries + 1))
  done
  return 1
}

# Whether the current arm still runs as the process the record names, read in
# the same identity form the host records (_fm_engine_identity).
arm_alive() {
  fm_pid_alive "$ARM" && [ "$(_fm_engine_identity "$ARM")" = "$ARM_IDENTITY" ]
}

if [ "$MODE" = keep ]; then
  # Validate the arm the host left, only while the record still names it, and
  # only then publish this owner. An arm that already closed on a wake is
  # replaced like any later close; one that ended without a wake is left.
  IFS="$(printf '\t')" read -r ARM ARM_IDENTITY < "$LEFT" 2>/dev/null || { ARM=; exit 1; }
  [ "$ARM" = "$PREDECESSOR" ] && [ -n "$ARM_IDENTITY" ] || { ARM=; exit 1; }
  if ! arm_alive && ! closed_on_a_wake "$ARM"; then
    printf '%s\tkeep-left\t%s\n' "$(date +%s)" "$ARM" >> "$LOG"
    ARM=
    exit 1
  fi
  ARM_RECORDED=1
  READY_PRINTED=1
  publish_owner || exit 1
fi

NEXT_RETRY=$((SECONDS + RETRY))
while owner_wanted; do
  if [ -z "$ARM" ]; then
    # Replace only the arm the record still names; another owner took it over.
    [ -z "$PRED_IDENTITY" ] || left_names "$PREDECESSOR" "$PRED_IDENTITY" || exit 0
    ARM_IDENTITY=
    OUT=$(mktemp "$STATE/.supervision-handoff-arm.XXXXXX") || exit 1
    # The arm must survive both this owner and the original hook's process group.
    set -m
    FM_WATCH_PREDECESSOR_ARM_PID="$PREDECESSOR" nohup "$SCRIPT_DIR/fm-watch-arm.sh" > "$OUT" 2>&1 </dev/null &
    ARM=$!
    ARM_RECORDED=0
    LAUNCHED_AT=$SECONDS
    set +m
    deadline=$((SECONDS + ${FM_SUPERVISION_HOST_READY_TIMEOUT:-25}))
    while ! fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME" \
      || ! grep -Eq '^watcher: (started|attached) pid=[0-9]+' "$OUT"; do
      if ! fm_pid_alive "$ARM" || [ "$SECONDS" -ge "$deadline" ]; then
        kill -TERM "$ARM" 2>/dev/null || true
        wait "$ARM" 2>/dev/null || true
        exit 1
      fi
      sleep 0.2
    done
    ARM_IDENTITY=$(_fm_engine_identity "$ARM") || exit 1
    tmp=$(mktemp "$LEFT.XXXXXX") || exit 1
    printf '%s\t%s\n' "$ARM" "$ARM_IDENTITY" > "$tmp" && mv -f "$tmp" "$LEFT" || exit 1
    [ -f "$LEFT" ] && [ ! -L "$LEFT" ] \
      && [ "$(cat "$LEFT")" = "$ARM"$'\t'"$ARM_IDENTITY" ] || exit 1
    ARM_RECORDED=1
    if [ "$READY_PRINTED" -eq 0 ]; then
      grep -E -m1 '^watcher: (started|attached) pid=[0-9]+' "$OUT"
      READY_PRINTED=1
    fi
  fi
  while arm_alive; do
    owner_wanted || exit 0
    # Another owner took this arm over; it is no longer this owner's to keep.
    [ "$(cat "$LEFT" 2>/dev/null)" = "$ARM"$'\t'"$ARM_IDENTITY" ] || exit 0
    if [ "$MODE" = ack ] && [ "$SECONDS" -ge "$NEXT_RETRY" ]; then
      retry_delivery
      NEXT_RETRY=$((SECONDS + RETRY))
    fi
    sleep 1
  done
  wait "$ARM" 2>/dev/null || true
  # An acknowledgement that landed as the arm ended switches this decision to
  # keep mode, and a reason to stand down applies before any replacement.
  owner_wanted || exit 0
  # In keep mode only a cycle that closed on a wake is replaced. One stopped on
  # purpose (a secondmate sleep, an owner ending its cycle) or ended without a
  # recorded wake stays as it was, so this owner never undoes a deliberate stop.
  # An unacknowledged hand-back still replaces the arm the host stopped.
  if [ "$MODE" = keep ] && ! closed_on_a_wake "$ARM"; then
    printf '%s\tkeep-left\t%s\n' "$(date +%s)" "$ARM" >> "$LOG"
    ARM=
    exit 0
  fi
  # A replacement that closes at once, again and again, is not supervision:
  # stop replacing and leave the durable queue for the next park. The mid-turn
  # sweep exists to replace closes as fast as its checks produce them.
  if [ "$MODE" != sweep ] && [ -n "$LAUNCHED_AT" ] && [ $((SECONDS - LAUNCHED_AT)) -lt "$FAST_SECONDS" ]; then
    FAST=$((FAST + 1))
  else
    FAST=0
  fi
  PREDECESSOR=$ARM
  PRED_IDENTITY=$ARM_IDENTITY
  ARM=
  [ -z "$OUT" ] || rm -f "$OUT"
  OUT=
  [ "$MODE" = sweep ] || printf '%s\treplace\t%s\t%s\n' "$(date +%s)" "$MODE" "$PREDECESSOR" >> "$LOG"
  if [ "$FAST" -ge "$FAST_LIMIT" ]; then
    printf '%s\tkeep-stopped\t%s fast closes\n' "$(date +%s)" "$FAST" >> "$LOG"
    exit 1
  fi
done
