import { describe, expect, it } from 'vitest';
import { isInlineImageData, isLocalImage } from './images.ts';

describe('isLocalImage', () => {
  const origin = 'http://127.0.0.1:7717';

  it('accepts bytes that are already in the page', () => {
    expect(isLocalImage('data:image/png;base64,AAAA', origin)).toBe(true);
    expect(isLocalImage('DATA:image/png;base64,AAAA')).toBe(true);
    expect(isLocalImage('blob:http://127.0.0.1:7717/0f1c', origin)).toBe(true);
  });

  it('accepts paths on this app', () => {
    expect(isLocalImage('/assets/logo.png', origin)).toBe(true);
    expect(isLocalImage('docs/shot.png', origin)).toBe(true);
    expect(isLocalImage('./shot.png')).toBe(true);
    expect(isLocalImage('http://127.0.0.1:7717/assets/logo.png', origin)).toBe(true);
  });

  it('refuses anything on another host', () => {
    expect(isLocalImage('https://example.com/pixel.png', origin)).toBe(false);
    expect(isLocalImage('http://127.0.0.1:9999/pixel.png', origin)).toBe(false);
    expect(isLocalImage('https://127.0.0.1:7717/pixel.png', origin)).toBe(false);
    expect(isLocalImage('//example.com/pixel.png', origin)).toBe(false);
    expect(isLocalImage('  https://example.com/pixel.png  ', origin)).toBe(false);
  });

  it('refuses every absolute address when the origin is unknown', () => {
    expect(isLocalImage('http://127.0.0.1:7717/assets/logo.png')).toBe(false);
    expect(isLocalImage('//127.0.0.1:7717/assets/logo.png')).toBe(false);
  });

  it('refuses an empty or broken address', () => {
    expect(isLocalImage('', origin)).toBe(false);
    expect(isLocalImage('   ', origin)).toBe(false);
    expect(isLocalImage('http://[bad', origin)).toBe(false);
  });
});

describe('isInlineImageData', () => {
  it('lets image data and blobs through', () => {
    expect(isInlineImageData('data:image/png;base64,AAAA')).toBe(true);
    expect(isInlineImageData('data:image/svg+xml,%3Csvg%3E')).toBe(true);
    expect(isInlineImageData('blob:http://127.0.0.1:7717/0f1c')).toBe(true);
  });

  it('holds back any other data', () => {
    expect(isInlineImageData('data:text/html,<script>alert(1)</script>')).toBe(false);
    expect(isInlineImageData('javascript:alert(1)')).toBe(false);
    expect(isInlineImageData('https://example.com/a.png')).toBe(false);
  });
});
