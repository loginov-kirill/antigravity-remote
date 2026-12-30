import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { deviceLabel, isIos, pushNeedsHomeScreen, pushSupported, urlBase64ToUint8Array } from './push.ts';

const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15';
const IPAD_DESKTOP = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15';
const ANDROID = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 Chrome/126 Mobile Safari/537.36';
const ANDROID_TABLET = 'Mozilla/5.0 (Linux; Android 14; Pixel Tablet) AppleWebKit/537.36 Chrome/126 Safari/537.36';

interface Device {
  ua: string;
  /** What Safari sets on a home screen app, and nothing else sets. */
  standalone?: boolean;
  /** What a manifest install reports through `(display-mode: standalone)`. */
  displayMode?: boolean;
  platform?: string;
  maxTouchPoints?: number;
  secure?: boolean;
  serviceWorker?: boolean;
}

/** A browser with only the parts these functions look at. */
function device({ ua, standalone, displayMode = false, platform = '', maxTouchPoints = 0, secure = true, serviceWorker = true }: Device) {
  const navigatorStub: Record<string, unknown> = { userAgent: ua, platform, maxTouchPoints };
  if (standalone !== undefined) navigatorStub.standalone = standalone;
  if (serviceWorker) navigatorStub.serviceWorker = {};
  vi.stubGlobal('navigator', navigatorStub);
  vi.stubGlobal('Notification', { permission: 'default' });
  vi.stubGlobal('window', {
    isSecureContext: secure,
    PushManager: function PushManager() {},
    matchMedia: () => ({ matches: displayMode }),
  });
}

describe('the VAPID key a browser subscription wants', () => {
  beforeEach(() => vi.unstubAllGlobals());
  afterEach(() => vi.unstubAllGlobals());

  it('turns url-safe base64 into the raw bytes', () => {
    expect(Array.from(urlBase64ToUint8Array('AQID'))).toEqual([1, 2, 3]);
  });

  it('pads a key whose length is not a multiple of four', () => {
    expect(Array.from(urlBase64ToUint8Array('AQ'))).toEqual([1]);
    expect(Array.from(urlBase64ToUint8Array('AQI'))).toEqual([1, 2]);
  });

  it('reads the two characters that differ from plain base64', () => {
    // "+/" in plain base64 are "-_" here, and both stand for bytes above 0xf8.
    expect(Array.from(urlBase64ToUint8Array('-_8'))).toEqual([251, 255]);
  });
});

describe('what each platform can do with push', () => {
  beforeEach(() => vi.unstubAllGlobals());
  afterEach(() => vi.unstubAllGlobals());

  it('knows an iPhone, an iPad in desktop mode and an Android phone apart', () => {
    device({ ua: IPHONE });
    expect(isIos()).toBe(true);
    device({ ua: IPAD_DESKTOP, platform: 'MacIntel', maxTouchPoints: 5 });
    expect(isIos()).toBe(true);
    device({ ua: ANDROID });
    expect(isIos()).toBe(false);
  });

  it('asks only iPhones and iPads for a home screen app first', () => {
    device({ ua: IPHONE, standalone: false });
    expect(pushNeedsHomeScreen()).toBe(true);
    device({ ua: IPHONE, standalone: true });
    expect(pushNeedsHomeScreen()).toBe(false);
    // An installed Android app subscribes like the tab it came from.
    device({ ua: ANDROID, displayMode: true });
    expect(pushNeedsHomeScreen()).toBe(false);
    device({ ua: ANDROID });
    expect(pushNeedsHomeScreen()).toBe(false);
  });

  it('has no push on an insecure address, which is every plain http one', () => {
    device({ ua: ANDROID });
    expect(pushSupported()).toBe(true);
    device({ ua: ANDROID, secure: false });
    expect(pushSupported()).toBe(false);
    // An http page gets no service worker at all, so this is the real state on one.
    device({ ua: ANDROID, secure: false, serviceWorker: false });
    expect(pushSupported()).toBe(false);
  });

  it('names the device without anything personal in the name', () => {
    device({ ua: ANDROID });
    expect(deviceLabel()).toBe('Android phone');
    device({ ua: ANDROID_TABLET });
    expect(deviceLabel()).toBe('Android tablet');
    device({ ua: IPHONE });
    expect(deviceLabel()).toBe('iPhone');
    device({ ua: IPAD_DESKTOP, platform: 'MacIntel', maxTouchPoints: 5 });
    expect(deviceLabel()).toBe('iPad');
  });
});
