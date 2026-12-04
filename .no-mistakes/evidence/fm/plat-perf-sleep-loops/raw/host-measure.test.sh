#!/usr/bin/env bash
# Driver: park a real fm-supervision-host.sh in a fixture home, observe a
# steady parked window, then close the arm and time the host's read of it.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"
OUT=$1 SECS=$2
now() { perl -MTime::HiRes=time -e 'printf "%.6f", time'; }
stat_cpu() { awk '{print $14, $15, $16, $17}' "/proc/$1/stat"; }
home=$(make_home measure attended)
start_host "$home"
wait_until 150 watcher_live "$home" || fail "no watcher"
wait_until 200 grep -q '^watcher: started ' "$home/host.out" || fail "arm silent"
host_pid=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
arm_pid=$(awk -F '\t' '$1 == "arm" { print $2; exit }' "$home/state/.supervision-host")
sleep 3
{ echo "host=$host_pid arm=$arm_pid"; echo "start=$(now) cpu=$(stat_cpu "$host_pid")"; } > "$OUT"
sleep "$SECS"
echo "end=$(now) cpu=$(stat_cpu "$host_pid")" >> "$OUT"
kill -TERM "$arm_pid"
gone=$(now); seen=''
for i in $(seq 1 300); do
  if ! awk -F '\t' -v pid="$arm_pid" '$1 == "arm" && $2 == pid { f = 1 } END { exit !f }' "$home/state/.supervision-host" 2>/dev/null; then seen=$(now); break; fi
  sleep 0.02
done
echo "close_latency=$(perl -e 'printf "%.3f", $ARGV[1]-$ARGV[0]' "$gone" "${seen:-0}")" >> "$OUT"
wait_until_deadline 60 host_exited "$home" && echo "host_rc=$(cat "$home/host.rc")" >> "$OUT"
tail -5 "$home/host.out" > "$OUT.hostout"
stop_home_processes "$home"
pass "measured"
