#!/usr/bin/env bash
# usage: guard-behavior.sh <tree> <scenario: lease-expiry|state-replaced|live-owner>
set -u
tree=$1 sc=$2
umask 077
lab=$(mktemp -d /tmp/fmlab.XXXXXX); mkdir -p "$lab/state" "$lab/xdg"
export FM_HOME="$lab" XDG_STATE_HOME="$lab/xdg" FM_PROCEVENT_CLAIM_ROOT="$lab/claims"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE
export FM_PROCEVENT_OWNER_CHECK_SECONDS=2 FM_PROCEVENT_OWNER_LEASE_SECONDS=4
pe() { "$tree/bin/fm-procevent.sh" "$@"; }
pe register lavish g1 -- /tmp/fmmeasure.N3EDUh/stub2.sh "$lab/src.pid" >/dev/null || { echo register failed; exit 1; }
pe reconcile >/dev/null 2>&1
for _ in $(seq 1 100); do [ -s "$lab/src.pid" ] && break; sleep 0.1; done
src=$(cat "$lab/src.pid"); gp=$(pgrep -f "_owner-watchdog g1 .*$lab" | head -1)
t0=$(date +%s.%N)
echo "scenario=$sc lease=4s check=2s source_pid=$src guard_pid=$gp"
case $sc in
  lease-expiry) : ;;  # nothing refreshes the lease
  state-replaced) mv "$lab/state" "$lab/state.replaced"; mkdir "$lab/state"; echo "state root replaced at +0s" ;;
  live-owner) ( for _ in $(seq 1 20); do pe reconcile >/dev/null 2>&1; sleep 1; done ) & refresher=$! ;;
esac
deadline=25
while :; do
  el=$(echo "$(date +%s.%N) - $t0" | bc)
  if ! kill -0 "$src" 2>/dev/null; then printf 'source stopped after %.1fs\n' "$el"; break; fi
  if [ "$(echo "$el > $deadline" | bc)" = 1 ]; then printf 'source still running after %.1fs\n' "$el"; break; fi
  sleep 0.2
done
[ "$sc" = live-owner ] && { kill -0 "$gp" 2>/dev/null && echo "guard still running (live owner kept)"; kill $refresher 2>/dev/null; wait $refresher 2>/dev/null; [ -d "$lab/state.replaced" ] || pe retire g1 >/dev/null 2>&1; }
sleep 1
for _ in $(seq 1 40); do kill -0 "$gp" 2>/dev/null || break; sleep 0.5; done
kill -0 "$gp" 2>/dev/null && echo "guard alive at teardown" || echo "guard exited"
pkill -f "$lab" 2>/dev/null; kill "$src" 2>/dev/null
rm -rf "$lab"
