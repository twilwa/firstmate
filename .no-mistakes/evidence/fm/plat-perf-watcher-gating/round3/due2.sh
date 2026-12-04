#!/usr/bin/env bash
WT={run-worktree}
LAB=$(mktemp -u /tmp/fm-lab.XXXXXX); /tmp/fmlabdrv/setup.sh "$LAB" 2 >/dev/null; S=$LAB/state; sleep 3
timeout 85 strace -f -tt -qq -e trace=execve -o "$LAB/st" /tmp/fmlabdrv/watch.sh "$LAB" "$WT/bin" 15 > "$LAB/out" 2>&1 &
sleep 40
echo "[due-midrun] $(date +%T.%N) aging scan marker to 1000s old (cadence 900s); marker was $(stat -c %y $S/.inactive-outcome-reconcile)"
touch -d "@$(( $(date +%s) - 1000 ))" "$S/.inactive-outcome-reconcile"
wait
echo "[due-midrun] watcher stdout: $(head -c 300 $LAB/out)"
echo "[due-midrun] poll sleeps at: $(grep -E 'sleep", \["sleep", "15"' $LAB/st | awk '{print $2}' | tr '\n' ' ')"
echo "[due-midrun] inactive-reconcile execs:"; grep -E 'execve\("[^"]*fm-inactive-reconcile.sh"' $LAB/st | sed -E 's/^[0-9]+ +//; s/execve\("[^"]*\/(fm-inactive-reconcile.sh)", (\[[^]]*\]).*/\1 \2/'
echo "[due-midrun] marker after: $(stat -c '%y' $S/.inactive-outcome-reconcile)"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"
