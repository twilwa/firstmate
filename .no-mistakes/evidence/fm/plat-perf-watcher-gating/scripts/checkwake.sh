#!/usr/bin/env bash
# checkwake.sh <tree> <label> : lab with a due-after-interval check script; time-driven check sweep must wake on time
set -u
TREE=$1 LABEL=$2
W=$(cat /tmp/fm-gatework.path); S=$W/scripts
LAB=$(mktemp -d /tmp/fm-lab.XXXXXX); rmdir "$LAB"
"$S/lab.sh" "$TREE" "$LAB" || exit 1
printf '#!/usr/bin/env bash\necho "lab reminder due"\n' > "$LAB/state/reminder.check.sh"; chmod 700 "$LAB/state/reminder.check.sh"; env -u FM_STATE_OVERRIDE -u FM_ROOT_OVERRIDE FM_HOME="$LAB" "$TREE/bin/fm-check-register.sh" reminder || echo REGISTER-FAILED
date +%s > "$LAB/state/.last-check"   # sweep just ran; next due at +20s
s=$(date +%s.%N)
sleep 3
"$S/runwatch.sh" "$TREE" "$LAB" FM_POLL=5 FM_CHECK_INTERVAL=20 FM_SIGNAL_GRACE=1 > "$W/$LABEL.out" 2> "$W/$LABEL.err" &
P=$!; r=timeout
for i in $(seq 1 600); do kill -0 $P 2>/dev/null || { r=woke; break; }; sleep 0.1; done
e=$(date +%s.%N); kill $P 2>/dev/null; wait $P 2>/dev/null
printf '%s tree=%s check_interval=20 poll=5 result=%s since_last_check=%.1fs out=[%s]\n' "$LABEL" "${TREE##*/}" "$r" "$(echo "$e - $s" | bc)" "$(tr '\n' ' ' < "$W/$LABEL.out")"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"
