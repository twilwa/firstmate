#!/usr/bin/env bash
# lease.sh <label> <src-root> [uptime-file]
set -u
label=$1 V=$2
umask 077
LAB=$(mktemp -d /tmp/fm-lease.$label.XXXXXX)
mkdir -p "$LAB/home/state"
export FM_HOME="$LAB/home" FM_PROCEVENT_CLAIM_ROOT="$LAB/claims" LAVISH_AXI_STATE_DIR="$LAB/lavish-state" XDG_STATE_HOME="$LAB/xdg"
export FM_PROCEVENT_OWNER_LEASE_SECONDS=6 FM_PROCEVENT_OWNER_CHECK_SECONDS=2
[ -n "${3-}" ] && export FM_PROCEVENT_UPTIME_FILE=$3
unset NO_MISTAKES_GATE
"$V/bin/fm-procevent.sh" register lavish src -- /tmp/fm-live-scripts/stub.sh "$LAB/marker" >/dev/null
"$V/bin/fm-procevent.sh" reconcile >/dev/null 2>"$LAB/err"
for _ in $(seq 1 300); do [ -e "$LAB/marker.descendant" ] && break; sleep 0.1; done
runner=$(cat "$FM_HOME/state/procevent/src.runner")
echo "[$label] runner pgid=$runner started; owner activity (fm-procevent.sh list) every 2s for 30s, lease=6s check=2s${3:+ uptime_file=$3}"
for _ in $(seq 1 15); do "$V/bin/fm-procevent.sh" list >/dev/null 2>&1; sleep 2; done
"$V/bin/fm-procevent.sh" list > "$LAB/list.out" 2>&1
last=$(date +%s.%N)
if kill -0 -"$runner" 2>/dev/null; then echo "[$label] after 30s of owner activity: runner ALIVE (expected alive)"; else echo "[$label] after 30s of owner activity: runner STOPPED (unexpected)"; fi
sed 's/^/  list: /' "$LAB/list.out" | head -3
echo "[$label] owner activity stopped; waiting for the guard to stop the runner"
gone=
for _ in $(seq 1 400); do kill -0 -"$runner" 2>/dev/null || { gone=$(date +%s.%N); break; }; sleep 0.1; done
if [ -n "$gone" ]; then echo "[$label] runner group stopped $(echo "$gone - $last" | bc | cut -c1-5)s after last owner activity (bound: lease 6+1 + check 2 + stop<=4 = 13s)"; else echo "[$label] runner still running 40s after last activity (FAIL)"; fi
pgrep -f "$LAB" >/dev/null && echo "[$label] leftover processes: $(pgrep -af "$LAB" | head -3)" || echo "[$label] no leftover processes under the lab"
"$V/bin/fm-procevent.sh" retire src >/dev/null 2>&1
pkill -f "$LAB" 2>/dev/null; rm -rf "$LAB"
