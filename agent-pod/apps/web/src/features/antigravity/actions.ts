import type { Id } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { data } from '../../state/store.ts';

/** Show the conversation in the Antigravity app and bring the app forward. */
export async function openInAntigravity(sessionId: Id): Promise<void> {
  const result = await guard(api.antigravity.open(sessionId), 'Could not open Antigravity');
  if (result) data().toast('info', 'Opened in Antigravity');
}
