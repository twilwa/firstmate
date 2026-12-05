#!/usr/bin/env bash
# latency.sh <tree> <label> <mutation> <poll> <warm-secs> : fresh lab, start real watcher, wait, mutate, time the wake
set -u
TREE=$1 LABEL=$2 MUT=$3 POLL=$4 WARM=$5
W=$(cat /tmp/fm-gatework.path); S=$W/scripts
LAB=$(mktemp -d /tmp/fm-lab.XXXXXX); rmdir "$LAB"
"$S/lab.sh" "$TREE" "$LAB" || exit 1
sleep 3   # let the fixture settle past the 2 s window
"$S/runwatch.sh" "$TREE" "$LAB" FM_POLL=$POLL FM_SIGNAL_GRACE=1 > "$W/$LABEL.out" 2> "$W/$LABEL.err" &
P=$!
sleep "$WARM"
pre=alive; kill -0 $P 2>/dev/null || pre=EXITED-EARLY
st=$LAB/state
s=$(date +%s.%N)
case "$MUT" in
  append) printf 'blocked [at=%s]: need a decision\n' "$(date +%s)" >> "$st/t3.status" ;;
  replace) cp "$st/t3.status" "$st/t3.new"; touch -r "$st/t3.status" "$st/t3.new"; mv -f "$st/t3.new" "$st/t3.status" ;;
  turnend) printf 'x\n' >> "$st/t3.turn-ended" ;;
  seenrm) rm -f "$st/.seen-t3_status" ;;
  none) ;;
esac
lim=$((POLL * 4 + 30)); r=timeout
while [ "$(echo "$(date +%s.%N) - $s < $lim" | bc)" = 1 ]; do kill -0 $P 2>/dev/null || { r=woke; break; }; sleep 0.1; done
e=$(date +%s.%N)
kill $P 2>/dev/null; wait $P 2>/dev/null
printf '%s tree=%s mutation=%s poll=%s warm=%s pre=%s result=%s latency=%.1fs out=[%s]\n' "$LABEL" "${TREE##*/}" "$MUT" "$POLL" "$WARM" "$pre" "$r" "$(echo "$e - $s" | bc)" "$(tr '\n' ' ' < "$W/$LABEL.out")"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null
rm -rf "$LAB"
