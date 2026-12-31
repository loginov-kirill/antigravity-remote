import path from 'node:path';
import {
  DEFAULT_SETTINGS,
  type Automation,
  type Project,
  type Session,
  type Settings,
  type Workspace,
} from '@pod/protocol';
import type { Bus } from './bus.ts';
import { Collection } from './collection.ts';
import { JsonFile } from './json-file.ts';
import { TranscriptStore } from './transcripts.ts';

interface StateFile {
  version: 1;
  projects: Project[];
  workspaces: Workspace[];
  sessions: Session[];
  automations: Automation[];
}

/**
 * All durable state. Collections live in memory and are written to
 * `state.json` shortly after every change. Each mutation also publishes the
 * matching protocol event, so modules only ever touch the collections.
 */
export class Db {
  readonly projects: Collection<Project>;
  readonly workspaces: Collection<Workspace>;
  readonly sessions: Collection<Session>;
  readonly automations: Collection<Automation>;
  readonly transcripts: TranscriptStore;

  private settingsValue: Settings;
  private readonly stateFile: JsonFile<StateFile>;
  private readonly settingsFile: JsonFile<Settings>;

  constructor(dataDir: string, bus: Bus) {
    const statePath = path.join(dataDir, 'state.json');
    const settingsPath = path.join(dataDir, 'settings.json');

    this.stateFile = new JsonFile<StateFile>(statePath, () => ({
      version: 1,
      projects: this.projects.all(),
      workspaces: this.workspaces.all(),
      sessions: this.sessions.all(),
      automations: this.automations.all(),
    }));
    const save = () => this.stateFile.schedule();

    this.projects = new Collection<Project>('Project', (c) => {
      save();
      bus.publish(c.kind === 'upsert' ? { type: 'project.upsert', project: c.item } : { type: 'project.remove', id: c.id });
    });
    this.workspaces = new Collection<Workspace>('Workspace', (c) => {
      save();
      bus.publish(
        c.kind === 'upsert' ? { type: 'workspace.upsert', workspace: c.item } : { type: 'workspace.remove', id: c.id },
      );
    });
    this.sessions = new Collection<Session>('Session', (c) => {
      save();
      bus.publish(c.kind === 'upsert' ? { type: 'session.upsert', session: c.item } : { type: 'session.remove', id: c.id });
    });
    this.automations = new Collection<Automation>('Automation', (c) => {
      save();
      bus.publish(
        c.kind === 'upsert'
          ? { type: 'automation.upsert', automation: c.item }
          : { type: 'automation.remove', id: c.id },
      );
    });

    const state = JsonFile.read<StateFile>(statePath);
    if (state) {
      this.projects.hydrate(state.projects ?? []);
      this.workspaces.hydrate(state.workspaces ?? []);
      this.sessions.hydrate(state.sessions ?? []);
      this.automations.hydrate(state.automations ?? []);
    }

    const storedSettings = JsonFile.read<Partial<Settings>>(settingsPath) ?? {};
    this.settingsValue = {
      ...DEFAULT_SETTINGS,
      ...storedSettings,
      notifyOn: { ...DEFAULT_SETTINGS.notifyOn, ...(storedSettings.notifyOn ?? {}) },
    };
    this.settingsFile = new JsonFile<Settings>(settingsPath, () => this.settingsValue);

    this.transcripts = new TranscriptStore(dataDir, bus);
    this.bus = bus;
  }

  private readonly bus: Bus;

  get settings(): Settings {
    return this.settingsValue;
  }

  updateSettings(patch: Partial<Settings>): Settings {
    this.settingsValue = {
      ...this.settingsValue,
      ...patch,
      notifyOn: { ...this.settingsValue.notifyOn, ...(patch.notifyOn ?? {}) },
    };
    this.settingsFile.schedule();
    this.bus.publish({ type: 'settings', settings: this.settingsValue });
    return this.settingsValue;
  }

  /** Write pending state and settings. */
  flush(): void {
    this.stateFile.flush();
    this.settingsFile.flush();
  }

  /** Flush, and wait until the transcripts are on disk too. Safe to call more than once. */
  async close(): Promise<void> {
    this.flush();
    await this.transcripts.close();
  }
}
