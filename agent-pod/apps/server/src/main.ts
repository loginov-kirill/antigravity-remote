import fs from 'node:fs';
import { PRODUCT_NAME } from '@pod/protocol';
import { Auth } from './core/auth.ts';
import { Bus } from './core/bus.ts';
import { loadConfig } from './core/config.ts';
import { createServices, type AppContext, type PodModule } from './core/context.ts';
import { Db } from './core/db.ts';
import { buildHostInfo, createHttpServer } from './core/http.ts';
import { createLogger } from './core/log.ts';
import { Network } from './core/network.ts';
import { resolveUserEnv } from './core/shell-env.ts';
import { analyticsModule } from './modules/analytics/index.ts';
import { antigravityModule } from './modules/antigravity/index.ts';
import { automationsModule } from './modules/automations/index.ts';
import { checkpointsModule } from './modules/checkpoints/index.ts';
import { checksModule } from './modules/checks/index.ts';
import { claudeModule } from './modules/claude/index.ts';
import { comparisonsModule } from './modules/comparisons/index.ts';
import { filesModule } from './modules/files/index.ts';
import { gitModule } from './modules/git/index.ts';
import { projectsModule } from './modules/projects/index.ts';
import { pushModule } from './modules/push/index.ts';
import { reviewModule } from './modules/review/index.ts';
import { searchModule } from './modules/search/index.ts';
import { systemModule } from './modules/system/index.ts';
import { terminalModule } from './modules/terminal/index.ts';

const log = createLogger('pod');

const modules: PodModule[] = [
  systemModule,
  projectsModule,
  gitModule,
  filesModule,
  terminalModule,
  claudeModule,
  antigravityModule,
  checksModule,
  checkpointsModule,
  comparisonsModule,
  pushModule,
  reviewModule,
  automationsModule,
  analyticsModule,
  searchModule,
];

async function main(): Promise<void> {
  const config = loadConfig();
  fs.mkdirSync(config.dataDir, { recursive: true, mode: 0o700 });

  const bus = new Bus();
  const db = new Db(config.dataDir, bus);
  const auth = new Auth(config.dataDir);
  const env = await resolveUserEnv();

  const ctx = { config, db, bus, auth, env, services: createServices() } as AppContext;
  ctx.network = new Network(config, db, () => {
    void buildHostInfo(ctx).then((host) => bus.publish({ type: 'host', host }));
  });

  const app = await createHttpServer(ctx);
  for (const mod of modules) {
    await mod.register(app, ctx);
    log.debug(`registered ${mod.name}`);
  }

  // Modules start before the port opens, so the first client never sees half-started state.
  for (const mod of modules) await mod.start?.(ctx);

  // The daemon only ever binds loopback. Other addresses are opt-in forwarders.
  await app.listen({ port: config.port, host: '127.0.0.1' });
  await ctx.network.start();
  // The open port proves that no other daemon writes to this data directory.
  void db.transcripts.repairStored();

  log.info(`${PRODUCT_NAME} ${config.version} listening on http://127.0.0.1:${config.port}`);
  log.info(`Open paired: http://127.0.0.1:${config.port}/#token=<see "pod pair">`);
  if (!config.webDist) log.info('Web app not built. Use "npm run dev" for the dev UI.');

  let stopping = false;
  const shutdown = async (signal: string) => {
    if (stopping) return;
    stopping = true;
    log.info(`${signal}: shutting down`);
    for (const mod of [...modules].reverse()) {
      try {
        await mod.stop?.(ctx);
      } catch (err) {
        log.warn(`stop ${mod.name} failed`, err);
      }
    }
    // Before anything that could hang, and again for whatever the last requests wrote.
    await db.close();
    await ctx.network.stop();
    await app.close();
    await db.close();
    process.exit(0);
  };
  process.on('SIGINT', () => void shutdown('SIGINT'));
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
  process.on('uncaughtException', (err) => log.error('Uncaught exception', err));
  process.on('unhandledRejection', (err) => log.error('Unhandled rejection', err));
}

main().catch((err) => {
  log.error('Fatal', err);
  process.exit(1);
});
