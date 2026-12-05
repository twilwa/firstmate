#!/usr/bin/env bash
# runwatch.sh <tree> <labdir> [extra env...] : run the real watcher against the lab (tmux on private socket via TMUX shim env)
set -u
TREE=$1 LAB=$2; shift 2
exec env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  TMUX_TMPDIR="$LAB/tmux" TMUX="$LAB/tmux/tmux-$(id -u)/fm-lab,0,0" FM_HOME="$LAB" "$@" "$TREE/bin/fm-watch.sh"
