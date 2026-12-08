#!/usr/bin/env bash
# Behavior tests for bin/fm-silence-check.sh, the session-independent dead-man
# check: one captain hold per silence episode through the real
# bin/fm-captain-hold.sh and tasks-axi, its de-duplication and evidence-backed
# self-close, the push through a stub command channel, and the dry run. No real
# notifier or owner app is ever invoked: the only channel is a stub script.
# shellcheck disable=SC2016 # the stub's $1 expands when the stub runs
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

CHECK="$ROOT/bin/fm-silence-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-silence-check)
# No inherited notifier seam: the command channel below is the stub itself.
unset FM_WEDGE_ALARM_EXEC FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE

# A home that needs supervision (one task in flight), opted in, with a watcher
# beat <age> seconds old and an empty wake queue.
make_silence_home() {  # <name> <beat-age-seconds> [config line...]
  local home="$TMP_ROOT/$1" age=$2 line
  shift 2
  mkdir -p "$home/data" "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf 'project=demo\nwindow=fm-demo\nharness=claude\n' > "$home/state/demo.meta"
  : > "$home/config/silence-alert"
  for line in "$@"; do printf '%s\n' "$line" >> "$home/config/silence-alert"; done
  set_beat_age "$home" "$age"
  printf '%s\n' "$home"
}

set_beat_age() {  # <home> <seconds>
  touch -d "@$(( $(date +%s) - $2 ))" "$1/state/.last-watcher-beat"
}

queue_row_aged() {  # <home> <seconds>
  printf '%s\t1\tsignal\tdemo.status\tsignal: demo.status\n' "$(( $(date +%s) - $2 ))" > "$1/state/.wake-queue"
}

run_check() { "$CHECK" "$@"; }

# A tasks-axi that cannot run, ahead of the real one on PATH, so the hold
# owner cannot establish whether a call is open.
BROKEN_AXI="$TMP_ROOT/broken-axi"
mkdir -p "$BROKEN_AXI"
printf '#!/bin/sh\nexit 1\n' > "$BROKEN_AXI/tasks-axi"
chmod +x "$BROKEN_AXI/tasks-axi"

# Ids of tasks held for the captain (open, any lifecycle) in <home>.
silence_tasks() {  # <home>
  grep -oE 'silence-[0-9]+(-[0-9]+)?' "$1/data/backlog.md" 2>/dev/null | sort -u
}

task_full() { FM_HOME="$1" "$ROOT/bin/fm-tasks-axi.sh" show "$2" --full 2>/dev/null; }

hold_open() { FM_HOME="$1" "$ROOT/bin/fm-captain-hold.sh" open "$2" >/dev/null 2>&1; }

test_a_stale_beat_files_one_plain_words_hold() {
  local home task full
  home=$(make_silence_home beat-stale 1200 'label=on the build box')
  run_check "$home" || fail "the check failed on a silent home"
  task=$(silence_tasks "$home")
  [ "$(printf '%s\n' "$task" | grep -c .)" -eq 1 ] || fail "a silent home must file exactly one hold: $task"
  hold_open "$home" "$task" || fail "the filed silence call is not held for the captain"
  full=$(task_full "$home" "$task")
  assert_contains "$full" "Firstmate on the build box has not handled anything since" "the hold must name the home and since when"
  assert_contains "$full" "UTC" "the hold must give its time in UTC"
  assert_contains "$full" "its monitoring has stopped" "the hold must say what went silent"
  assert_contains "$full" "Restart its session." "the hold must say what to do"
  assert_not_contains "$full" "$home" "the hold must not carry a host path"
  assert_not_contains "$full" "wake" "the hold must not use internal terms"
  pass "silence check: a stale watcher beat files one plain-words captain hold"
}

test_a_stale_queue_alone_files_a_hold() {
  local home full
  home=$(make_silence_home queue-stale 5)
  queue_row_aged "$home" 1200
  run_check "$home" || fail "the check failed on a deaf home"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "an unhandled notification older than the window must file a hold"
  full=$(task_full "$home" "$(silence_tasks "$home")")
  assert_contains "$full" "a notification has been waiting unhandled" "the hold must say a notification is waiting"
  pass "silence check: an old unacknowledged wake files a hold even while the watcher beats"
}

test_a_fresh_home_and_a_home_without_work_stay_quiet() {
  local fresh idle
  fresh=$(make_silence_home fresh 5)
  queue_row_aged "$fresh" 60
  idle=$(make_silence_home idle 5000)
  queue_row_aged "$idle" 5000
  rm -f "$idle/state/demo.meta"
  run_check "$fresh" "$idle" || fail "the check failed on quiet homes"
  [ -z "$(silence_tasks "$fresh")" ] || fail "a healthy home filed a hold"
  [ -z "$(silence_tasks "$idle")" ] || fail "a home that needs no supervision filed a hold"
  [ ! -e "$idle/state/.silence-alert" ] || fail "a home that needs no supervision opened an episode"
  pass "silence check: a healthy home and a home with nothing to watch file nothing"
}

test_one_hold_per_episode_even_after_the_owner_closes_it() {
  local home task decision
  home=$(make_silence_home dedup 1200)
  run_check "$home" || fail "first run failed"
  run_check "$home" || fail "second run failed"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "a repeated run filed a second hold"
  task=$(silence_tasks "$home")
  decision="$TMP_ROOT/dedup-decision"
  printf 'seen, restarting later\n' > "$decision"
  FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" answer "$task" --decision-file "$decision" >/dev/null \
    || fail "fixture: the owner could not close the hold"
  run_check "$home" || fail "third run failed"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "a closed hold was re-filed inside the same episode"
  pass "silence check: one silence episode files at most one hold"
}

test_recovery_closes_the_hold_with_evidence_and_ends_the_episode() {
  local home task full again
  home=$(make_silence_home recovers 1200)
  FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" bind other-channel >/dev/null || fail "fixture: could not bind another answer source"
  run_check "$home" || fail "filing run failed"
  task=$(silence_tasks "$home")
  set_beat_age "$home" 5
  run_check "$home" || fail "the recovery run failed"
  hold_open "$home" "$task" && fail "a healthy home left its silence hold open"
  full=$(task_full "$home" "$task")
  assert_contains "$full" "healthy again" "the close must record the evidence that ended it"
  [ ! -e "$home/state/.silence-alert" ] || fail "recovery left the episode record"
  FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" binding other-channel >/dev/null 2>&1 || fail "the close removed another answer source's binding"
  set_beat_age "$home" 1300
  run_check "$home" || fail "the second episode run failed"
  again=$(silence_tasks "$home" | grep -vx "$task" || true)
  [ "$(printf '%s\n' "$again" | grep -c .)" -eq 1 ] || fail "a new silence episode must file a new hold"
  pass "silence check: recovery closes the hold on recorded evidence and a later silence files anew"
}

test_an_unreadable_hold_keeps_the_episode_for_the_next_run() {
  local home task
  home=$(make_silence_home open-unknown 1200)
  run_check "$home" || fail "filing run failed"
  task=$(silence_tasks "$home")
  set_beat_age "$home" 5
  if PATH="$BROKEN_AXI:$PATH" run_check "$home" 2>/dev/null; then
    fail "a recovery run that could not read the hold reported success"
  fi
  [ -e "$home/state/.silence-alert" ] || fail "a recovery run that could not read the hold dropped the episode record"
  hold_open "$home" "$task" || fail "a recovery run that could not read the hold changed it"
  run_check "$home" || fail "the retry run failed"
  hold_open "$home" "$task" && fail "the retry run left the silence hold open"
  [ ! -e "$home/state/.silence-alert" ] || fail "the retry run left the episode record"
  pass "silence check: a recovery run that cannot read the hold keeps the episode and the next run closes it"
}

test_a_home_without_any_beat_is_dated_from_its_first_sighting() {
  local home full
  home=$(make_silence_home never-beat 0)
  rm -f "$home/state/.last-watcher-beat"
  run_check "$home" || fail "the first run failed"
  [ -z "$(silence_tasks "$home")" ] || fail "a home first seen without a beat filed a hold at once"
  printf '%s\n' "$(( $(date +%s) - 960 ))" > "$home/state/.silence-alert-seen"
  run_check "$home" || fail "the later run failed"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "a home without a beat for the whole window filed no hold"
  full=$(task_full "$home" "$(silence_tasks "$home")")
  assert_contains "$full" "(16 minutes)" "the hold must date the silence from the first run that saw no beat"
  pass "silence check: a home that never beat is reported once it has gone the window without one"
}

test_push_reaches_the_command_channel_once_per_episode() {
  local home stub log
  log="$TMP_ROOT/push.log"
  stub="$TMP_ROOT/push-stub"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> %q\n' "$log" > "$stub"
  chmod +x "$stub"
  home=$(make_silence_home push 1200 "command:$stub \"\$1\"")
  run_check "$home" || fail "the push run failed"
  run_check "$home" || fail "the repeat run failed"
  [ "$(grep -c . "$log" 2>/dev/null)" -eq 1 ] || fail "the push must fire exactly once per episode: $(cat "$log" 2>/dev/null)"
  assert_grep "has not handled anything since" "$log" "the push must carry the plain-words alert"
  pass "silence check: the opt-in push channel fires once per episode"
}

test_dry_run_reports_and_changes_nothing() {
  local home stub log out
  log="$TMP_ROOT/dry.log"
  stub="$TMP_ROOT/dry-stub"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> %q\n' "$log" > "$stub"
  chmod +x "$stub"
  home=$(make_silence_home dry 1200 "command:$stub \"\$1\"")
  out=$(run_check --dry-run "$home") || fail "the dry run failed"
  assert_contains "$out" "would file a held call" "the dry run must say what it would file"
  assert_contains "$out" "would push" "the dry run must say what it would push"
  assert_contains "$out" "the hold owner can file here" "the dry run must say the hold owner can file"
  [ -z "$(silence_tasks "$home")" ] || fail "the dry run filed a hold"
  [ ! -e "$home/state/.silence-alert" ] || fail "the dry run wrote the episode record"
  [ ! -s "$log" ] || fail "the dry run pushed"
  pass "silence check: the dry run prints what it would file and push and changes nothing"
}

test_dry_run_reports_a_hold_owner_that_cannot_file() {
  local home fresh out
  home=$(make_silence_home dry-broken 1200)
  if out=$(PATH="$BROKEN_AXI:$PATH" run_check --dry-run "$home" 2>/dev/null); then
    fail "a dry run whose hold owner cannot run reported success"
  fi
  assert_contains "$out" "cannot file a held call" "the dry run must say real runs would fail to file"
  [ -z "$(silence_tasks "$home")" ] || fail "the dry run filed a hold"
  # A home with no backlog yet reads every call as absent without tasks-axi,
  # but filing its first hold still needs a compatible one.
  fresh=$(make_silence_home dry-broken-no-backlog 1200)
  rm -f "$fresh/data/backlog.md"
  if out=$(PATH="$BROKEN_AXI:$PATH" run_check --dry-run "$fresh" 2>/dev/null); then
    fail "a dry run in a home without a backlog passed an unusable tasks-axi"
  fi
  assert_contains "$out" "no compatible tasks-axi" "the dry run must name the unusable tasks-axi"
  [ ! -e "$fresh/data/backlog.md" ] || fail "the dry run created a backlog"
  pass "silence check: the dry run reports a hold owner that cannot file here"
}

# The home path is data: an apostrophe and shell syntax in it never run, and the
# check lock is still released.
test_a_home_path_with_shell_characters_is_never_run() {
  local home
  home=$(make_silence_home "odd'\$(touch pwned)'home" 1200)
  ( cd "$TMP_ROOT" && run_check "$home" ) || fail "the check failed on a home whose path holds shell characters"
  [ ! -e "$TMP_ROOT/pwned" ] || fail "the home path ran as shell code"
  [ ! -e "$home/state/.silence-alert.lock" ] || fail "the check left its lock behind"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "the home was not checked"
  pass "silence check: a home path with an apostrophe and shell syntax is never run as code"
}

# Every queue row counts: a fresh or malformed first row does not hide an old one.
test_an_old_wake_behind_a_newer_row_files_a_hold() {
  local home now
  home=$(make_silence_home queue-later-stale 5)
  now=$(date +%s)
  {
    printf 'not-a-time\t1\tsignal\tdemo.status\tsignal: demo.status\n'
    printf '%s\t2\tsignal\tdemo.status\tsignal: demo.status\n' "$((now - 60))"
    printf '%s\t3\tsignal\tdemo.status\tsignal: demo.status\n' "$((now - 1200))"
  } > "$home/state/.wake-queue"
  run_check "$home" || fail "the check failed"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "an old notification behind a newer row filed no hold"
  pass "silence check: the oldest unacknowledged wake counts wherever it sits in the queue"
}

# An episode that ended because the home needed no supervision, followed by a
# returning need under the same old beat, is a new episode with its own task.
test_a_returning_need_files_a_new_task() {
  local home first second
  home=$(make_silence_home need-returns 1200)
  run_check "$home" || fail "the first episode run failed"
  first=$(silence_tasks "$home")
  mv "$home/state/demo.meta" "$home/state/demo.meta.away"
  run_check "$home" || fail "the run that ended the episode failed"
  hold_open "$home" "$first" && fail "fixture: the first episode's hold is still open"
  mv "$home/state/demo.meta.away" "$home/state/demo.meta"
  run_check "$home" || fail "a returning need could not file its hold"
  second=$(silence_tasks "$home" | grep -vx "$first" || true)
  [ "$(printf '%s\n' "$second" | grep -c .)" -eq 1 ] || fail "a returning need must file one new task: $(silence_tasks "$home")"
  hold_open "$home" "$second" || fail "the new episode's hold is not held"
  pass "silence check: a returning need under the same old beat files a new task"
}

# A run stopped after writing the episode record but before filing retries the
# same task instead of filing a second one.
test_an_interrupted_filing_retries_the_same_task() {
  local home
  home=$(make_silence_home filing-interrupted 1200)
  printf 'since=%s\ntask=silence-7\npushed=0\nfiled=0\n' "$(( $(date +%s) - 1200 ))" > "$home/state/.silence-alert"
  run_check "$home" || fail "the retry run failed"
  [ "$(silence_tasks "$home")" = silence-7 ] || fail "the retry filed another task: $(silence_tasks "$home")"
  hold_open "$home" silence-7 || fail "the retried hold is not held"
  assert_grep 'filed=1' "$home/state/.silence-alert" "the retry must mark the hold filed"
  pass "silence check: an interrupted filing retries the same task"
}

# The push is recorded before it is sent, so a run stopped mid-send never sends
# it again.
test_the_push_is_recorded_before_it_is_sent() {
  local home stub log
  log="$TMP_ROOT/push-order.log"
  stub="$TMP_ROOT/push-order-stub"
  home="$TMP_ROOT/push-order"
  printf '#!/usr/bin/env bash\nif grep -qx pushed=1 %q; then echo recorded; else echo unrecorded; fi >> %q\n' \
    "$home/state/.silence-alert" "$log" > "$stub"
  chmod +x "$stub"
  make_silence_home push-order 1200 "command:$stub" >/dev/null
  run_check "$home" || fail "the push run failed"
  [ "$(cat "$log" 2>/dev/null)" = recorded ] || fail "the push was sent before it was recorded: $(cat "$log" 2>/dev/null)"
  pass "silence check: the push is recorded before it is sent"
}

# Another live run holds the home's check: this run skips it. A lock its owner
# left behind is reclaimed, and a lock that cannot be taken at all is an error.
test_the_check_lock_skips_a_live_run_and_reclaims_a_dead_one() {
  local home holder bad i=0
  home=$(make_silence_home locked 1200)
  STATE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" && : > "$2.held"; sleep 60' \
    _ "$ROOT" "$home/state/.silence-alert.lock" &
  holder=$!
  while [ ! -e "$home/state/.silence-alert.lock.held" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$home/state/.silence-alert.lock.held" ] || fail "fixture: the holder never took the lock"
  run_check "$home" || fail "a run that found the check already running reported failure"
  [ -z "$(silence_tasks "$home")" ] || fail "a run checked a home another live run holds"
  kill -KILL "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null || true
  sleep 3
  run_check "$home" || fail "the run after the holder died failed"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "a lock left by a dead run was not reclaimed"
  bad=$(make_silence_home lock-blocked 1200)
  printf 'not a lock\n' > "$bad/state/.silence-alert.lock"
  if run_check "$bad" 2>/dev/null; then
    fail "a lock that could not be taken reported success"
  fi
  pass "silence check: the check lock skips a live run, reclaims a dead one, and reports a lock it cannot take"
}

test_a_home_without_the_opt_in_is_untouched() {
  local home
  home=$(make_silence_home disabled 1200)
  rm -f "$home/config/silence-alert"
  run_check "$home" || fail "the check failed on a home without the opt-in"
  [ -z "$(silence_tasks "$home")" ] || fail "a home without the opt-in filed a hold"
  [ ! -e "$home/state/.silence-alert" ] || fail "a home without the opt-in got an episode record"
  pass "silence check: a home that did not opt in is never touched"
}

fm_test_run \
  test_a_stale_beat_files_one_plain_words_hold \
  test_a_stale_queue_alone_files_a_hold \
  test_a_fresh_home_and_a_home_without_work_stay_quiet \
  test_one_hold_per_episode_even_after_the_owner_closes_it \
  test_recovery_closes_the_hold_with_evidence_and_ends_the_episode \
  test_an_unreadable_hold_keeps_the_episode_for_the_next_run \
  test_a_home_without_any_beat_is_dated_from_its_first_sighting \
  test_push_reaches_the_command_channel_once_per_episode \
  test_dry_run_reports_and_changes_nothing \
  test_dry_run_reports_a_hold_owner_that_cannot_file \
  test_a_home_without_the_opt_in_is_untouched \
  test_a_home_path_with_shell_characters_is_never_run \
  test_an_old_wake_behind_a_newer_row_files_a_hold \
  test_a_returning_need_files_a_new_task \
  test_an_interrupted_filing_retries_the_same_task \
  test_the_push_is_recorded_before_it_is_sent \
  test_the_check_lock_skips_a_live_run_and_reclaims_a_dead_one
