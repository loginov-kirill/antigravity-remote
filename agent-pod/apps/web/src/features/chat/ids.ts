/** A fresh id for something created in the browser. */
export function newId(prefix = 'id'): string {
  // randomUUID needs a secure origin, which a plain http tailnet address is not.
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  return `${prefix}-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
}
