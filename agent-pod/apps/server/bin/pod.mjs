#!/usr/bin/env node
// The `pod` command: start the daemon, print pairing links, show status,
// rotate the pairing token. Plain Node on purpose, so it runs before
// anything is compiled.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);

// Mirror DEFAULT_PORT and PRODUCT_NAME in @pod/protocol, which is TypeScript and cannot be imported here.
const DEFAULT_PORT = 7717;
const PRODUCT_NAME = 'Agentwhistle';
const REQUEST_TIMEOUT_MS = 5000;

const HELP = `${PRODUCT_NAME}: a local cockpit for parallel Claude Code sessions.

Usage: pod <command> [options]

Commands:
  start           Run the ${PRODUCT_NAME} daemon in the foreground
  pair            Print the pairing links, with a QR code for your phone
  status          Show whether ${PRODUCT_NAME} is running and what it sees
  rotate          Replace the pairing token (every device has to pair again)
  help            Show this help

Options:
  --yes, -y       rotate: do not ask for confirmation
  --no-qr         pair: print the links without the QR code
  --version, -v   Print the ${PRODUCT_NAME} version

Environment:
  POD_HOME        Data folder (default: ~/.agent-pod)
  POD_PORT        Port of the daemon (default: ${DEFAULT_PORT})
`;

const KNOWN_FLAGS = new Set(['--yes', '-y', '--no-qr', '--version', '-v', '--help', '-h']);

class CliError extends Error {}

function out(line = '') {
  process.stdout.write(`${line}\n`);
}

function dataDir() {
  return path.resolve(process.env.POD_HOME ?? path.join(os.homedir(), '.agent-pod'));
}

function readPort() {
  const raw = process.env.POD_PORT;
  const port = raw === undefined || raw === '' ? DEFAULT_PORT : Number(raw);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new CliError(`Invalid POD_PORT: ${raw}`);
  }
  return port;
}

function readVersion() {
  try {
    return JSON.parse(fs.readFileSync(path.join(here, '../package.json'), 'utf8')).version ?? '0.0.0';
  } catch {
    return '0.0.0';
  }
}

/** The pairing token the daemon stores in its data folder, or null when there is none yet. */
function readToken() {
  try {
    const parsed = JSON.parse(fs.readFileSync(path.join(dataDir(), 'token.json'), 'utf8'));
    return typeof parsed.token === 'string' && /^[a-f0-9]{64}$/.test(parsed.token) ? parsed.token : null;
  } catch {
    return null;
  }
}

function requireToken() {
  const token = readToken();
  if (!token) {
    throw new CliError(`No pairing token in ${dataDir()} yet. Run "npm start" once to create it.`);
  }
  return token;
}

/**
 * One request to the local daemon. Resolves to null when nothing answers on
 * the port, so callers can tell "not running" from an HTTP error.
 */
async function request(port, method, route, token) {
  const headers = {};
  if (token) headers.authorization = `Bearer ${token}`;
  let res;
  try {
    res = await fetch(`http://127.0.0.1:${port}${route}`, {
      method,
      headers,
      signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    });
  } catch {
    return null;
  }
  let body = null;
  try {
    body = await res.json();
  } catch {
    // Not JSON: something else is listening on this port.
  }
  return { status: res.status, body };
}

async function ping(port) {
  const res = await request(port, 'GET', '/api/ping');
  return res && res.status === 200 && res.body?.name === 'agent-pod' ? res.body : null;
}

function describeFailure(res, port) {
  if (res.status === 401) {
    return `The daemon on port ${port} did not accept the token from ${dataDir()}. It may be using another data folder (POD_HOME).`;
  }
  const detail = res.body?.error?.message ? `: ${res.body.error.message}` : '';
  return `The daemon on port ${port} answered with status ${res.status}${detail}`;
}

/** Same order the daemon uses for its QR code: Tailscale name, Tailscale address, LAN. */
function bestRemoteLink(links) {
  const rank = (link) => {
    if (link.kind === 'lan') return 2;
    if (link.kind !== 'tailscale') return Number.POSITIVE_INFINITY;
    try {
      return net.isIP(new URL(link.url).hostname.replace(/^\[|\]$/g, '')) === 0 ? 0 : 1;
    } catch {
      return 1;
    }
  };
  let best = null;
  for (const link of links) {
    if (rank(link) < (best ? rank(best) : Number.POSITIVE_INFINITY)) best = link;
  }
  return best;
}

function printLinks(links) {
  const width = Math.max(...links.map((link) => link.kind.length));
  for (const link of links) out(`  ${link.kind.padEnd(width)}  ${link.url}`);
}

const SECRET_NOTE = [
  'These links contain your pairing token. Treat them like a password:',
  `anyone who has one can control ${PRODUCT_NAME} on this machine. If a link leaks,`,
  'run "npm run rotate".',
];

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

async function cmdStart() {
  const port = readPort();
  const main = path.resolve(here, '../src/main.ts');
  let loader;
  try {
    loader = require.resolve('tsx');
  } catch {
    throw new CliError(`tsx is not installed. Run "npm install" in the agent-pod folder first.`);
  }
  if (await ping(port)) {
    throw new CliError(`${PRODUCT_NAME} is already running on port ${port}.`);
  }

  // tsx is loaded as an import hook of a single node process, with no
  // wrapper process in between, so signals reach the daemon directly and it
  // can shut down cleanly.
  // The SQLite module of Node is still marked experimental; its notice would show on every start.
  const child = spawn(process.execPath, ['--disable-warning=ExperimentalWarning', '--import', pathToFileURL(loader).href, main], {
    stdio: 'inherit',
    env: process.env,
  });

  let forwarded = false;
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => {
      // Ctrl-C in a terminal already reached the child. The daemon ignores a second signal.
      forwarded = true;
      child.kill(signal === 'SIGHUP' ? 'SIGTERM' : signal);
    });
  }

  return new Promise((resolve, reject) => {
    child.on('error', (err) => reject(new CliError(`Could not start the daemon: ${err.message}`)));
    child.on('exit', (code, signal) => {
      // A stop the user asked for is a success, whichever way the child reports it.
      resolve(code === 0 || (forwarded && signal !== null) ? 0 : 1);
    });
  });
}

async function cmdPair(flags) {
  const port = readPort();
  const token = requireToken();
  const res = await request(port, 'GET', '/api/pairing', token);

  if (!res) {
    out(`${PRODUCT_NAME} is not running on port ${port}, so only the local link is known:`);
    out();
    printLinks([{ kind: 'local', url: `http://127.0.0.1:${port}/#token=${token}` }]);
    out();
    out('Run "pod start", then "pod pair" again for the remote links and the QR code.');
    out();
    for (const line of SECRET_NOTE) out(line);
    return 0;
  }
  if (res.status !== 200 || !Array.isArray(res.body?.links)) {
    throw new CliError(describeFailure(res, port));
  }

  const links = res.body.links;
  out(`Pairing links for ${PRODUCT_NAME} on port ${port}:`);
  out();
  printLinks(links);
  out();

  const best = bestRemoteLink(links);
  if (!best) {
    out('Remote access is off, so there is no link a phone can open yet.');
    out('Turn it on in Settings, then run "pod pair" again.');
  } else if (flags.has('--no-qr')) {
    out(`Open the ${best.kind} link (${new URL(best.url).host}) on your phone.`);
  } else {
    const { default: QRCode } = await import('qrcode');
    out(`Scan with your phone to open the ${best.kind} link (${new URL(best.url).host}):`);
    out();
    out(await QRCode.toString(best.url, { type: 'terminal', small: true, errorCorrectionLevel: 'M' }));
  }
  out();
  for (const line of SECRET_NOTE) out(line);
  return 0;
}

async function cmdStatus() {
  const port = readPort();
  const pong = await ping(port);
  if (!pong) {
    out(`${PRODUCT_NAME} is not running on port ${port}.`);
    return 1;
  }
  out(`${PRODUCT_NAME} ${pong.podVersion} is running on port ${port} (host ${pong.hostName}).`);

  const token = readToken();
  if (!token) {
    out(`Details need the pairing token, and there is none in ${dataDir()}.`);
    return 1;
  }
  const res = await request(port, 'GET', '/api/state', token);
  if (!res) {
    out('The daemon stopped answering before the details could be read.');
    return 1;
  }
  if (res.status !== 200 || !res.body?.host) {
    out(describeFailure(res, port));
    return 1;
  }

  const { host, sessions = [] } = res.body;
  const claude = host.claude ?? {};
  out(
    claude.found
      ? `Claude Code:   found${claude.version ? `, version ${claude.version}` : ''}${claude.path ? ` (${claude.path})` : ''}`
      : 'Claude Code:   not found. Install it, or set POD_CLAUDE_PATH.',
  );

  const remote = (host.remote?.urls ?? []).filter((link) => link.kind !== 'local');
  if (remote.length === 0) {
    out('Remote access: off (only this machine can connect)');
  } else {
    out('Remote access: on');
    const width = Math.max(...remote.map((link) => link.kind.length));
    for (const link of remote) out(`  ${link.kind.padEnd(width)}  ${link.url}`);
  }

  const count = (phase) => sessions.filter((session) => session.phase === phase).length;
  out(`Sessions:      ${count('running')} running, ${count('waiting')} waiting, ${sessions.length} in total`);
  return 0;
}

/** Ask a yes/no question. Anything but "y" or "yes" is a no, and so is input that ends without an answer. */
function confirm(question) {
  return new Promise((resolve) => {
    const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
    let settled = false;
    const finish = (yes) => {
      if (settled) return;
      settled = true;
      // Piped input echoes no line break, so the next message would run on from the question.
      if (!process.stdin.isTTY) out();
      resolve(yes);
    };
    rl.on('close', () => finish(false));
    rl.question(question, (answer) => {
      finish(/^y(es)?$/i.test(answer.trim()));
      rl.close();
    });
  });
}

async function cmdRotate(flags) {
  const port = readPort();
  const token = requireToken();
  if (!(await ping(port))) {
    throw new CliError(`${PRODUCT_NAME} is not running on port ${port}. Start it with "pod start", then rotate.`);
  }
  if (!flags.has('--yes') && !flags.has('-y')) {
    const yes = await confirm('Rotate the pairing token? Every paired device will have to pair again. [y/N] ');
    if (!yes) {
      out('Nothing changed.');
      return 1;
    }
  }
  const res = await request(port, 'POST', '/api/pairing/rotate', token);
  if (!res) throw new CliError('The daemon stopped answering. The token was not rotated.');
  if (res.status !== 200) throw new CliError(describeFailure(res, port));
  out(`Pairing token rotated. The new one is ${res.body?.tokenPreview ?? 'ready'}.`);
  out('Run "pod pair" to get the new links.');
  return 0;
}

// ---------------------------------------------------------------------------

async function main(argv) {
  const flags = new Set(argv.filter((arg) => arg.startsWith('-')));
  const [command, ...rest] = argv.filter((arg) => !arg.startsWith('-'));

  if (flags.has('--version') || flags.has('-v')) {
    out(readVersion());
    return 0;
  }
  if (flags.has('--help') || flags.has('-h') || command === undefined || command === 'help') {
    out(HELP);
    return 0;
  }
  const unknown = [...flags].find((flag) => !KNOWN_FLAGS.has(flag));
  if (unknown) {
    process.stderr.write(`Unknown option: ${unknown}\n\n${HELP}`);
    return 1;
  }
  if (rest.length > 0) {
    process.stderr.write(`Unexpected argument: ${rest[0]}\n\n${HELP}`);
    return 1;
  }
  switch (command) {
    case 'start':
      return cmdStart();
    case 'pair':
      return cmdPair(flags);
    case 'status':
      return cmdStatus();
    case 'rotate':
      return cmdRotate(flags);
    default:
      process.stderr.write(`Unknown command: ${command}\n\n${HELP}`);
      return 1;
  }
}

main(process.argv.slice(2)).then(
  (code) => {
    process.exitCode = code;
  },
  (err) => {
    if (err instanceof CliError) process.stderr.write(`${err.message}\n`);
    else process.stderr.write(`${err?.stack ?? err}\n`);
    process.exitCode = 1;
  },
);
