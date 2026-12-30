import {
  getSessionInfo,
  getSessionMessages,
  listSessions,
  query,
  type AccountInfo as SdkAccountInfo,
  type ModelInfo as SdkModelInfo,
  type Options,
  type Query,
  type SDKUserMessage,
} from '@anthropic-ai/claude-agent-sdk';
import { InputQueue } from './input-queue.ts';
import type { ClaudeSdk, LiveQuery, OneShotStart, PlanLimits, ProbeStart, QueryStart } from './types.ts';

/**
 * Launch options for an interactive session. The point of Pod is to run the
 * user's own Claude Code, so the preset system prompt and all three setting
 * sources are fixed here: with them the CLI loads the same CLAUDE.md files,
 * settings, hooks, skills, MCP servers and permission rules a terminal
 * session in that folder would.
 */
export function buildOptions(start: QueryStart): Options {
  const options: Options = {
    cwd: start.cwd,
    env: start.env,
    pathToClaudeCodeExecutable: start.executable,
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    settingSources: ['user', 'project', 'local'],
    permissionMode: start.permissionMode,
    includePartialMessages: true,
    // Subagent text is forwarded so the transcript can nest it under the Agent call.
    forwardSubagentText: true,
    // A person answers Pod's permission requests, so an unchecked auto mode call may be asked about.
    askWhenAutoModeCannotCheck: true,
    canUseTool: start.canUseTool,
    stderr: start.onStderr,
  };
  // The CLI refuses bypass mode unless this is set alongside it.
  if (start.permissionMode === 'bypassPermissions') options.allowDangerouslySkipPermissions = true;
  if (start.model && start.model !== 'default') options.model = start.model;
  if (start.effort) options.effort = start.effort;
  if (start.resume) options.resume = start.resume;
  if (start.additionalDirectories?.length) options.additionalDirectories = start.additionalDirectories;
  return options;
}

function wrap(running: Query): LiveQuery {
  let closed = false;
  return {
    messages: running,
    interrupt: async () => (await running.interrupt()) ?? undefined,
    setPermissionMode: async (mode) => (await running.setPermissionMode(mode))?.mode ?? null,
    setModel: (model) => running.setModel(model && model !== 'default' ? model : undefined),
    // The flag settings layer is the SDK's live setter for effort; null goes back to the model default.
    setEffort: (effort) => running.applyFlagSettings({ effortLevel: effort }),
    supportedModels: () => running.supportedModels(),
    supportedCommands: () => running.supportedCommands(),
    accountInfo: () => running.accountInfo(),
    contextUsage: async () => {
      const usage = await running.getContextUsage({ detail: 'summary' });
      return { totalTokens: usage.totalTokens, maxTokens: usage.maxTokens };
    },
    close: () => {
      if (closed) return;
      closed = true;
      running.close();
    },
  };
}

/**
 * A helper prompt, not a session: no tools, no user or project settings (a
 * CLAUDE.md would shape the answer), no MCP servers, one turn, and nothing
 * written to the user's conversation list.
 */
async function oneShot(opts: OneShotStart): Promise<string> {
  const abortController = new AbortController();
  const onAbort = () => abortController.abort();
  if (opts.signal.aborted) abortController.abort();
  opts.signal.addEventListener('abort', onAbort, { once: true });

  const running = query({
    prompt: opts.prompt,
    options: {
      cwd: opts.cwd,
      env: opts.env,
      pathToClaudeCodeExecutable: opts.executable,
      model: opts.model,
      tools: [],
      maxTurns: 1,
      persistSession: false,
      settingSources: [],
      strictMcpConfig: true,
      permissionMode: 'dontAsk',
      systemPrompt: 'You are a concise assistant inside a developer tool. Answer with plain text only, no preamble.',
      abortController,
    },
  });

  let answer = '';
  let lastText = '';
  let failure: string | null = null;
  try {
    for await (const message of running) {
      if (message.type === 'assistant' && message.parent_tool_use_id === null) {
        const text = message.message.content
          .map((block) => (block.type === 'text' ? block.text : ''))
          .join('')
          .trim();
        if (text) lastText = text;
      } else if (message.type === 'result') {
        if (message.subtype === 'success') {
          if (message.is_error) failure = message.result || 'Claude Code reported an error';
          else answer = message.result;
        } else {
          failure = message.errors.join('; ') || message.subtype;
        }
      }
    }
  } finally {
    opts.signal.removeEventListener('abort', onAbort);
    running.close();
  }
  const text = (answer || lastText).trim();
  if (!text && failure) throw new Error(failure);
  return text;
}

function withTimeout<T>(promise: Promise<T>, ms: number, what: string): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${what} timed out`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

/** Start a bare process, ask it something, and end it. No message is ever sent, so no tokens are used. */
async function askBare<T>(opts: ProbeStart, ask: (running: Query) => Promise<T>, what: string): Promise<T> {
  const input = new InputQueue<SDKUserMessage>();
  const running = query({
    prompt: input,
    options: {
      cwd: opts.cwd,
      env: opts.env,
      pathToClaudeCodeExecutable: opts.executable,
      tools: [],
      settingSources: [],
      strictMcpConfig: true,
      persistSession: false,
      permissionMode: 'dontAsk',
    },
  });
  // The stream must be drained for control responses to arrive.
  const drain = (async () => {
    try {
      for await (const _ of running) {
        // Nothing is expected before the first prompt.
      }
    } catch {
      // Closing the process ends the stream with an error; that is the plan.
    }
  })();
  try {
    return await withTimeout(ask(running), 30_000, what);
  } finally {
    input.end();
    running.close();
    await drain;
  }
}

async function probe(opts: ProbeStart): Promise<{ models: SdkModelInfo[]; account: SdkAccountInfo | null }> {
  const init = await askBare(opts, (running) => running.initializationResult(), 'Reading Claude Code capabilities');
  return { models: init.models ?? [], account: init.account ?? null };
}

async function planLimits(opts: ProbeStart): Promise<PlanLimits | null> {
  const usage = await askBare(
    opts,
    // Skipping behaviors avoids a scan of every recent transcript.
    (running) => running.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET({ skipBehaviors: true }),
    'Reading the usage limits',
  );
  return usage.rate_limits_available ? usage.rate_limits : null;
}

export const realSdk: ClaudeSdk = {
  start: (opts) => wrap(query({ prompt: opts.input, options: buildOptions(opts) })),
  oneShot,
  probe,
  planLimits,
  listSessions: (dir) => listSessions({ dir }),
  sessionInfo: (claudeSessionId, dir) => getSessionInfo(claudeSessionId, dir ? { dir } : undefined),
  sessionMessages: (claudeSessionId, dir) => getSessionMessages(claudeSessionId, dir ? { dir } : undefined),
};
