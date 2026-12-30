import fs from 'node:fs/promises';
import { errorMessage } from '../../util/errors.ts';
import { git, type RunResult } from '../../util/exec.ts';

export async function isDirectory(target: string): Promise<boolean> {
  try {
    return (await fs.stat(target)).isDirectory();
  } catch {
    return false;
  }
}

export async function pathExists(target: string): Promise<boolean> {
  try {
    await fs.lstat(target);
    return true;
  } catch {
    return false;
  }
}

/** The part of git's output worth showing to a person: its fatal and error lines. */
export function gitMessage(result: RunResult): string {
  const lines = (result.stderr || result.stdout)
    .split('\n')
    .map((line) => line.trim())
    .filter(Boolean);
  const important = lines.filter((line) => /^(fatal|error):/i.test(line));
  return (important.length > 0 ? important : lines).join('\n') || 'git failed';
}

/** Read-only questions about a repository, asked with the user's environment. */
export class Repo {
  constructor(private readonly env: NodeJS.ProcessEnv) {}

  /**
   * Run git and always get a result back. A missing folder would otherwise
   * surface as "program not found", which sends people looking for git.
   */
  async exec(cwd: string, args: string[], timeoutMs = 30_000): Promise<RunResult> {
    try {
      return await git(cwd, args, { env: this.env, timeoutMs });
    } catch (err) {
      const missing = !(await isDirectory(cwd));
      return { code: 127, stdout: '', stderr: missing ? `Folder does not exist: ${cwd}` : errorMessage(err) };
    }
  }

  /** True only when `dir` itself is the top of a working tree, not a folder inside one. */
  async isRepoRoot(dir: string): Promise<boolean> {
    const res = await this.exec(dir, ['rev-parse', '--show-toplevel']);
    const top = res.stdout.trim();
    if (res.code !== 0 || !top) return false;
    try {
      return (await fs.realpath(top)) === (await fs.realpath(dir));
    } catch {
      return false;
    }
  }

  /** Null when HEAD is detached or `dir` is not a repository. */
  async currentBranch(dir: string): Promise<string | null> {
    const res = await this.exec(dir, ['symbolic-ref', '--quiet', '--short', 'HEAD']);
    return res.code === 0 ? res.stdout.trim() || null : null;
  }

  async branchExists(dir: string, name: string): Promise<boolean> {
    return (await this.exec(dir, ['show-ref', '--verify', '--quiet', `refs/heads/${name}`])).code === 0;
  }

  /** `name` includes the remote, for example "origin/main". */
  async remoteBranchExists(dir: string, name: string): Promise<boolean> {
    return (await this.exec(dir, ['show-ref', '--verify', '--quiet', `refs/remotes/${name}`])).code === 0;
  }

  /** Remote names, longest first so "team/origin" wins over "team" when splitting refs. */
  async remotes(dir: string): Promise<string[]> {
    const res = await this.exec(dir, ['remote']);
    if (res.code !== 0) return [];
    return res.stdout
      .split('\n')
      .map((line) => line.trim())
      .filter(Boolean)
      .sort((a, b) => b.length - a.length);
  }

  /** "origin/feature/x" -> "feature/x", using the real remote names. */
  stripRemote(remoteBranch: string, remotes: string[]): string {
    const remote = remotes.find((name) => remoteBranch.startsWith(`${name}/`));
    if (remote) return remoteBranch.slice(remote.length + 1);
    const slash = remoteBranch.indexOf('/');
    return slash === -1 ? remoteBranch : remoteBranch.slice(slash + 1);
  }

  /** origin/HEAD when the remote announced one, else the current branch, else main or master. */
  async defaultBranch(dir: string): Promise<string | null> {
    const head = await this.exec(dir, ['symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD']);
    if (head.code === 0) {
      const name = head.stdout.trim().replace(/^origin\//, '');
      if (name) return name;
    }
    const current = await this.currentBranch(dir);
    if (current) return current;
    for (const candidate of ['main', 'master']) {
      if (await this.branchExists(dir, candidate)) return candidate;
    }
    return null;
  }

  /**
   * Local branches, then remote branches nobody has checked out locally yet
   * (kept with their remote prefix, so "origin/main" never repeats "main").
   * Both groups are ordered by their newest commit, which for-each-ref gives
   * for free.
   */
  async listBranches(dir: string): Promise<{ current: string | null; branches: string[] }> {
    const [current, local, remote, remotes] = await Promise.all([
      this.currentBranch(dir),
      this.exec(dir, ['for-each-ref', '--sort=-committerdate', '--format=%(refname:lstrip=2)', 'refs/heads']),
      this.exec(dir, ['for-each-ref', '--sort=-committerdate', '--format=%(refname:lstrip=2)%09%(symref)', 'refs/remotes']),
      this.remotes(dir),
    ]);
    const lines = (res: RunResult) => (res.code === 0 ? res.stdout.split('\n').filter(Boolean) : []);

    const branches = lines(local);
    const seen = new Set(branches);
    for (const line of lines(remote)) {
      const [name = '', symref = ''] = line.split('\t');
      // origin/HEAD is a pointer to another remote branch, not a branch of its own.
      if (!name || symref) continue;
      const short = this.stripRemote(name, remotes);
      if (short === 'HEAD' || seen.has(short) || seen.has(name)) continue;
      seen.add(name);
      branches.push(name);
    }
    return { current, branches };
  }
}
