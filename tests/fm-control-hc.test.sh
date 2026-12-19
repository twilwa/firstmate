#!/usr/bin/env bash
# Lifecycle control through the public CLI with a hermetic fake hc.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
FM_TEST_ROOT=$ROOT
TMP_ROOT=$(fm_test_tmproot fm-control-hc)
# shellcheck source=tests/hc-fake-fixture.sh
. "$ROOT/tests/hc-fake-fixture.sh"

run_hc_control() {  # <task> <verb>...
  env -u FM_ROOT_OVERRIDE \
    FAKE_HC_DIR="$D" PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME="$HOMEDIR" \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" \
    HOME="$D/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.1 FM_CONTROL_LAUNCH_WAIT=0.1 \
    FM_BACKEND_HC_PI_ERROR_RECHECK_SECS=0.05 \
    bash "$FM_TEST_ROOT/bin/fm-control.sh" "$@" 2>&1
}

seed_task() {  # <id> <kind> <worktree> <project>
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data/$1" "$D/user-home"
  printf '# Task\nPreserve this hc task.\n' > "$HOMEDIR/data/$1/brief.md"
  printf 'window=fmtest:t2\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=%s\nmode=no-mistakes\nyolo=off\nmodel=default\neffort=default\nbackend=hc\nhc_session=fmtest\nhc_terminal=t2\n' \
    "$1" "$3" "$4" "$2" > "$HOMEDIR/state/$1.meta"
}

empty_screen() {
  printf '╭────────────────────────╮\n│                        │\n╰────────────────────────╯\n' > "$D/screen"
}

seed_relaunch() {  # <id> [case]
  local tag
  setup_case "${2:-relaunch}"
  mkdir -m 700 "/tmp/fm-$1" || fail "could not reserve the unique task temp directory"
  FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$1")
  tag=$(hometag_of)
  fm_git_worktree "$D/proj" "$D/wt" "task-$1"
  printf 'unfinished work\n' > "$D/wt/draft.txt"
  seed_task "$1" ship "$D/wt" "$D/proj"
  printf '# Task\n## Captain\x27s intent\nExercise hc relaunch.\n\n## Firstmate spec\nPreserve unfinished work.\n' > "$HOMEDIR/data/$1/brief.md"
  write_terminal "$D" t2 live "fm-$1" "$tag" bash /bin/bash
  jq --arg cwd "$D/wt" '.cwd=$cwd | .foreground.cwd=$cwd' "$D/t2.json" > "$D/cwd.json"
  mv "$D/cwd.json" "$D/t2.json"
  touch "$D/relaunch-starts-agent"
}

test_relaunch_reuses_identity_and_preserves_work() {
  local out rc=0 id="hcrelaunch-$$-$RANDOM" before launchdir
  seed_relaunch "$id"
  before=$(git -C "$D/wt" rev-parse HEAD)
  out=$(run_hc_control "$id" relaunch --note 'continue unfinished work') || rc=$?
  for launchdir in "/tmp/fm-$id"+*; do
    [ ! -d "$launchdir" ] || FM_TEST_CLEANUP_DIRS+=("$launchdir")
  done
  expect_code 0 "$rc" "hc relaunch from a stopped shell should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched $id harness=claude from=claude" "replacement must be confirmed"
  grep -Fx 'window=fmtest:t2' "$HOMEDIR/state/$id.meta" >/dev/null || fail 'relaunch changed the recorded endpoint'
  grep -Fx 'hc_session=fmtest' "$HOMEDIR/state/$id.meta" >/dev/null || fail 'relaunch changed the hc session'
  grep -Fx 'hc_terminal=t2' "$HOMEDIR/state/$id.meta" >/dev/null || fail 'relaunch changed the hc terminal'
  assert_equals "$(git -C "$D/wt" rev-parse HEAD)" "$before" "relaunch must not change the branch HEAD"
  assert_equals "$(cat "$D/wt/draft.txt")" 'unfinished work' "unfinished work must survive"
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "relaunch must not create another terminal"
  assert_not_contains "$(cat "$D/log")" $'\x1frm\x1f' "relaunch must not remove the terminal"
  pass "hc: relaunch reuses endpoint and work"
}

test_relaunch_refuses_missing_finished_and_unreadable() {
  local out rc state id=hcmissing1 tag
  setup_case relaunch-refusals
  tag=$(hometag_of)
  fm_git_worktree "$D/proj" "$D/wt" "task-$id"
  seed_task "$id" ship "$D/wt" "$D/proj"
  # These records cannot prove that the address is recoverable. hc has no
  # authorized rebind proof yet; no launch or lifecycle input is permissible.
  for state in absent finished unreadable; do
    case "$state" in
      absent) rm -f "$D/t2.json" ;;
      finished) write_terminal "$D" t2 finished "fm-$id" "$tag" '' '' ;;
      unreadable) printf '1\n' > "$D/t2.exit" ;;
    esac
    : > "$D/log"; rc=0
    out=$(run_hc_control "$id" relaunch --note 'preserve identity on refusal') || rc=$?
    expect_code 1 "$rc" "$state endpoint must refuse rather than rebind"$'\n'"$out"
    case "$state" in
      absent|finished) assert_contains "$out" 'hc absence cannot be proven' 'refusal must come from endpoint-absence proof' ;;
      unreadable) assert_contains "$out" unreadable 'core read failure must be the reason for refusing' ;;
    esac
    assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "$state must not mint a terminal"
    assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "$state must get no lifecycle input"
  done
  pass "hc: missing, finished, and unreadable refuse rebind"
}

test_exit_proves_stopped_and_preserves_terminal() {
  local tag out rc=0 id=hcexit1
  setup_case exit
  tag=$(hometag_of)
  write_terminal "$D" t2 live "fm-$id" "$tag" claude claude
  seed_task "$id" scout "$D" "$D"
  empty_screen
  touch "$D/exit-stops-agent"
  out=$(run_hc_control "$id" exit) || rc=$?
  expect_code 0 "$rc" "exit should prove the shell returned"$'\n'"$out"
  out=$(grep $'send\x1f' "$D/log")
  assert_contains "$out" $'send\x1f--json\x1ft2\x1f' "exit must use the recorded terminal"
  assert_contains "$out" $'\x1f--\x1f/exit' "exit must submit the harness exit command"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "agent exit must preserve its terminal"
  assert_equals "$(hc_shell 'fm_backend_agent_state hc fmtest:t2')" dead "the shell, not just command acceptance, proves stopped"
  # A successful send acknowledgement alone is not a stop postcondition.
  write_terminal "$D" t2 live "fm-$id" "$tag" claude claude
  rm -f "$D/exit-stops-agent"
  rc=0; out=$(run_hc_control "$id" exit) || rc=$?
  expect_code 1 "$rc" "accepted exit text with an agent still alive must refuse"$'\n'"$out"
  assert_contains "$out" 'exit=unconfirmed' "the refused postcondition must be explicit"
  assert_equals "$(hc_shell 'fm_backend_agent_state hc fmtest:t2')" alive "unconfirmed exit must not fabricate a stopped state"
  pass "hc: control exit proves stopped without killing the terminal; send acceptance alone cannot prove it"
}

test_exit_refuses_without_safe_composer_or_process_proof() {
  local tag out rc screen state id=hcrefuse1
  setup_case exit-refusals
  tag=$(hometag_of)
  seed_task "$id" scout "$D" "$D"
  for screen in pending unknown; do
    write_terminal "$D" t2 live "fm-$id" "$tag" claude claude
    if [ "$screen" = pending ]; then
      printf '╭────────────────────────╮\n│ keep this draft        │\n╰────────────────────────╯\n' > "$D/screen"
    else
      printf 'unrecognized composer\n' > "$D/screen"
    fi
    : > "$D/log"
    rc=0; out=$(run_hc_control "$id" exit) || rc=$?
    expect_code 1 "$rc" "$screen composer must refuse"$'\n'"$out"
    assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "unsafe composer must get no exit text"
  done
  empty_screen
  for state in ambiguous unreadable foreign foreign-shell; do
    rm -f "$D/t2.exit"
    write_terminal "$D" t2 live "fm-$id" "$tag" unknown-program /bin/unknown-program
    case "$state" in
      unreadable) printf '1\n' > "$D/t2.exit" ;;
      foreign) write_terminal "$D" t2 live fm-other "$tag" claude claude ;;
      foreign-shell) write_terminal "$D" t2 live fm-other "$tag" bash /bin/bash ;;
    esac
    : > "$D/log"
    rc=0; out=$(run_hc_control "$id" exit) || rc=$?
    expect_code 1 "$rc" "$state state must refuse"$'\n'"$out"
    assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "$state terminal must get no exit text"
  done
  pass "hc: pending, unknown, ambiguous, unreadable, and foreign refuse before input"
}

test_exit_passes_on_a_proven_idle_agy_or_pi_composer() {
  local tag out rc harness rule screen id=hcidle1
  setup_case exit-idle-proof
  tag=$(hometag_of)
  rule='──────────────────────────────────────────────────'
  for harness in agy pi; do
    seed_task "$id" scout "$D" "$D"
    sed "s/^harness=claude$/harness=$harness/" "$HOMEDIR/state/$id.meta" > "$D/meta.tmp" \
      && mv "$D/meta.tmp" "$HOMEDIR/state/$id.meta"
    write_terminal "$D" t2 live "fm-$id" "$tag" "$harness" "$harness"
    if [ "$harness" = agy ]; then
      screen="  ⎿  Interrupted · What should Antigravity CLI do instead?"$'\n'"$rule"$'\n>\n'"$rule"$'\n? for shortcuts                       Gemini 3.8 Flash · low'
    else
      screen="transcript"$'\n'"$rule"$'\n\n'"$rule"$'\n$0.000 (sub) 5.4%/272k (auto)'
    fi
    printf '%s\n' "$screen" > "$D/screen"
    touch "$D/exit-stops-agent"
    : > "$D/log"
    rc=0; out=$(run_hc_control "$id" exit) || rc=$?
    expect_code 0 "$rc" "an idle $harness composer must pass the exit precondition"$'\n'"$out"
    assert_contains "$(grep $'send\x1f' "$D/log")" $'\x1f--\x1f/quit' "$harness exit must submit /quit"
    # A draft in the same composer still refuses before any input.
    write_terminal "$D" t2 live "fm-$id" "$tag" "$harness" "$harness"
    if [ "$harness" = agy ]; then
      screen="$rule"$'\n> keep this draft\n'"$rule"$'\n? for shortcuts                       Gemini 3.8 Flash · low'
    else
      screen="transcript"$'\n'"$rule"$'\nkeep this draft\n'"$rule"$'\n$0.000 (sub) 5.4%/272k (auto)'
    fi
    printf '%s\n' "$screen" > "$D/screen"
    : > "$D/log"
    rc=0; out=$(run_hc_control "$id" exit) || rc=$?
    expect_code 1 "$rc" "a $harness draft must refuse"$'\n'"$out"
    assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "a $harness draft must get no exit text"
  done
  # The agy-shaped idle screen proves nothing for another harness.
  seed_task "$id" scout "$D" "$D"
  write_terminal "$D" t2 live "fm-$id" "$tag" claude claude
  printf '%s\n' "$rule" '>' "$rule" '? for shortcuts' > "$D/screen"
  : > "$D/log"
  rc=0; out=$(run_hc_control "$id" exit) || rc=$?
  expect_code 1 "$rc" "an agy-shaped screen under claude must refuse"$'\n'"$out"
  assert_contains "$out" "composer state is 'unknown'" "the refusal names the unproven composer"
  assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "an unproven composer must get no exit text"
  rm -f "$D/exit-stops-agent"
  pass "hc: exit passes on a proven idle agy or Pi composer; drafts and other harnesses still refuse"
}

# A Pi terminal hc reports in native error state, with Pi's own idle footer
# under a blank composer between two rules.
PI_RULE='──────────────────────────────────────────────────'
# shellcheck disable=SC2016 # literal Pi cost footer, not an expansion
PI_FOOTER='$0.000 (sub) 5.4%/272k (auto)'
pi_error_screen() {  # idle|busy|running|draft
  case "$1" in
    idle) printf '%s\n' 'Error: authentication refresh failed' "$PI_RULE" '' "$PI_RULE" "$PI_FOOTER" ;;
    busy) printf '%s\n' 'Working...' "$PI_RULE" '' "$PI_RULE" "$PI_FOOTER" ;;
    # Pi's loader for a user `!command` it is still running: hc keeps the
    # error state and the composer stays blank while the command runs.
    running) printf '%s\n' 'Error: authentication refresh failed' "$PI_RULE" ' $ sleep 40' ' ⠧ Running... (escape to cancel)' "$PI_RULE" '' "$PI_RULE" "$PI_FOOTER" ;;
    draft) printf '%s\n' 'Error: authentication refresh failed' "$PI_RULE" 'keep this draft' "$PI_RULE" "$PI_FOOTER" ;;
  esac
}

pi_error_terminal() {  # <id> <tag> [harness-name]
  write_terminal "$D" t2 live "fm-$1" "$2" "${3:-pi}" "${3:-pi}"
  jq '.status = {state: "error"}' "$D/t2.json" > "$D/t2.tmp" && mv "$D/t2.tmp" "$D/t2.json"
}

set_meta_harness() {  # <id> <harness>
  sed "s/^harness=.*/harness=$2/" "$HOMEDIR/state/$1.meta" > "$D/meta.tmp" && mv "$D/meta.tmp" "$HOMEDIR/state/$1.meta"
}

test_exit_stops_an_error_state_pi_only_on_two_idle_readings() {
  local tag out rc harness reading id=hcpierr1
  setup_case exit-pi-error
  tag=$(hometag_of)
  touch "$D/exit-stops-agent"
  for harness in pi pi-signed; do
    seed_task "$id" scout "$D" "$D"
    set_meta_harness "$id" "$harness"
    pi_error_terminal "$id" "$tag"
    pi_error_screen idle > "$D/screen"
    : > "$D/log"
    rc=0; out=$(run_hc_control "$id" exit) || rc=$?
    expect_code 0 "$rc" "an error-state $harness with a blank composer and idle footer on both readings must stop"$'\n'"$out"
    assert_contains "$(grep $'send\x1f' "$D/log")" $'\x1f--\x1f/quit' "the error-state $harness exit must submit /quit"
    assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "the error-state $harness exit must keep its terminal"
  done
  # Each refusal changes exactly one signal of the proceeding case, in the
  # first reading or only in the second.
  set_meta_harness "$id" pi
  for reading in busy running draft unreadable busy-later running-later draft-later unreadable-later; do
    rm -f "$D/read.exit" "$D/read.exit.next" "$D/screen.next"
    pi_error_terminal "$id" "$tag"
    pi_error_screen idle > "$D/screen"
    case "$reading" in
      busy|running|draft) pi_error_screen "$reading" > "$D/screen" ;;
      unreadable) printf '1\n' > "$D/read.exit" ;;
      busy-later) pi_error_screen busy > "$D/screen.next" ;;
      running-later) pi_error_screen running > "$D/screen.next" ;;
      draft-later) pi_error_screen draft > "$D/screen.next" ;;
      unreadable-later) printf '1\n' > "$D/read.exit.next" ;;
    esac
    : > "$D/log"
    rc=0; out=$(run_hc_control "$id" exit) || rc=$?
    expect_code 1 "$rc" "an error-state Pi with a $reading reading must refuse"$'\n'"$out"
    assert_contains "$out" "composer state is 'unknown'" "the $reading refusal names the unproven composer"
    assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "a $reading reading must get no exit text"
  done
  rm -f "$D/read.exit" "$D/read.exit.next" "$D/screen.next"
  # The proof belongs to a recorded Pi harness: the same screen and state
  # under another recorded harness keeps refusing.
  set_meta_harness "$id" claude
  pi_error_terminal "$id" "$tag"
  pi_error_screen idle > "$D/screen"
  : > "$D/log"
  rc=0; out=$(run_hc_control "$id" exit) || rc=$?
  expect_code 1 "$rc" "an error-state Pi screen under a recorded claude harness must refuse"$'\n'"$out"
  assert_not_contains "$(cat "$D/log")" $'\x1fsend\x1f' "a non-Pi recorded harness must get no exit text"
  rm -f "$D/exit-stops-agent"
  pass "hc: exit stops an error-state Pi only when two readings show a blank composer and an idle footer"
}

test_relaunch_recovers_an_error_state_pi_and_preserves_work() {
  local out rc=0 id="hcpierr-$$-$RANDOM" before launchdir tag
  seed_relaunch "$id" relaunch-pi-error
  # The replacement launch resolves a Pi executable on PATH; the fake hc
  # never runs it, so a stub keeps the case independent of an installed Pi.
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$FB/pi"
  chmod +x "$FB/pi"
  tag=$(hometag_of)
  set_meta_harness "$id" pi
  pi_error_terminal "$id" "$tag"
  jq --arg cwd "$D/wt" '.cwd=$cwd | .foreground.cwd=$cwd' "$D/t2.json" > "$D/cwd.json" && mv "$D/cwd.json" "$D/t2.json"
  pi_error_screen idle > "$D/screen"
  touch "$D/exit-stops-agent"
  before=$(git -C "$D/wt" rev-parse HEAD)
  out=$(run_hc_control "$id" relaunch --note 'continue after the error') || rc=$?
  for launchdir in "/tmp/fm-$id"+*; do
    [ ! -d "$launchdir" ] || FM_TEST_CLEANUP_DIRS+=("$launchdir")
  done
  expect_code 0 "$rc" "relaunch of an error-state Pi with a proven idle composer should succeed"$'\n'"$out"
  assert_contains "$(grep $'send\x1f' "$D/log")" $'\x1f--\x1f/quit' "relaunch must stop the error-state Pi with /quit"
  grep -Fx 'hc_terminal=t2' "$HOMEDIR/state/$id.meta" >/dev/null || fail 'relaunch changed the hc terminal'
  assert_equals "$(git -C "$D/wt" rev-parse HEAD)" "$before" "relaunch must not change the branch HEAD"
  assert_equals "$(cat "$D/wt/draft.txt")" 'unfinished work' "unfinished work must survive"
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "relaunch must not create another terminal"
  assert_not_contains "$(cat "$D/log")" $'\x1frm\x1f' "relaunch must not remove the terminal"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "relaunch must not kill the terminal"
  pass "hc: relaunch recovers an error-state Pi in the same terminal and keeps the work"
}

fm_test_run \
  test_exit_proves_stopped_and_preserves_terminal \
  test_exit_stops_an_error_state_pi_only_on_two_idle_readings \
  test_relaunch_recovers_an_error_state_pi_and_preserves_work \
  test_exit_passes_on_a_proven_idle_agy_or_pi_composer \
  test_relaunch_reuses_identity_and_preserves_work \
  test_relaunch_refuses_missing_finished_and_unreadable \
  test_exit_refuses_without_safe_composer_or_process_proof
