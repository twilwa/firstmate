#!/usr/bin/env bash
# Round 2 live driver: tries to break the d8910ce3 rule "only a later resolved
# line with its key closes a failed: line (keyless = default)". Runs the real
# bin/fm-silence-check.sh (and, for F6, the real bin/fm-wake-drain.sh on the
# parent) against disposable lab homes from bin/fm-lab-home.sh. The only push
# channel is a local command: stub that appends each alert to a log.
set -u
REPO=${REPO:?}; CHECK="$REPO/bin/fm-silence-check.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); trap 'rm -rf "$LAB"' EXIT
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_PROJECTS_OVERRIDE FM_WEDGE_ALARM_EXEC
now() { date +%s; }
home() { local h="$LAB/$1" l; shift
  "$REPO/bin/fm-lab-home.sh" create "$h" >/dev/null
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n' > "$h/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$h/data/backlog.md"
  printf 'project=demo\nwindow=fm-demo\nharness=claude\n' > "$h/state/demo.meta"
  : > "$h/config/silence-alert"; for l in "$@"; do printf '%s\n' "$l" >> "$h/config/silence-alert"; done
  touch "$h/state/.last-watcher-beat"; printf '%s\n' "$h"; }
queue_aged() { printf '%s\t1\tsignal\tdemo.status\tsignal: demo.status\n' "$(( $(now) - 1500 ))" > "$1/state/.wake-queue"; }
count() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
esc() { printf '%s\n' "${3/@AT@/[at=$(( $(now) - $2 ))]}" >> "$1/state/mate.status"; }
stalled() { LOG="$LAB/$1.push.log"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> %q\n' "$LOG" > "$LOG.stub"; chmod +x "$LOG.stub"
  P=$(home "$1-parent"); rm -f "$P/config/silence-alert"; queue_aged "$P"
  M=$(home "$1-mate" 'label=platform-mate' "command:$LOG.stub \"\$1\"")
  printf 'mate\n' > "$M/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$P" > "$M/.fm-secondmate-parent"
  printf 'kind=secondmate\nharness=claude\n' > "$P/state/mate.meta"; }
case_() { printf '\n==== %s (expect %s push) ====\n' "$1" "$2"; EXPECT=$2; }
verdict() { echo "\$ fm-silence-check.sh <mate>"; "$CHECK" "$M"; echo "exit=$?"
  n=$(count "$LOG"); echo "--- parent's status file:"; sed 's/^/  /' "$P/state/mate.status"
  echo "pushes=$n -> $([ "$n" = "$EXPECT" ] && echo PASS || echo FAIL)"; }

case_ "F1 failed [key=export] then resolved [key=other]: wrong key must not close it" 1
stalled f1; esc "$P" 1300 'failed [key=export] @AT@: export crashed'; esc "$P" 1200 'resolved [key=other] @AT@: unrelated'; verdict
case_ "F2 keyless failed then resolved [key=default]: closes it" 0
stalled f2; esc "$P" 1300 'failed @AT@: build broke'; esc "$P" 1200 'resolved [key=default] @AT@: rerun passed'; verdict
case_ "F3 resolved [key=export] written BEFORE failed [key=export]: earlier resolution must not close a later failure" 1
stalled f3; esc "$P" 1300 'resolved [key=export] @AT@: old answer'; esc "$P" 1200 'failed [key=export] @AT@: export crashed'; verdict
case_ "F4 failed [key=a] resolved, failed [key=b] still open" 1
stalled f4; esc "$P" 1400 'failed [key=a] @AT@: a broke'; esc "$P" 1300 'resolved [key=a] @AT@: fixed'; esc "$P" 1200 'failed [key=b] @AT@: b broke'; verdict
case_ "F5 keyless failed followed by done: (done never closes)" 1
stalled f5; esc "$P" 1300 'failed @AT@: build broke'; esc "$P" 1200 'done @AT@: finished batch'; verdict
case_ "F6 failed [key=export] resolved, then the same key fails again later" 1
stalled f6; esc "$P" 1400 'failed [key=export] @AT@: crashed'; esc "$P" 1300 'resolved [key=export] @AT@: fixed'; esc "$P" 1200 'failed [key=export] @AT@: crashed again'; verdict
case_ "F7 unread keyless failed only 5 min old: under the 15 min window" 0
stalled f7; esc "$P" 300 'failed @AT@: build broke'; verdict
case_ "F8 keyless failed the parent has already read (real fm-wake-drain on the parent advances its cursor), parent then stalls again" 0
stalled f8; esc "$P" 1200 'failed @AT@: build broke'
printf '%s\t1\tsignal\tmate.status\tsignal: mate.status\n' "$(now)" > "$P/state/.wake-queue"
echo "\$ FM_HOME=<parent> fm-wake-drain.sh (parent reads its channel)"; FM_HOME="$P" "$REPO/bin/fm-wake-drain.sh" >"$LAB/f8.drain" 2>&1; echo "drain exit=$?; drain mentions build broke: $(grep -c 'build broke' "$LAB/f8.drain")"
echo "parent cursor after drain: $(cat "$P/state/.status-presentation-cursor" 2>/dev/null | tr '\t' ' ')"
queue_aged "$P"; verdict
