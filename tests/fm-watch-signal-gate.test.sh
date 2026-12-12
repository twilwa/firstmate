#!/usr/bin/env bash
# tests/fm-watch-signal-gate.test.sh - the watcher's signal-scan change gate.
#
# Once a status or turn-ended file, its seen marker, and its home-appends
# ledger have all stayed unchanged for a poll, the watcher stops re-reading
# them. These tests pin both halves with a real fm-watch.sh:
#   1. The gate engages: a settled, already-reported file is skipped on some
#      polls but never on two in a row (counted through the path-state stat call
#      every status signature makes, so once per full read).
#   2. It still wakes: an append, a same-size replacement, a deleted seen
#      marker, and a touched turn-ended file each wake the watcher on the
#      next poll, exactly as without the gate.
#   3. It never trusts a key twice in a row: a change no key can show is seen
#      within one extra poll, and coarse, truncated or failed stat output is
#      never memoized.
#   4. It scales: a scan's work grows linearly with the files it covers.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-signal-gate)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
REAL_STAT=$(type -P stat) || { echo 'skip: no stat'; exit 0; }
# On Darwin the status signature calls /usr/bin/stat by absolute path, which no
# PATH shim can see, so the read-count assertions run on Linux only.
READS_COUNTED=1
if [ "$(uname)" = Darwin ]; then
  READS_COUNTED=0
  echo '# skip: read-count assertions on Darwin (the counted stat call is made by absolute path there, so the shim cannot see it)'
fi
REAL_SLEEP=$(type -P sleep) || { echo 'skip: no sleep'; exit 0; }
WATCH_PID=
trap 'if [ -n "$WATCH_PID" ]; then kill "$WATCH_PID" 2>/dev/null || true; wait "$WATCH_PID" 2>/dev/null || true; fi; fm_test_cleanup' EXIT

file_sig() { # <file> -> size:mtime, the turn-ended signature
  stat -c '%s:%Y' "$1" 2>/dev/null || /usr/bin/stat -f '%z:%m' "$1"
}

# A home with one reported status file and one reported turn-ended file whose
# inputs have settled, plus a stat shim that counts full reads: the status
# signature's path-state call (stat -c %F:%f on a .status file) is made only by
# a read, and every read of a status file makes it.
setup_case() { # <name>
  local dir
  dir=$(make_case "$1")
  CASE="$dir"
  printf 'working [at=%s]: started\n' "$(date +%s)" > "$dir/state/t1.status"
  : > "$dir/state/t1.turn-ended"
  prime_status_seen "$dir/state" "$dir/state/t1.status"
  file_sig "$dir/state/t1.turn-ended" > "$dir/state/.seen-t1_turn-ended"
  cat > "$dir/fakebin/stat" <<SH
#!/usr/bin/env bash
case "\$*" in *'%F:%f'*.status) printf 'x\n' >> "$dir/read.log" ;; esac
exec "$REAL_STAT" "\$@"
SH
  chmod +x "$dir/fakebin/stat"
  : > "$dir/read.log"
  # The gate trusts only inputs whose times are at least two seconds old.
  sleep 3
}

# A sleep shim that logs each sleep the watcher starts, so a test can count
# polls instead of guessing how long a loaded host takes to reach them.
install_sleep_log() {
  cat > "$CASE/fakebin/sleep" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CASE/sleep.log"
exec "$REAL_SLEEP" "\$@"
SH
  chmod +x "$CASE/fakebin/sleep"
  : > "$CASE/sleep.log"
}

start_watcher() {
  install_sleep_log
  POLL_SLEEP_MIN=1
  PATH="$CASE/fakebin:$PATH" FM_HOME="$CASE" FM_STATE_OVERRIDE="$CASE/state" \
    FM_CREW_STATE_BIN="$CASE/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$CASE/watch.out" 2> "$CASE/watch.err" &
  WATCH_PID=$!
}

# A slow poll, with a sleep shim that logs each sleep the watcher starts, so a
# change can land just after a poll begins and be settled by the next scan.
start_slow_watcher() {
  install_sleep_log
  POLL_SLEEP_MIN=3
  PATH="$CASE/fakebin:$PATH" FM_HOME="$CASE" FM_STATE_OVERRIDE="$CASE/state" \
    FM_CREW_STATE_BIN="$CASE/fakebin/fm-crew-state.sh" \
    FM_POLL=6 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$CASE/watch.out" 2> "$CASE/watch.err" &
  WATCH_PID=$!
}

# Poll sleeps are the logged sleeps of at least POLL_SLEEP_MIN seconds; the
# watcher's short internal waits are fractions of a second.
poll_sleeps() { awk -v min="$POLL_SLEEP_MIN" '$1 + 0 >= min' "$CASE/sleep.log" | wc -l | tr -d ' '; }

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

read_calls() { wc -l < "$CASE/read.log" | tr -d ' '; }

# Sample the read count as each poll sleep starts, from poll 2 on, and compare
# only samples taken exactly one poll apart (a sampler that fell behind a poll
# discards that window). Across those windows require at least one poll that
# read nothing (the gate skipped the settled file) and no two such windows in
# a row (a skipped file is always read in full on the next poll). Counting
# polls, not wall-clock time, keeps a slow start on a loaded host from landing
# first-cycle reads inside a compared window.
assert_gate_engaged() { # <label>
  local n=2 p prev='' prev_p=0 cur skips=0 run=0 windows=0
  while [ "$windows" -lt 3 ] && [ "$n" -le 12 ]; do
    wait_poll_sleep "$n"
    cur=$(read_calls)
    p=$(poll_sleeps)
    if [ -n "$prev" ] && [ "$p" -eq $((prev_p + 1)) ]; then
      windows=$((windows + 1))
      if [ "$READS_COUNTED" = 0 ]; then
        :
      elif [ "$cur" = "$prev" ]; then
        skips=$((skips + 1))
        run=$((run + 1))
        [ "$run" -lt 2 ] || fail "$1: a settled file was skipped on two polls in a row"
      else
        run=0
      fi
    else
      run=0
    fi
    prev=$cur
    prev_p=$p
    n=$((p + 1))
  done
  [ "$READS_COUNTED" = 0 ] || [ "$cur" -gt 0 ] || fail "$1: the watcher never read the status signature"
  [ "$windows" -ge 3 ] || fail "$1: too few one-poll windows to judge the gate"
  [ "$READS_COUNTED" = 0 ] || [ "$skips" -gt 0 ] || fail "$1: settled files were re-read every poll"
}

# The watcher must exit with a signal wake naming <file> within a few polls.
assert_wakes_for() { # <label> <file-name> [tenths-of-a-second]
  local i=0 limit=${3:-150}
  while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt "$limit" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$WATCH_PID" 2>/dev/null; then
    fail "$1: no wake within $((limit / 10)) seconds: $(cat "$CASE/watch.out" "$CASE/watch.err")"
  fi
  wait "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=
  grep -q "$2" "$CASE/watch.out" || fail "$1: the wake did not name $2: $(cat "$CASE/watch.out")"
}

# At a production-length poll most changes are older than the settle window by
# the next scan, so the key comparison itself, not the settle rule, must see
# them.
test_settled_changes_wake_through_the_key() {
  local tmp
  setup_case settled-append
  start_slow_watcher
  wait_poll_sleep 3
  printf 'blocked [at=%s]: need a decision\n' "$(date +%s)" >> "$CASE/state/t1.status"
  assert_wakes_for settled-append t1.status 200
  setup_case settled-replace
  start_slow_watcher
  wait_poll_sleep 3
  tmp="$CASE/state/t1.status.new"
  cp "$CASE/state/t1.status" "$tmp"
  touch -r "$CASE/state/t1.status" "$tmp"
  mv -f "$tmp" "$CASE/state/t1.status"
  assert_wakes_for settled-replace t1.status 200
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
  # The gate is pinned by the append case; poll 3 has the memo primed.
  wait_poll_sleep 3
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
  wait_poll_sleep 3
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

# The scan's own functions, sourced from bin/fm-watch.sh into a scratch home
# whose stat is a shim: a format asking for the batched key (%d:%i:...) gets the
# synthetic rows in STAT_ROWS_MODE, every other stat call runs the real one.
make_stat_shim() { # <dir>
  local real
  real=$(type -P stat)
  cat > "$1/fakebin/stat" <<SH
#!/usr/bin/env bash
case "\$STAT_ROWS_MODE:\$*" in
  real:*) exec "$real" "\$@" ;;
  *%d:%i:*) ;;
  *) exec "$real" "\$@" ;;
esac
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
for p in "\$@"; do
  case "\$STAT_ROWS_MODE" in
    coarse) printf '%s\t100\t100\t1:2:3:81a4:1:1:1:100.000000000:100.000000000:0\n' "\$p" ;;
    truncated) printf '%s\t100\n' "\$p" ;;
    *) printf '%s\t100\t100\t1:2:3:81a4:1:1:1:100.250000000:100.250000000:0\n' "\$p" ;;
  esac
done
[ "\$STAT_ROWS_MODE" != failing ] || exit 1
SH
  chmod +x "$1/fakebin/stat"
}

# Prime one reported status file, scan once, overwrite its seen marker with
# the same number of different bytes (so a metadata key that cannot see the
# write stays equal), then scan twice more. Prints the poll (2 or 3) that
# first reported the file, or "never".
aliased_change_poll() { # <name> <rows-mode>
  local dir
  dir=$(make_case "$1")
  make_stat_shim "$dir"
  printf 'working [at=%s]: started\n' "$(date +%s)" > "$dir/state/t1.status"
  prime_status_seen "$dir/state" "$dir/state/t1.status"
  PATH="$dir/fakebin:$PATH" STAT_ROWS_MODE="$2" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1/bin/fm-watch.sh" || exit 1
    m="$2/state/.seen-t1_status"
    watch_scan_signals
    [ -z "$SIGNAL_SCAN_OUT" ] || { echo "reported before the change: $SIGNAL_SCAN_OUT" >&2; exit 1; }
    n=$(wc -c < "$m")
    head -c "$n" /dev/zero | tr "\\0" x > "$m.new" && cat "$m.new" > "$m" && rm -f "$m.new"
    # Let the real metadata settle, so a real key must show the change itself.
    [ "$STAT_ROWS_MODE" != real ] || sleep 3
    for poll in 2 3; do
      watch_scan_signals
      case "$SIGNAL_SCAN_OUT" in *t1.status*) echo "$poll"; exit 0 ;; esac
    done
    echo never
  ' _ "$ROOT" "$dir"
}

# A settled change the real metadata shows is seen on the very next poll,
# through the key itself. A change the metadata cannot show (the key stays
# equal) must still be seen
# within one extra poll: a skipped file is read in full on the next scan. A
# coarse row (no sub-second times), a truncated row, and a failed batch are
# never memoized, so their change is seen on the very next poll.
test_unseen_change_is_caught_within_one_extra_poll() {
  local got
  got=$(aliased_change_poll alias-real real) || fail "alias-real: probe failed"
  [ "$got" = 2 ] || fail "a settled change real metadata shows was not seen on the next poll (got $got)"
  got=$(aliased_change_poll alias-fine fine) || fail "alias-fine: probe failed"
  case "$got" in 2|3) ;; *) fail "an aliased change with an equal key was never seen (got $got)" ;; esac
  got=$(aliased_change_poll alias-coarse coarse) || fail "alias-coarse: probe failed"
  [ "$got" = 2 ] || fail "a coarse-timestamp key was trusted (change first seen at poll $got)"
  got=$(aliased_change_poll alias-truncated truncated) || fail "alias-truncated: probe failed"
  [ "$got" = 2 ] || fail "a truncated stat row became a key (change first seen at poll $got)"
  got=$(aliased_change_poll alias-failing failing) || fail "alias-failing: probe failed"
  [ "$got" = 2 ] || fail "a failed stat batch produced keys (change first seen at poll $got)"
  pass "a change no key can show is seen within one extra poll, and doubtful stat rows are never memoized"
}

# A scratch home of <tasks> settled, reported status files with no home-appends
# ledger. Prints its directory.
build_ops_state() { # <name> <tasks>
  local dir
  dir=$(make_case "$1")
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1/bin/fm-wake-lib.sh" || exit 1
    for n in $(seq 1 "$3"); do
      printf "working: started\n" > "$2/state/t$n.status"
      fm_wake_status_mark_current "$2/state" "$2/state/t$n.status" || exit 1
    done
  ' _ "$ROOT" "$dir" "$2" || return 1
  printf '%s' "$dir"
}

# Work units (stat rows parsed, files visited, memo entries compared) of the
# second of two scans over <dir>'s <tasks> status files, then of a third scan
# after every other seen marker is deleted. Prints both counts.
scan_ops() { # <dir> <tasks>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" bash -c '
    . "$1/bin/fm-watch.sh" || exit 1
    watch_scan_signals
    [ -z "$SIGNAL_SCAN_OUT" ] || { echo "unexpected wake: $SIGNAL_SCAN_OUT" >&2; exit 1; }
    [ "${#SIGNAL_SCAN_MEMO_PATHS[@]}" -eq "$2" ] || { echo "the gate keyed ${#SIGNAL_SCAN_MEMO_PATHS[@]} of $2 files" >&2; exit 1; }
    SIGNAL_SCAN_OPS=0
    watch_scan_signals || exit 1
    [ -z "$SIGNAL_SCAN_OUT" ] || { echo "unexpected wake: $SIGNAL_SCAN_OUT" >&2; exit 1; }
    settled=$SIGNAL_SCAN_OPS
    # Every other file loses its seen marker: those files get no key and wake.
    i=0
    for m in "$STATE"/.seen-*_status; do
      i=$((i + 1))
      [ $((i % 2)) -eq 0 ] || rm -f "$m"
    done
    SIGNAL_SCAN_OPS=0
    watch_scan_signals || exit 1
    [ -n "$SIGNAL_SCAN_OUT" ] || { echo "no wake after deleting seen markers" >&2; exit 1; }
    echo "$settled $SIGNAL_SCAN_OPS"
  ' _ "$ROOT" "$2"
}

check_scan_ops() { # <dir> <tasks>
  local out ops missing
  out=$(scan_ops "$1" "$2") || fail "ops: the $2-file scan failed"
  ops=${out%% *}
  missing=${out#* }
  printf 'scan work units: %s files %s settled, %s with half the seen markers gone\n' "$2" "$ops" "$missing"
  [ "$ops" -gt 0 ] 2>/dev/null || fail "ops: the $2-file scan counted no work"
  [ "$missing" -gt 0 ] 2>/dev/null || fail "ops: the $2-file scan without markers counted no work"
  [ "$ops" -le $(($2 * 6)) ] || fail "ops: $2 files cost $ops work units (more than 6 per file)"
  [ "$missing" -le $(($2 * 6)) ] || fail "ops: $2 files missing markers cost $missing work units (more than 6 per file)"
}

# The scan runs on every poll, so its own work must grow linearly with the
# files it covers, including the common case of no home-appends ledger and
# files with no seen marker: at
# most a fixed number of work units per file at 8, 32 and 128 files (the
# quadratic lookup this replaced cost over 30,000 comparisons at 128).
test_scan_work_grows_linearly() {
  local d8 d32 d128
  d8=$(build_ops_state ops-8 8) || fail "ops: building 8 files failed"
  d32=$(build_ops_state ops-32 32) || fail "ops: building 32 files failed"
  d128=$(build_ops_state ops-128 128) || fail "ops: building 128 files failed"
  # The gate trusts only inputs whose times are at least two seconds old.
  sleep 3
  check_scan_ops "$d8" 8
  check_scan_ops "$d32" 32
  check_scan_ops "$d128" 128
  pass "a scan's work grows linearly with its files, with or without ledgers"
}

# The watcher's builtin readers must give what the commands they replace give:
# a file holding a NUL byte reads as $(cat) reads it, a directory fails as cat
# fails, and a process whose name holds a newline and a closing parenthesis
# has the process group ps reports.
test_evidence_readers_match_the_old_reads() {
  local dir out
  dir=$(make_case readers)
  printf 'first\000second\n' > "$dir/nul"
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1/bin/fm-watch.sh" || exit 1
    watch_file_to v "$2/nul" 2>/dev/null; printf "nul=[%s]\n" "$v"
    if watch_file_to v "$2/state"; then echo dir=read; else echo dir=failed; fi
    if [ -w /proc/self/comm ] && type -P perl >/dev/null; then
      perl -e '"'"'open my $f, ">", "/proc/self/comm" or exit 1; syswrite $f, "x) 1 2 3\n4)"; close $f; sleep 20'"'"' &
      kid=$!
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        case "$(cat "/proc/$kid/comm" 2>/dev/null)" in *4*) break ;; esac
        sleep 0.2
      done
      watcher_pgid_of "$kid"
      echo "pgid=[$WATCHER_PGID] ps=[$(ps -o pgid= -p "$kid" | tr -d " ")]"
      kill "$kid"
    fi
  ' _ "$ROOT" "$dir" 2>/dev/null)
  case "$out" in *"nul=[firstsecond]"*) ;; *) fail "readers: a NUL byte cut the file short: $out" ;; esac
  case "$out" in *"dir=failed"*) ;; *) fail "readers: reading a directory succeeded: $out" ;; esac
  case "$out" in
    *pgid=*)
      out=${out##*pgid=[}
      [ "${out%%]*}" = "${out##*ps=[}" ] || [ "${out%%]*}]" = "${out##*ps=[}" ] \
        || fail "readers: an odd process name gave the wrong group: $out"
      ;;
  esac
  pass "the builtin readers give what cat and ps give"
}

test_settled_changes_wake_through_the_key
test_gate_engages_and_an_append_wakes
test_same_size_replacement_wakes
test_deleted_seen_marker_wakes
test_touched_turn_ended_wakes
test_unseen_change_is_caught_within_one_extra_poll
test_scan_work_grows_linearly
test_evidence_readers_match_the_old_reads
