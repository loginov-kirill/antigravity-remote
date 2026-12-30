import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { FileContent, FileEntry, Workspace } from '@pod/protocol';
import { filesModule } from '../src/modules/files/index.ts';
import { matchTier, rankFiles } from '../src/modules/files/search.ts';
import { run } from '../src/util/exec.ts';
import { createTempRepo, createTestApp, type TestApp } from './helpers.ts';

type ErrorBody = { error: { code: string; message: string } };

const WS = 'wsp_files';
// The smallest valid PNG: one transparent pixel.
const PNG_BASE64 =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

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
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

function write(root: string, relative: string, content: string | Buffer = ''): void {
  const full = path.join(root, relative);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, content);
}

/** Boots the files module with one workspace rooted at `root`. */
async function boot(root: string): Promise<TestApp> {
  const app = await createTestApp([filesModule]);
  t = app;
  const workspace: Workspace = {
    id: WS,
    projectId: 'prj_files',
    name: 'main',
    kind: 'main',
    path: root,
    branch: 'main',
    baseBranch: null,
    createdAt: 1,
    archivedAt: null,
    git: null,
    setup: { state: 'none' },
  };
  app.ctx.db.workspaces.upsert(workspace);
  return app;
}

async function repo(files: Record<string, string>): Promise<string> {
  const dir = await createTempRepo(files);
  tempDirs.push(dir);
  return dir;
}

const q = (params: Record<string, string | number>) =>
  Object.entries(params)
    .map(([key, value]) => `${key}=${encodeURIComponent(String(value))}`)
    .join('&');
const listUrl = (dir?: string) => `/api/workspaces/${WS}/files${dir === undefined ? '' : `?${q({ dir })}`}`;
const searchUrl = (params: Record<string, string | number>) => `/api/workspaces/${WS}/files/search?${q(params)}`;
const fileUrl = (file: string) => `/api/workspaces/${WS}/file?${q({ path: file })}`;
const putUrl = `/api/workspaces/${WS}/file`;

describe('files list', () => {
  async function sampleRepo(): Promise<string> {
    const root = await repo({
      'README.md': '# sample\n',
      '.gitignore': 'node_modules/\n*.log\ndist/\n',
      'src/app.ts': 'export {};\n',
      'src/Zebra.ts': 'export {};\n',
      'src/apple.ts': 'export {};\n',
      'Docs/guide.md': '# guide\n',
    });
    write(root, 'node_modules/pkg/index.js', 'module.exports = 1;\n');
    write(root, 'dist/out.js', '1;\n');
    write(root, 'debug.log', 'noise\n');
    write(root, 'notes.txt', 'untracked but not ignored\n');
    return root;
  }

  it('lists one level: folders first, case-insensitive, without .git, with ignored flags', async () => {
    const app = await boot(await sampleRepo());
    const res = await app.call<FileEntry[]>('GET', listUrl());
    expect(res.status).toBe(200);
    expect(res.body.map((e) => `${e.type}:${e.name}`)).toEqual([
      'dir:dist',
      'dir:Docs',
      'dir:node_modules',
      'dir:src',
      'file:.gitignore',
      'file:debug.log',
      'file:notes.txt',
      'file:README.md',
    ]);
    expect(res.body.filter((e) => e.ignored).map((e) => e.name)).toEqual(['dist', 'node_modules', 'debug.log']);
    const readme = res.body.find((e) => e.name === 'README.md')!;
    expect(readme).toEqual({ name: 'README.md', path: 'README.md', type: 'file', size: 9, ignored: false });
    expect(res.body.find((e) => e.name === 'src')).toMatchObject({ path: 'src', type: 'dir', size: 0 });
  });

  it('is not thrown off by names that look like git pathspec magic', async () => {
    const root = await sampleRepo();
    write(root, ':!odd.log', 'x');
    write(root, ':(top)odd.txt', 'x');
    const app = await boot(root);
    const res = await app.call<FileEntry[]>('GET', listUrl());
    expect(res.status).toBe(200);
    expect(res.body.filter((e) => e.ignored).map((e) => e.name)).toEqual(['dist', 'node_modules', ':!odd.log', 'debug.log']);
    expect(res.body.find((e) => e.name === ':(top)odd.txt')?.ignored).toBe(false);
  });

  it('lists a subfolder with workspace-relative paths', async () => {
    const app = await boot(await sampleRepo());
    for (const dir of ['src', 'src/', '/src', './src']) {
      const res = await app.call<FileEntry[]>('GET', listUrl(dir));
      expect(res.status, dir).toBe(200);
      expect(res.body.map((e) => e.path)).toEqual(['src/app.ts', 'src/apple.ts', 'src/Zebra.ts']);
      expect(res.body.every((e) => !e.ignored)).toBe(true);
    }
  });

  it('marks everything below an ignored folder as ignored', async () => {
    const app = await boot(await sampleRepo());
    const res = await app.call<FileEntry[]>('GET', listUrl('node_modules'));
    expect(res.body).toEqual([{ name: 'pkg', path: 'node_modules/pkg', type: 'dir', size: 0, ignored: true }]);
  });

  it('reports no ignored entries outside a git repository', async () => {
    const root = tempDir('pod-plain-');
    write(root, '.gitignore', '*.log\n');
    write(root, 'debug.log', 'x');
    write(root, 'lib/a.ts', 'x');
    const app = await boot(root);
    const res = await app.call<FileEntry[]>('GET', listUrl());
    expect(res.status).toBe(200);
    expect(res.body.map((e) => e.name)).toEqual(['lib', '.gitignore', 'debug.log']);
    expect(res.body.some((e) => e.ignored)).toBe(false);
  });

  it('reports symlinks as symlinks and never follows one out of the workspace', async () => {
    const root = await sampleRepo();
    const outside = tempDir('pod-outside-');
    write(outside, 'secret.txt', 'top secret\n');
    fs.symlinkSync(outside, path.join(root, 'link-out'));
    fs.symlinkSync(path.join(outside, 'secret.txt'), path.join(root, 'link-file-out'));
    fs.symlinkSync(path.join(root, 'README.md'), path.join(root, 'link-in'));
    fs.symlinkSync(path.join(root, 'src'), path.join(root, 'link-dir-in'));
    const app = await boot(root);

    const res = await app.call<FileEntry[]>('GET', listUrl());
    const links = res.body.filter((e) => e.name.startsWith('link-'));
    expect(links.map((e) => `${e.type}:${e.name}:${e.size}`)).toEqual([
      'symlink:link-dir-in:0',
      'symlink:link-file-out:0',
      'symlink:link-in:9',
      'symlink:link-out:0',
    ]);

    for (const url of [listUrl('link-out'), fileUrl('link-out/secret.txt'), fileUrl('link-file-out')]) {
      const refused = await app.call<ErrorBody>('GET', url);
      expect(refused.status, url).toBe(403);
      expect(refused.body.error.code).toBe('path_outside_workspace');
    }

    // A link that stays inside works, and its children are named by where they really are.
    const inside = await app.call<FileEntry[]>('GET', listUrl('link-dir-in'));
    expect(inside.status).toBe(200);
    expect(inside.body.map((e) => e.path)).toEqual(['src/app.ts', 'src/apple.ts', 'src/Zebra.ts']);
    const viaLink = await app.call<FileContent>('GET', fileUrl('link-in'));
    expect(viaLink.body).toMatchObject({ path: 'link-in', content: '# sample\n' });
  });

  it('rejects path traversal, the .git folder, missing folders and files', async () => {
    const app = await boot(await sampleRepo());
    for (const dir of ['..', '../', 'src/../..', '/../../etc']) {
      expect((await app.call('GET', listUrl(dir))).status, dir).toBe(403);
    }
    for (const dir of ['.git', '.git/objects', '.GIT']) {
      const res = await app.call<ErrorBody>('GET', listUrl(dir));
      expect(res.status, dir).toBe(403);
      expect(res.body.error.code).toBe('git_dir_hidden');
    }
    expect((await app.call('GET', listUrl('nope'))).status).toBe(404);
    expect((await app.call('GET', listUrl('README.md'))).status).toBe(400);
    expect((await app.call('GET', '/api/workspaces/wsp_unknown/files')).status).toBe(404);
  });
});

describe('files search', () => {
  it('ranks exact names, then prefixes, then looser matches, shorter paths first', () => {
    const files = [
      'README.md',
      'packages/core/src/index.ts',
      'src/index.ts',
      'web/index.tsx',
      'src/reindex.ts',
      'index.ts.d/readme.md',
      'src/in/dex/thing.ts',
      'src/app.ts',
    ];
    expect(rankFiles(files, 'index.ts')).toEqual([
      'src/index.ts',
      'packages/core/src/index.ts',
      'web/index.tsx',
      'src/reindex.ts',
      'index.ts.d/readme.md',
      'src/in/dex/thing.ts',
    ]);
    // Case does not matter, and a query with a slash matches against the whole path.
    expect(rankFiles(files, 'INDEX.TS')[0]).toBe('src/index.ts');
    expect(rankFiles(files, 'src/app')).toEqual(['src/app.ts']);
    expect(rankFiles(files, 'zzz')).toEqual([]);
    expect(rankFiles(files, '   ')).toEqual([]);
  });

  it('assigns the documented tiers', () => {
    expect(matchTier('src/app.ts', 'app.ts')).toBe(0);
    expect(matchTier('src/app.ts', 'app')).toBe(1);
    expect(matchTier('src/webapp.ts', 'app')).toBe(2);
    expect(matchTier('app/main.ts', 'app')).toBe(3);
    expect(matchTier('a/p/main.py', 'app')).toBe(4);
    expect(matchTier('src/main.ts', 'app')).toBe(-1);
  });

  async function searchRepo(): Promise<string> {
    const root = await repo({
      '.gitignore': 'node_modules/\n*.log\n',
      'README.md': '# sample\n',
      'src/index.ts': 'export {};\n',
      'src/indexer.ts': 'export {};\n',
      'src/zzdeleted.ts': 'export {};\n',
      'packages/core/src/index.ts': 'export {};\n',
      'docs/reindex-guide.md': '# guide\n',
    });
    write(root, 'node_modules/pkg/index.ts', 'ignored\n');
    write(root, 'index.log', 'ignored\n');
    write(root, 'scratch/index.txt', 'untracked\n');
    // Still in the index, no longer on disk.
    fs.rmSync(path.join(root, 'src/zzdeleted.ts'));
    return root;
  }

  it('searches tracked and untracked files, leaving out ignored and deleted ones', async () => {
    const app = await boot(await searchRepo());
    const res = await app.call<FileEntry[]>('GET', searchUrl({ q: 'index' }));
    expect(res.status).toBe(200);
    expect(res.body.map((e) => e.path)).toEqual([
      'src/index.ts',
      'src/indexer.ts',
      'scratch/index.txt',
      'packages/core/src/index.ts',
      'docs/reindex-guide.md',
    ]);
    expect(res.body[0]).toEqual({ name: 'index.ts', path: 'src/index.ts', type: 'file', size: 11, ignored: false });

    // Both exact names come before the file that only matches letter by letter.
    const exact = await app.call<FileEntry[]>('GET', searchUrl({ q: 'index.ts' }));
    expect(exact.body.map((e) => e.path)).toEqual(['src/index.ts', 'packages/core/src/index.ts', 'src/indexer.ts']);

    const gone = await app.call<FileEntry[]>('GET', searchUrl({ q: 'zzdeleted' }));
    expect(gone.body).toEqual([]);
  });

  it('honours the limit', async () => {
    const app = await boot(await searchRepo());
    const two = await app.call<FileEntry[]>('GET', searchUrl({ q: 'index', limit: 2 }));
    expect(two.body.map((e) => e.path)).toEqual(['src/index.ts', 'src/indexer.ts']);
    const clamped = await app.call<FileEntry[]>('GET', searchUrl({ q: 'index', limit: 0 }));
    expect(clamped.body).toHaveLength(1);
  });

  it('returns the most recently modified files for an empty query', async () => {
    const root = await searchRepo();
    const stamp = (relative: string, secondsAgo: number) => {
      const when = new Date(Date.now() - secondsAgo * 1000);
      fs.utimesSync(path.join(root, relative), when, when);
    };
    stamp('.gitignore', 900);
    stamp('README.md', 500);
    stamp('src/index.ts', 100);
    stamp('src/indexer.ts', 800);
    stamp('packages/core/src/index.ts', 300);
    stamp('docs/reindex-guide.md', 700);
    stamp('scratch/index.txt', 10);
    const app = await boot(root);
    const res = await app.call<FileEntry[]>('GET', searchUrl({ q: '', limit: 4 }));
    expect(res.body.map((e) => e.path)).toEqual([
      'scratch/index.txt',
      'src/index.ts',
      'packages/core/src/index.ts',
      'README.md',
    ]);
  });

  it('walks a folder that is not a repository, skipping heavy folders', async () => {
    const root = tempDir('pod-plain-');
    write(root, 'main.py', 'x');
    write(root, 'lib/helper_main.py', 'x');
    write(root, 'node_modules/pkg/main.js', 'x');
    write(root, '.git/main', 'x');
    write(root, 'dist/main.js', 'x');
    const app = await boot(root);
    const res = await app.call<FileEntry[]>('GET', searchUrl({ q: 'main' }));
    expect(res.body.map((e) => e.path)).toEqual(['main.py', 'lib/helper_main.py']);
  });

  it('sees a file right after it was written through the API', async () => {
    const app = await boot(await searchRepo());
    expect((await app.call<FileEntry[]>('GET', searchUrl({ q: 'brand-new' }))).body).toEqual([]);
    await app.call('PUT', putUrl, { path: 'src/brand-new.ts', content: 'export {};\n' });
    const res = await app.call<FileEntry[]>('GET', searchUrl({ q: 'brand-new' }));
    expect(res.body.map((e) => e.path)).toEqual(['src/brand-new.ts']);
  });
});

describe('file read', () => {
  it('reads text as utf8 with a media type from the extension', async () => {
    const root = await repo({ 'src/app.ts': 'const greeting = "hi";\n', 'notes': 'plain\n', 'data.json': '{}\n' });
    const app = await boot(root);
    const res = await app.call<FileContent>('GET', fileUrl('src/app.ts'));
    expect(res.status).toBe(200);
    expect(res.body).toEqual({
      path: 'src/app.ts',
      content: 'const greeting = "hi";\n',
      encoding: 'utf8',
      mediaType: 'text/typescript',
      size: 23,
      truncated: false,
      mtime: Math.floor(fs.statSync(path.join(root, 'src/app.ts')).mtimeMs),
    });
    expect((await app.call<FileContent>('GET', fileUrl('notes'))).body.mediaType).toBe('text/plain');
    expect((await app.call<FileContent>('GET', fileUrl('data.json'))).body.mediaType).toBe('application/json');
    // The same file through a path that needs normalizing.
    expect((await app.call<FileContent>('GET', fileUrl('/src/../src/app.ts'))).body.path).toBe('src/app.ts');
  });

  it('reads an image as base64', async () => {
    const root = tempDir('pod-plain-');
    const png = Buffer.from(PNG_BASE64, 'base64');
    write(root, 'img/pixel.PNG', png);
    write(root, 'img/logo.svg', '<svg xmlns="http://www.w3.org/2000/svg"/>');
    const app = await boot(root);
    const res = await app.call<FileContent>('GET', fileUrl('img/pixel.PNG'));
    expect(res.body).toMatchObject({
      content: PNG_BASE64,
      encoding: 'base64',
      mediaType: 'image/png',
      size: png.length,
      truncated: false,
    });
    const svg = await app.call<FileContent>('GET', fileUrl('img/logo.svg'));
    expect(svg.body).toMatchObject({ encoding: 'base64', mediaType: 'image/svg+xml' });
    expect(Buffer.from(svg.body.content!, 'base64').toString('utf8')).toContain('<svg');
  });

  it('does not send an image above the size limit', async () => {
    const root = tempDir('pod-plain-');
    write(root, 'huge.png', Buffer.alloc(5 * 1024 * 1024 + 1, 1));
    const app = await boot(root);
    const res = await app.call<FileContent>('GET', fileUrl('huge.png'));
    expect(res.body).toMatchObject({ content: null, encoding: null, mediaType: 'image/png', truncated: true });
    expect(res.body.size).toBe(5 * 1024 * 1024 + 1);
  });

  it('reports other binary content without sending it', async () => {
    const root = tempDir('pod-plain-');
    write(root, 'blob.bin', Buffer.from([0x7f, 0x45, 0x4c, 0x46, 0x00, 0x01, 0x02, 0x00]));
    write(root, 'archive.zip', Buffer.from([0x50, 0x4b, 0x03, 0x04, 0x00, 0x00]));
    const app = await boot(root);
    const res = await app.call<FileContent>('GET', fileUrl('blob.bin'));
    expect(res.body).toMatchObject({
      path: 'blob.bin',
      content: null,
      encoding: null,
      mediaType: 'application/octet-stream',
      size: 8,
      truncated: false,
    });
    expect((await app.call<FileContent>('GET', fileUrl('archive.zip'))).body).toMatchObject({
      content: null,
      mediaType: 'application/zip',
    });
  });

  it('truncates text above one megabyte without splitting a character', async () => {
    const root = tempDir('pod-plain-');
    const limit = 1024 * 1024;
    // The two-byte character straddles the limit.
    write(root, 'big.txt', Buffer.concat([Buffer.alloc(limit - 1, 'a'), Buffer.from('\u00e9tail of the file\n')]));
    write(root, 'exact.txt', Buffer.alloc(limit, 'b'));
    const app = await boot(root);
    const res = await app.call<FileContent>('GET', fileUrl('big.txt'));
    expect(res.body.truncated).toBe(true);
    expect(res.body.encoding).toBe('utf8');
    expect(res.body.size).toBe(limit - 1 + Buffer.byteLength('\u00e9tail of the file\n'));
    expect(res.body.content).toHaveLength(limit - 1);
    expect(res.body.content!.endsWith('a')).toBe(true);
    expect(res.body.content).not.toContain('\ufffd');

    const exact = await app.call<FileContent>('GET', fileUrl('exact.txt'));
    expect(exact.body.truncated).toBe(false);
    expect(exact.body.content).toHaveLength(limit);
  });

  it('answers 404 for a missing file, 400 for a folder or no path, 403 for traversal', async () => {
    const app = await boot(await repo({ 'src/app.ts': 'x\n' }));
    expect((await app.call('GET', fileUrl('src/nope.ts'))).status).toBe(404);
    expect((await app.call('GET', fileUrl('src/app.ts/child'))).status).toBe(404);
    const dir = await app.call<ErrorBody>('GET', fileUrl('src'));
    expect(dir.status).toBe(400);
    expect(dir.body.error.code).toBe('is_directory');
    expect((await app.call('GET', `/api/workspaces/${WS}/file`)).status).toBe(400);
    for (const file of ['../outside.txt', '../../etc/hosts', 'src/../../x', '/../x']) {
      const res = await app.call<ErrorBody>('GET', fileUrl(file));
      expect(res.status, file).toBe(403);
      expect(res.body.error.code).toBe('path_outside_workspace');
    }
    expect((await app.call('GET', '/api/workspaces/wsp_unknown/file?path=a')).status).toBe(404);
  });
});

describe('file write', () => {
  it('writes a new file, creating folders, and asks git for a fresh summary', async () => {
    const root = await repo({ 'README.md': '# sample\n' });
    const app = await boot(root);
    const refreshSummary = vi.fn(async () => {});
    app.ctx.services.git = { status: vi.fn(), diff: vi.fn(), refreshSummary };

    const res = await app.call<FileContent>('PUT', putUrl, {
      path: 'docs/deep/new-note.md',
      content: '# Caf\u00e9\n',
    });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({
      path: 'docs/deep/new-note.md',
      content: '# Caf\u00e9\n',
      encoding: 'utf8',
      mediaType: 'text/markdown',
      size: 8,
      truncated: false,
    });
    expect(fs.readFileSync(path.join(root, 'docs/deep/new-note.md'), 'utf8')).toBe('# Caf\u00e9\n');
    expect(refreshSummary).toHaveBeenCalledWith(WS);
    // No temporary file is left next to the result.
    expect(fs.readdirSync(path.join(root, 'docs/deep'))).toEqual(['new-note.md']);
  });

  it('still saves when the git service is missing or failing', async () => {
    const root = await repo({ 'README.md': '# sample\n' });
    const app = await boot(root);
    // No module registered `services.git`: the placeholder throws on use.
    const first = await app.call<FileContent>('PUT', putUrl, { path: 'a.txt', content: 'one' });
    expect(first.status).toBe(200);

    app.ctx.services.git = {
      status: vi.fn(),
      diff: vi.fn(),
      refreshSummary: vi.fn(async () => {
        throw new Error('git exploded');
      }),
    };
    const second = await app.call<FileContent>('PUT', putUrl, { path: 'a.txt', content: 'two' });
    expect(second.status).toBe(200);
    expect(fs.readFileSync(path.join(root, 'a.txt'), 'utf8')).toBe('two');
  });

  it('overwrites when the expected mtime still matches and keeps the file mode', async () => {
    const root = await repo({ 'run.sh': '#!/bin/sh\necho one\n' });
    fs.chmodSync(path.join(root, 'run.sh'), 0o755);
    const app = await boot(root);
    const opened = await app.call<FileContent>('GET', fileUrl('run.sh'));

    const res = await app.call<FileContent>('PUT', putUrl, {
      path: 'run.sh',
      content: '#!/bin/sh\necho two\n',
      expectedMtime: opened.body.mtime,
    });
    expect(res.status).toBe(200);
    expect(res.body.content).toBe('#!/bin/sh\necho two\n');
    expect(res.body.mtime).toBeGreaterThanOrEqual(opened.body.mtime);
    expect(fs.statSync(path.join(root, 'run.sh')).mode & 0o777).toBe(0o755);
  });

  it('refuses with 409 file_changed when the file on disk is newer', async () => {
    const root = await repo({ 'src/app.ts': 'original\n' });
    const app = await boot(root);
    const opened = await app.call<FileContent>('GET', fileUrl('src/app.ts'));

    // Somebody else, for example the agent, saves the file a little later.
    const later = new Date(opened.body.mtime + 5000);
    fs.writeFileSync(path.join(root, 'src/app.ts'), 'changed by the agent\n');
    fs.utimesSync(path.join(root, 'src/app.ts'), later, later);

    const res = await app.call<ErrorBody>('PUT', putUrl, {
      path: 'src/app.ts',
      content: 'my edit\n',
      expectedMtime: opened.body.mtime,
    });
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('file_changed');
    expect(fs.readFileSync(path.join(root, 'src/app.ts'), 'utf8')).toBe('changed by the agent\n');

    // Without the guard the caller chose to overwrite.
    const forced = await app.call<FileContent>('PUT', putUrl, { path: 'src/app.ts', content: 'my edit\n' });
    expect(forced.status).toBe(200);
    expect(fs.readFileSync(path.join(root, 'src/app.ts'), 'utf8')).toBe('my edit\n');
  });

  it('refuses to write inside .git', async () => {
    const root = await repo({ 'README.md': '# sample\n' });
    fs.symlinkSync(path.join(root, '.git'), path.join(root, 'innocent'));
    const app = await boot(root);
    const before = fs.readFileSync(path.join(root, '.git/config'), 'utf8');
    for (const target of ['.git/config', '.git/hooks/pre-commit', '.GIT/config', 'sub/.git/config', '.git', 'innocent/config']) {
      const res = await app.call<ErrorBody>('PUT', putUrl, { path: target, content: 'pwned\n' });
      expect(res.status, target).toBe(403);
      expect(res.body.error.code).toBe('git_dir_protected');
    }
    expect(fs.readFileSync(path.join(root, '.git/config'), 'utf8')).toBe(before);
    expect(fs.existsSync(path.join(root, '.git/hooks/pre-commit'))).toBe(false);
    expect(fs.existsSync(path.join(root, 'sub'))).toBe(false);
    // The repository still works.
    expect((await run('git', ['status', '--porcelain'], { cwd: root })).code).toBe(0);
  });

  it('refuses path traversal and symlinks that leave the workspace', async () => {
    const root = await repo({ 'README.md': '# sample\n' });
    const outside = tempDir('pod-outside-');
    write(outside, 'target.txt', 'untouched\n');
    fs.symlinkSync(outside, path.join(root, 'link-out'));
    fs.symlinkSync(path.join(outside, 'target.txt'), path.join(root, 'link-file'));
    fs.symlinkSync(path.join(outside, 'not-there.txt'), path.join(root, 'dangling'));
    const app = await boot(root);

    for (const target of ['../escape.txt', '../../escape.txt', 'a/../../escape.txt', 'link-out/new.txt', 'link-file']) {
      const res = await app.call<ErrorBody>('PUT', putUrl, { path: target, content: 'pwned\n' });
      expect(res.status, target).toBe(403);
      expect(res.body.error.code).toBe('path_outside_workspace');
    }
    expect(fs.readFileSync(path.join(outside, 'target.txt'), 'utf8')).toBe('untouched\n');
    expect(fs.readdirSync(outside)).toEqual(['target.txt']);
    expect(fs.existsSync(path.join(path.dirname(root), 'escape.txt'))).toBe(false);

    // A dangling link is replaced by the file, not followed to its target.
    const res = await app.call<FileContent>('PUT', putUrl, { path: 'dangling', content: 'safe\n' });
    expect(res.status).toBe(200);
    expect(fs.lstatSync(path.join(root, 'dangling')).isSymbolicLink()).toBe(false);
    expect(fs.readdirSync(outside)).toEqual(['target.txt']);
  });

  it('validates the body and the target', async () => {
    const app = await boot(await repo({ 'src/app.ts': 'x\n' }));
    const bad: unknown[] = [
      { path: 'a.txt' },
      { content: 'x' },
      { path: '', content: 'x' },
      { path: 'a.txt', content: 42 },
      { path: 'a.txt', content: 'x', expectedMtime: 'yesterday' },
      { path: 'a.txt', content: 'x', mode: '0777' },
    ];
    for (const body of bad) {
      expect((await app.call('PUT', putUrl, body)).status, JSON.stringify(body)).toBe(400);
    }
    const dir = await app.call<ErrorBody>('PUT', putUrl, { path: 'src', content: 'x' });
    expect(dir.status).toBe(400);
    expect(dir.body.error.code).toBe('is_directory');
    expect((await app.call('PUT', putUrl, { path: 'src/app.ts/child.txt', content: 'x' })).status).toBe(400);
    expect((await app.call('PUT', '/api/workspaces/wsp_unknown/file', { path: 'a', content: 'x' })).status).toBe(404);
  });
});
