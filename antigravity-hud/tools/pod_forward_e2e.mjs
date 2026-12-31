// End-to-end check of the HUD's Pod client (`PodLive.swift`) against a real Pod daemon.
//
//   (cd agent-pod && npm ci) && make -C antigravity-hud pod-e2e
//
// The daemon is a second one: its own temporary home, data folder and port, and a stand-in for the
// `claude` CLI. The daemon on 7717, ~/.agent-pod, ~/.claude and real chats are never touched.
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const pod = path.resolve(here, '../../agent-pod');
const harness = path.resolve(process.argv[2]);
const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-e2e-')));
const podHome = path.join(home, 'pod-data');
const log = path.join(home, 'fake-claude.log');
fs.writeFileSync(log, '');

const cli = path.join(home, 'claude');
fs.writeFileSync(cli, `#!/bin/sh\nexec '${process.execPath}' '${path.join(here, 'pod_forward_fake_claude.mjs')}' "$@"\n`, { mode: 0o755 });

const freePort = () => new Promise((resolve) => {
  const probe = net.createServer().listen(0, '127.0.0.1', () => {
    const { port } = probe.address();
    probe.close(() => resolve(port));
  });
});

// Knows one idle chat, takes every message and never confirms it: by silence, or by hanging up.
function silentPod(hangUp) {
  const seen = { posts: 0 };
  const state = JSON.stringify({
    sessions: [{ id: 'ses_silent', claudeSessionId: 'silent-chat', phase: 'idle', updatedAt: 1 }], requests: [], workspaces: [],
  });
  const server = net.createServer((socket) => {
    socket.on('error', () => {});
    socket.once('data', (data) => {
      if (String(data).startsWith('GET /api/state')) {
        socket.end(`HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${state.length}\r\nConnection: close\r\n\r\n${state}`);
        return;
      }
      if (String(data).startsWith('GET /posts')) {
        const body = String(seen.posts);
        socket.end(`HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n${body}`);
        return;
      }
      seen.posts += 1;
      if (hangUp) setTimeout(() => socket.destroy(), 100);
    });
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(`http://127.0.0.1:${server.address().port}`)));
}

const port = await freePort();
const env = { HOME: home, PATH: process.env.PATH, SHELL: '/bin/zsh', TMPDIR: process.env.TMPDIR ?? '/tmp' };
const daemon = spawn(process.execPath, ['--import', 'tsx', 'apps/server/src/main.ts'], {
  cwd: pod,
  env: { ...env, POD_HOME: podHome, POD_PORT: String(port), POD_CLAUDE_PATH: cli, FAKE_CLAUDE_LOG: log },
  stdio: ['ignore', 'pipe', 'pipe'],
});
let output = '';
for (const stream of [daemon.stdout, daemon.stderr]) stream.on('data', (chunk) => { output += chunk; });

let code = 1;
try {
  const origin = `http://127.0.0.1:${port}`;
  for (let tries = 0; ; tries++) {
    if (await fetch(`${origin}/api/ping`).then((res) => res.ok, () => false)) break;
    if (tries > 100 || daemon.exitCode !== null) throw new Error(`The daemon did not start:\n${output}`);
    await new Promise((resolve) => setTimeout(resolve, 200));
  }
  const run = spawn(harness, process.argv.slice(3), {
    env: {
      ...env,
      // Where Foundation looks for ~/.claude/sessions, so the check never reads the real one.
      CFFIXED_USER_HOME: home,
      E2E_ORIGIN: origin,
      E2E_TOKEN_FILE: path.join(podHome, 'token.json'),
      E2E_LOG: log,
      E2E_DAEMON_PID: String(daemon.pid),
      E2E_SILENT: await silentPod(false),
      E2E_HANGUP: await silentPod(true),
    },
    stdio: 'inherit',
  });
  code = await new Promise((resolve) => run.on('exit', (exit) => resolve(exit ?? 1)));
  if (code !== 0) console.log(`\nDaemon output:\n${output.slice(-4000)}`);
} finally {
  if (daemon.exitCode === null && daemon.signalCode === null) {
    const ended = new Promise((resolve) => daemon.once('exit', resolve));
    daemon.kill('SIGTERM');
    await ended;
  }
  fs.rmSync(home, { recursive: true, force: true });
}
process.exit(code);
