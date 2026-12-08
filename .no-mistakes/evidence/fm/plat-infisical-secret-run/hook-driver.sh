#!/usr/bin/env bash
# Run the exact PreToolUse hook command registered in .claude/settings.json with Claude-shaped payloads.
set -u
wt=$1 nodedir=$2
hookcmd=$(PATH=$nodedir:$PATH node -e '
  const s = require(process.argv[1]);
  for (const g of s.hooks.PreToolUse) for (const h of g.hooks)
    if (h.command.includes("fm-secret-pretool-check")) { console.log(JSON.stringify({matcher: g.matcher, command: h.command})); }' "$wt/.claude/settings.json")
echo "registered hook: $hookcmd"
cmd=$(PATH=$nodedir:$PATH node -e 'console.log(JSON.parse(process.argv[1]).command)' "$hookcmd")
payload() { PATH=$nodedir:$PATH node -e 'console.log(JSON.stringify({session_id:"lab",transcript_path:"/tmp/x.jsonl",cwd:process.argv[2],hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:process.argv[1],description:"probe"}}))' "$1" "$wt"; }
probe() { # label active path command
  local label=$1 active=$2 path=$3 c=$4 out err rc
  out=$(payload "$c" | env -i HOME=/tmp/nohome PATH=$path CLAUDE_PROJECT_DIR=$wt ${active:+FM_SECRET_RUN_ACTIVE=$active} bash -c "$cmd" 2>/tmp/hookerr.$$); rc=$?
  err=$(cat /tmp/hookerr.$$)
  local echoed=no; [[ -n $err && $err == *"$c"* ]] && echoed=YES
  printf '%-28s marker=%-3s exit=%s  cmd=%-62q  stderr=%s  cmd-echoed=%s\n' "$label" "${active:-off}" "$rc" "$c" "${err:-(none)}" "$echoed"
}
P="$nodedir:/usr/bin:/bin"
run='/nonexistent/fm-secret-run sm-platform smoke dev / --'
echo; echo "== H1 inside a secret run (FM_SECRET_RUN_ACTIVE=1): never-run list refused, ordinary allowed"
for c in env printenv 'printenv HOME' set 'declare -p' 'export -p' 'cat /proc/self/environ' 'ps e' 'ps -E' 'bash -x -c true' 'set -x' 'infisical export' 'infisical secrets' 'ls -la' 'make test' 'git status' 'set -eu'; do
  probe H1 1 "$P" "$c"; done
echo; echo "== H2 outside a secret run: same commands allowed (ordinary work unaffected)"
for c in env printenv 'cat /proc/self/environ' 'bash -x -c true' 'ls -la' 'git grep -n fm-secret-run -- docs/' 'bash tests/fm-secret-run.test.sh'; do
  probe H2 '' "$P" "$c"; done
echo; echo "== H3 outside a run, command WRAPPING the secret run: printing refused, ordinary consumer allowed"
for c in "$run printenv" "$run env" "$run bash -x -c make" "$run sh -c 'set -x; make'" "$run infisical export" "time $run printenv" "$run make" "$run npm run build"; do
  probe H3 '' "$P" "$c"; done
echo; echo "== H4 classifier cannot run (node not on PATH): refuse inside a run, allow outside"
for a in 1 ''; do for c in printenv 'ls -la' 'make test'; do probe H4 "$a" /usr/bin:/bin "$c"; done; done
probe H4 '' /usr/bin:/bin "$run make"
rm -f /tmp/hookerr.$$
