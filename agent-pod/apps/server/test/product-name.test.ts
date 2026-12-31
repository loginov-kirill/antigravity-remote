import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { PRODUCT_NAME } from '@pod/protocol';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const read = (file: string) => fs.readFileSync(path.join(root, file), 'utf8');
const all = (text: string, pattern: RegExp) => [...text.matchAll(pattern)].map((match) => match[1]);

// These files cannot import PRODUCT_NAME, so they repeat it.
describe('the product name written as a literal', () => {
  it('matches in the page and the web manifest', () => {
    const html = read('apps/web/index.html');
    expect(all(html, /<title>([^<]*)<\/title>/g)).toEqual([PRODUCT_NAME]);
    expect(all(html, /name="apple-mobile-web-app-title" content="([^"]*)"/g)).toEqual([PRODUCT_NAME]);
    expect(JSON.parse(read('apps/web/public/manifest.webmanifest'))).toMatchObject({ name: PRODUCT_NAME, short_name: PRODUCT_NAME });
  });

  it('matches in the service worker, the pod command and the npm scripts', () => {
    expect(all(read('apps/web/public/sw.js'), /^var PRODUCT_NAME = '([^']*)';$/gm)).toEqual([PRODUCT_NAME]);
    expect(all(read('apps/server/bin/pod.mjs'), /^const PRODUCT_NAME = '([^']*)';$/gm)).toEqual([PRODUCT_NAME]);
    expect(read('scripts/dev.mjs')).toContain(`'${PRODUCT_NAME} dev: `);
    expect(read('scripts/postinstall.mjs')).toContain(`  ${PRODUCT_NAME} needs Node`);
  });
});
