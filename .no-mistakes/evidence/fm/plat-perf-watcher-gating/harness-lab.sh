#!/usr/bin/env bash
# lab.sh <cmd> ... : disposable fm lab for live watcher validation
set -u
WT={run-worktree}
tm() { TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab "$@"; }
case "$1" in
  mk) # mk <root> <ntasks> -> prints LAB
    ROOT=$2; N=$3
    LAB=$(mktemp -d /tmp/fm-lab.XXXXXX); rmdir "$LAB"
    "$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || exit 1
    mkdir -p "$LAB/tmux"
    tm new-session -d -s lab -n idle "sleep 100000"
    for n in $(seq 1 "$N"); do
      tm new-window -d -t lab -n "fm-t$n" "while :; do date +%s.%N; sleep 2; done"
      printf 'window=lab:fm-t%s\nkind=ship\nbackend=tmux\nharness=claude\nworktree=%s\n' "$n" "$LAB/projects/t$n" > "$LAB/state/t$n.meta"
      mkdir -p "$LAB/projects/t$n"
      printf 'working [at=%s]: started\n' "$(date +%s)" > "$LAB/state/t$n.status"
      : > "$LAB/state/t$n.turn-ended"
      FM_STATE_OVERRIDE="$LAB/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_status_mark_current "$2" "$3"' _ "$ROOT" "$LAB/state" "$LAB/state/t$n.status"
      stat -c '%s:%Y' "$LAB/state/t$n.turn-ended" > "$LAB/state/.seen-t${n}_turn-ended"
    done
    echo "$LAB" ;;
  start) # start <root> <lab> [extra env...] : run watcher in a lab tmux window under strace
    ROOT=$2; LAB=$3; shift 3
    tm new-window -d -t lab -n watcher "env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE FM_HOME=$LAB $* strace -f -tt -qq -e trace=execve,clone,clone3,fork,vfork -o $LAB/strace.log $ROOT/bin/fm-watch.sh > $LAB/watch.out 2> $LAB/watch.err; echo exit=\$? \$(date +%s.%N) >> $LAB/watch.done; sleep 100000" ;;
  stop) LAB=$2; tm kill-server 2>/dev/null; "$WT/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1; rm -rf "$LAB" ;;
esac
