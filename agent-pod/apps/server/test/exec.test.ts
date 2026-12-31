import { describe, expect, it } from 'vitest';
import { run } from '../src/util/exec.ts';

const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

describe('run', () => {
  it('returns output and the exit code without throwing', async () => {
    const ok = await run('/bin/sh', ['-c', 'echo out; echo err >&2']);
    expect(ok).toEqual({ code: 0, stdout: 'out\n', stderr: 'err\n' });
    const bad = await run('/bin/sh', ['-c', 'exit 3']);
    expect(bad.code).toBe(3);
  });

  it('feeds stdin', async () => {
    const res = await run('/bin/cat', [], { input: 'hello' });
    expect(res.stdout).toBe('hello');
  });

  it('rejects when the program does not exist', async () => {
    await expect(run('/definitely/not/a/program', [])).rejects.toThrow('Program not found');
  });

  it('reports a timeout as 124', async () => {
    const res = await run('/bin/sh', ['-c', 'sleep 5'], { timeoutMs: 150 });
    expect(res.code).toBe(124);
  });

  it('does not wait past the timeout for a background child that keeps the output open', async () => {
    const started = Date.now();
    const res = await run('/bin/sh', ['-c', 'echo ready; sleep 4 & exit 0'], { timeoutMs: 300 });
    expect(Date.now() - started).toBeLessThan(2500);
    expect(res).toMatchObject({ code: 124, stdout: 'ready\n' });
  });

  it('stops a program that prints too much and says so in stderr', async () => {
    const res = await run('/bin/sh', ['-c', 'yes | head -c 200000'], { maxBufferBytes: 1000 });
    expect(res.code).toBe(124);
    expect(res.stderr).toMatch(/^maxBuffer exceeded/);
  });

  it('ends the whole process group on abort', async () => {
    const controller = new AbortController();
    // The shell starts a child and prints its pid; without group mode that child would survive.
    const pending = run('/bin/sh', ['-c', 'sleep 30 & echo $!; wait'], { signal: controller.signal, group: true });
    await new Promise((resolve) => setTimeout(resolve, 300));
    controller.abort();
    const res = await pending;
    expect(res.code).toBe(130);
    const childPid = Number(res.stdout.trim());
    expect(childPid).toBeGreaterThan(0);
    await new Promise((resolve) => setTimeout(resolve, 200));
    expect(alive(childPid)).toBe(false);
  });
});
