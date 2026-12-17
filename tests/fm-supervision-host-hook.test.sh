#!/usr/bin/env bash
# Behavior tests for the supervision host Claude Stop-hook re-arm, successor take-over, and hand-back
# (bin/fm-supervision-host.sh, docs/supervision-host.md). Shared fixtures live
# in tests/supervision-host-helpers.sh.
#
# The loop cases run the real host, arm, watcher, wake grant, drain, outcome
# store, and lease scripts in a fixture home. The host runs as a child of a fake
# harness (a bash symlink named "claude") whose pid is the home's session lock,
# and its engine is a stub named by FM_SUPERVISION_ENGINE_CLAUDE_BIN that does
# what a branch turn does through the same scripts, so the real argument
# construction, bounding, and reaping are exercised without a model. A real
# status append drives each wake through the real watcher.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"


test_main_only_close_after_handled_turn_restores_inherited_handling() {
  assert_main_only_close_after_handled_turn restore
  pass "host+hook: a main-only close after a handled turn restores inherited handling and rewakes main"
}


test_main_only_close_after_handled_turn_delivers_restore_failure() {
  assert_main_only_close_after_handled_turn refuse
  pass "host+hook: a refused inherited handling restore delivers a failure instead of silent success"
}


test_returned_driver_is_caught_attended() {
  assert_returned_driver_is_caught attended
  pass "host+hook: a driver returning to an idle worker is stale-handled while attended"
}


test_returned_driver_is_caught_away() {
  assert_returned_driver_is_caught away
  pass "host+hook: a driver returning to an idle worker is stale-handled while away"
}


test_lost_boundary_handoff() { assert_lost_handoff_keeps_watching boundary; }

test_lost_pass_through_handoff() { assert_lost_handoff_keeps_watching pass-through; }


# A close that turns main-only at its turn hands back through the same opt-in
# path and must keep its pass-through row too. The hand-back stops the successor
# this turn confirmed, and the owner replaces that stopped arm within its poll,
# so the live-watcher check waits for it.
test_acknowledged_handoff_at_the_turn_keeps_the_pass_through_row() {
  local home
  home=$(make_primary_home hook-turns-main-only-ack)
  : > "$home/config/supervision-handoff-ack"
  turn_main_only_at_second_offer "$home"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "ack turns-main-only: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "ack turns-main-only: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close was not accepted before it turned main-only"
  assert_rewoke_main "$home" "ack turns-main-only"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "ack turns-main-only: the close was not handed back for acknowledgement"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "ack turns-main-only: the hand-back dropped the pass-through row"
  wait_until 150 watcher_live "$home" || fail "ack turns-main-only: the hand-back left no watcher: $(cat "$home/state/.watch-cycle-exits.log")"
  stop_home_processes "$home"
  pass "host+hook: an acknowledged hand-back at the turn keeps its pass-through row"
}


# The transport fixture exercises the existing busy/composer/submit readers,
# not a Claude run: live continuation acceptance remains a documented limit.
test_handoff_retry_respects_the_receiving_pane() {
  local home doorbell record real_ps
  home=$(make_primary_home handoff-doorbell)
  real_ps=$(command -v ps)
  cat > "$home/fakebin/ps" <<SH
#!/usr/bin/env bash
if [ "\$1:\$2" = '-o:pgid=,tpgid=' ]; then
  if [ -f "\$FM_HOME/background-session" ]; then printf '77 88\\n'; else printf '77 77\\n'; fi
  exit 0
fi
exec "$real_ps" "\$@"
SH
  chmod +x "$home/fakebin/ps"
  : > "$home/config/supervision-handoff-ack"
  printf '❯ human draft\n' > "$home/screen"
  cat > "$home/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *'%77'*) ;; *) exit 1 ;; esac
case "$1:$*" in
  display-message:*'#{pane_pid}'*)
    if [ -f "$FM_HOME/foreign-pane" ]; then printf '999999\n'; else cat "$FM_HOME/state/.lock"; fi ;;
  display-message:*'#{cursor_y}'*) printf '0\n' ;;
  capture-pane:*) cat "$FM_HOME/screen" ;;
  send-keys:*) printf '%s\n' "$*" >> "$FM_HOME/submits" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$home/fakebin/tmux"
  TMUX_PANE=%77 FM_SUPERVISION_HANDOFF_RETRY_SECONDS=3 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "doorbell: no initial watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "doorbell: no hand-back"
  wait_until 150 grep -q 'retry' "$home/state/.supervision-handoff.log" || fail "doorbell: no retry"
  [ ! -s "$home/submits" ] || fail "doorbell: retry overwrote human input"
  printf '❯ \n' > "$home/screen"
  : > "$home/foreign-pane"
  # Observe a complete new retry while the pane does not own this session.
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "doorbell: no foreign-pane retry"
  [ ! -s "$home/submits" ] || fail "doorbell: retry reached another session's pane"
  rm "$home/foreign-pane"
  : > "$home/background-session"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "doorbell: no background-session retry"
  [ ! -s "$home/submits" ] || fail "doorbell: retry reached a different foreground conversation"
  rm "$home/background-session"
  wait_until 150 grep -q $'\tretry\t.*\tempty$' "$home/state/.supervision-handoff.log" \
    || fail "doorbell: the submit helper did not confirm the idle owning pane's retry"
  [ -s "$home/submits" ] || fail "doorbell: idle owning pane received no retry"
  assert_grep 'Enter' "$home/submits" "the retry must submit, not merely type"
  doorbell=$(grep -- '-l ' "$home/submits" | head -1)
  record=$(printf '%s\n' "$doorbell" | grep -o '/[^ ]*/operational-inbox/[^ ]*\.msg')
  [ -n "$record" ] && [ -f "$record" ] || fail "doorbell: no durable operational record"
  assert_grep 'watcher: check: supervision-handoff' "$record" "the retry must be operational watcher input"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "doorbell: submission was mistaken for acknowledgement"
  stop_home_processes "$home"
  pass "host+hook: hand-back retry submits only to the idle owning pane without replacing human input"
}


# The herdr transport twin of the tmux case above: the detached owner inherits
# HERDR_ENV/HERDR_PANE_ID/HERDR_SESSION from a Claude primary's pane and must
# reach that exact pane through the real herdr adapter - only after proving the
# pane's shell pid is an ancestor of the pinned session owner, the session is
# the pane's foreground group, the native agent state is not submit-busy, the
# rendered busy footer is idle, and the composer is empty. A typed draft, a
# foreign pane, a different foreground conversation, a working agent, or an
# unreachable server each defer without touching the queued check.
test_handoff_retry_reaches_the_receiving_herdr_pane() {
  local home doorbell record
  home=$(make_primary_home handoff-herdr-doorbell)
  : > "$home/config/supervision-handoff-ack"
  printf '❯ human draft\n' > "$home/screen"
  printf 'idle\n' > "$home/herdr-status"
  cat > "$home/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
lock_pid() { cat "$FM_HOME/state/.lock"; }
agent_status() { cat "$FM_HOME/herdr-status" 2>/dev/null || printf 'idle\n'; }
arg_value() { # <flag> <args...>
  local flag=$1
  shift
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "$flag" ]; then printf '%s\n' "$2"; return 0; fi
    shift
  done
  return 1
}
case "${1:-}" in
  status)
    if [ -e "$FM_HOME/server-down" ]; then printf '{"server":{"running":false}}\n'; else printf '{"server":{"running":true}}\n'; fi ;;
  agent)
    [ "${2:-}" = get ] || exit 1
    if [ -e "$FM_HOME/foreign-agent" ]; then label=pi; else label=claude; fi
    if [ -e "$FM_HOME/foreign-binding" ]; then binding=pi; else binding=claude; fi
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s","agent_session":{"agent":"%s"}}}}\n' "$label" "$(agent_status)" "$binding" ;;
  pane)
    case "${2:-}" in
      process-info)
        pane=$(arg_value --pane "$@") || exit 1
        if [ -e "$FM_HOME/foreign-pane" ]; then shell_pid=999999; else shell_pid=$(lock_pid); fi
        if [ -e "$FM_HOME/background-session" ]; then
          fg=999999
        else
          fg=$(ps -o pgid= -p "$(lock_pid)" 2>/dev/null | tr -d ' ')
        fi
        printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude"}]}}}\n' \
          "$pane" "$shell_pid" "$fg" "$(lock_pid)" ;;
      read) cat "$FM_HOME/screen" ;;
      send-text)
        # pane send-text <pane> <text> --session <s>
        shift 3
        text=$1
        printf 'send-text %s\n' "$text" >> "$FM_HOME/submits"
        printf '❯ %s\n' "$text" > "$FM_HOME/screen" ;;
      send-keys)
        # pane send-keys <pane> <key> --session <s>
        shift 3
        key=$1
        printf 'send-keys %s\n' "$key" >> "$FM_HOME/submits"
        case "$key" in
          enter)
            printf 'working\n' > "$FM_HOME/herdr-status"
            printf '❯ \n' > "$FM_HOME/screen" ;;
        esac ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$home/fakebin/herdr"
  HERDR_ENV=1 HERDR_PANE_ID=w1:p1 HERDR_SESSION=fm-lab-doorbell \
    FM_SUPERVISION_HANDOFF_RETRY_SECONDS=3 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "herdr doorbell: no initial watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "herdr doorbell: no hand-back"
  wait_until 150 grep -q 'retry' "$home/state/.supervision-handoff.log" || fail "herdr doorbell: no retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry overwrote human input"
  printf '❯ \n' > "$home/screen"
  : > "$home/foreign-pane"
  # Observe a complete new retry while the pane does not own this session.
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no foreign-pane retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached another session's pane"
  rm "$home/foreign-pane"
  : > "$home/background-session"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no background-session retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a different foreground conversation"
  rm "$home/background-session"
  : > "$home/foreign-agent"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no foreign-agent retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a foreign registered agent"
  rm "$home/foreign-agent"
  # All other delivery conditions pass: Claude, native/rendered idle, empty
  # composer, and the pinned foreground owner. Only its binding is foreign.
  : > "$home/foreign-binding"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no foreign-binding retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a foreign session binding"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "herdr doorbell: foreign binding consumed the pending check"
  rm "$home/foreign-binding"
  printf 'working\n' > "$home/herdr-status"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no working-agent retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a busy agent"
  printf 'idle\n' > "$home/herdr-status"
  # Native status is idle and the composer is empty; only the rendered footer
  # says Claude is generating. The intent requires this independent veto.
  printf 'Thinking… (esc to interrupt)\n❯ \n' > "$home/screen"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no rendered-busy retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a rendered-busy agent with native idle status"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "herdr doorbell: rendered busy consumed the pending check"
  printf '❯ \n' > "$home/screen"
  : > "$home/server-down"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no server-down retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached an unreadable pane"
  rm "$home/server-down"
  wait_until 150 grep -q $'\tretry\t.*\tempty$' "$home/state/.supervision-handoff.log" \
    || fail "herdr doorbell: the submit helper did not confirm the idle owning pane's retry"
  [ -s "$home/submits" ] || fail "herdr doorbell: idle owning pane received no retry"
  assert_grep 'enter' "$home/submits" "the retry must submit, not merely type"
  doorbell=$(grep 'send-text ' "$home/submits" | head -1)
  record=$(printf '%s\n' "$doorbell" | grep -o '/[^ ]*/operational-inbox/[^ ]*\.msg')
  [ -n "$record" ] && [ -f "$record" ] || fail "herdr doorbell: no durable operational record"
  assert_grep 'watcher: check: supervision-handoff' "$record" "the retry must be operational watcher input"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "herdr doorbell: submission was mistaken for acknowledgement"
  stop_home_processes "$home"
  pass "host+hook: hand-back retry submits only to the idle owning herdr pane without replacing human input"
}


# Close the confirmed handling watcher after the engine has acknowledged its
# wake but before its captain outcome returns to the host.
test_claude_stop_hook_restores_handoff_when_successor_closed_before_exit_to_main() {
  local home
  home=$(make_primary_home hook-successor-closed-before-return)
  ln -s "$ROOT/.agents" "$home/.agents"
  echo captain-close-before-return > "$home/stub-mode"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "closed successor: the Stop hook never started a watcher cycle"
  append_status "$home" 'first actionable wake'
  wait_until_deadline 60 hook_exited "$home" || fail "closed successor: the Stop hook did not finish: $(cat "$home/state/.supervision-host.log")"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the host must hand its captain outcome to main"
  expect_code 2 "$(cat "$home/hook.rc")" "the Stop hook must rewake main after the successor closed"
  assert_re '^(pending|announced):downtime:' "$home/state/.watcher-down" \
    "the closed handling successor must leave a deliverable downtime episode"
  pass "host+hook: a successor closed before exit_to_main does not suppress the branch-outcome rewake"
}


test_claude_stop_hook_restores_handoff_when_successor_closed_mid_engine_turn() {
  local home successor
  home=$(make_primary_home hook-successor-closed-before-outcome)
  ln -s "$ROOT/.agents" "$home/.agents"
  echo captain-held > "$home/stub-mode"
  mkfifo "$home/stub-release"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "closed successor: the Stop hook never started a watcher cycle"
  append_status "$home" 'first actionable wake'
  wait_until 600 test -s "$home/stub-ready" || fail "closed successor: the engine did not reach its hold: hook=$(cat "$home/hook.err" 2>/dev/null) host=$(cat "$home/state/.supervision-host.log" 2>/dev/null) mode=$(cat "$home/stub-mode" 2>/dev/null) engine=$(find "$home" -maxdepth 1 -name 'engine-call.*' -exec sh -c 'cat "$1"' _ {} \; 2>/dev/null) errors=$(cat "$home"/engine-errors.* 2>/dev/null)"
  successor=$(cat "$home/state/.watch.lock/pid")
  append_status "$home" 'wake while the engine is handling'
  wait_until 600 bash -c '! kill -0 "$1" 2>/dev/null' _ "$successor" \
    || fail "closed successor: its watcher did not close during the engine turn"
  FM_HOME="$home" bash -c '. "$1"; fm_recovery_marker_begin_handling "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$home/state/.watcher-down" \
    || fail "fixture: could not model the queued successor wake entering handling"
  assert_re '^pending:handling:' "$home/state/.watcher-down" \
    "fixture: the closed handling successor must leave the marker in handling before the host hands back"
  printf 'continue\n' > "$home/stub-release"
  wait_until_deadline 60 hook_exited "$home" || fail "closed successor: the Stop hook did not finish: $(cat "$home/state/.supervision-host.log")"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the host must hand its captain outcome to main"
  expect_code 2 "$(cat "$home/hook.rc")" "the Stop hook must rewake main after the successor closed"
  assert_re '^epoch=[0-9]+ owner_pid=[0-9]+ outcome=rewake ' "$home/state/.claude-autoarm-epoch" \
    "the hand-back must commit the rewake"
  assert_re '^(pending|announced):downtime:' "$home/state/.watcher-down" \
    "the closed handling successor must leave a deliverable downtime episode"
  pass "host+hook: a successor that closes during a held engine turn does not suppress the branch-outcome rewake"
}


test_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails() {
  assert_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails pending
  pass "host+hook: a refused hand-back becomes a delivered failure notice"
}


test_claude_stop_hook_notifies_when_closed_announced_successor_downtime_restore_fails() {
  assert_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails announced
  pass "host+hook: a refused hand-back on an announced handling marker becomes a delivered failure notice"
}


# The live failure (2026-09-27): a main-only pass-through confirmed a handling
# handoff before the close reached main's re-arm owner, so the Stop hook's
# rewake commit refused and it exited 0 in silence. An idle primary was never
# woken, and the detached successor's own later close reached no reader.
test_claude_stop_hook_delivers_a_main_only_pass_through() {
  local home
  home=$(make_primary_home hook-main-only)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook main-only: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "hook main-only: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "hook main-only"
  assert_re '^signal: .*demo.status' "$home/hook.err" "the rewake must carry the close"
  watcher_live "$home" || fail "hook main-only: the pass-through left no successor watcher"
  pass "host+hook: an attended main-only pass-through rewakes main and keeps its successor watcher"
}


# The live failure (2026-12-10): the main home is the checkout itself, so its
# Claude session names no FM_HOME. Every hand-back there launched the keeper
# without the home, the keeper exited at once, and each close reached main
# with the home reported unkept, 15 times out of 15, while homes launched
# with FM_HOME kept theirs.
test_pass_through_keeps_the_successor_when_the_session_names_no_home() {
  local home owner
  home=$(make_primary_home hook-keep-unnamed-home)
  : > "$home/hook.home-unnamed"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "unnamed home: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "unnamed home: the close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "unnamed home"
  assert_no_grep 'could not keep this home watched' "$home/hook.err" "unnamed home: the hand-back reported the home unkept"
  assert_re '	keep	arm=[0-9]+	owner=[0-9]+' "$home/state/.supervision-host.log" "unnamed home: the hand-back must keep its successor"
  owner=$(cut -f1 "$home/state/.supervision-handoff-owner" 2>/dev/null)
  if [ -z "$owner" ] || ! kill -0 "$owner" 2>/dev/null; then
    fail "unnamed home: no live keeper owns the successor"
  fi
  stop_home_processes "$home"
  pass "host+hook: a session that names no FM_HOME still keeps the successor its hand-back leaves"
}


# The live failure (2026-10-17): after the engine handled a routine wake, the
# host parked on the handling successor it started for that wake, and that
# successor never resurfaced a durable row appended later. Five captain inbox
# notes queued over half an hour reached the queue but woke no one until a
# stale close four hours later. A note queued while the host is parked on a
# handled wake's successor must rewake main.
test_claude_stop_hook_rewakes_main_for_an_inbox_note_after_a_handled_wake() {
  local home drained
  home=$(make_primary_home hook-inbox-after-handled)
  ln -s "$ROOT/.agents" "$home/.agents"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "inbox after handled: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until 600 handled_at_least "$home" 1 \
    || fail "inbox after handled: the routine wake was not handled on the engine: $(cat "$home/state/.supervision-host.log")"
  wait_until 150 watcher_live "$home" || fail "inbox after handled: the host is not parked on a live successor"
  sleep 2
  hook_exited "$home" && fail "fixture: the handled routine wake reached main: $(cat "$home/hook.err")"
  FM_HOME="$home" "$ROOT/bin/fm-inbox.sh" note "the captain sent this from Basecamp" >/dev/null \
    || fail "fixture: the inbox note was not saved and announced"
  assert_grep 'check: captain inbox note' "$home/state/.wake-queue" "fixture: the note queued no wake row"
  wait_until_deadline 60 hook_exited "$home" \
    || fail "inbox after handled: the queued inbox note never woke main: $(cat "$home/state/.supervision-host.log"; cat "$home/state/.watcher-down")"
  assert_rewoke_main "$home" "inbox after handled"
  assert_re '^check: rearm-resurface' "$home/hook.err" "the rewake must carry the recovery close for the queued note"
  [ "$(handled_count "$home")" -eq 1 ] || fail "inbox after handled: the engine took the main-only inbox close"
  drained=$(main_drain "$home")
  assert_contains "$drained" 'check: captain inbox note' "main's drain must present the queued inbox note"
  pass "host+hook: an inbox note queued while the host is parked on a handled wake's successor rewakes main"
}


# The live repro (2026-09-28): a quiet record live with no daemon flag parked a
# present Claude captain, whose worker's captain outcomes waited for a return.
# Through the real Stop hook the outcome now rewakes main, with no away note.
test_claude_stop_hook_rewakes_a_present_captain_beside_a_quiet_record() {
  local home drained
  home=$(make_primary_home hook-quiet-record)
  # This case runs an engine turn from the primary root, whose prompt reads the skills.
  ln -s "$ROOT/.agents" "$home/.agents"
  FM_HOME="$home" FM_AFK_MODE=quiet "$CONTRACT" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  echo captain > "$home/stub-mode"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook quiet: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'ready for review'
  wait_until_deadline 60 hook_exited "$home" || fail "hook quiet: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  assert_re '	handled	turn=[^	]*	posture=attended	' "$home/state/.supervision-host.log" "a quiet record must leave the host's turn attended"
  assert_rewoke_main "$home" "hook quiet"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the rewake must carry the captain outcome"
  assert_no_grep 'not a return' "$home/hook.err" "a present captain's rewake must not call itself away-posture supervision"
  drained=$(main_drain "$home")
  assert_contains "$drained" " ago] demo: stub escalated: " "main's drain must present the captain outcome beside a quiet record"
  pass "host+hook: a captain outcome beside a quiet record rewakes the present captain with no away note"
}


# The live failure (2026-11-17): an attended branch turn handled a finished
# scout's wake, recorded a captain outcome, and cleaned up that scout, the last
# task in flight. The host handed the outcome back, but the Stop hook read the
# vanished supervision need as nothing left to deliver and closed clean, so
# main heard of the outcome only when the captain asked.
test_claude_stop_hook_rewakes_main_once_for_an_outcome_that_ended_the_fleet() {
  local home
  home=$(make_primary_home hook-outcome-last-task)
  ln -s "$ROOT/.agents" "$home/.agents"
  echo captain-last > "$home/stub-mode"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "outcome ended the fleet: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'report ready'
  wait_until_deadline 60 hook_exited "$home" || fail "outcome ended the fleet: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  assert_absent "$home/state/demo.meta" "fixture: the branch turn left the task in flight"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the host must hand its captain outcome to main"
  assert_rewoke_main "$home" "outcome ended the fleet"
  main_drain "$home" > "$home/main-drain.out"
  assert_grep ' ago] demo: stub escalated: ' "$home/main-drain.out" "main's drain must present the captain outcome"
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "outcome ended the fleet: main's acknowledgement failed: $MAIN_ACK"
  turn_end "$home"
  wait_until_deadline 60 hook_exited "$home" || fail "outcome ended the fleet: main's next Stop hook never finished"
  expect_code 0 "$(cat "$home/hook.rc")" "main's next turn end must not rewake it for the same outcome: $(cat "$home/hook.err")"
  pass "host+hook: a captain outcome whose turn ended the last task in flight rewakes main once"
}


# Default-on for Claude (docs/configuration.md "Supervision host"): through the
# real Stop hook and mirror writer, a Claude primary home with no
# config/supervision-host runs the host at the default engine, mirrors the
# captain's dialog, and keeps a routine attended wake off main; a home with
# config/supervision-host-off runs the plain watcher arm, mirrors nothing, and every wake
# reaches main as the arm printed it.
test_claude_stop_hook_runs_the_host_without_the_file_and_off_opts_out() {
  local home first
  home=$(make_primary_home hook-default-on)
  ln -s "$ROOT/.agents" "$home/.agents"
  rm -f "$home/config/supervision-host"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "default-on: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  assert_grep 'watch the fleet for me' "$home/state/.host-mirror.jsonl" "a Claude home without the file must mirror the captain's dialog"
  append_status "$home" 'step one'
  wait_until_deadline 60 handled_at_least "$home" 1 \
    || fail "default-on: the wake was not handled on the engine: $(cat "$home/hook.err" 2>/dev/null; cat "$home/state/.supervision-host.log" 2>/dev/null)"
  first="$home/engine-call.1"
  assert_re '^arg=sonnet$' "$first" "a Claude home without the file must run the Claude engine at its default model"
  assert_re '^primary=claude$' "$first" "the engine must carry the Claude primary pin"
  assert_re '	handled	turn=[^	]*	posture=attended	' "$home/state/.supervision-host.log" "the ledger must record the attended turn"
  [ ! -s "$home/hook.rc" ] || fail "a routine attended wake on a Claude home without the file reached main: $(cat "$home/hook.err")"
  watcher_live "$home" || fail "default-on: the host is not parked on a live successor"
  : > "$home/session.stop"
  stop_home_processes "$home"

  home=$(make_primary_home hook-opted-out)
  : > "$home/config/supervision-host-off"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "off: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "off: the Stop hook never closed"
  assert_rewoke_main "$home" "off"
  assert_re '^signal: .*demo.status' "$home/hook.err" "off: the rewake must carry the arm's close"
  assert_no_re '^supervision-host' "$home/hook.err" "off: the close must reach main exactly as the arm printed it"
  assert_absent "$home/state/.supervision-host.log" "a home opted out by config/supervision-host-off must never run the host"
  assert_absent "$home/state/.host-mirror.jsonl" "a home opted out by config/supervision-host-off must mirror nothing"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "a home opted out by config/supervision-host-off ran an engine turn"
  : > "$home/session.stop"
  stop_home_processes "$home"
  pass "host+hook: a Claude home without config/supervision-host runs the host at the default engine, and an off file restores the plain arm"
}


test_claude_stop_hook_delivers_a_close_that_turns_main_only_at_its_turn() {
  local home arm
  home=$(make_primary_home hook-turns-main-only)
  turn_main_only_at_second_offer "$home"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook turns-main-only: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "hook turns-main-only: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close was not accepted before it turned main-only"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "hook turns-main-only: the engine ran on a stale offer"
  assert_rewoke_main "$home" "hook turns-main-only"
  # The fixture's decision lands after the successor started, so the one-shot
  # successor closes on it, on a slow runner before a liveness check could run
  # (issue 8516). That close is the proof the successor was left watching.
  arm=$(cut -f1 "$home/state/.supervision-host-left" 2>/dev/null) || arm=
  [ -n "$arm" ] || fail "hook turns-main-only: the pass-through left no successor watcher"
  wait_until 150 grep -q "^arm_pid=$arm	.*	reason=actionable-signal	" "$home/state/.watch-cycle-exits.log" \
    || fail "hook turns-main-only: the pass-through left no successor watcher: $(cat "$home/state/.watch-cycle-exits.log" 2>/dev/null)"
  pass "host+hook: a close that turns main-only at its turn rewakes main and leaves a successor watcher that catches the next event"
}


# The successor a close that turns main-only at its turn leaves for main
# outlives the Stop hook's process group teardown, like the pass-through's.
test_successor_left_at_the_turn_survives_the_hook_process_group_teardown() {
  local home watcher
  home=$(make_primary_home hook-turns-main-only-teardown)
  turn_main_only_at_second_offer "$home" quiet
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "at-turn teardown: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "at-turn teardown: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close was not accepted before it turned main-only"
  assert_rewoke_main "$home" "at-turn teardown"
  watcher=$(cat "$home/state/.watch.lock/pid")
  kill -TERM -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  sleep 2
  kill -0 "$watcher" 2>/dev/null || fail "at-turn teardown: the successor watcher (pid $watcher) did not survive the hook's process group teardown"
  stop_home_processes "$home"
  pass "host+hook: the successor a close that turns main-only at its turn leaves for main survives the hook's process group teardown"
}


# If the at-turn hand-back cannot publish downtime, the healthy successor
# cannot turn that undelivered close into a silent Stop-hook success.
test_claude_stop_hook_notifies_when_at_turn_downtime_write_fails() {
  local home real_mktemp
  home=$(make_primary_home hook-turns-main-only-write-fails)
  turn_main_only_at_second_offer "$home"
  real_mktemp=$(command -v mktemp)
  cat > "$home/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'/state/.watcher-down.tmp.'*)
    [ "\$(cat "\$FM_HOME/offer-count" 2>/dev/null)" != 2 ] || exit 1 ;;
esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$home/fakebin/mktemp"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook write failure: no watcher started"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "hook write failure: the Stop hook did not finish"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close did not turn main-only at its turn"
  assert_re 'pass-through[[:space:]]+downtime-unrestored' "$home/state/.supervision-host.log" "fixture: downtime publication did not fail"
  assert_re '^(pending|announced):handling:' "$home/state/.watcher-down" "fixture: the marker unexpectedly became downtime"
  expect_code 2 "$(cat "$home/hook.rc")" "the Stop hook must notify main instead of dropping the close"
  assert_grep 'firstmate watcher auto-arm FAILED' "$home/hook.err" "main must receive the failure notification"
  assert_re 'outcome=failed ' "$home/state/.claude-autoarm-epoch" "the failure must be committed"
  pass "host+hook: failed at-turn downtime write notifies main despite a healthy successor"
}


# The successor a pass-through leaves closes while main's rewoken turn is still
# running, so no arm is attached to read it. Without the acknowledged hand-back
# opt-in, a replacement cycle must still keep the home watched (a lost
# hand-back must never leave it unwatched), and the next turn end must take
# that replacement over and deliver the close exactly once.
test_successor_close_during_main_turn_is_delivered_at_the_next_turn_end() {
  local home successor replacement drained
  home=$(make_primary_home hook-successor-close)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "successor close: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "successor close: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "successor close (first)"
  successor=$(cat "$home/state/.watch.lock/pid")
  main_drain "$home" >/dev/null
  append_status "$home" 'which region?' needs-decision
  wait_until_deadline 60 bash -c '! kill -0 "$1" 2>/dev/null' _ "$successor" || fail "fixture: the successor did not close on the later decision"
  wait_until 150 watcher_live "$home" \
    || fail "successor close: the closed successor left the home unwatched: $(cat "$home/state/.watch-cycle-exits.log" 2>/dev/null)"
  replacement=$(cat "$home/state/.watch.lock/pid")
  [ "$replacement" != "$successor" ] || fail "fixture: the watcher lock still names the closed successor"
  [ "$(home_arms "$home" | grep -c .)" -eq 1 ] \
    || fail "successor close: the replacement must be the home's only arm:"$'\n'"$(home_arms "$home")"
  [ ! -e "$home/state/.supervision-handoff-pending" ] || fail "the absent opt-in queued a hand-back receipt"
  # The replacement marks the closed cycle's row once it confirms its watcher.
  wait_until 100 bash -c '! grep -q "successor=none" "$1"' _ "$home/state/.watch-cycle-exits.log" \
    || fail "successor close: an actionable close recorded no successor: $(cat "$home/state/.watch-cycle-exits.log")"
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "successor close: main's acknowledgement failed: $MAIN_ACK"
  turn_end "$home"
  wait_until_deadline 60 hook_exited "$home" || fail "successor close: the next turn end never closed: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "successor close (next turn end)"
  drained=$(main_drain "$home")
  assert_contains "$drained" 'which region?' "the successor's close must reach main's drain"
  [ "$(printf '%s\n' "$drained" | grep -c "$(printf '\tsignal\tdemo.status\t')")" -eq 1 ] \
    || fail "successor close: the close must be presented as exactly one wake:"$'\n'"$drained"
  watcher_live "$home" || fail "successor close: the next turn end left no watcher"
  [ "$(home_arms "$home" | grep -c .)" -eq 1 ] \
    || fail "successor close: the next turn end must leave exactly one arm:"$'\n'"$(home_arms "$home")"
  stop_home_processes "$home"
  pass "host+hook: a successor close during main's turn keeps the home watched and is delivered at the next turn end"
}


# A turn end that lands while the successor has just closed, before or during
# the replacement's launch, must still leave one cycle and deliver the close
# once: the next park stops the keeper, which never leaves an unrecorded
# replacement behind, then takes over whatever the record names.
test_turn_end_racing_a_successor_replacement_leaves_one_cycle() {
  local home drained
  home=$(make_primary_home hook-keep-race)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "keep race: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "keep race: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "keep race (first)"
  main_drain "$home" >/dev/null
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "keep race: main's acknowledgement failed: $MAIN_ACK"
  append_status "$home" 'which region?' needs-decision
  turn_end "$home"
  wait_until_deadline 60 hook_exited "$home" || fail "keep race: the turn end never delivered the close: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "keep race (turn end)"
  drained=$(main_drain "$home")
  assert_contains "$drained" 'which region?' "keep race: the racing close must reach main's drain"
  [ "$(printf '%s\n' "$drained" | grep -c "$(printf '\tsignal\tdemo.status\t')")" -eq 1 ] \
    || fail "keep race: the close must be presented as exactly one wake:"$'\n'"$drained"
  sleep 2
  watcher_live "$home" || fail "keep race: the turn end left no watcher"
  [ "$(home_arms "$home" | grep -c .)" -eq 1 ] \
    || fail "keep race: the turn end must leave exactly one arm:"$'\n'"$(home_arms "$home")"
  stop_home_processes "$home"
  pass "host+hook: a turn end racing a successor replacement leaves one cycle and delivers the close once"
}


# A kept cycle that closes at once, again and again, is not supervision: the
# keeper stops replacing it after the configured number of fast closes and
# leaves the durable queue for the next park.
test_keeper_stops_replacing_after_repeated_fast_closes() {
  local home i watcher
  home=$(make_primary_home hook-keep-fast)
  FM_SUPERVISION_KEEP_FAST_SECONDS=600 FM_SUPERVISION_KEEP_FAST_LIMIT=2 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "keep fast: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "keep fast: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "keep fast"
  for i in 1 2 3; do
    watcher=$(cat "$home/state/.watch.lock/pid")
    append_status "$home" "decision $i?" needs-decision
    wait_until_deadline 60 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: cycle $i did not close on its event"
    [ "$i" -eq 3 ] && break
    wait_until 600 bash -c 'n=$(grep -c "	replace	" "$1" 2>/dev/null); [ "${n:-0}" -ge "$2" ]' _ "$home/state/.supervision-handoff.log" "$i" \
      || fail "keep fast: close $i was not replaced: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
    wait_until 300 watcher_live "$home" || fail "keep fast: the replacement for close $i never ran: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  done
  wait_until 100 grep -q 'keep-stopped' "$home/state/.supervision-handoff.log" \
    || fail "keep fast: repeated fast closes did not stop the keeper: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  wait_until 50 bash -c '[ ! -e "$1" ]' _ "$home/state/.supervision-handoff-owner" || fail "keep fast: the stopped keeper left its owner record"
  sleep 2
  ! watcher_live "$home" || fail "keep fast: the keeper replaced a cycle after it stopped"
  assert_grep 'demo.status' "$home/state/.wake-queue" "keep fast: the last close must stay queued for the next park"
  stop_home_processes "$home"
  pass "host+hook: the keeper stops replacing a cycle that keeps closing at once and leaves the queue for the next park"
}


# A cycle stopped on purpose (a secondmate sleep, an owner ending its cycle) is
# not a close to replace: the keeper stands down and leaves the home stopped.
test_keeper_leaves_a_deliberately_stopped_cycle_stopped() {
  local home
  home=$(make_primary_home hook-keep-deliberate-stop)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "keep stop: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "keep stop: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "keep stop"
  wait_until 50 test -s "$home/state/.supervision-handoff-owner" || fail "fixture: the hand-back left no keeper"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$home/bin/fm-watch-arm.sh" --stop > "$home/stop.out" 2>&1 || fail "fixture: the deliberate stop failed: $(cat "$home/stop.out")"
  assert_grep 'watcher: stopped pid=' "$home/stop.out" "fixture: the deliberate stop found no watcher"
  wait_until 100 bash -c '[ ! -e "$1" ]' _ "$home/state/.supervision-handoff-owner" \
    || fail "keep stop: the keeper outlived a deliberate stop of its cycle: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  sleep 2
  ! watcher_live "$home" || fail "keep stop: the keeper replaced a cycle that was stopped on purpose"
  stop_home_processes "$home"
  pass "host+hook: the keeper leaves a cycle stopped on purpose stopped"
}


# A keeper started on a left arm that already ended: one that closed on a wake
# is replaced before the keeper publishes itself, one that ended without a
# wake is left and the keeper never claims it.
start_keeper_on_ended_arm() {  # <home> <ledger reason> [keeper arm argument]
  local home=$1 dead
  sleep 0 &
  dead=$!
  wait "$dead" 2>/dev/null || true
  printf '%s\tlinux-starttime=1 cmdline-hex=00\n' "$dead" > "$home/state/.supervision-host-left"
  printf 'arm_pid=%s\twatcher_pid=1\torigin=started\tstarted_at=1\tended_at=2\texit_code=0\tsignal=none\treason=%s\tbeacon_age=1\tlock_before=\tlock_after=\tsuccessor=none\n' \
    "$dead" "$2" >> "$home/state/.watch-cycle-exits.log"
  append_status "$home" 'work under way'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    PATH="$home/fakebin:$PATH" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "$$" >> "$FM_HOME/claude-pids"
      "$FM_HOME/bin/fm-supervision-handoff.sh" --keep "$1" > "$FM_HOME/keeper.out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/keeper.pid"
      wait "$!"
      printf "%s\n" "$?" > "$FM_HOME/keeper.rc"
      while [ ! -e "$FM_HOME/session.stop" ] && kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null; do sleep 0.2; done
    ' _ "${3:-$dead}" > /dev/null 2>> "$home/claude.err" &
  printf '%s\n' "$dead"
}

test_keeper_replaces_an_arm_that_closed_on_a_wake_before_adoption() {
  local home dead keeper
  home=$(make_primary_home hook-keep-closed-first)
  dead=$(start_keeper_on_ended_arm "$home" actionable-signal)
  wait_until 300 watcher_live "$home" \
    || fail "keep first: the keeper did not replace an arm that closed on a wake before it adopted it: $(cat "$home/state/.supervision-handoff.log" "$home/keeper.out" "$home/keeper.rc" 2>/dev/null)"
  wait_until 300 bash -c 'next=$(cut -f1 "$1" 2>/dev/null); [ -n "$next" ] && [ "$next" != "$2" ] && kill -0 "$next" 2>/dev/null' \
    _ "$home/state/.supervision-host-left" "$dead" \
    || fail "keep first: the replacement is not recorded for the next park: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  keeper=$(cat "$home/keeper.pid")
  if [ "$(cut -f1 "$home/state/.supervision-handoff-owner" 2>/dev/null)" != "$keeper" ] || ! kill -0 "$keeper" 2>/dev/null; then
    fail "keep first: the live keeper did not publish its owner record"
  fi
  : > "$home/session.stop"
  stop_home_processes "$home"
  pass "host+hook: the keeper replaces a left arm that closed on a wake before it adopted it"
}

test_keeper_never_claims_an_arm_that_ended_without_a_wake() {
  local home dead
  home=$(make_primary_home hook-keep-ended-first)
  dead=$(start_keeper_on_ended_arm "$home" stopped)
  wait_until 300 test -s "$home/keeper.rc" || fail "keep ended: the keeper kept running on an arm that ended without a wake"
  [ "$(cat "$home/keeper.rc")" -ne 0 ] || fail "keep ended: the keeper reported keeping an arm that ended without a wake"
  assert_absent "$home/state/.supervision-handoff-owner" "keep ended: the keeper published an owner record for an arm it did not keep"
  assert_keeper_exit_row "$home" "$(cat "$home/keeper.pid")" 1 "keep-left arm=$dead" "keep ended"
  ! watcher_live "$home" || fail "keep ended: the keeper replaced an arm that ended without a wake"
  : > "$home/session.stop"
  stop_home_processes "$home"
  pass "host+hook: the keeper never claims a left arm that ended without a wake"
}


# A keeper started on one arm whose left record already names another (a
# later owner rewrote it first) claims neither, and its exit row names both.
test_keeper_logs_a_left_record_that_names_another_arm() {
  local home dead
  home=$(make_primary_home hook-keep-left-mismatch)
  dead=$(start_keeper_on_ended_arm "$home" actionable-signal 4194303)
  wait_until 300 test -s "$home/keeper.rc" || fail "keep mismatch: the keeper kept running on a record naming another arm"
  [ "$(cat "$home/keeper.rc")" -ne 0 ] || fail "keep mismatch: the keeper reported keeping an arm its record does not name"
  assert_absent "$home/state/.supervision-handoff-owner" "keep mismatch: the keeper published an owner record"
  assert_keeper_exit_row "$home" "$(cat "$home/keeper.pid")" 1 "left-mismatch left=$dead expected=4194303" "keep mismatch"
  ! watcher_live "$home" || fail "keep mismatch: the keeper replaced an arm its record does not name"
  : > "$home/session.stop"
  stop_home_processes "$home"
  pass "host+hook: a keeper whose left record names another arm claims nothing and logs both arms"
}


# The keeper stands down once the session no longer owns the home, leaving the
# cycle it kept as is for whoever owns supervision next.
test_keeper_stands_down_when_the_session_ends() {
  local home watcher keeper
  home=$(make_primary_home hook-keep-session-ends)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "keep session: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "keep session: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "keep session"
  [ -s "$home/state/.supervision-handoff-owner" ] || fail "fixture: the hand-back left no keeper"
  watcher=$(cat "$home/state/.watch.lock/pid")
  keeper=$(cut -f1 "$home/state/.supervision-handoff-owner")
  : > "$home/session.stop"
  wait_until 100 bash -c '[ ! -e "$1" ]' _ "$home/state/.supervision-handoff-owner" \
    || fail "keep session: the keeper outlived the session that owned the home"
  kill -0 "$watcher" 2>/dev/null || fail "keep session: the keeper tore down the cycle it kept"
  assert_keeper_exit_row "$home" "$keeper" 0 "session-ended session=[0-9]+" "keep session"
  stop_home_processes "$home"
  pass "host+hook: the keeper stands down when the session ends and leaves the kept cycle as is"
}


# Claude Code's /restart re-executes the primary in place and drops the pending
# rewake: the same pid and start time, another command line, and no turn. The
# keeper must still know its session, so a later close is replaced with no
# primary turn at all, and the next turn end still takes over one cycle.
test_keeper_outlives_an_in_place_re_exec_of_the_session() {
  local home keeper watcher
  home=$(make_primary_home hook-keep-reexec)
  printf 'project=demo\nwindow=fm-other\nharness=claude\n' > "$home/state/other.meta"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "re-exec: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "re-exec: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "re-exec"
  keeper=$(cut -f1 "$home/state/.supervision-handoff-owner" 2>/dev/null)
  [ -n "$keeper" ] || fail "fixture: the hand-back left no keeper"
  watcher=$(cat "$home/state/.watch.lock/pid")
  reexec_session "$home"
  # No drain, acknowledgement, or turn follows the re-exec.
  sleep 3
  kill -0 "$keeper" 2>/dev/null || fail "re-exec: the keeper read the re-executed session as ended: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  printf 'working [at=%s]: another event\n' "$(date +%s)" >> "$home/state/other.status"
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: the successor never closed on the later event"
  wait_until 300 watcher_live "$home" || fail "re-exec: a close after the re-exec left the home unwatched: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  assert_grep 'other.status' "$home/state/.wake-queue" "re-exec: the later event must stay queued for main"
  turn_end "$home"
  wait_until 250 host_owns_the_only_cycle "$home" || fail "re-exec: the next turn end did not take over exactly one cycle"
  ! kill -0 "$keeper" 2>/dev/null || fail "re-exec: the keeper outlived the next park's take-over"
  stop_home_processes "$home"
  pass "host+hook: the keeper outlives an in-place re-exec and replaces a close without a primary turn"
}


# The usual order: /restart lands while the Stop hook is parked, and the close
# arrives later, at a session that can no longer receive the rewake.
test_restart_under_a_parked_hook_keeps_the_home_watched() {
  local home watcher owner
  home=$(make_primary_home hook-park-reexec)
  printf 'project=demo\nwindow=fm-other\nharness=claude\n' > "$home/state/other.meta"
  : > "$home/hook.detached"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 host_owns_the_only_cycle "$home" || fail "parked re-exec: the Stop hook never owned a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  reexec_session "$home"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "parked re-exec: the close never ended the parked hook: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_re '	keep	arm=[0-9]+	owner=[0-9]+' "$home/state/.supervision-host.log" "parked re-exec: the hand-back left no keeper"
  owner=$(cut -f1 "$home/state/.supervision-handoff-owner" 2>/dev/null)
  [ -n "$owner" ] || fail "parked re-exec: the hand-back published no keeper"
  watcher_live "$home" || fail "parked re-exec: the hand-back left the home unwatched: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  watcher=$(cat "$home/state/.watch.lock/pid")
  printf 'working [at=%s]: another event\n' "$(date +%s)" >> "$home/state/other.status"
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: the successor never closed on the later event"
  wait_until 300 watcher_live "$home" || fail "parked re-exec: a later close left the home unwatched: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  turn_end "$home"
  wait_until 250 host_owns_the_only_cycle "$home" || fail "parked re-exec: the next turn end did not take over exactly one cycle"
  stop_home_processes "$home"
  pass "host+hook: a session re-executed under its parked hook stays watched through later closes without a turn"
}


# Kill the parked Stop hook and everything it runs, as a session that loses its
# hooks does, leaving an open claim whose owner is gone and no watcher.
kill_parked_hook() {  # <home>
  local home=$1 watcher
  watcher=$(cat "$home/state/.watch.lock/pid")
  kill -KILL -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  wait_until_deadline 30 hook_exited "$home" || fail "fixture: the killed hook never exited"
  ! kill -0 "$watcher" 2>/dev/null || kill -KILL "$watcher" 2>/dev/null || true
  wait_until 50 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: the watcher survived its hook"
  assert_re ' outcome=arming ' "$home/state/.claude-autoarm-epoch" "fixture: the dead hook's claim must still read as arming"
}

# A resume or reload in the process that already holds the lock used to stay
# silent whatever had become of its supervision. It must restart a broken cycle
# with no turn, replace that cycle's later closes, and leave exactly one cycle
# to the next turn end.
assert_session_open_rearms() {  # <resume|reload> <home-name> [re-exec]
  local source=$1 home watcher
  home=$(make_primary_home "$2")
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "$2: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  kill_parked_hook "$home"
  [ -z "${3:-}" ] || reexec_session "$home"
  session_opens "$home" "$source"
  watcher_live "$home" || fail "$2: a $source with a broken cycle left the home unwatched: $(cat "$home/sessionstart.out" "$home/state/.supervision-handoff.log" 2>/dev/null)"
  assert_grep 'bin/fm-wake-drain.sh' "$home/sessionstart.out" "$2: the session must be told to drain what the gap queued"
  assert_not_contains "$(cat "$home/sessionstart.out")" 'bin/fm-session-start.sh' "$2: the lock holder must not be asked to start the session again"
  watcher=$(cat "$home/state/.watch.lock/pid")
  append_status "$home" 'which export format?' needs-decision
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: the recovered cycle never closed on the event"
  wait_until 300 watcher_live "$home" || fail "$2: the recovered cycle was not replaced after it closed: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  assert_grep 'demo.status' "$home/state/.wake-queue" "$2: the event must stay queued for main"
  turn_end "$home"
  wait_until 250 host_owns_the_only_cycle "$home" || fail "$2: the next turn end did not take over exactly one cycle"
  stop_home_processes "$home"
}

test_resume_rearms_a_broken_cycle() {
  assert_session_open_rearms resume hook-resume-rearm
  assert_session_open_rearms reload hook-resume-rearm-reexec re-exec
  pass "host+hook: a resume or reload that still holds the lock restarts a broken watcher cycle without a turn"
}

# The auto-arm micro-mutex is held only for a few ledger operations. A hold that
# opens no claim and overlaps the recovery owner's first attempt must delay the
# take-over, not abandon it. The hold's pid record is a FIFO, so its write
# returns exactly when the owner reads it while contending, and the hold ends
# right after.
test_resume_rearms_through_a_brief_mutex_hold() {
  local home lock holder hold
  home=$(make_primary_home hook-resume-mutex)
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "mutex: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  kill_parked_hook "$home"
  lock="$home/state/.claude-autoarm.lock"
  rm -rf "$lock"
  sleep 120 &
  holder=$!
  mkdir "$lock"
  mkfifo "$lock/pid"
  { printf '%s\n' "$holder" > "$lock/pid"; rm -rf "$lock"; } &
  hold=$!
  session_opens "$home" resume
  if kill -0 "$hold" 2>/dev/null; then
    kill "$hold" "$holder" 2>/dev/null || true
    fail "fixture: the recovery owner never contended for the held mutex: $(cat "$home/sessionstart.out" "$home/state/.supervision-handoff.log" 2>/dev/null)"
  fi
  kill "$holder" 2>/dev/null || true
  wait "$holder" "$hold" 2>/dev/null || true
  watcher_live "$home" || fail "mutex: a brief mutex hold left the home unwatched: $(cat "$home/sessionstart.out" "$home/state/.supervision-handoff.log" 2>/dev/null)"
  assert_grep 'it is running and kept again' "$home/sessionstart.out" "mutex: the session must be told the cycle was restarted"
  stop_home_processes "$home"
  pass "host+hook: a resume restarts a broken cycle through a brief hold of the auto-arm mutex"
}

# The park's own bound stops the watcher and rewakes main. When that rewake is
# dropped nothing is left watching, with the claim finished rather than broken,
# and the resume must restart the cycle without consuming the boundary record.
test_resume_rearms_after_a_dropped_boundary_rewake() {
  local home out
  home=$(make_primary_home hook-resume-boundary)
  FM_SUPERVISION_HOST_PARK_SECONDS=15 start_hook_session "$home"
  turn_end "$home"
  wait_until_deadline 90 hook_exited "$home" || fail "boundary: the park never ended: $(cat "$home/state/.supervision-host.log" 2>/dev/null)"
  assert_re '	boundary	after [0-9]+s$' "$home/state/.supervision-host.log" "fixture: the park did not end at its bound"
  ! watcher_live "$home" || fail "fixture: the boundary left a watcher running"
  reexec_session "$home"
  session_opens "$home" resume
  watcher_live "$home" || fail "boundary: the resume left the home unwatched: $(cat "$home/sessionstart.out" "$home/state/.supervision-handoff.log" 2>/dev/null)"
  out=$(main_drain "$home")
  [ "$(printf '%s\n' "$out" | grep -c '^BOUNDARY PENDING (')" -eq 1 ] || fail "boundary: the owner's next drain must present the boundary once: $out"
  assert_absent "$home/state/.supervision-boundary-pending" "boundary: the presented record must be removed"
  stop_home_processes "$home"
  pass "host+hook: a resume restarts the cycle a dropped boundary rewake left unwatched and keeps its record"
}

# An owner over a watcher that stopped beating is not healthy, but a second
# cycle would not help: the watcher lock is held. The session is told instead.
test_resume_reports_an_owned_watcher_that_stopped_beating() {
  local home watcher arms
  home=$(make_primary_home hook-resume-hung)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hung: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "hung: the close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  watcher=$(cat "$home/state/.watch.lock/pid")
  arms=$(home_arms "$home")
  kill -STOP "$watcher"
  touch -t 202001010000 "$home/state/.last-watcher-beat"
  session_opens "$home" resume
  kill -CONT "$watcher"
  assert_grep 'has stopped reporting' "$home/sessionstart.out" "hung: the session must be told its watcher stopped beating"
  [ "$(home_arms "$home")" = "$arms" ] || fail "hung: the resume started a second arm"
  stop_home_processes "$home"
  pass "host+hook: a resume reports an owned watcher that stopped beating and starts no second cycle"
}

# A watcher whose arm and hook are gone is still beating but nothing would
# replace it. The resume adopts that cycle instead of starting a second one,
# and its next close is replaced.
test_resume_adopts_a_watcher_nothing_owns() {
  local home watcher
  home=$(make_primary_home hook-resume-orphan)
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "orphan: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  watcher=$(cat "$home/state/.watch.lock/pid")
  local pid
  for pid in $(ps -A -o pid= -o pgid= | awk -v group="$(cat "$home/hook.pgid")" -v keep="$watcher" '$2 == group && $1 != keep { print $1 }'); do
    kill -KILL "$pid" 2>/dev/null || true
  done
  wait_until_deadline 30 hook_exited "$home" || fail "fixture: the killed hook never exited"
  kill -0 "$watcher" 2>/dev/null || fail "fixture: the watcher did not outlive its arm"
  session_opens "$home" resume
  [ "$(cat "$home/state/.watch.lock/pid")" = "$watcher" ] || fail "orphan: the resume replaced a live watcher instead of adopting it"
  append_status "$home" 'which export format?' needs-decision
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: the adopted cycle never closed on the event"
  wait_until 300 watcher_live "$home" || fail "orphan: the adopted cycle was not replaced after it closed: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  stop_home_processes "$home"
  pass "host+hook: a resume adopts a live watcher whose owner is gone and replaces its next close"
}

# A keeper that died leaves its arm running. The resume hands that arm to a new
# keeper instead of starting another arm beside it.
test_resume_adopts_the_arm_a_dead_keeper_left() {
  local home keeper watcher arms
  home=$(make_primary_home hook-resume-dead-keeper)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "dead keeper: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "dead keeper: the close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "dead keeper"
  keeper=$(cut -f1 "$home/state/.supervision-handoff-owner")
  watcher=$(cat "$home/state/.watch.lock/pid")
  kill -KILL "$keeper" 2>/dev/null || fail "fixture: the hand-back left no keeper"
  wait_until 50 bash -c '! kill -0 "$1" 2>/dev/null' _ "$keeper" || fail "fixture: the keeper survived"
  arms=$(home_arms "$home" | cut -d' ' -f1)
  session_opens "$home" resume
  [ "$(home_arms "$home" | cut -d' ' -f1)" = "$arms" ] && [ "$(cat "$home/state/.watch.lock/pid")" = "$watcher" ] \
    || fail "dead keeper: the resume started another arm beside the one it should adopt: was $arms, now $(home_arms "$home")"
  append_status "$home" 'and which locale?' needs-decision
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || fail "fixture: the adopted cycle never closed on the event"
  wait_until 300 watcher_live "$home" || fail "dead keeper: the adopted arm was not replaced after it closed: $(cat "$home/state/.supervision-handoff.log" 2>/dev/null)"
  turn_end "$home"
  wait_until 250 host_owns_the_only_cycle "$home" || fail "dead keeper: the next turn end did not take over exactly one cycle"
  stop_home_processes "$home"
  pass "host+hook: a resume hands a dead keeper's live arm to a new keeper without a second arm"
}

# An unwatched home stays unwatched when nothing needs watching or the away
# daemon owns the watcher.
test_resume_rearms_nothing_the_stop_hook_would_not() {
  local home why
  for why in idle afk; do
    home=$(make_primary_home "hook-resume-$why")
    case "$why" in
      idle) rm -f "$home/state/demo.meta" ;;
      afk) : > "$home/state/.afk" ;;
    esac
    start_hook_session "$home"
    wait_until 50 test -s "$home/state/.lock" || fail "fixture: the session never took the lock"
    session_opens "$home" resume
    [ ! -s "$home/sessionstart.out" ] || fail "$why: the resume must stay silent: $(cat "$home/sessionstart.out")"
    ! watcher_live "$home" || fail "$why: the resume armed a home the Stop hook would leave alone"
    stop_home_processes "$home"
  done
  pass "host+hook: a resume arms nothing in an idle home or beside the away daemon"
}

# The recovery is Claude's alone: another harness re-arms through its own owner,
# so its resume says nothing and arms nothing in the same unwatched home.
test_resume_rearms_nothing_for_another_harness() {
  local home
  home=$(make_primary_home hook-resume-codex)
  ln -s "$(command -v bash)" "$home/fakebin/codex"
  # The session runs the hook itself: a forked helper would be another codex.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    PATH="$home/fakebin:$PATH" "$home/fakebin/codex" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      "$FM_HOME/bin/fm-sessionstart-run.sh" --source resume < /dev/null > "$FM_HOME/sessionstart.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/sessionstart.rc"
    '
  expect_code 0 "$(cat "$home/sessionstart.rc")" "codex: the SessionStart hook must exit 0"
  [ ! -s "$home/sessionstart.out" ] || fail "codex: the resume must stay silent: $(cat "$home/sessionstart.out")"
  ! watcher_live "$home" || fail "codex: the resume armed another harness's home"
  assert_absent "$home/state/.supervision-handoff.log" "codex: the resume started the Claude hand-back owner"
  stop_home_processes "$home"
  pass "host+hook: a resume arms nothing for another harness that holds the lock"
}

# Without the supervision host nothing would stop a keeper at the next turn
# end, so the resume leaves one plain cycle and the next turn end attaches to it.
test_resume_rearms_one_plain_cycle_with_the_host_off() {
  local home watcher
  home=$(make_primary_home hook-resume-host-off)
  rm -f "$home/config/supervision-host"
  : > "$home/config/supervision-host-off"
  start_hook_session "$home"
  wait_until 50 test -s "$home/state/.lock" || fail "fixture: the session never took the lock"
  session_opens "$home" resume
  watcher_live "$home" || fail "host off: the resume left the home unwatched: $(cat "$home/sessionstart.out" "$home/state/.supervision-handoff.log" 2>/dev/null)"
  wait_until 100 bash -c '[ ! -e "$1" ]' _ "$home/state/.supervision-handoff-owner" || fail "host off: a keeper stayed behind that no turn end would stop"
  watcher=$(cat "$home/state/.watch.lock/pid")
  session_opens "$home" resume
  [ ! -s "$home/sessionstart.out" ] || fail "host off: a second resume over the live cycle must stay silent: $(cat "$home/sessionstart.out")"
  turn_end "$home"
  wait_until 150 bash -c 'grep -qs " outcome=arming " "$1"' _ "$home/state/.claude-autoarm-epoch" || fail "host off: the turn end never armed"
  sleep 2
  watcher_live "$home" || fail "host off: the turn end left no live watcher"
  [ "$(cat "$home/state/.watch.lock/pid")" = "$watcher" ] || fail "host off: the turn end started a second watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "host off: the recovered cycle's close never reached the Stop hook"
  assert_rewoke_main "$home" "host off"
  stop_home_processes "$home"
  pass "host+hook: with the host off a resume restarts one plain cycle that the next turn end attaches to"
}

# A cycle that is owned, parked or kept, is left exactly as it was.
test_resume_leaves_an_owned_cycle_alone() {
  local home watcher keeper arms
  home=$(make_primary_home hook-resume-owned)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 host_owns_the_only_cycle "$home" || fail "owned: the Stop hook never owned a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  watcher=$(cat "$home/state/.watch.lock/pid")
  session_opens "$home" resume
  [ ! -s "$home/sessionstart.out" ] || fail "owned: a resume over a parked cycle must stay silent: $(cat "$home/sessionstart.out")"
  host_owns_the_only_cycle "$home" && [ "$(cat "$home/state/.watch.lock/pid")" = "$watcher" ] \
    || fail "owned: a resume disturbed the parked cycle"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "owned: the close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "owned"
  watcher=$(cat "$home/state/.watch.lock/pid")
  keeper=$(cat "$home/state/.supervision-handoff-owner")
  arms=$(home_arms "$home")
  session_opens "$home" reload
  [ ! -s "$home/sessionstart.out" ] || fail "kept: a reload over a kept cycle must stay silent: $(cat "$home/sessionstart.out")"
  [ "$(cat "$home/state/.watch.lock/pid")" = "$watcher" ] && [ "$(cat "$home/state/.supervision-handoff-owner")" = "$keeper" ] \
    && [ "$(home_arms "$home")" = "$arms" ] || fail "kept: a reload disturbed the kept cycle"
  stop_home_processes "$home"
  pass "host+hook: a resume or reload leaves a parked or kept watcher cycle untouched and says nothing"
}


# The live loop (2026-10-07): the successor a main-only pass-through leaves
# for main shared the Stop hook's process group, so Claude's teardown of that
# group after the exit-2 rewake stopped it mid-turn. The stop published
# downtime, and the next park's first cycle announced an empty
# "check: rearm-resurface" that woke main again, over and over. The successor
# must outlive that teardown, so the next park takes it over quietly.
test_pass_through_successor_survives_the_hook_process_group_teardown() {
  local home pgid watcher
  home=$(make_primary_home hook-group-teardown)
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "group teardown: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "group teardown: the decision close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "group teardown (pass-through)"
  watcher=$(cat "$home/state/.watch.lock/pid")
  pgid=$(cat "$home/hook.pgid")
  kill -TERM -- "-$pgid" 2>/dev/null || true
  sleep 2
  kill -0 "$watcher" 2>/dev/null || fail "group teardown: the successor watcher (pid $watcher) did not survive the hook's process group teardown"
  [ "$(cat "$home/state/.watch.lock/pid" 2>/dev/null)" = "$watcher" ] || fail "group teardown: the watcher lock moved"
  stop_home_processes "$home"
  pass "host+hook: the successor a pass-through leaves for main survives the hook's process group teardown"
}


# A long main turn after a main-only pass-through: a registered check prints
# on every sweep at a 2-second check interval. Without
# config/supervision-midturn-sweep this fork's hand-back keeper still replaces
# a successor that closed on a wake (fm-supervision-handoff.sh --keep), so the
# check keeps landing in the wake queue and nothing reaches main mid-turn; the
# keeper's own fast-close limit may stand it down. With it, each closed cycle
# is replaced, so the check keeps its cadence, every result lands in the wake
# queue, one arm runs at a time, nothing reaches main mid-turn, and the next
# turn end takes over exactly one cycle. The pass-through is either the one
# before the engine turn or a close that turns main-only at its turn. Opting
# the home out of the host mid-turn (host-off) stops the sweep owner, so no
# cycle replaces the one it leaves.
assert_midturn_sweep() {  # <on|off|host-off> <pass-through|at-turn>
  local mode=$1 path=$2 home rows arms i successor label="midturn $1 $2"
  home=$(make_primary_home "midturn-sweep-$mode-$path")
  [ "$mode" = off ] || : > "$home/config/supervision-midturn-sweep"
  [ "$path" = pass-through ] || turn_main_only_at_second_offer "$home" quiet
  : > "$home/hook.own-group"
  FM_CHECK_INTERVAL=2 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "$label: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  if [ "$path" = pass-through ]; then
    append_status "$home" 'which export format?' needs-decision
  else
    append_status "$home" 'step one'
  fi
  wait_until_deadline 60 hook_exited "$home" || fail "$label: the close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  [ "$path" = pass-through ] || [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] \
    || fail "$label: fixture: the close was not accepted before it turned main-only"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "$label: fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "$label"
  kill -TERM -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  rm -f "$home/hook.rc"
  # Main's turn now runs long: no drain, acknowledgement, or Stop follows.
  wait_until 150 watcher_live "$home" || fail "$label: the pass-through left no successor watcher"
  successor=$(cat "$home/state/.watch.lock/pid")
  printf '#!/usr/bin/env bash\necho probe due\n' > "$home/state/probe.check.sh"
  chmod 700 "$home/state/probe.check.sh"
  FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-check-register.sh" probe >/dev/null \
    || fail "$label: the check could not be registered"
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$successor" \
    || fail "$label: the successor did not close on the printing check"
  if [ "$mode" = off ]; then
    i=0
    while [ "$i" -lt 300 ]; do
      arms=$(home_arms "$home" | grep -c . || true)
      [ "${arms:-0}" -le 1 ] || fail "$label: $arms arms ran at once:"$'\n'"$(home_arms "$home")"
      rows=$(grep -c 'probe' "$home/state/.wake-queue" 2>/dev/null || true)
      [ "${rows:-0}" -ge 2 ] && break
      sleep 0.1
      i=$((i + 1))
    done
    [ "${rows:-0}" -ge 2 ] || fail "$label: the keeper did not replace the successor that closed on the check (${rows:-0} queued results):"$'\n'"$(cat "$home/state/.watch-cycle-exits.log" 2>/dev/null)"
    ! hook_exited "$home" || fail "$label: a kept cycle's result reached main mid-turn: $(cat "$home/hook.err")"
    [ ! -e "$home/state/.supervision-handoff-pending" ] || fail "$label: the keeper queued a hand-back receipt"
    stop_home_processes "$home"
    pass "host+hook: without the mid-turn sweep flag a long turn after a $path keeps the hand-back successor replaced"
    return
  fi
  i=0
  while [ "$i" -lt 300 ]; do
    arms=$(home_arms "$home" | grep -c . || true)
    [ "${arms:-0}" -le 1 ] || fail "$label: $arms arms ran at once:"$'\n'"$(home_arms "$home")"
    rows=$(grep -c 'probe' "$home/state/.wake-queue" 2>/dev/null || true)
    [ "${rows:-0}" -ge 3 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "${rows:-0}" -ge 3 ] || fail "$label: the check did not keep its cadence during the long turn (${rows:-0} queued results):"$'\n'"$(cat "$home/state/.watch-cycle-exits.log" 2>/dev/null)"
  ! hook_exited "$home" || fail "$label: a sweep result reached main mid-turn: $(cat "$home/hook.err")"
  [ ! -e "$home/state/.supervision-handoff-pending" ] || fail "$label: the sweep queued a hand-back receipt"
  [ ! -e "$home/state/.supervision-handoff.log" ] || fail "$label: the sweep attempted a delivery"
  if [ "$mode" = host-off ]; then
    : > "$home/config/supervision-host-off"
    wait_until 100 bash -c '[ ! -e "$1" ]' _ "$home/state/.supervision-handoff-owner" \
      || fail "$label: the sweep owner outlived the host opt-out"
    wait_until 250 bash -c '! kill -0 "$(cat "$1" 2>/dev/null)" 2>/dev/null' _ "$home/state/.watch.lock/pid" \
      || fail "$label: the cycle the owner left did not close on the printing check"
    sleep 8
    watcher_live "$home" && fail "$label: a cycle replaced the one the stopped owner left"
    stop_home_processes "$home"
    pass "host+hook: opting the home out of the host mid-turn stops the mid-turn sweep owner"
    return
  fi
  wait_until 150 watcher_live "$home" || fail "$label: the sweep left supervision down"
  rm -f "$home/state/probe.check.sh"
  turn_end "$home"
  wait_until 250 host_owns_the_only_cycle "$home" \
    || fail "$label: the next park did not take over exactly one cycle:"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  [ ! -e "$home/state/.supervision-handoff-owner" ] || fail "$label: the next park left the sweep owner running"
  stop_home_processes "$home"
  pass "host+hook: with the mid-turn sweep flag a long turn after a $path keeps checks running and the next park takes over one cycle"
}

# Main acknowledges the hand-back after the owner's arm closed and before the
# owner noticed: the owner is held stopped across that gap, so the window is
# deterministic. The owner must still start and verify one replacement, then
# leave it running; on this fork it stays on as the hand-back keeper until the
# next park instead of exiting at the acknowledgement.
test_acknowledgement_between_arms_leaves_a_verified_replacement() {
  local home owner arm watcher state
  home=$(make_primary_home ack-between-arms)
  : > "$home/config/supervision-handoff-ack"
  : > "$home/hook.own-group"
  printf 'project=demo\nwindow=fm-other\nharness=claude\n' > "$home/state/other.meta"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "ack between arms: no initial watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "ack between arms: no hand-back"
  assert_rewoke_main "$home" "ack between arms"
  kill -TERM -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  wait_until 150 watcher_live "$home" || fail "ack between arms: the hand-back left no watcher"
  wait_until 150 bash -c '[ -s "$1/state/.supervision-handoff-owner" ] && kill -0 "$(cut -f1 "$1/state/.supervision-host-left")"' _ "$home" \
    || fail "ack between arms: the owner recorded no live arm"
  owner=$(cut -f1 "$home/state/.supervision-handoff-owner")
  arm=$(cut -f1 "$home/state/.supervision-host-left")
  watcher=$(cat "$home/state/.watch.lock/pid")
  kill -STOP "$owner"
  printf 'working [at=%s]: another event\n' "$(date +%s)" >> "$home/state/other.status"
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || { kill -CONT "$owner"; fail "ack between arms: the arm's watcher did not close"; }
  # The stopped owner cannot reap its arm: wait for it to be a zombie or gone.
  wait_until 150 bash -c 'state=$(ps -o stat= -p "$1" 2>/dev/null); [ -z "$state" ] || [ "${state#Z}" != "$state" ]' _ "$arm" \
    || { kill -CONT "$owner"; fail "ack between arms: the arm did not exit"; }
  main_drain "$home" >/dev/null
  # shellcheck disable=SC2086 # The drain's printed arguments.
  FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@"' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || { kill -CONT "$owner"; fail "ack between arms: main could not acknowledge"; }
  [ ! -e "$home/state/.supervision-handoff-pending" ] || { kill -CONT "$owner"; fail "ack between arms: acknowledgement did not confirm ownership"; }
  kill -CONT "$owner"
  wait_until 150 watcher_live "$home" || fail "ack between arms: no live watcher after the acknowledgement"
  wait_until 150 bash -c 'a=$(cut -f1 "$1/state/.supervision-host-left" 2>/dev/null); [ -n "$a" ] && [ "$a" != "$2" ] && kill -0 "$a" 2>/dev/null' _ "$home" "$arm" \
    || fail "ack between arms: the owner recorded no replacement arm"
  kill -0 "$owner" 2>/dev/null || fail "ack between arms: the owner did not stay on as the keeper after the acknowledgement"
  state=$(cut -f1 "$home/state/.supervision-host-left")
  if [ "$state" = "$arm" ] || ! kill -0 "$state" 2>/dev/null; then
    fail "ack between arms: no recorded replacement arm is running"
  fi
  [ "$(home_arms "$home" | grep -c .)" -eq 1 ] || fail "ack between arms: expected one arm:"$'\n'"$(home_arms "$home")"
  stop_home_processes "$home"
  pass "host+hook: an acknowledgement between arms still leaves one verified replacement running"
}

test_midturn_sweep_flag_off_keeps_the_successor_replaced() { assert_midturn_sweep off pass-through; }

test_midturn_sweep_flag_keeps_checks_running_during_a_long_turn() { assert_midturn_sweep on pass-through; }

test_midturn_sweep_flag_off_keeps_the_successor_replaced_at_the_turn() { assert_midturn_sweep off at-turn; }

test_midturn_sweep_flag_keeps_checks_running_after_a_close_turns_main_only() { assert_midturn_sweep on at-turn; }

test_midturn_sweep_owner_stops_when_the_host_is_turned_off() { assert_midturn_sweep host-off pass-through; }


test_next_park_takes_over_the_cycle_a_pass_through_left_for_main() {
  local home left_watcher left_arm
  home=$(make_primary_home hook-takeover)
  leave_a_cycle_for_main_and_restart "$home"
  left_watcher=$LEFT_WATCHER
  left_arm=$LEFT_ARM
  turn_end "$home"
  wait_until 150 host_owns_the_only_cycle "$home" \
    || fail "takeover: the next park did not own the home's only watcher cycle (left arm $left_arm, watcher $left_watcher):"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  ! kill -0 "$left_arm" 2>/dev/null || fail "takeover: the successor arm a pass-through left still runs (pid $left_arm)"
  ! kill -0 "$left_watcher" 2>/dev/null || fail "takeover: the successor watcher still runs (pid $left_watcher)"
  sleep 2
  ! hook_exited "$home" || fail "takeover: the takeover woke main: $(cat "$home/hook.err")"
  host_owns_the_only_cycle "$home" || fail "takeover: the park did not keep the cycle it took over"
  assert_re '^acked:' "$home/state/.watcher-down" "takeover: the takeover opened a downtime episode"
  assert_no_re 'rearm-resurface' "$home/state/.supervision-host.log" "takeover: the takeover resurfaced a recovery to main"
  append_status "$home" 'which region?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "takeover: the owned cycle did not deliver the next close: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "takeover (next close)"
  assert_re '^signal: .*demo.status' "$home/hook.err" "takeover: the next close must carry the watcher's reason line"
  pass "host+hook: the next park takes over the cycle a main-only pass-through left, so one arm owns it"
}


# A park stopped before its take-over stops the left cycle (here held in the
# take-over's handover snapshot by the recovery-marker lock) must not forget
# that cycle's arm: the park the Stop hook runs next still takes it over rather
# than attaching to it beside the orphan.
test_a_park_stopped_mid_take_over_leaves_the_take_over_to_the_next_park() {
  local home holder host
  home=$(make_primary_home hook-takeover-interrupted)
  leave_a_cycle_for_main_and_restart "$home"
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 1
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state/.watcher-down.lock" "$home/marker-lock-held" "$home/marker-lock-release" &
  holder=$!
  wait_until 100 test -e "$home/marker-lock-held" || fail "fixture: could not hold the recovery-marker lock"
  turn_end "$home"
  wait_until 150 grep -q "	take-over	arm=$LEFT_ARM\$" "$home/state/.supervision-host.log" \
    || fail "interrupted takeover: the park did not start a take-over of $LEFT_ARM: $(cat "$home/state/.supervision-host.log")"
  host=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
  sleep 1
  kill -0 "$LEFT_WATCHER" 2>/dev/null || fail "fixture: the take-over stopped the left watcher before the park was stopped"
  kill -TERM "$host" 2>/dev/null || fail "fixture: the park host $host was not running"
  wait_until 150 sh -c '! kill -0 "$1" 2>/dev/null' _ "$host" || fail "fixture: the park host did not stop"
  : > "$home/marker-lock-release"
  wait "$holder" 2>/dev/null || true
  # The Stop hook runs the next park in place of the one stopped by a signal.
  wait_until 150 host_owns_the_only_cycle "$home" \
    || fail "interrupted takeover: the next park did not own the home's only watcher cycle (left arm $LEFT_ARM):"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  ! kill -0 "$LEFT_ARM" 2>/dev/null || fail "interrupted takeover: the left arm still runs (pid $LEFT_ARM)"
  pass "host+hook: a park stopped mid take-over leaves the take-over to the next park"
}


# A successor the host cannot record for the next park's take-over (here the
# record path is a directory the record would land inside) must not be left
# running: the host stops it on exit, the close still reaches main unchanged,
# and main's next turn end owns a fresh cycle with no orphan beside it.
test_unrecorded_successor_is_stopped_rather_than_left_for_main() {
  local home
  home=$(make_primary_home hook-successor-unrecorded)
  mkdir "$home/state/.supervision-host-left"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "unrecorded successor: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "unrecorded successor: the decision close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_re '	pass-through	successor-unrecorded	signal:' "$home/state/.supervision-host.log" "unrecorded successor: the failed record was not logged"
  assert_rewoke_main "$home" "unrecorded successor (pass-through)"
  assert_re '^signal: .*demo.status' "$home/hook.err" "unrecorded successor: the close must carry the watcher's reason line"
  wait_until 100 no_home_arms "$home" || fail "unrecorded successor: an arm outlived the host:"$'\n'"$(home_arms "$home")"
  rmdir "$home/state/.supervision-host-left" \
    || fail "unrecorded successor: the record left inside the directory was not removed: $(ls -A "$home/state/.supervision-host-left")"
  main_drain "$home" >/dev/null
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "unrecorded successor: main's acknowledgement failed: $MAIN_ACK"
  turn_end "$home"
  wait_until 150 host_owns_the_only_cycle "$home" \
    || fail "unrecorded successor: main's next turn end did not own the home's only watcher cycle:"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  pass "host+hook: a successor that cannot be recorded is stopped, and main's next turn end arms a fresh cycle"
}

test_claude_stop_hook_notifies_uncommitted_handback_with_live_successor() {
  assert_claude_stop_hook_notifies_uncommitted_handback_with_live_successor writable
}

test_claude_stop_hook_delivers_handback_when_failure_notice_cannot_be_written() {
  assert_claude_stop_hook_notifies_uncommitted_handback_with_live_successor unwritable
}

test_claude_stop_hook_delivers_budget_close_after_supervisor_drain() {
  assert_budget_close_after_supervisor_drain delayed write
  assert_budget_close_after_supervisor_drain early write
  pass "host+hook: an earlier supervisor drain cannot suppress a queued main-only budget handoff"
}

test_claude_stop_hook_reports_failed_budget_handoff_restoration() {
  assert_budget_close_after_supervisor_drain delayed refuse
  pass "host+hook: failed budget handoff restoration notifies main without starting a successor"
}

fm_test_run \
  test_claude_stop_hook_notifies_uncommitted_handback_with_live_successor \
  test_claude_stop_hook_delivers_handback_when_failure_notice_cannot_be_written \
  test_main_only_close_after_handled_turn_restores_inherited_handling \
  test_main_only_close_after_handled_turn_delivers_restore_failure \
  test_returned_driver_is_caught_attended \
  test_returned_driver_is_caught_away \
  test_lost_boundary_handoff \
  test_lost_pass_through_handoff \
  test_acknowledged_handoff_at_the_turn_keeps_the_pass_through_row \
  test_handoff_retry_respects_the_receiving_pane \
  test_handoff_retry_reaches_the_receiving_herdr_pane \
  test_claude_stop_hook_restores_handoff_when_successor_closed_before_exit_to_main \
  test_claude_stop_hook_restores_handoff_when_successor_closed_mid_engine_turn \
  test_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails \
  test_claude_stop_hook_notifies_when_closed_announced_successor_downtime_restore_fails \
  test_claude_stop_hook_delivers_a_main_only_pass_through \
  test_pass_through_keeps_the_successor_when_the_session_names_no_home \
  test_claude_stop_hook_rewakes_main_for_an_inbox_note_after_a_handled_wake \
  test_claude_stop_hook_delivers_budget_close_after_supervisor_drain \
  test_claude_stop_hook_reports_failed_budget_handoff_restoration \
  test_claude_stop_hook_rewakes_a_present_captain_beside_a_quiet_record \
  test_claude_stop_hook_rewakes_main_once_for_an_outcome_that_ended_the_fleet \
  test_claude_stop_hook_runs_the_host_without_the_file_and_off_opts_out \
  test_claude_stop_hook_delivers_a_close_that_turns_main_only_at_its_turn \
  test_successor_left_at_the_turn_survives_the_hook_process_group_teardown \
  test_claude_stop_hook_notifies_when_at_turn_downtime_write_fails \
  test_successor_close_during_main_turn_is_delivered_at_the_next_turn_end \
  test_turn_end_racing_a_successor_replacement_leaves_one_cycle \
  test_keeper_stops_replacing_after_repeated_fast_closes \
  test_keeper_stands_down_when_the_session_ends \
  test_keeper_outlives_an_in_place_re_exec_of_the_session \
  test_restart_under_a_parked_hook_keeps_the_home_watched \
  test_resume_rearms_a_broken_cycle \
  test_resume_rearms_through_a_brief_mutex_hold \
  test_resume_rearms_after_a_dropped_boundary_rewake \
  test_resume_reports_an_owned_watcher_that_stopped_beating \
  test_resume_adopts_a_watcher_nothing_owns \
  test_resume_adopts_the_arm_a_dead_keeper_left \
  test_resume_rearms_nothing_the_stop_hook_would_not \
  test_resume_rearms_nothing_for_another_harness \
  test_resume_rearms_one_plain_cycle_with_the_host_off \
  test_resume_leaves_an_owned_cycle_alone \
  test_keeper_leaves_a_deliberately_stopped_cycle_stopped \
  test_keeper_replaces_an_arm_that_closed_on_a_wake_before_adoption \
  test_keeper_never_claims_an_arm_that_ended_without_a_wake \
  test_keeper_logs_a_left_record_that_names_another_arm \
  test_pass_through_successor_survives_the_hook_process_group_teardown \
  test_acknowledgement_between_arms_leaves_a_verified_replacement \
  test_midturn_sweep_flag_off_keeps_the_successor_replaced \
  test_midturn_sweep_flag_keeps_checks_running_during_a_long_turn \
  test_midturn_sweep_flag_off_keeps_the_successor_replaced_at_the_turn \
  test_midturn_sweep_flag_keeps_checks_running_after_a_close_turns_main_only \
  test_midturn_sweep_owner_stops_when_the_host_is_turned_off \
  test_next_park_takes_over_the_cycle_a_pass_through_left_for_main \
  test_a_park_stopped_mid_take_over_leaves_the_take_over_to_the_next_park \
  test_unrecorded_successor_is_stopped_rather_than_left_for_main
