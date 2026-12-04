#!/usr/bin/env bash
# osc-measure.sh <W> <secs> <mode strace|time> : run base and branch watchers side by side
W=$1 SECS=$2 MODE=$3
CLEAN=(-u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE -u HC_SESSION -u HC_SOCKET -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u REX_BLOCK -u REX_SESSION -u TERM_PROGRAM -u FM_HOME)
pids=()
for v in base branch; do
  d=$W/osc-$MODE-$v; rm -rf $d; mkdir -p $d/state $d/config; : > $d/cap
  printf 'g1\n' > $d/state/t1.busy-gen
  printf 'v1 gen=g1 seq=1 state=busy source=fm-spawn event=test ts=%s\n' "$(date +%s)" > $d/state/t1.busy-state
  printf 'working [at=%s]: fix implemented\n' "$(date +%s)" > $d/state/t1.status
  sleep "$SECS" & holder=$!
  if [ "$MODE" = strace ]; then
    env "${CLEAN[@]}" FM_OSC7501_TTY=$d/cap strace -f -qq -c -e trace=clone,clone3,fork,vfork,execve -o $d/strace.txt \
      bash $W/$v/bin/fm-osc7501.sh watch --task t1 --kind ship --state $d/state --harness opencode --parent $holder &
  else
    env "${CLEAN[@]}" FM_OSC7501_TTY=$d/cap /usr/bin/time -f "elapsed=%e user=%U sys=%S" -o $d/time.txt \
      bash $W/$v/bin/fm-osc7501.sh watch --task t1 --kind ship --state $d/state --harness opencode --parent $holder &
  fi
  pids+=($!)
done
wait "${pids[@]}"
for v in base branch; do d=$W/osc-$MODE-$v; echo "== $v"; [ "$MODE" = strace ] && grep -E 'clone|fork|execve|total' $d/strace.txt || cat $d/time.txt; echo "records: $(grep -o 'state=[a-z]*' $d/cap | sort | uniq -c | tr '\n' ' ')"; done
