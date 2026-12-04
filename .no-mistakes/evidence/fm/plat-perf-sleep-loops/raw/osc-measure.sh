#!/usr/bin/env bash
# osc-measure.sh <tree> <outdir> <secs> <mode:strace|time>
set -u
tree=$1 out=$2 secs=$3 mode=$4
rm -rf "$out"; mkdir -p "$out/state" "$out/config"
printf 'g1\n' >"$out/state/t1.busy-gen"
printf 'v1 gen=g1 seq=1 state=busy source=fm-spawn event=test ts=%s\n' "$(date +%s)" >"$out/state/t1.busy-state"
printf 'working [at=%s]: fix implemented\n' "$(date +%s)" >"$out/state/t1.status"
: >"$out/cap"
sleep 600 & holder=$!
CLEAN=(-u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE -u HC_SESSION -u HC_SOCKET -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u REX_BLOCK -u REX_SESSION -u TERM_PROGRAM -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE)
cmd=(env "${CLEAN[@]}" FM_HOME="$out" FM_OSC7501_TTY="$out/cap" bash "$tree/bin/fm-osc7501.sh" watch --task t1 --kind ship --state "$out/state" --harness devin --parent "$holder")
if [ "$mode" = strace ]; then
  strace -f -qq -e trace=clone,clone3,fork,vfork -o "$out/strace" "${cmd[@]}" &
else
  /usr/bin/time -f '%e elapsed %S sys %U user' -o "$out/time" "${cmd[@]}" &
fi
w=$!
sleep "$secs"
# the watcher exits on its own once the parent dies (osc_final)
kill "$holder"; wait "$holder" 2>/dev/null
wait "$w"
if [ "$mode" = strace ]; then
  n=$(grep -cE 'clone|fork' "$out/strace")
  echo "forks=$n secs=$secs per_sec=$(awk -v n=$n -v s=$secs 'BEGIN{printf "%.2f", n/s}')"
else
  cat "$out/time"
fi
