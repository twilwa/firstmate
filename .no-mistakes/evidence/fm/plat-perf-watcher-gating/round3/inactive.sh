#!/usr/bin/env bash
# inactive.sh <mode: due|secondmate|idle> : strace the head watcher ~50s and count inactive-scan execs per poll
MODE=$1; WT={run-worktree}
LAB=$(mktemp -u /tmp/fm-lab.XXXXXX); /tmp/fmlabdrv/setup.sh "$LAB" 2 >/dev/null; S=$LAB/state
sleep 3
now=$(date +%s)
case $MODE in
  due) printf 'x\n' > "$S/.inactive-outcome-reconcile"; touch -d "@$((now-1000))" "$S/.inactive-outcome-reconcile"; echo "[$MODE] scan marker aged 1000s (> default 900s cadence)";;
  secondmate) : > "$LAB/.fm-secondmate-home"; echo "[$MODE] home marked .fm-secondmate-home";;
  idle) echo "[$MODE] main home, scan marker created fresh by the watcher's own startup scan";;
esac
timeout 60 strace -f -tt -qq -e trace=execve -o "$LAB/st" /tmp/fmlabdrv/watch.sh "$LAB" "$WT/bin" 15 > "$LAB/out" 2>&1
echo "[$MODE] watcher stdout: $(head -c 300 $LAB/out)"
echo "[$MODE] poll sleeps at: $(grep -E 'sleep", \["sleep", "15"' $LAB/st | awk '{print $2}' | tr '\n' ' ')"
echo "[$MODE] inactive-reconcile scan execs at: $(grep -E 'execve\("[^"]*fm-inactive-reconcile.sh", \[[^]]*"scan"' $LAB/st | awk '{print $2}' | tr '\n' ' ')"
echo "[$MODE] marker after: $(stat -c '%y' $S/.inactive-outcome-reconcile 2>/dev/null)"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"
