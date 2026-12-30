import { memo, useCallback, useEffect, useRef, useState } from 'react';
import { Check, ChevronRight, CornerLeftUp, Folder, FolderGit2 } from 'lucide-react';
import { Dialog } from '../../components/Dialog.tsx';
import { guard } from '../../lib/actions.ts';
import { api, describeError } from '../../lib/api.ts';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { breadcrumb, folderName } from './logic/project.ts';
import { Field } from './parts.tsx';

type Listing = Awaited<ReturnType<typeof api.dirs>>;
type DirEntry = Listing['dirs'][number];

/** "~/code/api" for a folder inside the home directory, so the field stays short. */
function tilde(path: string, home: string | null): string {
  if (!home) return path;
  if (path === home) return '~';
  return path.startsWith(`${home}/`) ? `~${path.slice(home.length)}` : path;
}

const DirRow = memo(function DirRow({ entry, onOpen }: { entry: DirEntry; onOpen(path: string): void }) {
  return (
    <button type="button" className="dlg-dir" onClick={() => onOpen(entry.path)}>
      {entry.isGitRepo ? (
        <FolderGit2 size={15} className="dlg-dir-git" aria-hidden="true" />
      ) : (
        <Folder size={15} aria-hidden="true" />
      )}
      <span className="truncate">{entry.name}</span>
      {entry.isGitRepo ? <span className="dlg-dir-tag">git</span> : null}
      <ChevronRight size={13} className="dlg-dir-go" aria-hidden="true" />
    </button>
  );
});

export function AddProjectDialog() {
  const [path, setPath] = useState('');
  const [name, setName] = useState('');
  const [listing, setListing] = useState<Listing | null>(null);
  const [home, setHome] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [browseError, setBrowseError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const requestSeq = useRef(0);
  const typingTimer = useRef<number | null>(null);
  const crumbsRef = useRef<HTMLElement>(null);

  /** Show a folder in the browser. A slower earlier answer never replaces a newer one. */
  const browse = useCallback(async (target?: string) => {
    const seq = ++requestSeq.current;
    setLoading(true);
    try {
      const result = await api.dirs(target);
      if (seq !== requestSeq.current) return;
      setListing(result);
      setBrowseError(null);
      // Only the home directory has no parent: remember it for the "~" forms.
      if (result.parent === null) setHome(result.path);
    } catch (err) {
      if (seq !== requestSeq.current) return;
      setBrowseError(describeError(err));
    } finally {
      if (seq === requestSeq.current) setLoading(false);
    }
  }, []);

  useEffect(() => {
    void browse();
    return () => {
      if (typingTimer.current) window.clearTimeout(typingTimer.current);
    };
  }, [browse]);

  // A deep path is wider than the dialog: keep its end, the current folder, in view.
  useEffect(() => {
    const node = crumbsRef.current;
    if (node) node.scrollLeft = node.scrollWidth;
  }, [listing]);

  const onPathChange = (value: string) => {
    setPath(value);
    if (typingTimer.current) window.clearTimeout(typingTimer.current);
    const target = value.trim();
    if (!target) return;
    typingTimer.current = window.setTimeout(() => void browse(target), 260);
  };

  const shownPath = listing ? tilde(listing.path, home) : '';
  const typed = path.trim().replace(/(.)\/+$/, '$1');
  const picked = listing !== null && typed !== '' && (typed === shownPath || typed === listing.path);
  const crumbs = listing ? breadcrumb(listing.path, home) : [];
  const defaultName = folderName(path.trim() === '~' && home ? home : path);

  const add = async () => {
    const target = path.trim();
    if (!target || busy) return;
    setBusy(true);
    const project = await guard(
      api.projects.create({ path: target, name: name.trim() || undefined }),
      'Could not add the project',
    );
    if (!project) {
      setBusy(false);
      return;
    }
    // The new-session dialog reads the store right away; do not wait for the event.
    useData.setState((s) => ({ projects: { ...s.projects, [project.id]: project } }));
    ui().openDialog({ kind: 'new-session', projectId: project.id });
  };

  return (
    <Dialog
      className="dlg-dialog"
      title="Add project"
      width={560}
      onClose={() => ui().closeDialog()}
      footer={
        <>
          <button type="button" className="btn ghost" onClick={() => ui().closeDialog()}>
            Cancel
          </button>
          <button type="button" className="btn" disabled={!path.trim() || busy} onClick={() => void add()}>
            {busy ? <span className="spinner" aria-hidden="true" /> : null}
            {busy ? 'Adding...' : 'Add'}
          </button>
        </>
      }
    >
      <Field
        label="Folder"
        hint="Type or paste a path, or pick a folder below. Any folder works. A git repository also gets worktrees."
      >
        <input
          className="input mono"
          data-autofocus
          value={path}
          onChange={(event) => onPathChange(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Enter') {
              event.preventDefault();
              void add();
            }
          }}
          placeholder="~/code/my-project"
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          disabled={busy}
        />
      </Field>

      <div className="dlg-browser">
        <div className="dlg-browser-head">
          <nav className="dlg-crumbs" aria-label="Current folder" ref={crumbsRef}>
            {crumbs.map((crumb, index) => (
              <span key={crumb.path} className="dlg-crumb-wrap">
                {index > 0 ? <ChevronRight size={11} className="dlg-crumb-sep" aria-hidden="true" /> : null}
                <button
                  type="button"
                  className="dlg-crumb"
                  aria-current={index === crumbs.length - 1 ? 'location' : undefined}
                  onClick={() => void browse(crumb.path)}
                >
                  {crumb.label}
                </button>
              </span>
            ))}
            {loading ? <span className="spinner dlg-crumb-spinner" aria-label="Loading" /> : null}
          </nav>
          <button
            type="button"
            className={`btn sm${picked ? ' sec' : ''}`}
            disabled={!listing || busy}
            onClick={() => {
              if (!listing) return;
              if (typingTimer.current) window.clearTimeout(typingTimer.current);
              setPath(shownPath);
              setBrowseError(null);
            }}
          >
            {picked ? <Check size={12} aria-hidden="true" /> : null}
            {picked ? 'Selected' : 'Use this folder'}
          </button>
        </div>
        {browseError && listing ? (
          <div className="dlg-browser-error" role="status">
            {browseError}
          </div>
        ) : null}
        <div className="dlg-browser-list">
          {listing?.parent ? (
            <button type="button" className="dlg-dir dlg-dir-up" onClick={() => void browse(listing.parent ?? undefined)}>
              <CornerLeftUp size={15} aria-hidden="true" />
              <span>Up</span>
            </button>
          ) : null}
          {listing?.dirs.map((entry) => <DirRow key={entry.path} entry={entry} onOpen={browse} />)}
          {listing && listing.dirs.length === 0 ? <div className="dlg-browser-empty">No folders in here</div> : null}
          {!listing && !loading ? (
            <div className="dlg-browser-empty">
              <span>{browseError ?? 'Could not list folders'}</span>
              <button type="button" className="btn sec sm" onClick={() => void browse()}>
                Retry
              </button>
            </div>
          ) : null}
        </div>
      </div>

      <Field label="Name" optional hint="Shown in the sidebar. Defaults to the folder name.">
        <input
          className="input"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder={defaultName || 'Folder name'}
          maxLength={120}
          autoComplete="off"
          disabled={busy}
        />
      </Field>
    </Dialog>
  );
}
