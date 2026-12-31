import { describe, expect, it } from 'vitest';
import type { Project, RateLimitInfo, Session } from '@pod/protocol';
import { buildSidebarModel, seeAllToggle, type SidebarSettings } from '../../lib/sessions.ts';
import {
  quotaRows,
  remoteAccessLabel,
  rowAfterMove,
  tabStopRow,
  timeLeft,
  usageMeters,
  visibleRowOrder,
} from './helpers.ts';

const project = (id: string, over: Partial<Project> = {}): Project => ({
  id,
  name: id,
  path: `/repo/${id}`,
  isGitRepo: true,
  defaultBranch: 'main',
  createdAt: 0,
  lastActivityAt: 0,
  collapsed: false,
  showAll: false,
  defaultModel: null,
  defaultEffort: null,
  defaultPermissionMode: null,
  isAutomation: false,
  isChats: false,
  setupScript: null,
  checkCommand: null,
  copyOnCreate: [],
  ...over,
});

// Each session is one tick older than the one before it, so the first one made is the newest.
let clock = 1_000_000;
const session = (id: string, projectId: string, over: Partial<Session> = {}): Session => ({
  id,
  projectId,
  workspaceId: 'w',
  title: id,
  titleSource: 'auto',
  claudeSessionId: null,
  phase: 'idle',
  activity: null,
  subagentCount: 0,
  pendingRequestCount: 0,
  label: null,
  labelUpdatedAt: 0,
  pinned: false,
  archived: false,
  model: null,
  effort: null,
  permissionMode: 'default',
  origin: 'user',
  automationId: null,
  createdAt: clock,
  updatedAt: clock--,
  completedAt: null,
  usage: {
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    cacheCreationTokens: 0,
    costUsd: 0,
    turns: 0,
    contextFill: null,
  },
  queue: [],
  lastAnswerPreview: null,
  lastError: null,
  transcriptLength: 0,
  ...over,
});

const settings: SidebarSettings = {
  sidebarSessionsPerProject: 2,
  sidebarGroupAutomations: true,
  sidebarSessionSort: 'recent',
  sidebarProjectSort: 'name',
};
const allOpen = { pinnedCollapsed: false, quietExpanded: true, automationsExpanded: true, archivedExpanded: true };

function model(projects: Project[], sessions: Session[], selectedSessionId: string | null = null) {
  return buildSidebarModel({ now: 0, projects, sessions, settings, selectedSessionId });
}

describe('visibleRowOrder', () => {
  const projects = [project('alpha'), project('beta'), project('cron', { isAutomation: true })];
  const sessions = [
    session('pin', 'beta', { pinned: true }),
    session('a1', 'alpha'),
    session('a2', 'alpha'),
    session('a3', 'alpha'),
    session('b1', 'beta'),
    session('c1', 'cron', { origin: 'automation' }),
    session('old', 'alpha', { archived: true }),
  ];

  it('walks pinned, projects, automations and archived from top to bottom', () => {
    expect(visibleRowOrder(model(projects, sessions), allOpen)).toEqual(['pin', 'a1', 'a2', 'b1', 'c1', 'old']);
  });

  it('skips rows hidden behind "See all" and includes them once the project shows all', () => {
    const expanded = [project('alpha', { showAll: true }), project('beta')];
    expect(visibleRowOrder(model(expanded, sessions), allOpen)).toEqual(['pin', 'a1', 'a2', 'a3', 'b1', 'old']);
  });

  it('leaves out collapsed sections and collapsed projects', () => {
    const collapsed = [project('alpha', { collapsed: true }), project('beta'), project('cron', { isAutomation: true })];
    const order = visibleRowOrder(model(collapsed, sessions), {
      pinnedCollapsed: true,
      quietExpanded: false,
      automationsExpanded: false,
      archivedExpanded: false,
    });
    expect(order).toEqual(['b1']);
  });

  it('walks the open chat of a collapsed project, which stays on screen', () => {
    const collapsed = [project('alpha', { collapsed: true }), project('beta')];
    const order = visibleRowOrder(model(collapsed, sessions, 'a3'), { ...allOpen, archivedExpanded: false });
    expect(order).toEqual(['pin', 'a3', 'b1']);
  });

  it('never lists a session twice', () => {
    const order = visibleRowOrder(model(projects, sessions, 'a3'), allOpen);
    expect(new Set(order).size).toBe(order.length);
    expect(order).toContain('a3');
  });
});

describe('rowAfterMove', () => {
  const order = ['a', 'b', 'c'];

  it('moves one row at a time', () => {
    expect(rowAfterMove(order, 'a', 'down')).toBe('b');
    expect(rowAfterMove(order, 'c', 'up')).toBe('b');
  });

  it('stops at both ends instead of wrapping', () => {
    expect(rowAfterMove(order, 'c', 'down')).toBeNull();
    expect(rowAfterMove(order, 'a', 'up')).toBeNull();
  });

  it('jumps to the first and the last row', () => {
    expect(rowAfterMove(order, 'b', 'first')).toBe('a');
    expect(rowAfterMove(order, 'b', 'last')).toBe('c');
    expect(rowAfterMove(order, 'a', 'first')).toBeNull();
    expect(rowAfterMove(order, 'c', 'last')).toBeNull();
  });

  it('recovers when the focused row is no longer listed', () => {
    expect(rowAfterMove(order, 'gone', 'down')).toBe('a');
    expect(rowAfterMove(order, 'gone', 'up')).toBe('c');
    expect(rowAfterMove(order, null, 'down')).toBe('a');
  });

  it('has nowhere to go in an empty list', () => {
    expect(rowAfterMove([], 'a', 'down')).toBeNull();
    expect(rowAfterMove([], null, 'first')).toBeNull();
  });
});

describe('tabStopRow', () => {
  it('is the open session when it is on screen', () => {
    expect(tabStopRow(['a', 'b'], 'b')).toBe('b');
  });

  it('falls back to the first row', () => {
    expect(tabStopRow(['a', 'b'], 'hidden')).toBe('a');
    expect(tabStopRow(['a', 'b'], null)).toBe('a');
    expect(tabStopRow([], 'a')).toBeNull();
  });
});

describe('seeAllToggle', () => {
  const four = () => [session('s1', 'p'), session('s2', 'p'), session('s3', 'p'), session('s4', 'p')];
  const groupOf = (p: Project, sessions: Session[], selected: string | null = null) => {
    const group = model([p], sessions, selected).projects[0];
    if (!group) throw new Error('expected one project group');
    return group;
  };

  it('offers "See all" with the total number of sessions when some are hidden', () => {
    expect(seeAllToggle(groupOf(project('p'), four()))).toEqual({ label: 'See all (4)', showAll: true });
  });

  it('offers nothing when the short list already shows everything', () => {
    expect(seeAllToggle(groupOf(project('p'), four().slice(0, 2)))).toBeNull();
    expect(seeAllToggle(groupOf(project('p'), []))).toBeNull();
  });

  it('offers "See less" only when collapsing would hide something', () => {
    const open = project('p', { showAll: true });
    expect(seeAllToggle(groupOf(open, four()))).toEqual({ label: 'See less', showAll: false });
    expect(seeAllToggle(groupOf(open, four().slice(0, 2)))).toBeNull();
  });

  it('does not count sessions the short list must keep: live, unread, failed, labeled or open', () => {
    const open = project('p', { showAll: true });
    const kept = [
      session('s1', 'p'),
      session('s2', 'p'),
      session('s3', 'p', { phase: 'running' }),
      session('s4', 'p', { label: 'red' }),
      session('s5', 'p'),
    ];
    expect(seeAllToggle(groupOf(open, kept, 's5'))).toBeNull();
    expect(seeAllToggle(groupOf(open, kept))).toEqual({ label: 'See less', showAll: false });
  });
});

describe('timeLeft', () => {
  const now = 1_700_000_000_000;
  const minutes = (n: number) => now + n * 60_000;

  it('formats minutes, hours and days', () => {
    expect(timeLeft(minutes(12), now)).toBe('12m');
    expect(timeLeft(minutes(60), now)).toBe('1h');
    expect(timeLeft(minutes(125), now)).toBe('2h 5m');
    expect(timeLeft(minutes(24 * 60), now)).toBe('1d');
    expect(timeLeft(minutes(3 * 24 * 60 + 4 * 60 + 20), now)).toBe('3d 4h');
  });

  it('rounds up so the last minute never reads as zero', () => {
    expect(timeLeft(now + 1_000, now)).toBe('1m');
    expect(timeLeft(now + 61_000, now)).toBe('2m');
  });

  it('says nothing when the time is unknown or already passed', () => {
    expect(timeLeft(null, now)).toBeNull();
    expect(timeLeft(undefined, now)).toBeNull();
    expect(timeLeft(now, now)).toBeNull();
    expect(timeLeft(now - 5_000, now)).toBeNull();
  });
});

describe('usageMeters', () => {
  const now = 1_700_000_000_000;
  const limit = (over: Partial<RateLimitInfo> = {}): RateLimitInfo => ({
    status: 'allowed',
    utilization: 0.42,
    resetsAt: now + 90 * 60_000,
    limitType: 'five_hour',
    fiveHour: { utilization: 0.42, resetsAt: now + 90 * 60_000 },
    sevenDay: { utilization: 0.18, resetsAt: now + 3 * 24 * 60 * 60_000 },
    updatedAt: now,
    ...over,
  });

  it('is empty without a reported utilization', () => {
    expect(usageMeters(null, now)).toEqual([]);
    expect(usageMeters(undefined, now)).toEqual([]);
    expect(usageMeters(limit({ utilization: null, fiveHour: null, sevenDay: null }), now)).toEqual([]);
    expect(usageMeters(limit({ utilization: Number.NaN, fiveHour: null, sevenDay: null }), now)).toEqual([]);
  });

  it('shows the five-hour window and the week, each with its own reset', () => {
    expect(usageMeters(limit(), now)).toEqual([
      { label: '5h', hint: 'Five-hour session limit', percent: 42, tone: 'normal', left: '1h 30m' },
      { label: 'Wk', hint: 'Seven-day limit', percent: 18, tone: 'normal', left: '3d' },
    ]);
  });

  it('keeps the window Claude Code reported when only one arrives', () => {
    const meters = usageMeters(limit({ sevenDay: null }), now);
    expect(meters.map((meter) => meter.label)).toEqual(['5h']);
  });

  it('falls back to one unnamed meter when no window is reported', () => {
    expect(usageMeters(limit({ fiveHour: null, sevenDay: null, limitType: null }), now)).toEqual([
      { label: '', hint: 'Usage limit', percent: 42, tone: 'normal', left: '1h 30m' },
    ]);
  });

  it('turns orange above 80% and not at 80% exactly', () => {
    const tones = (five: number) => usageMeters(limit({ fiveHour: { utilization: five, resetsAt: null } }), now)[0]?.tone;
    expect(tones(0.8)).toBe('normal');
    expect(tones(0.81)).toBe('warn');
  });

  it('turns red only on the window that refused the request', () => {
    const meters = usageMeters(limit({ status: 'rejected', limitType: 'seven_day', fiveHour: { utilization: 0.3, resetsAt: null } }), now);
    expect(meters.map((meter) => meter.tone)).toEqual(['normal', 'full']);
  });

  it('turns red on a full window when the refusal names none', () => {
    const meters = usageMeters(
      limit({ status: 'rejected', limitType: null, fiveHour: { utilization: 1, resetsAt: null } }),
      now,
    );
    expect(meters.map((meter) => meter.tone)).toEqual(['full', 'normal']);
  });

  it('keeps the bar inside 0 to 100', () => {
    const percent = (value: number) =>
      usageMeters(limit({ fiveHour: { utilization: value, resetsAt: null } }), now)[0]?.percent;
    expect(percent(1.4)).toBe(100);
    expect(percent(-0.2)).toBe(0);
  });
});

describe('quotaRows', () => {
  const now = 1_700_000_000_000;
  const bucket = (label: string, usedPercent: number, minutes: number | null = null) => ({
    id: label,
    label,
    usedPercent,
    remainingPercent: 100 - usedPercent,
    resetsAt: minutes === null ? null : now + minutes * 60_000,
  });

  it('puts both windows of a pool on one row', () => {
    const rows = quotaRows([bucket('Gemini 5h', 44, 181), bucket('Gemini Week', 36, 6 * 24 * 60), bucket('Claude 3P 5h', 0)], now);
    expect(rows).toEqual([
      {
        label: 'Gemini',
        meters: [
          { label: '5h', hint: 'Gemini, five-hour limit', percent: 44, tone: 'normal', left: '3h 1m' },
          { label: 'Wk', hint: 'Gemini, weekly limit', percent: 36, tone: 'normal', left: '6d' },
        ],
      },
      { label: 'Claude 3P', meters: [{ label: '5h', hint: 'Claude 3P, five-hour limit', percent: 0, tone: 'normal', left: null }] },
    ]);
  });

  it('colors a pool that runs low and one that ran out', () => {
    const tones = quotaRows([bucket('Gemini 5h', 85), bucket('Gemini Week', 100)], now)[0]?.meters.map((meter) => meter.tone);
    expect(tones).toEqual(['warn', 'full']);
  });

  it('is empty without quotas', () => {
    expect(quotaRows(undefined, now)).toEqual([]);
  });
});

describe('remoteAccessLabel', () => {
  const local = { kind: 'local' as const, url: 'http://localhost:7717' };

  it('reads "This Mac only" while nothing but loopback is served', () => {
    expect(remoteAccessLabel({ enabled: false, urls: [local] })).toEqual({ on: false, text: 'This Mac only' });
    expect(remoteAccessLabel(null)).toEqual({ on: false, text: 'This Mac only' });
    expect(remoteAccessLabel(undefined, 'darwin')).toEqual({ on: false, text: 'This Mac only' });
  });

  it('names the host generically on other platforms', () => {
    expect(remoteAccessLabel({ enabled: false, urls: [local] }, 'linux').text).toBe('This computer only');
  });

  it('reports Tailscale when the daemon serves a Tailscale address', () => {
    const urls = [local, { kind: 'tailscale' as const, url: 'http://pod.example.ts.net:7717' }];
    expect(remoteAccessLabel({ enabled: true, urls })).toEqual({ on: true, text: 'Tailscale on' });
  });

  it('prefers Tailscale over LAN and reports LAN on its own', () => {
    const lan = { kind: 'lan' as const, url: 'http://lan.example:7717' };
    const tailscale = { kind: 'tailscale' as const, url: 'http://pod.example.ts.net:7717' };
    expect(remoteAccessLabel({ enabled: true, urls: [local, lan, tailscale] }).text).toBe('Tailscale on');
    expect(remoteAccessLabel({ enabled: true, urls: [local, lan] })).toEqual({ on: true, text: 'LAN on' });
  });

  it('does not trust the address list while remote access is off', () => {
    const urls = [local, { kind: 'tailscale' as const, url: 'http://pod.example.ts.net:7717' }];
    expect(remoteAccessLabel({ enabled: false, urls }).on).toBe(false);
  });
});
