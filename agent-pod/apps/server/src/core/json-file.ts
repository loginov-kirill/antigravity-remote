import fs from 'node:fs';
import path from 'node:path';

/**
 * A JSON document on disk with atomic, debounced writes. Reads happen once
 * at startup; afterwards memory is the source of truth.
 */
export class JsonFile<T> {
  private timer: NodeJS.Timeout | null = null;
  private dirty = false;

  constructor(
    private readonly file: string,
    private readonly getValue: () => T,
    private readonly debounceMs = 150,
  ) {}

  static read<T>(file: string): T | null {
    try {
      return JSON.parse(fs.readFileSync(file, 'utf8')) as T;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === 'ENOENT') return null;
      // Corrupt state must never be silently replaced: keep a copy and start clean.
      const backup = `${file}.corrupt-${Date.now()}`;
      try {
        fs.copyFileSync(file, backup);
      } catch {
        // Nothing more we can do; the caller starts from defaults.
      }
      return null;
    }
  }

  schedule(): void {
    this.dirty = true;
    if (this.timer) return;
    this.timer = setTimeout(() => {
      this.timer = null;
      this.flush();
    }, this.debounceMs);
  }

  flush(): void {
    if (this.timer) {
      clearTimeout(this.timer);
      this.timer = null;
    }
    if (!this.dirty) return;
    this.dirty = false;
    fs.mkdirSync(path.dirname(this.file), { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(this.getValue(), null, 1), { mode: 0o600 });
    fs.renameSync(tmp, this.file);
  }
}
