import { useLayoutEffect, useState, type RefObject } from 'react';
import { data } from '../../state/store.ts';

/**
 * True while the element is narrower than `maxWidth`. Panels use this instead
 * of a viewport media query because the same panel is a side column on the
 * desktop and a full screen on the phone. State changes only when the
 * threshold is crossed, so dragging a resizer does not re-render per pixel.
 */
export function useNarrow(ref: RefObject<HTMLElement | null>, maxWidth: number): boolean {
  const [narrow, setNarrow] = useState(false);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const measure = () => {
      const width = node.clientWidth;
      // A hidden element reports zero. Keep the last known layout for it.
      if (width > 0) setNarrow(width < maxWidth);
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [ref, maxWidth]);
  return narrow;
}

function legacyCopy(text: string): boolean {
  const field = document.createElement('textarea');
  field.value = text;
  field.setAttribute('readonly', '');
  field.style.position = 'fixed';
  field.style.opacity = '0';
  field.style.pointerEvents = 'none';
  document.body.appendChild(field);
  field.select();
  let ok = false;
  try {
    ok = document.execCommand('copy');
  } catch {
    ok = false;
  }
  field.remove();
  return ok;
}

/**
 * Copy text and confirm with a toast. The async clipboard API only exists in
 * secure contexts, and a phone reaching the Mac over plain HTTP is not one,
 * so the old selection based copy is the fallback.
 */
export async function copyText(text: string, done = 'Copied'): Promise<boolean> {
  let ok = false;
  if (window.isSecureContext && navigator.clipboard) {
    try {
      await navigator.clipboard.writeText(text);
      ok = true;
    } catch {
      ok = false;
    }
  }
  if (!ok) ok = legacyCopy(text);
  data().toast(ok ? 'success' : 'error', ok ? done : 'Could not copy');
  return ok;
}
