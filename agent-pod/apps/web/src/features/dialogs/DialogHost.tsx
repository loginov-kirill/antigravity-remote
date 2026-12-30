import { AutomationDialog } from '../automations/AutomationDialog.tsx';
import { isUserProject } from '../../lib/sessions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { CheckpointsDialog } from '../checkpoints/CheckpointsDialog.tsx';
import { CompareDialog } from '../comparisons/CompareDialog.tsx';
import { AddProjectDialog } from './AddProjectDialog.tsx';
import { CommandPalette } from './CommandPalette.tsx';
import { ImportSessionsDialog } from './ImportSessionsDialog.tsx';
import { NewSessionDialog } from './NewSessionDialog.tsx';
import { NewWorkspaceDialog } from './NewWorkspaceDialog.tsx';
import { PairingDialog } from './PairingDialog.tsx';
import { ProjectSettingsDialog } from './ProjectSettingsDialog.tsx';
import { SettingsDialog } from './SettingsDialog.tsx';
import './dialogs.css';

/** Renders the one dialog described by the UI state. Mounted once, at the app root. */
export function DialogHost() {
  const dialog = useUi((s) => s.dialog);
  const hasProjects = useData((s) => Object.values(s.projects).some(isUserProject));
  if (!dialog) return null;

  // Keys make every dialog a fresh mount, so form state never leaks from one
  // target to the next and focus is placed again.
  switch (dialog.kind) {
    case 'new-session':
      // Nothing to start a session in yet: adding a project is the first step.
      if (!hasProjects) return <AddProjectDialog key="add-project" />;
      return (
        <NewSessionDialog
          key={`new-session:${dialog.projectId ?? ''}:${dialog.workspaceId ?? ''}:${dialog.engine ?? ''}`}
          projectId={dialog.projectId}
          workspaceId={dialog.workspaceId}
          engine={dialog.engine}
        />
      );
    case 'add-project':
      return <AddProjectDialog key="add-project" />;
    case 'new-workspace':
      return <NewWorkspaceDialog key={`new-workspace:${dialog.projectId}`} projectId={dialog.projectId} />;
    case 'import-sessions':
      return <ImportSessionsDialog key={`import:${dialog.projectId}`} projectId={dialog.projectId} />;
    case 'project-settings':
      return <ProjectSettingsDialog key={`project:${dialog.projectId}`} projectId={dialog.projectId} />;
    case 'settings':
      return <SettingsDialog key="settings" section={dialog.section} />;
    case 'pairing':
      return <PairingDialog key="pairing" />;
    case 'palette':
      return <CommandPalette key="palette" />;
    case 'checkpoints':
      return <CheckpointsDialog key={`checkpoints:${dialog.sessionId}`} sessionId={dialog.sessionId} />;
    case 'compare':
      return <CompareDialog key={`compare:${dialog.projectId}`} projectId={dialog.projectId} />;
    case 'automation':
      return (
        <AutomationDialog
          key={`automation:${dialog.automationId ?? 'new'}:${dialog.projectId ?? ''}`}
          automationId={dialog.automationId}
          projectId={dialog.projectId}
          onClose={() => ui().closeDialog()}
        />
      );
  }
}
