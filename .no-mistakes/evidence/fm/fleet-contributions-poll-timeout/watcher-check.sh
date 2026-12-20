#!/usr/bin/env bash
# check.sh <label> <home>: run the armed contributions check exactly as fm-watch.sh does (timeout $FM_CHECK_TIMEOUT bash <check>)
label=$1 H=$2
: > "$H/forge/calls.log"
load=$(cut -d' ' -f1 /proc/loadavg)
s=$(date +%s%N)
PATH="$H/fakebin:$PATH" FORGE="$H/forge" FM_ROOT_OVERRIDE="$H/root" timeout 30 bash "$H/state/contributions.check.sh" > "$H/check.out" 2>&1
rc=$?
e=$(date +%s%N)
obs=$(grep -c '^api repos/o/r/pulls/[0-9]*$' "$H/forge/calls.log")
fin=$(grep '^api repos/o/r/pulls/[0-9]*$' "$H/forge/calls.log" | grep -vc 'pulls/10[0-9][0-9]$')
printf '%s: load1=%s rc=%s%s elapsed=%d.%01ds core-PR-reads=%s final-PR-reads=%s output-lines=%s\n' "$label" "$load" "$rc" "$([ $rc = 124 ] && echo ' (TIMED OUT)')" $(( (e-s)/1000000000 )) $(( (e-s)/100000000 % 10 )) "$obs" "$fin" "$(wc -l < "$H/check.out")"
