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

/** Short display name for a model id: "claude-opus-5-6" reads as "Opus 5.6". */
export function modelLabel(model: string | null, models: ModelInfo[] = lists.claude.cache ?? []): string {
  if (!model) return 'Default';
  const known = models.find((m) => m.id === model);
  if (known) return known.displayName;
  const match = /^claude-([a-z]+)-(\d+)(?:-(\d+))?/.exec(model);
  if (match) {
    const family = match[1]!;
    const version = match[3] ? `${match[2]}.${match[3]}` : match[2];
    return `${family.charAt(0).toUpperCase()}${family.slice(1)} ${version}`;
  }
  return model.charAt(0).toUpperCase() + model.slice(1);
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
