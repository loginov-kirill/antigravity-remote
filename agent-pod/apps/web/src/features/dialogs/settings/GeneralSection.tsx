import { Monitor, Moon, Sun } from 'lucide-react';
import { PRODUCT_NAME } from '@pod/protocol';
import { ModelPicker } from '../../../components/ModelPicker.tsx';
import { PermissionPicker } from '../../../components/PermissionPicker.tsx';
import { useData } from '../../../state/store.ts';
import {
  SESSIONS_PER_PROJECT_MAX,
  SESSIONS_PER_PROJECT_MIN,
  modelDefaultsPatch,
  sessionsPerProjectPatch,
  togglePatch,
} from '../logic/settings.ts';
import { Row, SectionLabel, Segmented, SwitchRow } from '../parts.tsx';
import { Stepper, TextSetting } from './controls.tsx';
import { saveSettings } from './save.ts';

export function GeneralSection() {
  const settings = useData((s) => s.settings);
  const antigravity = useData((s) => s.host?.antigravity ?? null);

  return (
    <>
      <SectionLabel>Appearance</SectionLabel>
      <div className="dlg-rows">
        <Row label="Theme" hint="System follows the appearance of each device the page is open on.">
          <Segmented
            value={settings.theme}
            ariaLabel="Theme"
            onChange={(theme) => void saveSettings(theme === settings.theme ? null : { theme })}
            options={[
              { value: 'system', label: 'System', icon: <Monitor size={13} aria-hidden="true" /> },
              { value: 'dark', label: 'Dark', icon: <Moon size={13} aria-hidden="true" /> },
              { value: 'light', label: 'Light', icon: <Sun size={13} aria-hidden="true" /> },
            ]}
          />
        </Row>
        <Row
          label="Sessions shown per project"
          hint="The sidebar lists this many recent sessions per project. Running, waiting, unread and labeled ones always show."
        >
          <Stepper
            label="Sessions shown per project"
            value={settings.sidebarSessionsPerProject}
            min={SESSIONS_PER_PROJECT_MIN}
            max={SESSIONS_PER_PROJECT_MAX}
            onChange={(next) => void saveSettings(sessionsPerProjectPatch(settings.sidebarSessionsPerProject, next))}
          />
        </Row>
        <SwitchRow
          label="Group automation sessions separately"
          hint="Sessions started by automations get their own section at the bottom of the sidebar."
          checked={settings.sidebarGroupAutomations}
          onChange={(value) => void saveSettings(togglePatch(settings, 'sidebarGroupAutomations', value))}
        />
        <SwitchRow
          label="List checkboxes in answers"
          hint="Items of a list in an answer get a checkbox, so single items can be picked."
          checked={settings.listCheckboxes}
          onChange={(value) => void saveSettings(togglePatch(settings, 'listCheckboxes', value))}
        />
      </div>

      {antigravity?.found ? (
        <>
          <SectionLabel>Antigravity</SectionLabel>
          <div className="dlg-rows">
            <SwitchRow
              label="Show Antigravity conversations"
              hint={`Recent conversations of the Antigravity app appear as sessions, under the project of their folder, and can be steered from here while the app runs.${
                antigravity.running ? '' : ' The app is not running right now.'
              }`}
              checked={settings.antigravityMirror}
              onChange={(value) => void saveSettings(togglePatch(settings, 'antigravityMirror', value))}
            />
          </div>
        </>
      ) : null}

      <SectionLabel>New sessions</SectionLabel>
      <div className="dlg-rows">
        <Row label="Default permission mode" hint="Used until a project remembers its own choice.">
          <PermissionPicker
            variant="field"
            placement="bottom-end"
            mode={settings.defaultPermissionMode}
            onChange={(mode) =>
              void saveSettings(mode === settings.defaultPermissionMode ? null : { defaultPermissionMode: mode })
            }
          />
        </Row>
        <Row label="Default model and effort" hint="Default leaves the choice to Claude Code.">
          <ModelPicker
            variant="field"
            placement="bottom-end"
            model={settings.defaultModel}
            effort={settings.defaultEffort}
            onChange={(next) => void saveSettings(modelDefaultsPatch(settings, next))}
          />
        </Row>
        <SwitchRow
          label="Start new sessions in a fresh worktree"
          hint="Each session gets its own branch and folder, so parallel sessions never touch the same files. Only for git projects."
          checked={settings.worktreeByDefault}
          onChange={(value) => void saveSettings(togglePatch(settings, 'worktreeByDefault', value))}
        />
      </div>

      <SectionLabel>Worktrees</SectionLabel>
      <div className="dlg-rows">
        <TextSetting
          settingKey="worktreeRoot"
          label="Worktree folder"
          hint="New worktrees are created here, in a folder per project."
          placeholder="~/.agent-pod/worktrees"
          mono
        />
        <TextSetting
          settingKey="branchPrefix"
          label="Branch prefix"
          hint={`Put in front of the name of every branch ${PRODUCT_NAME} creates. Leave empty for none.`}
          placeholder="pod/"
          mono
        />
      </div>
    </>
  );
}
