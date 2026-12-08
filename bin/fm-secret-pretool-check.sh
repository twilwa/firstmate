#!/usr/bin/env bash
# Claude Bash PreToolUse transport. Read JSON on stdin; exit 2 with a fixed
# stderr message to block. Never evaluate the proposed command or echo it.
#
# Scope is decided here, once, without Node: a command is in a secret run
# only with FM_SECRET_RUN_ACTIVE=1 or when its command field invokes
# fm-secret-run as a command word followed by the wrapper's `--` separator.
# Everything else is allowed untouched. In scope, the classifier decides and
# any failure to evaluate refuses.
set +xv
set -u
IFS= read -r -d '' payload || true

command_field='"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)"'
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

# The command-word recognizer: separators, then any reserved words, prefix
# assignments and prefix commands with their options, then the wrapper.
s='[[:space:]]+'
w='[^[:space:];&|()`<>]+'
opt='-[^[:space:];&|()`<>]*'
dir="($w/)?"
assign='[A-Za-z_][A-Za-z0-9_]*=[^[:space:];&|()`<>]*'
prefix="($assign$s|(!|[{]|then|do|else|elif|if|while|until)$s"
prefix+="|${dir}(exec|command|builtin|nohup|eval|time)($s$opt)*$s"
prefix+="|${dir}env($s(-[uC]|--unset|--chdir)$s$w|$s$opt|$s$assign)*$s"
prefix+="|${dir}sudo($s-[ugCDhprtUT]$s$w|$s$opt)*$s"
prefix+="|${dir}g?timeout($s-[sk]$s$w|$s$opt)*$s$w$s"
prefix+="|${dir}nice($s-n$s$w|$s$opt)*$s"
prefix+="|${dir}stdbuf($s-[ioe]$s$w|$s$opt)*$s"
prefix+="|${dir}xargs($s-[adEILnPs]$s$w|$s$opt)*$s"
prefix+="|${dir}(ba|da|z|k)?sh($s[-+][A-Za-z]*[oO]$s$w|$s[-+]$w)*$s"
prefix+="|${dir}python[0-9.]*($s-[WX]$s$w|$s-[ABEIOPRSVbdhiqsuvx]+)*$s)"
invocation='(^|[;&|(){}`!])[[:space:]]*'"$prefix*${dir}fm-secret-run$s"'([^;&|()`]*[[:space:]])?--([[:space:];&|)]|$)'

if [ "${FM_SECRET_RUN_ACTIVE:-}" != 1 ] && ! [[ $scope =~ $invocation ]]; then
  exit 0
fi

policy=${BASH_SOURCE[0]%/*}/fm-secret-command-policy.mjs
verdict=$(printf '%s' "$payload" | node "$policy" 2>/dev/null) || verdict=unknown
case "$verdict" in
  allow) exit 0 ;;
  deny) printf '%s\n' 'fm-secret-run guard: refusing a command that can disclose secrets' >&2 ;;
  *) printf '%s\n' 'fm-secret-run guard: cannot evaluate a secret-run command' >&2 ;;
esac
exit 2
