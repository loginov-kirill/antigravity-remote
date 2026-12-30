import { PodApiError, describeError } from '../../lib/api.ts';
import { data } from '../../state/store.ts';

export type Attempt<T> = { ok: true; value: T } | { ok: false; code: string | null };

/**
 * Like `guard`, but the listed error codes come back to the caller instead
 * of becoming a toast. For refusals the dialog answers with a next step,
 * such as "this worktree has changes, remove it anyway?".
 */
export async function attempt<T>(promise: Promise<T>, expected: readonly string[], what?: string): Promise<Attempt<T>> {
  try {
    return { ok: true, value: await promise };
  } catch (err) {
    const code = err instanceof PodApiError ? err.code : null;
    if (code && expected.includes(code)) return { ok: false, code };
    data().toast('error', what ? `${what}: ${describeError(err)}` : describeError(err));
    return { ok: false, code: null };
  }
}
