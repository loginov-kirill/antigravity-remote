import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { FastifyInstance, InjectOptions } from 'fastify';
import { Auth } from '../src/core/auth.ts';
import { Bus } from '../src/core/bus.ts';
import type { Config } from '../src/core/config.ts';
import { createServices, type AppContext, type PodModule } from '../src/core/context.ts';
import { Db } from '../src/core/db.ts';
import { createHttpServer } from '../src/core/http.ts';
import { Network } from '../src/core/network.ts';
import { run } from '../src/util/exec.ts';

export interface TestApp {
  ctx: AppContext;
  app: FastifyInstance;
  dataDir: string;
  /** Authenticated request against the in-memory server. Returns parsed JSON. */
  call<T = unknown>(method: string, url: string, body?: unknown): Promise<{ status: number; body: T }>;
  close(): Promise<void>;
}

/**
 * Boots the real HTTP stack with the given modules against a throwaway data
 * directory. Nothing listens on a port: requests go through `app.inject`.
 */
export async function createTestApp(modules: PodModule[] = [], overrides: Partial<Config> = {}): Promise<TestApp> {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pod-test-'));
  const config: Config = {
    dataDir,
    port: 0,
    webDist: null,
    dev: true,
    version: '0.0.0-test',
    hostName: 'test-host',
    ...overrides,
  };
  const bus = new Bus();
  const db = new Db(dataDir, bus);
  const auth = new Auth(dataDir);
  const ctx = { config, db, bus, auth, env: { ...process.env }, services: createServices() } as AppContext;
  ctx.network = new Network(config, db, () => {});
  const app = await createHttpServer(ctx);
  for (const mod of modules) await mod.register(app, ctx);
  await app.ready();
  for (const mod of modules) await mod.start?.(ctx);

  return {
    ctx,
    app,
    dataDir,
    async call<T>(method: string, url: string, body?: unknown) {
      const opts: InjectOptions = {
        method: method as InjectOptions['method'],
        url,
        headers: { host: '127.0.0.1', authorization: `Bearer ${auth.token}` },
      };
      if (body !== undefined) opts.payload = body as InjectOptions['payload'];
      const res = await app.inject(opts);
      let parsed: unknown = null;
      try {
        parsed = res.json();
      } catch {
        parsed = res.body;
      }
      return { status: res.statusCode, body: parsed as T };
    },
    async close() {
      for (const mod of [...modules].reverse()) await mod.stop?.(ctx);
      await app.close();
      await db.close();
      // A cache written in the background can still land here while the folder goes away.
      fs.rmSync(dataDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
    },
  };
}

/** A fresh git repository with one commit on `main`, in a temp directory. */
export async function createTempRepo(files: Record<string, string> = { 'README.md': '# test\n' }): Promise<string> {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-repo-')));
  const git = (args: string[]) => run('git', args, { cwd: dir });
  await git(['init', '-b', 'main']);
  await git(['config', 'user.email', 'test@example.com']);
  await git(['config', 'user.name', 'Pod Test']);
  await git(['config', 'commit.gpgsign', 'false']);
  for (const [name, content] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true });
    fs.writeFileSync(path.join(dir, name), content);
  }
  await git(['add', '-A']);
  await git(['commit', '-m', 'init']);
  return dir;
}
