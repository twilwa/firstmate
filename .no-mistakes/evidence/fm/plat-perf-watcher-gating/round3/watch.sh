#!/usr/bin/env bash
# watch.sh <LAB> <bin-dir> <poll> [extra env...]: run the real watcher against the lab
LAB=$1; BIN=$2; POLL=$3; shift 3
exec env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  TMUX_TMPDIR="$LAB/tmux" TMUX="$LAB/tmux/tmux-$(id -u)/fm-lab,1,0" FM_HOME="$LAB" FM_POLL="$POLL" FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 "$@" "$BIN/fm-watch.sh"
