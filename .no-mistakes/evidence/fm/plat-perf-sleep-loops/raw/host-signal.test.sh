#!/usr/bin/env bash
set -u
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"
OUT=$1
now() { perl -MTime::HiRes=time -e 'printf "%.6f", time'; }
home=$(make_home sig attended)
FM_SUPERVISION_HOST_POLL=5 start_host "$home"
wait_until 150 watcher_live "$home" || fail "no watcher"
wait_until 200 grep -q '^watcher: started ' "$home/host.out" || fail "arm silent"
host_pid=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
arm_pid=$(awk -F '\t' '$1 == "arm" { print $2; exit }' "$home/state/.supervision-host")
sleep 7
t0=$(now); kill -TERM "$host_pid"
while kill -0 "$host_pid" 2>/dev/null; do sleep 0.02; done
t1=$(now)
{ echo "poll=5 host_exit_after_TERM=$(perl -e 'printf "%.3f", $ARGV[1]-$ARGV[0]' "$t0" "$t1")s"
  wait_until 50 host_exited "$home" && echo "host_rc=$(cat "$home/host.rc")"
  echo "host_record_present=$([ -f "$home/state/.supervision-host" ] && echo yes || echo no)"
  echo "arm_alive=$(kill -0 "$arm_pid" 2>/dev/null && echo yes || echo no)"
  echo "--- host.out tail"; tail -3 "$home/host.out"; } > "$OUT"
stop_home_processes "$home"
pass "signal measured"
