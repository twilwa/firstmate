#!/usr/bin/env bash
# run.sh <snapshot-script> <lab> <out-json> [strace-out]
S=$1 LAB=$2 OUT=$3 ST=${4:-}
mkdir -p "$LAB/tmux"
cmd=(env -u TMUX -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE
  PATH="/tmp/fm-test-scr/fakebin:$PATH" TMUX_TMPDIR="$LAB/tmux" FM_HOME="$LAB"
  FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT=30 FM_SNAPSHOT_REGISTRY_TIMEOUT=30 FM_SNAPSHOT_TERMINAL_TIMEOUT=30 FM_SNAPSHOT_NOW=2026-07-20T12:00:00Z FM_SNAPSHOT_NOW_EPOCH=1784548800 bash "$S" --json)
if [ -n "$ST" ]; then
  /usr/bin/time -f 'wall=%e user=%U sys=%S' -o "$ST.time" strace -f -qq --seccomp-bpf -c -e trace=execve,clone,clone3,fork,vfork -o "$ST.strace" "${cmd[@]}" > "$OUT.raw" 2>"$OUT.err"
else
  /usr/bin/time -f 'wall=%e user=%U sys=%S' -o "$OUT.time" "${cmd[@]}" > "$OUT.raw" 2>"$OUT.err"
fi
rc=$?
echo "rc=$rc"
jq -S . "$OUT.raw" > "$OUT" 2>/dev/null || echo "jq-normalize-failed"
