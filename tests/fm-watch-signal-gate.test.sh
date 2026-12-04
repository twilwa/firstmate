#!/usr/bin/env bash
# tests/fm-watch-signal-gate.test.sh - the watcher's signal-scan change gate.
#
# Once a status or turn-ended file, its seen marker, and its home-appends
# ledger have all stayed unchanged for a poll, the watcher stops re-reading
# them. These tests pin both halves with a real fm-watch.sh:
#   1. The gate engages: a settled, already-reported file is not re-read every
#      poll (counted through the od calls the status signature makes).
#   2. It still wakes: an append, a same-size replacement, a deleted seen
#      marker, and a touched turn-ended file each wake the watcher on the
#      next poll, exactly as without the gate.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-signal-gate)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
REAL_OD=$(type -P od) || { echo 'skip: no od'; exit 0; }
REAL_SLEEP=$(type -P sleep) || { echo 'skip: no sleep'; exit 0; }
WATCH_PID=
trap 'if [ -n "$WATCH_PID" ]; then kill "$WATCH_PID" 2>/dev/null || true; wait "$WATCH_PID" 2>/dev/null || true; fi; fm_test_cleanup' EXIT

file_sig() { # <file> -> size:mtime, the turn-ended signature
  stat -c '%s:%Y' "$1" 2>/dev/null || /usr/bin/stat -f '%z:%m' "$1"
}

# A home with one reported status file and one reported turn-ended file whose
# inputs have settled, plus an od shim that counts calls.
setup_case() { # <name>
  local dir
  dir=$(make_case "$1")
  CASE="$dir"
  printf 'working [at=%s]: started\n' "$(date +%s)" > "$dir/state/t1.status"
  : > "$dir/state/t1.turn-ended"
  prime_status_seen "$dir/state" "$dir/state/t1.status"
  file_sig "$dir/state/t1.turn-ended" > "$dir/state/.seen-t1_turn-ended"
  cat > "$dir/fakebin/od" <<SH
#!/usr/bin/env bash
printf 'x\n' >> "$dir/od.log"
exec "$REAL_OD" "\$@"
SH
  chmod +x "$dir/fakebin/od"
  : > "$dir/od.log"
  # The gate trusts only inputs whose times are at least two seconds old.
  sleep 3
}

start_watcher() {
  PATH="$CASE/fakebin:$PATH" FM_HOME="$CASE" FM_STATE_OVERRIDE="$CASE/state" \
    FM_CREW_STATE_BIN="$CASE/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$CASE/watch.out" 2> "$CASE/watch.err" &
  WATCH_PID=$!
}

# A slow poll, with a sleep shim that logs each sleep the watcher starts, so a
# change can land just after a poll begins and be settled by the next scan.
start_slow_watcher() {
  cat > "$CASE/fakebin/sleep" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CASE/sleep.log"
exec "$REAL_SLEEP" "\$@"
SH
  chmod +x "$CASE/fakebin/sleep"
  : > "$CASE/sleep.log"
  PATH="$CASE/fakebin:$PATH" FM_HOME="$CASE" FM_STATE_OVERRIDE="$CASE/state" \
    FM_CREW_STATE_BIN="$CASE/fakebin/fm-crew-state.sh" \
    FM_POLL=6 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$CASE/watch.out" 2> "$CASE/watch.err" &
  WATCH_PID=$!
}

poll_sleeps() { awk '$1 + 0 >= 3' "$CASE/sleep.log" | wc -l | tr -d ' '; }

# Wait until the watcher has started its <n>th poll sleep.
wait_poll_sleep() { # <n>
  local i=0
  while [ "$(poll_sleeps)" -lt "$1" ] && [ "$i" -lt 400 ]; do
    kill -0 "$WATCH_PID" 2>/dev/null || fail "watcher exited before poll $1: $(cat "$CASE/watch.out" "$CASE/watch.err")"
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(poll_sleeps)" -ge "$1" ] || fail "the watcher never started poll sleep $1: $(cat "$CASE/sleep.log")"
}

od_calls() { wc -l < "$CASE/od.log" | tr -d ' '; }

# Wait until the watcher has polled several times, then require the od count
# to stand still across further polls: the settled file is no longer re-read.
assert_gate_engaged() { # <label>
  local first second
  sleep 4
  kill -0 "$WATCH_PID" 2>/dev/null || fail "$1: watcher exited before the gate could engage: $(cat "$CASE/watch.out" "$CASE/watch.err")"
  first=$(od_calls)
  sleep 4
  second=$(od_calls)
  [ "$first" -gt 0 ] || fail "$1: the watcher never read the status signature"
  [ "$second" = "$first" ] || fail "$1: settled files were re-read every poll ($first then $second od calls)"
}

# The watcher must exit with a signal wake naming <file> within a few polls.
assert_wakes_for() { # <label> <file-name>
  local i=0
  while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 150 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$WATCH_PID" 2>/dev/null; then
    fail "$1: no wake within 15 seconds: $(cat "$CASE/watch.out" "$CASE/watch.err")"
  fi
  wait "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=
  grep -q "$2" "$CASE/watch.out" || fail "$1: the wake did not name $2: $(cat "$CASE/watch.out")"
}

# At a production-length poll most changes are older than the settle window by
# the next scan, so the key comparison itself, not the settle rule, must see
# them.
test_settled_changes_wake_through_the_key() {
  local tmp before
  setup_case settled-append
  start_slow_watcher
  wait_poll_sleep 2
  before=$(od_calls)
  wait_poll_sleep 3
  [ "$(od_calls)" = "$before" ] || fail "settled-append: the gate did not engage before the change"
  printf 'blocked [at=%s]: need a decision\n' "$(date +%s)" >> "$CASE/state/t1.status"
  assert_wakes_for settled-append t1.status
  setup_case settled-replace
  start_slow_watcher
  wait_poll_sleep 3
  tmp="$CASE/state/t1.status.new"
  cp "$CASE/state/t1.status" "$tmp"
  touch -r "$CASE/state/t1.status" "$tmp"
  mv -f "$tmp" "$CASE/state/t1.status"
  assert_wakes_for settled-replace t1.status
  pass "a change already settled by the next scan still wakes through the change key"
}

test_gate_engages_and_an_append_wakes() {
  setup_case gate-append
  start_watcher
  assert_gate_engaged append
  printf 'blocked [at=%s]: need a decision\n' "$(date +%s)" >> "$CASE/state/t1.status"
  assert_wakes_for append t1.status
  pass "a settled status file is not re-read each poll, and an append to it still wakes"
}

test_same_size_replacement_wakes() {
  local tmp
  setup_case gate-replace
  start_watcher
  assert_gate_engaged replace
  tmp="$CASE/state/t1.status.new"
  cp "$CASE/state/t1.status" "$tmp"
  touch -r "$CASE/state/t1.status" "$tmp"
  mv -f "$tmp" "$CASE/state/t1.status"
  assert_wakes_for replace t1.status
  pass "a same-size replacement of a settled status file still wakes"
}

test_deleted_seen_marker_wakes() {
  setup_case gate-marker
  start_watcher
  assert_gate_engaged marker
  rm -f "$CASE/state/.seen-t1_status"
  assert_wakes_for marker t1.status
  pass "deleting a settled status file's seen marker still wakes"
}

test_touched_turn_ended_wakes() {
  setup_case gate-turn
  start_watcher
  assert_gate_engaged turn-ended
  printf 'x\n' >> "$CASE/state/t1.turn-ended"
  assert_wakes_for turn-ended t1.turn-ended
  pass "a write to a settled turn-ended file still wakes"
}

test_settled_changes_wake_through_the_key
test_gate_engages_and_an_append_wakes
test_same_size_replacement_wakes
test_deleted_seen_marker_wakes
test_touched_turn_ended_wakes
