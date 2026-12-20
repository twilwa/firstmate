#!/usr/bin/env bash
# run.sh <bindir> <home> args... : run fm-contributions.sh against a disposable home
bin=$1 home=$2; shift 2
PATH="$home/fakebin:$PATH" FORGE="$home/forge" \
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home/root" FM_STATE_OVERRIDE="$home/state" \
  FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
  FM_CONTRIBUTIONS_NOW="${NOWV:-2026-09-16T08:00:00Z}" "$bin/fm-contributions.sh" "$@"
