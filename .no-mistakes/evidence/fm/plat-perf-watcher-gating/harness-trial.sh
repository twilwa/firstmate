#!/usr/bin/env bash
# trial.sh <name> <mutation-fn> : run base+target watchers (no strace), wait 3 cycles, mutate, time the wake
set -u
WT={run-worktree}; H=/tmp/fmlive-h/lab.sh
NAME=$1; MUT=$2
tm() { TMUX_TMPDIR="$1/tmux" tmux -L fm-lab "${@:2}"; }
startw() { # root lab
  tm "$2" new-window -d -t lab -n watcher "env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE FM_HOME=$2 FM_SIGNAL_GRACE=1 FM_WATCH_TRACE=$2/trace.log $1/bin/fm-watch.sh > $2/watch.out 2> $2/watch.err; echo exit=\$? \$(date +%s.%N) >> $2/watch.done; sleep 100000"
}
cycles() { local n; n=$(grep -c " inactive-outcomes$" "$1/trace.log" 2>/dev/null); echo "${n:-0}"; }
mut_append() { printf 'blocked [at=%s]: need a decision on t3\n' "$(date +%s)" >> "$1/state/t3.status"; }
mut_samesize() { local f=$1/state/t3.status; sed 's/started/STARTED/' "$f" > "$f.new"; touch -r "$f" "$f.new"; mv -f "$f.new" "$f"; }
mut_seen_rm() { rm -f "$1/state/.seen-t2_status"; }
mut_turnend() { printf 'x\n' >> "$1/state/t4.turn-ended"; }
mut_static() { TMUX_TMPDIR="$1/tmux" tmux -L fm-lab respawn-window -k -t lab:fm-t1 "sleep 100000"; }
mut_symlink() { local f=$1/state/t5.status; { cat "$f"; printf 'blocked [at=%s]: via symlink\n' "$(date +%s)"; } > "$1/state/t5.real"; ln -sfn "$1/state/t5.real" "$f"; }
LB=$($H mk /tmp/fmlive-base 5); LT=$($H mk $WT 5); sleep 3
startw /tmp/fmlive-base "$LB"; startw "$WT" "$LT"
i=0; until { [ "$(cycles $LB)" -ge 3 ] && [ "$(cycles $LT)" -ge 3 ]; } || [ $i -ge 120 ]; do sleep 1; i=$((i+1)); done
# stagger the mutation into a random point of the poll
sleep $(( RANDOM % 15 ))
T=$(date +%s.%N); "$MUT" "$LB"; "$MUT" "$LT"
i=0; until { [ -s $LB/watch.done ] && [ -s $LT/watch.done ]; } || [ $i -ge 150 ]; do sleep 1; i=$((i+1)); done
for L in $LB $LT; do
  who=$([ $L = $LB ] && echo base || echo target)
  if [ -s $L/watch.done ]; then lat=$(awk -v t=$T '{printf "%.1f", $2-t}' $L/watch.done); else lat=NO-WAKE-90s; fi
  echo "$NAME $who cycles_before=$(cycles $L) latency=${lat}s reason=$(tr '\n' ' ' < $L/watch.out | sed "s#$L#LAB#g" | cut -c1-160)"
done
for L in $LB $LT; do $H stop $L; done
