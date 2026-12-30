import { customAlphabet } from 'nanoid';

const alphabet = '0123456789abcdefghijklmnopqrstuvwxyz';
const short = customAlphabet(alphabet, 12);

/** Prefixed, URL-safe id, e.g. "ses_4f9k2m1x0abc". */
export function newId(prefix: 'prj' | 'wsp' | 'ses' | 'itm' | 'req' | 'aut' | 'trm' | 'att' | 'msg' | 'dev' | 'tpl' | 'cpt' | 'cmp'): string {
  return `${prefix}_${short()}`;
}

/** Lowercase slug safe for folder and branch names. */
export function slugify(input: string, fallback = 'workspace'): string {
  const slug = input
    .normalize('NFKD')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 48)
    .replace(/-+$/g, '');
  return slug || fallback;
}
