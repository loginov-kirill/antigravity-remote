import { describe, expect, it } from 'vitest';
import { DEFAULT_SETTINGS, type Settings } from '@pod/protocol';
import {
  applySettingsPatch,
  clampSessionsPerProject,
  isSafeBranchPrefix,
  isWebhookUrl,
  modelDefaultsPatch,
  notifyOnPatch,
  revertSettingsPatch,
  sessionsPerProjectPatch,
  textSettingPatch,
  togglePatch,
} from './settings.ts';

const settings: Settings = { ...DEFAULT_SETTINGS, notifyOn: { ...DEFAULT_SETTINGS.notifyOn } };

describe('sessions per project', () => {
  it('clamps to 1..10 and rounds', () => {
    expect(clampSessionsPerProject(0)).toBe(1);
    expect(clampSessionsPerProject(-4)).toBe(1);
    expect(clampSessionsPerProject(11)).toBe(10);
    expect(clampSessionsPerProject(3.6)).toBe(4);
    expect(clampSessionsPerProject(Number.NaN)).toBe(1);
  });

  it('builds a patch only for a real change', () => {
    expect(sessionsPerProjectPatch(2, 3)).toEqual({ sidebarSessionsPerProject: 3 });
    expect(sessionsPerProjectPatch(2, 2)).toBeNull();
    expect(sessionsPerProjectPatch(10, 11)).toBeNull();
    expect(sessionsPerProjectPatch(1, 0)).toBeNull();
  });
});

describe('togglePatch', () => {
  it('sends one key and skips a no-op', () => {
    expect(togglePatch(settings, 'remoteAccess', true)).toEqual({ remoteAccess: true });
    expect(togglePatch(settings, 'remoteAccess', false)).toBeNull();
    expect(togglePatch(settings, 'listCheckboxes', false)).toEqual({ listCheckboxes: false });
  });
});

describe('notifyOnPatch', () => {
  it('sends the whole object with one flag changed', () => {
    expect(notifyOnPatch(settings.notifyOn, 'completed', false)).toEqual({
      notifyOn: { waiting: true, completed: false, error: true },
    });
  });

  it('does not mutate the current value and skips a no-op', () => {
    const before = { ...settings.notifyOn };
    notifyOnPatch(settings.notifyOn, 'error', false);
    expect(settings.notifyOn).toEqual(before);
    expect(notifyOnPatch(settings.notifyOn, 'waiting', true)).toBeNull();
  });
});

describe('modelDefaultsPatch', () => {
  it('sends only what changed', () => {
    expect(modelDefaultsPatch(settings, { model: 'claude-opus-5-6', effort: null })).toEqual({
      defaultModel: 'claude-opus-5-6',
    });
    expect(modelDefaultsPatch(settings, { model: null, effort: 'high' })).toEqual({ defaultEffort: 'high' });
    expect(modelDefaultsPatch({ defaultModel: 'opus', defaultEffort: 'high' }, { model: null, effort: null })).toEqual({
      defaultModel: null,
      defaultEffort: null,
    });
    expect(modelDefaultsPatch(settings, { model: null, effort: null })).toBeNull();
  });
});

describe('textSettingPatch', () => {
  it('trims and skips unchanged values', () => {
    expect(textSettingPatch('worktreeRoot', `  ${settings.worktreeRoot} `, settings)).toEqual({
      ok: true,
      patch: null,
      value: settings.worktreeRoot,
    });
    expect(textSettingPatch('worktreeRoot', ' ~/code/trees ', settings)).toEqual({
      ok: true,
      patch: { worktreeRoot: '~/code/trees' },
      value: '~/code/trees',
    });
  });

  it('requires a rooted worktree folder', () => {
    expect(textSettingPatch('worktreeRoot', '', settings).ok).toBe(false);
    expect(textSettingPatch('worktreeRoot', 'relative/path', settings).ok).toBe(false);
    expect(textSettingPatch('worktreeRoot', '/srv/worktrees', settings).ok).toBe(true);
    expect(textSettingPatch('worktreeRoot', '~', settings).ok).toBe(true);
  });

  it('accepts an empty branch prefix and refuses unsafe ones', () => {
    expect(textSettingPatch('branchPrefix', '', settings)).toEqual({ ok: true, patch: { branchPrefix: '' }, value: '' });
    expect(textSettingPatch('branchPrefix', 'feature/', settings)).toMatchObject({
      ok: true,
      patch: { branchPrefix: 'feature/' },
    });
    for (const bad of ['-x/', '/x', '.x', 'a..b', 'a//b', 'a/.b', 'x.lock/', 'has space/', 'a~b']) {
      expect(isSafeBranchPrefix(bad), bad).toBe(false);
      expect(textSettingPatch('branchPrefix', bad, settings).ok, bad).toBe(false);
    }
  });

  it('accepts an empty webhook and only full http(s) addresses', () => {
    expect(textSettingPatch('notifyWebhookUrl', '   ', settings)).toEqual({ ok: true, patch: null, value: '' });
    expect(textSettingPatch('notifyWebhookUrl', 'https://hooks.example.com/pod', settings)).toMatchObject({
      ok: true,
      patch: { notifyWebhookUrl: 'https://hooks.example.com/pod' },
    });
    for (const bad of ['hooks.example.com', 'http:example.com', 'ftp://example.com', 'https://', 'https://a b.com']) {
      expect(isWebhookUrl(bad), bad).toBe(false);
      expect(textSettingPatch('notifyWebhookUrl', bad, settings).ok, bad).toBe(false);
    }
  });
});

describe('optimistic apply and revert', () => {
  it('applies a patch without touching the input', () => {
    const next = applySettingsPatch(settings, { theme: 'light', lanAccess: true });
    expect(next.theme).toBe('light');
    expect(next.lanAccess).toBe(true);
    expect(settings.theme).toBe('dark');
  });

  it('restores the fields of a refused patch', () => {
    const patch = { theme: 'light' as const, notifyOn: { waiting: false, completed: true, error: true } };
    const optimistic = applySettingsPatch(settings, patch);
    expect(revertSettingsPatch(optimistic, settings, patch)).toEqual(settings);
  });

  it('keeps a newer value of the same field', () => {
    const patch = { sidebarSessionsPerProject: 4 };
    const optimistic = applySettingsPatch(settings, patch);
    const newer = { ...optimistic, sidebarSessionsPerProject: 5, theme: 'light' as const };
    const reverted = revertSettingsPatch(newer, settings, patch);
    expect(reverted).toBe(newer);
    expect(reverted.sidebarSessionsPerProject).toBe(5);
  });

  it('reverts one field and leaves unrelated changes alone', () => {
    const patch = { worktreeByDefault: true };
    const optimistic = applySettingsPatch(settings, patch);
    const withOther = { ...optimistic, theme: 'light' as const };
    const reverted = revertSettingsPatch(withOther, settings, patch);
    expect(reverted.worktreeByDefault).toBe(false);
    expect(reverted.theme).toBe('light');
  });
});
