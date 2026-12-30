import type { ThemeSetting } from '@pod/protocol';

/** The two palettes the page can actually paint. */
export type ResolvedTheme = 'dark' | 'light';

export const DARK_SCHEME_QUERY = '(prefers-color-scheme: dark)';

/** The palette for a setting: "system" follows the device, the others are what they say. */
export function resolveTheme(setting: ThemeSetting, prefersDark: boolean): ResolvedTheme {
  if (setting === 'system') return prefersDark ? 'dark' : 'light';
  return setting;
}

/** The browser chrome color that matches the page background of a palette. Keep in step with tokens.css. */
export function themeColor(theme: ResolvedTheme): string {
  return theme === 'dark' ? '#262624' : '#faf9f5';
}

/** What "toggle theme" switches to: the opposite of what is on screen. */
export function oppositeTheme(resolved: ResolvedTheme): ResolvedTheme {
  return resolved === 'dark' ? 'light' : 'dark';
}
