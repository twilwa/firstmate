#!/usr/bin/env bash
# mkhome.sh <lab> <ntasks> <history-lines>: populate a marked lab home with tasks
set -eu
LAB=$1 N=$2 H=$3
mkdir -p "$LAB/state" "$LAB/data" "$LAB/projects"
cat > "$LAB/data/backlog.md" <<'B'
## In flight

## Queued

## Done
- [x] old-task - Old Task (repo: alpha) (kind: ship) (merged 2026-07-06)
B
for i in $(seq 1 "$N"); do
  id=$(printf 'mate-%02d' "$i")
  mkdir -p "$LAB/projects/wt-$id"
  kind=ship; [ $((i % 2)) -eq 0 ] && kind=secondmate
  printf '%s\n' "window=firstmate:fm-$id" "worktree=$LAB/projects/wt-$id" "project=alpha" \
    "harness=claude" "kind=$kind" "mode=$kind" > "$LAB/state/$id.meta"
  awk -v n="$H" -v id="$id" 'BEGIN{t=1784500000; for(j=1;j<=n;j++){
      if (j%50==0) printf "needs-decision [at=%d] [key=k%d]: decide thing %d for %s\n", t+j, j, j, id;
      else if (j%50==1 && j>1) printf "working [at=%d] [key=k%d]: resolved k%d\n", t+j, j-1, j-1;
      else printf "working [at=%d]: step %d of %s\n", t+j, j, id }
    printf "needs-decision [at=%d] [key=final]: choose final shape for %s https://github.com/example/repo/pull/%d\n", t+n+1, id, 100+NR }' \
    > "$LAB/state/$id.status"
  if [ $((i % 3)) -eq 0 ]; then mkdir -p "$LAB/data/$id"; printf '# Scout %s\n' "$id" > "$LAB/data/$id/report.md"; fi
done
for i in $(seq 1 40); do mkdir -p "$LAB/data/scout-$i"; printf '# r\n' > "$LAB/data/scout-$i/report.md"; done
