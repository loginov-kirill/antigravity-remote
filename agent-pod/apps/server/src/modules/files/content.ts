import crypto from 'node:crypto';
import type { Stats } from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { PRODUCT_NAME, type FileContent } from '@pod/protocol';
import { HttpError, badRequest, conflict, forbidden, notFound } from '../../util/errors.ts';
import { errnoCode, locate, touchesGitDir, type Located } from './paths.ts';

export const TEXT_LIMIT_BYTES = 1024 * 1024;
export const IMAGE_LIMIT_BYTES = 5 * 1024 * 1024;
/** Same window git uses to decide that a file is binary. */
const SNIFF_BYTES = 8000;

/** Formats the web app can show as a picture. They travel as base64. */
const IMAGE_TYPES: Record<string, string> = {
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  svg: 'image/svg+xml',
};

const MEDIA_TYPES: Record<string, string> = {
  ...IMAGE_TYPES,
  avif: 'image/avif',
  bmp: 'image/bmp',
  ico: 'image/x-icon',
  txt: 'text/plain',
  log: 'text/plain',
  md: 'text/markdown',
  mdx: 'text/markdown',
  html: 'text/html',
  htm: 'text/html',
  css: 'text/css',
  scss: 'text/x-scss',
  less: 'text/x-less',
  csv: 'text/csv',
  js: 'text/javascript',
  mjs: 'text/javascript',
  cjs: 'text/javascript',
  jsx: 'text/jsx',
  ts: 'text/typescript',
  mts: 'text/typescript',
  cts: 'text/typescript',
  tsx: 'text/tsx',
  json: 'application/json',
  jsonl: 'application/jsonl',
  xml: 'application/xml',
  yml: 'text/yaml',
  yaml: 'text/yaml',
  toml: 'text/toml',
  sh: 'text/x-shellscript',
  bash: 'text/x-shellscript',
  zsh: 'text/x-shellscript',
  py: 'text/x-python',
  rb: 'text/x-ruby',
  go: 'text/x-go',
  rs: 'text/x-rust',
  java: 'text/x-java',
  kt: 'text/x-kotlin',
  swift: 'text/x-swift',
  c: 'text/x-c',
  h: 'text/x-c',
  cpp: 'text/x-c++',
  hpp: 'text/x-c++',
  cs: 'text/x-csharp',
  php: 'text/x-php',
  sql: 'application/sql',
  pdf: 'application/pdf',
  zip: 'application/zip',
  gz: 'application/gzip',
  wasm: 'application/wasm',
  woff: 'font/woff',
  woff2: 'font/woff2',
  ttf: 'font/ttf',
  otf: 'font/otf',
  mp3: 'audio/mpeg',
  wav: 'audio/wav',
  mp4: 'video/mp4',
  mov: 'video/quicktime',
  webm: 'video/webm',
};

function extensionOf(file: string): string {
  return path.extname(file).slice(1).toLowerCase();
}

/** Whole milliseconds, so the value survives a JSON round trip and compares exactly. */
function mtimeOf(st: Stats): number {
  return Math.floor(st.mtimeMs);
}

async function readHead(file: string, bytes: number): Promise<Buffer> {
  const handle = await fsp.open(file, 'r');
  try {
    const buffer = Buffer.alloc(bytes);
    let filled = 0;
    while (filled < bytes) {
      const { bytesRead } = await handle.read(buffer, filled, bytes - filled, filled);
      if (bytesRead === 0) break;
      filled += bytesRead;
    }
    return buffer.subarray(0, filled);
  } finally {
    await handle.close();
  }
}

async function statFile(abs: string): Promise<Stats> {
  let st: Stats;
  try {
    st = await fsp.stat(abs);
  } catch (err) {
    const code = errnoCode(err);
    if (code === 'ENOENT' || code === 'ENOTDIR') throw notFound('File');
    if (code === 'EACCES' || code === 'EPERM') throw forbidden('This file cannot be read', 'not_readable');
    throw err;
  }
  if (st.isDirectory()) throw badRequest('Path is a folder, not a file', 'is_directory');
  // Reading a pipe or a device would block or never end.
  if (!st.isFile()) throw badRequest('Not a regular file', 'not_a_file');
  return st;
}

async function readLocated(at: Located): Promise<FileContent> {
  const st = await statFile(at.abs);
  const ext = extensionOf(at.abs);
  const base = { path: at.logicalRel, size: st.size, mtime: mtimeOf(st) };

  const imageType = IMAGE_TYPES[ext];
  if (imageType) {
    if (st.size > IMAGE_LIMIT_BYTES) {
      // Too large to preview. `truncated` tells this apart from a plain binary file.
      return { ...base, content: null, encoding: null, mediaType: imageType, truncated: true };
    }
    const bytes = await fsp.readFile(at.abs);
    return { ...base, content: bytes.toString('base64'), encoding: 'base64', mediaType: imageType, truncated: false };
  }

  const truncated = st.size > TEXT_LIMIT_BYTES;
  const head = await readHead(at.abs, Math.min(st.size, TEXT_LIMIT_BYTES));
  if (head.subarray(0, SNIFF_BYTES).includes(0)) {
    return {
      ...base,
      content: null,
      encoding: null,
      mediaType: MEDIA_TYPES[ext] ?? 'application/octet-stream',
      truncated: false,
    };
  }
  // Streaming mode holds back a character cut in half by the size limit
  // instead of turning it into a replacement mark. The BOM is kept so that
  // saving the text again writes the same bytes.
  const text = new TextDecoder('utf-8', { ignoreBOM: true }).decode(head, { stream: truncated });
  return { ...base, content: text, encoding: 'utf8', mediaType: MEDIA_TYPES[ext] ?? 'text/plain', truncated };
}

/** Read a file for the viewer: text, a previewable image, or a note that it is binary. */
export async function readFileContent(workspaceRoot: string, clientPath: string): Promise<FileContent> {
  return readLocated(await locate(workspaceRoot, clientPath));
}

export interface WriteRequest {
  path: string;
  content: string;
  expectedMtime?: number | undefined;
}

/**
 * Write text through a temporary file and a rename, so a crash or a reader
 * in the middle never sees half a file. The rename also means a dangling
 * link at the target is replaced rather than followed out of the workspace.
 */
export async function writeFileContent(workspaceRoot: string, body: WriteRequest): Promise<FileContent> {
  const at = await locate(workspaceRoot, body.path);
  if (at.abs === at.root) throw badRequest('Path is a folder, not a file', 'is_directory');
  if (touchesGitDir(at.realRel) || touchesGitDir(at.logicalRel)) {
    throw forbidden(`Files inside .git cannot be written from ${PRODUCT_NAME}`, 'git_dir_protected');
  }

  let existing: Stats | null = null;
  try {
    existing = await fsp.stat(at.abs);
  } catch (err) {
    const code = errnoCode(err);
    if (code === 'ENOTDIR') throw badRequest('A parent of this path is a file', 'bad_path');
    if (code !== 'ENOENT') throw err;
  }
  if (existing?.isDirectory()) throw badRequest('Path is a folder, not a file', 'is_directory');
  if (existing && !existing.isFile()) throw badRequest('Not a regular file', 'not_a_file');
  if (body.expectedMtime !== undefined && existing && mtimeOf(existing) > body.expectedMtime) {
    throw conflict('The file changed on disk after it was opened', 'file_changed');
  }

  const name = path.basename(at.abs);
  let tmp: string | null = null;
  try {
    await fsp.mkdir(path.dirname(at.abs), { recursive: true });
    // The path was proven safe before its folder existed. Prove it again now that it does.
    const dir = await fsp.realpath(path.dirname(at.abs));
    if (dir !== at.root && !dir.startsWith(at.root + path.sep)) {
      throw forbidden('Path escapes the workspace', 'path_outside_workspace');
    }
    tmp = path.join(dir, `.${name}.${crypto.randomBytes(6).toString('hex')}.tmp`);
    await fsp.writeFile(tmp, body.content, { encoding: 'utf8', flag: 'wx' });
    // Keep an existing file's permissions, for example the executable bit of a script.
    if (existing) await fsp.chmod(tmp, existing.mode & 0o777);
    await fsp.rename(tmp, path.join(dir, name));
  } catch (err) {
    if (tmp) await fsp.rm(tmp, { force: true }).catch(() => {});
    if (err instanceof HttpError) throw err;
    const code = errnoCode(err);
    if (code === 'ENOTDIR' || code === 'EEXIST') throw badRequest('A parent of this path is not a folder', 'bad_path');
    if (code === 'EACCES' || code === 'EPERM' || code === 'EROFS') {
      throw forbidden('This file cannot be written', 'not_writable');
    }
    throw err;
  }

  return readLocated(at);
}
