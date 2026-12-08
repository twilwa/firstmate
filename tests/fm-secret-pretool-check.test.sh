#!/usr/bin/env bash
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
hook=$root/bin/fm-secret-pretool-check.sh
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
result=$scratch/result
node_bin=$(type -P node)
cmp_bin=$(type -P cmp)
expected='fm-secret-run guard: refusing a command that can disclose secrets'
unavailable='fm-secret-run guard: cannot evaluate a secret-run command'

# Only serialize command text; none of these commands are actually executed.
check() {
  local want=$1 active=$2 command=$3 reason=${4:-$expected} rc=0
  printf '%s' "$command" | "$node_bin" -e '
    const fs = require("node:fs");
    console.log(JSON.stringify({tool_input:{command:fs.readFileSync(0,"utf8")}}));
  ' | FM_SECRET_RUN_ACTIVE=$active "$BASH" "$hook" > "$result.out" 2> "$result.err" || rc=$?
  if [ "$rc" != "$want" ] || [ -s "$result.out" ]; then
    printf 'unexpected guard verdict (%s, want %s): %s\n' "$rc" "$want" "$command" >&2
    exit 1
  fi
  if [ "$want" = 2 ]; then
    printf '%s\n' "$reason" | "$cmp_bin" - "$result.err"
  else
    [ ! -s "$result.err" ]
  fi
}

run='bin/fm-secret-run sm-platform smoke dev / --'
for command in env 'command printenv' set 'declare -p' 'builtin export -p' \
    'wc -c </proc/self/environ' 'cat /proc/*/environ' 'ps auxe' 'ps -E' \
    'printf x; set -ex' 'bash -x -c true' 'sh -o xtrace -c true' \
    'infisical --domain=example.invalid export' 'infisical secrets get dummy' \
    'if true; then /usr/bin/printenv; fi'; do
  check 0 '' "$command"
  check 2 1 "$command"
  check 2 '' "$run bash -c '$command'"
done
check 2 '' "$run /usr/bin/env"
check 2 '' "$run timeout 3 /usr/bin/printenv"
check 2 '' "bash -c '$run printenv'"
check 2 '' "printf '%s' \"\$($run printenv)\""
check 0 '' "$run printf '%s' 'printenv'"
check 0 '' "printf '%s' 'fm-secret-run' && env"
check 0 1 'set -eu; export DUMMY=one; ps -ef; printf "%s" printenv'
check 0 '' "printf '\""
check 2 1 "printf '\"" "$unavailable"
check 2 '' "$run bash -c '" "$unavailable"

# Copy the hook without its classifier. Verify both sides of the failure
# policy, including a wrapped invocation.
cp -- "$hook" "$scratch/hook"
hook=$scratch/hook
check 0 '' 'printenv'
check 2 1 'true' "$unavailable"
check 2 '' "$run true" "$unavailable"

printf 'ok: secret-run Bash hook\n'
