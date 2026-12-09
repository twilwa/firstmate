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
# Every other payload field names the wrapper and must not count as scope.
check() {
  local want=$1 active=$2 command=$3 reason=${4:-$expected} description=${5:-} rc=0
  # shellcheck disable=SC2016 # literal JS; the template expands in node.
  printf '%s' "$command" | DUMMY_DESCRIPTION=$description "$node_bin" -e '
    const fs = require("node:fs");
    const dir = "/dummy/bin/fm-secret-run";
    console.log(JSON.stringify({session_id: "dummy", transcript_path: `${dir}/transcript.jsonl`, cwd: dir,
      tool_name: "Bash", tool_input: {description: process.env.DUMMY_DESCRIPTION, command: fs.readFileSync(0, "utf8")}}));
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
# shellcheck disable=SC2016 # literal command text; never expanded here.
expanded_run='"$root/bin/fm-secret-run" sm-platform smoke dev / --'
for command in env 'command printenv' set 'declare -p' 'builtin export -p' \
    'wc -c </proc/self/environ' 'cat /proc/*/environ' 'ps auxe' 'ps -E' \
    'printf x; set -ex' 'bash -x -c true' 'sh -o xtrace -c true' \
    'infisical --domain=example.invalid export' 'infisical secrets get dummy' \
    'if true; then /usr/bin/printenv; fi' export declare 'declare -x' typeset \
    'bash -euo xtrace -c true' 'bash -o pipefail -c "set -x"' 'bash -euo pipefail -c "set -eo xtrace"' \
    'bash -c -x true' 'bash -c -o xtrace true' 'bash -co pipefail "set -x"' \
    'time env' 'time -p printenv' 'nice printenv' 'shopt -so xtrace' 'shopt -s -o xtrace' \
    'setopt XTRACE' 'zsh -c "setopt no_unset x_trace"'; do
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
check 2 '' "python3 -I $run printenv"
check 2 '' "$expanded_run printenv"
check 0 '' "$expanded_run true"
check 2 '' "eval '$run printenv'"
for prefix in time 'time -p' nice 'nice -n 5' 'stdbuf -oL' 'xargs -0' 'xargs -n 1' 'env -u DEBUG' \
    'FOO=1 command' 'sudo -u dummy' 'timeout -s TERM 3'; do
  check 2 '' "$prefix $run printenv"
done
check 0 '' "env -u DEBUG $run make"
check 0 '' "nice $run make"
check 0 1 'env DUMMY=one make'
check 2 1 'env -i'
check 0 1 'set -eu; export DUMMY=one; ps -ef; printf "%s" printenv'
# Operands are never listing triggers: assignments, appends, subscripts,
# compound arrays, positional parameters and attached ps option values.
# shellcheck disable=SC2016 # literal command fixtures for the guard.
for command in 'export PATH=/x:$PATH; make' 'export FOO=$(cat x)' 'declare -r X="$Y"' 'set -- "$@"' \
    'ps -p "$pid" -o rss=' 'export PATH="$HOME/bin:$PATH"; make' 'set -- -x "$@"' \
    'ps --pid="$pid" -o rss=' 'ps -p$$ -o rss=' 'set --' 'set --; make'; do
  check 0 1 "$command"
  check 0 '' "$run sh -c '$command'"
done
# shellcheck disable=SC2016 # literal command fixtures for the guard.
for command in 'export PATH+=":$HOME/x"' 'declare m[j]="$v"' 'declare -a arr=("$a" "$b")' 'arr=("$a"); make'; do
  check 0 1 "$command"
  check 0 '' "$run bash -c '$command'"
done
# Turning tracing off is not a listing or trace form.
for command in 'shopt -u -o xtrace' 'shopt -uo xtrace' 'shopt -o xtrace' 'set +o xtrace' 'set +x'; do
  check 0 1 "$command"
  check 0 '' "$run bash -c '$command; make'"
done
# shellcheck disable=SC2016 # literal command fixture for the guard.
check 2 1 'arr=($(printenv))'
check 0 '' "printf '\""
check 2 1 "printf '\"" "$unavailable"
check 2 '' "$run \"\$CONSUMER\"" "$unavailable"

# Consume the same literal argv cases as the Python wrapper suite.
fixtures=$("$node_bin" -e '
  const fs = require("node:fs");
  for (const {deny, argv} of JSON.parse(fs.readFileSync(process.argv[1], "utf8"))) {
    const quote = (word) => "\x27" + word.replaceAll("\x27", "\x27\"\x27\"\x27") + "\x27";
    console.log([deny ? 2 : 0, argv.map(quote).join(" ")].join("\t"));
  }
' "$root/tests/fixtures/fm-secret-trace-cases.json")
while IFS=$'\t' read -r want consumer; do
  check "$want" '' "$run $consumer"
done <<< "$fixtures"

# Line continuations join words before the command word is found.
for active in '' 1; do
  check 2 "$active" $'bin/fm-secret-run sm-platform smoke dev / \\\n-- printenv'
  check 2 "$active" $'bin/fm-secret-run sm-platform smoke dev / -- \\\nprintenv'
done

# Mentions of the wrapper outside a run are ordinary commands.
mentions() {
  check 0 '' 'bash tests/fm-secret-run.test.sh'
  # shellcheck disable=SC2016 # literal command fixture for the guard.
  check 0 '' 'for f in bin/fm-secret-run; do bash -n "$f"; done'
  check 0 '' 'git grep -n fm-secret-run -- docs/'
  check 0 '' 'grep -rn fm-secret-run -- bin tests'
  check 0 '' 'git log --oneline -S fm-secret-run -- bin'
  check 0 '' 'bin/fm-secret-run --help'
  check 0 '' 'printf "%s\n" printenv | xargs -0 grep fm-secret-run -- docs'
  check 0 '' $'bash tests/fm-secret-run.test.sh && git commit -F - <<\'EOF\'\nAdd wrapper\n\n`fm-secret-run sm-platform smoke dev / -- make`\nEOF'
  # shellcheck disable=SC2016 # literal command fixture for the guard.
  check 0 '' '"$EDITOR" f; git commit -m "(fm-secret-run a b c d -- x)"'
  check 0 '' "bash -c \"\$X\"; printf '%s\n' '$run env'"
}
mentions
check 0 '' 'ls' "$expected" "list $run env files"

# Copy the hook without its classifier: refuse only with the active marker or
# when the command text names the wrapper.
cp -- "$hook" "$scratch/hook"
hook=$scratch/hook
broken='fm-secret-run guard: classifier could not run; make node available to this hook and restore bin/fm-secret-command-policy.mjs'
check 0 '' 'printenv'
check 0 '' 'bash tests/fm-secret-pretool-check.test.sh'
check 0 '' 'ls' "$expected" "list $run env files"
check 2 1 'true' "$broken"
check 2 '' "$run true" "$broken"
check 2 '' "python3 $run env" "$broken"
check 2 '' 'git grep -n fm-secret-run -- docs/' "$broken"

printf 'ok: secret-run Bash hook\n'
