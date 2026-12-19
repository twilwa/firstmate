#!/usr/bin/env bash
# Tests for base and head movement in bin/fm-pr-merge.sh: landing recovery when
# the base branch was modified, consented behind-branch updates, and
# --expected-head pinning on every forge. Shared fixtures live in
# tests/pr-merge-helpers.sh.
set -u

# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-merge-heads-tests)

test_github_base_modified_recovers_merged_state() {
  local case_dir rc
  case_dir=$(make_github_base_modified_case github-base-modified-merged)
  printf '%s\n' '{"data":{"repository":{"pullRequest":{"state":"MERGED","merged":true,"mergeCommit":{"oid":"cccccccccccccccccccccccccccccccccccccccc"},"baseRefName":"main"}}}}' \
    > "$case_dir/github-landing.json"
  printf '[]\n' > "$case_dir/github-commits.json"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "base-modified-merged: the confirmed landing must succeed: $(cat "$case_dir/stderr")"
  assert_grep 'cccccccccccccccccccccccccccccccccccccccc' "$case_dir/stdout" \
    "base-modified-merged: the landing commit was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/123' "$case_dir/state/task-x1.meta" \
    "base-modified-merged: normal PR metadata missing"
  assert_grep 'pr_head=6161616161616161616161616161616161616161' "$case_dir/state/task-x1.meta" \
    "base-modified-merged: normal head metadata missing"
  assert_grep 'check: merge landed:' "$case_dir/state/.wake-queue" \
    "base-modified-merged: normal merge outcome not published"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "base-modified-merged: duplicate merge attempted"
  pass "fm-pr-merge recovers the commit from merged PR state after a base-modified error"
}

test_github_base_modified_recovers_stale_pr_from_base() {
  local case_dir rc
  case_dir=$(make_github_base_modified_case github-base-modified-stale)
  printf '[{"number":123}]\n' > "$case_dir/github-associated-cccccccccccccccccccccccccccccccccccccccc.json"
  printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' \
    > "$case_dir/github-landing.json"
  jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
    {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", commit: {message: "Unrelated (#1234)", committer: {date: $now}}},
    {sha: "cccccccccccccccccccccccccccccccccccccccc", commit: {message: "Fix duplicate squash (#123)\n\nSquashed body", committer: {date: $now}}}
  ]' > "$case_dir/github-commits.json"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "base-modified-stale: a base landing must succeed: $(cat "$case_dir/stderr")"
  assert_grep 'cccccccccccccccccccccccccccccccccccccccc' "$case_dir/stdout" \
    "base-modified-stale: the squash commit was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/123' "$case_dir/state/task-x1.meta" \
    "base-modified-stale: normal PR metadata missing"
  assert_grep 'pr_head=6161616161616161616161616161616161616161' "$case_dir/state/task-x1.meta" \
    "base-modified-stale: normal head metadata missing"
  assert_grep 'check: merge landed:' "$case_dir/state/.wake-queue" \
    "base-modified-stale: normal merge outcome not published"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "base-modified-stale: duplicate merge attempted"
  pass "fm-pr-merge recovers a base squash when PR state remains stale after a base-modified error"
}

test_github_base_modified_without_landing_keeps_retry() {
  local case_dir rc
  case_dir=$(make_github_base_modified_case github-base-modified-unmerged)
  printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' \
    > "$case_dir/github-landing.json"
  # Neither another PR's suffix nor a mention in a body proves this landing.
  jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
    {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", commit: {message: "Unrelated (#1234)", committer: {date: $now}}},
    {sha: "cccccccccccccccccccccccccccccccccccccccc", commit: {message: "Other work (#456)\n\nRelated (#123)", committer: {date: $now}}}
  ]' > "$case_dir/github-commits.json"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "base-modified-unmerged: an unproved landing must refuse"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "base-modified-unmerged: original refusal missing"
  assert_no_grep 'verified:' "$case_dir/stdout" \
    "base-modified-unmerged: unrelated commits were accepted as proof"
  assert_absent "$case_dir/state/.wake-queue" \
    "base-modified-unmerged: unproved merge outcome published"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "base-modified-unmerged: merge poll lost"

  # With neither proof of a landing, a later caller may still merge normally.
  printf '0\n' > "$case_dir/github-merge-rc"
  : > "$case_dir/github-merge-output"
  write_github_outcome "$case_dir" MERGED true false main
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "base-modified-unmerged: genuine retry must still succeed"
  assert_grep 'check: merge landed:' "$case_dir/state/.wake-queue" \
    "base-modified-unmerged: retry lost normal merge bookkeeping"
  pass "fm-pr-merge preserves refusal and a later valid retry when neither source proves a landing"
}

test_github_base_modified_ignores_older_foreign_squash() {
  local case_dir rc
  case_dir=$(make_github_base_modified_case github-base-modified-foreign)
  printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' \
    > "$case_dir/github-landing.json"
  # An upstream squash synced onto the base before this attempt shares the number.
  printf '%s\n' '[{"sha":"cccccccccccccccccccccccccccccccccccccccc","commit":{"message":"Upstream work (#123)","committer":{"date":"2026-06-23T00:00:00Z"}}}]' \
    > "$case_dir/github-commits.json"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "base-modified-foreign: an older foreign squash must not prove a landing"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "base-modified-foreign: original refusal missing"
  assert_no_grep 'verified:' "$case_dir/stdout" \
    "base-modified-foreign: an older foreign squash was accepted as proof"
  assert_absent "$case_dir/state/.wake-queue" \
    "base-modified-foreign: unproved merge outcome published"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "base-modified-foreign: merge poll lost"

  printf '0\n' > "$case_dir/github-merge-rc"
  : > "$case_dir/github-merge-output"
  write_github_outcome "$case_dir" MERGED true false main
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "base-modified-foreign: genuine retry must still succeed"
  assert_grep 'check: merge landed:' "$case_dir/state/.wake-queue" \
    "base-modified-foreign: retry lost normal merge bookkeeping"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 2 ] \
    || fail "base-modified-foreign: the retry did not merge exactly once"
  pass "fm-pr-merge does not treat an older same-numbered base squash as this attempt's landing"
}

test_github_base_modified_associates_all_merge_methods() {
  local case_dir method rc
  for method in merge rebase; do
    case_dir=$(make_github_base_modified_case "github-base-modified-association-$method")
    printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' > "$case_dir/github-landing.json"
    jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
      {sha: "cccccccccccccccccccccccccccccccccccccccc", commit: {message: "A landing without a squash suffix", committer: {date: $now}}}
    ]' > "$case_dir/github-commits.json"
    printf '[{"number":123}]\n' > "$case_dir/github-associated-cccccccccccccccccccccccccccccccccccccccc.json"
    rc=0
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 -- "--$method" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "base-modified-association-$method: the PR association must prove the landing: $(cat "$case_dir/stderr")"
    assert_grep 'cccccccccccccccccccccccccccccccccccccccc' "$case_dir/stdout" "base-modified-association-$method: lost commit"
    assert_grep 'check: merge landed:' "$case_dir/state/.wake-queue" "base-modified-association-$method: normal bookkeeping missing"
    [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
      || fail "base-modified-association-$method: duplicate merge attempted"
  done
  pass "fm-pr-merge uses PR associations for merge and rebase landings without squash titles"
}

test_github_base_modified_scans_all_commit_pages() {
  local case_dir rc
  case_dir=$(make_github_base_modified_case github-base-modified-pages)
  printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' > "$case_dir/github-landing.json"
  jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
    {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", commit: {message: "Unrelated work", committer: {date: $now}}}
  ]' > "$case_dir/github-commits.json"
  jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
    {sha: "cccccccccccccccccccccccccccccccccccccccc", commit: {message: "A landing without a squash suffix", committer: {date: $now}}}
  ]' > "$case_dir/github-commits-page2.json"
  printf '[{"number":123}]\n' > "$case_dir/github-associated-cccccccccccccccccccccccccccccccccccccccc.json"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "base-modified-pages: an associated landing beyond the first page must succeed"
  assert_grep 'cccccccccccccccccccccccccccccccccccccccc' "$case_dir/stdout" "base-modified-pages: lost commit"
  pass "fm-pr-merge scans later base commit pages for the PR association"
}

test_github_base_modified_reports_unconfirmed_title_candidate() {
  local case_dir rc association
  for association in foreign empty unreadable; do
    case_dir=$(make_github_base_modified_case "github-base-modified-unconfirmed-$association")
    printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' > "$case_dir/github-landing.json"
    jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
      {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", commit: {message: "Unrelated (#1234)", committer: {date: $now}}},
      {sha: "cccccccccccccccccccccccccccccccccccccccc", commit: {message: "Fix duplicate squash (#123)", committer: {date: $now}}}
    ]' > "$case_dir/github-commits.json"
    case "$association" in
      foreign) printf '[{"number":456}]\n' > "$case_dir/github-associated-cccccccccccccccccccccccccccccccccccccccc.json" ;;
      unreadable) printf 'unavailable\n' > "$case_dir/github-associated-cccccccccccccccccccccccccccccccccccccccc.json" ;;
    esac
    rc=0
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "base-modified-unconfirmed-$association: an unconfirmed title candidate must refuse"
    assert_grep 'base commit cccccccccccccccccccccccccccccccccccccccc on main carries the squash title of https://github.com/example/repo/pull/123' \
      "$case_dir/stderr" "base-modified-unconfirmed-$association: candidate commit not reported"
    assert_grep 'the landing is unconfirmed and cannot be ruled out' "$case_dir/stderr" \
      "base-modified-unconfirmed-$association: unconfirmed landing not reported"
    assert_no_grep 'GitHub merge outcome was not successful' "$case_dir/stderr" \
      "base-modified-unconfirmed-$association: ordinary refusal reported as if nothing landed"
    assert_no_grep 'retry with:' "$case_dir/stderr" \
      "base-modified-unconfirmed-$association: retry guidance offered despite a candidate landing"
    assert_no_grep 'verified:' "$case_dir/stdout" "base-modified-unconfirmed-$association: false success"
    assert_absent "$case_dir/state/.wake-queue" "base-modified-unconfirmed-$association: false merge published"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "base-modified-unconfirmed-$association: merge poll lost"
    [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
      || fail "base-modified-unconfirmed-$association: duplicate merge attempted"
  done
  pass "fm-pr-merge reports an unconfirmed squash-title candidate without retry guidance"
}

test_github_base_modified_unreadable_recovery_suppresses_retry() {
  local case_dir rc unreadable
  for unreadable in landing commits association; do
    case_dir=$(make_github_base_modified_case "github-base-modified-unreadable-$unreadable")
    if [ "$unreadable" != landing ]; then
      printf '%s\n' '{"data":{"repository":{"pullRequest":{"merged":false,"mergeCommit":null}}}}' \
        > "$case_dir/github-landing.json"
      if [ "$unreadable" = association ]; then
        jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
          {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", commit: {message: "Unrelated work", committer: {date: $now}}}
        ]' > "$case_dir/github-commits.json"
        printf 'unavailable\n' > "$case_dir/github-associated-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.json"
      fi
    else
      jq -n --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
        {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", commit: {message: "Unrelated (#1234)", committer: {date: $now}}}
      ]' > "$case_dir/github-commits.json"
    fi

    rc=0
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/123 \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "base-modified-unreadable-$unreadable: an unreadable recovery must refuse"
    assert_grep 'a landing cannot be ruled out; check the PR and its association with base branch main before retrying' \
      "$case_dir/stderr" "base-modified-unreadable-$unreadable: unruled landing not reported"
    assert_no_grep 'GitHub merge outcome was not successful' "$case_dir/stderr" \
      "base-modified-unreadable-$unreadable: ordinary refusal reported as if nothing landed"
    assert_no_grep 'retry with:' "$case_dir/stderr" \
      "base-modified-unreadable-$unreadable: retry guidance offered despite an unruled landing"
    assert_no_grep 'verified:' "$case_dir/stdout" \
      "base-modified-unreadable-$unreadable: unproved landing reported"
    assert_absent "$case_dir/state/.wake-queue" \
      "base-modified-unreadable-$unreadable: unproved merge outcome published"
    assert_grep 'pr=https://github.com/example/repo/pull/123' "$case_dir/state/task-x1.meta" \
      "base-modified-unreadable-$unreadable: PR metadata lost"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "base-modified-unreadable-$unreadable: merge poll lost"
    [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
      || fail "base-modified-unreadable-$unreadable: duplicate merge attempted"
  done
  pass "fm-pr-merge reports an unruled landing without retry guidance when a recovery read fails"
}

# --expected-head is optional. These cases pin the caller-supplied commit on
# every forge the script merges, and they refuse when that commit is not the
# one the forge write would bind.
test_expected_head_matching_reaches_each_forge() {
  local case_dir rc merge_line old long
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  long=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  [ "${#old}" -eq 40 ] || fail "expected-head-match: fixture sha is not 40 characters"
  [ "${#long}" -eq 64 ] || fail "expected-head-match: fixture sha is not 64 characters"

  case_dir=$(make_case expected-head-gh-match)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  : > "$case_dir/gh-axi.log"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/201 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gh-match: a matching head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 201 example/repo --squash
  assert_grep "green at head $old" "$case_dir/stderr" \
    "expected-head-gh-match: the verified line did not name the supplied head"

  case_dir=$(make_case expected-head-gh-match-64)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$long"
  : > "$case_dir/gh-axi.log"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/202 \
    --expected-head "$long" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gh-match-64: a 64-character head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 202 example/repo --squash

  case_dir=$(make_gitlab_case expected-head-gl-match)
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gl-match: a matching head should merge: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "expected-head-gl-match: the forge was not bound to the supplied head: '$merge_line'"

  case_dir=$(make_forgejo_case expected-head-fj-match)
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-fj-match: a matching head should merge: $(cat "$case_dir/stderr")"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "expected-head-fj-match: the forge was not bound to the supplied head: '$merge_line'" ;;
  esac
  pass "fm-pr-merge sends a matching --expected-head to each forge"
}

test_expected_head_mismatch_refuses_before_merge() {
  local case_dir rc old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case expected-head-gh-before)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$new"
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/203 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-before: a replaced head must refuse"
  assert_grep "the live head is \"$new\", not the expected head $old" "$case_dir/stderr" \
    "expected-head-gh-before: the refusal did not name both heads"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-gh-before: gh pr merge ran after the live head moved"

  case_dir=$(make_gitlab_case expected-head-gl-before \
    head="$MR_STALE_HEAD" pipeline_sha="$MR_STALE_HEAD")
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gl-before: a replaced head must refuse"
  assert_grep "the live head is \"$MR_STALE_HEAD\", not the expected head $MR_HEAD" \
    "$case_dir/stderr" "expected-head-gl-before: the refusal did not name both heads"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "expected-head-gl-before: glab mr merge ran after the live head moved"

  case_dir=$(make_forgejo_case expected-head-fj-before head="$FJ_STALE_HEAD")
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-before: a replaced head must refuse"
  assert_grep "the live head is \"$FJ_STALE_HEAD\", not the expected head $FJ_HEAD" \
    "$case_dir/stderr" "expected-head-fj-before: the refusal did not name both heads"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-before: a Forgejo merge ran after the live head moved"
  pass "fm-pr-merge refuses before any merge write when the live head differs from --expected-head"
}

test_expected_head_push_after_verify_is_refused_by_the_forge() {
  local case_dir rc merge_line old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case expected-head-gh-after)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  printf '%s\n' "$new" > "$case_dir/github-head-after-view"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/204 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-after: the forge must refuse the stale supplied head"
  assert_logged_gh_merge "$case_dir" 204 example/repo --squash
  assert_grep 'head out of date' "$case_dir/stderr" \
    "expected-head-gh-after: the forge refusal was not surfaced"
  assert_no_grep "--match-head-commit $new" "$case_dir/gh.log" \
    "expected-head-gh-after: the merge was bound to the head that landed after verification"

  case_dir=$(make_gitlab_case expected-head-gl-after)
  printf '%s\n' "$MR_STALE_HEAD" > "$case_dir/glab-head-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gl-after: the forge must refuse the stale supplied head"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "expected-head-gl-after: the forge was not asked for the supplied head: '$merge_line'"
  assert_grep 'head out of date' "$case_dir/stderr" \
    "expected-head-gl-after: the forge refusal was not surfaced"

  case_dir=$(make_forgejo_case expected-head-fj-after)
  printf '%s\n' "$FJ_STALE_HEAD" > "$case_dir/tea-head-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-after: the forge must refuse the stale supplied head"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "expected-head-fj-after: the forge was not asked for the supplied head: '$merge_line'" ;;
  esac
  assert_no_grep "head_commit_id=$FJ_STALE_HEAD" "$case_dir/tea.log" \
    "expected-head-fj-after: the merge was bound to the head that landed after verification"
  assert_grep 'Forgejo did not confirm' "$case_dir/stderr" \
    "expected-head-fj-after: a rejected forge match was treated as merged"
  pass "fm-pr-merge binds the forge write to the supplied head after that head moves"
}

test_expected_head_later_preflight_does_not_adopt_a_new_head() {
  local FM_PR_REVIEW_EXPECTED_HEAD=''
  local case_dir rc old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd
  case_dir=$(make_case expected-head-gh-preflight)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  printf '%s\n' "$old" "$new" > "$case_dir/github-head-by-call"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/205 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-preflight: a head that moves between preflight reads must refuse"
  assert_grep "the live head is \"$new\", not the expected head $old" "$case_dir/stderr" \
    "expected-head-gh-preflight: the later read was not compared with the supplied head"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-gh-preflight: a later preflight adopted the new head and merged it"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "expected-head-gh-preflight: expected exactly 2 live reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  pass "fm-pr-merge does not replace --expected-head when a later preflight reads a new head"
}

test_expected_head_bad_inputs_refuse_before_effects() {
  local case_dir rc name code needle full other
  full=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  other=dddddddddddddddddddddddddddddddddddddddd
  for name in malformed short7 short12 upper missing equals equals-full twice \
    conflict-sha conflict-match; do
    case_dir=$(make_case "expected-head-bad-$name")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$full"
    : > "$case_dir/gh-axi.log"
    case "$name" in
      malformed)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz'
        ;;
      short7)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head abc1234
        ;;
      short12)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head abcdef123456
        ;;
      upper)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
        ;;
      missing)
        code=2
        needle='requires a full commit sha'
        set -- --expected-head
        ;;
      equals)
        code=2
        needle='separate full commit sha argument'
        set -- --expected-head=
        ;;
      equals-full)
        code=2
        needle='separate full commit sha argument'
        set -- "--expected-head=$full"
        ;;
      twice)
        code=2
        needle='may be specified only once'
        set -- --expected-head "$full" --expected-head "$other"
        ;;
      conflict-sha)
        code=1
        needle='must not override the head commit'
        set -- --expected-head "$full" -- --sha "$other"
        ;;
      conflict-match)
        code=1
        needle='must not override the head commit'
        set -- --expected-head "$full" -- --match-head-commit "$other"
        ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/210 "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code "$code" "$rc" "expected-head-bad-$name"
    assert_grep "$needle" "$case_dir/stderr" \
      "expected-head-bad-$name: refusal did not name the bad input"
    assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
      "expected-head-bad-$name: state was recorded before the bad input was refused"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "expected-head-bad-$name: a bad input armed a merge poll"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "expected-head-bad-$name: gh pr merge ran for a bad input"
  done
  pass "fm-pr-merge refuses a malformed, abbreviated, missing, or conflicting --expected-head before any effect"
}

test_expected_head_keeps_existing_refusals() {
  local case_dir rc head
  head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

  case_dir=$(make_case expected-head-draft)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  jq -c '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
  mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/211 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-draft: a draft must still refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "expected-head-draft: the draft refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-draft: gh pr merge ran on a draft"

  case_dir=$(make_case expected-head-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/212 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-red: a red check must still refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "expected-head-red: the red check was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-red: gh pr merge ran on a red check"

  case_dir=$(make_case expected-head-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci classic:validate
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/213 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-required: a missing required check must still refuse"
  assert_grep "required check 'validate' has not reported at head $head" "$case_dir/stderr" \
    "expected-head-required: the missing required check was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-required: gh pr merge ran with a required check unreported"

  case_dir=$(make_case expected-head-hold)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  # Queued is enough. The hold check reads the captain-hold mark, and
  # fm-tasks-axi.sh refuses add --start without a dispatch record.
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-tasks-axi.sh" add task-x1 "Held merge" --kind ship --repo example \
    > "$case_dir/hold-add.out" 2> "$case_dir/hold-add.err" \
    || fail "expected-head-hold: could not add the task: $(cat "$case_dir/hold-add.err")"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-captain-hold.sh" hold task-x1 --reason "captain merge approval pending" \
    > "$case_dir/hold.out" 2> "$case_dir/hold.err" \
    || fail "expected-head-hold: could not hold the task: $(cat "$case_dir/hold.err")"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/214 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-hold: a captain hold must still refuse"
  assert_grep 'still held for the captain' "$case_dir/stderr" \
    "expected-head-hold: the hold refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-hold: gh pr merge ran while the task was held"

  case_dir=$(make_gitlab_case expected-head-review discussions=false)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-review: unresolved review discussion must still refuse"
  assert_grep 'blocking_discussions_resolved is "false", not true' "$case_dir/stderr" \
    "expected-head-review: the discussion refusal was skipped"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "expected-head-review: glab mr merge ran with review discussion open"

  case_dir=$(make_forgejo_case expected-head-fj-draft draft=true)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-draft: a Forgejo draft must still refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "expected-head-fj-draft: the draft refusal was skipped"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-draft: a Forgejo merge ran on a draft"

  case_dir=$(make_forgejo_case expected-head-fj-status)
  write_forgejo_status_json "$case_dir/tea-status.json" state=failure
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-status: a failed combined status must still refuse"
  assert_grep 'the combined commit status is "failure", not success' "$case_dir/stderr" \
    "expected-head-fj-status: the status refusal was skipped"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-status: a Forgejo merge ran on a failed status"

  case_dir=$(make_case expected-head-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/215 \
    --expected-head "$head" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "expected-head-away: an attended-only waiver while away must still refuse"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "expected-head-away: the authority refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-away: gh pr merge ran against the away authority"

  case_dir=$(make_case expected-head-identity)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '\npr=https://github.com/example/repo/pull/99\n' >> "$case_dir/state/task-x1.meta"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/216 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-identity: a different recorded PR must still refuse"
  assert_grep 'is bound to https://github.com/example/repo/pull/99' "$case_dir/stderr" \
    "expected-head-identity: the task identity refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-identity: gh pr merge ran for a task bound to another PR"
  pass "fm-pr-merge keeps draft, hold, review, check, authority, and identity refusals when --expected-head matches"
}

test_github_behind_update_refuses_concurrent_head_change() {
  local case_dir rc scenario old_head raced_head updated_head actual_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  raced_head=cccccccccccccccccccccccccccccccccccccccc
  updated_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for scenario in no-pin expected-pin; do
    case_dir=$(make_case "github-behind-concurrent-$scenario")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$updated_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
      "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$raced_head" > "$case_dir/github-head-after-view"
    printf '%s\n' "$updated_head" > "$case_dir/github-head-after-update"
    set -- --update-branch
    [ "$scenario" != expected-pin ] || set -- "$@" --expected-head "$old_head"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6189 "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    actual_head=$(cat "$case_dir/github-server-head")
    [ "$actual_head" = "$raced_head" ] \
      || fail "github-behind-concurrent-$scenario: unchecked replacement head was changed to $actual_head; expected $raced_head"
    expect_code 1 "$rc" "github-behind-concurrent-$scenario: a concurrent push must refuse"
    assert_grep 'HTTP 422' "$case_dir/stderr" \
      "github-behind-concurrent-$scenario: refusal must surface the head-mismatch response"
    assert_absent "$case_dir/github-update-done" \
      "github-behind-concurrent-$scenario: the rejected update changed the source branch"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-concurrent-$scenario: merged after the head mismatch"
    [ "$(grep -c '/pulls/6189/update-branch' "$case_dir/gh.log")" -eq 1 ] \
      || fail "github-behind-concurrent-$scenario: must make one bound request without retrying the replacement head"
    assert_grep "api --method PUT repos/example/repo/pulls/6189/update-branch -f expected_head_sha=$old_head" \
      "$case_dir/gh.log" "github-behind-concurrent-$scenario: update did not name the preflight head"
  done
  pass "fm-pr-merge refuses a concurrent source-head change before updating, with or without --expected-head"
}

test_github_updated_head_other_refusals_stop_waiting() {
  local FM_PR_REVIEW_EXPECTED_HEAD=''
  local case_dir rc blocker waiting visibility visible_head reason reads advice violations=''
  local old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for visibility in updated delayed; do
    visible_head=$new_head
    [ "$visibility" != delayed ] || visible_head=$old_head
    for blocker in draft closed conflict required-source; do
      for waiting in pending missing; do
        case_dir=$(make_case "github-behind-blocker-$visibility-$blocker-$waiting")
        add_gh_mocks "$case_dir" "$old_head"
        write_github_required "$case_dir" ruleset:ci
        jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        jq --arg head "$visible_head" --arg waiting "$waiting" --arg blocker "$blocker" '
          .mergeStateStatus = "CLEAN" | .headRefOid = $head |
          .statusCheckRollup = (if $waiting == "pending" then
            [{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS","conclusion":null}]
          else [] end) |
          if $blocker == "draft" then .isDraft = true
          elif $blocker == "closed" then .state = "CLOSED"
          elif $blocker == "conflict" then .mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"
          else . end' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
        printf '%s\n' "$visible_head" > "$case_dir/github-head-after-update"
        case "$blocker" in
          draft) reason='the pull request is a draft' ;;
          closed) reason='state is "CLOSED", not open' ;;
          conflict) reason='mergeStateStatus is DIRTY' ;;
          required-source)
            reason='the branch protection summary for base branch main could not be read'
            printf '%s\n' 'HTTP 502: required-check source unavailable' > "$case_dir/github-branch-fail-after-update"
            ;;
        esac
        set +e
        FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
          run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6190 --update-branch \
          > "$case_dir/stdout" 2> "$case_dir/stderr"
        rc=$?
        set -e
        expect_code 1 "$rc" "$visibility-$blocker-$waiting: the updated head must refuse"
        assert_grep "$reason" "$case_dir/stderr" "$visibility-$blocker-$waiting: missing the actual refusal reason"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "$visibility-$blocker-$waiting: merged despite a blocker"
        assert_absent "$case_dir/state/.control-task-x1.lock" "$visibility-$blocker-$waiting: task control lock remained held"
        assert_absent "$case_dir/state/.afk-contract.lock" "$visibility-$blocker-$waiting: away-authority lock remained held"
        [ "$(grep -c '/pulls/6190/update-branch' "$case_dir/gh.log")" -eq 1 ] \
          || fail "$visibility-$blocker-$waiting: the update request was repeated"
        reads=$(grep -c 'statusCheckRollup' "$case_dir/gh.log")
        advice=false
        if grep -q 'checks are not ready\|once its checks pass' "$case_dir/stderr"; then advice=true; fi
        printf 'observation: visibility=%s blocker=%s waiting=%s preflight_reads=%s retry_advice=%s\n' \
          "$visibility" "$blocker" "$waiting" "$reads" "$advice"
        # Collect every masking combination before reporting a regression failure.
        [ "$reads" -eq 2 ] || violations="$violations $visibility-$blocker-$waiting retried after the blocker;"
        [ "$advice" = false ] || violations="$violations $visibility-$blocker-$waiting suggested waiting for checks;"
      done
    done
  done
  [ -z "$violations" ] || fail "$violations"
  pass "fm-pr-merge immediately refuses draft, closed, conflicting, or unreadable updated heads despite pending or missing checks"
}

test_github_behind_update_preserves_reviewed_head_handoff() {
  local case_dir rc old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  case_dir=$(make_case github-behind-reviewed-head)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_REVIEW_EXPECTED_HEAD="$old_head" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6191 --update-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-reviewed-head: the new head must need a new reviewed-head handoff"
  assert_grep "does not equal ledger-reviewed head $old_head" "$case_dir/stderr" \
    "github-behind-reviewed-head: missing reviewed-head refusal: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6191/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-reviewed-head: explicit consent did not reach the bound update: $(cat "$case_dir/gh.log")"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-reviewed-head: merged without review of the updated head"
  pass "fm-pr-merge preserves an explicit reviewed-head handoff after a consented branch update"
}

test_github_behind_update_requires_opt_in_and_passing_guards() {
  local case_dir rc scenario head
  head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  for scenario in no-consent red draft unreadable-authority away-queue; do
    case_dir=$(make_case "github-behind-guard-$scenario")
    add_gh_mocks "$case_dir" "$head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    case "$scenario" in
      red)
        jq '.statusCheckRollup[0].conclusion = "FAILURE"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        ;;
      draft)
        jq '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        ;;
      unreadable-authority) chmod 000 "$case_dir/home/data/backlog.md" ;;
      away-queue)
        printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
        write_away_record "$case_dir" --words 'merge task-x1 when green'
        ;;
    esac
    set +e
    if [ "$scenario" = no-consent ]; then
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6184 \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    else
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6184 --update-branch \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    fi
    rc=$?
    set -e
    chmod 644 "$case_dir/home/data/backlog.md"
    [ "$rc" -ne 0 ] || fail "github-behind-guard-$scenario: the merge must refuse"
    assert_no_grep '/update-branch' "$case_dir/gh.log" \
      "github-behind-guard-$scenario: a refused merge changed the source branch"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-guard-$scenario: a refused merge reached the forge"
    [ "$(cat "$case_dir/github-head")" = "$head" ] \
      || fail "github-behind-guard-$scenario: the source head changed"
    if [ "$scenario" = no-consent ]; then
      assert_grep 'requires explicit --update-branch consent' "$case_dir/stderr" \
        "github-behind-guard-no-consent: refusal did not explain the opt-in"
    fi
  done
  pass "fm-pr-merge updates behind branches only with explicit opt-in after all guards pass"
}

test_github_behind_update_keeps_expected_head_pin() {
  local FM_PR_REVIEW_EXPECTED_HEAD=''
  local case_dir rc scenario expected old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for scenario in initial-mismatch updated-mismatch; do
    case_dir=$(make_case "github-behind-expected-$scenario")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
      "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
    expected=$old_head
    [ "$scenario" != initial-mismatch ] || expected=cccccccccccccccccccccccccccccccccccccccc
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6188 \
      --update-branch --expected-head "$expected" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-behind-expected-$scenario: a mismatched head must refuse"
    assert_grep "not the expected head $expected" "$case_dir/stderr" \
      "github-behind-expected-$scenario: refusal must retain the caller's head pin"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-expected-$scenario: merged a head the caller did not pin"
    if [ "$scenario" = initial-mismatch ]; then
      assert_no_grep '/update-branch' "$case_dir/gh.log" \
        "github-behind-expected-$scenario: updated before the caller's head matched"
      [ "$(cat "$case_dir/github-head")" = "$old_head" ] \
        || fail "github-behind-expected-$scenario: changed the unapproved source head"
    else
      assert_grep "api --method PUT repos/example/repo/pulls/6188/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
        "github-behind-expected-$scenario: explicit consent should permit the update"
      [ "$(cat "$case_dir/github-head")" = "$new_head" ] \
        || fail "github-behind-expected-$scenario: the consented update did not advance"
    fi
  done
  pass "fm-pr-merge retains --expected-head before and after a consented behind-branch update"
}

test_github_updated_head_failure_refuses_without_waiting_for_pending() {
  local FM_PR_REVIEW_EXPECTED_HEAD=''
  local case_dir rc kind old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for kind in check-run status-context; do
    case_dir=$(make_case "github-behind-failed-and-pending-$kind")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$new_head" --arg kind "$kind" '
      .mergeStateStatus = "CLEAN" | .headRefOid = $head |
      .statusCheckRollup = (if $kind == "check-run" then
        [{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"},
         {"__typename":"CheckRun","name":"slow","status":"IN_PROGRESS","conclusion":null}]
      else
        [{"__typename":"StatusContext","context":"ci","state":"FAILURE"},
         {"__typename":"StatusContext","context":"slow","state":"PENDING"}]
      end)' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
    set +e
    FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6185 --update-branch \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-behind-failed-and-pending-$kind: a failed check must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-behind-failed-and-pending-$kind: refusal did not name the failure"
    assert_no_grep 'checks are not ready' "$case_dir/stderr" \
      "github-behind-failed-and-pending-$kind: refusal obscured failure with a timeout"
    [ "$(grep -c 'statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
      || fail "github-behind-failed-and-pending-$kind: retried after a known failure"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-failed-and-pending-$kind: merged the failed head"
  done
  pass "fm-pr-merge refuses failed updated checks immediately while other checks are pending"
}

test_github_behind_updates_and_rechecks_before_merge() {
  local FM_PR_REVIEW_EXPECTED_HEAD=''
  local case_dir rc old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  case_dir=$(make_case github-behind-green)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6178 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-green: green updated head should merge: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6178/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-green: the branch was not updated"
  assert_logged_gh_merge "$case_dir" 6178 example/repo --merge
  grep -qxF "pr_head=$new_head" "$case_dir/meta-at-merge" \
    || fail "github-behind-green: the updated head was not recorded before the merge"

  case_dir=$(make_case github-behind-delayed-head)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  cp "$case_dir/github-view.json" "$case_dir/github-view-after-update.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6178 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-delayed-head: the old visible head should be awaited: $(cat "$case_dir/stderr")"
  [ "$(grep -c 'statusCheckRollup' "$case_dir/gh.log")" -eq 3 ] \
    || fail "github-behind-delayed-head: did not wait for the new head"
  assert_grep "--match-head-commit $new_head" "$case_dir/gh.log" \
    "github-behind-delayed-head: did not merge the verified new head"
  grep -qxF "pr_head=$new_head" "$case_dir/meta-at-merge" \
    || fail "github-behind-delayed-head: the updated head was not recorded before merging"

  case_dir=$(make_case github-behind-pending-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.statusCheckRollup[0].status = "COMPLETED" | .statusCheckRollup[0].conclusion = "SUCCESS"' \
    "$case_dir/github-view-after-update.json" > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6180 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-pending-after-update: pending new check should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6180 example/repo --merge

  case_dir=$(make_case github-behind-red-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].conclusion = "FAILURE"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6179 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-red-after-update: failed new check must refuse"
  assert_grep "api --method PUT repos/example/repo/pulls/6179/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-red-after-update: the branch was not updated"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-behind-red-after-update: the failed new check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-red-after-update: the failed updated head was merged"
  grep -qxF "pr_head=$new_head" "$case_dir/state/task-x1.meta" \
    || fail "github-behind-red-after-update: the updated head was not recorded"
  case_dir=$(make_case github-behind-default-squash)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6181 --update-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-default-squash: default method should update and merge: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6181/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-default-squash: the branch was not updated"
  assert_logged_gh_merge "$case_dir" 6181 example/repo --squash

  case_dir=$(make_case github-behind-unknown-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .mergeable = "UNKNOWN"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.mergeable = "MERGEABLE"' "$case_dir/github-view-after-update.json" \
    > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6182 --update-branch -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-unknown-after-update: transient UNKNOWN should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6182 example/repo --squash

  case_dir=$(make_case github-behind-unknown-after-waived-red)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .mergeable = "UNKNOWN" | .statusCheckRollup[0].conclusion = "FAILURE"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.mergeable = "MERGEABLE"' "$case_dir/github-view-after-update.json" \
    > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6186 --update-branch --allow-red ci -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-unknown-after-waived-red: UNKNOWN beside a waived failure should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6186 example/repo --squash

  case_dir=$(make_case github-behind-unreadable-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  printf '[]\n' > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6187 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-unreadable-after-update: an unreadable updated state must refuse"
  assert_grep 'could not read the GitHub pull request state' "$case_dir/stderr" \
    "github-behind-unreadable-after-update: the read failure was not reported"
  assert_no_grep 'head moved again' "$case_dir/stderr" \
    "github-behind-unreadable-after-update: a read failure was reported as a head change"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-unreadable-after-update: an unverified head was merged"

  case_dir=$(make_case github-behind-pending-cap)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6183 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-pending-cap: checks still pending past the cap must stop"
  assert_grep "api --method PUT repos/example/repo/pulls/6183/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-pending-cap: the branch was not updated"
  assert_grep "was updated to $new_head but its checks are not ready; run the merge again once its checks pass" "$case_dir/stderr" \
    "github-behind-pending-cap: the stop message was not printed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-pending-cap: an unverified head was merged"
  pass "fm-pr-merge updates a green behind branch and merges only after the new head is green"
}

test_github_behind_update_preserves_reviewed_head_handoff
test_github_updated_head_other_refusals_stop_waiting
test_github_behind_update_refuses_concurrent_head_change
test_github_base_modified_recovers_merged_state
test_github_base_modified_recovers_stale_pr_from_base
test_github_base_modified_without_landing_keeps_retry
test_github_base_modified_ignores_older_foreign_squash
test_github_base_modified_reports_unconfirmed_title_candidate
test_github_base_modified_scans_all_commit_pages
test_github_base_modified_associates_all_merge_methods
test_github_base_modified_unreadable_recovery_suppresses_retry
test_github_behind_update_requires_opt_in_and_passing_guards
test_github_behind_update_keeps_expected_head_pin
test_github_updated_head_failure_refuses_without_waiting_for_pending
test_github_behind_updates_and_rechecks_before_merge
test_expected_head_matching_reaches_each_forge
test_expected_head_mismatch_refuses_before_merge
test_expected_head_push_after_verify_is_refused_by_the_forge
test_expected_head_later_preflight_does_not_adopt_a_new_head
test_expected_head_bad_inputs_refuse_before_effects
test_expected_head_keeps_existing_refusals
