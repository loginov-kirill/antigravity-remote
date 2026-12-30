import { api } from '../../../lib/api.ts';
import { guard } from '../../../lib/actions.ts';
import { data, useData } from '../../../state/store.ts';
import { applySettingsPatch, revertSettingsPatch, type SettingsPatch } from '../logic/settings.ts';

let inFlight = 0;

/**
 * Save a settings patch at once. The store is updated first so the control
 * answers immediately; a refusal puts the old value back and shows a toast.
 * Resolves true when the daemon accepted the change (or there was none).
 */
export async function saveSettings(patch: SettingsPatch | null): Promise<boolean> {
  if (!patch || Object.keys(patch).length === 0) return true;
  const before = data().settings;
  useData.setState({ settings: applySettingsPatch(before, patch) });
  inFlight += 1;
  const result = await guard(api.settings.update(patch), 'Setting not saved');
  inFlight -= 1;
  if (!result) {
    useData.setState((s) => ({ settings: revertSettingsPatch(s.settings, before, patch) }));
    return false;
  }
  // An answer to an earlier save does not know about a later one that is still
  // in flight; applying it would flick that control back for a moment.
  if (inFlight === 0) useData.setState({ settings: result });
  return true;
}
