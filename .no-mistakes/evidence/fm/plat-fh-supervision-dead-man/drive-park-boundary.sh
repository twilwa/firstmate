#!/usr/bin/env bash
# Live driver: runs the real bin/fm-supervision-host.sh (park), its real arm and
# watcher, and the real bin/fm-wake-drain.sh in a disposable fixture home built
# by the repo's own supervision-host helpers (a fake "claude" harness pid holds
# the session lock; no model is called). Reproduces issue #96 part 2: an arm
# that cannot act on TERM at the park boundary, then the host killed mid-retire
# as an owner's hook timeout would.
set -u
REPO=${REPO:?}
# shellcheck source=/dev/null
. "$REPO/tests/supervision-host-helpers.sh"
hr() { printf '\n==== %s ====\n' "$*"; }

home=$(make_home lab-boundary attended)
FM_SUPERVISION_HOST_PARK_SECONDS=60 FM_TEST_SUPERVISION_HOST_CLOCK="$home/park-clock" start_host "$home"
wait_until 150 watcher_live "$home" || { echo "host never armed"; exit 1; }
arm=$(awk -F '\t' '$1 == "arm" { print $2; exit }' "$home/state/.supervision-host")
host=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
hr "host pid=$host parked on arm pid=$arm; freezing the arm (kill -STOP) and moving the park clock to its bound"
kill -STOP "$arm"
echo 60 > "$home/park-clock"
t0=$SECONDS
wait_until 60 grep -q '^supervision-host: cycle boundary - ' "$home/host.out"; echo "boundary line printed after $((SECONDS - t0))s while the arm is still frozen"
hr "host.out (what the owner reads)"; cat "$home/host.out"
hr "state/.supervision-boundary-pending (written before cleanup)"; cat "$home/state/.supervision-boundary-pending"
hr "last rows of state/.supervision-host.log (the step the host is held in)"; tail -n 4 "$home/state/.supervision-host.log"
echo "host still running (held in retire): $(host_exited "$home" && echo no || echo yes)"
hr "owner hook timeout: kill -KILL the host mid-retire"
kill -KILL "$host"; kill -CONT "$arm" 2>/dev/null || true
wait_until 60 host_exited "$home"; echo "host exited; record still present: $([ -f "$home/state/.supervision-boundary-pending" ] && echo yes || echo no)"
hr "away daemon style drain (FM_WAKE_DRAIN_ROWS_ONLY=1): must leave the close for main"
FM_WAKE_DRAIN_ROWS_ONLY=1 FM_HOME="$home" "$REPO/bin/fm-wake-drain.sh" 2>&1 | grep -c 'BOUNDARY PENDING' | sed 's/^/BOUNDARY PENDING lines: /'
echo "record still present: $([ -f "$home/state/.supervision-boundary-pending" ] && echo yes || echo no)"
hr "main's first drain"; FM_HOME="$home" "$REPO/bin/fm-wake-drain.sh" 2>&1 | grep -E 'BOUNDARY|supervision-host:'
echo "record after first main drain: $([ -f "$home/state/.supervision-boundary-pending" ] && echo present || echo removed)"
hr "main's second drain (must not present it again)"; FM_HOME="$home" "$REPO/bin/fm-wake-drain.sh" 2>&1 | grep -c 'BOUNDARY PENDING' | sed 's/^/BOUNDARY PENDING lines: /'
