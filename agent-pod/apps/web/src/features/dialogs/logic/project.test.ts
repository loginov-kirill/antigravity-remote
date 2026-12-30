import { describe, expect, it } from 'vitest';
import {
  breadcrumb,
  draftFromProject,
  folderName,
  normalizeCopyPath,
  parseCopyList,
  projectPatch,
} from './project.ts';

const project = {
  name: 'api',
  setupScript: 'npm install',
  checkCommand: 'npm test',
  copyOnCreate: ['.env', 'config/local.json'],
};

describe('normalizeCopyPath', () => {
  it('canonicalizes plain relative paths', () => {
    expect(normalizeCopyPath(' .env ')).toBe('.env');
    expect(normalizeCopyPath('./config//local.json')).toBe('config/local.json');
    expect(normalizeCopyPath('dir/')).toBe('dir');
  });

  it('refuses anything that could leave the checkout', () => {
    for (const bad of ['', '   ', '/etc/hosts', '~', '~/secrets', '../up', 'a/../../b', '.git', '.git/config', './.']) {
      expect(normalizeCopyPath(bad), bad).toBeNull();
    }
  });
});

describe('parseCopyList', () => {
  it('reads one path per line, skipping blanks and duplicates', () => {
    expect(parseCopyList('.env\n\n  config/local.json  \r\n./.env\n')).toEqual({
      paths: ['.env', 'config/local.json'],
      invalid: [],
    });
  });

  it('reports invalid lines as typed', () => {
    expect(parseCopyList('.env\n/abs/path\n../x')).toEqual({ paths: ['.env'], invalid: ['/abs/path', '../x'] });
  });
});

describe('projectPatch', () => {
  it('is empty when nothing changed', () => {
    expect(projectPatch(project, draftFromProject(project))).toEqual({ ok: true, patch: null });
  });

  it('holds only the changed fields', () => {
    const draft = { ...draftFromProject(project), name: '  API server ' };
    expect(projectPatch(project, draft)).toEqual({ ok: true, patch: { name: 'API server' } });
  });

  it('clears the setup script with null', () => {
    const draft = { ...draftFromProject(project), setupScript: '   ' };
    expect(projectPatch(project, draft)).toEqual({ ok: true, patch: { setupScript: null } });
  });

  it('treats a missing script and an empty field as the same', () => {
    const bare = { ...project, setupScript: null };
    expect(projectPatch(bare, draftFromProject(bare))).toEqual({ ok: true, patch: null });
  });

  it('clears the check command with null and keeps a changed one', () => {
    expect(projectPatch(project, { ...draftFromProject(project), checkCommand: '  ' })).toEqual({
      ok: true,
      patch: { checkCommand: null },
    });
    expect(projectPatch(project, { ...draftFromProject(project), checkCommand: ' npm run build ' })).toEqual({
      ok: true,
      patch: { checkCommand: 'npm run build' },
    });
  });

  it('sends the normalized copy list', () => {
    const draft = { ...draftFromProject(project), copyOnCreate: '.env\n./certs/\n.env' };
    expect(projectPatch(project, draft)).toEqual({ ok: true, patch: { copyOnCreate: ['.env', 'certs'] } });
  });

  it('refuses an empty name and a bad copy path', () => {
    expect(projectPatch(project, { ...draftFromProject(project), name: ' ' })).toMatchObject({
      ok: false,
      field: 'name',
    });
    const bad = projectPatch(project, { ...draftFromProject(project), copyOnCreate: '.env\n/abs\n../x' });
    expect(bad).toEqual({
      ok: false,
      field: 'copyOnCreate',
      error: 'Not a relative path inside the project: /abs (and 1 more)',
    });
  });
});

describe('folderName', () => {
  it('takes the last segment', () => {
    expect(folderName('/home/dev/code/api')).toBe('api');
    expect(folderName('/home/dev/code/api/')).toBe('api');
    expect(folderName('~/code/web app')).toBe('web app');
    expect(folderName('/')).toBe('');
    expect(folderName('')).toBe('');
  });
});

describe('breadcrumb', () => {
  it('collapses the home directory to ~', () => {
    expect(breadcrumb('/home/dev/code/api', '/home/dev')).toEqual([
      { label: '~', path: '/home/dev' },
      { label: 'code', path: '/home/dev/code' },
      { label: 'api', path: '/home/dev/code/api' },
    ]);
    expect(breadcrumb('/home/dev/', '/home/dev')).toEqual([{ label: '~', path: '/home/dev' }]);
  });

  it('does not mistake a sibling folder for the home directory', () => {
    expect(breadcrumb('/home/developer/x', '/home/dev').map((c) => c.label)).toEqual(['/', 'home', 'developer', 'x']);
  });

  it('falls back to the full trail when the home directory is unknown', () => {
    expect(breadcrumb('/srv/app', null)).toEqual([
      { label: '/', path: '/' },
      { label: 'srv', path: '/srv' },
      { label: 'app', path: '/srv/app' },
    ]);
  });
});
