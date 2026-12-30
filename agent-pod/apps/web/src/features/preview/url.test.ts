import { describe, expect, it } from 'vitest';
import type { ListeningPort } from '@pod/protocol';
import {
  hostForUrl,
  isBlockedMixedContent,
  isLocalOnly,
  isLoopbackHost,
  normalizePreviewUrl,
  portOfUrl,
  previewUrlForPort,
  sortPorts,
} from './url.ts';

const MAC = '127.0.0.1';
const TAILNET = 'studio.example-tailnet.ts.net';

function port(number: number, over: Partial<ListeningPort> = {}): ListeningPort {
  return { port: number, process: 'node', pid: number, address: '*', workspaceId: null, ...over };
}

describe('previewUrlForPort', () => {
  it('uses the hostname the page itself was opened on', () => {
    expect(previewUrlForPort(MAC, 5173)).toBe('http://127.0.0.1:5173');
    expect(previewUrlForPort(TAILNET, 3000)).toBe(`http://${TAILNET}:3000`);
  });

  it('brackets an IPv6 hostname', () => {
    expect(previewUrlForPort('::1', 8080)).toBe('http://[::1]:8080');
    expect(previewUrlForPort('[::1]', 8080)).toBe('http://[::1]:8080');
    expect(hostForUrl('fd7a:115c::1')).toBe('[fd7a:115c::1]');
  });

  it('falls back to localhost without a page hostname', () => {
    expect(previewUrlForPort('', 3000)).toBe('http://localhost:3000');
  });
});

describe('isLoopbackHost', () => {
  it('recognizes the loopback names', () => {
    for (const host of ['localhost', 'LOCALHOST', '127.0.0.1', '::1', '[::1]', 'app.localhost']) {
      expect(isLoopbackHost(host), host).toBe(true);
    }
  });

  it('does not treat other hosts as loopback', () => {
    for (const host of [TAILNET, '192.0.2.7', '198.51.100.20', '0.0.0.0', '*', 'localhost.example.com']) {
      expect(isLoopbackHost(host), host).toBe(false);
    }
  });
});

describe('normalizePreviewUrl', () => {
  it('rejects empty and unusable input', () => {
    expect(normalizePreviewUrl('', MAC)).toBeNull();
    expect(normalizePreviewUrl('   ', MAC)).toBeNull();
    expect(normalizePreviewUrl('http://', MAC)).toBeNull();
    expect(normalizePreviewUrl('not a url', MAC)).toBeNull();
  });

  it('reads a bare port as a port on the Mac', () => {
    expect(normalizePreviewUrl('5173', MAC)).toBe('http://127.0.0.1:5173');
    expect(normalizePreviewUrl(':3000', TAILNET)).toBe(`http://${TAILNET}:3000`);
    expect(normalizePreviewUrl(' 8080/docs?x=1 ', MAC)).toBe('http://127.0.0.1:8080/docs?x=1');
  });

  it('rejects a port outside the valid range', () => {
    expect(normalizePreviewUrl('99999', MAC)).toBeNull();
  });

  it('adds http when the scheme is missing', () => {
    expect(normalizePreviewUrl('example.com/app', MAC)).toBe('http://example.com/app');
    expect(normalizePreviewUrl('localhost:3000', MAC)).toBe('http://localhost:3000/');
  });

  it('keeps an explicit https address', () => {
    expect(normalizePreviewUrl('https://example.com/a?b=1#c', MAC)).toBe('https://example.com/a?b=1#c');
  });

  it('points localhost at the Mac when the page runs on another device', () => {
    expect(normalizePreviewUrl('http://localhost:5173/login', TAILNET)).toBe(`http://${TAILNET}:5173/login`);
    expect(normalizePreviewUrl('127.0.0.1:3000', TAILNET)).toBe(`http://${TAILNET}:3000/`);
    expect(normalizePreviewUrl('http://[::1]:3000/', TAILNET)).toBe(`http://${TAILNET}:3000/`);
  });

  it('leaves localhost alone on the Mac itself', () => {
    expect(normalizePreviewUrl('http://localhost:5173/', MAC)).toBe('http://localhost:5173/');
  });

  it('replaces the listen-on-everything address, which no browser can open', () => {
    expect(normalizePreviewUrl('http://0.0.0.0:4321/', MAC)).toBe('http://127.0.0.1:4321/');
    expect(normalizePreviewUrl('0.0.0.0:4321', TAILNET)).toBe(`http://${TAILNET}:4321/`);
  });

  it('leaves other hosts untouched on a remote page', () => {
    expect(normalizePreviewUrl('http://198.51.100.20:3000/', TAILNET)).toBe('http://198.51.100.20:3000/');
  });

  it('refuses schemes a frame must never load', () => {
    expect(normalizePreviewUrl('javascript:alert(1)', MAC)).toBeNull();
    expect(normalizePreviewUrl('file:///etc/hosts', MAC)).toBeNull();
    expect(normalizePreviewUrl('data:text/html,hi', MAC)).toBeNull();
    expect(normalizePreviewUrl('ftp://example.com/', MAC)).toBeNull();
  });
});

describe('sortPorts', () => {
  const ports = [
    port(8080),
    port(5173, { workspaceId: 'ws_b' }),
    port(3000, { workspaceId: 'ws_a' }),
    port(7717, { process: 'pod' }),
    port(3001, { workspaceId: 'ws_a' }),
  ];

  it('lists the ports of this workspace first, then by number', () => {
    expect(sortPorts(ports, 'ws_a').map((p) => p.port)).toEqual([3000, 3001, 5173, 7717, 8080]);
    expect(sortPorts(ports, 'ws_b').map((p) => p.port)).toEqual([5173, 3000, 3001, 7717, 8080]);
  });

  it('leaves out the port the page itself is served from', () => {
    expect(sortPorts(ports, 'ws_a', 7717).map((p) => p.port)).toEqual([3000, 3001, 5173, 8080]);
    expect(sortPorts(ports, 'ws_a', null)).toHaveLength(5);
  });

  it('does not reorder the list it was given', () => {
    sortPorts(ports, 'ws_b');
    expect(ports.map((p) => p.port)).toEqual([8080, 5173, 3000, 7717, 3001]);
  });
});

describe('port and address checks', () => {
  it('finds the port of a URL, including scheme defaults', () => {
    expect(portOfUrl('http://127.0.0.1:5173/x')).toBe(5173);
    expect(portOfUrl('http://example.com/')).toBe(80);
    expect(portOfUrl('https://example.com/')).toBe(443);
    expect(portOfUrl('nonsense')).toBeNull();
  });

  it('knows which listen addresses are reachable from another device', () => {
    expect(isLocalOnly('127.0.0.1')).toBe(true);
    expect(isLocalOnly('::1')).toBe(true);
    expect(isLocalOnly('localhost')).toBe(true);
    expect(isLocalOnly('*')).toBe(false);
    expect(isLocalOnly('0.0.0.0')).toBe(false);
    expect(isLocalOnly('192.0.2.7')).toBe(false);
  });

  it('flags plain http inside an https page, except from loopback', () => {
    expect(isBlockedMixedContent('https:', `http://${TAILNET}:3000/`)).toBe(true);
    expect(isBlockedMixedContent('https:', 'http://127.0.0.1:3000/')).toBe(false);
    expect(isBlockedMixedContent('https:', 'https://example.com/')).toBe(false);
    expect(isBlockedMixedContent('http:', `http://${TAILNET}:3000/`)).toBe(false);
  });
});
