#!/usr/bin/env bash
# lab.sh <tree> <labdir> : mint lab home with 5 tmux-backed crew windows, settled status/turn-ended, seen markers primed.
set -u
TREE=$1 LAB=$2
"$TREE/bin/fm-lab-home.sh" create "$LAB" >/dev/null || exit 1
mkdir -p "$LAB/tmux"
export TMUX_TMPDIR="$LAB/tmux"
tmux -L fm-lab -f /dev/null new-session -d -s lab -n fm-t1 -x 120 -y 40 'while :; do date +%s%N; sleep 1; done'
for i in 2 3 4 5; do tmux -L fm-lab new-window -d -t lab -n fm-t$i 'while :; do date +%s%N; sleep 1; done'; done
for i in 1 2 3 4 5; do
  printf 'window=lab:fm-t%s\nkind=ship\nbackend=tmux\nharness=claude\n' $i > "$LAB/state/t$i.meta"
  printf 'working [at=%s]: started task t%s\n' "$(date +%s)" $i > "$LAB/state/t$i.status"
  : > "$LAB/state/t$i.turn-ended"
  FM_STATE_OVERRIDE="$LAB/state" bash -c '. "$1"; fm_wake_status_mark_current "$2" "$3"' _ "$TREE/bin/fm-wake-lib.sh" "$LAB/state" "$LAB/state/t$i.status"
  stat -c '%s:%Y' "$LAB/state/t$i.turn-ended" > "$LAB/state/.seen-t${i}_turn-ended"
done
