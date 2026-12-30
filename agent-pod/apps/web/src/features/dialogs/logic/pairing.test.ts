import { describe, expect, it } from 'vitest';
import {
  bestRemoteLink,
  linkKindLabel,
  maskEmail,
  maskLink,
  parsePairingInput,
  sortLinks,
  tokenFromLink,
  tokenFromPairing,
  type PairingLink,
} from './pairing.ts';

const TOKEN = 'a1b2c3d4'.repeat(8);
const OTHER = '0f'.repeat(32);

describe('parsePairingInput', () => {
  it('accepts a bare token, trimmed and lowercased', () => {
    expect(parsePairingInput(`  ${TOKEN}\n`)).toEqual({ ok: true, token: TOKEN });
    expect(parsePairingInput(TOKEN.toUpperCase())).toEqual({ ok: true, token: TOKEN });
  });

  it('takes the token from the fragment of a full link', () => {
    expect(parsePairingInput(`http://pod.example.test:7717/#token=${TOKEN}`)).toEqual({ ok: true, token: TOKEN });
    expect(parsePairingInput(`https://pod.example.test/#view=x&token=${TOKEN}`)).toEqual({ ok: true, token: TOKEN });
  });

  it('accepts a fragment on its own', () => {
    expect(parsePairingInput(`#token=${TOKEN}`)).toEqual({ ok: true, token: TOKEN });
    expect(parsePairingInput(`token=${TOKEN}`)).toEqual({ ok: true, token: TOKEN });
  });

  it('rejects empty input', () => {
    const result = parsePairingInput('   ');
    expect(result.ok).toBe(false);
  });

  it('rejects a link without a token and says what is missing', () => {
    const result = parsePairingInput('http://pod.example.test:7717/');
    expect(result).toMatchObject({ ok: false });
    if (!result.ok) expect(result.message).toMatch(/no token/);
    const withFragment = parsePairingInput('http://pod.example.test:7717/#section=about');
    if (!withFragment.ok) expect(withFragment.message).toMatch(/no token/);
    expect(withFragment.ok).toBe(false);
  });

  it('does not read a token from the query string', () => {
    expect(parsePairingInput(`http://pod.example.test:7717/?token=${TOKEN}`).ok).toBe(false);
  });

  it('rejects a malformed token inside a link', () => {
    const result = parsePairingInput(`http://pod.example.test:7717/#token=${TOKEN.slice(0, 40)}`);
    expect(result.ok).toBe(false);
    if (!result.ok) expect(result.message).toMatch(/not valid/);
  });

  it('reports the length of a hex string that is not 64 characters', () => {
    const result = parsePairingInput(TOKEN.slice(0, 63));
    expect(result).toEqual({ ok: false, message: 'A token has 64 characters. This one has 63.' });
  });

  it('rejects anything else without echoing it', () => {
    const result = parsePairingInput('hunter2 is my password');
    expect(result.ok).toBe(false);
    if (!result.ok) expect(result.message).not.toContain('hunter2');
  });
});

describe('tokenFromLink', () => {
  it('reads only the fragment', () => {
    expect(tokenFromLink(`http://127.0.0.1:7717/#token=${TOKEN}`)).toBe(TOKEN);
    expect(tokenFromLink(`http://127.0.0.1:7717/?token=${TOKEN}`)).toBeNull();
    expect(tokenFromLink('http://127.0.0.1:7717/#token=short')).toBeNull();
    expect(tokenFromLink('http://127.0.0.1:7717/')).toBeNull();
  });
});

describe('tokenFromPairing', () => {
  it('prefers the local link and falls back to any other', () => {
    expect(
      tokenFromPairing({
        links: [
          { kind: 'tailscale', url: `http://pod.example.test:7717/#token=${OTHER}` },
          { kind: 'local', url: `http://127.0.0.1:7717/#token=${TOKEN}` },
        ],
      }),
    ).toBe(TOKEN);
    expect(tokenFromPairing({ links: [{ kind: 'lan', url: `http://192.0.2.10:7717/#token=${OTHER}` }] })).toBe(OTHER);
    expect(tokenFromPairing({ links: [] })).toBeNull();
  });
});

describe('maskLink', () => {
  it('hides the token and keeps the address readable', () => {
    const masked = maskLink(`http://pod.example.test:7717/#token=${TOKEN}`);
    expect(masked).toBe('http://pod.example.test:7717/#token=************');
    expect(masked).not.toContain(TOKEN);
  });

  it('hides the whole fragment, whatever it holds', () => {
    const masked = maskLink(`http://pod.example.test:7717/#view=${OTHER}&token=${TOKEN}`);
    expect(masked).not.toContain(TOKEN);
    expect(masked).not.toContain(OTHER);
    expect(maskLink(`http://pod.example.test/#${TOKEN}`)).toBe('http://pod.example.test/#************');
  });

  it('hides a token that ended up in the query string', () => {
    const masked = maskLink(`http://pod.example.test/?a=1&token=${TOKEN}&b=2`);
    expect(masked).toBe('http://pod.example.test/?a=1&token=************&b=2');
  });

  it('leaves a link without a secret alone', () => {
    expect(maskLink('http://pod.example.test:7717/')).toBe('http://pod.example.test:7717/');
    expect(maskLink('http://pod.example.test:7717/#')).toBe('http://pod.example.test:7717/');
  });
});

describe('maskEmail', () => {
  it('keeps the first character and the domain', () => {
    expect(maskEmail('kim@example.com')).toBe('k***@example.com');
    expect(maskEmail('  a@example.org ')).toBe('a***@example.org');
  });

  it('copes with values that are not addresses', () => {
    expect(maskEmail('')).toBe('');
    expect(maskEmail('nobody')).toBe('n***');
    expect(maskEmail('@example.com')).toBe('@***');
  });

  it('never shows more of the local part for long names', () => {
    expect(maskEmail('first.last+tag@example.com')).toBe('f***@example.com');
  });
});

describe('bestRemoteLink and sortLinks', () => {
  const local: PairingLink = { kind: 'local', url: 'http://127.0.0.1:7717/#token=x' };
  const lan: PairingLink = { kind: 'lan', url: 'http://192.0.2.10:7717/#token=x' };
  const tsIp: PairingLink = { kind: 'tailscale', url: 'http://100.64.0.1:7717/#token=x' };
  const tsName: PairingLink = { kind: 'tailscale', url: 'http://pod.example.ts.net:7717/#token=x' };
  const tsV6: PairingLink = { kind: 'tailscale', url: 'http://[fd7a:115c:a1e0::1]:7717/#token=x' };
  const tsHttps: PairingLink = { kind: 'tailscale', url: 'https://pod.example.ts.net/#token=x' };

  it('prefers https, which is the only address a phone can install', () => {
    expect(bestRemoteLink([local, lan, tsIp, tsName, tsHttps])).toBe(tsHttps);
    expect(sortLinks([local, lan, tsIp, tsName, tsHttps])).toEqual([tsHttps, tsName, tsIp, lan, local]);
  });

  it('prefers the Tailscale name, then its address, then the local network', () => {
    expect(bestRemoteLink([local, lan, tsIp, tsName])).toBe(tsName);
    expect(bestRemoteLink([local, lan, tsIp])).toBe(tsIp);
    expect(bestRemoteLink([local, lan, tsV6])).toBe(tsV6);
    expect(bestRemoteLink([tsV6, tsName])).toBe(tsName);
    expect(bestRemoteLink([local, lan])).toBe(lan);
  });

  it('never offers the loopback link to a phone', () => {
    expect(bestRemoteLink([local])).toBeNull();
    expect(bestRemoteLink([])).toBeNull();
  });

  it('sorts remote links first and keeps this Mac last', () => {
    expect(sortLinks([local, lan, tsIp, tsName])).toEqual([tsName, tsIp, lan, local]);
  });

  it('names each kind', () => {
    expect(linkKindLabel('local')).toBe('This Mac');
    expect(linkKindLabel('tailscale')).toBe('Tailscale');
    expect(linkKindLabel('lan')).toBe('Local network');
  });
});
