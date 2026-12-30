import type { Id, Session, SessionEngine } from '@pod/protocol';
import { guard, selectSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { data, useData } from '../../state/store.ts';

/** Show the conversation in the Antigravity app and bring the app forward. */
export async function openInAntigravity(sessionId: Id): Promise<void> {
  const result = await guard(api.antigravity.open(sessionId), 'Could not open Antigravity');
  if (result) data().toast('info', 'Opened in Antigravity');
}

/** Launch the Antigravity desktop app in the background and refresh host status. */
export async function launchAntigravity(): Promise<void> {
  data().toast('info', 'Starting Antigravity...');
  const info = await guard(api.antigravity.launch(), 'Could not launch Antigravity');
  if (!info) return;
  const host = data().host;
  if (host) useData.setState({ host: { ...host, antigravity: info } });
  if (info.running) data().toast('success', 'Antigravity is connected');
}

/** Continue a conversation in the other engine inside the same workspace. */
export async function handoffSession(sessionId: Id, targetEngine: SessionEngine, note?: string): Promise<Session | undefined> {
  const label = targetEngine === 'antigravity' ? 'Antigravity' : 'Claude Code';
  const created = await guard(
    api.sessions.handoff(sessionId, { targetEngine, ...(note ? { note } : {}) }),
    `Could not continue in ${label}`,
  );
  if (!created) return undefined;
  data().mergeSession(created);
  selectSession(created.id);
  data().toast('success', `Continued in ${label}`);
  return created;
}
