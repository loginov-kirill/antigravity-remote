import type { PendingRequest } from '@pod/protocol';
import type { Block } from './grouping.ts';

/**
 * Pure geometry of the conversation minimap: which marks to draw and where,
 * given the blocks and where each one sits in the scroll area.
 */

export type MinimapMark = 'user' | 'assistant' | 'activity' | 'error' | 'notice' | 'request';

export interface MinimapTick {
  key: string;
  mark: MinimapMark;
  /** 0..1 along the strip. */
  at: number;
  /** 0..1, how much of the strip the block covers. Never less than a hairline. */
  size: number;
}

export interface BlockBox {
  key: string;
  /** Pixels from the top of the scrolled content. */
  top: number;
  height: number;
}

export function markOf(block: Block): MinimapMark {
  switch (block.kind) {
    case 'user':
      return 'user';
    case 'assistant':
      return 'assistant';
    case 'activity':
      return 'activity';
    case 'notice':
      return block.item.level === 'error' ? 'error' : 'notice';
    case 'result':
      return block.item.ok ? 'notice' : 'error';
  }
}

const MIN_SIZE = 0.004;

/** Marks for the blocks, placed by their measured positions inside `scrollHeight` pixels of content. */
export function buildTicks(blocks: readonly Block[], boxes: ReadonlyMap<string, BlockBox>, scrollHeight: number): MinimapTick[] {
  if (scrollHeight <= 0) return [];
  const ticks: MinimapTick[] = [];
  for (const block of blocks) {
    const box = boxes.get(block.key);
    if (!box) continue;
    // Thinking and results are background noise on the strip; the messages are what to find.
    const mark = markOf(block);
    if (mark === 'notice') continue;
    ticks.push({
      key: block.key,
      mark,
      at: Math.min(1, Math.max(0, box.top / scrollHeight)),
      size: Math.max(MIN_SIZE, Math.min(1, box.height / scrollHeight)),
    });
  }
  return ticks;
}

/** The waiting cards sit at the end of the conversation: one mark at the bottom when any is open. */
export function requestTick(requests: readonly PendingRequest[]): MinimapTick | null {
  if (!requests.length) return null;
  return { key: 'requests', mark: 'request', at: 0.985, size: 0.012 };
}

export interface Viewport {
  /** 0..1 */
  at: number;
  /** 0..1 */
  size: number;
}

export function viewportOf(scrollTop: number, clientHeight: number, scrollHeight: number): Viewport {
  if (scrollHeight <= 0 || clientHeight >= scrollHeight) return { at: 0, size: 1 };
  return { at: scrollTop / scrollHeight, size: clientHeight / scrollHeight };
}

/** Fewer blocks than this are all on one screen; the strip would only repeat the page. */
export const MIN_BLOCKS = 4;
