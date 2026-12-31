// node-pty ships its macOS spawn helper without the executable bit in some
// releases, which makes every terminal fail with "posix_spawnp failed".
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// `node:sqlite` is imported statically by the Antigravity reader, so the real
// floor is 22.5 rather than the 22 the engines field used to claim. Without
// this, an older Node installs cleanly, builds cleanly, and then dies on the
// first `npm start` with "bad option: --disable-warning" or
// "No such built-in module: node:sqlite", neither of which names Node.
// Warn rather than exit: a failed postinstall leaves a half-installed tree,
// and the message is what the person actually needs.
const MIN_NODE = [22, 5, 0];
const current = process.versions.node.split('.').map(Number);
const older =
  current[0] < MIN_NODE[0] || (current[0] === MIN_NODE[0] && current[1] < MIN_NODE[1]);
if (older) {
  console.warn(
    `\n  Agentwhistle needs Node 22.5 or newer. This is Node ${process.versions.node}.\n` +
      '  Install a newer one (nvm install 22, or https://nodejs.org) and run npm install again.\n',
  );
}

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const prebuilds = path.join(root, 'node_modules', 'node-pty', 'prebuilds');

try {
  for (const platform of fs.readdirSync(prebuilds)) {
    const helper = path.join(prebuilds, platform, 'spawn-helper');
    if (fs.existsSync(helper)) fs.chmodSync(helper, 0o755);
  }
} catch (err) {
  // Missing prebuilds are the normal case and mean nothing. Anything else is
  // worth saying out loud, because the symptom arrives much later as
  // "posix_spawnp failed" the first time someone opens a terminal tab.
  if (err?.code !== 'ENOENT') {
    console.warn(`  Could not mark node-pty's spawn helper executable: ${err?.message ?? err}`);
    console.warn('  Terminal tabs may not start. Re-running npm install usually fixes it.');
  }
}
