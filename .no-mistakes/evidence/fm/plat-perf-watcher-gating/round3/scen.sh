#!/usr/bin/env bash
# scen.sh <name> : one live wake scenario in its own lab; prints a transcript
NAME=$1; WT={run-worktree}
LAB=$(mktemp -u /tmp/fm-lab.XXXXXX); /tmp/fmlabdrv/setup.sh "$LAB" 3 >/dev/null
S=$LAB/state; EXTRA=()
[ "$NAME" = heartbeat ] && { : > "$S/.afk"; EXTRA=(FM_HEARTBEAT=40); }
sleep 3
beat() { stat -c %Y "$S/.last-watcher-beat" 2>/dev/null || echo 0; }
t0=$(date +%s); echo "[$NAME] lab=$LAB start watcher (FM_POLL=15, FM_SIGNAL_GRACE=default 30) at $t0"
[ "$NAME" = heartbeat ] && touch -d "@$((t0-10))" "$S/.last-heartbeat"
/tmp/fmlabdrv/watch.sh "$LAB" "${BIN:-$WT/bin}" 15 "${EXTRA[@]}" > "$LAB/watch.out" 2> "$LAB/watch.err" &
P=$!
# wait for 2 completed polls (beacon refreshed at least twice)
n=0; last=0; while [ $n -lt 3 ] && kill -0 $P 2>/dev/null; do b=$(beat); [ "$b" != "$last" ] && { n=$((n+1)); last=$b; echo "[$NAME] beacon mtime=$b"; }; sleep 0.5; done
kill -0 $P 2>/dev/null || echo "[$NAME] watcher exited before mutation"
while [ $(date +%s) -lt $((t0+${MUT_AT:-0})) ] && kill -0 $P 2>/dev/null; do sleep 0.2; done; echo "[$NAME] polls started so far (sleep execs not traced); mutating at +$(( $(date +%s)-t0 ))s"
tm=$(date +%s.%N)
case "$NAME" in
  append) printf 'blocked [at=%s]: need a decision\n' "$(date +%s)" >> "$S/t1.status"; echo "[$NAME] appended blocked line to t1.status" ;;
  replace) cp "$S/t2.status" "$S/t2.status.new"; sed -i 's/started/STARTED/' "$S/t2.status.new"; touch -r "$S/t2.status" "$S/t2.status.new"; mv -f "$S/t2.status.new" "$S/t2.status"; echo "[$NAME] same-size content replacement of t2.status with original mtime kept" ;;
  marker) m="$S/.seen-t3_status"; sz=$(stat -c %s "$m"); head -c "$sz" /dev/zero | tr '\0' 'Z' > "$m.x"; touch -r "$m" "$m.x"; cat "$m.x" > "$m"; touch -r "$m.x" "$m"; rm -f "$m.x"; echo "[$NAME] overwrote seen marker .seen-t3_status in place with same-size garbage, mtime restored" ;;
  turnend) printf 'x\n' >> "$S/t1.turn-ended"; echo "[$NAME] wrote to t1.turn-ended" ;;
  heartbeat) echo "[$NAME] no mutation; .afk present, FM_HEARTBEAT=40, .last-heartbeat set 10s before start => due ~$((t0+30))" ;;
  quiet) echo "[$NAME] no mutation; expect no wake for 45s" ;;
esac
wait_s=${WAIT:-80}; [ "$NAME" = heartbeat ] && wait_s=90
i=0; while kill -0 $P 2>/dev/null && [ $i -lt $((wait_s*10)) ]; do sleep 0.1; i=$((i+1)); done
te=$(date +%s.%N)
if kill -0 $P 2>/dev/null; then echo "[$NAME] still running after ${wait_s}s (no wake)"; kill $P; wait $P 2>/dev/null; else wait $P; echo "[$NAME] watcher exit=$? after $(echo "$te - $tm" | bc) s from mutation ($(echo "$te - $t0" | bc) s from start)"; fi
echo "[$NAME] stdout: $(cat $LAB/watch.out)"; echo "[$NAME] stderr tail: $(tail -3 $LAB/watch.err)"
grep -h . "$S"/.wake-queue* 2>/dev/null | tail -3 | sed "s/^/[$NAME] queue: /"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"
