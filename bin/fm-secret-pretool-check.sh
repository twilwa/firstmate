#!/usr/bin/env bash
# Claude Bash PreToolUse transport. Read JSON on stdin; exit 2 with a fixed
# stderr message to block. Never evaluate the proposed command or echo it.
set +xv
set -u
IFS= read -r -d '' payload || true

policy=${BASH_SOURCE[0]%/*}/fm-secret-command-policy.mjs
verdict=$(printf '%s' "$payload" | node "$policy" 2>/dev/null) || verdict=unknown
case "$verdict" in
  allow) exit 0 ;;
  deny) printf '%s\n' 'fm-secret-run guard: refusing a command that can disclose secrets' >&2 ;;
  unknown-inside) printf '%s\n' 'fm-secret-run guard: cannot evaluate a secret-run command' >&2 ;;
  *)
    # An independent last-resort scope hint, not a command classifier: it must
    # work even when Node, the policy file or JSON decoding is broken. Only the
    # command field counts, and only a wrapper word followed by its `--`
    # separator in the same simple command, since the wrapper runs nothing
    # without one.
    command_field='"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)"'
    invocation='(^|[[:space:];&|(){}`!/=])fm-secret-run[[:space:]]([^;&|()`]*[[:space:]])?--([[:space:];&|)]|$)'
    scope=
    if [[ $payload =~ $command_field ]]; then
      scope=${BASH_REMATCH[1]}
      scope=${scope//\\n/;}
      scope=${scope//\\r/ }
      scope=${scope//\\t/ }
      scope=${scope//\\/}
      scope=${scope//\"/}
      scope=${scope//\'/}
    fi
    if [ "${FM_SECRET_RUN_ACTIVE:-}" != 1 ] && ! [[ $scope =~ $invocation ]]; then
      exit 0
    fi
    printf '%s\n' 'fm-secret-run guard: cannot evaluate a secret-run command' >&2
    ;;
esac
exit 2
