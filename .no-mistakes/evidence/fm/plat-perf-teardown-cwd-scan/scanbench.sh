# Per-scan cost of the target's cwd scan (real /proc) vs one real lsof cwd scan.
T=/tmp/fmlive/target/bin/fm-teardown.sh
eval "$(sed -n '/^task_cwd_scan_pids_proc()/,/^}/p;/^task_cwd_scan_pids_lsof()/,/^}/p;/^task_pids_under_roots()/,/^}/p' $T)"
d1=$(mktemp -d); d2=$(mktemp -d)
( cd "$d1" && exec sleep 60 ) & a=$!
( cd "$d2" && exec sleep 60 ) & b=$!
sleep 0.2
echo "nprocs on host: $(ls -d /proc/[0-9]* | wc -l)"
TIMEFORMAT='%R real %U user %S sys'
echo "--- 10 x target /proc pass over both roots (task_pids_under_roots):"
time { for i in $(seq 10); do task_pids_under_roots "$d1" "$d2"; done; }
echo "    found: $(echo $TASK_PIDS) (expected $a $b) scan=$TASK_CWD_SCAN"
echo "--- 10 x one real lsof -a -d cwd -Fpn scan (base did 2 of these per pass for worktree+tasktmp):"
time { for i in $(seq 10); do lsof -a -d cwd -Fpn >/dev/null 2>&1; done; }
FM_PROC_ROOT_OVERRIDE=/nonexistent task_pids_under_roots "$d1" "$d2"; echo "--- lsof fallback found: $(echo $TASK_PIDS) scan=$TASK_CWD_SCAN"
p0=$(awk '/^processes/{print $2}' /proc/stat); task_pids_under_roots "$d1" "$d2"; p1=$(awk '/^processes/{print $2}' /proc/stat)
echo "--- system-wide forks during one /proc pass (includes unrelated host activity): $((p1-p0))"
kill $a $b; rmdir "$d1" "$d2"
