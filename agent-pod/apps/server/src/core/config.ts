import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { DEFAULT_PORT } from '@pod/protocol';

export interface Config {
  /** Private state directory (token, state, transcripts, worktrees). */
  dataDir: string;
  port: number;
  /** Built web app to serve, or null when only the API is available. */
  webDist: string | null;
  dev: boolean;
  version: string;
  hostName: string;
}

const here = path.dirname(fileURLToPath(import.meta.url));

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  const dataDir = path.resolve(env.POD_HOME ?? path.join(os.homedir(), '.agent-pod'));
  const port = Number(env.POD_PORT ?? DEFAULT_PORT);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`Invalid POD_PORT: ${env.POD_PORT}`);
  }
  const webDistCandidate = path.resolve(env.POD_WEB_DIST ?? path.join(here, '../../../web/dist'));
  const webDist = fs.existsSync(path.join(webDistCandidate, 'index.html')) ? webDistCandidate : null;
  let version = '0.0.0';
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(here, '../../package.json'), 'utf8')) as { version?: string };
    version = pkg.version ?? version;
  } catch {
    // Version is cosmetic.
  }
  return {
    dataDir,
    port,
    webDist,
    dev: env.POD_DEV === '1',
    version,
    hostName: os.hostname().replace(/\.local$/, ''),
  };
}
