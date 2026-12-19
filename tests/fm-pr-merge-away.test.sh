#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh under the away posture: merge authority from the
# away record and the review ledger's merge decision, the supervision branch
# actor, waivers refused while away, signal safety while a waiver decision is
# staged, and serialization against away-record changes. Shared fixtures live in
# tests/pr-merge-helpers.sh.
set -u

# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-merge-away-tests)

# The practical effect of the fix: while away, a private repository's plan-gated 403
# must no longer refuse the merge the way any other unreadable queue response
# does.
test_away_plan_gated_403_does_not_block_the_merge() {
  local case_dir rc url head
  head=cececececececececececececececececececece
  url=https://github.com/example/repo/pull/91
  case_dir=$(make_case away-plan-gated-403)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature (HTTP 403)\n' \
    > "$case_dir/github-rules-fail-body"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_merge_decision "$case_dir" 91
  write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-plan-gated-403: a private repo's plan-gated 403 must not block an away merge"
  assert_logged_gh_merge "$case_dir" 91 example/repo --squash
  pass "away merge proceeds on a plan-gated 403 because that repository cannot have a merge queue"
}

# While away, no red-check waiver reaches a merge decision: both review-wrapper
# entry points refuse before publishing one, and the guard refuses a ledger
# decision that carries a waiver, even one recorded before the away posture.
test_away_posture_publishes_and_accepts_no_waiver_decision() {
  local case_dir rc head url ledger low decision label timing expected n=1
  head=a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6
  low='[{"filename":"tests/widget.test.sh","status":"modified","additions":10,"deletions":2}]'
  url=https://github.com/example/repo/pull/109

  # The away record exists before the request (no forge read at all), or is
  # published while the wrapper collects its live snapshot; either way the
  # ledger stays byte-identical.
  for timing in present during; do
    for label in merge merge-decision; do
      case_dir=$(make_case "away-review-$label-waiver-$timing")
      mkdir -p "$case_dir/wt" "$case_dir/home"
      add_gh_mocks "$case_dir" "$head"
      write_github_rollup_json "$case_dir" "$head" \
        "$(check_run lint COMPLETED FAILURE)" \
        "$(check_run unit COMPLETED FAILURE)"
      review_pull_request_for_merge "$case_dir" 109 "$low" no-attest
      write_away_record "$case_dir" --words 'keep the lanes running'
      [ "$timing" = present ] || mv "$case_dir/state/.afk-contract" "$case_dir/away-record-after-view"
      ledger="$case_dir/home/data/pr-review-ledger/github--example--repo--109.json"
      cp "$ledger" "$case_dir/ledger-before.json"
      : > "$case_dir/gh.log"
      set +e
      if [ "$label" = merge ]; then
        FM_TEST_MERGE_VIA_REVIEW=1 FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
          --allow-red lint --allow-red unit > "$case_dir/stdout" 2> "$case_dir/stderr"
      else
        FM_TEST_REVIEW_SUBCOMMAND=merge-decision FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" "$url" \
          --allowed-red-check lint --allowed-red-check unit > "$case_dir/stdout" 2> "$case_dir/stderr"
      fi
      rc=$?
      set -e
      expect_code 2 "$rc" "away-review-$label-waiver-$timing: a waiver must be refused while away"
      assert_grep 'attended-only' "$case_dir/stderr" \
        "away-review-$label-waiver-$timing: the refusal did not name attended-only"
      assert_no_grep 'pr merge' "$case_dir/gh.log" \
        "away-review-$label-waiver-$timing: gh pr merge ran despite an away waiver"
      cmp -s "$case_dir/ledger-before.json" "$ledger" \
        || fail "away-review-$label-waiver-$timing: the refused waiver request changed the review ledger"
      if [ "$timing" = present ]; then
        [ ! -s "$case_dir/gh.log" ] \
          || fail "away-review-$label-waiver-$timing: the forge was read before the away refusal: $(cat "$case_dir/gh.log")"
      else
        assert_grep 'statusCheckRollup' "$case_dir/gh.log" \
          "away-review-$label-waiver-$timing: the away record was not placed during snapshot collection"
      fi
    done
  done

  for decision in \
    "waives no red check|{\"decision\":\"merge\",\"reviewed_head\":\"$head\",\"verified_head\":\"$head\",\"allowed_red_check\":null,\"allowed_red_checks\":[\"lint\"]}" \
    "waives no red check|{\"decision\":\"merge\",\"reviewed_head\":\"$head\",\"verified_head\":\"$head\",\"allowed_red_check\":\"lint\"}" \
    "goes through bin/fm-pr-review.sh merge|{\"decision\":\"merge\",\"reviewed_head\":\"$head\",\"verified_head\":\"$head\",\"allowed_red_check\":null,\"allowed_red_checks\":true}"; do
    expected=${decision%%|*}
    decision=${decision#*|}
    case_dir=$(make_case "away-guard-waiver-ledger-$n")
    mkdir -p "$case_dir/wt" "$case_dir/home"
    add_gh_mocks "$case_dir" "$head"
    write_review_ledger "$case_dir" 109 "$decision"
    jq --arg head "$head" '.current_head = $head | .generations[-1].head = $head' \
      "$case_dir/home/data/pr-review-ledger/github--example--repo--109.json" > "$case_dir/ledger.tmp"
    mv "$case_dir/ledger.tmp" "$case_dir/home/data/pr-review-ledger/github--example--repo--109.json"
    write_away_record "$case_dir" --words 'keep the lanes running'
    set +e
    FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 2 "$rc" "away-guard-waiver-ledger-$n: a waiver-bearing or malformed ledger decision must not be away authority"
    assert_grep "$expected" "$case_dir/stderr" \
      "away-guard-waiver-ledger-$n: the refusal did not give the expected reason"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "away-guard-waiver-ledger: gh pr merge ran on a waiver-bearing ledger decision"
    n=$((n + 1))
  done
  pass "while away neither review-wrapper entry point touches the ledger for a waiver and the guard refuses a waiver-bearing or malformed decision"
}

# A signal while merge-decision stages a waiver-bearing decision ends the run:
# it never resumes toward the publish after releasing the away lock, records no
# waiver decision, and leaves no lock behind.
test_signal_during_waiver_decision_staging_publishes_nothing() {
  local case_dir rc head url ledger low
  head=a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7
  low='[{"filename":"tests/widget.test.sh","status":"modified","additions":10,"deletions":2}]'
  url=https://github.com/example/repo/pull/110
  case_dir=$(make_case review-waiver-signal-staging)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" "$(check_run lint COMPLETED FAILURE)"
  review_pull_request_for_merge "$case_dir" 110 "$low" no-attest
  # The real jq stages the decision; once, the call that stages it first
  # signals the review shell that ran it.
  cat > "$case_dir/fakebin/jq" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'merge_decision={decision:"merge"'*)
    if [ ! -e "$case_dir/signalled" ]; then
      : > "$case_dir/signalled"
      kill -TERM "\$PPID"
    fi
    ;;
esac
exec "$JQ_BIN" "\$@"
SH
  chmod +x "$case_dir/fakebin/jq"
  set +e
  FM_TEST_REVIEW_SUBCOMMAND=merge-decision FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" "$url" \
    --allowed-red-check lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ -e "$case_dir/signalled" ] || fail "review-waiver-signal-staging: the decision staging was never reached: $(cat "$case_dir/stderr")"
  [ "$rc" -ne 0 ] || fail "review-waiver-signal-staging: a signalled waiver decision run exited 0"
  ledger="$case_dir/home/data/pr-review-ledger/github--example--repo--110.json"
  assert_equals 'none' "$(jq -r '.generations[-1].merge_decision.decision // "none"' "$ledger")" \
    "review-waiver-signal-staging: the signalled run still published a waiver-bearing decision"
  [ ! -e "$case_dir/state/.afk-contract.lock" ] && [ ! -L "$case_dir/state/.afk-contract.lock" ] \
    || fail "review-waiver-signal-staging: the away lock was left behind"
  pass "a signal while merge-decision stages a waiver decision ends the run with nothing published and no lock held"
}

# A signal that lands while merge-decision is still acquiring the away lock,
# after the lock is published but before the run records holding it, ends the
# run and still leaves no lock behind.
test_signal_during_waiver_away_lock_acquisition_leaves_no_lock() {
  local case_dir rc head url ledger low
  head=a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8
  low='[{"filename":"tests/widget.test.sh","status":"modified","additions":10,"deletions":2}]'
  url=https://github.com/example/repo/pull/111
  case_dir=$(make_case review-waiver-signal-acquire)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" "$(check_run lint COMPLETED FAILURE)"
  review_pull_request_for_merge "$case_dir" 111 "$low" no-attest
  # The real mv publishes the lock owner's pid; once, that publication then
  # signals the review shell that ran it.
  cat > "$case_dir/fakebin/mv" <<SH
#!/usr/bin/env bash
"$REAL_MV" "\$@" || exit
case "\${*: -1}" in
  "$case_dir/state/.afk-contract.lock.owner."*/pid)
    if [ ! -e "$case_dir/signalled" ]; then
      : > "$case_dir/signalled"
      kill -TERM "\$PPID"
    fi
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/mv"
  set +e
  FM_TEST_REVIEW_SUBCOMMAND=merge-decision FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" "$url" \
    --allowed-red-check lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ -e "$case_dir/signalled" ] || fail "review-waiver-signal-acquire: the away lock acquisition was never reached: $(cat "$case_dir/stderr")"
  expect_code 143 "$rc" "review-waiver-signal-acquire: TERM during the away lock acquisition must end the run"
  ledger="$case_dir/home/data/pr-review-ledger/github--example--repo--111.json"
  assert_equals 'none' "$(jq -r '.generations[-1].merge_decision.decision // "none"' "$ledger")" \
    "review-waiver-signal-acquire: the signalled run still published a merge decision"
  [ ! -e "$case_dir/state/.afk-contract.lock" ] && [ ! -L "$case_dir/state/.afk-contract.lock" ] \
    || fail "review-waiver-signal-acquire: the away lock was left behind when TERM landed during acquisition"
  pass "a signal while merge-decision acquires the away lock for a waiver ends the run and leaves no lock"
}

# The waiver path waits for a contended away lock in the review shell itself,
# so a signal at the moment it finally takes the lock still ends the run with
# no decision, no lock, and no lock staging left behind.
test_signal_during_contended_waiver_away_lock_acquisition_leaves_no_lock() {
  local case_dir rc head url ledger low lock holder staged
  head=a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9a9
  low='[{"filename":"tests/widget.test.sh","status":"modified","additions":10,"deletions":2}]'
  url=https://github.com/example/repo/pull/112
  case_dir=$(make_case review-waiver-signal-contended)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" "$(check_run lint COMPLETED FAILURE)"
  review_pull_request_for_merge "$case_dir" 112 "$low" no-attest
  lock="$case_dir/state/.afk-contract.lock"
  # A live holder keeps the away lock briefly, so the review shell must wait.
  FM_STATE_OVERRIDE="$case_dir/state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 7
    : > "$3/held"
    sleep 1.5
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$case_dir" &
  holder=$!
  while [ ! -e "$case_dir/held" ]; do
    kill -0 "$holder" 2>/dev/null || fail "review-waiver-signal-contended: the holder never took the lock"
    sleep 0.05
  done
  # Once the review side publishes its own owner pid, signal the process that
  # published it.
  cat > "$case_dir/fakebin/mv" <<SH
#!/usr/bin/env bash
"$REAL_MV" "\$@" || exit
case "\${*: -1}" in
  "$case_dir/state/.afk-contract.lock.owner."*/pid)
    if [ ! -e "$case_dir/signalled" ]; then
      : > "$case_dir/signalled"
      kill -TERM "\$PPID"
    fi
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/mv"
  set +e
  FM_TEST_REVIEW_SUBCOMMAND=merge-decision FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" "$url" \
    --allowed-red-check lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  wait "$holder" || fail "review-waiver-signal-contended: the holder failed"
  [ -e "$case_dir/signalled" ] || fail "review-waiver-signal-contended: the contended acquisition was never reached: $(cat "$case_dir/stderr")"
  expect_code 143 "$rc" "review-waiver-signal-contended: TERM as the contended lock is taken must end the run"
  ledger="$case_dir/home/data/pr-review-ledger/github--example--repo--112.json"
  assert_equals 'none' "$(jq -r '.generations[-1].merge_decision.decision // "none"' "$ledger")" \
    "review-waiver-signal-contended: the signalled run still published a merge decision"
  [ ! -e "$lock" ] && [ ! -L "$lock" ] \
    || fail "review-waiver-signal-contended: the away lock was left behind after a contended acquisition"
  for staged in "$lock".owner.* "$lock".steal.owner.*; do
    [ ! -e "$staged" ] || fail "review-waiver-signal-contended: lock staging was left behind: $staged"
  done
  pass "a signal as merge-decision takes a contended away lock for a waiver leaves no lock or staging"
}

# A signal while the waiver path stages the steal mutex for a stale away lock
# leaves none of this run's steal staging behind.
test_signal_during_waiver_away_lock_steal_staging_leaves_no_staging() {
  local case_dir rc head url ledger low lock dead staged
  head=b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1
  low='[{"filename":"tests/widget.test.sh","status":"modified","additions":10,"deletions":2}]'
  url=https://github.com/example/repo/pull/113
  case_dir=$(make_case review-waiver-signal-steal)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" "$(check_run lint COMPLETED FAILURE)"
  review_pull_request_for_merge "$case_dir" 113 "$low" no-attest
  lock="$case_dir/state/.afk-contract.lock"
  # A stale away lock whose holder is gone sends the acquirer to the steal path.
  sh -c 'exit 0' &
  dead=$!
  wait "$dead" || true
  mkdir "$lock"
  printf '%s\n' "$dead" > "$lock/pid"
  # Right after the steal mutex's staging directory is created, signal the
  # review shell (the outermost fm-pr-review.sh ancestor of the shim).
  cat > "$case_dir/fakebin/mktemp" <<SH
#!/usr/bin/env bash
out=\$("$(type -P mktemp)" "\$@") || exit
printf '%s\n' "\$out"
case "\$out" in
  "$lock".steal.owner.*)
    if [ ! -e "$case_dir/signalled" ]; then
      : > "$case_dir/signalled"
      target=\$PPID
      while parent=\$(ps -o ppid= -p "\$target" 2>/dev/null | tr -d ' ') \\
        && [ -n "\$parent" ] && ps -o args= -p "\$parent" 2>/dev/null | grep -q 'fm-pr-review.sh merge-decision'; do
        target=\$parent
      done
      kill -TERM "\$target"
    fi
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/mktemp"
  set +e
  FM_TEST_REVIEW_SUBCOMMAND=merge-decision FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" "$url" \
    --allowed-red-check lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ -e "$case_dir/signalled" ] || fail "review-waiver-signal-steal: the steal staging was never reached: $(cat "$case_dir/stderr")"
  expect_code 143 "$rc" "review-waiver-signal-steal: TERM during steal staging must end the run"
  ledger="$case_dir/home/data/pr-review-ledger/github--example--repo--113.json"
  assert_equals 'none' "$(jq -r '.generations[-1].merge_decision.decision // "none"' "$ledger")" \
    "review-waiver-signal-steal: the signalled run still published a merge decision"
  [ ! -e "$lock.steal" ] && [ ! -L "$lock.steal" ] \
    || fail "review-waiver-signal-steal: the steal mutex was left behind"
  for staged in "$lock".steal.owner.*; do
    [ ! -e "$staged" ] || fail "review-waiver-signal-steal: steal staging was left behind: $staged"
  done
  pass "a signal while merge-decision stages the away-lock steal mutex leaves no steal staging"
}

test_allow_red_is_refused_while_away() {
  local case_dir rc head
  head=abababababababababababababababababababab
  case_dir=$(make_case github-allow-red-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away: --allow-red must be refused while away"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away: refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away: gh pr merge ran despite away --allow-red"

  case_dir=$(make_case github-allow-red-away-after-view)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mv "$case_dir/state/.afk-contract" "$case_dir/away-record-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away-after-view: late away publication must refuse --allow-red"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away-after-view: late refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away-after-view: gh pr merge ran after late away publication"

  case_dir=$(make_case github-allow-red-away-several)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run lint COMPLETED FAILURE)" \
    "$(check_run unit COMPLETED FAILURE)"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint --allow-red unit \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away-several: several waivers must be refused while away"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away-several: refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away-several: gh pr merge ran despite away waivers"
  pass "fm-pr-merge rechecks away presence before an attended red merge"
}

# A quiet-mode record is a present captain, not an away posture: the attended
# red-check waiver still works and the merge is recorded as attended.
test_quiet_record_keeps_merges_attended() {
  local case_dir head url
  head=adadadadadadadadadadadadadadadadadadadad
  url=https://github.com/example/repo/pull/84
  case_dir=$(make_case quiet-allow-red)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  FM_AFK_MODE=quiet write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "quiet-allow-red: the attended waiver was refused under quiet mode: $(cat "$case_dir/stderr")"
  assert_no_grep 'attended-only' "$case_dir/stderr" \
    "quiet-allow-red: quiet mode was treated as away"
  assert_logged_gh_merge "$case_dir" 84 example/repo --squash
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = attended ] \
    || fail "quiet-allow-red: the persisted merge authority is not attended: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"
  pass "fm-pr-merge keeps a quiet-mode home's merges attended, the named red-check waiver included"
}

test_away_record_permits_a_reviewed_green_merge_under_away_authority() {
  local case_dir rc url head
  head=acacacacacacacacacacacacacacacacacacacac
  url=https://github.com/example/repo/pull/83

  # No yolo, no per-task grant: the record's presence plus the review ledger's
  # recorded merge decision is the whole mechanical fact, so a green merge
  # proceeds and the outcome ledger tags it away.
  case_dir=$(make_case away-green)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_merge_decision "$case_dir" 83
  write_away_record "$case_dir" --words 'merge the windows fix when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-green: a green merge under the record should succeed: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 83 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-green: the durable outcome did not tag away"
  assert_no_grep 'away-grant' "$case_dir/state/.wake-queue" \
    "away-green: the retired away-grant tag reappeared"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = away ] \
    || fail "away-green: the persisted merge authority is not away: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"

  # A yolo=on task merges under the same away authority: the posture, not the
  # task's standing autonomy, is what the ledger records while away.
  case_dir=$(make_case away-yolo)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_merge_decision "$case_dir" 83
  write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-yolo: yolo green merge should succeed"
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-yolo: the durable outcome did not tag away"

  # --attended-override re-enables forge flags for an explicit instruction; it
  # never skips the record read, and the merge still lands under away authority.
  case_dir=$(make_case away-attended-override)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_merge_decision "$case_dir" 83
  write_away_record "$case_dir" --words 'merge it when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --attended-override \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-attended-override: a green merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-attended-override: the durable outcome did not tag away"

  # Without the record the merge is attended and the ledger row stays untagged.
  case_dir=$(make_case attended-untagged)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "attended-untagged: an attended green merge should succeed"
  case "$(grep -F "merge landed: task-x1 $url" "$case_dir/state/.wake-queue")" in
    *"$url") ;;
    *) fail "attended-untagged: the attended outcome carried an authority tag: $(grep -F 'merge landed' "$case_dir/state/.wake-queue")" ;;
  esac
  pass "while the away-posture record exists a reviewed green merge lands under away authority, yolo or not, and attended merges stay untagged"
}

# The 2026-10-13 away window merged a high-stakes pull request with no
# exact-model attestation by calling this script directly. While away, a GitHub
# merge proceeds only on the ledger merge decision bin/fm-pr-review.sh merge
# records for the live head after every review gate passes; attended merges
# are unchanged.
test_away_github_merge_requires_the_review_ledger_merge_decision() {
  local case_dir rc head url refusal
  head=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
  url=https://github.com/example/repo/pull/240
  refusal='while the away-posture record exists a GitHub merge goes through bin/fm-pr-review.sh merge'

  # A direct call beside a ledger that records no merge decision.
  case_dir=$(make_case away-direct-without-decision)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_review_ledger "$case_dir" 240 null
  write_away_record "$case_dir" --words 'land further fixes, improvements'
  set +e
  FM_PR_REVIEW_EXPECTED_HEAD='' FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-direct-without-decision: a direct away merge must be refused"
  assert_grep "$refusal" "$case_dir/stderr" \
    "away-direct-without-decision: the refusal did not name the review-ledger merge path"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-direct-without-decision: gh pr merge ran without a recorded ledger merge decision"

  # The live head handed over by hand records nothing in the ledger.
  case_dir=$(make_case away-handoff-without-decision)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_review_ledger "$case_dir" 240 null
  write_away_record "$case_dir" --words 'land further fixes, improvements'
  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-handoff-without-decision: a hand-set reviewed head must not stand in for the ledger"
  assert_grep "$refusal" "$case_dir/stderr" \
    "away-handoff-without-decision: the refusal did not name the review-ledger merge path"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-handoff-without-decision: gh pr merge ran on a hand-set reviewed head"

  # No review ledger at all.
  case_dir=$(make_case away-without-ledger)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'land further fixes, improvements'
  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-without-ledger: an away merge with no review ledger must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-without-ledger: gh pr merge ran with no review ledger"

  # A merge decision recorded for an earlier head does not cover the live one.
  case_dir=$(make_case away-stale-decision)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_review_ledger "$case_dir" 240 \
    '{"decision":"merge","reviewed_head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","verified_head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}'
  write_away_record "$case_dir" --words 'land further fixes, improvements'
  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-stale-decision: a decision for another head must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-stale-decision: gh pr merge ran on a decision recorded for another head"

  # The decision recorded for the live head lands the green merge under away
  # authority.
  case_dir=$(make_case away-recorded-decision)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_merge_decision "$case_dir" 240
  write_away_record "$case_dir" --words 'land further fixes, improvements'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-recorded-decision: the recorded ledger merge decision did not land: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 240 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-recorded-decision: the durable outcome did not tag away"

  # Attended, the same direct call still merges.
  case_dir=$(make_case attended-direct-without-decision)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_review_ledger "$case_dir" 240 null
  FM_PR_REVIEW_EXPECTED_HEAD='' FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "attended-direct-without-decision: an attended direct merge was refused: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 240 example/repo --squash
  pass "while away a GitHub merge needs the review ledger's recorded merge decision for the live head, and attended direct merges are unchanged"
}

# The two halves of the 2026-10-13 away window through the merge wrapper: a
# high-stakes pull request with every gate passed lands at its reviewed head,
# and one with no exact-model attestation never reaches the forge.
test_away_review_merge_lands_only_a_ledger_that_passes_every_gate() {
  local case_dir rc head url ledger high
  head=e2c4e2c4e2c4e2c4e2c4e2c4e2c4e2c4e2c4e2c4
  high='[{"filename":"bin/fm-teardown.sh","status":"modified","additions":5,"deletions":1}]'

  url=https://github.com/example/repo/pull/218
  case_dir=$(make_case away-review-merge-ready)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  review_pull_request_for_merge "$case_dir" 218 "$high" attest
  write_away_record "$case_dir" --words 'keep the lanes running'
  FM_TEST_MERGE_VIA_REVIEW=1 FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-review-merge-ready: a ledger that passes every gate did not merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 218 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-review-merge-ready: the durable outcome did not tag away"
  ledger="$case_dir/home/data/pr-review-ledger/github--example--repo--218.json"
  assert_equals "merge $head" "$(jq -r '.generations[-1].merge_decision | "\(.decision) \(.verified_head)"' "$ledger")" \
    "away-review-merge-ready: the ledger did not record the merge decision for the reviewed head"

  url=https://github.com/example/repo/pull/240
  case_dir=$(make_case away-review-merge-unattested)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  review_pull_request_for_merge "$case_dir" 240 "$high" no-attest
  write_away_record "$case_dir" --words 'land further fixes, improvements'
  set +e
  FM_TEST_MERGE_VIA_REVIEW=1 FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "away-review-merge-unattested: high-stakes work without the exact-model attestation merged"
  assert_grep 'high-stakes work lacks a no-mistakes attestation for the configured exact model' "$case_dir/stderr" \
    "away-review-merge-unattested: the refusal did not name the missing exact-model attestation"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-review-merge-unattested: gh pr merge ran without the exact-model attestation"
  pass "while away the merge wrapper lands a ledger that passes every gate at its reviewed head and refuses one without the exact-model attestation"
}

# While the away-posture record exists main is parked, so the supervision
# branch actor may reach the merge gate - and meets exactly the gate main
# would: a reviewed task merges green at its live head under away authority, a red
# one is refused whatever the words say, and without the record the branch is
# refused at the role partition before any forge call
# (docs/pi-supervision-branch.md "Postures").
test_away_branch_actor_merges_green_under_the_record() {
  local case_dir rc url head
  head=dadadadadadadadadadadadadadadadadadadada
  url=https://github.com/example/repo/pull/93

  case_dir=$(make_case away-branch-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  set +e
  FM_SUPERVISION_ACTOR=branch run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 6 "$rc" "away-branch-attended: an attended branch must be refused at the partition"
  assert_grep 'the supervision branch never performs this action' "$case_dir/stderr" \
    "away-branch-attended: refusal lost the partition wording"
  [ ! -e "$case_dir/gh.log" ] || assert_no_grep 'pr ' "$case_dir/gh.log" \
    "away-branch-attended: gh ran for an attended branch merge"

  # No yolo and no grant list: the record alone relocates the reviewed green merge.
  case_dir=$(make_case away-branch-green)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_merge_decision "$case_dir" 93
  write_away_record "$case_dir" --words 'merge the windows fix when green'
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-branch-green: a green merge must succeed for the branch under the record: $(cat "$case_dir/stderr")"
  assert_grep 'main is parked' "$case_dir/stderr" \
    "away-branch-green: the relocation note was not printed"
  assert_logged_gh_merge "$case_dir" 93 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-branch-green: the durable outcome did not tag away"

  # The green gate is absolute in this posture for the branch as for main: a
  # red check refuses on its own, and the attended waiver is refused too.
  case_dir=$(make_case away-branch-red)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    '{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-09-01T00:00:00Z"}'
  write_away_merge_decision "$case_dir" 93
  write_away_record "$case_dir" --words 'merge task-x1 even if lint is red'
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-branch-red: a red check must refuse the branch whatever the words say"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "away-branch-red: refusal did not name the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-red: gh pr merge ran for a red branch merge while away"
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-branch-red: --allow-red must stay attended-only for the branch"
  assert_grep 'allow-red is attended-only' "$case_dir/stderr" \
    "away-branch-red: refusal did not name the attended-only waiver"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-red: gh pr merge ran for a waived red branch merge while away"
  pass "under the away-posture record the branch merges a green task, is refused on a red check with or without --allow-red, and is refused at the partition while attended"
}

# The race this closes: a branch merge passes the opening partition
# because the live record exists, then the captain returns and archives that
# record during the slow forge preflight. The locked authority recheck must
# treat that archive as absence and refuse the branch before gh pr merge.
# An empty away-record-after-view file is the mock's archive-during-view hook.
test_away_branch_refuses_when_record_archived_during_preflight() {
  local case_dir rc url head
  head=a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7
  url=https://github.com/example/repo/pull/127

  case_dir=$(make_case away-branch-archived-during-preflight)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_merge_decision "$case_dir" 127
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  : > "$case_dir/away-record-after-view"
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 6 "$rc" "away-branch-archived-during-preflight: an archived record must refuse the branch under the lock"
  assert_grep 'main is parked' "$case_dir/stderr" \
    "away-branch-archived-during-preflight: the opening partition never saw the live record"
  assert_grep 'the supervision branch never performs this action' "$case_dir/stderr" \
    "away-branch-archived-during-preflight: refusal lost the partition wording"
  assert_grep 'pr view' "$case_dir/gh.log" \
    "away-branch-archived-during-preflight: the forge preflight never ran"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-archived-during-preflight: gh pr merge ran after the record was archived"
  pass "a branch merge refuses under the lock when the away record is archived during preflight"
}

test_away_posture_refuses_asynchronous_merge_paths() {
  local case_dir rc url head merge_line
  head=abababababababababababababababababababab
  url=https://github.com/example/repo/pull/89

  case_dir=$(make_case away-auto-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-auto-refused: auto-merge must be attended-only"
  assert_grep '--auto is attended-only' "$case_dir/stderr" \
    "away-auto-refused: refusal did not name the asynchronous flag"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-auto-refused: gh pr merge ran for an away auto-merge request"

  case_dir=$(make_case away-queue-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  write_away_merge_decision "$case_dir" 89
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-queue-refused: a required merge queue must refuse before submission"
  assert_grep 'merge-queue state does not prove an immediate merge' "$case_dir/stderr" \
    "away-queue-refused: refusal did not explain the away restriction"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-queue-refused: gh received a merge that could enter its queue"

  case_dir=$(make_gitlab_case away-gitlab-auto)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --attended-override -- --auto-merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-gitlab-auto: GitLab auto-merge must refuse"
  assert_grep 'GitLab auto-merge is attended-only' "$case_dir/stderr" \
    "away-gitlab-auto: refusal did not name auto-merge"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "away-gitlab-auto: glab received an asynchronous merge"

  case_dir=$(make_gitlab_case away-gitlab-configured merge_when_pipeline_succeeds=true)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-gitlab-configured: configured auto-merge must refuse"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "away-gitlab-configured: glab received a configured asynchronous merge"

  case_dir=$(make_gitlab_case away-gitlab-sync)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-gitlab-sync: an immediate merge under the record should succeed"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  case "$merge_line" in
    *" --auto-merge=false") ;;
    *) fail "away-gitlab-sync: the final glab flag did not force an immediate merge: '$merge_line'" ;;
  esac
  pass "away posture permits immediate merges but refuses every asynchronous path"
}

test_away_record_does_not_bypass_red_or_identity() {
  local case_dir rc head
  head=adadadadadadadadadadadadadadadadadadadad
  case_dir=$(make_case away-record-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_merge_decision "$case_dir" 84
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-record-red: the record must not waive red checks"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "away-record-red: C1 did not refuse the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-record-red: gh pr merge ran on a red PR while away"

  case_dir=$(make_case pr-identity-mismatch)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '\npr=https://github.com/example/repo/pull/99\n' >> "$case_dir/state/task-x1.meta"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "pr-identity: a different recorded URL must refuse"
  assert_grep 'is bound to https://github.com/example/repo/pull/99' "$case_dir/stderr" \
    "pr-identity: refusal did not name the recorded URL"
  pass "the away record does not bypass red checks, and a recorded pr= must match the URL"
}

test_unreadable_away_record_refuses_merge() {
  local case_dir rc
  case_dir=$(make_case away-unreadable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" aeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeae
  printf 'not-a-contract\n' > "$case_dir/state/.afk-contract"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-unreadable: an unreadable away record must refuse"
  assert_grep 'away-posture record could not be read' "$case_dir/stderr" \
    "away-unreadable: refusal did not fail closed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-unreadable: gh pr merge ran despite an unreadable record"
  pass "an unreadable away-posture record refuses the merge instead of skipping the record"
}

# Two away-record changes, each attempted from inside the merge's critical
# section: the archive a captain return performs, and the replacement /afk with
# new words performs. Neither may land there, and the merge must still complete
# on the authority it read.
test_away_record_cannot_change_between_the_authority_read_and_the_merge() {
  local case_dir rc mutate
  case_dir=$(make_case away-archive-at-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b
  write_away_merge_decision "$case_dir" 71
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mutate=$(away_change_script "$case_dir" archive-at-merge <<'SH'
"$CONTRACT" archive
SH
  )

  export FM_TEST_AWAY_MUTATE_AT_MERGE="$mutate"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AWAY_MUTATE_AT_MERGE

  expect_code 0 "$rc" "away-archive-at-merge: the green merge should still land"
  [ -s "$case_dir/away-mutate-rc" ] \
    || fail "away-archive-at-merge: the archive was never attempted inside the merge"
  [ "$(cat "$case_dir/away-mutate-rc")" != 0 ] \
    || fail "away-archive-at-merge: the archive landed inside the merge's critical section"
  assert_grep 'locked by live process' "$case_dir/away-mutate-output" \
    "away-archive-at-merge: the refused archive did not name the live holder"
  assert_equals 'merge task-x1 when green' "$(cat "$case_dir/away-words-at-merge" 2>/dev/null || true)" \
    "away-archive-at-merge: the record this merge read was not still standing at the forge call"
  assert_grep "merge landed: task-x1 https://github.com/example/repo/pull/71 away" \
    "$case_dir/state/.wake-queue" \
    "away-archive-at-merge: the landed merge was not recorded under the away authority it read"
  # The lock goes with the merge rather than leaking: the captain's return
  # archives the record on its first try once the merge is done.
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-afk-contract.sh" archive >/dev/null \
    || fail "away-archive-at-merge: the record stayed locked after the merge"

  case_dir=$(make_case away-replace-at-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c
  write_away_merge_decision "$case_dir" 72
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mutate=$(away_change_script "$case_dir" replace-at-merge <<'SH'
"$CONTRACT" enter --words 'hold everything for my return'
SH
  )
  export FM_TEST_AWAY_MUTATE_AT_MERGE="$mutate"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AWAY_MUTATE_AT_MERGE

  expect_code 0 "$rc" "away-replace-at-merge: the green merge should still land"
  [ "$(cat "$case_dir/away-mutate-rc" 2>/dev/null || true)" != 0 ] \
    || fail "away-replace-at-merge: the replacement landed inside the critical section"
  assert_equals 'merge task-x1 when green' "$(cat "$case_dir/away-words-at-merge" 2>/dev/null || true)" \
    "away-replace-at-merge: the words were replaced inside the merge's critical section"
  pass "no away-record archive or replacement lands between the authority read and the merge"
}

# The same serialization from the other side. A record change that wins the
# race lands BEFORE the in-lock authority read, and the merge then answers to
# what it finds there: an unreadable record refuses rather than merging on the
# record the opening partition saw. The lock decides an order, it never lets a
# stale read through.
test_a_record_made_unreadable_before_the_merge_refuses_it() {
  local case_dir rc
  case_dir=$(make_case away-unreadable-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d
  printf 'not-a-contract\n' > "$case_dir/away-record-after-view"
  write_away_merge_decision "$case_dir" 73
  write_away_record "$case_dir" --words 'merge task-x1 when green'

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "away-unreadable-before-merge: a record made unreadable before the authority read must refuse"
  assert_grep 'away-posture record could not be read' "$case_dir/stderr" \
    "away-unreadable-before-merge: refusal did not fail closed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-unreadable-before-merge: gh pr merge ran on a record that could not be read"
  pass "a record made unreadable before the merge's own authority read refuses the merge"
}

# Fail closed. The lock is what makes the authority read and the merge one
# action, so a merge that cannot take it has no locked window to merge in and
# refuses - including on this attended case, where the record is absent and
# there is no away authority to read at all.
test_merge_refuses_when_the_away_record_cannot_be_locked() {
  local case_dir rc holder_pid i lock
  case_dir=$(make_case away-lock-unavailable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e
  lock="$case_dir/state/.afk-contract.lock"

  FM_STATE_OVERRIDE="$case_dir/state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 10
    printf "ready\n" > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$case_dir/holder.ready" "$case_dir/release-holder" &
  holder_pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$case_dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$case_dir/holder.ready" ] \
    || { kill "$holder_pid" 2>/dev/null || true; fail "away-lock-unavailable: the fixture never took the record lock"; }

  export FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT=1
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT
  : > "$case_dir/release-holder"
  wait "$holder_pid" || fail "away-lock-unavailable: the fixture holder did not release cleanly"

  expect_code 1 "$rc" "away-lock-unavailable: an unlockable away record must refuse the merge"
  assert_grep 'could not be locked for the merge' "$case_dir/stderr" \
    "away-lock-unavailable: refusal did not name the lock it could not take"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-lock-unavailable: gh pr merge ran without the away-record lock"
  pass "a merge that cannot lock the away record refuses instead of merging unlocked"
}

# In the combined suite an earlier case's `set -e` left errexit on for every
# case below, so this file starts them in that same state.
set -e
test_away_posture_publishes_and_accepts_no_waiver_decision
test_signal_during_waiver_decision_staging_publishes_nothing
test_signal_during_waiver_away_lock_acquisition_leaves_no_lock
test_signal_during_contended_waiver_away_lock_acquisition_leaves_no_lock
test_signal_during_waiver_away_lock_steal_staging_leaves_no_staging
test_allow_red_is_refused_while_away
test_quiet_record_keeps_merges_attended
test_away_record_permits_a_reviewed_green_merge_under_away_authority
test_away_github_merge_requires_the_review_ledger_merge_decision
test_away_review_merge_lands_only_a_ledger_that_passes_every_gate
test_away_branch_actor_merges_green_under_the_record
test_away_branch_refuses_when_record_archived_during_preflight
test_away_posture_refuses_asynchronous_merge_paths
test_away_plan_gated_403_does_not_block_the_merge
test_away_record_does_not_bypass_red_or_identity
test_unreadable_away_record_refuses_merge
test_away_record_cannot_change_between_the_authority_read_and_the_merge
test_a_record_made_unreadable_before_the_merge_refuses_it
test_merge_refuses_when_the_away_record_cannot_be_locked
