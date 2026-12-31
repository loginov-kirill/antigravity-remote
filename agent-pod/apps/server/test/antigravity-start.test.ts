import { describe, expect, it } from 'vitest';
import { awaitNewConversation, type NewConversationState } from '../src/modules/antigravity/bridge.ts';

const ID = '11111111-2222-4333-8444-555555555555';
const unsent: NewConversationState = { id: '', unsent: true, problem: '' };
const starting: NewConversationState = { id: '', unsent: false, problem: '' };
const opened: NewConversationState = { id: ID, unsent: false, problem: '' };

/** A window whose state depends on how often the message was sent again. */
function fakeWindow(state: (resends: number, poll: number) => NewConversationState) {
  let resends = 0;
  let poll = 0;
  return {
    resends: () => resends,
    start: () =>
      awaitNewConversation(
        async () => state(resends, poll++),
        async () => {
          resends++;
          poll = 0;
        },
        async () => {},
      ),
  };
}

describe('awaitNewConversation', () => {
  it('returns the conversation the app opened', async () => {
    const win = fakeWindow(() => opened);
    await expect(win.start()).resolves.toBe(ID);
    expect(win.resends()).toBe(0);
  });

  it('sends the message again when the app dropped the first Enter', async () => {
    const win = fakeWindow((resends) => (resends ? opened : unsent));
    await expect(win.start()).resolves.toBe(ID);
    expect(win.resends()).toBe(1);
  });

  it('never sends twice while a slow start is under way', async () => {
    const win = fakeWindow((_, poll) => (poll < 40 ? starting : opened));
    await expect(win.start()).resolves.toBe(ID);
    expect(win.resends()).toBe(0);
  });

  it('does not trust a conversation the app takes back', async () => {
    const win = fakeWindow((resends, poll) => (resends ? opened : poll === 0 ? { ...opened, id: 'gone' } : unsent));
    await expect(win.start()).resolves.toBe(ID);
    expect(win.resends()).toBe(1);
  });

  it('gives up after two more tries and says what the app said', async () => {
    const win = fakeWindow(() => ({ ...unsent, problem: 'Failed to start conversation: offline' }));
    await expect(win.start()).rejects.toThrow('Failed to start conversation: offline');
    expect(win.resends()).toBe(2);
  });

  it('reports a window that never moves', async () => {
    await expect(fakeWindow(() => starting).start()).rejects.toThrow('did not open the new conversation');
  });
});
