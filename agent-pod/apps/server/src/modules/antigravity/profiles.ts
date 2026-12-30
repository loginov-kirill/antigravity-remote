import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export interface AntigravityProfile {
  id: string;
  label: string;
  userDataDir: string;
  homeDir: string;
  isPrimary: boolean;
  runningPid: number | null;
  devToolsPort: number | null;
  account: string | null;
}

export interface ProfileDiscoveryOptions {
  homeDir?: string;
  /** Explicit DevToolsActivePort files (used by unit tests or custom layouts). */
  portFiles?: string[];
}

function expandTilde(raw: string, homeDir: string): string {
  if (raw === '~') return homeDir;
  if (raw.startsWith('~/')) return path.join(homeDir, raw.slice(2));
  return raw;
}

function isPidAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === 'EPERM';
  }
}

/** Electron writes SingletonLock as a symlink to `<hostname>-<pid>`. */
export function readSingletonPid(userDataDir: string): number | null {
  try {
    const target = fs.readlinkSync(path.join(userDataDir, 'SingletonLock'));
    const dash = target.lastIndexOf('-');
    if (dash < 0) return null;
    const pid = Number(target.slice(dash + 1));
    return isPidAlive(pid) ? pid : null;
  } catch {
    return null;
  }
}

export function readPortFile(file: string): number | null {
  try {
    const first = fs.readFileSync(file, 'utf8').split('\n')[0]?.trim() ?? '';
    const port = Number(first);
    return Number.isInteger(port) && port > 0 && port <= 65535 ? port : null;
  } catch {
    return null;
  }
}

function readAccountUsername(userDataDir: string): string | null {
  try {
    const raw = JSON.parse(fs.readFileSync(path.join(userDataDir, 'app_storage.json'), 'utf8')) as Record<string, unknown>;
    const user = raw['jetski.onboarding.lastLoginUsername'];
    return typeof user === 'string' && user.trim() ? user.trim() : null;
  } catch {
    return null;
  }
}

function profileIdOfDir(dir: string, defaultDir: string): string {
  if (path.resolve(dir) === path.resolve(defaultDir)) return 'main';
  const base = path.basename(dir).replace(/^Antigravity/i, '').replace(/^[\s_-]+|[\s_-]+$/g, '');
  return base ? base.toLowerCase() : 'main';
}

function defaultLabelOf(id: string): string {
  return id === 'main' ? 'Main' : `Client ${id.toUpperCase()}`;
}

/**
 * Discover all Antigravity desktop client profiles on this machine:
 * 1. Explicit `~/.gemini/config/agy_profiles.json` registry entries
 * 2. Every `~/Library/Application Support/Antigravity*` Electron user-data folder
 * 3. Any explicit `portFiles` supplied by tests
 */
export function discoverProfiles(opts: ProfileDiscoveryOptions = {}): AntigravityProfile[] {
  const homeDir = opts.homeDir ?? os.homedir();
  const supportRoot = path.join(homeDir, 'Library', 'Application Support');
  const defaultUserData = path.join(supportRoot, 'Antigravity');
  const registryFile = path.join(homeDir, '.gemini', 'config', 'agy_profiles.json');

  const byDir = new Map<string, AntigravityProfile>();
  const add = (entry: Omit<AntigravityProfile, 'runningPid' | 'devToolsPort' | 'account'>, portFile?: string) => {
    const key = path.resolve(entry.userDataDir);
    if (byDir.has(key)) return;
    const runningPid = readSingletonPid(entry.userDataDir);
    const devToolsPort = readPortFile(portFile ?? path.join(entry.userDataDir, 'DevToolsActivePort'));
    const account = readAccountUsername(entry.userDataDir);
    byDir.set(key, { ...entry, runningPid, devToolsPort, account });
  };

  // Explicit port files (important for hermetic tests where Application Support is not used).
  if (opts.portFiles?.length) {
    const nonStandard = opts.portFiles.filter((file) => !file.startsWith(supportRoot));
    if (nonStandard.length === opts.portFiles.length) {
      opts.portFiles.forEach((file, index) => {
        const dir = path.dirname(file);
        const id = index === 0 ? 'main' : `client-${index + 1}`;
        add({ id, label: defaultLabelOf(id), userDataDir: dir, homeDir, isPrimary: index === 0 }, file);
      });
      return [...byDir.values()];
    }
  }

  try {
    const parsed = JSON.parse(fs.readFileSync(registryFile, 'utf8')) as { profiles?: Record<string, unknown>[] };
    for (const raw of parsed.profiles ?? []) {
      const id = typeof raw?.id === 'string' ? raw.id.trim() : '';
      if (!id) continue;
      const userDataDir = expandTilde(
        typeof raw.userDataDir === 'string' && raw.userDataDir.trim()
          ? raw.userDataDir.trim()
          : path.join(supportRoot, `Antigravity-${id}`),
        homeDir,
      );
      const profileHome = expandTilde(typeof raw.homeDir === 'string' && raw.homeDir.trim() ? raw.homeDir.trim() : homeDir, homeDir);
      const label = typeof raw.label === 'string' && raw.label.trim() ? raw.label.trim() : defaultLabelOf(id);
      const isPrimary = typeof raw.primary === 'boolean' ? raw.primary : path.resolve(userDataDir) === path.resolve(defaultUserData);
      add({ id, label, userDataDir, homeDir: profileHome, isPrimary });
    }
  } catch {
    // Registry is optional.
  }

  const candidateDirs = [defaultUserData];
  try {
    for (const child of fs.readdirSync(supportRoot).sort()) {
      if (!child.startsWith('Antigravity')) continue;
      if (child === 'AntigravityHUD' || child.endsWith('-backup')) continue;
      candidateDirs.push(path.join(supportRoot, child));
    }
  } catch {
    // No Application Support folder (Linux or test sandbox).
  }

  for (const file of opts.portFiles ?? []) {
    candidateDirs.push(path.dirname(file));
  }

  for (const dir of candidateDirs) {
    if (byDir.has(path.resolve(dir))) continue;
    const hasPort = fs.existsSync(path.join(dir, 'DevToolsActivePort'));
    const hasStorage = fs.existsSync(path.join(dir, 'Session Storage')) || fs.existsSync(path.join(dir, 'Local Storage'));
    if (!hasPort && !hasStorage) continue;
    const id = profileIdOfDir(dir, defaultUserData);
    add({
      id,
      label: defaultLabelOf(id),
      userDataDir: dir,
      homeDir,
      isPrimary: path.resolve(dir) === path.resolve(defaultUserData),
    });
  }

  return [...byDir.values()].sort((a, b) => Number(b.isPrimary) - Number(a.isPrimary));
}

/**
 * Live `(profile, port)` pairs. When at least one profile has a verified live
 * Electron `SingletonLock` PID, leftover `DevToolsActivePort` files from
 * crashed or closed profiles are filtered out so CDP never stalls on dead ports.
 */
export function liveProfilePorts(profiles: AntigravityProfile[]): { profile: AntigravityProfile; port: number }[] {
  const seenPorts = new Set<number>();
  const withPorts: { profile: AntigravityProfile; port: number }[] = [];
  let sawVerifiedPid = false;
  for (const profile of profiles) {
    if (!profile.devToolsPort || seenPorts.has(profile.devToolsPort)) continue;
    seenPorts.add(profile.devToolsPort);
    if (profile.runningPid !== null) sawVerifiedPid = true;
    withPorts.push({ profile, port: profile.devToolsPort });
  }
  return sawVerifiedPid ? withPorts.filter((entry) => entry.profile.runningPid !== null) : withPorts;
}
