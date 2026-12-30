/** How a tool input is shown when a step or a permission request is opened. */
export type ToolInputView =
  | { kind: 'command'; command: string; note: string | null }
  | { kind: 'diff'; path: string | null; diff: string }
  | { kind: 'path'; path: string; detail: string | null }
  | { kind: 'fields'; fields: ToolField[] }
  | { kind: 'none' };

export interface ToolField {
  key: string;
  value: string;
  /** Long or multi-line values get their own block under the key. */
  block: boolean;
  truncated: boolean;
}

const MAX_VALUE = 4000;
// A tool that only takes these is a shell call, whatever it is named.
const BASH_KEYS = new Set(['command', 'description', 'timeout', 'run_in_background']);

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function str(value: unknown): string | null {
  return typeof value === 'string' && value ? value : null;
}

function fieldValue(value: unknown): string {
  if (typeof value === 'string') return value;
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  if (value === null || value === undefined) return '';
  try {
    return JSON.stringify(value, null, 2);
  } catch {
    return String(value);
  }
}

function toField(key: string, raw: unknown): ToolField {
  const full = fieldValue(raw);
  const truncated = full.length > MAX_VALUE;
  const value = truncated ? full.slice(0, MAX_VALUE) : full;
  return { key, value, block: value.includes('\n') || value.length > 72, truncated };
}

function filePath(input: Record<string, unknown>): string | null {
  return str(input.file_path) ?? str(input.path) ?? str(input.notebook_path);
}

/**
 * Pick the readable form of a tool input: the command for a shell call, the
 * diff for an edit, the path for a read, and key / value pairs for the rest.
 */
export function toolInputView(name: string, input: unknown, diff: string | null): ToolInputView {
  const record = isRecord(input) ? input : null;
  if (diff && diff.trim()) return { kind: 'diff', path: record ? filePath(record) : null, diff };
  if (!record) {
    const text = fieldValue(input);
    return text ? { kind: 'fields', fields: [toField('input', text)] } : { kind: 'none' };
  }

  const command = str(record.command);
  if (command && (name === 'Bash' || Object.keys(record).every((key) => BASH_KEYS.has(key)))) {
    return { kind: 'command', command, note: str(record.description) };
  }

  const path = filePath(record);
  if (path && (name === 'Read' || name === 'NotebookRead')) {
    return { kind: 'path', path, detail: readRange(record) };
  }

  const fields = Object.entries(record)
    .filter(([, value]) => value !== undefined && value !== null && value !== '')
    .map(([key, value]) => toField(key, value));
  return fields.length ? { kind: 'fields', fields } : { kind: 'none' };
}

function readRange(input: Record<string, unknown>): string | null {
  const offset = typeof input.offset === 'number' ? input.offset : null;
  const limit = typeof input.limit === 'number' ? input.limit : null;
  if (offset !== null && limit !== null) return `lines ${offset} to ${offset + limit - 1}`;
  if (offset !== null) return `from line ${offset}`;
  if (limit !== null) return `first ${limit} lines`;
  return null;
}
