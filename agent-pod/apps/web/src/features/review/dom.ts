/**
 * Scroll `element` fully into view inside its closest ancestor matching
 * `scrollerSelector`, and nowhere else. `scrollIntoView` is avoided because it
 * also moves clipped ancestors, which breaks layouts that slide panels sideways.
 */
export function revealWithin(element: HTMLElement, scrollerSelector: string, margin = 8): void {
  const scroller = element.closest<HTMLElement>(scrollerSelector);
  if (!scroller) return;
  const box = scroller.getBoundingClientRect();
  const at = element.getBoundingClientRect();
  // Never push the top of the element out to show its bottom: the start matters more.
  if (at.bottom > box.bottom) scroller.scrollTop += Math.max(0, Math.min(at.bottom - box.bottom + margin, at.top - box.top));
  else if (at.top < box.top) scroller.scrollTop -= box.top - at.top + margin;
}
