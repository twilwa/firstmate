#!/usr/bin/env bash
# sm.sh <main|secondmate>: fresh scan marker pre-created; count inactive scan execs per poll
MODE=$1; WT={run-worktree}
LAB=$(mktemp -u /tmp/fm-lab.XXXXXX); /tmp/fmlabdrv/setup.sh "$LAB" 2 >/dev/null; S=$LAB/state; sleep 3
printf 'x\n' > "$S/.inactive-outcome-reconcile"; chmod 600 "$S/.inactive-outcome-reconcile"
[ "$MODE" = secondmate ] && : > "$LAB/.fm-secondmate-home"
echo "[$MODE] fresh scan marker pre-created $(stat -c %y $S/.inactive-outcome-reconcile); secondmate marker: $([ -e $LAB/.fm-secondmate-home ] && echo yes || echo no)"
timeout 55 strace -f -tt -qq -e trace=execve -o "$LAB/st" /tmp/fmlabdrv/watch.sh "$LAB" "$WT/bin" 15 > "$LAB/out" 2>&1
echo "[$MODE] watcher stdout: $(head -c 200 $LAB/out)"
echo "[$MODE] poll sleeps at: $(grep -E 'sleep", \["sleep", "15"' $LAB/st | awk '{print $2}' | tr '\n' ' ')"
echo "[$MODE] inactive scan execs at: $(grep -E 'execve\("[^"]*fm-inactive-reconcile.sh", \[[^]]*"scan"' $LAB/st | awk '{print $2}' | tr '\n' ' ')"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"
