import { useEffect, useState } from 'react';
import type { Effort, ModelInfo, PermissionMode, SessionEngine } from '@pod/protocol';
import { api } from './api.ts';

interface ModelList {
  cache: ModelInfo[] | null;
  pending: Promise<ModelInfo[]> | null;
  listeners: Set<(models: ModelInfo[]) => void>;
}

const lists: Record<SessionEngine, ModelList> = {
  claude: { cache: null, pending: null, listeners: new Set() },
  antigravity: { cache: null, pending: null, listeners: new Set() },
};

function load(engine: SessionEngine): Promise<ModelInfo[]> {
  const list = lists[engine];
  list.pending ??= (engine === 'antigravity' ? api.antigravity.models() : api.claude.models())
    .then((models) => {
      list.cache = models;
      for (const listener of list.listeners) listener(models);
      return models;
    })
    .catch(() => [])
    .finally(() => {
      list.pending = null;
    });
  return list.pending;
}

/** The models an engine offers: the installed Claude Code, or the Antigravity app. Loaded once per engine and shared. */
export function useModels(engine: SessionEngine = 'claude'): ModelInfo[] {
  const list = lists[engine];
  const [models, setModels] = useState<ModelInfo[]>(list.cache ?? []);
  useEffect(() => {
    list.listeners.add(setModels);
    if (list.cache) setModels(list.cache);
    else void load(engine);
    return () => {
      list.listeners.delete(setModels);
    };
  }, [engine, list]);
  return models;
}

/** Drop the cached list, e.g. after the first live session reported the real one. */
export function refreshModels(engine: SessionEngine = 'claude'): void {
  lists[engine].cache = null;
  void load(engine);
}

const EFFORT_LABELS: Record<Effort, string> = {
  low: 'Low',
  medium: 'Medium',
  high: 'High',
  xhigh: 'Extra high',
  max: 'Max',
};

export function effortLabel(effort: Effort | null): string {
  return effort ? EFFORT_LABELS[effort] : 'Default';
}

const LONG_CONTEXT = /\[1m\]$/i;

/** The id a model is listed under. Claude Code marks the 1M context window with a suffix: "opus[1m]" is listed as "opus". */
export function baseModelId(model: string): string {
  return model.replace(LONG_CONTEXT, '');
}

/** Short display name for a model id: "claude-opus-5-6" reads as "Opus 5.6", "opus[1m]" as "Opus 5.6 · 1M". */
export function modelLabel(model: string | null, models: ModelInfo[] = lists.claude.cache ?? []): string {
  if (!model) return 'Default';
  const exact = models.find((m) => m.id === model);
  if (exact && !LONG_CONTEXT.test(exact.displayName)) return exact.displayName;
  const base = baseModelId(model);
  const name = models.find((m) => m.id === base)?.displayName ?? nameFromId(base);
  return base === model ? name : `${name} · 1M`;
}

function nameFromId(model: string): string {
  const match = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2})(?!\d))?/.exec(model);
  if (match) {
    const family = match[1]!;
    const version = match[3] ? `${match[2]}.${match[3]}` : match[2];
    return `${family.charAt(0).toUpperCase()}${family.slice(1)} ${version}`;
  }
  return model.charAt(0).toUpperCase() + model.slice(1);
}

/**
 * The newest version of each Claude family. Claude Code also reports every older
 * version still on offer, which buries the few worth picking. `keep` stays in the
 * list whatever its version, so a chat on an older model still shows its choice.
 * A name without a version, such as "Default", is never dropped.
 */
export function latestModels(models: ModelInfo[], keep: string | null = null): ModelInfo[] {
  const parse = (m: ModelInfo) => {
    const match = /^([a-z]+) (\d+)(?:\.(\d+))?\b/i.exec(m.displayName);
    return match ? { family: match[1]!.toLowerCase(), version: Number(match[2]) * 1000 + Number(match[3] ?? 0) } : null;
  };
  const newest = new Map<string, number>();
  for (const model of models) {
    const parsed = parse(model);
    if (parsed) newest.set(parsed.family, Math.max(newest.get(parsed.family) ?? 0, parsed.version));
  }
  return models.filter((model) => {
    const parsed = parse(model);
    return !parsed || model.id === keep || parsed.version === newest.get(parsed.family);
  });
}

/** The composer pill text, e.g. "Opus 5.6 · High". */
export function modelEffortLabel(model: string | null, effort: Effort | null, models?: ModelInfo[]): string {
  const name = modelLabel(model, models);
  return effort ? `${name} · ${effortLabel(effort)}` : name;
}

export function permissionModeLabel(mode: PermissionMode): string {
  switch (mode) {
    case 'default':
      return 'Ask';
    case 'acceptEdits':
      return 'Accept edits';
    case 'plan':
      return 'Plan';
    case 'auto':
      return 'Auto';
    case 'dontAsk':
      return 'Do not ask';
    case 'bypassPermissions':
      return 'Bypass';
  }
}

/** What the engine is called in the interface. */
export function engineLabel(engine: SessionEngine | undefined): string {
  return engine === 'antigravity' ? 'Antigravity' : 'Claude Code';
}
