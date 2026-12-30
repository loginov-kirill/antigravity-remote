import os from 'node:os';
import { run } from '../util/exec.ts';
import { createLogger } from './log.ts';

const log = createLogger('env');

/**
 * When the daemon is started from inside another Claude Code session (an
 * agent running it, an IDE terminal), that session's private variables are
 * inherited: its entrypoint, its base URL, its feature switches. Passing them
 * on would make every agent we launch behave like a child of that session
 * instead of like the user's own `claude`. Drop them before asking the login
 * shell, so only what the user's own profile exports comes back.
 */
export function scrubHostSession(env: NodeJS.ProcessEnv): NodeJS.ProcessEnv {
  if (!env.CLAUDECODE && !env.CLAUDE_CODE_ENTRYPOINT) return { ...env };
  const clean: NodeJS.ProcessEnv = {};
  for (const [key, value] of Object.entries(env)) {
    if (/^(CLAUDE|ANTHROPIC)/.test(key)) continue;
    clean[key] = value;
  }
  return clean;
}

/**
 * A daemon started from a GUI inherits a bare environment, so `claude`,
 * `git`, `gh` and the user's toolchains would not be found. Ask the login
 * shell once for the environment a terminal would have and use that for
 * every child process.
 */
export async function resolveUserEnv(inherited: NodeJS.ProcessEnv = process.env): Promise<NodeJS.ProcessEnv> {
  const base = scrubHostSession(inherited);
  const shell = base.SHELL || os.userInfo().shell || '/bin/zsh';
  try {
    const marker = '__POD_ENV__';
    const res = await run(shell, ['-ilc', `printf '%s' '${marker}'; env -0`], {
      timeoutMs: 8000,
      env: { ...base, POD_RESOLVING_ENV: '1' },
    });
    const at = res.stdout.indexOf(marker);
    if (res.code === 0 && at !== -1) {
      const env: NodeJS.ProcessEnv = {};
      for (const pair of res.stdout.slice(at + marker.length).split('\0')) {
        const eq = pair.indexOf('=');
        if (eq > 0) env[pair.slice(0, eq)] = pair.slice(eq + 1);
      }
      if (env.PATH) {
        delete env.POD_RESOLVING_ENV;
        return { ...base, ...env };
      }
    }
    log.warn('Login shell did not return an environment, using the inherited one');
  } catch (err) {
    log.warn('Could not read the login shell environment', err);
  }
  const fallbackPath = [
    base.PATH,
    `${os.homedir()}/.local/bin`,
    '/opt/homebrew/bin',
    '/usr/local/bin',
    '/usr/bin',
    '/bin',
  ]
    .filter(Boolean)
    .join(':');
  return { ...base, PATH: fallbackPath };
}
