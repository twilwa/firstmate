# Usage: bash live-driver.sh <tree-root> <label> <evidence-dir>
# Sources the tree's own teardown test helpers (without running tests), then
# drives a REAL teardown with real leaked processes, real /proc, real lsof
# (wrapped only to count invocations).
TREE=$1; LABEL=$2; EV=$3
sed -E '/^test_[a-z0-9_]+( [^(]*)?$/d' "$TREE/tests/fm-teardown.test.sh" > "$TREE/tests/zz-live-helpers.sh"
. "$TREE/tests/zz-live-helpers.sh"
case_dir=$(make_case "live-$LABEL")
write_meta "$case_dir" no-mistakes ship
printf '%s\n' "tasktmp=$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
mkdir -p "$case_dir/tasktmp/sub" "$case_dir/tasktmp/locked" "$case_dir/wt-sibling" "$case_dir/wt/deep/dir"
land_shippable_commit "$case_dir"
# counting wrapper around the real lsof
cat > "$case_dir/fakebin/lsof" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$case_dir/lsof.log'
exec '$REAL_LSOF_FOR_TEST' "\$@"
SH
chmod +x "$case_dir/fakebin/lsof"
spawn() { ( cd "$1" && exec sleep 300 ) >/dev/null 2>&1 & SP=$!; disown; }
spawn "$case_dir/wt"; p_wt=$SP
spawn "$case_dir/wt/deep/dir"; p_deep=$SP
spawn "$case_dir/tasktmp/sub"; p_tmp=$SP
spawn "$case_dir/tasktmp/locked"; p_locked=$SP
# TERM-ignoring process forces the KILL path (more scans)
( cd "$case_dir/wt" && exec bash -c 'trap "" TERM; while :; do sleep 0.2; done' ) >/dev/null 2>&1 & p_stubborn=$!; disown
spawn "$case_dir/wt-sibling"; p_sib=$SP
sleep 0.4
chmod 000 "$case_dir/tasktmp/locked"
echo "[$LABEL] pids: wt=$p_wt deep=$p_deep tasktmp=$p_tmp locked(mode000)=$p_locked stubborn(TERM-ignoring)=$p_stubborn sibling=$p_sib"
for p in $p_wt $p_deep $p_tmp $p_locked $p_stubborn $p_sib; do printf '  %s cwd=%s\n' $p "$(readlink /proc/$p/cwd)"; done
rc=0; [ "${LSOF_MODE:-0}" = 1 ] && export FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" && echo "[$LABEL] FM_PROC_ROOT_OVERRIDE=$FM_PROC_ROOT_OVERRIDE (forces lsof fallback)"
if [ "${STRACE:-0}" = 1 ]; then
  strace -f -qq --seccomp-bpf -e trace=execve,clone,clone3,fork,vfork -o "$case_dir/strace.log" \
    bash -c 'FM_ROOT_OVERRIDE="$0" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" PATH="$1/fakebin:$PATH" "$0/bin/fm-teardown.sh" task-x1' \
    "$ROOT" "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
else
  /usr/bin/time -f 'teardown_wall=%e user=%U sys=%S' -o "$case_dir/time.txt" \
    env FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-teardown.sh" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
fi
[ -d "$case_dir/tasktmp/locked" ] && chmod 755 "$case_dir/tasktmp/locked"
echo "[$LABEL] teardown exit=$rc"
echo "[$LABEL] stderr:"; sed 's/^/  | /' "$case_dir/stderr"
for n in wt deep tmp locked stubborn sib; do v=p_$n; p=${!v}
  if kill -0 $p 2>/dev/null; then echo "  $n pid $p: ALIVE"; else echo "  $n pid $p: gone"; fi
done
kill -KILL $p_sib $p_wt $p_deep $p_tmp $p_locked $p_stubborn 2>/dev/null
echo "  worktree dir exists after teardown: $([ -d "$case_dir/wt" ] && echo yes || echo no)"
echo "  tasktmp dir exists after teardown: $([ -d "$case_dir/tasktmp" ] && echo yes || echo no)"
echo "[$LABEL] lsof invocations total: $( [ -f "$case_dir/lsof.log" ] && wc -l < "$case_dir/lsof.log" || echo 0)"
echo "[$LABEL] lsof cwd scans (-d cwd): $( [ -f "$case_dir/lsof.log" ] && grep -c -- '-d cwd' "$case_dir/lsof.log" || echo 0)"
[ -f "$case_dir/time.txt" ] && echo "[$LABEL] $(cat "$case_dir/time.txt")"
if [ -f "$case_dir/strace.log" ]; then
  echo "[$LABEL] processes created (clone/fork/vfork) during teardown: $(grep -cE ' (clone|clone3|fork|vfork)\(' "$case_dir/strace.log")"
  echo "[$LABEL] execve count: $(grep -c ' execve(' "$case_dir/strace.log")"
fi
rm -f "$TREE/tests/zz-live-helpers.sh"
