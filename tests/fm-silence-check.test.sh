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

# A stub command channel that appends each pushed alert to <log>.
push_stub() {  # <log>
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> %q\n' "$1" > "$1.stub"
  chmod +x "$1.stub"
  printf 'command:%s "$1"\n' "$1.stub"
}

pushes() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }

# Bind <mate> to <parent> as its local secondmate "mate", in flight there.
bind_parent() {  # <mate> <parent>
  printf 'mate\n' > "$1/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$2" > "$1/.fm-secondmate-parent"
  printf 'kind=secondmate\nharness=claude\n' > "$2/state/mate.meta"
}

# The push needs no backlog tool, agent, or parent: it goes out first, and once,
# however often the filing behind it fails.
test_the_push_does_not_wait_for_the_hold() {
  local home log="$TMP_ROOT/push-first.log"
  home=$(make_silence_home push-first 1200 "$(push_stub "$log")")
  PATH="$BROKEN_AXI:$PATH" run_check "$home" 2>/dev/null && fail "a hold that could not be filed was reported as filed"
  [ "$(pushes "$log")" = 1 ] || fail "the alert was not pushed while the hold could not be filed"
  PATH="$BROKEN_AXI:$PATH" run_check "$home" 2>/dev/null
  run_check "$home" || fail "the run that could file again failed"
  [ "$(pushes "$log")" = 1 ] || fail "a retried filing pushed the alert again: $(cat "$log")"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "the retry must file exactly one hold: $(silence_tasks "$home")"
  pass "silence check: the push goes out once even while the hold cannot be filed"
}

# A secondmate's hold reaches only itself and its parent, so without a channel of
# its own its alert goes out through the one its parent configured.
test_a_secondmate_without_a_channel_pushes_through_its_parents() {
  local parent mate own log="$TMP_ROOT/parent-push.log" own_log="$TMP_ROOT/own-push.log"
  parent=$(make_silence_home route-parent 5 "$(push_stub "$log")")
  mate=$(make_silence_home route-mate 1200 'label=the platform mate')
  bind_parent "$mate" "$parent"
  run_check "$mate" || fail "the check failed on a silent secondmate"
  [ "$(pushes "$log")" = 1 ] || fail "a silent secondmate did not push through its parent's channel"
  assert_grep "Firstmate the platform mate has not handled anything since" "$log" "the push must name the silent home"
  own=$(make_silence_home route-own 1200 "$(push_stub "$own_log")")
  bind_parent "$own" "$parent"
  run_check "$own" || fail "the check failed on a secondmate with its own channel"
  [ "$(pushes "$own_log")" = 1 ] && [ "$(pushes "$log")" = 1 ] || fail "a secondmate's own channel must replace its parent's"
  pass "silence check: a secondmate without a channel pushes through its parent's"
}

# A healthy secondmate under a parent that has stopped handling anything and never
# opted in (issue #155). Sets MATE, PARENT, and PUSH_LOG.
make_stalled_parent() {  # <name>
  PUSH_LOG="$TMP_ROOT/$1.log"
  PARENT=$(make_silence_home "$1-parent" 5)
  rm -f "$PARENT/config/silence-alert"
  queue_row_aged "$PARENT" 1500
  MATE=$(make_silence_home "$1-mate" 5 'label=the platform mate' "$(push_stub "$PUSH_LOG")")
  bind_parent "$MATE" "$PARENT"
}

escalate() {  # <age-seconds> <line with @AT@ for its time tag>
  printf '%s\n' "${2/@AT@/[at=$(( $(date +%s) - $1 ))]}" >> "$PARENT/state/mate.status"
}

state_digest() { ( cd "$1/state" && find . | LC_ALL=C sort && find . -type f -exec cksum {} + | LC_ALL=C sort ); }

test_an_escalation_unread_by_a_silent_parent_is_pushed_once() {
  local before
  make_stalled_parent unread
  escalate 1200 'blocked [key=main-stalled] @AT@: internal words about /srv/secret-path'
  before=$(state_digest "$PARENT")
  run_check "$MATE" || fail "the check failed on an unread escalation"
  run_check "$MATE" || fail "the repeat run failed"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "an unread escalation must be pushed exactly once: $(cat "$PUSH_LOG" 2>/dev/null)"
  assert_grep "Firstmate the platform mate raised something for you" "$PUSH_LOG" "the push must name who escalated"
  assert_grep "unread-parent" "$PUSH_LOG" "the push must name the silent parent"
  assert_no_grep "secret-path" "$PUSH_LOG" "the push must not carry the escalation's own text"
  [ -z "$(silence_tasks "$MATE")" ] || fail "a healthy secondmate filed a silence hold for its parent's silence"
  [ "$(state_digest "$PARENT")" = "$before" ] || fail "the check changed its parent's state"
  # The parent works again, then stalls again on a new escalation.
  rm -f "$PARENT/state/.wake-queue"
  run_check "$MATE" || fail "the recovery run failed"
  queue_row_aged "$PARENT" 1500
  run_check "$MATE" || fail "the second stall's run failed"
  [ "$(pushes "$PUSH_LOG")" = 2 ] || fail "a second stall must push again"
  pass "silence check: an escalation a silent parent has not read is pushed once per stall"
}

test_only_a_waiting_escalation_under_a_silent_parent_is_pushed() {
  local before
  make_stalled_parent quiet
  escalate 1200 'done @AT@: finished the report'
  escalate 1200 'working @AT@: next task'
  escalate 1200 'blocked [key=tool] @AT@: no login'
  escalate 1100 'resolved [key=tool] @AT@: login is back'
  escalate 1200 'needs-decision [key=captain-hold-silence-7-1] @AT@: captain hold silence-7: not responding'
  escalate 60 'needs-decision [key=fresh] @AT@: which format?'
  # A keyless line is the default key, so either answer form closes it.
  escalate 1200 'needs-decision @AT@: which colour?'
  escalate 1100 'resolved [key=default] @AT@: answered: blue'
  escalate 1200 'blocked @AT@: no network'
  escalate 1100 'resolved @AT@: network is back'
  escalate 1200 'needs-decision [key=captain-hold-api-1] [until=2999-01-01] @AT@: captain hold api-1: deferred'
  escalate 1200 'failed [key=export] @AT@: export crashed'
  escalate 1100 'resolved [key=export] @AT@: rerun passed'
  escalate 60 'failed @AT@: build broke a minute ago'
  run_check "$MATE" || fail "the check failed without a waiting escalation"
  [ "$(pushes "$PUSH_LOG")" = 0 ] || fail "a line that is not a waiting escalation was pushed: $(cat "$PUSH_LOG")"

  # Read by the parent's own drain, which leaves its queue unacknowledged.
  make_stalled_parent read
  escalate 1200 'needs-decision [key=format] @AT@: which format?'
  escalate 1200 'failed @AT@: build broke'
  printf 'working: demo\n' > "$PARENT/state/demo.status"
  assert_contains "$(FM_HOME="$PARENT" "$ROOT/bin/fm-wake-drain.sh" 2>&1)" "which format?" \
    "fixture: the parent's drain did not present the escalation"
  [ -s "$PARENT/state/.wake-queue" ] || fail "fixture: the parent's drain emptied its queue"
  before=$(state_digest "$PARENT")
  run_check "$MATE" || fail "the check failed on a read escalation"
  [ "$(state_digest "$PARENT")" = "$before" ] || fail "the check changed the state of a parent with read positions"
  [ "$(pushes "$PUSH_LOG")" = 0 ] || fail "an escalation the parent has read was pushed"

  make_stalled_parent healthy
  rm -f "$PARENT/state/.wake-queue"
  escalate 1200 'needs-decision [key=format] @AT@: which format?'
  run_check "$MATE" || fail "the check failed under a healthy parent"
  [ "$(pushes "$PUSH_LOG")" = 0 ] || fail "an unread escalation under a healthy parent was pushed"
  pass "silence check: only an old, open, unread escalation under a silent parent is pushed"
}

test_a_keyless_escalation_unread_by_a_silent_parent_is_pushed() {
  make_stalled_parent keyless
  escalate 1200 'needs-decision @AT@: which format?'
  escalate 1200 'working @AT@: waiting on the answer'
  escalate 1100 'done @AT@: finished batch 3'
  run_check "$MATE" || fail "the check failed on an unread keyless escalation"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "an open keyless escalation must be pushed after a later done: $(cat "$PUSH_LOG" 2>/dev/null)"

  # Only a resolution closes a decision; a done line with its key does not.
  make_stalled_parent keyed-done
  escalate 1200 'blocked [key=batch-3] @AT@: no login'
  escalate 1100 'done [key=batch-3] @AT@: finished batch 3'
  run_check "$MATE" || fail "the check failed on a keyed escalation followed by done"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a keyed escalation must be pushed after a done with its key"

  make_stalled_parent failed
  escalate 1200 'failed @AT@: build broke'
  run_check "$MATE" || fail "the check failed on an unread keyless failure"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "an unread keyless failure must be pushed"

  # An answered keyless decision does not close a failure that comes after it.
  make_stalled_parent failed-after-answer
  escalate 1500 'needs-decision @AT@: which format?'
  escalate 1400 'resolved @AT@: answered: csv'
  escalate 1200 'failed @AT@: build broke'
  run_check "$MATE" || fail "the check failed on a failure after an answered decision"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a keyless failure after an answered decision must be pushed"

  # Only a resolution with the failure's own key closes it.
  make_stalled_parent failed-keyed
  escalate 1200 'failed [key=export] @AT@: export crashed'
  escalate 1100 'resolved [key=import] @AT@: rerun passed'
  run_check "$MATE" || fail "the check failed on an unread keyed failure"
  run_check "$MATE" || fail "the repeat run failed on an unread keyed failure"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a keyed failure resolved under another key must be pushed once: $(pushes "$PUSH_LOG")"

  make_stalled_parent lapsed
  escalate 1200 'needs-decision [key=captain-hold-api-2] [until=2000-01-01] @AT@: captain hold api-2: deferred'
  run_check "$MATE" || fail "the check failed on an escalation whose deferral lapsed"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "an escalation whose [until=] date has passed must be pushed"
  pass "silence check: an unread failure, an escalation a done line did not close, or one past its deferral, is pushed"
}

# A republished key is dated as the shared decision fold dates it.
test_a_replaced_escalation_is_dated_by_the_line_that_replaced_it() {
  make_stalled_parent replaced
  escalate 1200 'needs-decision [key=format] @AT@: csv or json?'
  escalate 60 'needs-decision [key=format] @AT@: csv, json, or both?'
  run_check "$MATE" || fail "the check failed on a replaced escalation"
  [ "$(pushes "$PUSH_LOG")" = 0 ] || fail "an escalation replaced a minute ago was pushed as old"

  make_stalled_parent republished
  escalate 1200 'needs-decision [key=format] @AT@: csv or json?'
  escalate 60 'needs-decision [key=format] @AT@: csv or json?'
  run_check "$MATE" || fail "the check failed on a republished escalation"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "repeating an unanswered escalation must not restart its age"
  pass "silence check: a changed escalation starts a new age and a repeated one keeps its own"
}

# A record left by an earlier stall says nothing about this one, whoever left it.
test_a_record_from_an_earlier_stall_never_mutes_a_new_one() {
  local who second old
  old="@$(( $(date +%s) - 7200 ))"
  for who in own sibling parent; do
    make_stalled_parent "earlier-$who"
    escalate 1200 'blocked [key=one] @AT@: no login'
    second=$(make_silence_home "earlier-$who-second" 5 "$(push_stub "$PUSH_LOG")")
    bind_parent "$second" "$PARENT"
    printf 'second\n' > "$second/.fm-secondmate-home"
    printf 'kind=secondmate\nharness=claude\n' > "$PARENT/state/second.meta"
    cp "$PARENT/state/mate.status" "$PARENT/state/second.status"
    case "$who" in
      own) run_check "$MATE" ;;
      sibling) run_check "$second" ;;
      parent)
        push_stub "$PUSH_LOG" > "$PARENT/config/silence-alert"
        run_check "$PARENT" ;;
    esac || fail "the first stall's run failed ($who)"
    [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "fixture: the first stall was not pushed ($who)"
    # The parent recovered and stalled again with no run in between, and a home
    # that left the timer never cleared its record.
    rm -f "$PARENT/config/silence-alert"
    touch -d "$old" "$MATE/state/.silence-alert-parent" "$second/state/.silence-alert-parent" "$PARENT/state/.silence-alert"
    case "$who" in
      own) rm -f "$second/state/.silence-alert-parent" "$PARENT/state/.silence-alert" ;;
      sibling) rm -f "$MATE/state/.silence-alert-parent" "$PARENT/state/.silence-alert" ;;
      parent) rm -f "$MATE/state/.silence-alert-parent" "$second/state/.silence-alert-parent" ;;
    esac
    run_check "$MATE" "$second" || fail "the new stall's run failed ($who)"
    [ "$(pushes "$PUSH_LOG")" = 2 ] || fail "a record from an earlier stall muted a new one ($who): $(cat "$PUSH_LOG")"
  done

  # A home's own silence follows the same rule.
  PUSH_LOG="$TMP_ROOT/earlier-self.log"
  MATE=$(make_silence_home earlier-self 1200 "$(push_stub "$PUSH_LOG")")
  run_check "$MATE" || fail "the first silence's run failed"
  touch -d "$old" "$MATE/state/.silence-alert"
  run_check "$MATE" || fail "the second silence's run failed"
  run_check "$MATE" || fail "the second silence's repeat run failed"
  [ "$(pushes "$PUSH_LOG")" = 2 ] || fail "a home's record from an earlier silence muted a new one"
  pass "silence check: a record from an earlier stall never mutes a new one"
}

# The parent read the first escalation, so a later one is not covered by the
# alert about the first, though the parent's queue never moved.
test_an_escalation_raised_after_the_pushed_one_was_read_is_pushed() {
  make_stalled_parent second-escalation
  escalate 1300 'needs-decision [key=format] @AT@: which format?'
  run_check "$MATE" || fail "the first escalation's run failed"
  printf 'working: demo\n' > "$PARENT/state/demo.status"
  assert_contains "$(FM_HOME="$PARENT" "$ROOT/bin/fm-wake-drain.sh" 2>&1)" "which format?" \
    "fixture: the parent's drain did not present the escalation"
  escalate 1200 'blocked [key=login] @AT@: no login'
  run_check "$MATE" || fail "the second escalation's run failed"
  run_check "$MATE" || fail "the repeat run failed"
  [ "$(pushes "$PUSH_LOG")" = 2 ] || fail "an escalation raised after the pushed one was read got no alert: $(pushes "$PUSH_LOG")"
  pass "silence check: an escalation raised after the pushed one was read is pushed"
}

# A channel that fails told nobody: the next run sends again, and a parent whose
# own alert failed does not silence its secondmate's.
test_a_failed_push_is_not_a_delivered_one() {
  local home failing="$TMP_ROOT/failing-stub" out
  printf '#!/usr/bin/env bash\n[ -e "$0.ok" ] || exit 1\nprintf "%%s\\n" "$1" >> "$0.log"\n' > "$failing"
  chmod +x "$failing"

  make_stalled_parent failed-push
  printf 'command:%s "$1"\n' "$failing" > "$MATE/config/silence-alert"
  escalate 1200 'blocked [key=one] @AT@: no login'
  out=$(run_check "$MATE" 2>&1) && fail "a push that failed was reported as sent"
  assert_contains "$out" "could not push" "the failed run must say the alert did not go out"
  : > "$failing.ok"
  run_check "$MATE" || fail "the run after the channel worked again failed"
  run_check "$MATE" || fail "the repeat run failed"
  [ "$(pushes "$failing.log")" = 1 ] || fail "a failed push must be retried until it is sent once"

  rm -f "$failing.ok" "$failing.log"
  make_stalled_parent parent-failed-push
  printf 'command:%s "$1"\n' "$failing" > "$PARENT/config/silence-alert"
  escalate 1200 'blocked [key=one] @AT@: no login'
  run_check "$MATE" "$PARENT" 2>/dev/null && fail "a home whose own push failed was reported as alerted"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a parent's failed push muted its secondmate's alert"

  home=$(make_silence_home own-failed-push 1200 "command:$failing \"\$1\"")
  run_check "$home" 2>/dev/null && fail "a home's own failed push was reported as sent"
  [ "$(silence_tasks "$home" | grep -c .)" -eq 1 ] || fail "a failed push held back the hold"
  : > "$failing.ok"
  run_check "$home" || fail "the retry of a home's own push failed"
  run_check "$home" || fail "the run after a home's own push failed"
  [ "$(pushes "$failing.log")" = 1 ] || fail "a home's own failed push must be retried until it is sent once"
  pass "silence check: a push that failed is retried and never counts as an alert the owner got"
}

# off turns the push off, so it neither fails nor counts as an alert sent.
test_a_channel_turned_off_tells_nobody() {
  make_stalled_parent off
  printf 'off\n' > "$PARENT/config/silence-alert"
  escalate 1200 'blocked [key=one] @AT@: no login'
  run_check "$PARENT" "$MATE" || fail "a channel turned off was reported as a failure"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a parent with its push turned off muted its secondmate's alert"
  pass "silence check: a push turned off is no failure and mutes no other home"
}

test_a_damaged_push_record_does_not_count_as_a_push() {
  make_stalled_parent damaged
  escalate 1200 'blocked [key=one] @AT@: no login'
  : > "$MATE/state/.silence-alert-parent"
  run_check "$MATE" || fail "the check failed on an empty push record"
  run_check "$MATE" || fail "the repeat run failed"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "an empty push record muted the alert"
  pass "silence check: a push record left incomplete does not count as a push"
}

test_a_secondmate_whose_parent_cannot_be_resolved_says_so() {
  local out
  make_stalled_parent unbound
  rm -f "$MATE/.fm-secondmate-parent"
  escalate 1200 'blocked [key=one] @AT@: no login'
  out=$(run_check "$MATE" 2>&1) && fail "a secondmate with no readable parent binding reported success"
  assert_contains "$out" "cannot tell which home it reports to" "the failed run must say what is missing"
  set_beat_age "$MATE" 1200
  run_check "$MATE" 2>/dev/null
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a missing parent binding stopped the home's own alert"
  pass "silence check: a secondmate whose parent cannot be resolved says so and still alerts for itself"
}

# One stalled parent is one thing to fix, however many homes notice it and in
# whatever order the timer lists them.
test_one_stalled_parent_is_pushed_once_across_homes() {
  local first second before
  make_stalled_parent shared
  first=$MATE
  second=$(make_silence_home shared-second 5 "$(push_stub "$PUSH_LOG")")
  bind_parent "$second" "$PARENT"
  printf 'second\n' > "$second/.fm-secondmate-home"
  printf 'kind=secondmate\nharness=claude\n' > "$PARENT/state/second.meta"
  escalate 1200 'blocked [key=one] @AT@: no login'
  cp "$PARENT/state/mate.status" "$PARENT/state/second.status"
  before=$(state_digest "$PARENT")
  run_check "$first" "$second" || fail "the check failed on two secondmates of one silent parent"
  run_check "$second" "$first" || fail "the repeat run failed"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "one stalled parent must push once across its secondmates: $(cat "$PUSH_LOG")"
  [ "$(state_digest "$PARENT")" = "$before" ] || fail "the check changed its parent's state"

  # The parent's own alert already says the same thing, even when listed last.
  make_stalled_parent own-alert
  push_stub "$PUSH_LOG" > "$PARENT/config/silence-alert"
  escalate 1200 'blocked [key=one] @AT@: no login'
  run_check "$MATE" "$PARENT" || fail "the check failed on an opted-in silent parent"
  run_check "$MATE" || fail "the repeat run failed"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a parent that pushed its own silence must not be pushed again: $(cat "$PUSH_LOG")"
  assert_grep "Firstmate own-alert-parent has not handled anything since" "$PUSH_LOG" "the parent's own alert must be the one sent"
  pass "silence check: one stalled parent is pushed once across the homes that notice it"
}

test_a_secondmate_with_no_channel_anywhere_says_so() {
  local out
  make_stalled_parent no-channel
  : > "$MATE/config/silence-alert"
  escalate 1200 'needs-decision [key=format] @AT@: which format?'
  out=$(run_check --dry-run "$MATE") || fail "the dry run failed"
  assert_contains "$out" "no push channel here or in its parent" "the dry run must say no alert can leave the parent channel"
  out=$(run_check "$MATE" 2>&1) && fail "an escalation that could not be pushed reported success"
  assert_contains "$out" "no push channel" "the failed run must say why"
  printf '%s\n' "$(push_stub "$PUSH_LOG")" > "$MATE/config/silence-alert"
  run_check "$MATE" || fail "the run after a channel was configured failed"
  [ "$(pushes "$PUSH_LOG")" = 1 ] || fail "a channel configured during the stall did not get the alert"
  pass "silence check: a secondmate whose alert has no channel says so and pushes once it has one"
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

# The attempt is recorded before it is sent, so a run stopped mid-send never
# sends it again, and the record does not yet claim the owner was told.
test_the_push_is_recorded_before_it_is_sent() {
  local home stub log
  log="$TMP_ROOT/push-order.log"
  stub="$TMP_ROOT/push-order-stub"
  home="$TMP_ROOT/push-order"
  printf '#!/usr/bin/env bash\nif grep -qx pushed=sending %q; then echo recorded; else echo unrecorded; fi >> %q\n' \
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
  test_the_push_does_not_wait_for_the_hold \
  test_a_secondmate_without_a_channel_pushes_through_its_parents \
  test_an_escalation_unread_by_a_silent_parent_is_pushed_once \
  test_only_a_waiting_escalation_under_a_silent_parent_is_pushed \
  test_a_keyless_escalation_unread_by_a_silent_parent_is_pushed \
  test_a_replaced_escalation_is_dated_by_the_line_that_replaced_it \
  test_a_record_from_an_earlier_stall_never_mutes_a_new_one \
  test_an_escalation_raised_after_the_pushed_one_was_read_is_pushed \
  test_a_failed_push_is_not_a_delivered_one \
  test_a_channel_turned_off_tells_nobody \
  test_a_damaged_push_record_does_not_count_as_a_push \
  test_a_secondmate_whose_parent_cannot_be_resolved_says_so \
  test_one_stalled_parent_is_pushed_once_across_homes \
  test_a_secondmate_with_no_channel_anywhere_says_so \
  test_dry_run_reports_and_changes_nothing \
  test_dry_run_reports_a_hold_owner_that_cannot_file \
  test_a_home_without_the_opt_in_is_untouched \
  test_a_home_path_with_shell_characters_is_never_run \
  test_an_old_wake_behind_a_newer_row_files_a_hold \
  test_a_returning_need_files_a_new_task \
  test_an_interrupted_filing_retries_the_same_task \
  test_the_push_is_recorded_before_it_is_sent \
  test_the_check_lock_skips_a_live_run_and_reclaims_a_dead_one
