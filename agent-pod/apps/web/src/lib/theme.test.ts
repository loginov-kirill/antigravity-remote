import { describe, expect, it } from 'vitest';
import { oppositeTheme, resolveTheme, themeColor } from './theme.ts';

describe('theme', () => {
  it('follows the device only for the system setting', () => {
    expect(resolveTheme('system', true)).toBe('dark');
    expect(resolveTheme('system', false)).toBe('light');
    expect(resolveTheme('dark', false)).toBe('dark');
    expect(resolveTheme('light', true)).toBe('light');
  });

  it('toggles to the opposite of what is on screen', () => {
    expect(oppositeTheme('dark')).toBe('light');
    expect(oppositeTheme('light')).toBe('dark');
  });

  it('names a browser chrome color for each palette', () => {
    expect(themeColor('dark')).toMatch(/^#[0-9a-f]{6}$/);
    expect(themeColor('light')).toMatch(/^#[0-9a-f]{6}$/);
    expect(themeColor('dark')).not.toBe(themeColor('light'));
  });
});
