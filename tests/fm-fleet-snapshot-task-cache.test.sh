#!/usr/bin/env bash
# Behavior tests for the fleet snapshot's per-task row cache: a warm run must
# print exactly what an uncached run prints for the same inputs, and every
# input change, a new or removed task, and a damaged cache record must be
# answered by recomputation rather than by a stale row.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-fleet-snapshot-task-cache)
NOW=2026-07-20T12:00:00Z
NOW_EPOCH=1784548800

REAL_JQ=$(type -P jq 2>/dev/null) || { echo "skip: jq not found"; exit 0; }
REAL_STAT=$(type -P stat)

make_fakebin() {  # <dir>
  local fb
  fb=$(fm_fakebin "$1")
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  list-windows) sed -n 's/^window=[^:]*://p' "${FM_HOME:?}"/state/*.meta ;;
  display-message) printf 'codex\n' ;;
  capture-pane) printf 'all quiet\n> \n' ;;
esac
exit 0
SH
  # Counts jq launches so a test can tell recomputation from a cache hit by
  # the work a run does, without reading the cache record's contents.
  # The real jq is an absolute path resolved before PATH changes, so the shim
  # can never call itself.
  cat > "$fb/jq" <<SH
#!/usr/bin/env bash
printf 'x\n' >> "\${FM_TEST_JQ_COUNT:-/dev/null}"
exec '$REAL_JQ' "\$@"
SH
  # With FM_TEST_STAT_APPEND set, the first identity read that names that file
  # appends FM_TEST_STAT_LINE to it once it has printed, so the file changes
  # after its cache key was read and before the task's worker captures it.
  # With FM_TEST_STAT_TOUCH set, the FM_TEST_STAT_TOUCH_AT-th identity read
  # rewrites that file's times once it has printed, so the code's identity
  # changes at a chosen point of the run.
  cat > "$fb/stat" <<SH
#!/usr/bin/env bash
'$REAL_STAT' "\$@"
rc=\$?
[ "\${3:-}" = '%d|%i|%s|%y|%z|%n' ] || exit \$rc
if [ -n "\${FM_TEST_STAT_APPEND:-}" ] && [ ! -e "\$FM_TEST_STAT_APPEND.appended" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = "\$FM_TEST_STAT_APPEND" ]; then
      : > "\$FM_TEST_STAT_APPEND.appended"
      printf '%s\\n' "\$FM_TEST_STAT_LINE" >> "\$FM_TEST_STAT_APPEND"
      break
    fi
  done
fi
if [ -n "\${FM_TEST_STAT_TOUCH:-}" ]; then
  printf 'x\\n' >> "\$FM_TEST_STAT_TOUCH.count"
  if [ "\$(wc -l < "\$FM_TEST_STAT_TOUCH.count")" -eq "\${FM_TEST_STAT_TOUCH_AT:-1}" ]; then
    touch "\$FM_TEST_STAT_TOUCH"
  fi
fi
exit \$rc
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/jq" "$fb/stat"
  printf '%s\n' "$fb"
}

make_home() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects/wt-a" "$home/projects/wt-b" "$home/config"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
- [x] old-task - Old Task (repo: alpha) (kind: ship) (merged 2026-07-06)
EOF
  fm_write_meta "$home/state/mate-a.meta" \
    "window=firstmate:fm-mate-a" \
    "worktree=$home/projects/wt-a" \
    "project=alpha" "harness=claude" "model=first-model" "kind=secondmate" "mode=secondmate"
  printf '%s\n' \
    'working [at=1784540000]: started' \
    'needs-decision [at=1784541000] [key=api-shape]: choose an API shape' \
    'working [at=1784542000]: see https://github.com/kunchenguid/firstmate/pull/41 for context' \
    > "$home/state/mate-a.status"
  fm_write_meta "$home/state/mate-b.meta" \
    "window=firstmate:fm-mate-b" \
    "worktree=$home/projects/wt-b" \
    "project=alpha" "harness=codex" "kind=secondmate" "mode=secondmate"
  printf '%s\n' 'blocked [at=1784543000] [key=need-creds]: need a token' > "$home/state/mate-b.status"
  mkdir -p "$home/data/mate-b"
  printf '# Scout\n' > "$home/data/mate-b/report.md"
  printf '%s\n' "$home"
}

# snap <home> <fakebin>: one pinned-clock snapshot using the home's cache.
# Output is printed with sorted keys: the backlog decoder's Perl hash order
# already varies from run to run with or without any cache, so the comparable
# form is the canonical one; every value and array order is still compared.
snap() {
  local home=$1 fakebin=$2 out
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=$NOW FM_SNAPSHOT_NOW_EPOCH=$NOW_EPOCH \
    "${SNAP_SCRIPT:-$SNAPSHOT}" --json) || return 1
  printf '%s\n' "$out" | "$REAL_JQ" -S .
}

# uncached <home> <fakebin>: a run that computes every row from its inputs. The
# home's warm cache is moved aside for the run and restored afterwards, so the
# cached runs under test keep relying on it.
uncached() {
  local cache="$1/state/fleet-snapshot-task-cache" aside out rc=0
  aside=$(mktemp -d "$TMP_ROOT/uncached.XXXXXX") || return 1
  if [ -e "$cache" ]; then mv "$cache" "$aside/cache" || return 1; fi
  out=$(snap "$1" "$2") || rc=1
  rm -rf "$cache"
  if [ -e "$aside/cache" ]; then mv "$aside/cache" "$cache" || return 1; fi
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out"
}

jq_count() {  # <count-file>
  if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else printf '0'; fi
}

assert_same_as_uncached() {  # <home> <fakebin> <cached-output> <label>
  local fresh
  fresh=$(uncached "$1" "$2") || fail "$4: uncached snapshot failed"
  [ "$3" = "$fresh" ] || {
    diff <(printf '%s\n' "$fresh") <(printf '%s\n' "$3") | head -40 >&2
    fail "$4: cached output differs from an uncached run"
  }
}

test_warm_run_is_byte_identical_and_reuses_rows() {
  local home fakebin cold warm count_file cold_jq warm_jq
  home=$(make_home identical)
  fakebin=$(make_fakebin "$home")
  count_file="$home/jq-count"
  cold=$(FM_TEST_JQ_COUNT="$count_file" snap "$home" "$fakebin") || fail "cold snapshot failed"
  cold_jq=$(jq_count "$count_file"); rm -f "$count_file"
  warm=$(FM_TEST_JQ_COUNT="$count_file" snap "$home" "$fakebin") || fail "warm snapshot failed"
  warm_jq=$(jq_count "$count_file")
  [ "$cold" = "$warm" ] || fail "warm output differs from the cold run that filled the cache"
  assert_same_as_uncached "$home" "$fakebin" "$warm" "unchanged fleet"
  printf '%s' "$warm" | "$REAL_JQ" -e '
    (.tasks | map(.id)) == ["mate-a","mate-b"]
    and (.tasks[] | select(.id == "mate-a") | .hints.open_decisions | map(.key)) == ["api-shape"]
    and (.tasks[] | select(.id == "mate-a") | .pr.url) == "https://github.com/kunchenguid/firstmate/pull/41"
    and (.tasks[] | select(.id == "mate-a") | .paths.status_log.last_event.age_seconds) == 6800
  ' >/dev/null || fail "fixture rows are not the ones this test relies on: $warm"
  # Two tasks with unchanged inputs: the warm run must do measurably less work.
  [ "$warm_jq" -lt "$cold_jq" ] \
    || fail "warm run recomputed unchanged rows (jq launches cold=$cold_jq warm=$warm_jq)"
  pass "warm snapshot is byte-identical to an uncached run and reuses unchanged rows"
}

test_changed_status_line_recomputes_that_row() {
  local home fakebin before after count_file warm_jq changed_jq
  home=$(make_home status-change)
  fakebin=$(make_fakebin "$home")
  count_file="$home/jq-count"
  snap "$home" "$fakebin" >/dev/null || fail "priming snapshot failed"
  before=$(FM_TEST_JQ_COUNT="$count_file" snap "$home" "$fakebin") || fail "warm snapshot failed"
  warm_jq=$(jq_count "$count_file"); rm -f "$count_file"
  printf '%s\n' 'resolved [at=1784544000] [key=api-shape]: use REST' >> "$home/state/mate-a.status"
  after=$(FM_TEST_JQ_COUNT="$count_file" snap "$home" "$fakebin") || fail "post-change snapshot failed"
  changed_jq=$(jq_count "$count_file")
  [ "$before" != "$after" ] || fail "a new status line did not change the snapshot"
  printf '%s' "$after" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-a")
    | (.hints.open_decisions | length) == 0
      and .paths.status_log.last_event.state == "resolved"
  ' >/dev/null || fail "resolved decision still served from the stale row: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "changed status line"
  [ "$changed_jq" -gt "$warm_jq" ] \
    || fail "changed task was not recomputed (jq launches warm=$warm_jq changed=$changed_jq)"
  pass "a changed status line recomputes that task's row"
}

test_same_size_rewrite_with_restored_mtime_recomputes() {
  local home fakebin after stamp
  home=$(make_home same-size)
  fakebin=$(make_fakebin "$home")
  printf '%s\n' 'blocked [at=1784543000] [key=need-creds]: need a token' > "$home/state/mate-b.status"
  touch -t 202001010000 "$home/state/mate-b.status"
  snap "$home" "$fakebin" >/dev/null || fail "priming snapshot failed"
  # Same byte length and the same restored modification time: only the change
  # time still moves, and it must be enough to invalidate the row.
  printf '%s\n' 'blocked [at=1784543000] [key=need-credz]: need a token' > "$home/state/mate-b.status"
  touch -t 202001010000 "$home/state/mate-b.status"
  stamp=$(wc -c < "$home/state/mate-b.status" | tr -d ' ')
  [ "$stamp" = 55 ] || fail "fixture rewrite changed size ($stamp)"
  after=$(snap "$home" "$fakebin") || fail "post-change snapshot failed"
  printf '%s' "$after" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-b") | (.hints.open_decisions | map(.key)) == ["need-credz"]
  ' >/dev/null || fail "same-size rewrite served the stale row: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "same-size rewrite"
  pass "a same-size rewrite with a restored mtime still recomputes the row"
}

test_changed_meta_recomputes_that_row() {
  local home fakebin before after
  home=$(make_home meta-change)
  fakebin=$(make_fakebin "$home")
  printf '%s\n' \
    'needs-decision [at=1784541000] [key=api-shape]: choose an API shape' \
    'done [at=1784542000]: shipped' > "$home/state/mate-a.status"
  fm_write_meta "$home/state/mate-a.meta" \
    "window=firstmate:fm-mate-a" \
    "worktree=$home/projects/wt-a" \
    "project=alpha" "harness=claude" "model=first-model" "kind=ship" "mode=no-mistakes"
  snap "$home" "$fakebin" >/dev/null || fail "priming snapshot failed"
  before=$(snap "$home" "$fakebin") || fail "warm snapshot failed"
  # The open-decision fold depends on the task kind recorded in metadata: a
  # ship's done line closes its decisions, a secondmate's does not.
  fm_write_meta "$home/state/mate-a.meta" \
    "window=firstmate:fm-mate-a" \
    "worktree=$home/projects/wt-a" \
    "project=alpha" "harness=claude" "model=second-model" "kind=secondmate" "mode=secondmate"
  after=$(snap "$home" "$fakebin") || fail "post-change snapshot failed"
  printf '%s' "$before" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-a") | (.hints.open_decisions | length) == 0
  ' >/dev/null || fail "fixture premise: a ship done line should close its decision: $before"
  printf '%s' "$after" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-a")
    | .kind == "secondmate" and .model == "second-model"
      and (.hints.open_decisions | map(.key)) == ["api-shape"]
  ' >/dev/null || fail "changed metadata served the stale row: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "changed meta"
  pass "changed metadata recomputes that task's row"
}

test_new_and_removed_tasks() {
  local home fakebin after
  home=$(make_home add-remove)
  fakebin=$(make_fakebin "$home")
  snap "$home" "$fakebin" >/dev/null || fail "priming snapshot failed"
  mkdir -p "$home/projects/wt-new"
  fm_write_meta "$home/state/new-task.meta" \
    "window=firstmate:fm-new-task" \
    "worktree=$home/projects/wt-new" \
    "project=alpha" "harness=codex" "kind=secondmate" "mode=secondmate"
  printf '%s\n' 'needs-decision [at=1784545000] [key=pick-db]: choose a database' > "$home/state/new-task.status"
  after=$(snap "$home" "$fakebin") || fail "snapshot with a new task failed"
  printf '%s' "$after" | "$REAL_JQ" -e '
    (.tasks | map(.id)) == ["mate-a","mate-b","new-task"]
    and (.tasks[] | select(.id == "new-task") | .hints.open_decisions | map(.key)) == ["pick-db"]
  ' >/dev/null || fail "new task missing or wrong: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "new task"

  rm -f "$home/state/mate-a.meta" "$home/state/mate-a.status"
  after=$(snap "$home" "$fakebin") || fail "snapshot after removing a task failed"
  printf '%s' "$after" | "$REAL_JQ" -e '(.tasks | map(.id)) == ["mate-b","new-task"]' >/dev/null \
    || fail "removed task still reported: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "removed task"
  # A task that comes back under the same id with different inputs must not
  # inherit the removed task's row.
  fm_write_meta "$home/state/mate-a.meta" \
    "window=firstmate:fm-mate-a" \
    "worktree=$home/projects/wt-a" \
    "project=alpha" "harness=claude" "kind=secondmate" "mode=secondmate"
  printf '%s\n' 'working [at=1784546000]: fresh start' > "$home/state/mate-a.status"
  after=$(snap "$home" "$fakebin") || fail "snapshot after re-adding a task failed"
  printf '%s' "$after" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-a")
    | (.hints.open_decisions | length) == 0 and .pr.url == null
  ' >/dev/null || fail "re-added task inherited the removed task's row: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "re-added task"
  pass "new tasks appear, removed tasks disappear, and a reused id gets a fresh row"
}

test_input_changed_during_capture_is_recomputed() {
  local home fakebin after marker
  if [ "$(uname -s)" = Darwin ]; then
    pass "skip: the identity-read seam uses GNU stat from PATH"
    return 0
  fi
  home=$(make_home capture-race)
  fakebin=$(make_fakebin "$home")
  marker="$home/state/mate-a.status.appended"
  snap "$home" "$fakebin" >/dev/null || fail "priming snapshot failed"
  after=$(FM_TEST_STAT_APPEND="$home/state/mate-a.status" \
    FM_TEST_STAT_LINE='needs-decision [at=1784544000] [key=late-call]: decide late' \
    snap "$home" "$fakebin") || fail "snapshot with a status change during capture failed"
  [ -e "$marker" ] || fail "fixture premise: the status file did not change after its key was read"
  rm -f "$marker"
  printf '%s' "$after" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-a")
    | (.hints.open_decisions | map(.key)) == ["api-shape","late-call"]
      and .paths.status_log.last_event.state == "needs-decision"
  ' >/dev/null || fail "a status change during capture was served from the stale row: $after"
  assert_same_as_uncached "$home" "$fakebin" "$after" "status change during capture"
  after=$(snap "$home" "$fakebin") || fail "snapshot after the capture race failed"
  assert_same_as_uncached "$home" "$fakebin" "$after" "row after the capture race"
  pass "a status change between the key read and the capture recomputes the row"
}

test_damaged_cache_is_discarded_and_rebuilt() {
  local home fakebin cache entry after damage count
  home=$(make_home damaged)
  fakebin=$(make_fakebin "$home")
  cache="$home/state/fleet-snapshot-task-cache"
  for damage in garbage truncated version empty; do
    snap "$home" "$fakebin" >/dev/null || fail "$damage: priming snapshot failed"
    count=0
    for entry in "$cache"/*.entry; do
      [ -f "$entry" ] || continue
      count=$((count + 1))
      case "$damage" in
        garbage) printf 'not a cache record\n\x01\x02{"tasks":' > "$entry" ;;
        truncated) head -c 40 "$entry" > "$entry.cut" && mv "$entry.cut" "$entry" ;;
        version)
          # A stale payload under a still-matching key: only the header check
          # can reject it.
          { printf 'fm-fleet-snapshot-task-cache v0\n'; tail -n +2 "$entry" \
              | sed 's/^open_decisions .*/open_decisions [{"key":"stale","verb":"blocked","summary":"x"}]/'; } \
            > "$entry.old" && mv "$entry.old" "$entry" ;;
        empty) : > "$entry" ;;
      esac
    done
    [ "$count" -eq 2 ] || fail "$damage: expected one cache record per task in $cache, found $count"
    # Change the inputs behind the damaged records too, so a record that was
    # trusted rather than discarded would surface a stale answer.
    printf '%s\n' "resolved [at=1784544000] [key=need-creds]: $damage handled" >> "$home/state/mate-b.status"
    after=$(snap "$home" "$fakebin") || fail "$damage: snapshot with a damaged cache failed"
    printf '%s' "$after" | "$REAL_JQ" -e '[.tasks[].hints.open_decisions[].key] | index("stale") == null' \
      >/dev/null || fail "$damage: a damaged cache record was served: $after"
    assert_same_as_uncached "$home" "$fakebin" "$after" "$damage cache record"
    after=$(snap "$home" "$fakebin") || fail "$damage: snapshot after rebuild failed"
    assert_same_as_uncached "$home" "$fakebin" "$after" "$damage cache record rebuilt"
    printf '%s\n' "blocked [at=1784545000] [key=need-creds]: $damage again" >> "$home/state/mate-b.status"
  done
  pass "garbage, truncated, wrong-version, and empty cache records are discarded and rebuilt"
}

test_invalid_cached_json_under_matching_key_is_rebuilt() {
  local home fakebin cache entry after line
  home=$(make_home bad-json)
  fakebin=$(make_fakebin "$home")
  cache="$home/state/fleet-snapshot-task-cache"
  snap "$home" "$fakebin" >/dev/null || fail "priming snapshot failed"
  # Inputs stay unchanged, so every key still matches: only validating the
  # payload itself can keep this record from being trusted.
  for entry in "$cache"/mate-a.entry "$cache"/mate-b.entry; do
    [ -f "$entry" ] || fail "fixture premise: no cache record at $entry"
    sed 's/^open_decisions .*/open_decisions [garbage]/' "$entry" > "$entry.bad" && mv "$entry.bad" "$entry"
  done
  after=$(snap "$home" "$fakebin") || fail "snapshot with an invalid cached payload failed"
  assert_same_as_uncached "$home" "$fakebin" "$after" "invalid cached payload"
  for entry in "$cache"/mate-a.entry "$cache"/mate-b.entry; do
    line=$(sed -n 's/^open_decisions //p' "$entry")
    printf '%s' "$line" | "$REAL_JQ" -e 'type == "array"' >/dev/null 2>&1 \
      || fail "the invalid cache record was not rewritten: $entry holds open_decisions $line"
  done
  after=$(snap "$home" "$fakebin") || fail "snapshot after the rebuild failed"
  assert_same_as_uncached "$home" "$fakebin" "$after" "rebuilt cache record"
  pass "a matching-key record with invalid cached JSON is recomputed and rewritten"
}

# entries_digest <cache-dir>: every entry's name, bytes, and modification time,
# so a test can tell whether a run wrote any entry.
entries_digest() {
  local entry
  for entry in "$1"/*.entry; do
    [ -f "$entry" ] || continue
    printf '%s %s %s\n' "${entry##*/}" "$(cksum < "$entry")" "$("$REAL_STAT" -c %Y.%y "$entry" 2>/dev/null)"
  done
}

test_code_changed_mid_run_is_not_cached() {
  local home fakebin code cache before after case_at
  if [ "$(uname -s)" = Darwin ]; then
    pass "skip: the identity-read seam uses GNU stat from PATH"
    return 0
  fi
  for case_at in 1 2; do
    home=$(make_home code-change-$case_at)
    fakebin=$(make_fakebin "$home")
    code=$TMP_ROOT/code-$case_at
    mkdir -p "$code"
    cp -R "$ROOT/bin" "$code/bin"
    local SNAP_SCRIPT=$code/bin/fm-fleet-snapshot.sh
    cache="$home/state/fleet-snapshot-task-cache"
    snap "$home" "$fakebin" >/dev/null || fail "at $case_at: priming snapshot failed"
    # A changed input makes mate-b a miss, so this run would normally write.
    printf '%s\n' 'working [at=1784546000]: moved on' >> "$home/state/mate-b.status"
    before=$(entries_digest "$cache")
    [ -n "$before" ] || fail "at $case_at: fixture premise: priming wrote no cache entries"
    # Identity read 1 is the start-of-run code identity, read 2 the key read:
    # touching the classifier after read 1 changes the code before keys are
    # built, and after read 2 changes it between the key read and the write.
    after=$(FM_TEST_STAT_TOUCH="$code/bin/fm-classify-lib.sh" FM_TEST_STAT_TOUCH_AT=$case_at \
      snap "$home" "$fakebin") || fail "at $case_at: snapshot with a code change mid-run failed"
    [ -e "$code/bin/fm-classify-lib.sh.count" ] || fail "at $case_at: fixture premise: no identity read was seen"
    [ "$(entries_digest "$cache")" = "$before" ] \
      || fail "at $case_at: a run whose code changed mid-run wrote the cache"
    printf '%s' "$after" | "$REAL_JQ" -e '
      .tasks[] | select(.id == "mate-b") | .paths.status_log.last_event.state == "working"
    ' >/dev/null || fail "at $case_at: the changed task was not computed fresh: $after"
    assert_same_as_uncached "$home" "$fakebin" "$after" "code change at identity read $case_at"
  done
  pass "a code identity change mid-run computes rows fresh and writes no cache entry"
}

test_whole_second_times_are_never_cached() {
  local home fakebin cache after
  home=$(make_home whole-second)
  fakebin=$(make_fakebin "$home")
  cache="$home/state/fleet-snapshot-task-cache"
  touch -t 202607201100.00 "$home/state/mate-a.status"
  snap "$home" "$fakebin" >/dev/null || fail "first snapshot failed"
  [ ! -e "$cache/mate-a.entry" ] || fail "a status file with a whole-second time was cached"
  [ -e "$cache/mate-b.entry" ] || fail "fixture premise: the sub-second task was not cached"
  # A same-size rewrite that restores the same whole-second time is what a
  # whole-second key could not see; with no key it must still show up.
  sed 's/choose an API shape/choose an API shapf/' "$home/state/mate-a.status" > "$home/state/mate-a.status.new"
  mv "$home/state/mate-a.status.new" "$home/state/mate-a.status"
  touch -t 202607201100.00 "$home/state/mate-a.status"
  after=$(snap "$home" "$fakebin") || fail "snapshot after the restored-time rewrite failed"
  printf '%s' "$after" | "$REAL_JQ" -e '
    .tasks[] | select(.id == "mate-a") | .hints.open_decisions[] | select(.key == "api-shape")
    | .summary == "choose an API shapf"
  ' >/dev/null || fail "a whole-second rewrite was served from a stale row: $after"
  [ ! -e "$cache/mate-a.entry" ] || fail "a whole-second status file was cached on the second run"
  assert_same_as_uncached "$home" "$fakebin" "$after" "whole-second status time"
  pass "an input with a whole-second time is computed fresh and never cached"
}

test_scout_reports_match_uncached_listing() {
  local home fakebin out
  home=$(make_home reports)
  fakebin=$(make_fakebin "$home")
  mkdir -p "$home/data/zeta-report" "$home/data/alpha report" "$home/data/no-report"
  printf '# z\n' > "$home/data/zeta-report/report.md"
  printf '# a\n' > "$home/data/alpha report/report.md"
  out=$(snap "$home" "$fakebin") || fail "snapshot failed"
  # shellcheck disable=SC2016  # $data is a jq variable.
  printf '%s' "$out" | "$REAL_JQ" -e --arg data "$home/data" '
    .scout_reports == [
      {id:"alpha report",path:($data + "/alpha report/report.md"),kind:"scout"},
      {id:"mate-b",path:($data + "/mate-b/report.md"),kind:"secondmate"},
      {id:"zeta-report",path:($data + "/zeta-report/report.md"),kind:"scout"}
    ]
  ' >/dev/null || fail "scout report listing wrong: $(printf '%s' "$out" | "$REAL_JQ" -c .scout_reports)"
  pass "scout report pointers keep their ids, paths, and order"
}

fm_test_run \
  test_warm_run_is_byte_identical_and_reuses_rows \
  test_changed_status_line_recomputes_that_row \
  test_same_size_rewrite_with_restored_mtime_recomputes \
  test_changed_meta_recomputes_that_row \
  test_new_and_removed_tasks \
  test_input_changed_during_capture_is_recomputed \
  test_damaged_cache_is_discarded_and_rebuilt \
  test_invalid_cached_json_under_matching_key_is_rebuilt \
  test_code_changed_mid_run_is_not_cached \
  test_whole_second_times_are_never_cached \
  test_scout_reports_match_uncached_listing
