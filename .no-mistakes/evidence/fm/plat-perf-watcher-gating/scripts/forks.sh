#!/usr/bin/env bash
# forks.sh <tree> <label> <secs> : lab fixture, real watcher under strace -f, count process creations, execs, and poll cycles
set -u
TREE=$1 LABEL=$2 SECS=$3
W=$(cat /tmp/fm-gatework.path); S=$W/scripts
LAB=$(mktemp -d /tmp/fm-lab.XXXXXX); rmdir "$LAB"
"$S/lab.sh" "$TREE" "$LAB" || exit 1
sleep 3
"$S/runwatch.sh" "$TREE" "$LAB" FM_POLL=5 strace -f -qq -e trace=clone,clone3,fork,vfork,execve -o "$W/$LABEL.strace" > "$W/$LABEL.out" 2> "$W/$LABEL.err" &
P=$!
sleep "$SECS"
alive=yes; kill -0 $P 2>/dev/null || alive=no
kill $P 2>/dev/null; wait $P 2>/dev/null
pkill -f "$TREE/bin/fm-watch.sh" 2>/dev/null
f=$W/$LABEL.strace
creates=$(grep -cE ' (clone|clone3|fork|vfork)\(' "$f")
polls=$(grep -cE 'execve\("[^"]*/sleep", \["sleep", "5"\]' "$f")
execs=$(grep -c ' execve(' "$f")
inact=$(grep -cE 'execve\("[^"]*fm-inactive-reconcile.sh"' "$f")
ps_=$(grep -cE 'execve\("[^"]*/ps",' "$f")
printf '%s tree=%s secs=%s alive_until_end=%s poll_sleeps=%s process_creations=%s per_poll=%s execs=%s inactive_scan_execs=%s ps_execs=%s wake_out=[%s]\n' "$LABEL" "${TREE##*/}" "$SECS" "$alive" "$polls" "$creates" "$( [ "$polls" -gt 0 ] && echo $((creates / polls)) || echo n/a)" "$execs" "$inact" "$ps_" "$(tr '\n' ' ' < "$W/$LABEL.out")"
grep -oE 'execve\("[^"]*"' "$f" | sed 's/.*\///; s/"$//' | sort | uniq -c | sort -rn | head -15 > "$W/$LABEL.exec-top.txt"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null
rm -rf "$LAB"
