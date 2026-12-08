#!/usr/bin/env bash
# Claude Bash PreToolUse transport. Read JSON on stdin; exit 2 with a fixed
# stderr message to block. Never evaluate the proposed command or echo it.
set +xv
set -u
IFS= read -r -d '' payload || true

# An independent last-resort scope hint, not a command classifier. Keep this
# available even when Node, the policy file or JSON decoding is broken.
fallback_scope=${payload//\\n/}
fallback_scope=${fallback_scope//\\r/}
fallback_scope=${fallback_scope//\\/}
fallback_scope=${fallback_scope//\"/}
fallback_scope=${fallback_scope//\'/}
case "$fallback_scope" in
  *fm-secret-run*) wrapped=1 ;;
  *) wrapped=0 ;;
esac

policy=${BASH_SOURCE[0]%/*}/fm-secret-command-policy.mjs
verdict=$(printf '%s' "$payload" | node "$policy" 2>/dev/null) || verdict=unknown
case "$verdict" in
  allow) exit 0 ;;
  deny) printf '%s\n' 'fm-secret-run guard: refusing a command that can disclose secrets' >&2 ;;
  unknown-inside) printf '%s\n' 'fm-secret-run guard: cannot evaluate a secret-run command' >&2 ;;
  *)
    if [ "${FM_SECRET_RUN_ACTIVE:-}" != 1 ] && [ "$wrapped" = 0 ]; then
      exit 0
    fi
    printf '%s\n' 'fm-secret-run guard: cannot evaluate a secret-run command' >&2
    ;;
esac
exit 2
