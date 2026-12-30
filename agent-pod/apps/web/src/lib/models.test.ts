import { describe, expect, it } from 'vitest';
import type { ModelInfo } from '@pod/protocol';
import { latestModels, modelEffortLabel, modelLabel } from './models.ts';

const model = (id: string, displayName: string): ModelInfo => ({ id, displayName, efforts: [] });

const reported = [
  model('default', 'Default (recommended)'),
  model('opus', 'Opus 5.6'),
  model('fable', 'Fable 5.2'),
  model('sonnet', 'Sonnet 5.6'),
  model('haiku', 'Haiku 5.5'),
  model('claude-opus-5-5', 'Opus 5.5'),
  model('claude-haiku-4-5-20251001', 'Haiku 4.5'),
  model('claude-opus-5', 'Opus 5'),
  model('claude-opus-4-8', 'Opus 4.8'),
];

const ids = (models: ModelInfo[]) => models.map((m) => m.id);

describe('latestModels', () => {
  it('keeps the newest version of each family', () => {
    expect(ids(latestModels(reported))).toEqual(['default', 'opus', 'fable', 'sonnet', 'haiku']);
  });

  it('keeps an older model a chat already runs on', () => {
    expect(ids(latestModels(reported, 'claude-opus-4-8'))).toEqual(['default', 'opus', 'fable', 'sonnet', 'haiku', 'claude-opus-4-8']);
  });

  it('compares versions as numbers and keeps names without one', () => {
    const models = [model('a', 'Opus 5.9'), model('b', 'Opus 5.10'), model('c', 'Sonnet')];
    expect(ids(latestModels(models))).toEqual(['b', 'c']);
  });
});

describe('modelLabel', () => {
  it('names the 1M context variant after the listed model', () => {
    expect(modelLabel('opus[1m]', reported)).toBe('Opus 5.6 · 1M');
    expect(modelLabel('claude-opus-5-5[1m]', reported)).toBe('Opus 5.5 · 1M');
    expect(modelEffortLabel('opus[1m]', 'high', reported)).toBe('Opus 5.6 · 1M · High');
  });

  it('never shows the raw suffix, even before the list has loaded', () => {
    expect(modelLabel('opus[1m]', [])).toBe('Opus · 1M');
    expect(modelLabel('claude-fable-5-1[1m]', [])).toBe('Fable 5.1 · 1M');
    expect(modelLabel('opus[1m]', [model('opus[1m]', 'opus[1m]')])).toBe('Opus · 1M');
  });

  it('leaves ordinary ids as they were', () => {
    expect(modelLabel(null, reported)).toBe('Default');
    expect(modelLabel('sonnet', reported)).toBe('Sonnet 5.6');
    expect(modelLabel('claude-opus-5-20260101', [])).toBe('Opus 5');
  });
});
