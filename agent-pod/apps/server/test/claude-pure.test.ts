import type { PermissionUpdate } from '@anthropic-ai/claude-agent-sdk';
import { describe, expect, it } from 'vitest';
import { toAccountInfo, toCommandInfo, toModelInfo, toRateLimit } from '../src/modules/claude/catalog.ts';
import { diffFromStructuredPatch, toolDiff, unifiedDiff } from '../src/modules/claude/diff.ts';
import { InputQueue } from '../src/modules/claude/input-queue.ts';
import { resolveLabel } from '../src/modules/claude/manager.ts';
import { describeSuggestion } from '../src/modules/claude/requests.ts';
import { buildOptions } from '../src/modules/claude/sdk.ts';
import {
  clampStrings,
  composeMessageText,
  deriveTitle,
  previewOf,
  renderReviewNotes,
  toolResultText,
  truncate,
} from '../src/modules/claude/text.ts';
import { displayPath, summarizeTool } from '../src/modules/claude/tool-summary.ts';
import type { QueryStart } from '../src/modules/claude/types.ts';
import {
  addUsage,
  contextWindowFor,
  cumulativeUsage,
  EMPTY_SESSION_USAGE,
  fillRatio,
  usageDelta,
  ZERO_USAGE,
} from '../src/modules/claude/usage.ts';

const CWD = '/work/app';
const HOME = '/home/dev';

describe('tool summaries', () => {
  it('shows paths relative to the workspace', () => {
    expect(displayPath('/work/app/src/a.ts', CWD, HOME)).toBe('src/a.ts');
    expect(displayPath('/work/app', CWD, HOME)).toBe('.');
    expect(displayPath('/home/dev/notes/todo.md', CWD, HOME)).toBe('~/notes/todo.md');
    expect(displayPath('/etc/hosts', CWD, HOME)).toBe('/etc/hosts');
    expect(displayPath('src/b.ts', CWD, HOME)).toBe('src/b.ts');
  });

  it('describes the built-in tools in plain words', () => {
    expect(summarizeTool('Bash', { command: 'npm test' }, CWD)).toBe('Run npm test');
    expect(summarizeTool('Bash', { command: 'npm run dev', run_in_background: true }, CWD)).toBe('Run npm run dev (background)');
    expect(summarizeTool('Read', { file_path: '/work/app/src/a.ts' }, CWD)).toBe('Read src/a.ts');
    expect(summarizeTool('Edit', { file_path: '/work/app/src/a.ts', old_string: 'a', new_string: 'b' }, CWD)).toBe('Edit src/a.ts');
    expect(summarizeTool('MultiEdit', { file_path: '/work/app/src/a.ts', edits: [] }, CWD)).toBe('Edit src/a.ts');
    expect(summarizeTool('Write', { file_path: '/work/app/new.txt', content: 'x' }, CWD)).toBe('Write new.txt');
    expect(summarizeTool('NotebookEdit', { notebook_path: '/work/app/nb.ipynb', new_source: '1' }, CWD)).toBe('Edit notebook nb.ipynb');
    expect(summarizeTool('Glob', { pattern: '**/*.ts' }, CWD)).toBe('Find files matching **/*.ts');
    expect(summarizeTool('Grep', { pattern: 'TODO', path: '/work/app/src' }, CWD)).toBe('Search for TODO in src');
    expect(summarizeTool('Task', { description: 'Audit the tests', prompt: 'long' }, CWD)).toBe('Agent: Audit the tests');
    expect(summarizeTool('WebFetch', { url: 'https://example.com/docs/page?x=1' }, CWD)).toBe('Fetch example.com/docs/page');
    expect(summarizeTool('WebSearch', { query: 'vitest fake timers' }, CWD)).toBe('Search the web for vitest fake timers');
    expect(summarizeTool('ExitPlanMode', { plan: '# Plan' }, CWD)).toBe('Present the plan');
    expect(summarizeTool('AskUserQuestion', { questions: [{ question: 'Which color?' }] }, CWD)).toBe('Ask: Which color?');
    expect(summarizeTool('TodoWrite', { todos: [{ content: 'a', status: 'in_progress', activeForm: 'Doing a' }] }, CWD)).toBe(
      'Update the task list: Doing a',
    );
  });

  it('keeps a multi-line command to its first line and marks the rest', () => {
    expect(summarizeTool('Bash', { command: 'cd src\nnpm test' }, CWD)).toBe('Run cd src ...');
  });

  it('falls back to something readable for MCP and unknown tools', () => {
    expect(summarizeTool('mcp__github__create_issue', { title: 'Crash on start' }, CWD)).toBe('github: create issue (Crash on start)');
    expect(summarizeTool('mcp__files__list', {}, CWD)).toBe('files: list');
    expect(summarizeTool('SomethingNew', { path: 'a/b' }, CWD)).toBe('Something new: a/b');
    expect(summarizeTool('SomethingNew', undefined, CWD)).toBe('Something new');
    expect(summarizeTool('Bash', null, CWD)).toBe('Run a command');
  });
});

describe('diffs', () => {
  it('builds a unified diff with context and line numbers', () => {
    const before = ['one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight'].join('\n');
    const after = ['one', 'two', 'three', 'FOUR', 'five', 'six', 'seven', 'eight'].join('\n');
    expect(unifiedDiff(before, after, { oldPath: 'a.txt', newPath: 'a.txt' })).toBe(
      ['--- a/a.txt', '+++ b/a.txt', '@@ -1,7 +1,7 @@', ' one', ' two', ' three', '-four', '+FOUR', ' five', ' six', ' seven', ''].join('\n'),
    );
  });

  it('returns null when nothing changed', () => {
    expect(unifiedDiff('same\n', 'same\n', { oldPath: 'a', newPath: 'a' })).toBeNull();
  });

  it('splits distant changes into separate hunks', () => {
    const lines = Array.from({ length: 30 }, (_, i) => `line ${i + 1}`);
    const changed = [...lines];
    changed[1] = 'changed 2';
    changed[27] = 'changed 28';
    const diff = unifiedDiff(lines.join('\n'), changed.join('\n'), { oldPath: 'f', newPath: 'f' }) ?? '';
    expect(diff.match(/^@@/gm)?.length).toBe(2);
    expect(diff).toContain('@@ -1,5 +1,5 @@');
    expect(diff).toContain('@@ -25,6 +25,6 @@');
  });

  it('previews an Edit from its input', () => {
    const diff = toolDiff('Edit', { file_path: '/work/app/src/a.ts', old_string: 'const a = 1;', new_string: 'const a = 2;' }, CWD);
    expect(diff).toBe(['--- a/src/a.ts', '+++ b/src/a.ts', '@@ -1 +1 @@', '-const a = 1;', '+const a = 2;', ''].join('\n'));
  });

  it('previews a Write as a new file', () => {
    const diff = toolDiff('Write', { file_path: '/work/app/new.txt', content: 'a\nb\n' }, CWD);
    expect(diff).toBe(['--- /dev/null', '+++ b/new.txt', '@@ -0,0 +1,2 @@', '+a', '+b', ''].join('\n'));
  });

  it('previews every edit of a MultiEdit', () => {
    const diff = toolDiff(
      'MultiEdit',
      {
        file_path: '/work/app/a.ts',
        edits: [
          { old_string: 'x', new_string: 'y' },
          { old_string: 'p', new_string: 'q' },
        ],
      },
      CWD,
    );
    expect(diff?.match(/^@@/gm)?.length).toBe(2);
    expect(diff).toContain('-x\n+y');
    expect(diff).toContain('-p\n+q');
  });

  it('previews a notebook cell and has no diff for other tools', () => {
    expect(toolDiff('NotebookEdit', { notebook_path: '/work/app/n.ipynb', new_source: 'print(1)' }, CWD)).toContain('+print(1)');
    expect(toolDiff('Bash', { command: 'ls' }, CWD)).toBeNull();
    expect(toolDiff('Edit', { file_path: '/work/app/a.ts' }, CWD)).toBeNull();
  });

  it('uses the patch Claude Code computed once the tool has run', () => {
    const diff = diffFromStructuredPatch(
      '/work/app/src/a.ts',
      {
        filePath: '/work/app/src/a.ts',
        structuredPatch: [{ oldStart: 40, oldLines: 3, newStart: 40, newLines: 3, lines: [' before', '-old', '+new', ' after'] }],
      },
      CWD,
    );
    expect(diff).toBe(['--- a/src/a.ts', '+++ b/src/a.ts', '@@ -40,3 +40,3 @@', ' before', '-old', '+new', ' after', ''].join('\n'));
    expect(diffFromStructuredPatch('/work/app/a.ts', { structuredPatch: [] }, CWD)).toBeNull();
    expect(diffFromStructuredPatch('/work/app/a.ts', 'File created', CWD)).toBeNull();
  });
});

describe('text helpers', () => {
  it('derives a title from the first meaningful line', () => {
    expect(deriveTitle('\n\n# Fix the login bug\nmore text')).toBe('Fix the login bug');
    expect(deriveTitle('- [ ] `npm test` fails on CI')).toBe('[ ] npm test fails on CI');
    expect(deriveTitle('   ')).toBeNull();
    expect(deriveTitle(undefined)).toBeNull();
    const long = deriveTitle(`Please refactor ${'the very long module name '.repeat(6)}`) ?? '';
    expect(long.length).toBeLessThanOrEqual(63);
    expect(long.endsWith('...')).toBe(true);
  });

  it('strips markdown from the answer preview', () => {
    expect(previewOf('## Done\n\n**All tests pass.** See `src/a.ts` and [the docs](https://example.com).')).toBe(
      'Done All tests pass. See src/a.ts and the docs.',
    );
    expect(previewOf('```ts\nconst a = 1;\n```\nThat is it.')).toBe('const a = 1; That is it.');
    expect(previewOf('')).toBeNull();
    expect((previewOf('word '.repeat(100)) ?? '').length).toBeLessThanOrEqual(203);
  });

  it('renders review notes as a readable block', () => {
    const block = renderReviewNotes([
      { path: 'src/a.ts', line: 12, side: 'new', lineText: '  const total = a + b;  ', note: 'Use the helper here.' },
      { path: 'src/b.ts', line: 3, side: 'old', lineText: 'import x from "y";', note: 'Why was this removed?\nIt is still used.' },
    ]);
    expect(block).toBe(
      [
        'Review notes on the current changes:',
        '',
        '1. src/a.ts, line 12 (new side)',
        '   >   const total = a + b;',
        '   Use the helper here.',
        '',
        '2. src/b.ts, line 3 (old side, the removed line)',
        '   > import x from "y";',
        '   Why was this removed?',
        '   It is still used.',
      ].join('\n'),
    );
    expect(composeMessageText('Please fix these.', [{ path: 'a', line: 1, side: 'new', lineText: 'x', note: 'n' }])).toMatch(
      /^Please fix these\.\n\nReview notes/,
    );
    expect(composeMessageText('  hello  ', undefined)).toBe('hello');
    expect(composeMessageText('', [])).toBe('');
  });

  it('reads tool results in either shape and truncates long ones', () => {
    expect(toolResultText('plain')).toBe('plain');
    expect(
      toolResultText([
        { type: 'text', text: 'a' },
        { type: 'image', source: {} },
        { type: 'tool_reference', tool_name: 'mcp__x__y' },
        { type: 'text', text: 'b' },
      ]),
    ).toBe('a\n[image]\n[tool: mcp__x__y]\nb');
    expect(toolResultText(undefined)).toBe('');
    const cut = truncate('x'.repeat(25_000));
    expect(cut.truncated).toBe(true);
    expect(cut.text.length).toBe(20_000);
    expect(truncate('short')).toEqual({ text: 'short', truncated: false });
  });

  it('shortens very long strings inside a tool input', () => {
    const clamped = clampStrings({ file_path: 'a.txt', content: 'y'.repeat(30_000), nested: [{ keep: 1 }] }) as Record<string, unknown>;
    expect((clamped.content as string).length).toBeLessThan(20_100);
    expect(clamped.content).toContain('10000 more characters');
    expect(clamped.nested).toEqual([{ keep: 1 }]);
  });
});

describe('usage accounting', () => {
  const result = (cost: number, input: number, output: number) => ({
    total_cost_usd: cost,
    usage: { input_tokens: 1, output_tokens: 1 },
    modelUsage: {
      'model-a': {
        inputTokens: input,
        outputTokens: output,
        cacheReadInputTokens: 100,
        cacheCreationInputTokens: 10,
        costUSD: cost,
        contextWindow: 200_000,
      },
    },
  });

  it('sums the per-model rows, which are cumulative for the process', () => {
    const { totals, cumulative } = cumulativeUsage(result(0.5, 1000, 200));
    expect(cumulative).toBe(true);
    expect(totals).toEqual({ inputTokens: 1000, outputTokens: 200, cacheReadTokens: 100, cacheCreationTokens: 10, costUsd: 0.5 });
  });

  it('falls back to the per-turn block when there are no model rows', () => {
    const { totals, cumulative } = cumulativeUsage({
      total_cost_usd: 0.1,
      usage: { input_tokens: 5, output_tokens: 6, cache_read_input_tokens: 7, cache_creation_input_tokens: 8 },
    });
    expect(cumulative).toBe(false);
    expect(totals).toEqual({ inputTokens: 5, outputTokens: 6, cacheReadTokens: 7, cacheCreationTokens: 8, costUsd: 0.1 });
  });

  it('charges each turn only for what it added', () => {
    const first = cumulativeUsage(result(0.5, 1000, 200)).totals;
    const second = cumulativeUsage(result(0.8, 1600, 260)).totals;
    expect(usageDelta(null, first, ZERO_USAGE, false)).toEqual(first);
    const delta = usageDelta(first, second, first, false);
    expect(delta.inputTokens).toBe(600);
    expect(delta.outputTokens).toBe(60);
    expect(delta.costUsd).toBeCloseTo(0.3);
  });

  it('handles a resumed process whether or not it restored the old totals', () => {
    const recorded = { inputTokens: 1000, outputTokens: 200, cacheReadTokens: 100, cacheCreationTokens: 10, costUsd: 0.5 };
    // Starts from zero: the first total is all new.
    const fresh = { inputTokens: 300, outputTokens: 50, cacheReadTokens: 100, cacheCreationTokens: 10, costUsd: 0.1 };
    expect(usageDelta(null, fresh, recorded, true)).toEqual(fresh);
    // Continues from the saved totals: only the difference is new.
    const restored = { inputTokens: 1300, outputTokens: 250, cacheReadTokens: 200, cacheCreationTokens: 20, costUsd: 0.6 };
    const delta = usageDelta(null, restored, recorded, true);
    expect(delta.inputTokens).toBe(300);
    expect(delta.costUsd).toBeCloseTo(0.1);
  });

  it('starts over when the totals went down', () => {
    const before = { inputTokens: 1000, outputTokens: 200, cacheReadTokens: 100, cacheCreationTokens: 10, costUsd: 0.5 };
    const after = { inputTokens: 50, outputTokens: 5, cacheReadTokens: 0, cacheCreationTokens: 0, costUsd: 0.01 };
    expect(usageDelta(before, after, before, false)).toEqual(after);
  });

  it('adds a turn to the session totals and works out the context fill', () => {
    const delta = { inputTokens: 10, outputTokens: 5, cacheReadTokens: 1, cacheCreationTokens: 2, costUsd: 0.25 };
    const usage = addUsage({ ...EMPTY_SESSION_USAGE, turns: 2, costUsd: 1 }, delta, 3, 0.4);
    expect(usage).toMatchObject({ inputTokens: 10, outputTokens: 5, costUsd: 1.25, turns: 5, contextFill: 0.4 });
    expect(addUsage(usage, ZERO_USAGE, 0, null).contextFill).toBe(0.4);
    expect(contextWindowFor(result(1, 1, 1).modelUsage, 'model-a')).toBe(200_000);
    expect(contextWindowFor({}, 'model-a')).toBeNull();
    expect(fillRatio(50_000, 200_000)).toBe(0.25);
    expect(fillRatio(500_000, 200_000)).toBe(1);
    expect(fillRatio(10, null)).toBeNull();
  });
});

describe('label last-write-wins', () => {
  const now = 1_000_000;
  it('accepts a newer change and keeps the stamp when clearing', () => {
    expect(resolveLabel({ label: null, labelUpdatedAt: 0 }, 'red', 500, now)).toEqual({ label: 'red', labelUpdatedAt: 500 });
    expect(resolveLabel({ label: 'red', labelUpdatedAt: 500 }, null, 900, now)).toEqual({ label: null, labelUpdatedAt: 900 });
  });

  it('refuses a change older than the stored one, even after the label was cleared', () => {
    expect(resolveLabel({ label: null, labelUpdatedAt: 900 }, 'blue', 700, now)).toBeNull();
    expect(resolveLabel({ label: 'red', labelUpdatedAt: 900 }, 'blue', 898, now)).toBeNull();
  });

  it('accepts an equal stamp so a repeated request is harmless', () => {
    expect(resolveLabel({ label: 'red', labelUpdatedAt: 900 }, 'blue', 900, now)).toEqual({ label: 'blue', labelUpdatedAt: 900 });
  });

  it('uses the server clock when no stamp is sent and reins in a clock far ahead', () => {
    expect(resolveLabel({ label: null, labelUpdatedAt: 0 }, 'green', undefined, now)).toEqual({ label: 'green', labelUpdatedAt: now });
    expect(resolveLabel({ label: null, labelUpdatedAt: 0 }, 'green', now + 10 * 60_000, now)).toEqual({
      label: 'green',
      labelUpdatedAt: now + 60_000,
    });
  });
});

describe('permission suggestions', () => {
  const label = (update: PermissionUpdate) => describeSuggestion(update);

  it('reads like a sentence', () => {
    expect(
      label({ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'npm test:*' }], behavior: 'allow', destination: 'projectSettings' }),
    ).toBe('Always allow npm test in this project');
    expect(
      label({ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'git push' }], behavior: 'allow', destination: 'localSettings' }),
    ).toBe('Always allow git push in this project (only for you)');
    expect(label({ type: 'addRules', rules: [{ toolName: 'WebFetch', ruleContent: 'domain:example.com' }], behavior: 'allow', destination: 'userSettings' })).toBe(
      'Always allow fetching example.com in all projects',
    );
    expect(label({ type: 'addRules', rules: [{ toolName: 'mcp__github__create_issue' }], behavior: 'deny', destination: 'session' })).toBe(
      'Always deny create issue from github for this session',
    );
    expect(label({ type: 'setMode', mode: 'acceptEdits', destination: 'session' })).toBe('Switch to Accept edits mode for this session');
    expect(label({ type: 'addDirectories', directories: ['/work/other'], destination: 'session' })).toBe(
      'Allow access to /work/other for this session',
    );
  });
});

describe('catalog mapping', () => {
  it('maps models and their efforts', () => {
    expect(
      toModelInfo({ value: 'default', displayName: 'Default (recommended)', description: 'Best', supportsEffort: true, supportedEffortLevels: ['low', 'high'] }),
    ).toEqual({ id: 'default', displayName: 'Default (recommended)', description: 'Best', efforts: ['low', 'high'], isDefault: true });
    expect(toModelInfo({ value: 'haiku', displayName: 'Haiku', description: '' })).toEqual({ id: 'haiku', displayName: 'Haiku', efforts: [] });
  });

  it('works out where a command comes from', () => {
    const skills = new Set(['dataviz']);
    expect(toCommandInfo({ name: 'compact', description: 'Compact the conversation', argumentHint: '', builtin: true }, skills).source).toBe('builtin');
    expect(toCommandInfo({ name: 'ship', description: 'Ship it (user)', argumentHint: '<branch>' }, skills)).toEqual({
      name: 'ship',
      description: 'Ship it (user)',
      argumentHint: '<branch>',
      source: 'user',
    });
    expect(toCommandInfo({ name: 'lint', description: 'Lint (project)', argumentHint: '' }, skills).source).toBe('project');
    expect(toCommandInfo({ name: 'tools:sync', description: 'Sync', argumentHint: '' }, skills).source).toBe('plugin');
    expect(toCommandInfo({ name: 'mcp__srv__prompt', description: 'From a server', argumentHint: '' }, skills).source).toBe('mcp');
    expect(toCommandInfo({ name: 'dataviz', description: 'Charts', argumentHint: '' }, skills).source).toBe('skill');
    // Current CLIs do not flag built-in commands, so an unmarked one is taken as built in.
    expect(toCommandInfo({ name: 'context', description: 'Show current context usage', argumentHint: '' }, skills).source).toBe('builtin');
  });

  it('maps the account and tells a subscription from an API key', () => {
    expect(toAccountInfo({ email: 'dev@example.com', organization: 'Example', subscriptionType: 'Max', apiProvider: 'firstParty' }, null)).toEqual({
      email: 'dev@example.com',
      organization: 'Example',
      subscriptionType: 'Max',
      authSource: 'subscription',
      rateLimit: null,
    });
    expect(toAccountInfo({ apiKeySource: 'ANTHROPIC_API_KEY' }, null).authSource).toBe('api_key');
    expect(toAccountInfo({ apiProvider: 'bedrock' }, null).authSource).toBe('bedrock');
    expect(toAccountInfo({}, null).authSource).toBeNull();
  });

  it('reads a rate limit event, converting seconds and per-window utilization', () => {
    const info = toRateLimit(
      {
        status: 'allowed_warning',
        resetsAt: 1_798_011_000,
        rateLimitType: 'five_hour',
        unifiedWindows: { five_hour: { utilization: 0.91, resetsAt: 1_798_011_000 }, seven_day: { utilization: 0.4 } },
      },
      5,
    );
    expect(info).toEqual({
      status: 'allowed_warning',
      utilization: 0.91,
      resetsAt: 1_798_011_000_000,
      limitType: 'five_hour',
      fiveHour: { utilization: 0.91, resetsAt: 1_798_011_000_000 },
      sevenDay: { utilization: 0.4, resetsAt: null },
      updatedAt: 5,
    });
    expect(toRateLimit({ status: 'allowed' }, 5)).toEqual({
      status: 'allowed',
      utilization: null,
      resetsAt: null,
      limitType: null,
      fiveHour: null,
      sevenDay: null,
      updatedAt: 5,
    });
    expect(toRateLimit({ status: 'rejected', utilization: 100 }, 5).utilization).toBe(1);
  });
});

describe('launch options', () => {
  const start = (extra: Partial<QueryStart> = {}): QueryStart => ({
    cwd: CWD,
    env: { PATH: '/usr/bin' },
    executable: '/usr/local/bin/claude',
    permissionMode: 'default',
    model: null,
    effort: null,
    resume: null,
    input: new InputQueue(),
    canUseTool: async () => ({ behavior: 'deny', message: 'no' }),
    onStderr: () => {},
    ...extra,
  });

  it('always runs the real Claude Code harness', () => {
    const options = buildOptions(start());
    expect(options.systemPrompt).toEqual({ type: 'preset', preset: 'claude_code' });
    expect(options.settingSources).toEqual(['user', 'project', 'local']);
    expect(options.pathToClaudeCodeExecutable).toBe('/usr/local/bin/claude');
    expect(options.cwd).toBe(CWD);
    expect(options.env).toEqual({ PATH: '/usr/bin' });
    expect(options.includePartialMessages).toBe(true);
    expect(options.permissionMode).toBe('default');
    expect(typeof options.canUseTool).toBe('function');
  });

  it('leaves model, effort and resume to Claude Code unless they are set', () => {
    const bare = buildOptions(start());
    expect('model' in bare).toBe(false);
    expect('effort' in bare).toBe(false);
    expect('resume' in bare).toBe(false);
    expect('allowDangerouslySkipPermissions' in bare).toBe(false);
    expect('model' in buildOptions(start({ model: 'default' }))).toBe(false);

    const set = buildOptions(start({ model: 'haiku', effort: 'high', resume: 'abc-123', permissionMode: 'plan' }));
    expect(set).toMatchObject({ model: 'haiku', effort: 'high', resume: 'abc-123', permissionMode: 'plan' });
  });

  it('names extra folders only when there are any', () => {
    expect('additionalDirectories' in buildOptions(start())).toBe(false);
    expect(buildOptions(start({ additionalDirectories: ['/data/attachments/ses_1'] })).additionalDirectories).toEqual([
      '/data/attachments/ses_1',
    ]);
  });

  it('passes the bypass flag only when the session asks for bypass', () => {
    expect(buildOptions(start({ permissionMode: 'bypassPermissions' })).allowDangerouslySkipPermissions).toBe(true);
    expect(buildOptions(start({ permissionMode: 'acceptEdits' })).allowDangerouslySkipPermissions).toBeUndefined();
  });
});

describe('input queue', () => {
  it('hands items over in order and ends cleanly', async () => {
    const queue = new InputQueue<number>();
    const seen: number[] = [];
    const reader = (async () => {
      for await (const item of queue) seen.push(item);
    })();
    queue.push(1);
    queue.push(2);
    await new Promise((resolve) => setImmediate(resolve));
    queue.push(3);
    queue.end();
    await reader;
    expect(seen).toEqual([1, 2, 3]);
    expect(() => queue.push(4)).toThrow();
  });
});
