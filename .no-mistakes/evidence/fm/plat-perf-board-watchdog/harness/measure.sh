#!/usr/bin/env bash
# usage: measure.sh <label> <tree> <mode strace|cpu> <check-seconds|default> <window-seconds> <outdir>
set -u
label=$1 tree=$2 mode=$3 check=$4 window=$5 out=$6
lab=$(mktemp -d /tmp/fmlab.XXXXXX); umask 077; mkdir -p "$lab/state" "$lab/xdg"
export FM_HOME="$lab" XDG_STATE_HOME="$lab/xdg" FM_PROCEVENT_CLAIM_ROOT="$lab/claims"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE
if [ "$check" = default ]; then unset FM_PROCEVENT_OWNER_CHECK_SECONDS; else export FM_PROCEVENT_OWNER_CHECK_SECONDS=$check; fi
"$tree/bin/fm-procevent.sh" register lavish m1 -- /tmp/fmmeasure.N3EDUh/stub.sh >/dev/null || { echo "register failed"; exit 1; }
if [ "$mode" = strace ]; then
  strace -f -qq --seccomp-bpf -tt -e trace=clone,clone3,fork,vfork,execve -o "$out/$label.strace" "$tree/bin/fm-procevent.sh" reconcile >/dev/null 2>&1 &
  st=$!
else
  "$tree/bin/fm-procevent.sh" reconcile >/dev/null 2>&1
fi
gp=
for _ in $(seq 1 100); do
  gp=$(pgrep -f "_owner-watchdog m1 .*$lab" | head -1); [ -n "$gp" ] && break; sleep 0.1
done
[ -n "$gp" ] || { echo "no guard"; exit 1; }
echo "guard=$gp" > "$out/$label.meta"
read -r -a f < <(sed 's/.*) //' /proc/$gp/stat); t0=$(date +%s.%N)
# fields after ')' : index 11..14 = utime stime cutime cstime (stat fields 14..17)
u0=${f[11]} s0=${f[12]} cu0=${f[13]} cs0=${f[14]}
sleep "$window"
read -r -a f < <(sed 's/.*) //' /proc/$gp/stat); t1=$(date +%s.%N)
u1=${f[11]} s1=${f[12]} cu1=${f[13]} cs1=${f[14]}
echo "wall=$(echo "$t1 - $t0" | bc) user_ticks=$(( (u1-u0)+(cu1-cu0) )) sys_ticks=$(( (s1-s0)+(cs1-cs0) )) clk_tck=$(getconf CLK_TCK)" >> "$out/$label.meta"
"$tree/bin/fm-procevent.sh" retire m1 >/dev/null 2>&1; echo "retire=$?" >> "$out/$label.meta"
sleep 1
kill -0 "$gp" 2>/dev/null && echo "guard-still-alive" >> "$out/$label.meta"
[ "$mode" = strace ] && { timeout 20 tail --pid=$st -f /dev/null; kill $st 2>/dev/null; }
pkill -f "$lab" 2>/dev/null
rm -rf "$lab"
cat "$out/$label.meta"
