#!/usr/bin/env bash
# Claude Bash PreToolUse transport. Read JSON on stdin; exit 2 with a fixed
# stderr message to block. Never evaluate the proposed command or echo it.
#
# The classifier decides scope and verdict: in a secret run it refuses deny
# and unknown, and it allows everything else. When it cannot run, refuse only
# with the active marker or when the command text names the wrapper at all.
set +xv
set -u
IFS= read -r -d '' payload || true

policy=${BASH_SOURCE[0]%/*}/fm-secret-command-policy.mjs
if verdict=$(printf '%s' "$payload" | node "$policy" 2>/dev/null); then
  case "$verdict" in
    allow) exit 0 ;;
    deny)
      printf '%s\n' 'fm-secret-run guard: refusing a command that can disclose secrets' >&2
      exit 2
      ;;
    unknown)
      printf '%s\n' 'fm-secret-run guard: cannot evaluate a secret-run command' >&2
      exit 2
      ;;
  esac
fi

command_field='"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)"'
command_text=
[[ $payload =~ $command_field ]] && command_text=${BASH_REMATCH[1]}
if [ "${FM_SECRET_RUN_ACTIVE:-}" != 1 ] && [[ $command_text != *fm-secret-run* ]]; then
  exit 0
fi
printf '%s\n' 'fm-secret-run guard: classifier could not run; make node available to this hook and restore bin/fm-secret-command-policy.mjs' >&2
exit 2
