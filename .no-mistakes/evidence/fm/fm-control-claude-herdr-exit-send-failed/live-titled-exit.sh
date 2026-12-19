#!/usr/bin/env bash
# Live: a real Claude Code session on an isolated fm-lab Herdr session, renamed so
# its composer's top rule carries the session title, then /exit sent through
#   MODE=backend: fm_backend_herdr_send_text_submit (bin/backends/herdr.sh)
#   MODE=control: bin/fm-control.sh <id> exit with a lab FM_HOME task record
# CODE_ROOT selects which checkout's bin/ is exercised (base or target).
# The lab helper always comes from the target worktree.
set -u
MODE=${MODE:-backend}
CODE_ROOT=${CODE_ROOT:?}
WT_ROOT=${WT_ROOT:?}
OUT=${OUT:?}
LAB_HELPER=$WT_ROOT/bin/fm-herdr-lab.sh
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
ORIGINAL_PATH=$PATH
SESSION=$("$LAB_HELPER" name titled-exit) || exit 1
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-titled-exit.XXXXXX")
FAKEBIN=$TMP_ROOT/fakebin; mkdir -p "$FAKEBIN"
log() { printf '%s\n' "$*" | tee -a "$OUT/transcript.txt"; }
cleanup() {
  local rc=$?
  trap - EXIT
  PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION" >>"$OUT/transcript.txt" 2>&1 || { log "TEARDOWN FAILED"; rc=1; }
  rm -rf "$TMP_ROOT"
  log "teardown of $SESSION done rc=$rc"
  exit "$rc"
}
trap cleanup EXIT
cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
set -u
args=("\$@")
n=\${#args[@]}
case "\${args[0]:-}" in --version|-V|version) exec env PATH="$ORIGINAL_PATH" herdr "\$@" ;; esac
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = "$SESSION" ] || { echo "wrapper refused foreign session \${args[\$((n-1))]}" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
fi
for ((i=0;i<\${#args[@]};i++)); do
  if [ "\${args[i]}" = --session ]; then
    [ "\${args[i+1]}" = "$SESSION" ] || { echo "wrapper refused foreign session" >&2; exit 97; }
    args=("\${args[@]:0:i}" "\${args[@]:i+2}"); break
  fi
done
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "\${args[@]}"
EOF
chmod +x "$FAKEBIN/herdr"
"$LAB_HELPER" provision "$SESSION" >>"$OUT/transcript.txt" 2>&1 || { log "provision failed"; exit 1; }
log "provisioned lab session $SESSION (mode=$MODE code=$CODE_ROOT)"
lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }

# disposable git project + worktree for Claude's cwd
PROJ=$TMP_ROOT/proj; WT=$TMP_ROOT/wt; mkdir -p "$PROJ"
git -C "$PROJ" init -q; printf '# p\n' > "$PROJ/README.md"; git -C "$PROJ" add README.md
git -C "$PROJ" -c user.name=t -c user.email=t@example.invalid commit -qm init
git -C "$PROJ" worktree add --quiet -b titled "$WT"

WS_JSON=$(lab workspace create --cwd "$WT" --label fm-titledexit --no-focus) || { log "workspace create failed"; exit 1; }
printf '%s\n' "$WS_JSON" > "$OUT/workspace.json"
PANE=$(printf '%s' "$WS_JSON" | jq -er '.result.root_pane.pane_id') || exit 1
WSID=$(printf '%s' "$WS_JSON" | jq -er '.result.workspace.workspace_id // .result.root_pane.workspace_id // empty')
TABID=$(printf '%s' "$WS_JSON" | jq -er '.result.root_pane.tab_id // .result.tab.tab_id // empty')
TARGET="$SESSION:$PANE"
log "claude $(claude --version | head -1); $(herdr --version | head -1); pane=$PANE ws=$WSID tab=$TABID"
lab pane run "$PANE" "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --dangerously-skip-permissions --settings '{\"feedbackDrafts\":\"off\"}'" >/dev/null || exit 1
wait_idle() {
  local i=0 screen st trusted=0
  while [ "$i" -lt 90 ]; do
    screen=$(lab pane read "$PANE" --source visible 2>/dev/null || true)
    case "$screen" in
      *'Yes, I trust this'*)
        if [ $((trusted % 4)) = 0 ]; then
          lab pane send-keys "$PANE" down >/dev/null; sleep 0.5; lab pane send-keys "$PANE" enter >/dev/null
        fi
        trusted=$((trusted+1)) ;;
      *'bypass permissions on'*)
        st=$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
        case "$st" in idle|done) return 0 ;; esac ;;
    esac
    i=$((i+1)); sleep 1
  done
  return 1
}
wait_idle || { log "claude never idle"; lab pane read "$PANE" --source visible > "$OUT/never-idle.txt"; exit 1; }
log "claude idle"
# Name the session: Claude titles its composer's top rule with the name.
lab pane send-text "$PANE" "/rename demo-titled" >/dev/null
sleep 1.5
lab pane send-keys "$PANE" enter >/dev/null
titled=0; i=0
while [ "$i" -lt 30 ]; do
  sleep 1
  screen=$(lab pane read "$PANE" --source visible 2>/dev/null || true)
  if printf '%s\n' "$screen" | grep -Eq '─ demo-titled ─'; then titled=1; break; fi
  i=$((i+1))
done
wait_idle || true
sleep 2
lab pane read "$PANE" --source visible > "$OUT/screen-titled-idle.txt"
lab pane read "$PANE" --source visible --format ansi > "$OUT/screen-titled-idle.ansi" 2>/dev/null || true
[ "$titled" = 1 ] || { log "FAIL: the composer rule never showed the session title"; exit 2; }
log "composer rule titled: $(grep -E '─ demo-titled ─' "$OUT/screen-titled-idle.txt" | head -1 | sed 's/─\{20,\}/──…──/')"

if [ "${PENDING_TEXT:-}" != "" ]; then
  lab pane send-text "$PANE" "$PENDING_TEXT" >/dev/null; sleep 1.5
  lab pane read "$PANE" --source visible > "$OUT/screen-titled-pending.txt"
  log "typed pending prose (no Enter): $PENDING_TEXT"
fi
export PATH="$FAKEBIN:$ORIGINAL_PATH"
export HERDR_SESSION="$SESSION"
# shellcheck source=/dev/null
. "$CODE_ROOT/bin/backends/herdr.sh"
pre=$(fm_backend_herdr_composer_state "$TARGET" 2>"$OUT/pre-state.err")
log "pre-type composer state: $pre"

if [ "$MODE" = backend ]; then
  verdict=$(fm_backend_herdr_send_text_submit "$TARGET" '/exit' 3 0.4 1.2 2>"$OUT/submit.err"); rc=$?
  log "fm_backend_herdr_send_text_submit '/exit' -> rc=$rc verdict='$verdict'"
  log "submit stderr: $(cat "$OUT/submit.err")"
else
  HOME_DIR=$TMP_ROOT/home
  env PATH="$ORIGINAL_PATH" "$WT_ROOT/bin/fm-lab-home.sh" create "$HOME_DIR" >/dev/null || { log "lab home create failed"; exit 1; }
  mkdir -p "$HOME_DIR/data/titledx"
  printf '# Task\n## Captain'"'"'s intent\nlive titled exit\n' > "$HOME_DIR/data/titledx/brief.md"
  {
    echo "window=$SESSION:$PANE"; echo "endpoint_task_id=titledx"; echo "worktree=$WT"; echo "project=$PROJ"
    echo "harness=claude"; echo "kind=ship"; echo "mode=no-mistakes"; echo "yolo=on"; echo "model=default"; echo "effort=default"
    echo "backend=herdr"; echo "herdr_session=$SESSION"; echo "herdr_workspace_id=$WSID"; echo "herdr_tab_id=$TABID"; echo "herdr_pane_id=$PANE"
  } > "$HOME_DIR/state/titledx.meta"
  cp "$HOME_DIR/state/titledx.meta" "$OUT/titledx.meta"
  ctl=$(env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" FM_SPAWN_NO_GUARD=1 FM_CONTROL_EXIT_WAIT=30 \
    "$CODE_ROOT/bin/fm-control.sh" titledx exit 2>&1); rc=$?
  printf '%s\n' "$ctl" > "$OUT/fm-control-exit.txt"
  log "fm-control.sh titledx exit -> rc=$rc"
  log "fm-control output: $ctl"
fi
exited=0; i=0
while [ "$i" -lt 30 ]; do
  if ! lab agent get "$PANE" >/dev/null 2>&1; then exited=1; break; fi
  st=$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
  i=$((i+1)); sleep 1
done
lab pane read "$PANE" --source recent --lines 60 > "$OUT/screen-after.txt" 2>/dev/null || true
log "claude exited after submit: $exited (last agent status: ${st:-gone})"
