// Stand-in for the `claude` CLI, used by `pod_forward_e2e.mjs`. Speaks just enough of the stream-json
// protocol for the Agent SDK: no account, no network, no real conversation. Words in a message choose
// what the turn does, and everything the process receives goes to the log file.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { randomUUID } from 'node:crypto';

const args = process.argv.slice(2);
if (args.includes('--version')) {
  console.log('2.1.358 (Claude Code)');
  process.exit(0);
}
const option = (name) => {
  const at = args.findIndex((arg) => arg === name || arg.startsWith(`${name}=`));
  return at === -1 ? null : args[at].includes('=') ? args[at].split('=').slice(1).join('=') : args[at + 1];
};
const sessionId = option('--resume') ?? randomUUID();
const log = (entry) => fs.appendFileSync(process.env.FAKE_CLAUDE_LOG, `${JSON.stringify({ pid: process.pid, sessionId, ...entry })}\n`);
const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);

const markers = path.join(process.env.HOME, '.claude/sessions');
const marker = path.join(markers, `${process.pid}.json`);
let started = false;
function start() {
  if (started) return;
  started = true;
  log({ event: 'start', resumed: option('--resume') !== null });
  fs.mkdirSync(markers, { recursive: true });
  fs.writeFileSync(marker, JSON.stringify({ pid: process.pid, sessionId, status: 'idle', startedAt: Date.now(), updatedAt: Date.now() }));
  send({
    type: 'system', subtype: 'init', session_id: sessionId, uuid: randomUUID(), cwd: process.cwd(), tools: ['Bash'], mcp_servers: [],
    model: 'fake', permissionMode: 'default', slash_commands: [], apiKeySource: 'none', claude_code_version: '2.1.358',
    output_style: 'default', skills: [], plugins: [],
  });
}
process.on('exit', () => fs.rmSync(marker, { force: true }));
process.on('SIGTERM', () => process.exit(0));

const usage = { input_tokens: 1, output_tokens: 1, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
const assistant = (content) =>
  send({
    type: 'assistant', session_id: sessionId, uuid: randomUUID(), parent_tool_use_id: null,
    message: { id: `msg_${randomUUID()}`, type: 'message', role: 'assistant', model: 'fake', content, stop_reason: null, usage },
  });
function finish(ok = true) {
  busy = false;
  send({
    type: 'result', subtype: ok ? 'success' : 'error_during_execution', is_error: !ok, session_id: sessionId, uuid: randomUUID(),
    duration_ms: 1, duration_api_ms: 1, num_turns: 1, total_cost_usd: 0, usage, modelUsage: {}, permission_denials: [],
    ...(ok ? { result: 'Done' } : { errors: [] }),
  });
}

const asks = {
  permission: ['Bash', { command: 'npm test' }, [
    { type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'npm test' }], behavior: 'allow', destination: 'localSettings' },
  ]],
  question: ['AskUserQuestion', { questions: [
    { question: 'Which database?', header: 'DB', multiSelect: false, options: [{ label: 'Postgres', description: 'Known' }, { label: 'SQLite', description: 'Small' }] },
  ] }],
  plan: ['ExitPlanMode', { plan: '1. Do it' }],
};
let busy = false;
let open = null;

function turn(text) {
  busy = true;
  const kind = Object.keys(asks).find((word) => text.includes(word));
  if (kind) {
    const [tool, input, suggestions] = asks[kind];
    const id = `toolu_${randomUUID()}`;
    open = randomUUID();
    assistant([{ type: 'tool_use', id, name: tool, input }]);
    send({
      type: 'control_request', request_id: open,
      request: { subtype: 'can_use_tool', tool_name: tool, input, tool_use_id: id, permission_suggestions: suggestions ?? [] },
    });
  } else if (!text.includes('slow')) {
    assistant([{ type: 'text', text: `You said: ${text}` }]);
    finish();
  }
}

readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const message = JSON.parse(line);
  if (message.type === 'control_request') {
    const { subtype } = message.request;
    const response = subtype === 'initialize'
      ? { commands: [], agents: [], models: [], account: {}, output_style: 'default', available_output_styles: ['default'] }
      : subtype === 'interrupt' ? { still_queued: [] } : {};
    send({ type: 'control_response', response: { subtype: 'success', request_id: message.request_id, response } });
    if (subtype === 'interrupt') {
      log({ event: 'interrupt' });
      if (busy) finish(false);
    }
  } else if (message.type === 'control_response') {
    if (message.response.request_id !== open) return;
    open = null;
    log({ event: 'answer', response: message.response.response });
    assistant([{ type: 'text', text: 'Thanks' }]);
    finish();
  } else if (message.type === 'user') {
    start();
    const { content } = message.message;
    const blocks = typeof content === 'string' ? [{ type: 'text', text: content }] : content;
    const text = blocks.map((block) => block.text ?? '').join('\n');
    log({ event: 'message', text, images: blocks.filter((block) => block.type === 'image').length, priority: message.priority ?? null });
    turn(text);
  }
}).on('close', () => process.exit(0));
