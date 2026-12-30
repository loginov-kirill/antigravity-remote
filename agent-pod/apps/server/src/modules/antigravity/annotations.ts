/**
 * The app keeps a small text-format protobuf per conversation with what the
 * user did to it: when it was last looked at, whether it was marked unread,
 * archived or pinned, and a title when the user renamed it.
 */
export interface Annotations {
  title: string | null;
  /** When the user last had the conversation on screen in the app. */
  lastViewedAt: number | null;
  markedUnread: boolean;
  archived: boolean;
  pinned: boolean;
}

export const EMPTY_ANNOTATIONS: Annotations = {
  title: null,
  lastViewedAt: null,
  markedUnread: false,
  archived: false,
  pinned: false,
};

function flag(text: string, name: string): boolean {
  return new RegExp(`(^|[\\s{])${name}:\\s*true\\b`).test(text);
}

/** Parse the text-format protobuf. Unknown fields are ignored. */
export function parseAnnotations(text: string): Annotations {
  const seconds = /last_user_view_time:\s*\{[^}]*?seconds:\s*(\d+)/.exec(text);
  const nanos = /last_user_view_time:\s*\{[^}]*?nanos:\s*(\d+)/.exec(text);
  const title = /(^|\s)title:\s*"((?:[^"\\]|\\.)*)"/.exec(text);
  let lastViewedAt: number | null = null;
  if (seconds) {
    lastViewedAt = Number(seconds[1]) * 1000 + Math.floor(Number(nanos?.[1] ?? 0) / 1_000_000);
  }
  return {
    title: title ? unescapeProto(title[2] ?? '') : null,
    lastViewedAt,
    markedUnread: flag(text, 'marked_as_unread'),
    archived: flag(text, 'archived'),
    pinned: flag(text, 'pinned'),
  };
}

function unescapeProto(value: string): string {
  return value.replace(/\\(["\\nrt])/g, (_m, ch: string) => {
    switch (ch) {
      case 'n':
        return '\n';
      case 'r':
        return '\r';
      case 't':
        return '\t';
      default:
        return ch;
    }
  });
}
