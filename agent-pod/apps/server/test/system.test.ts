import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { DEFAULT_SETTINGS, type ListeningPort, type PairingInfo, type Settings, type Workspace } from '@pod/protocol';
import { createSystemModule, systemModule } from '../src/modules/system/index.ts';
import { bestRemoteLink } from '../src/modules/system/pairing.ts';
import { owningWorkspace, parseLsofCwds, parseLsofListeners } from '../src/modules/system/ports.ts';
import { isSafeBranchPrefix } from '../src/modules/system/settings.ts';
import { run } from '../src/util/exec.ts';
import { createTestApp, type TestApp } from './helpers.ts';

type ErrorBody = { error: { code: string; message: string } };
type DirsBody = { path: string; parent: string | null; dirs: { name: string; path: string; isGitRepo: boolean }[] };

let t: TestApp | null = null;
const tempDirs: string[] = [];

function tempDir(prefix: string): string {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

afterEach(async () => {
  vi.restoreAllMocks();
  await t?.close();
  t = null;
  for (const dir of tempDirs.splice(0)) {
    // A test may have locked a folder on purpose.
    try {
      for (const name of fs.readdirSync(dir)) fs.chmodSync(path.join(dir, name), 0o755);
    } catch {
      // Already gone.
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

/** Boots the module with the network refresh stubbed, so no test opens a real forwarder. */
async function boot(module = systemModule): Promise<{ app: TestApp; refresh: ReturnType<typeof vi.fn> }> {
  const app = await createTestApp([module]);
  t = app;
  const refresh = vi.fn(async () => {});
  vi.spyOn(app.ctx.network, 'refresh').mockImplementation(refresh);
  return { app, refresh };
}

describe('settings', () => {
  it('returns the defaults on a fresh data directory', async () => {
    const { app } = await boot();
    const res = await app.call<Settings>('GET', '/api/settings');
    expect(res.status).toBe(200);
    expect(res.body).toEqual(DEFAULT_SETTINGS);
  });

  it('applies a valid patch, persists it, broadcasts it and refreshes the network', async () => {
    const { app, refresh } = await boot();
    const events: string[] = [];
    app.ctx.bus.on((event) => events.push(event.type));

    const res = await app.call<Settings>('PATCH', '/api/settings', {
      theme: 'light',
      sidebarSessionsPerProject: 5,
      remoteAccess: true,
      notifyWebhookUrl: 'https://hooks.example.com/pod?channel=1',
      branchPrefix: 'feature/pod-',
      worktreeRoot: '  ~/work/trees  ',
      defaultEffort: 'high',
      defaultModel: null,
      sidebarSessionSort: 'status',
      sidebarProjectSort: 'active',
    });

    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({
      theme: 'light',
      sidebarSessionsPerProject: 5,
      remoteAccess: true,
      notifyWebhookUrl: 'https://hooks.example.com/pod?channel=1',
      branchPrefix: 'feature/pod-',
      worktreeRoot: '~/work/trees',
      defaultEffort: 'high',
      sidebarSessionSort: 'status',
      sidebarProjectSort: 'active',
    });
    // Untouched fields keep their values.
    expect(res.body.sidebarCompact).toBe(DEFAULT_SETTINGS.sidebarCompact);
    expect(app.ctx.db.settings.theme).toBe('light');
    expect(refresh).toHaveBeenCalledTimes(1);
    expect(events).toContain('settings');

    app.ctx.db.flush();
    const onDisk = JSON.parse(fs.readFileSync(path.join(app.dataDir, 'settings.json'), 'utf8')) as Settings;
    expect(onDisk.theme).toBe('light');
    expect(onDisk.sidebarSessionsPerProject).toBe(5);

    const again = await app.call<Settings>('GET', '/api/settings');
    expect(again.body).toEqual(res.body);
  });

  it('merges a partial notifyOn instead of replacing it', async () => {
    const { app } = await boot();
    const res = await app.call<Settings>('PATCH', '/api/settings', { notifyOn: { completed: false } });
    expect(res.status).toBe(200);
    expect(res.body.notifyOn).toEqual({ waiting: true, completed: false, error: true });
  });

  it('accepts an empty webhook URL and an empty branch prefix', async () => {
    const { app } = await boot();
    const res = await app.call<Settings>('PATCH', '/api/settings', { notifyWebhookUrl: '', branchPrefix: '' });
    expect(res.status).toBe(200);
    expect(res.body.notifyWebhookUrl).toBe('');
    expect(res.body.branchPrefix).toBe('');
  });

  it.each([
    ['an unknown key', { theme: 'light', colour: 'blue' }],
    ['an unknown notifyOn key', { notifyOn: { sometimes: true } }],
    ['a wrong type', { remoteAccess: 'yes' }],
    ['an unknown theme', { theme: 'sepia' }],
    ['too few sidebar sessions', { sidebarSessionsPerProject: 0 }],
    ['too many sidebar sessions', { sidebarSessionsPerProject: 21 }],
    ['a fractional sidebar count', { sidebarSessionsPerProject: 2.5 }],
    ['a webhook that is not http', { notifyWebhookUrl: 'ftp://files.example.com/hook' }],
    ['a webhook with a script scheme', { notifyWebhookUrl: 'javascript:alert(1)' }],
    ['a webhook without slashes', { notifyWebhookUrl: 'http:hooks.example.com' }],
    ['a webhook that is not a URL', { notifyWebhookUrl: 'call me maybe' }],
    ['an empty worktree root', { worktreeRoot: '' }],
    ['a blank worktree root', { worktreeRoot: '   ' }],
    ['a relative worktree root', { worktreeRoot: 'worktrees' }],
    ['a branch prefix with a space', { branchPrefix: 'my branch/' }],
    ['a branch prefix that looks like an option', { branchPrefix: '--upload-pack=x/' }],
    ['a branch prefix with a range', { branchPrefix: 'a..b/' }],
    ['an unknown permission mode', { defaultPermissionMode: 'yolo' }],
    ['an unknown session sort', { sidebarSessionSort: 'oldest' }],
    ['a project sort that only sessions have', { sidebarProjectSort: 'status' }],
    ['a non-object body', ['theme']],
  ])('rejects %s and changes nothing', async (_label, body) => {
    const { app, refresh } = await boot();
    const res = await app.call<ErrorBody>('PATCH', '/api/settings', body);
    expect(res.status).toBe(400);
    expect(res.body.error.code).toBe('invalid_settings');
    expect(app.ctx.db.settings).toEqual(DEFAULT_SETTINGS);
    expect(refresh).not.toHaveBeenCalled();
  });

  it('rejects the whole patch when one field of several is invalid', async () => {
    const { app } = await boot();
    const res = await app.call('PATCH', '/api/settings', { theme: 'light', sidebarSessionsPerProject: 99 });
    expect(res.status).toBe(400);
    expect(app.ctx.db.settings.theme).toBe('dark');
  });

  it('only calls a prefix safe when git accepts the branch it produces', async () => {
    const safe = ['', 'pod/', 'feature/pod-', 'team.name/', 'Agent_1/', 'x'];
    const unsafe = ['-pod/', '/pod/', '.pod/', 'pod//x/', 'a..b/', 'pod/.x/', 'pod.lock/', 'po d/', 'pod~1/', 'pod:x/', 'p@{/', 'p\\od/', 'pod*/', 'a'.repeat(65)];
    for (const prefix of safe) expect(isSafeBranchPrefix(prefix), prefix).toBe(true);
    for (const prefix of unsafe) expect(isSafeBranchPrefix(prefix), prefix).toBe(false);
    for (const prefix of safe) {
      const res = await run('git', ['check-ref-format', '--branch', `${prefix}fix-login`]);
      expect(res.code, prefix).toBe(0);
    }
  });
});

describe('pairing', () => {
  it('puts the token in the URL fragment and nowhere else', async () => {
    const { app } = await boot();
    const token = app.ctx.auth.token;
    const res = await app.call<PairingInfo>('GET', '/api/pairing');
    expect(res.status).toBe(200);
    expect(res.body.links).toHaveLength(1);

    const link = res.body.links[0]!;
    expect(link.kind).toBe('local');
    expect(link.url).toMatch(/^http:\/\/127\.0\.0\.1:\d+\/#token=[a-f0-9]{64}$/);
    const url = new URL(link.url);
    expect(url.hash).toBe(`#token=${token}`);
    expect(url.search).toBe('');
    expect(url.pathname).toBe('/');
    // What a browser would send to the server holds no part of the secret.
    expect(`${url.origin}${url.pathname}${url.search}`).not.toContain(token);

    expect(res.body.qrDataUrl).toBeNull();
    expect(res.body.tokenPreview).toBe(app.ctx.auth.preview);
    expect(res.body.tokenPreview).not.toContain(token);
    expect(res.body.rotatedAt).toBe(app.ctx.auth.rotatedAt);
  });

  it('is not cacheable', async () => {
    const { app } = await boot();
    const res = await app.app.inject({
      method: 'GET',
      url: '/api/pairing',
      headers: { host: '127.0.0.1', authorization: `Bearer ${app.ctx.auth.token}` },
    });
    expect(res.headers['cache-control']).toBe('no-store');
  });

  it('draws a QR code once a remote address is active', async () => {
    const { app } = await boot();
    vi.spyOn(app.ctx.network, 'info').mockReturnValue({
      enabled: true,
      port: 7717,
      urls: [
        { kind: 'local', url: 'http://127.0.0.1:7717' },
        { kind: 'tailscale', url: 'http://pod-host.tailnet.example:7717' },
        { kind: 'tailscale', url: 'http://192.0.2.10:7717' },
        { kind: 'lan', url: 'http://192.0.2.20:7717' },
      ],
      tailscale: { detected: true, ip: '192.0.2.10', dnsName: 'pod-host.tailnet.example' },
    });
    const res = await app.call<PairingInfo>('GET', '/api/pairing');
    expect(res.body.links.map((l) => l.kind)).toEqual(['local', 'tailscale', 'tailscale', 'lan']);
    for (const link of res.body.links) {
      expect(new URL(link.url).hash).toBe(`#token=${app.ctx.auth.token}`);
    }
    expect(res.body.qrDataUrl).toMatch(/^data:image\/png;base64,/);
    const png = Buffer.from(res.body.qrDataUrl!.split(',')[1]!, 'base64');
    expect(png.subarray(1, 4).toString('latin1')).toBe('PNG');
  });

  it('prefers https, then the Tailscale name, then the Tailscale address, then the LAN', () => {
    const local = { kind: 'local' as const, url: 'http://127.0.0.1:7717/#token=x' };
    const https = { kind: 'tailscale' as const, url: 'https://pod-host.tailnet.example/#token=x' };
    const name = { kind: 'tailscale' as const, url: 'http://pod-host.tailnet.example:7717/#token=x' };
    const ip = { kind: 'tailscale' as const, url: 'http://192.0.2.10:7717/#token=x' };
    const lan = { kind: 'lan' as const, url: 'http://192.0.2.20:7717/#token=x' };
    expect(bestRemoteLink([local, lan, ip, name, https])).toBe(https);
    expect(bestRemoteLink([local, lan, ip, name])).toBe(name);
    expect(bestRemoteLink([local, lan, ip])).toBe(ip);
    expect(bestRemoteLink([lan, local])).toBe(lan);
    expect(bestRemoteLink([local])).toBeNull();
    expect(bestRemoteLink([])).toBeNull();
  });

  it('rotates the token and returns links for the new one', async () => {
    const { app } = await boot();
    const before = await app.call<PairingInfo>('GET', '/api/pairing');
    const oldToken = app.ctx.auth.token;

    const res = await app.call<PairingInfo>('POST', '/api/pairing/rotate');
    expect(res.status).toBe(200);
    const newToken = app.ctx.auth.token;
    expect(newToken).not.toBe(oldToken);
    expect(newToken).toMatch(/^[a-f0-9]{64}$/);
    expect(new URL(res.body.links[0]!.url).hash).toBe(`#token=${newToken}`);
    expect(res.body.tokenPreview).not.toBe(before.body.tokenPreview);
    expect(res.body.rotatedAt).toBeGreaterThanOrEqual(before.body.rotatedAt);

    const stale = await app.app.inject({
      method: 'GET',
      url: '/api/pairing',
      headers: { host: '127.0.0.1', authorization: `Bearer ${oldToken}` },
    });
    expect(stale.statusCode).toBe(401);
    const fresh = await app.call<PairingInfo>('GET', '/api/pairing');
    expect(fresh.status).toBe(200);
  });
});

describe('fs/dirs', () => {
  /** A fake home with repositories, plain folders, hidden entries and links. */
  function makeHome(): { home: string; outside: string } {
    const home = tempDir('pod-home-');
    const outside = tempDir('pod-outside-');
    fs.mkdirSync(path.join(outside, 'secrets'));
    for (const dir of ['alpha', 'Beta/.git', 'zeta-repo', '.hidden', 'gamma/nested']) {
      fs.mkdirSync(path.join(home, dir), { recursive: true });
    }
    // A linked worktree marks itself with a `.git` file rather than a folder.
    fs.writeFileSync(path.join(home, 'zeta-repo', '.git'), 'gitdir: elsewhere\n');
    fs.writeFileSync(path.join(home, 'file.txt'), 'not a folder\n');
    fs.symlinkSync(outside, path.join(home, 'escape'));
    fs.symlinkSync(path.join(home, 'alpha'), path.join(home, 'inner-link'));
    fs.symlinkSync(path.join(home, 'missing'), path.join(home, 'dangling'));
    return { home, outside };
  }

  const dirsUrl = (p?: string) => (p === undefined ? '/api/fs/dirs' : `/api/fs/dirs?path=${encodeURIComponent(p)}`);

  it('lists the home directory by default: repositories first, hidden and foreign entries left out', async () => {
    const { home } = makeHome();
    const { app } = await boot(createSystemModule({ homeDir: home }));
    const res = await app.call<DirsBody>('GET', dirsUrl());
    expect(res.status).toBe(200);
    expect(res.body.path).toBe(home);
    expect(res.body.parent).toBeNull();
    expect(res.body.dirs).toEqual([
      { name: 'Beta', path: path.join(home, 'Beta'), isGitRepo: true },
      { name: 'zeta-repo', path: path.join(home, 'zeta-repo'), isGitRepo: true },
      { name: 'alpha', path: path.join(home, 'alpha'), isGitRepo: false },
      { name: 'gamma', path: path.join(home, 'gamma'), isGitRepo: false },
      { name: 'inner-link', path: path.join(home, 'inner-link'), isGitRepo: false },
    ]);
  });

  it('descends into a folder and reports its parent', async () => {
    const { home } = makeHome();
    const { app } = await boot(createSystemModule({ homeDir: home }));
    for (const requested of [path.join(home, 'gamma'), '~/gamma', 'gamma']) {
      const res = await app.call<DirsBody>('GET', dirsUrl(requested));
      expect(res.status, requested).toBe(200);
      expect(res.body.path).toBe(path.join(home, 'gamma'));
      expect(res.body.parent).toBe(home);
      expect(res.body.dirs.map((d) => d.name)).toEqual(['nested']);
    }
    const tilde = await app.call<DirsBody>('GET', dirsUrl('~'));
    expect(tilde.body.path).toBe(home);
    expect(tilde.body.parent).toBeNull();
  });

  it('refuses anything outside home, symlinks included', async () => {
    const { home, outside } = makeHome();
    const { app } = await boot(createSystemModule({ homeDir: home }));
    const refused = [
      path.join(home, 'escape'),
      path.join(home, 'escape', 'secrets'),
      outside,
      '/',
      path.dirname(home),
      path.join(home, '..'),
      '../',
      '~/../',
    ];
    for (const requested of refused) {
      const res = await app.call<ErrorBody>('GET', dirsUrl(requested));
      expect(res.status, requested).toBe(403);
      expect(res.body.error.code).toBe('path_outside_home');
    }
  });

  it('accepts home spelled through a symlink', async () => {
    const { home } = makeHome();
    const alias = path.join(tempDir('pod-alias-'), 'home-link');
    fs.symlinkSync(home, alias);
    const { app } = await boot(createSystemModule({ homeDir: alias }));
    const res = await app.call<DirsBody>('GET', dirsUrl(path.join(alias, 'gamma')));
    expect(res.status).toBe(200);
    expect(res.body.path).toBe(path.join(home, 'gamma'));
    expect(res.body.parent).toBe(home);
  });

  it('answers 404 for a missing folder and 400 for a file', async () => {
    const { home } = makeHome();
    const { app } = await boot(createSystemModule({ homeDir: home }));
    expect((await app.call('GET', dirsUrl(path.join(home, 'nope')))).status).toBe(404);
    expect((await app.call('GET', dirsUrl(path.join(home, 'file.txt')))).status).toBe(400);
  });

  it.skipIf(process.getuid?.() === 0)('skips folders it cannot read', async () => {
    const { home } = makeHome();
    fs.mkdirSync(path.join(home, 'locked'));
    fs.chmodSync(path.join(home, 'locked'), 0o000);
    const { app } = await boot(createSystemModule({ homeDir: home }));
    const res = await app.call<DirsBody>('GET', dirsUrl());
    expect(res.status).toBe(200);
    expect(res.body.dirs.map((d) => d.name)).not.toContain('locked');
    expect(res.body.dirs.map((d) => d.name)).toContain('alpha');
  });
});

describe('ports', () => {
  // `lsof +c 0 -nP -iTCP -sTCP:LISTEN -Fpcn` on macOS, process ids renumbered.
  const LISTENERS = [
    'p410',
    'cControlCenter',
    'f9',
    'n*:7000',
    'f10',
    'n*:7000',
    'f11',
    'n*:5000',
    'f12',
    'n*:5000',
    'p512',
    'cGoogle Chrome Helper',
    'f546',
    'n127.0.0.1:55955',
    'p620',
    'cnode',
    'f23',
    'n127.0.0.1:5173',
    'f24',
    'n[::1]:5173',
    'p731',
    'cpostgres',
    'f7',
    'n[::1]:5432',
    'f8',
    'n*:5432',
    'p802',
    'cnode',
    'f31',
    'n127.0.0.1:4100',
    'p915',
    'cpython3.12',
    'f4',
    'n127.0.0.1:8000',
    'f5',
    'n127.0.0.1:8000->127.0.0.1:61000',
    '',
  ].join('\n');

  it('parses lsof field output into one entry per process and port', () => {
    expect(parseLsofListeners(LISTENERS)).toEqual([
      { pid: 802, process: 'node', address: '127.0.0.1', port: 4100 },
      { pid: 410, process: 'ControlCenter', address: '*', port: 5000 },
      { pid: 620, process: 'node', address: '127.0.0.1', port: 5173 },
      { pid: 731, process: 'postgres', address: '*', port: 5432 },
      { pid: 410, process: 'ControlCenter', address: '*', port: 7000 },
      { pid: 915, process: 'python3.12', address: '127.0.0.1', port: 8000 },
      { pid: 512, process: 'Google Chrome Helper', address: '127.0.0.1', port: 55955 },
    ]);
  });

  it('survives empty and malformed output', () => {
    expect(parseLsofListeners('')).toEqual([]);
    expect(parseLsofListeners('garbage\nn*:80\npabc\nn*:81\np7\nnno-port\nn*:99999\nn*:http\n')).toEqual([]);
  });

  it('parses working directories and matches the deepest workspace', () => {
    const cwds = parseLsofCwds('p620\nfcwd\nn/work/app/packages/web\np915\nfcwd\nn/srv/other\np999\nfcwd\nn/proc/999/cwd (readlink: Permission denied)\n');
    expect([...cwds]).toEqual([
      [620, '/work/app/packages/web'],
      [915, '/srv/other'],
    ]);
    const roots = [
      { id: 'wsp_main', path: '/work/app' },
      { id: 'wsp_nested', path: '/work/app/packages' },
      { id: 'wsp_sibling', path: '/work/app-two' },
    ];
    expect(owningWorkspace('/work/app/packages/web', roots)).toBe('wsp_nested');
    expect(owningWorkspace('/work/app', roots)).toBe('wsp_main');
    expect(owningWorkspace('/work/app-two-more', roots)).toBeNull();
    expect(owningWorkspace('/srv/other', roots)).toBeNull();
  });

  function workspace(id: string, dir: string): Workspace {
    return {
      id,
      projectId: 'prj_test',
      name: 'main',
      kind: 'main',
      path: dir,
      branch: 'main',
      baseBranch: null,
      createdAt: 1,
      archivedAt: null,
      git: null,
      setup: { state: 'none' },
    };
  }

  it('serves the list without Pod itself, tags the owning workspace and caches the scan', async () => {
    const repo = tempDir('pod-ws-');
    fs.mkdirSync(path.join(repo, 'web'));
    const calls: string[][] = [];
    const lsof = async (args: string[]) => {
      calls.push(args);
      if (args.includes('cwd')) return `p620\nfcwd\nn${path.join(repo, 'web')}\np915\nfcwd\nn/srv/other\n`;
      return LISTENERS;
    };
    const { app } = await boot(createSystemModule({ lsof }));
    app.ctx.config.port = 4100;
    app.ctx.db.workspaces.upsert(workspace('wsp_one', repo));

    const res = await app.call<ListeningPort[]>('GET', '/api/ports');
    expect(res.status).toBe(200);
    expect(res.body.map((p) => p.port)).toEqual([5000, 5173, 5432, 7000, 8000, 55955]);
    expect(res.body.find((p) => p.port === 5173)).toEqual({
      port: 5173,
      process: 'node',
      pid: 620,
      address: '127.0.0.1',
      workspaceId: 'wsp_one',
    });
    expect(res.body.find((p) => p.port === 8000)?.workspaceId).toBeNull();
    expect(res.body.find((p) => p.port === 5432)?.address).toBe('*');

    expect(calls).toHaveLength(2);
    expect(calls[0]).toEqual(['+c', '0', '-nP', '-iTCP', '-sTCP:LISTEN', '-Fpcn']);
    expect(calls[1]).toEqual(['-a', '-d', 'cwd', '-Fpn', '-p', '410,620,731,915,512']);

    await app.call('GET', '/api/ports');
    expect(calls).toHaveLength(2);
  });

  it('answers with an empty list when lsof fails', async () => {
    const { app } = await boot(
      createSystemModule({
        lsof: async () => {
          throw new Error('Program not found: lsof');
        },
      }),
    );
    const res = await app.call<ListeningPort[]>('GET', '/api/ports');
    expect(res.status).toBe(200);
    expect(res.body).toEqual([]);
  });

  it('keeps the list when only the working directory lookup fails', async () => {
    const { app } = await boot(
      createSystemModule({
        lsof: async (args) => {
          if (args.includes('cwd')) throw new Error('lsof: permission denied');
          return LISTENERS;
        },
      }),
    );
    app.ctx.db.workspaces.upsert(workspace('wsp_one', tempDir('pod-ws-')));
    const res = await app.call<ListeningPort[]>('GET', '/api/ports');
    expect(res.body.length).toBeGreaterThan(0);
    expect(res.body.every((p) => p.workspaceId === null)).toBe(true);
  });

  it.skipIf(process.platform === 'win32')('runs the real lsof without failing', async () => {
    const { app } = await boot();
    const res = await app.call<ListeningPort[]>('GET', '/api/ports');
    expect(res.status).toBe(200);
    expect(Array.isArray(res.body)).toBe(true);
    for (const entry of res.body) {
      expect(entry.port).toBeGreaterThan(0);
      expect(typeof entry.process).toBe('string');
    }
  });
});

describe('the system theme', () => {
  it('is a valid theme setting', async () => {
    const { app } = await boot();
    const res = await app.call<Settings>('PATCH', '/api/settings', { theme: 'system' });
    expect(res.status).toBe(200);
    expect(res.body.theme).toBe('system');
  });
});
