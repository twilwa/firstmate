#!/usr/bin/env bash
set -u
V=$1
umask 077
LAB=$(mktemp -d /tmp/fm-jump.XXXXXX); mkdir -p "$LAB/home/state"
export FM_HOME="$LAB/home" FM_PROCEVENT_CLAIM_ROOT="$LAB/claims" LAVISH_AXI_STATE_DIR="$LAB/lavish-state" XDG_STATE_HOME="$LAB/xdg"
export FM_PROCEVENT_OWNER_LEASE_SECONDS=6 FM_PROCEVENT_OWNER_CHECK_SECONDS=2 FM_PROCEVENT_UPTIME_FILE="$LAB/uptime"
unset NO_MISTAKES_GATE
read -r up _ < /proc/uptime; printf '%s 0.00\n' "$up" > "$LAB/uptime"
"$V/bin/fm-procevent.sh" register lavish src -- /tmp/fm-live-scripts/stub.sh "$LAB/marker" >/dev/null
"$V/bin/fm-procevent.sh" reconcile >/dev/null 2>"$LAB/err"
for _ in $(seq 1 300); do [ -e "$LAB/marker.descendant" ] && break; sleep 0.1; done
runner=$(cat "$FM_HOME/state/procevent/src.runner")
sleep 2
python3 -I /tmp/fm-live-scripts/uptime_writer.py "$LAB/uptime" 100000 & WPID=$!
echo "runner pgid=$runner; guard calibrated against real uptime, then uptime file switched to real uptime +100000s, still advancing (simulated suspend); owner activity every 2s for 20s"
for _ in $(seq 1 10); do "$V/bin/fm-procevent.sh" list >/dev/null 2>&1; sleep 2; done
kill -0 -"$runner" 2>/dev/null && echo "after 20s with jumped uptime and live owner: runner ALIVE (expected)" || echo "runner STOPPED with live owner (FAIL)"
last=$(date +%s.%N); gone=
for _ in $(seq 1 400); do kill -0 -"$runner" 2>/dev/null || { gone=$(date +%s.%N); break; }; sleep 0.1; done
[ -n "$gone" ] && echo "owner activity stopped: runner group stopped $(echo "$gone - $last" | bc | cut -c1-5)s later (bound 13s)" || echo "runner still alive 40s after owner stopped (FAIL)"
kill $WPID; "$V/bin/fm-procevent.sh" retire src >/dev/null 2>&1; pkill -f "$LAB" 2>/dev/null; rm -rf "$LAB"
