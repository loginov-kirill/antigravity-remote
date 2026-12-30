import { notFound } from '../util/errors.ts';

type Change<T> = { kind: 'upsert'; item: T } | { kind: 'remove'; id: string };

/** In-memory table keyed by id. Every mutation notifies `onChange`. */
export class Collection<T extends { id: string }> {
  private readonly items = new Map<string, T>();

  constructor(
    private readonly label: string,
    private readonly onChange: (change: Change<T>) => void,
  ) {}

  /** Load without notifying. Used once at startup. */
  hydrate(items: T[]): void {
    this.items.clear();
    for (const item of items) this.items.set(item.id, item);
  }

  get(id: string): T | undefined {
    return this.items.get(id);
  }

  require(id: string): T {
    const item = this.items.get(id);
    if (!item) throw notFound(this.label);
    return item;
  }

  all(): T[] {
    return [...this.items.values()];
  }

  filter(predicate: (item: T) => boolean): T[] {
    return this.all().filter(predicate);
  }

  find(predicate: (item: T) => boolean): T | undefined {
    for (const item of this.items.values()) if (predicate(item)) return item;
    return undefined;
  }

  upsert(item: T): T {
    this.items.set(item.id, item);
    this.onChange({ kind: 'upsert', item });
    return item;
  }

  /** Shallow-merge `patch` into the stored item and notify. */
  update(id: string, patch: Partial<T>): T {
    const next = { ...this.require(id), ...patch } as T;
    return this.upsert(next);
  }

  remove(id: string): boolean {
    const existed = this.items.delete(id);
    if (existed) this.onChange({ kind: 'remove', id });
    return existed;
  }
}
