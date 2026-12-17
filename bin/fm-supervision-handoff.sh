#!/usr/bin/env bash
# fm-supervision-handoff.sh <token> <predecessor-arm-pid>
# fm-supervision-handoff.sh --keep <left-arm-pid>
# fm-supervision-handoff.sh --sweep <predecessor-arm-pid>
# fm-supervision-handoff.sh --recover <predecessor-arm-pid>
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
# left as it was and keeping ends (exit reason keep-left).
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
# Recover mode (--recover, from bin/fm-claude-resume-rearm.sh at a resume or
# reload session open): nothing owns this home's watcher cycle any more, so this
# owner adopts the arm .supervision-host-left names while it still runs, or
# starts one arm, which attaches to a watcher still beating, and records it
# there, then continues in keep mode. It decides and publishes
# itself under the auto-arm's owner lock, and leaves at once (exit reason
# already-owned) when a claim is open or another owner is live. On a home that
# opted out of the supervision host no later park would stop a keeper, so it
# leaves after that one arm, as the Stop hook's own handling successor is left.
#
# The session: every mode pins the process that held the session lock when it
# started. Claude Code's in-place /restart re-executes that process, which keeps
# its pid and start time but changes its command line, so a changed command line
# alone is still the same session while it names a harness.
#
# .supervision-handoff-owner records this process's pid and identity. The next
# host stops it before taking over the arm recorded in .supervision-host-left.
# Every exit, TERM included, leaves that verified arm for the next park, not a
# second arm.
#
# FM_HOME must name the home: the host passes the one it resolved, and this
# owner never guesses one. .supervision-handoff.log (bounded to its last 100
# rows past 200) holds replace and retry rows plus exactly one row for every
# exit, in either mode, once FM_HOME is known:
#   <epoch> exit <mode> owner=<pid> rc=<status> <reason>
# The reason is a token naming the check or event that ended this owner, with
# its identifying values (for example left-mismatch left=<arm> expected=<arm>,
# session-identity-unreadable session=<pid>, keep-left arm=<arm>, signal);
# unrecorded marks an exit no path named.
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
PENDING="$STATE/.supervision-handoff-pending"
OWNER="$STATE/.supervision-handoff-owner"
LEFT="$STATE/.supervision-host-left"
LOG="$STATE/.supervision-handoff.log"
MODE=ack
TOKEN=${1:-}
PREDECESSOR=${2:-}
case "$TOKEN" in
  --keep) MODE=keep; TOKEN= ;;
  --sweep) MODE=sweep; TOKEN= ;;
  --recover) MODE=recover; TOKEN= ;;
esac
ARM=
ARM_IDENTITY=
OUT=
ARM_RECORDED=0
WHY=
UNWANTED=

# One ledger row, with the ledger kept bounded.
log_row() {  # <row fields, tab-separated>
  local tmp
  printf '%s\t%s\n' "$(date +%s)" "$1" >> "$LOG" 2>/dev/null || return 0
  if [ "$(wc -l < "$LOG")" -gt 200 ]; then
    tmp=$(mktemp "$LOG.XXXXXX") || return 0
    tail -100 "$LOG" > "$tmp" && mv -f "$tmp" "$LOG"
  fi
}

# Exit, naming why: the EXIT trap writes that reason as this owner's one exit
# row, so a keeper that ends early is diagnosed from the ledger alone.
leave() {  # <status> <reason with identifying values>
  WHY=$2
  exit "$1"
}

# Whether .supervision-host-left names exactly this arm and identity.
left_names() {  # <arm-pid> <identity>
  [ -n "$2" ] && [ "$(cat "$LEFT" 2>/dev/null)" = "$1"$'\t'"$2" ]
}

# shellcheck disable=SC2329 # EXIT trap.
cleanup() {
  local status=$?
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
  log_row "exit	$MODE	owner=$$	rc=$status	${WHY:-unrecorded}"
}
trap cleanup EXIT
trap 'WHY=${WHY:-signal}; exit 0' TERM INT
[ "$MODE" != ack ] || case "$TOKEN" in ''|*[!A-Za-z0-9._-]*) leave 2 "usage: malformed token" ;; esac
case "$PREDECESSOR" in ''|*[!0-9]*) leave 2 "usage: malformed predecessor arm" ;; esac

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
fm_backend_source tmux || leave 1 "backend-unavailable backend=tmux"
# Delivery transport: only the pane identity the pane runtime injected is
# trusted, mirroring bin/fm-supervisor-target-lib.sh's discovery order. An
# explicit target variable is deliberately NOT honored - the handoff must
# never deliver to a pane another home or a stray environment configured.
TRANSPORT=
HERDR_TARGET=
if [ -n "${TMUX_PANE:-}" ]; then
  TRANSPORT=tmux
elif [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ] && [ -n "${HERDR_SESSION:-}" ]; then
  fm_backend_source herdr || leave 1 "backend-unavailable backend=herdr"
  TRANSPORT=herdr
  HERDR_TARGET="$HERDR_SESSION:$HERDR_PANE_ID"
fi
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
RETRY=${FM_SUPERVISION_HANDOFF_RETRY_SECONDS:-300}
case "$RETRY" in ''|0*|*[!0-9]*) RETRY=300 ;; esac
FAST_SECONDS=${FM_SUPERVISION_KEEP_FAST_SECONDS:-10}
case "$FAST_SECONDS" in ''|*[!0-9]*) FAST_SECONDS=10 ;; esac
FAST_LIMIT=${FM_SUPERVISION_KEEP_FAST_LIMIT:-5}
case "$FAST_LIMIT" in ''|0|*[!0-9]*) FAST_LIMIT=5 ;; esac
fm_session_lock_owned_by_self "$STATE" \
  || leave 1 "not-session-owner lock=$(sed -n '1p' "$STATE/.lock" 2>/dev/null | tr -cd '0-9')"
[ "$MODE" != ack ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || leave 1 "hand-back-unpending token=$TOKEN"
SESSION=$(cat "$STATE/.lock" 2>/dev/null) || leave 1 "session-lock-unreadable"
SESSION_ID=$(fm_pid_identity "$SESSION") && [ -n "$SESSION_ID" ] \
  || leave 1 "session-identity-unreadable session=$(printf '%s' "$SESSION" | tr -cd '0-9')"
SESSION_START=$(fm_pid_start_time "$SESSION") || SESSION_START=
LAUNCHED_AT=
FAST=0
PRED_IDENTITY=
READY_PRINTED=0
IDENTITY=$(fm_pid_identity "$$") || leave 1 "own-identity-unreadable"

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

# Whether the current arm still runs as the process the record names, read in
# the same identity form the host records (_fm_engine_identity).
arm_alive() {
  fm_pid_alive "$ARM" && [ "$(_fm_engine_identity "$ARM")" = "$ARM_IDENTITY" ]
}

case "$MODE" in
  keep) ;;
  recover)
    # Serialized with the Stop hook's claim and with another session open, so
    # two participants never both find the cycle unowned.
    tries=0
    while ! fm_lock_try_acquire "$STATE/.claude-autoarm.lock"; do
      [ "$tries" -lt 20 ] || leave 1 "already-owned: the auto-arm ledger is busy"
      sleep 0.02
      tries=$((tries + 1))
    done
    if fm_claude_cycle_owned "$STATE" "$GRACE"; then
      fm_lock_release "$STATE/.claude-autoarm.lock"
      leave 0 "already-owned"
    fi
    publish_owner; published=$?
    fm_lock_release "$STATE/.claude-autoarm.lock"
    [ "$published" -eq 0 ] || leave 1 "owner-unpublished"
    # A keeper that died leaves its arm running: keep that arm, since the next
    # park takes a cycle over only from the arm that owns its watcher.
    IFS="$(printf '\t')" read -r ARM ARM_IDENTITY 2>/dev/null < "$LEFT" || true
    if fm_supervision_host_enabled "$CONFIG" claude && [ -n "$ARM_IDENTITY" ] && arm_alive \
      && fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
      ARM_RECORDED=1
      READY_PRINTED=1
      MODE=keep
      printf 'watcher: attached pid=%s\n' "$FM_WATCHER_HEALTHY_PID"
    else
      ARM=
      ARM_IDENTITY=
    fi ;;
  *) publish_owner || leave 1 "owner-unpublished" ;;
esac

# Whether the pinned session still holds the home (header, The session).
session_owned() {
  local identity
  [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$SESSION" ] && fm_pid_alive "$SESSION" || return 1
  identity=$(fm_pid_identity "$SESSION" 2>/dev/null) && [ -n "$identity" ] || return 1
  [ "$identity" != "$SESSION_ID" ] || return 0
  [ -n "$SESSION_START" ] && [ "$(fm_pid_start_time "$SESSION" 2>/dev/null)" = "$SESSION_START" ] \
    && fm_harness_pid_alive "$SESSION" || return 1
  SESSION_ID=$identity
}

retry_delivery() {
  local pane_pid ancestor message verdict=deferred pgid tpgid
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
  log_row "retry	$TOKEN	$verdict"
}

# Whether this owner keeps the home watched. An acknowledgement, or removing
# the opt-in, ends the acknowledged hand-back and continues in keep mode. The
# mid-turn sweep lasts only while its opt-in and the Claude host stay on.
# Sets UNWANTED to the reason when it is not.
owner_wanted() {
  session_owned || { UNWANTED="session-ended session=$SESSION"; return 1; }
  [ ! -e "$STATE/.afk" ] || { UNWANTED="away"; return 1; }
  case "$MODE" in
    sweep)
      [ -e "$CONFIG/supervision-midturn-sweep" ] && fm_supervision_host_enabled "$CONFIG" claude && return 0
      UNWANTED="sweep-unwanted"
      return 1 ;;
    ack)
      [ -e "$CONFIG/supervision-handoff-ack" ] && [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] && return 0
      MODE=keep ;;
  esac
  fm_supervision_needed "$STATE" || { UNWANTED="supervision-unneeded"; return 1; }
}

# Whether the arm's cycle ledger row records an actionable close. The arm
# writes that row as it ends, so a short wait covers the gap before it lands.
closed_on_a_wake() {  # <arm-pid>
  local tries=0 reason
  while [ "$tries" -lt 30 ]; do
    reason=$(awk -F '\t' -v arm="arm_pid=$1" '$1 == arm { r = $0 } END { print r }' "$STATE/.watch-cycle-exits.log" 2>/dev/null \
      | tr '\t' '\n' | sed -n 's/^reason=//p')
    case "$reason" in
      # An arm that attached to a running watcher records that cycle's wake so.
      actionable-*|attached-delivered-wake) return 0 ;;
      '') ;;
      *) return 1 ;;
    esac
    sleep 0.1
    tries=$((tries + 1))
  done
  return 1
}

if [ "$MODE" = keep ]; then
  # Validate the arm the host left, only while the record still names it, and
  # only then publish this owner. An arm that already closed on a wake is
  # replaced like any later close; one that ended without a wake is left.
  IFS="$(printf '\t')" read -r ARM ARM_IDENTITY < "$LEFT" 2>/dev/null || { ARM=; leave 1 "left-unreadable"; }
  [ "$ARM" = "$PREDECESSOR" ] || { WHY="left-mismatch left=$ARM expected=$PREDECESSOR"; ARM=; exit 1; }
  [ -n "$ARM_IDENTITY" ] || { ARM=; leave 1 "left-unidentified arm=$PREDECESSOR"; }
  if ! arm_alive && ! closed_on_a_wake "$ARM"; then
    ARM=
    leave 1 "keep-left arm=$PREDECESSOR: it ended without a recorded wake"
  fi
  ARM_RECORDED=1
  READY_PRINTED=1
  publish_owner || leave 1 "owner-unpublished"
fi

NEXT_RETRY=$((SECONDS + RETRY))
while owner_wanted; do
  if [ -z "$ARM" ]; then
    # Replace only the arm the record still names; another owner took it over.
    [ -z "$PRED_IDENTITY" ] || left_names "$PREDECESSOR" "$PRED_IDENTITY" || leave 0 "taken-over arm=$PREDECESSOR"
    ARM_IDENTITY=
    OUT=$(mktemp "$STATE/.supervision-handoff-arm.XXXXXX") || leave 1 "replacement-unstarted predecessor=$PREDECESSOR"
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
        leave 1 "replacement-unverified arm=$ARM"
      fi
      sleep 0.2
    done
    ARM_IDENTITY=$(_fm_engine_identity "$ARM") || leave 1 "replacement-unidentified arm=$ARM"
    tmp=$(mktemp "$LEFT.XXXXXX") || leave 1 "replacement-unrecorded arm=$ARM"
    if ! printf '%s\t%s\n' "$ARM" "$ARM_IDENTITY" > "$tmp" || ! mv -f "$tmp" "$LEFT" \
      || [ ! -f "$LEFT" ] || [ -L "$LEFT" ] || [ "$(cat "$LEFT")" != "$ARM"$'\t'"$ARM_IDENTITY" ]; then
      leave 1 "replacement-unrecorded arm=$ARM"
    fi
    ARM_RECORDED=1
    if [ "$READY_PRINTED" -eq 0 ]; then
      grep -E -m1 '^watcher: (started|attached) pid=[0-9]+' "$OUT"
      READY_PRINTED=1
    fi
    if [ "$MODE" = recover ]; then
      fm_supervision_host_enabled "$CONFIG" claude || leave 0 "host-off arm=$ARM"
      MODE=keep
    fi
  fi
  while arm_alive; do
    owner_wanted || leave 0 "$UNWANTED"
    # Another owner took this arm over; it is no longer this owner's to keep.
    [ "$(cat "$LEFT" 2>/dev/null)" = "$ARM"$'\t'"$ARM_IDENTITY" ] || leave 0 "taken-over arm=$ARM"
    if [ "$MODE" = ack ] && [ "$SECONDS" -ge "$NEXT_RETRY" ]; then
      retry_delivery
      NEXT_RETRY=$((SECONDS + RETRY))
    fi
    sleep 1
  done
  wait "$ARM" 2>/dev/null || true
  # An acknowledgement that landed as the arm ended switches this decision to
  # keep mode, and a reason to stand down applies before any replacement.
  owner_wanted || leave 0 "$UNWANTED"
  # In keep mode only a cycle that closed on a wake is replaced. One stopped on
  # purpose (a secondmate sleep, an owner ending its cycle) or ended without a
  # recorded wake stays as it was, so this owner never undoes a deliberate stop.
  # An unacknowledged hand-back still replaces the arm the host stopped.
  if [ "$MODE" = keep ] && ! closed_on_a_wake "$ARM"; then
    WHY="keep-left arm=$ARM: it ended without a recorded wake"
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
  [ "$MODE" = sweep ] || log_row "replace	$MODE	$PREDECESSOR"
  [ "$FAST" -lt "$FAST_LIMIT" ] || leave 1 "keep-stopped after $FAST fast closes"
done
leave 0 "$UNWANTED"
