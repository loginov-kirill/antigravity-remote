import { spawn, type ChildProcess } from 'node:child_process';

export interface RunResult {
  code: number;
  stdout: string;
  stderr: string;
}

export interface RunOptions {
  cwd?: string;
  env?: NodeJS.ProcessEnv;
  timeoutMs?: number;
  /** Written to stdin, then stdin is closed. */
  input?: string;
  maxBufferBytes?: number;
  /** Aborting ends the program. The result then has code 130. */
  signal?: AbortSignal;
  /**
   * Start the program in its own process group and end the whole group on
   * abort or timeout. For scripts that start children of their own, which
   * would otherwise outlive the script.
   */
  group?: boolean;
}

/**
 * Run a program without a shell. Never throws on a non-zero exit: callers
 * inspect `code` (124 after a timeout or too much output, where stderr then
 * starts with "maxBuffer exceeded"; 130 after an abort). Throws only when the
 * program cannot be started.
 */
export function run(file: string, args: string[], opts: RunOptions = {}): Promise<RunResult> {
  return new Promise((resolve, reject) => {
    const timeoutMs = opts.timeoutMs ?? 30_000;
    const maxBytes = opts.maxBufferBytes ?? 32 * 1024 * 1024;
    let child: ChildProcess;
    try {
      child = spawn(file, args, {
        cwd: opts.cwd,
        env: opts.env,
        windowsHide: true,
        detached: opts.group === true,
        stdio: [opts.input === undefined ? 'ignore' : 'pipe', 'pipe', 'pipe'],
      });
    } catch (err) {
      reject(err instanceof Error ? err : new Error(String(err)));
      return;
    }

    const out: Buffer[] = [];
    const errOut: Buffer[] = [];
    let bytes = 0;
    let ended: 'timeout' | 'abort' | 'overflow' | null = null;
    let settled = false;

    const dropOutput = () => {
      child.stdout?.destroy();
      child.stderr?.destroy();
    };
    const end = (reason: 'timeout' | 'abort' | 'overflow') => {
      if (ended || settled || child.pid === undefined) return;
      ended = reason;
      // The program itself can be gone while something it started still holds
      // its output open, and `close` then waits for that something.
      const exited = child.exitCode !== null || child.signalCode !== null;
      const send = (signal: NodeJS.Signals) => {
        try {
          // A negative pid addresses the whole process group.
          if (opts.group) process.kill(-child.pid!, signal);
          else child.kill(signal);
        } catch {
          // Already gone.
        }
      };
      send('SIGTERM');
      const hard = setTimeout(() => send('SIGKILL'), 2000);
      hard.unref();
      child.once('close', () => clearTimeout(hard));
      if (exited) dropOutput();
      else child.once('exit', dropOutput);
    };
    const onAbort = () => end('abort');
    const collect = (into: Buffer[]) => (chunk: Buffer) => {
      bytes += chunk.length;
      if (bytes > maxBytes) {
        end('overflow');
        return;
      }
      into.push(chunk);
    };

    const timer = timeoutMs > 0 ? setTimeout(() => end('timeout'), timeoutMs) : null;
    timer?.unref();
    child.stdout?.on('data', collect(out));
    child.stderr?.on('data', collect(errOut));

    child.once('error', (err: NodeJS.ErrnoException) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      opts.signal?.removeEventListener('abort', onAbort);
      // ENOENT is also what a missing working directory produces.
      reject(new Error(err.code === 'ENOENT' ? `Program not found: ${file}` : err.message));
    });
    child.once('close', (code, signal) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      opts.signal?.removeEventListener('abort', onAbort);
      const stdout = Buffer.concat(out).toString('utf8');
      const stderr = Buffer.concat(errOut).toString('utf8');
      if (ended === 'overflow') {
        // Callers recognise this case by the word "maxBuffer" in stderr.
        resolve({ code: 124, stdout, stderr: `maxBuffer exceeded: more than ${maxBytes} bytes of output\n${stderr}` });
      } else if (ended) resolve({ code: ended === 'timeout' ? 124 : 130, stdout, stderr });
      else resolve({ code: code ?? 1, stdout, stderr: stderr || (signal ? `Ended by ${signal}` : '') });
    });

    if (opts.signal) {
      if (opts.signal.aborted) onAbort();
      else opts.signal.addEventListener('abort', onAbort, { once: true });
    }
    if (opts.input !== undefined) {
      child.stdin?.on('error', () => {});
      child.stdin?.end(opts.input);
    }
  });
}

/** Run git in `cwd`. Returns the raw result; use `gitOk` when failure is an error. */
export function git(cwd: string, args: string[], opts: RunOptions = {}): Promise<RunResult> {
  return run('git', args, {
    ...opts,
    cwd,
    env: { ...(opts.env ?? process.env), GIT_TERMINAL_PROMPT: '0', GIT_OPTIONAL_LOCKS: '0' },
  });
}

/** Run git and return trimmed stdout, throwing with stderr on failure. */
export async function gitOk(cwd: string, args: string[], opts: RunOptions = {}): Promise<string> {
  const res = await git(cwd, args, opts);
  if (res.code !== 0) {
    throw new Error((res.stderr || res.stdout || `git ${args[0]} failed`).trim());
  }
  return res.stdout.trimEnd();
}
