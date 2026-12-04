#!/usr/bin/env bash
# usage: scen.sh <T> <root> <name> <mode> ; mode: orphan|live|replace|groupwrite|nonprivate
T=$1 R=$2 N=$3 MODE=$4
H=$T/$N; rm -rf "$H"; mkdir -p $H/state; chmod 700 $H/state
export FM_PROCEVENT_CLAIM_ROOT=$T/claims-$N FM_HOME=$H
export FM_PROCEVENT_OWNER_CHECK_SECONDS=2
case $MODE in orphan|live) export FM_PROCEVENT_OWNER_LEASE_SECONDS=3 ;; *) export FM_PROCEVENT_OWNER_LEASE_SECONDS=600 ;; esac
cat > $T/scripts/stub-$N.sh <<EOF
#!/usr/bin/env bash
exec -a stub-$N-child sleep 100000
EOF
chmod +x $T/scripts/stub-$N.sh
pe() { "$R/bin/fm-procevent.sh" "$@"; }
alive() { pgrep -f "^$1" >/dev/null; }
ts() { date +%s.%N | cut -c1-14; }
echo "[$(ts)] root=$R home=$H lease=$FM_PROCEVENT_OWNER_LEASE_SECONDS check=$FM_PROCEVENT_OWNER_CHECK_SECONDS scenario=$MODE"
if [ $MODE = nonprivate ]; then
  chmod 755 $H/state
  pe register lavish src-$N -- $T/scripts/stub-$N.sh; echo "register rc=$?"
  pe reconcile; echo "reconcile rc=$?"
  ls -ld $H/state; exit 0
fi
pe register lavish src-$N -- $T/scripts/stub-$N.sh || exit 1
pe reconcile; echo "reconcile rc=$?"
G="bash $R/bin/fm-procevent.sh _owner-watchdog src-$N "; C="stub-$N-child"
for i in $(seq 1 30); do alive "$G" && alive "$C" && break; sleep 0.2; done
alive "$G" && echo "[$(ts)] guard running" || { echo "guard missing"; exit 1; }
alive "$C" && echo "[$(ts)] source child running" || { echo "child missing"; exit 1; }
t0=$(date +%s)
case $MODE in
  orphan) echo "[$(ts)] owner stops refreshing the lease (no further reconcile)";;
  live) echo "[$(ts)] owner refreshes lease via reconcile every 1s for 20s"
        for i in $(seq 1 20); do pe reconcile >/dev/null 2>&1; sleep 1; done
        alive "$C" && alive "$G" && echo "[$(ts)] after 20s (>6x lease) with live owner: guard and child still running (PASS)" || echo "[$(ts)] child or guard gone with live owner (FAIL)"
        pe retire src-$N; exit 0;;
  replace) mv $H/state $H/state.old; mkdir $H/state; chmod 700 $H/state; cp -a $H/state.old/. $H/state/
           echo "[$(ts)] state root replaced at same path (new inode), lease copied fresh: $(stat -c 'old inode %i' $H/state.old) $(stat -c 'new inode %i' $H/state)";;
  groupwrite) chmod 770 $H/state; echo "[$(ts)] state root made group-writable (mode $(stat -c %a $H/state)); lease still fresh";;
esac
for i in $(seq 1 100); do
  if ! alive "$C"; then echo "[$(ts)] source child stopped $(( $(date +%s) - t0 ))s after trigger"; break; fi
  sleep 0.2
done
alive "$C" && echo "[$(ts)] source child STILL running after 20s"
for i in $(seq 1 25); do alive "$G" || { echo "[$(ts)] guard exited"; break; }; sleep 0.2; done
alive "$G" && echo "[$(ts)] guard STILL running"
