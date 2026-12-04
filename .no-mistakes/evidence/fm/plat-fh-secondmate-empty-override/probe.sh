#!/usr/bin/env bash
# Runs as the secondmate "agent": records inherited overrides, then tries to
# register and retire a custom check from its own home (issue #106).
out="$PROBE_OUT"
{
  echo "pwd=$(pwd)"
  echo "FM_HOME=${FM_HOME-unset}"
  for n in FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE; do
    if [ -n "${!n+x}" ]; then echo "$n=SET:'${!n}'"; else echo "$n=unset"; fi
  done
  echo "--- child shell (what an agent-started bash sees) ---"
  bash -c 'env | grep -E "^FM_(ROOT|STATE|DATA|PROJECTS|CONFIG)_OVERRIDE=" || echo "(none of the five exported)"'
  echo "--- register + retire a custom check in own home ---"
  printf '#!/bin/sh\nexit 0\n' > "$FM_HOME/state/probe-check.check.sh"; chmod 700 "$FM_HOME/state/probe-check.check.sh"
  bin/fm-check-register.sh probe-check; echo "register exit=$?"
  ls "$FM_HOME/state" | grep probe-check
  bin/fm-check-unregister.sh probe-check; echo "unregister exit=$?"
  ls "$FM_HOME/state" | grep probe-check || echo "(probe-check artifacts gone)"
  echo "--- adversarial: explicitly empty FM_STATE_OVERRIDE ---"
  FM_STATE_OVERRIDE= bin/fm-check-unregister.sh probe-check; echo "empty-override unregister exit=$?"
} > "$out" 2>&1
echo PROBE-DONE >> "$out"
exec sleep 600
