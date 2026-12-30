import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { LABEL_COLORS, type LabelColorId } from '@pod/protocol';
import { createLogger } from '../../core/log.ts';
import { run } from '../../util/exec.ts';

const log = createLogger('hud-colors');

const VALID_LABELS = new Set<string>(LABEL_COLORS.map((color) => color.id));
const HUD_BRIDGE_PORT = 17389;
const HUD_PLIST_NAME = 'com.solotounicorn.AntigravityHUD.plist';

export interface HudColorState {
  /** Keyed by Antigravity conversationId or `cc:<claudeSessionId>`. */
  labels: Record<string, { label: LabelColorId | null; updatedAt: number }>;
  token: string | null;
}

/**
 * Bidirectional 7-color conversation label bridge with `AntigravityHUD` on the
 * same Mac, so color tags set in Pod immediately appear on Antigravity Desktop
 * and iPhone (`AntigravityRemote`), and vice versa, with last-write-wins.
 */
export class HudColorBridge {
  private readonly plistFile: string;
  private cachedMtimeMs = -1;
  private cached: HudColorState = { labels: {}, token: null };

  constructor(
    private readonly env: NodeJS.ProcessEnv,
    homeDir: string = os.homedir(),
    private readonly enabled = true,
  ) {
    this.plistFile = path.join(homeDir, 'Library', 'Preferences', HUD_PLIST_NAME);
  }

  async read(): Promise<HudColorState> {
    if (!this.enabled) return this.cached;
    let stat: fs.Stats;
    try {
      stat = fs.statSync(this.plistFile);
    } catch {
      return this.cached;
    }
    if (stat.mtimeMs === this.cachedMtimeMs) return this.cached;

    try {
      const out = await run('/usr/bin/plutil', ['-convert', 'json', '-o', '-', this.plistFile], {
        env: this.env,
        timeoutMs: 2_500,
      });
      const raw = JSON.parse(out.stdout) as Record<string, unknown>;
      const rawTags = (raw.chatColorTagsV1 ?? {}) as Record<string, unknown>;
      const rawTimes = (raw.chatColorUpdatedAtMsV1 ?? {}) as Record<string, unknown>;
      const labels: HudColorState['labels'] = {};

      const allKeys = new Set<string>([...Object.keys(rawTags), ...Object.keys(rawTimes)]);
      for (const key of allKeys) {
        if (!key) continue;
        const tag = typeof rawTags[key] === 'string' ? rawTags[key].trim().toLowerCase() : '';
        const valid = VALID_LABELS.has(tag) ? (tag as LabelColorId) : null;
        const tsRaw = Number(rawTimes[key]);
        const updatedAt = Number.isFinite(tsRaw) && tsRaw > 0 ? tsRaw : valid ? Math.floor(stat.mtimeMs) : 0;
        if (valid || updatedAt > 0) {
          labels[key] = { label: valid, updatedAt };
        }
      }

      const token =
        typeof raw.watchBridgeAuthToken === 'string' && raw.watchBridgeAuthToken.trim()
          ? raw.watchBridgeAuthToken.trim()
          : null;

      this.cachedMtimeMs = stat.mtimeMs;
      this.cached = { labels, token };
    } catch (err) {
      log.debug('Could not read AntigravityHUD preferences', err);
    }
    return this.cached;
  }

  /** Push a local label edit to AntigravityHUD (`127.0.0.1:17389`) when running. */
  async push(externalChatId: string, label: LabelColorId | null): Promise<void> {
    if (!this.enabled || !externalChatId) return;
    const state = await this.read();
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (state.token) headers.Authorization = `Bearer ${state.token}`;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 1_800);
    try {
      const res = await fetch(`http://127.0.0.1:${HUD_BRIDGE_PORT}/api/chat/${encodeURIComponent(externalChatId)}/color`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ color: label ?? 'none' }),
        signal: controller.signal,
      });
      if (res.ok) {
        // Force a fresh plist read on the next scan.
        this.cachedMtimeMs = -1;
      }
    } catch {
      // AntigravityHUD is optional; silence when not running.
    } finally {
      clearTimeout(timer);
    }
  }
}
