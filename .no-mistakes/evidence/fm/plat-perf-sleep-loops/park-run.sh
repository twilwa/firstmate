#!/usr/bin/env bash
# park-run.sh <W> <base|branch> <secs> <strace|cpu> <arm|host>  (which process gets TERM at the end)
W=$1 V=$2 SECS=$3 MODE=$4 KILL=$5
WT={run-worktree}
BIN=$W/$V/bin; [ "$V" = worktree ] && BIN=$WT/bin
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); rmdir "$LAB"
$WT/bin/fm-lab-home.sh create "$LAB" >/dev/null || exit 1
mkdir -p "$LAB/tmux"; touch "$LAB/config/supervision-host"
OUT=$W/park-$V-$MODE-$KILL; rm -rf $OUT; mkdir -p $OUT
ENVV=(env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX -u TMUX_PANE TMUX_TMPDIR="$LAB/tmux" FM_HOME="$LAB" FM_SUPERVISION_HOST_PRIMARY=claude)
cmd=("${ENVV[@]}" $W/ownerbin/claude -c 'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; "$0" park > "$FM_HOME/host.out" 2>&1; printf "%s\n" "$?" > "$FM_HOME/host.rc"' $BIN/fm-supervision-host.sh)
if [ "$MODE" = strace ]; then strace -f -qq -ttt --seccomp-bpf -e trace=clone,clone3,fork,vfork,execve -o $OUT/strace.txt "${cmd[@]}" & else "${cmd[@]}" & fi
owner=$!
i=0; until grep -q '^watcher: ' "$LAB/host.out" 2>/dev/null || [ $i -ge 300 ]; do sleep 0.1; i=$((i+1)); done
sleep 3
host=$(awk -F '\t' '$1=="host"{print $2;exit}' "$LAB/state/.supervision-host"); arm=$(awk -F '\t' '$1=="arm"{print $2;exit}' "$LAB/state/.supervision-host")
echo "version=$V host=$host arm=$arm first-line: $(head -1 $LAB/host.out)" | tee $OUT/summary.txt
tk=$(getconf CLK_TCK)
st() { awk '{print $15+$17, $14+$16}' /proc/$1/stat; }  # stime+cstime, utime+cutime
t0=$(date +%s.%N); read s0 u0 < <(st $host)
sleep "$SECS"
t1=$(date +%s.%N); read s1 u1 < <(st $host)
echo "window_start=$t0 window_end=$t1" >> $OUT/summary.txt
awk -v s0=$s0 -v s1=$s1 -v u0=$u0 -v u1=$u1 -v t0=$t0 -v t1=$t1 -v tk=$tk 'BEGIN{printf "host-tree kernel processor share=%.4f user=%.4f over %.1fs\n",(s1-s0)/tk/(t1-t0),(u1-u0)/tk/(t1-t0),t1-t0}' | tee -a $OUT/summary.txt
echo "host children now: $(ps -o pid=,args= --ppid $host | tr '\n' ';')" | tee -a $OUT/summary.txt
if [ "$KILL" = arm ]; then
  kill -TERM $arm; k=$(date +%s.%N)
  while kill -0 $arm 2>/dev/null && ! ps -o stat= -p $arm | grep -q Z; do sleep 0.01; done; g=$(date +%s.%N)
  until ! awk -F '\t' -v p=$arm '$1=="arm"&&$2==p{f=1}END{exit !f}' "$LAB/state/.supervision-host" 2>/dev/null; do sleep 0.02; done
  r=$(date +%s.%N); awk -v k=$k -v g=$g -v r=$r 'BEGIN{printf "arm TERM -> arm exited in %.3fs; arm exit -> host read close (dropped arm record) in %.3fs\n", g-k, r-g}' | tee -a $OUT/summary.txt
else
  kill -TERM $host; k=$(date +%s.%N)
fi
until [ -s "$LAB/host.rc" ]; do sleep 0.02; done; r=$(date +%s.%N)
awk -v k=$k -v r=$r 'BEGIN{printf "TERM -> host exited in %.3fs\n", r-k}' | tee -a $OUT/summary.txt
echo "host rc=$(cat $LAB/host.rc)" | tee -a $OUT/summary.txt
echo "--- host.out (owner sees) ---" >> $OUT/summary.txt; cat $LAB/host.out >> $OUT/summary.txt
sleep 1.5
echo "leftover lab processes: $(pgrep -af "$LAB" | grep -v park-run | tr '\n' ';')" | tee -a $OUT/summary.txt
# stop anything left (watcher etc) in this lab only
pkill -TERM -f "$LAB" 2>/dev/null; sleep 0.5
wait $owner 2>/dev/null
if [ "$MODE" = strace ]; then
  python3 -I - "$OUT/strace.txt" "$host" "$arm" "$t0" "$t1" <<'PY' | tee -a $OUT/summary.txt
import sys,re
f,host,arm,t0,t1=sys.argv[1],sys.argv[2],sys.argv[3],float(sys.argv[4]),float(sys.argv[5])
parent={}; ev=[]
for line in open(f):
    m=re.match(r'(\d+)\s+([\d.]+)\s+(clone3?|v?fork|execve)\((.*)= (\d+)',line)
    if not m:
        m2=re.match(r'(\d+)\s+([\d.]+)\s+(clone3?|v?fork|execve)\(',line)
        if m2 and m2.group(3)=='execve' and '= 0' in line: ev.append((m2.group(1),float(m2.group(2)),'execve'))
        continue
    pid,ts,call,_,ret=m.groups()
    if call!='execve': parent[ret]=pid; ev.append((pid,float(ts),'fork'))
    elif ret=='0': ev.append((pid,float(ts),'execve'))
def anc(p):
    s=[]
    while p in parent: p=parent[p]; s.append(p)
    return s
def in_host(p):
    if p==arm or arm in anc(p): return False
    return p==host or host in anc(p)
w=t1-t0
fk=sum(1 for p,t,c in ev if c=='fork' and t0<=t<=t1 and in_host(p))
ex=sum(1 for p,t,c in ev if c=='execve' and t0<=t<=t1 and in_host(p))
print(f"host-own (excluding arm subtree) in window {w:.1f}s: forks={fk} ({fk/w:.2f}/s) execs={ex} ({ex/w:.2f}/s)")
PY
fi
rm -rf "$LAB"
