#!/usr/bin/env bash
# Live driver: runs the real bin/fm-silence-check.sh and bin/fm-wake-drain.sh
# from the gate worktree against disposable lab homes minted by
# bin/fm-lab-home.sh. The only push channel is a local command: stub that
# appends each alert to a log (no real notifier is invoked).
set -u
REPO=${REPO:?}
CHECK="$REPO/bin/fm-silence-check.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_PROJECTS_OVERRIDE FM_WEDGE_ALARM_EXEC
now() { date +%s; }
hr() { printf '\n==== %s ====\n' "$*"; }

home() {  # <name> <beat-age> [config lines...]; prints path
  local h="$LAB/$1" age=$2 l
  shift 2
  "$REPO/bin/fm-lab-home.sh" create "$h" >/dev/null
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n' > "$h/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$h/data/backlog.md"
  printf 'project=demo\nwindow=fm-demo\nharness=claude\n' > "$h/state/demo.meta"
  : > "$h/config/silence-alert"
  for l in "$@"; do printf '%s\n' "$l" >> "$h/config/silence-alert"; done
  touch -d "@$(( $(now) - age ))" "$h/state/.last-watcher-beat"
  printf '%s\n' "$h"
}
stub() {  # <log>; prints directive
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> %q\n' "$1" > "$1.stub"; chmod +x "$1.stub"
  printf 'command:%s "$1"\n' "$1.stub"
}
failing_stub() { printf '#!/bin/sh\nexit 7\n' > "$1.bad"; chmod +x "$1.bad"; printf 'command:%s "$1"\n' "$1.bad"; }
queue_aged() { printf '%s\t1\tsignal\tdemo.status\tsignal: demo.status\n' "$(( $(now) - $2 ))" > "$1/state/.wake-queue"; }
count() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
run() { echo "\$ fm-silence-check.sh $*"; "$CHECK" "$@"; echo "exit=$?"; }
bind() {  # <mate> <parent>
  printf 'mate\n' > "$1/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$2" > "$1/.fm-secondmate-parent"
  printf 'kind=secondmate\nharness=claude\n' > "$2/state/mate.meta"
}
esc() { printf '%s\n' "${3/@AT@/[at=$(( $(now) - $2 ))]}" >> "$1/state/mate.status"; }
stalled() {  # <name>; sets P M LOG: parent not opted in, 25-min-old queue row
  LOG="$LAB/$1.push.log"
  P=$(home "$1-parent" 5); rm -f "$P/config/silence-alert"; queue_aged "$P" 1500
  M=$(home "$1-mate" 5 'label=platform-mate' "$(stub "$LOG")"); bind "$M" "$P"
}

hr "S1 main home silent 20min: dry run, then push once + one hold, then recovery closes it"
LOG="$LAB/s1.log"; H=$(home s1 1200 'label=lab-main' "$(stub "$LOG")")
"$CHECK" --dry-run "$H"; echo "dry-run exit=$? ; record after dry run: $(ls "$H/state" | grep -c silence-alert)"
run "$H"; run "$H"
echo "pushes=$(count "$LOG")"; cat "$LOG"
echo "--- record:"; cat "$H/state/.silence-alert"
echo "--- backlog:"; cat "$H/data/backlog.md"
touch "$H/state/.last-watcher-beat"; run "$H"
echo "record exists after recovery: $([ -f "$H/state/.silence-alert" ] && echo yes || echo no)"
echo "--- backlog after recovery:"; cat "$H/data/backlog.md"

hr "S2 failing channel is not a delivered push: exit 1, retried when the channel works"
LOG="$LAB/s2.log"; H=$(home s2 1200 "$(failing_stub "$LAB/s2")")
run "$H" 2>&1; echo "record: $(tr '\n' ' ' < "$H/state/.silence-alert")"
stub "$LOG" > "$H/config/silence-alert"; run "$H"; run "$H"
echo "pushes after channel fixed (expect 1): $(count "$LOG")"; echo "record: $(tr '\n' ' ' < "$H/state/.silence-alert")"

hr "S3 #155 shape: secondmate keyless needs-decision unread 20min behind a stalled, non-opted parent"
stalled s3; esc "$P" 1200 'needs-decision @AT@: which format? /srv/private-detail'
before=$(cd "$P/state" && find . -type f -exec cksum {} + | sort)
run "$M"; run "$M"
echo "pushes (expect 1): $(count "$LOG")"; cat "$LOG"
echo "parent state unchanged: $([ "$before" = "$(cd "$P/state" && find . -type f -exec cksum {} + | sort)" ] && echo yes || echo NO)"
echo "parent has config/silence-alert: $([ -f "$P/config/silence-alert" ] && echo yes || echo no)"
echo "secondmate filed hold: $(grep -c 'silence-' "$M/data/backlog.md")"

hr "S4a keyless needs-decision answered by resolved [key=default]: no push"
stalled s4a; esc "$P" 1300 'needs-decision @AT@: which colour?'; esc "$P" 1200 'resolved [key=default] @AT@: answered: blue'
run "$M"; echo "pushes (expect 0): $(count "$LOG")"
hr "S4b keyless needs-decision followed only by done: still pushed"
stalled s4b; esc "$P" 1300 'needs-decision @AT@: which colour?'; esc "$P" 1200 'done @AT@: finished batch 3'
run "$M"; echo "pushes (expect 1): $(count "$LOG")"
hr "S4c deferred [until=2999-01-01] escalation: no push"
stalled s4c; esc "$P" 1300 'needs-decision [key=captain-hold-api-1] [until=2999-01-01] @AT@: captain hold api-1: deferred'
run "$M"; echo "pushes (expect 0): $(count "$LOG")"

hr "S5a unread keyless failed: line under a stalled parent: pushed"
stalled s5a; esc "$P" 1200 'failed @AT@: build broke'
run "$M"; run "$M"; echo "pushes (expect 1): $(count "$LOG")"
hr "S5b failed [key=export] then resolved [key=export] (recorded decision case b says: no push)"
stalled s5b; esc "$P" 1200 'failed [key=export] @AT@: export crashed'; esc "$P" 1100 'resolved [key=export] @AT@: rerun passed'
run "$M"; echo "pushes: $(count "$LOG")"; cat "$LOG" 2>/dev/null
hr "S5c keyless failed after an answered keyless decision: pushed"
stalled s5c; esc "$P" 1500 'needs-decision @AT@: which format?'; esc "$P" 1400 'resolved @AT@: answered: csv'; esc "$P" 1200 'failed @AT@: build broke'
run "$M"; echo "pushes (expect 1): $(count "$LOG")"

hr "S6 healthy parent (no stale queue, fresh beat): unread escalation not pushed"
stalled s6; rm -f "$P/state/.wake-queue"; esc "$P" 1200 'needs-decision [key=format] @AT@: which format?'
run "$M"; echo "pushes (expect 0): $(count "$LOG")"

hr "S7 secondmate with no channel anywhere and an unread escalation: fails loudly"
LOG="$LAB/s7.log"; P=$(home s7-parent 5); rm -f "$P/config/silence-alert"; queue_aged "$P" 1500
M=$(home s7-mate 5); bind "$M" "$P"; esc "$P" 1200 'blocked [key=x] @AT@: no login'
run "$M" 2>&1

hr "S8 secondmate with no channel of its own and an unread escalation uses its parent's channel"
LOG="$LAB/s8.log"; P=$(home s8-parent 5 "$(stub "$LOG")"); queue_aged "$P" 1500
M=$(home s8-mate 5 'label=platform-mate'); bind "$M" "$P"; esc "$P" 1200 'blocked [key=x] @AT@: no login'
run "$M" "$P"; echo "pushes through parent's channel: $(count "$LOG")"; cat "$LOG"
