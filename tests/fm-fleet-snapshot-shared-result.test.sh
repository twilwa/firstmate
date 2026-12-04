#!/usr/bin/env bash
# Behavior tests for the fleet snapshot's shared result and its read-only live
# reads: back-to-back and concurrent callers share one computed result, any
# tracked state or backlog change is visible on the very next read, a damaged
# or expired shared result falls back to a live computation, and a snapshot
# never starts a Herdr server while it observes a Herdr-backed task.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-fleet-snapshot-shared-result)

REAL_JQ=$(type -P jq 2>/dev/null) || { echo "skip: jq not found"; exit 0; }

# tests/lib.sh turns the shared result off for every other suite; these cases
# exercise it, so each run states its own bound.
unset FM_SNAPSHOT_SHARED_MAX_AGE

TASKS_AXI_BIN=$(command -v tasks-axi || true)
# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

# A fake herdr that records every call and reports its server stopped, so any
# attempt to start one shows up as a `server` call in the log.
make_herdr_home() {  # <name>
  local home=$TMP_ROOT/$1 fb
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/wt"
  fb=$(fm_fakebin "$home")
  # The log path is fixed at write time: the server launch path clears FM_HOME.
  cat > "$fb/herdr" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> '$home/herdr.log'
case "\$*" in
  *status*--json*) printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":false}}\n'; exit 0 ;;
esac
exit 1
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/no-mistakes"
  chmod +x "$fb/herdr" "$fb/no-mistakes"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/mate-h.meta" \
    "window=fmtest:w1:p1" "backend=herdr" "worktree=$home/projects/wt" \
    "project=alpha" "harness=codex" "kind=secondmate" "mode=secondmate"
  printf 'working [at=1784540000]: started\n' > "$home/state/mate-h.status"
  printf '%s\n' "$home"
}

# A home with two tmux-backed tasks. The fake tmux counts its calls, so a test
# tells a computed snapshot (which observes every task's endpoint) from a
# served shared result (which observes nothing) by the work a run does.
make_tmux_home() {  # <name>
  local home=$TMP_ROOT/$1 fb
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/wt-a" "$home/projects/wt-b"
  fb=$(fm_fakebin "$home")
  cat > "$fb/tmux" <<SH
#!/usr/bin/env bash
printf 'x\\n' >> '$home/tmux.count'
case "\${1:-}" in
  list-windows) sed -n 's/^window=[^:]*://p' '$home'/state/*.meta ;;
  display-message) printf 'codex\\n' ;;
  capture-pane) printf 'all quiet\\n> \\n' ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/no-mistakes"
  chmod +x "$fb/tmux" "$fb/no-mistakes"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/task-a.meta" "window=firstmate:fm-task-a" \
    "worktree=$home/projects/wt-a" "project=alpha" "harness=codex" "kind=ship" "mode=ship"
  printf 'working [at=1784540000]: started\n' > "$home/state/task-a.status"
  fm_write_meta "$home/state/task-b.meta" "window=firstmate:fm-task-b" \
    "worktree=$home/projects/wt-b" "project=alpha" "harness=codex" "kind=ship" "mode=ship"
  printf 'working [at=1784541000]: started\n' > "$home/state/task-b.status"
  printf '%s\n' "$home"
}

# snap <home> [NAME=value...]: one snapshot with the default shared bound.
snap() {
  local home=$1
  shift
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$@" "$SNAPSHOT" --json
}

tmux_calls() {  # <home>
  if [ -f "$1/tmux.count" ]; then wc -l < "$1/tmux.count" | tr -d ' '; else printf '0'; fi
}

test_back_to_back_callers_share_one_result() {
  local home first second before
  home=$(make_tmux_home back-to-back)
  first=$(snap "$home") || fail "first snapshot failed"
  before=$(tmux_calls "$home")
  [ "$before" -gt 0 ] || fail "the first snapshot observed no endpoint, so sharing is unprovable"
  second=$(snap "$home") || fail "second snapshot failed"
  [ "$(tmux_calls "$home")" = "$before" ] || fail "the second caller recomputed instead of sharing the first result"
  [ "$second" = "$first" ] || fail "the shared result differs from the computed one"
  pass "a back-to-back caller receives the first caller's result without recomputing"
}

last_event_note() {  # <snapshot-json> <task-id>
  # shellcheck disable=SC2016 # $id is a jq variable.
  printf '%s' "$1" | "$REAL_JQ" -r --arg id "$2" '.tasks[] | select(.id == $id) | .paths.status_log.last_event.note'
}

test_status_and_task_changes_invalidate_the_shared_result() {
  local home out before
  home=$(make_tmux_home invalidate-state)
  snap "$home" >/dev/null || fail "warming snapshot failed"
  printf 'working [at=1784542000]: fix implemented\n' >> "$home/state/task-a.status"
  out=$(snap "$home") || fail "snapshot after a status append failed"
  [ "$(last_event_note "$out" task-a)" = "fix implemented" ] \
    || fail "a status event was not visible on the next read: $(last_event_note "$out" task-a)"
  fm_write_meta "$home/state/task-c.meta" "window=firstmate:fm-task-c" \
    "worktree=$home/projects/wt-a" "project=alpha" "harness=codex" "kind=ship" "mode=ship"
  out=$(snap "$home") || fail "snapshot after a new task failed"
  printf '%s' "$out" | "$REAL_JQ" -e '.tasks | map(.id) == ["task-a","task-b","task-c"]' >/dev/null \
    || fail "a new task was not visible on the next read: $out"
  rm -f "$home/state/task-b.meta" "$home/state/task-b.status"
  out=$(snap "$home") || fail "snapshot after a task removal failed"
  printf '%s' "$out" | "$REAL_JQ" -e '.tasks | map(.id) == ["task-a","task-c"]' >/dev/null \
    || fail "a removed task was still reported on the next read: $out"
  printf 'turn ended\n' > "$home/state/task-a.turn-ended"
  snap "$home" >/dev/null || fail "snapshot after a first turn-end failed"
  before=$(tmux_calls "$home")
  printf 'turn ended again\n' > "$home/state/task-a.turn-ended"
  snap "$home" >/dev/null || fail "snapshot after a turn-end failed"
  [ "$(tmux_calls "$home")" -gt "$before" ] || fail "a turn-end record change did not invalidate the shared result"
  pass "status, task inventory, and turn-end changes are visible on the very next read"
}

current_source() {  # <snapshot-json> <task-id>
  # shellcheck disable=SC2016 # $id is a jq variable.
  printf '%s' "$1" | "$REAL_JQ" -r --arg id "$2" '.tasks[] | select(.id == $id) | .current_state.source'
}

# fm-crew-state.sh reports a lane parked on review from its review-park record,
# so removing that record (bin/fm-park.sh resume) must end the parked state.
test_review_park_removal_is_visible_on_the_next_read() {
  local home out
  home=$(make_tmux_home invalidate-review-park)
  fm_write_meta "$home/state/task-a.review-park" \
    "pr=https://github.com/example/alpha/pull/7" "head=0123456789abcdef" "parked_at=1784540000"
  out=$(snap "$home") || fail "snapshot with a review-park record failed"
  [ "$(current_source "$out" task-a)" = review-park ] \
    || fail "the parked lane was not reported from its review-park record: $(current_source "$out" task-a)"
  rm -f "$home/state/task-a.review-park"
  out=$(snap "$home") || fail "snapshot after the review-park removal failed"
  [ "$(current_source "$out" task-a)" != review-park ] \
    || fail "a removed review-park record was still reported on the next read"
  pass "a review-park record removed just now is gone from the very next read"
}

test_shared_records_are_private_and_hold_no_setting_value() {
  local home entry
  home=$(make_tmux_home private-records)
  ( umask 022; snap "$home" FM_MAIL_PASS=shared-result-secret-value >/dev/null ) || fail "snapshot failed"
  [ -f "$home/state/fleet-snapshot-shared/json.result" ] || fail "no shared result was published"
  case "$(ls -ld "$home/state/fleet-snapshot-shared")" in
    drwx------*) ;;
    *) fail "the shared directory is not private: $(ls -ld "$home/state/fleet-snapshot-shared")" ;;
  esac
  for entry in "$home"/state/fleet-snapshot-shared/*; do
    [ -f "$entry" ] || continue
    case "$(ls -l "$entry")" in
      -rw-------*) ;;
      *) fail "a shared record is not private: $(ls -l "$entry")" ;;
    esac
    if grep -q shared-result-secret-value "$entry"; then
      fail "a shared record stores an FM_* setting's value: $entry"
    fi
  done
  pass "shared records are private and store no FM_* setting's value"
}

test_backlog_change_invalidates_the_shared_result() {
  local home out
  home=$(make_tmux_home invalidate-backlog)
  snap "$home" >/dev/null || fail "warming snapshot failed"
  printf '## In flight\n\n## Queued\n- [ ] new-work - New work (repo: alpha) (kind: ship)\n\n## Done\n' \
    > "$home/data/backlog.md"
  out=$(snap "$home") || fail "snapshot after a backlog change failed"
  printf '%s' "$out" | "$REAL_JQ" -e '[.backlog.records[] | select(.id == "new-work")] | length == 1' >/dev/null \
    || fail "a backlog change was not visible on the next read: $out"
  pass "a backlog change is visible on the very next read"
}

test_cleared_captain_call_is_gone_on_the_next_read() {
  local home out repeat record
  command -v tasks-axi >/dev/null 2>&1 \
    || { pass "${FUNCNAME[0]} # SKIP tasks-axi not found"; return 0; }
  home=$(make_home cleared-call)
  tasks_in "$home" add sample-call "Choose the option" --kind ship --repo sample >/dev/null \
    || fail "could not create the captain call"
  run_captain "$home" hold sample-call --reason "captain choice pending" >/dev/null \
    || fail "could not hold the call for the captain"
  out=$(snap "$home") || fail "snapshot with the open call failed"
  printf '%s' "$out" | "$REAL_JQ" -e '[.backlog.records[] | select(.id == "sample-call" and .captain_actionable == true)] | length == 1' \
    >/dev/null || fail "the open captain call was not actionable before the answer: $out"
  record=$home/state/fleet-snapshot-shared/json.result
  [ -f "$record" ] || fail "no shared result was published before the answer"
  ln "$record" "$home/json.result.before" || fail "could not pin the shared result"
  repeat=$(snap "$home") || fail "repeat snapshot before the answer failed"
  [ "$repeat" = "$out" ] || fail "a repeat read before the answer returned a different document"
  [ "$record" -ef "$home/json.result.before" ] || fail "a repeat read before the answer recomputed the shared result"
  printf 'Captain chose the option.\n' > "$home/decision.txt"
  run_captain "$home" answer sample-call --decision-file "$home/decision.txt" >/dev/null \
    || fail "the captain's answer was not recorded"
  out=$(snap "$home") || fail "snapshot right after the answer failed"
  printf '%s' "$out" | "$REAL_JQ" -e '[.backlog.records[] | select(.id == "sample-call" and .captain_actionable == true)] | length == 0' \
    >/dev/null || fail "a captain call cleared just now is still open on the next read: $out"
  pass "a captain call cleared just now is absent from the very next read"
}

test_expired_shared_result_is_recomputed() {
  local home before
  home=$(make_tmux_home expired)
  snap "$home" FM_SNAPSHOT_SHARED_MAX_AGE=1 >/dev/null || fail "warming snapshot failed"
  before=$(tmux_calls "$home")
  sleep 2
  snap "$home" FM_SNAPSHOT_SHARED_MAX_AGE=1 >/dev/null || fail "snapshot after the bound failed"
  [ "$(tmux_calls "$home")" -gt "$before" ] || fail "a result older than its bound was served"
  pass "a shared result older than its staleness bound is recomputed"
}

test_damaged_shared_result_falls_back_to_a_live_read() {
  local home first out entry before pin
  home=$(make_tmux_home damaged)
  # A pinned clock keeps every age equal, so the two documents compare whole.
  pin="FM_SNAPSHOT_NOW=2026-07-20T12:00:00Z FM_SNAPSHOT_NOW_EPOCH=1784548800"
  # shellcheck disable=SC2086 # $pin is two NAME=value words.
  first=$(snap "$home" $pin) || fail "warming snapshot failed"
  for entry in "$home"/state/fleet-snapshot-shared/*; do
    [ -f "$entry" ] || continue
    # Drop the tail of the document while the header and key stay whole.
    head -c "$(( $(wc -c < "$entry") - 10 ))" "$entry" > "$entry.cut" && mv "$entry.cut" "$entry"
  done
  before=$(tmux_calls "$home")
  # shellcheck disable=SC2086 # $pin is two NAME=value words.
  out=$(snap "$home" $pin) || fail "snapshot over a damaged shared result failed"
  [ "$(tmux_calls "$home")" -gt "$before" ] || fail "a damaged shared result was not recomputed"
  [ "$(printf '%s' "$out" | "$REAL_JQ" -S .)" = "$(printf '%s' "$first" | "$REAL_JQ" -S .)" ] \
    || fail "the live fallback printed a different document"
  pass "a damaged shared result falls back to a live read of the same document"
}

test_concurrent_callers_share_one_computation() {
  local home twin single i out first=''
  twin=$(make_tmux_home concurrent-twin)
  snap "$twin" FM_SNAPSHOT_SHARED_MAX_AGE=0 >/dev/null || fail "reference snapshot failed"
  single=$(tmux_calls "$twin")
  home=$(make_tmux_home concurrent)
  for i in 1 2 3 4; do
    snap "$home" > "$home/out.$i" &
  done
  wait
  for i in 1 2 3 4; do
    out=$(cat "$home/out.$i")
    [ -n "$out" ] || fail "concurrent caller $i printed nothing"
    [ -n "$first" ] || first=$out
    [ "$out" = "$first" ] || fail "concurrent callers received different results"
  done
  [ "$(tmux_calls "$home")" = "$single" ] \
    || fail "four concurrent callers computed $(tmux_calls "$home") tmux calls of work, one computation makes $single"
  pass "concurrent callers share one computation"
}

test_snapshot_never_starts_a_herdr_server() {
  local home out
  home=$(make_herdr_home herdr-no-start)
  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_SHARED_MAX_AGE=0 \
    FM_SNAPSHOT_CREW_STATE_TIMEOUT=20 "$SNAPSHOT" --json) || fail "snapshot failed over a stopped herdr server"
  printf '%s' "$out" | "$REAL_JQ" -e '.tasks | map(.id) == ["mate-h"]' >/dev/null \
    || fail "snapshot lost the herdr task row: $out"
  [ -s "$home/herdr.log" ] || fail "the fixture never reached herdr, so the check proves nothing"
  if grep -q '^server' "$home/herdr.log"; then
    fail "a read-only snapshot started a herdr server: $(cat "$home/herdr.log")"
  fi
  pass "a snapshot observes a herdr task without starting a herdr server"
}

fm_test_run \
  test_back_to_back_callers_share_one_result \
  test_status_and_task_changes_invalidate_the_shared_result \
  test_review_park_removal_is_visible_on_the_next_read \
  test_shared_records_are_private_and_hold_no_setting_value \
  test_backlog_change_invalidates_the_shared_result \
  test_cleared_captain_call_is_gone_on_the_next_read \
  test_expired_shared_result_is_recomputed \
  test_damaged_shared_result_falls_back_to_a_live_read \
  test_concurrent_callers_share_one_computation \
  test_snapshot_never_starts_a_herdr_server
