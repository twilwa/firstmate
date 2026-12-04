#!/usr/bin/env bash
# Build a disposable lab FM_HOME with N tasks (long status histories) and a
# private tmux server whose windows match each task's meta. Prints LAB path.
set -eu
WT=$1; N=${2:-24}; LINES_PER=${3:-400}
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
TD=$("$WT/bin/fm-lab-home.sh" tmux-dir "$LAB")
printf '## In flight\n' > "$LAB/data/backlog.md"
for i in $(seq 1 "$N"); do printf -- '- [ ] task-%02d - Task %d (repo: alpha) (kind: ship)\n' "$i" "$i" >> "$LAB/data/backlog.md"; done
printf '\n## Queued\n\n## Done\n' >> "$LAB/data/backlog.md"
env -u TMUX TMUX_TMPDIR="$TD" tmux -f /dev/null new-session -d -s firstmate -n lab -x 200 -y 50
now=$(date +%s)
for i in $(seq 1 "$N"); do
  id=$(printf 'task-%02d' "$i")
  mkdir -p "$LAB/projects/wt-$id"
  printf '%s\n' "window=firstmate:fm-$id" "worktree=$LAB/projects/wt-$id" project=alpha harness=claude kind=ship mode=ship > "$LAB/state/$id.meta"
  env -u TMUX TMUX_TMPDIR="$TD" tmux new-window -d -t firstmate -n "fm-$id" "sleep 3600"
  { for j in $(seq 1 "$LINES_PER"); do
      at=$((now - (LINES_PER - j) * 30))
      case $((j % 50)) in
        10) echo "needs-decision [at=$at] [key=k$j]: choose option $j" ;;
        20) echo "resolved [at=$at] [key=k$((j-10))]: resolved" ;;
        *) echo "working [at=$at]: step $j of the build" ;;
      esac
    done
    echo "working [at=$now]: see https://github.com/example/repo/pull/$i" ; } > "$LAB/state/$id.status"
done
printf '%s\n%s\n' "$LAB" "$TD"
