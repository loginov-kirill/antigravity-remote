import { describe, expect, it } from 'vitest';
import type { ImportableSession } from '@pod/protocol';
import { filterImportable, importableTitle } from './importable.ts';

const item = (id: string, over: Partial<ImportableSession> = {}): ImportableSession => ({
  claudeSessionId: id,
  cwd: '/work/app',
  summary: '',
  firstPrompt: null,
  gitBranch: null,
  lastModified: 0,
  ...over,
});

describe('importableTitle', () => {
  it('prefers the summary, then the first prompt', () => {
    expect(importableTitle(item('a', { summary: ' Fix login ', firstPrompt: 'why does login fail' }))).toBe('Fix login');
    expect(importableTitle(item('a', { summary: '  ', firstPrompt: ' why does login fail ' }))).toBe('why does login fail');
    expect(importableTitle(item('a'))).toBe('Untitled conversation');
  });
});

describe('filterImportable', () => {
  const items = [
    item('old', { summary: 'Refactor billing', gitBranch: 'main', lastModified: 10 }),
    item('new', { summary: 'Fix login redirect', gitBranch: 'fix/login', lastModified: 30 }),
    item('mid', { firstPrompt: 'Add a BILLING export', lastModified: 20 }),
  ];

  it('sorts newest first without touching the input', () => {
    expect(filterImportable(items, '').map((i) => i.claudeSessionId)).toEqual(['new', 'mid', 'old']);
    expect(items.map((i) => i.claudeSessionId)).toEqual(['old', 'new', 'mid']);
  });

  it('matches summary, first prompt and branch, ignoring case', () => {
    expect(filterImportable(items, ' billing ').map((i) => i.claudeSessionId)).toEqual(['mid', 'old']);
    expect(filterImportable(items, 'FIX/').map((i) => i.claudeSessionId)).toEqual(['new']);
    expect(filterImportable(items, 'nothing like this')).toEqual([]);
  });
});
