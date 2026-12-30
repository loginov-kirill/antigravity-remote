import { describe, expect, it } from 'vitest';
import { HIGHLIGHT_MAX_BYTES, languageForPath, shouldHighlight } from './languages.ts';
import { appendMention, countLines, gutterText, longestLine, mentionFor } from './text.ts';

describe('languageForPath', () => {
  it.each([
    ['src/App.tsx', 'typescript'],
    ['src/index.ts', 'typescript'],
    ['vite.config.mjs', 'javascript'],
    ['package.json', 'json'],
    ['README.md', 'markdown'],
    ['styles/tokens.css', 'css'],
    ['index.html', 'xml'],
    ['icon.svg', 'xml'],
    ['.github/workflows/ci.yml', 'yaml'],
    ['Cargo.toml', 'ini'],
    ['scripts/build.sh', 'bash'],
    ['tools/gen.py', 'python'],
    ['main.go', 'go'],
    ['src/lib.rs', 'rust'],
    ['App.swift', 'swift'],
    ['Main.kt', 'kotlin'],
    ['fix.patch', 'diff'],
    ['schema.graphql', 'graphql'],
  ])('%s is %s', (path, language) => {
    expect(languageForPath(path)).toBe(language);
  });

  it('ignores the case of the extension', () => {
    expect(languageForPath('NOTES.MD')).toBe('markdown');
    expect(languageForPath('Photo.JSON')).toBe('json');
  });

  it('knows files by their whole name', () => {
    expect(languageForPath('Makefile')).toBe('makefile');
    expect(languageForPath('docker/Dockerfile')).toBe('dockerfile');
    expect(languageForPath('Dockerfile.dev')).toBe('dockerfile');
    expect(languageForPath('.env')).toBe('ini');
    expect(languageForPath('.env.local')).toBe('ini');
    expect(languageForPath('.zshrc')).toBe('bash');
  });

  it('uses the last extension of a dotted name', () => {
    expect(languageForPath('lib/api.test.ts')).toBe('typescript');
    expect(languageForPath('archive.tar.gz')).toBeNull();
  });

  it('leaves unknown and extension-less files as plain text', () => {
    expect(languageForPath('LICENSE')).toBeNull();
    expect(languageForPath('data.bin')).toBeNull();
    expect(languageForPath('.gitignore')).toBeNull();
    expect(languageForPath('trailing.')).toBeNull();
    expect(languageForPath('')).toBeNull();
    expect(languageForPath('src/')).toBeNull();
  });

  it('is not fooled by a dot in a folder name', () => {
    expect(languageForPath('v1.2/notes')).toBeNull();
    expect(languageForPath('pkg.ts/readme')).toBeNull();
  });
});

describe('shouldHighlight', () => {
  it('skips files above the size limit', () => {
    expect(shouldHighlight('a.ts', HIGHLIGHT_MAX_BYTES)).toBe(true);
    expect(shouldHighlight('a.ts', HIGHLIGHT_MAX_BYTES + 1)).toBe(false);
  });

  it('skips files without a known language', () => {
    expect(shouldHighlight('LICENSE', 100)).toBe(false);
  });
});

describe('text helpers', () => {
  it('counts lines the way an editor does', () => {
    expect(countLines('')).toBe(1);
    expect(countLines('one')).toBe(1);
    expect(countLines('one\ntwo')).toBe(2);
    expect(countLines('one\ntwo\n')).toBe(3);
  });

  it('builds the gutter as one block of numbers', () => {
    expect(gutterText(1)).toBe('1');
    expect(gutterText(3)).toBe('1\n2\n3');
    expect(countLines(gutterText(countLines('a\nb\nc\n')))).toBe(4);
  });

  it('measures the widest line with tabs as tab stops', () => {
    expect(longestLine('')).toBe(0);
    expect(longestLine('ab\nabcd\nabc')).toBe(4);
    expect(longestLine('\t\tx')).toBe(9);
    expect(longestLine('short\nthe last line is longest')).toBe(24);
  });

  it('quotes a mention only when the path has spaces', () => {
    expect(mentionFor('src/app.ts')).toBe('@src/app.ts');
    expect(mentionFor('docs/my notes.md')).toBe('@"docs/my notes.md"');
  });

  it('appends a mention with exactly one separating space', () => {
    expect(appendMention('', 'a.ts')).toBe('@a.ts ');
    expect(appendMention('Look at', 'a.ts')).toBe('Look at @a.ts ');
    expect(appendMention('Look at ', 'a.ts')).toBe('Look at @a.ts ');
    expect(appendMention('Line\n', 'a.ts')).toBe('Line\n@a.ts ');
  });
});
