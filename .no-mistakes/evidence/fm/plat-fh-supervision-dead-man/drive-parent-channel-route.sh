#!/usr/bin/env bash
# Live: a secondmate with no push directive of its own, an unread blocker behind
# a stalled parent whose config/silence-alert carries the only channel; only the
# secondmate is listed, so the parent's own alert has not run.
set -u
REPO=${REPO:?}; LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); trap 'rm -rf "$LAB"' EXIT
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
mk() { "$REPO/bin/fm-lab-home.sh" create "$LAB/$1" >/dev/null; h=$LAB/$1
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n' > "$h/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$h/data/backlog.md"
  printf 'project=demo\nwindow=fm-demo\nharness=claude\n' > "$h/state/demo.meta"; touch "$h/state/.last-watcher-beat"; }
LOG=$LAB/push.log; printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> %q\n' "$LOG" > $LAB/stub; chmod +x $LAB/stub
mk parent; printf 'command:%s "$1"\n' "$LAB/stub" > $LAB/parent/config/silence-alert
printf '%s\t1\tsignal\tdemo.status\tsignal: demo.status\n' "$(( $(date +%s) - 1500 ))" > $LAB/parent/state/.wake-queue
mk mate; printf 'label=platform-mate\n' > $LAB/mate/config/silence-alert
printf 'mate\n' > $LAB/mate/.fm-secondmate-home
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$LAB/parent" > $LAB/mate/.fm-secondmate-parent
printf 'kind=secondmate\nharness=claude\n' > $LAB/parent/state/mate.meta
printf 'blocked [key=login] [at=%s]: no login\n' "$(( $(date +%s) - 1200 ))" >> $LAB/parent/state/mate.status
echo '$ fm-silence-check.sh --dry-run mate'; "$REPO/bin/fm-silence-check.sh" --dry-run $LAB/mate; echo "exit=$?"
echo '$ fm-silence-check.sh mate (x2)'; "$REPO/bin/fm-silence-check.sh" $LAB/mate; echo "exit=$?"; "$REPO/bin/fm-silence-check.sh" $LAB/mate; echo "exit=$?"
echo "pushes through the parent's channel: $(grep -c . $LOG)"; cat $LOG
echo "push record: $(tr '\n' ' ' < $LAB/mate/state/.silence-alert-parent)"
