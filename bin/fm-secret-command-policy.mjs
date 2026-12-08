// Claude Bash PreToolUse policy for accidental disclosure inside a secret run.
// A command is in scope with FM_SECRET_RUN_ACTIVE=1 or when it invokes
// fm-secret-run as a command word. Never execute shell text.
import { readFileSync } from 'node:fs';
import { basename } from 'node:path';
import { commandPosition, Lexer, normalizeLineContinuations, splitProgram } from './fm-arm-command-policy.mjs';

const shells = new Set(['bash', 'sh', 'dash', 'zsh', 'ksh']);
const reserved = new Set(['if', 'then', 'elif', 'else', 'while', 'until', 'do', '!']);
const externalWrappers = new Set(['env', 'sudo', 'nohup', 'timeout', 'gtimeout']);
const traceOptions = ['xtrace', 'verbose'];
const procEnviron = /(?:^|[\s=])\/proc(?:\/[^\s/]*)*\/environ(?:$|\s)/;

function name(word) {
  return word?.literal ? basename(word.value) : '';
}

function isWrapper(word) {
  return basename(word?.value ?? '') === 'fm-secret-run';
}

const prefixOptions = { nice: /^-n$/, stdbuf: /^-[ioe]$/, xargs: /^-[adEILnPs]$/, time: /^-[fo]$/ };

function prefixArgument(verb) {
  return Object.hasOwn(prefixOptions, verb) ? prefixOptions[verb] : /^python[0-9.]*$/.test(verb) ? /^-[WX]$/ : null;
}

function locate(tokens) {
  const position = commandPosition(tokens);
  const verb = name(position.command);
  const argument = prefixArgument(verb);
  if (!argument) return position;
  const { words, index } = position;
  let next = index + 1;
  while (words[next]?.literal && /^-./.test(words[next].value) && words[next].value !== '--') {
    if (verb.startsWith('python') && /^-[A-Za-z]*[cm]$/.test(words[next].value)) return position;
    next += argument.test(words[next].value) ? 2 : 1;
  }
  if (words[next]?.value === '--') next += 1;
  if (!words[next]) return position;
  const rest = locate(words.slice(next));
  return { ...rest, wrappers: [...position.wrappers, verb, ...rest.wrappers],
    wrapperPayloads: [...position.wrapperPayloads, ...rest.wrapperPayloads],
    unresolvedWrapperOption: position.unresolvedWrapperOption || rest.unresolvedWrapperOption };
}

const assignment = /^[A-Za-z_][A-Za-z0-9_]*=/;
const psValueOption = /^(?:-[pouUgGtCqOs]|--(?:pid|ppid|format|sort|user|group|tty|sid|cols|columns|rows|width|lines|Group|User|quick-pid))$/;

// The words that can select what a listing builtin or ps prints.
function selectors(verb, args) {
  if (verb === 'set') {
    const end = args.findIndex(({ value, literal }) => literal && value === '--');
    return end < 0 ? args : args.slice(0, end);
  }
  if (verb === 'ps') return args.filter((word, i) => !(i > 0 && args[i - 1].literal && psValueOption.test(args[i - 1].value)));
  if (['declare', 'export', 'typeset'].includes(verb)) return args.filter(({ value }) => !assignment.test(value));
  return args;
}

function shortFlag(words, flags) {
  return words.some(({ value }) => /^-[A-Za-z]+$/.test(value) && flags.test(value.slice(1)));
}

function scan(source, state, depth) {
  if (depth > 24) {
    state.unknown = true;
    return;
  }
  const { tokens, error } = new Lexer(normalizeLineContinuations(source)).tokenize();
  state.unknown ||= Boolean(error);
  for (const token of tokens) {
    if (token.type === 'group') scan(token.content, state, depth + 1);
    if (token.type === 'word') {
      state.deny ||= procEnviron.test(token.value);
      for (const sub of token.subs) scan(sub.content, state, depth + 1);
    }
  }
  for (let node of splitProgram(tokens).nodes) {
    while (node[0]?.type === 'word' && !node[0].quoted && reserved.has(node[0].value)) node = node.slice(1);
    inspect(locate(node), node, state, depth);
  }
}

function inspect(position, node, state, depth) {
  const { command, index, words, wrappers, wrapperPayloads, unresolvedWrapperOption } = position;
  state.deny ||= wrappers.includes('env') && !command;
  state.unknown ||= Boolean(unresolvedWrapperOption || command && !command.literal && !isWrapper(command));
  for (const payload of wrapperPayloads) scan(payload, state, depth + 1);
  const args = words.slice(index + 1);
  const verb = name(command);
  if (verb === 'builtin' && args.length > 0) {
    const next = index + (args[0].value === '--' ? 2 : 1);
    if (depth >= 24) state.unknown = true;
    else inspect({ command: words[next], index: next, words, wrappers: [], wrapperPayloads: [] }, node, state, depth + 1);
    return;
  }
  if (isWrapper(command)) {
    const split = args.findIndex(({ value, literal }) => literal && value === '--');
    if (split < 0 ? args.every(({ literal }) => literal) : !args[split + 1]) return;
    state.inside = true;
    if (split < 0 || depth > 24) {
      state.unknown = true;
      return;
    }
    // execvpe consumes argv directly: the child's arguments are not shell
    // assignments, redirects or separators. Shell -c is handled below.
    const child = args.slice(split + 1);
    const childPosition = externalWrappers.has(name(child[0])) || prefixArgument(name(child[0])) ? locate(child)
      : { command: child[0], index: 0, words: child, wrappers: [], wrapperPayloads: [] };
    inspect(childPosition, node, state, depth + 1);
    return;
  }
  const selected = selectors(verb, args);
  if (verb === 'printenv' || verb === 'env') state.deny = true;
  if (verb === 'set' && (args.length === 0 || args[0].value === '--' && args.length === 1
      || shortFlag(selected, /[xv]/) || hasTraceOption(selected))) state.deny = true;
  if (['declare', 'export', 'typeset'].includes(verb)
      && (shortFlag(selected, /p/) || args.every(({ value }) => /^[-+]/.test(value)))) state.deny = true;
  if (verb === 'ps' && (shortFlag(selected, /E/) || /^[a-zA-Z]*e[a-zA-Z]*$/.test(args[0]?.value ?? '')
      || selected.some(({ value }) => value === 'e'))) state.deny = true;
  if (verb === 'shopt' && args.some(({ value }) => /^-[A-Za-z]*o/.test(value))
      && args.some(({ value }) => traceOptions.includes(value))) state.deny = true;
  if (verb === 'setopt' && args.some(({ value }) => traceOptions.includes(value.toLowerCase().replaceAll('_', '')))) state.deny = true;
  if (verb === 'infisical' && args.some(({ value }) => value === 'export' || value === 'secrets')) state.deny = true;
  if (verb === 'eval' && args.every(({ literal }) => literal)) scan(args.map(({ value }) => value).join(' '), state, depth + 1);
  else if (['eval', 'source', '.'].includes(verb) || ['ps', 'infisical', 'set', 'declare', 'export', 'typeset', 'shopt', 'setopt'].includes(verb)
      && selected.some(({ literal }) => !literal)) state.unknown = true;
  if (shells.has(verb)) inspectShell(args, node, state, depth);
}

function hasTraceOption(args) {
  return args.some(({ value }, i) => value === '--xtrace' || /^-[A-Za-z]*o$/.test(value) && traceOptions.includes(args[i + 1]?.value));
}

function inspectShell(args, node, state, depth) {
  let command = false;
  let i = 0;
  for (; i < args.length; i += 1) {
    const { value, literal } = args[i];
    if (!literal) break;
    if (value === '--') {
      i += 1;
      break;
    }
    if (!/^[-+]/.test(value)) break;
    if (shortFlag([args[i]], /[xv]/) || hasTraceOption(args.slice(i, i + 2))) state.deny = true;
    command ||= /^-[A-Za-z]*c[A-Za-z]*$/.test(value);
    if (/^[-+][A-Za-z]*[oO]$/.test(value)) i += 1;
  }
  if (command) {
    const body = args[i];
    if (!body?.literal || body.unquotedExpansion) state.unknown = true;
    else scan(body.value, state, depth + 1);
    return;
  }
  // A shell reading a script or stdin is opaque unless a literal here-doc
  // body is in the payload. Other commands never read scripts for this hook.
  const doc = node.findLast((token) => token.type === 'redir' && token.fd === 0 && typeof token.heredoc === 'string');
  if (doc && args.length === 0) scan(doc.heredoc, state, depth + 1);
  else state.unknown = true;
}

const payload = JSON.parse(readFileSync(0, 'utf8'));
const source = payload?.tool_input?.command;
if (typeof source !== 'string' || !source) process.exit(1);
const state = { inside: process.env.FM_SECRET_RUN_ACTIVE === '1', deny: false, unknown: false };
scan(source, state, 0);
console.log(!state.inside ? 'allow' : state.deny ? 'deny' : state.unknown ? 'unknown' : 'allow');
