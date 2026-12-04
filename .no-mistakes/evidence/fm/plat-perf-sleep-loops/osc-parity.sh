#!/usr/bin/env bash
W=$1
CLEAN=(-u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE -u HC_SESSION -u HC_SOCKET -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u REX_BLOCK -u REX_SESSION -u TERM_PROGRAM -u FM_HOME)
sleep 600 & holder=$!
wp=()
for v in base branch; do
  d=$W/par-$v; rm -rf $d; mkdir -p $d/state $d/config; : > $d/cap
  printf 'g1\n' > $d/state/t1.busy-gen
  printf 'v1 gen=g1 seq=1 state=busy source=fm-spawn event=test ts=%s\n' "$(date +%s)" > $d/state/t1.busy-state
  printf 'working [at=1]: fix implemented\n' > $d/state/t1.status
  env "${CLEAN[@]}" FM_OSC7501_TTY=$d/cap FM_OSC7501_INTERVAL=1 FM_OSC7501_HEARTBEAT=1000 \
    bash $W/$v/bin/fm-osc7501.sh watch --task t1 --kind ship --state $d/state --harness opencode --parent $holder &
  wp+=($!)
done
both() { for v in base branch; do eval "$1" ; done; }
ap() { for v in base branch; do printf "$@" >> $W/par-$v/state/t1.status; done; }
busy() { for v in base branch; do printf 'v1 gen=g1 seq=%s state=%s source=fm-spawn event=test ts=%s\n' "$2" "$1" "$(date +%s)" > $W/par-$v/state/t1.busy-state; done; }
sleep 3; ap 'needs-decision [at=2] [key=a]: ship it?\n'
sleep 3; ap 'needs-decision [at=3] [key=b]: merge\tit now?\n'
sleep 3; ap 'resolved [at=4] [key=b]: y\nresolved [at=4] [key=a]: y\nblocked [at=5] [key=c]: need the staging token\n'
sleep 3; ap 'resolved [at=6] [key=c]: here\nblocked [at=7] [key=d]: disk full on runner\n'
sleep 3; ap 'resolved [at=8] [key=d]: freed\ncaptain-held [at=9]: tracked by plat-held-1\n'
sleep 3; ap 'working [at=10]: back on it\n'
sleep 3; busy idle 2; ap 'done [at=%s]: PR https://example.test/pr/9\n' "$(date +%s)"
sleep 3; ap 'failed [at=%s]: tests broke\n' "$(date +%s)"
sleep 3; for v in base branch; do rm -f $W/par-$v/state/t1.busy-state; done; ap 'working [at=%s]: retry\n' "$(date +%s)"
sleep 3; kill $holder; wait "${wp[@]}"
decode() { tr '\033' '\n' < $1 | grep -o '7501;.*' | sed 's/\\$//' | while IFS= read -r r; do
  out=""; IFS=: read -ra f <<< "${r#7501;}"; for kv in "${f[@]}"; do k=${kv%%=*}; val=${kv#*=}; case $k in title|msg) val=$(printf '%s' "$val" | base64 -d);; esac; out="$out $k=$val"; done; echo "$out"; done; }
for v in base branch; do decode $W/par-$v/cap > $W/par-$v/decoded.txt; echo "== $v"; cat $W/par-$v/decoded.txt; done
cmp -s $W/par-base/cap $W/par-branch/cap && echo "RESULT: byte-identical OSC streams" || { echo "RESULT: streams differ"; diff $W/par-base/decoded.txt $W/par-branch/decoded.txt; }
