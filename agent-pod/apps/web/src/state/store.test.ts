import { beforeEach, describe, expect, it } from 'vitest';
import type { AssistantItem, TranscriptItem } from '@pod/protocol';
import { unseenDeltaText, useData } from './store.ts';

const SESSION = 'ses_test';

function assistant(id: string, text: string, seq: number, streaming = true): AssistantItem {
  return { id, ts: 1, seq, kind: 'assistant', text, streaming } as AssistantItem;
}

function textOf(id: string): string | undefined {
  const item = useData.getState().transcripts[SESSION]?.items.find((i) => i.id === id);
  return item && item.kind === 'assistant' ? item.text : undefined;
}

const nextFrame = () => new Promise((resolve) => setTimeout(resolve, 40));

describe('streamed text', () => {
  beforeEach(() => {
    useData.setState({ transcripts: {} });
    useData.getState().applyTranscriptPage({ sessionId: SESSION, items: [], hasMoreBefore: false, lastSeq: 0 }, 'replace');
  });

  it('does not repeat the reply when the final text arrives before the buffer is flushed', async () => {
    const { applyEvent } = useData.getState();
    applyEvent({ type: 'transcript.append', sessionId: SESSION, items: [assistant('itm_1', '', 1)] });
    applyEvent({ type: 'transcript.delta', sessionId: SESSION, id: 'itm_1', text: 'Blue', offset: 0 });
    applyEvent({ type: 'transcript.patch', sessionId: SESSION, id: 'itm_1', patch: { text: 'Blue', streaming: false } });
    expect(textOf('itm_1')).toBe('Blue');
    await nextFrame();
    expect(textOf('itm_1')).toBe('Blue');
  });

  it('applies several pieces in one frame, in order', async () => {
    const { applyEvent } = useData.getState();
    applyEvent({ type: 'transcript.append', sessionId: SESSION, items: [assistant('itm_1', '', 1)] });
    applyEvent({ type: 'transcript.delta', sessionId: SESSION, id: 'itm_1', text: 'Hel', offset: 0 });
    applyEvent({ type: 'transcript.delta', sessionId: SESSION, id: 'itm_1', text: 'lo', offset: 3 });
    await nextFrame();
    expect(textOf('itm_1')).toBe('Hello');
  });

  it('skips text a transcript page already delivered', async () => {
    const { applyEvent, applyTranscriptPage } = useData.getState();
    const items: TranscriptItem[] = [assistant('itm_1', 'Hello wor', 1)];
    applyTranscriptPage({ sessionId: SESSION, items, hasMoreBefore: false, lastSeq: 1 }, 'replace');
    // Sent before the page was read, so the page holds it already.
    applyEvent({ type: 'transcript.delta', sessionId: SESSION, id: 'itm_1', text: ' wor', offset: 5 });
    applyEvent({ type: 'transcript.delta', sessionId: SESSION, id: 'itm_1', text: 'ld', offset: 9 });
    await nextFrame();
    expect(textOf('itm_1')).toBe('Hello world');
  });
});

describe('unseenDeltaText', () => {
  it('keeps the whole piece when it continues the text', () => {
    expect(unseenDeltaText('abc', 'def', 3)).toBe('def');
  });
  it('drops the part the item already has', () => {
    expect(unseenDeltaText('abcde', 'cdefg', 2)).toBe('fg');
    expect(unseenDeltaText('abcdefg', 'cd', 2)).toBe('');
  });
  it('appends as is when the server sent no offset', () => {
    expect(unseenDeltaText('abc', 'def', undefined)).toBe('def');
  });
});
