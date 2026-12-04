#!/usr/bin/env bash
# setup.sh <LAB> <ntasks> : lab home with tmux windows + metas + settled, reported status files
set -eu
WT={run-worktree}
LAB=$1; N=$2
"$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/tmux" "$LAB/state/terminal-outcomes"
export TMUX_TMPDIR="$LAB/tmux"; unset TMUX
tmux -L fm-lab new-session -d -s lab -n boot 'sleep 100000'
for i in $(seq 1 "$N"); do
  tmux -L fm-lab new-window -d -t lab -n "fm-t$i" "bash -c 'while :; do date +%s.%N; sleep 1; done'"
  cat > "$LAB/state/t$i.meta" <<M
window=lab:fm-t$i
kind=ship
backend=tmux
harness=claude
M
  printf 'working [at=%s]: started\n' "$(date +%s)" > "$LAB/state/t$i.status"
  : > "$LAB/state/t$i.turn-ended"
done
for i in $(seq 1 "$N"); do
  FM_STATE_OVERRIDE="$LAB/state" bash -c '. "$1"; fm_wake_status_mark_current "$2" "$3"' _ "$WT/bin/fm-wake-lib.sh" "$LAB/state" "$LAB/state/t$i.status"
  stat -c '%s:%Y' "$LAB/state/t$i.turn-ended" > "$LAB/state/.seen-t${i}_turn-ended"
done
echo "$LAB ready"
