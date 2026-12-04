#!/usr/bin/env bash
# measure.sh <label> <src-root> <mode: strace|cpu|default> <window-seconds>
set -u
label=$1 V=$2 mode=$3 win=$4
umask 077
LAB=$(mktemp -d /tmp/fm-live.$label.XXXXXX)
mkdir -p "$LAB/home/state"
export FM_HOME="$LAB/home" FM_PROCEVENT_CLAIM_ROOT="$LAB/claims" LAVISH_AXI_STATE_DIR="$LAB/lavish-state" XDG_STATE_HOME="$LAB/xdg"
[ "$mode" = default ] || export FM_PROCEVENT_OWNER_CHECK_SECONDS=2
unset NO_MISTAKES_GATE
"$V/bin/fm-procevent.sh" register lavish src -- /tmp/fm-live-scripts/stub.sh "$LAB/marker" >/dev/null || { echo "register failed"; exit 1; }
if [ "$mode" = strace ]; then
  strace -f -tt -e trace=clone,clone3,fork,vfork,execve -o "$LAB/strace.log" "$V/bin/fm-procevent.sh" reconcile >/dev/null 2>"$LAB/reconcile.err" &
  SPID=$!
else
  "$V/bin/fm-procevent.sh" reconcile >/dev/null 2>"$LAB/reconcile.err"
fi
for _ in $(seq 1 300); do [ -e "$LAB/marker.descendant" ] && break; sleep 0.1; done
[ -e "$LAB/marker.descendant" ] || { echo "runner never started"; cat "$LAB/reconcile.err"; exit 1; }
wd=
for _ in $(seq 1 100); do wd=$(pgrep -f "^bash $V/bin/fm-procevent.sh _owner-watchdog src" | head -1); [ -z "$wd" ] && wd=$(pgrep -f "$V/bin/fm-procevent.sh _owner-watchdog src" | head -1); [ -n "$wd" ] && break; sleep 0.1; done
[ -n "$wd" ] || { echo "no watchdog"; exit 1; }
runner=$(cat "$FM_HOME/state/procevent/src.runner")
sleep 3   # past guard initialization
cpu() { awk '{print $14, $15, $16, $17}' "/proc/$1/stat"; }
t0=$(date +%s.%N); c0=$(cpu "$wd")
if [ "$mode" = default ]; then
  for i in $(seq 1 "$win"); do pgrep -a -P "$wd" sleep; sleep 1; done | sort | uniq -c
else
  sleep "$win"
fi
t1=$(date +%s.%N); c1=$(cpu "$wd")
alive=no; kill -0 -"$runner" 2>/dev/null && alive=yes
echo "label=$label mode=$mode watchdog_pid=$wd runner_pgid=$runner runner_alive_after_window=$alive"
echo "watchdog cmdline: $(tr '\0' ' ' < /proc/$wd/cmdline)"
echo "cpu ticks (utime stime cutime cstime) t0: $c0  t1: $c1  clk_tck=$(getconf CLK_TCK)  window=$(echo "$t1 - $t0" | bc)s"
if [ "$mode" = strace ]; then
  python3 -I - "$LAB/strace.log" "$wd" "$t0" "$t1" <<'PY'
import sys,re,datetime
log,wd,t0,t1=sys.argv[1],sys.argv[2],float(sys.argv[3]),float(sys.argv[4])
def ts(s):
    h,m,rest=s.split(':'); sec=float(rest)
    d=datetime.datetime.now()
    base=datetime.datetime(d.year,d.month,d.day).timestamp()
    return base+int(h)*3600+int(m)*60+sec
children={}; ev=[]
for line in open(log):
    p=line.split(None,2)
    if len(p)<3: continue
    pid,t,rest=p
    m=re.match(r'(clone3?|fork|vfork)\(.*= (\d+)$',rest.strip())
    if m:
        children.setdefault(pid,[]).append(m.group(2)); ev.append((ts(t),pid,'fork',None)); continue
    m=re.match(r'<\.\.\. (clone3?|fork|vfork) resumed>.*= (\d+)$',rest.strip())
    if m:
        children.setdefault(pid,[]).append(m.group(2)); ev.append((ts(t),pid,'fork',None)); continue
    m=re.match(r'execve\("([^"]+)", \[(.*?)\]',rest)
    if m: ev.append((ts(t),pid,'exec',m.group(2)[:90]))
tree={wd}; stack=[wd]
while stack:
    x=stack.pop()
    for c in children.get(x,[]):
        if c not in tree: tree.add(c); stack.append(c)
forks=[e for e in ev if e[1] in tree and e[2]=='fork' and t0<=e[0]<=t1]
execs=[e for e in ev if e[1] in tree and e[2]=='exec' and t0<=e[0]<=t1]
ticks=sum(1 for e in execs if e[3].startswith('"sleep"'))
from collections import Counter
print(f"window_forks={len(forks)} window_execs={len(execs)} guard_ticks(sleep execs)={ticks} forks_per_tick={len(forks)/max(ticks,1):.1f}")
print("execs by program:", dict(Counter(e[3].split(',')[0] for e in execs)))
PY
fi
"$V/bin/fm-procevent.sh" retire src >/dev/null 2>&1; echo "retire exit=$?"
[ "$mode" = strace ] && { sleep 1; kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; }
pkill -f "$LAB/marker" 2>/dev/null
rm -rf "$LAB"
