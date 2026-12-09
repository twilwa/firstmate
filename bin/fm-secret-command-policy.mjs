// Claude Bash PreToolUse policy for accidental disclosure inside a secret run.
// A command is in scope with FM_SECRET_RUN_ACTIVE=1 or when it invokes
// fm-secret-run as a command word. Never execute shell text.
import { readFileSync } from 'node:fs';
import { basename } from 'node:path';
import { commandPosition, Lexer, normalizeLineContinuations, splitProgram } from './fm-arm-command-policy.mjs';

const tracePolicy = JSON.parse(readFileSync(new URL('./fm-secret-trace-policy.json', import.meta.url), 'utf8'));
const { shells, traceOptions, traceShortFlags, shellShortWithOperand, shellLongWithOperand, launchers } = tracePolicy;
const enablingFlags = new RegExp(`[${traceShortFlags}]`);
const reserved = new Set(['if', 'then', 'elif', 'else', 'while', 'until', 'do', '!']);
const externalWrappers = new Set(['env', 'sudo', 'nohup', 'timeout', 'gtimeout']);
const procEnviron = /(?:^|[\s=])\/proc(?:\/[^\s/]*)*\/environ(?:$|\s)/;

function name(word) {
  return word?.literal ? basename(word.value) : '';
}

function isWrapper(word) {
  return basename(word?.value ?? '') === 'fm-secret-run';
}

function prefixArgument(verb) {
  return Object.hasOwn(launchers, verb) ? launchers[verb]
    : /^python[0-9.]*$/.test(verb) ? { shortWithOperand: 'WX', longWithOperand: [] } : null;
}

function optionOperand(value, rule) {
  if (value.startsWith('--')) return rule.longWithOperand.includes(value.slice(2));
  const index = [...value.slice(1)].findIndex((flag) => rule.shortWithOperand.includes(flag));
  return index >= 0 && index + 2 === value.length;
}

function locate(tokens) {
  const position = commandPosition(tokens, launchers);
  const verb = name(position.command);
  const argument = prefixArgument(verb);
  if (!argument) return position;
  const { words, index } = position;
  let next = index + 1;
  while (words[next]?.literal && /^-./.test(words[next].value) && words[next].value !== '--') {
    if (verb.startsWith('python') && /^-[A-Za-z]*[cm]$/.test(words[next].value)) return position;
    next += optionOperand(words[next].value, argument) ? 2 : 1;
  }
  if (words[next]?.value === '--') next += 1;
  if (!words[next]) return position;
  const rest = locate(words.slice(next));
  return { ...rest, wrappers: [...position.wrappers, verb, ...rest.wrappers],
    wrapperPayloads: [...position.wrapperPayloads, ...rest.wrapperPayloads],
    unresolvedWrapperOption: position.unresolvedWrapperOption || rest.unresolvedWrapperOption };
}

const arrayAssignment = /^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=$/;

// Leading option words, with each -o/+o argument; operands end the options.
function leadingOptions(args) {
  const options = [];
  for (let i = 0; i < args.length && args[i].value !== '--' && /^[-+]/.test(args[i].value); i += 1) {
    options.push(args[i]);
    if (/^[-+][A-Za-z]*o$/.test(args[i].value) && args[i + 1]) options.push(args[(i += 1)]);
  }
  return options;
}

function shortFlag(words, flags) {
  return words.some(({ value }) => /^-[A-Za-z]+$/.test(value) && flags.test(value.slice(1)));
}

function scan(source, state, depth, array = false) {
  if (depth > 24) {
    state.unknown = true;
    return;
  }
  const { tokens, error } = new Lexer(normalizeLineContinuations(source)).tokenize();
  state.unknown ||= Boolean(error);
  for (const [i, token] of tokens.entries()) {
    if (token.type === 'group') {
      const previous = tokens[i - 1];
      scan(token.content, state, depth + 1, previous?.type === 'word' && arrayAssignment.test(previous.value));
    }
    if (token.type === 'word') {
      state.deny ||= procEnviron.test(token.value);
      for (const sub of token.subs) scan(sub.content, state, depth + 1);
    }
  }
  if (array) return;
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
  const options = leadingOptions(args);
  if (verb === 'printenv' || verb === 'env') state.deny = true;
  if (verb === 'set' && (args.length === 0 || shortFlag(options, enablingFlags) || hasTraceOption(options))) state.deny = true;
  if (['declare', 'export', 'typeset'].includes(verb)
      && (shortFlag(options, /p/) || args.every(({ value }) => /^[-+]/.test(value)))) state.deny = true;
  if (verb === 'ps' && (shortFlag(args, /E/) || args[0]?.literal && /^[a-zA-Z]*e[a-zA-Z]*$/.test(args[0].value)
      || args.some(({ value, literal }) => literal && value === 'e'))) state.deny = true;
  // Only shopt -s -o enables an option; -u and a bare -o query do not.
  if (verb === 'shopt' && shortFlag(args, /o/) && shortFlag(args, /s/)
      && args.some(({ value }) => traceOptions.includes(value))) state.deny = true;
  if (verb === 'setopt' && args.some(({ value }) => traceOptions.includes(value.toLowerCase().replaceAll('_', '')))) state.deny = true;
  if (verb === 'infisical' && args.some(({ value }) => value === 'export' || value === 'secrets')) state.deny = true;
  if (verb === 'eval' && args.every(({ literal }) => literal)) scan(args.map(({ value }) => value).join(' '), state, depth + 1);
  else if (['eval', 'source', '.'].includes(verb) || ['infisical', 'shopt', 'setopt'].includes(verb)
      && args.some(({ literal }) => !literal)) state.unknown = true;
  if (shells.includes(verb)) inspectShell(args, node, state, depth);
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
    if (shortFlag([args[i]], enablingFlags) || hasTraceOption(args.slice(i, i + 2))) state.deny = true;
    command ||= /^-[A-Za-z]*c[A-Za-z]*$/.test(value);
    if ((/^[-+][A-Za-z]+$/.test(value) && shellShortWithOperand.includes(value.at(-1)))
        || (value.startsWith('--') && shellLongWithOperand.includes(value.slice(2)))) i += 1;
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
