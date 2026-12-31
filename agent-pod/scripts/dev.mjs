// Runs the daemon and the Vite dev server together and stops both on exit.
import { spawn } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const children = [];

function start(name, args, color) {
  const child = spawn('npm', args, { cwd: root, env: { ...process.env, POD_DEV: '1' }, stdio: ['ignore', 'pipe', 'pipe'] });
  const prefix = `\x1b[${color}m[${name}]\x1b[0m `;
  const pipe = (stream, out) => {
    let buffer = '';
    stream.on('data', (chunk) => {
      buffer += chunk;
      const lines = buffer.split('\n');
      buffer = lines.pop() ?? '';
      for (const line of lines) out.write(prefix + line + '\n');
    });
  };
  pipe(child.stdout, process.stdout);
  pipe(child.stderr, process.stderr);
  child.on('exit', (code) => {
    if (!stopping) {
      console.error(`${name} exited with code ${code}`);
      stop(code ?? 1);
    }
  });
  children.push(child);
}

let stopping = false;
function stop(code = 0) {
  if (stopping) return;
  stopping = true;
  for (const child of children) child.kill('SIGTERM');
  setTimeout(() => process.exit(code), 400);
}

process.on('SIGINT', () => stop(0));
process.on('SIGTERM', () => stop(0));

start('server', ['run', 'dev', '-w', '@pod/server'], '36');
start('web', ['run', 'dev', '-w', '@pod/web'], '35');
console.log('Agentwhistle dev: open the pairing link printed by "npm run pair", on port 5273.');
