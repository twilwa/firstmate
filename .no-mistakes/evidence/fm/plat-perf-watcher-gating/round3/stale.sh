#!/usr/bin/env bash
# stale.sh <label> <bin>: one task pane goes quiet; the per-window path must surface a stale wake
TAG=$1; BIN=$2
LAB=$(mktemp -u /tmp/fm-lab.XXXXXX); /tmp/fmlabdrv/setup.sh "$LAB" 2 >/dev/null; S=$LAB/state
export TMUX_TMPDIR="$LAB/tmux"
tmux -L fm-lab respawn-pane -k -t lab:fm-t2 "printf 'task t2: waiting for input\n> '; sleep 100000"
sleep 3; t0=$(date +%s)
timeout 120 /tmp/fmlabdrv/watch.sh "$LAB" "$BIN" 15 > "$LAB/out" 2> "$LAB/err"; rc=$?
echo "[$TAG] exit=$rc after $(( $(date +%s)-t0 ))s; stdout: $(cat $LAB/out)"
grep -h . "$S"/.wake-queue* 2>/dev/null | tail -2 | sed "s/^/[$TAG] queue: /"
tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"
