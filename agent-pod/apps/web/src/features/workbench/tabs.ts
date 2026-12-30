import { Blocks, FolderTree, GitCompareArrows, Globe, SquareTerminal, type LucideIcon } from 'lucide-react';
import type { RightTab } from '../../state/ui.ts';

export interface RightTabDef {
  id: RightTab;
  label: string;
  Icon: LucideIcon;
}

/** The tools of the right panel, in the order they appear everywhere. */
export const RIGHT_TABS: readonly RightTabDef[] = [
  { id: 'review', label: 'Review', Icon: GitCompareArrows },
  { id: 'files', label: 'Files', Icon: FolderTree },
  { id: 'terminal', label: 'Terminal', Icon: SquareTerminal },
  { id: 'preview', label: 'Preview', Icon: Globe },
  { id: 'setup', label: 'Setup', Icon: Blocks },
];
