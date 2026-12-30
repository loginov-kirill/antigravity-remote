import type { PermissionResult, PermissionUpdate } from '@anthropic-ai/claude-agent-sdk';
import {
  PERMISSION_MODES,
  type Id,
  type PendingRequest,
  type PermissionMode,
  type PermissionSuggestion,
  type Question,
  type RequestResponse,
} from '@pod/protocol';
import type { Bus } from '../../core/bus.ts';
import { badRequest, notFound } from '../../util/errors.ts';
import { newId } from '../../util/ids.ts';
import { toolDiff } from './diff.ts';
import { asRecord, asString, clampStrings, clip } from './text.ts';
import { summarizeTool } from './tool-summary.ts';

export function modeLabel(mode: string): string {
  if (mode === 'dontAsk') return "Don't ask";
  return PERMISSION_MODES.find((entry) => entry.id === mode)?.label ?? mode;
}

function scopeText(destination: string): string {
  switch (destination) {
    case 'session':
    case 'cliArg':
      return 'for this session';
    case 'localSettings':
      return 'in this project (only for you)';
    case 'projectSettings':
      return 'in this project';
    case 'userSettings':
      return 'in all projects';
    default:
      return '';
  }
}

/** What a permission rule covers, in words. `Bash(npm test:*)` reads as "npm test". */
function ruleText(toolName: string, ruleContent: string | undefined): string {
  const content = ruleContent?.trim();
  const mcp = /^mcp__(.+?)(?:__(.+))?$/.exec(toolName);
  if (mcp) {
    const server = (mcp[1] as string).replace(/_/g, ' ');
    return mcp[2] ? `${mcp[2].replace(/_/g, ' ')} from ${server}` : `every tool from ${server}`;
  }
  if (!content) return toolName === 'Bash' ? 'every command' : toolName;
  if (toolName === 'Bash') return clip(content.replace(/:\*$/, '').replace(/\s\*$/, ''), 70);
  if (toolName === 'WebFetch') return `fetching ${content.replace(/^domain:/, '')}`;
  if (toolName === 'Read') return `reading ${content}`;
  if (toolName === 'Edit' || toolName === 'Write' || toolName === 'MultiEdit') return `edits to ${content}`;
  return `${toolName} ${clip(content, 60)}`;
}

function joinWords(parts: string[]): string {
  if (parts.length <= 1) return parts.join('');
  return `${parts.slice(0, -1).join(', ')} and ${parts[parts.length - 1]}`;
}

/** A permission suggestion from the SDK as a sentence, e.g. "Always allow npm test in this project". */
export function describeSuggestion(update: PermissionUpdate): string {
  const scope = scopeText(update.destination);
  const tail = scope ? ` ${scope}` : '';
  switch (update.type) {
    case 'addRules':
    case 'replaceRules': {
      const what = joinWords(update.rules.map((rule) => ruleText(rule.toolName, rule.ruleContent)));
      const verb = update.behavior === 'allow' ? 'Always allow' : update.behavior === 'deny' ? 'Always deny' : 'Always ask about';
      return `${verb} ${what}${tail}`;
    }
    case 'removeRules': {
      const what = joinWords(update.rules.map((rule) => ruleText(rule.toolName, rule.ruleContent)));
      return `Remove the ${update.behavior} rule for ${what}${tail}`;
    }
    case 'setMode':
      return `Switch to ${modeLabel(update.mode)} mode${tail}`;
    case 'addDirectories':
      return `Allow access to ${joinWords(update.directories)}${tail}`;
    case 'removeDirectories':
      return `Remove access to ${joinWords(update.directories)}${tail}`;
    default:
      return 'Remember this choice';
  }
}

export function toQuestions(input: Record<string, unknown>): Question[] {
  const raw = Array.isArray(input.questions) ? input.questions : [];
  return raw.map((entry) => {
    const question = asRecord(entry);
    const options = Array.isArray(question.options) ? question.options : [];
    return {
      question: asString(question.question) ?? '',
      header: asString(question.header) ?? '',
      options: options.map((option) => ({
        label: asString(asRecord(option).label) ?? '',
        description: asString(asRecord(option).description) ?? '',
      })),
      multiSelect: question.multiSelect === true,
    };
  });
}

/** The subset of the SDK's canUseTool options this module reads. */
export interface PermissionAsk {
  signal: AbortSignal;
  suggestions?: PermissionUpdate[];
  blockedPath?: string;
  decisionReason?: string;
  title?: string;
  description?: string;
  suppressAlwaysAllowRule?: boolean;
  toolUseID: string;
  agentID?: string;
}

interface Pending {
  request: PendingRequest;
  toolUseId: string;
  input: Record<string, unknown>;
  suggestions: Map<Id, PermissionUpdate>;
  resolve(result: PermissionResult): void;
  dispose(): void;
}

export interface AnswerOutcome {
  toolUseId: string;
  denied: boolean;
  /** Set when a plan was approved: the mode to continue in. */
  continueIn: PermissionMode | null;
}

/**
 * Requests that block a session on the user. Each one is a `canUseTool` call
 * the SDK is waiting on; answering it resolves the promise the CLI is
 * blocked behind. They live in memory only: a restart ends the processes
 * that were waiting.
 */
export class RequestBroker {
  private readonly pending = new Map<Id, Pending>();

  constructor(
    private readonly bus: Bus,
    /** Called after a session's set of open requests changed. */
    private readonly onChange: (sessionId: Id) => void,
  ) {}

  list(): PendingRequest[] {
    return [...this.pending.values()].map((entry) => entry.request);
  }

  forSession(sessionId: Id): PendingRequest[] {
    return this.list().filter((request) => request.sessionId === sessionId);
  }

  open(
    sessionId: Id,
    toolName: string,
    input: Record<string, unknown>,
    ask: PermissionAsk,
    context: { cwd: string; agentLabel: string | null },
  ): Promise<PermissionResult> {
    return new Promise<PermissionResult>((resolve) => {
      const id = newId('req');
      const createdAt = Date.now();
      const suggestions = new Map<Id, PermissionUpdate>();
      let request: PendingRequest;

      if (toolName === 'AskUserQuestion') {
        request = { kind: 'question', id, sessionId, createdAt, questions: toQuestions(input) };
      } else if (toolName === 'ExitPlanMode') {
        request = { kind: 'plan', id, sessionId, createdAt, plan: asString(input.plan) ?? '' };
      } else {
        const listed: PermissionSuggestion[] = [];
        if (!ask.suppressAlwaysAllowRule) {
          (ask.suggestions ?? []).forEach((update, index) => {
            const suggestionId = `sug_${index + 1}`;
            suggestions.set(suggestionId, update);
            listed.push({ id: suggestionId, label: describeSuggestion(update) });
          });
        }
        const reason =
          ask.decisionReason ??
          (ask.blockedPath ? `Needs access to ${ask.blockedPath}` : null) ??
          ask.title ??
          null;
        request = {
          kind: 'permission',
          id,
          sessionId,
          createdAt,
          toolName,
          summary: summarizeTool(toolName, input, context.cwd),
          input: clampStrings(input),
          diff: toolDiff(toolName, input, context.cwd),
          reason,
          suggestions: listed,
          agentLabel: context.agentLabel,
        };
      }

      const onAbort = () => {
        this.settle(id, { behavior: 'deny', message: 'The request was cancelled.', toolUseID: ask.toolUseID });
      };
      ask.signal.addEventListener('abort', onAbort, { once: true });
      this.pending.set(id, {
        request,
        toolUseId: ask.toolUseID,
        input,
        suggestions,
        resolve,
        dispose: () => ask.signal.removeEventListener('abort', onAbort),
      });
      this.bus.publish({ type: 'request.open', request });
      this.onChange(sessionId);
      if (ask.signal.aborted) onAbort();
    });
  }

  private settle(id: Id, result: PermissionResult): Pending | null {
    const entry = this.pending.get(id);
    if (!entry) return null;
    this.pending.delete(id);
    entry.dispose();
    entry.resolve(result);
    this.bus.publish({ type: 'request.close', sessionId: entry.request.sessionId, id });
    this.onChange(entry.request.sessionId);
    return entry;
  }

  /** The open request with this id, if it belongs to the session. */
  find(sessionId: Id, requestId: Id): PendingRequest | undefined {
    const entry = this.pending.get(requestId);
    return entry && entry.request.sessionId === sessionId ? entry.request : undefined;
  }

  /**
   * Apply the user's answer. Throws 404 for an unknown request and 400 for an
   * answer of the wrong kind. `planMode` is the mode an approved plan
   * continues in, when the caller has to pick a different one than asked for.
   */
  answer(sessionId: Id, requestId: Id, response: RequestResponse, planMode?: PermissionMode): AnswerOutcome {
    const entry = this.pending.get(requestId);
    if (!entry || entry.request.sessionId !== sessionId) throw notFound('Request');
    const { request, toolUseId, input } = entry;
    if (request.kind !== response.kind) {
      throw badRequest(`This is a ${request.kind} request, not a ${response.kind} request`, 'wrong_request_kind');
    }

    let result: PermissionResult;
    let continueIn: PermissionMode | null = null;

    if (response.kind === 'permission') {
      if (response.decision === 'allow') {
        const accepted = (response.acceptSuggestionIds ?? [])
          .map((id) => entry.suggestions.get(id))
          .filter((update): update is PermissionUpdate => update !== undefined);
        result = {
          behavior: 'allow',
          updatedInput: input,
          toolUseID: toolUseId,
          decisionClassification: accepted.length > 0 ? 'user_permanent' : 'user_temporary',
          ...(accepted.length > 0 ? { updatedPermissions: accepted } : {}),
        };
      } else {
        result = {
          behavior: 'deny',
          message: response.message?.trim() || 'The user denied this action.',
          toolUseID: toolUseId,
          decisionClassification: 'user_reject',
        };
      }
    } else if (response.kind === 'question') {
      if (response.skipped) {
        result = {
          behavior: 'deny',
          message: 'The user skipped this question. Continue without an answer, or ask in plain text if you still need one.',
          toolUseID: toolUseId,
          decisionClassification: 'user_reject',
        };
      } else {
        result = {
          behavior: 'allow',
          updatedInput: { ...input, answers: response.answers },
          toolUseID: toolUseId,
          decisionClassification: 'user_temporary',
        };
      }
    } else if (response.decision === 'approve') {
      continueIn = planMode ?? response.permissionMode ?? 'acceptEdits';
      result = {
        behavior: 'allow',
        updatedInput: input,
        toolUseID: toolUseId,
        decisionClassification: 'user_temporary',
        // Leaving plan mode and entering the chosen one in the same step means no tool call runs in between.
        updatedPermissions: [{ type: 'setMode', mode: continueIn, destination: 'session' }],
      };
    } else {
      const feedback = response.feedback?.trim();
      result = {
        behavior: 'deny',
        message: feedback
          ? `The user did not approve the plan and said: ${feedback}`
          : 'The user did not approve the plan. Stay in plan mode and ask what should change.',
        toolUseID: toolUseId,
        decisionClassification: 'user_reject',
      };
    }

    this.settle(requestId, result);
    return { toolUseId, denied: result.behavior === 'deny', continueIn };
  }

  /**
   * Let the open permission calls of a session through without asking, for a
   * switch to a mode that does not ask. A question and a plan still need the
   * user, so those stay open.
   */
  allowOpen(sessionId: Id): void {
    for (const [id, entry] of [...this.pending]) {
      if (entry.request.sessionId !== sessionId || entry.request.kind !== 'permission') continue;
      this.settle(id, {
        behavior: 'allow',
        updatedInput: entry.input,
        toolUseID: entry.toolUseId,
        decisionClassification: 'config',
      });
    }
  }

  /** Close every open request of a session, denying the calls behind them. */
  closeAll(sessionId: Id, message: string): void {
    for (const [id, entry] of [...this.pending]) {
      if (entry.request.sessionId !== sessionId) continue;
      this.settle(id, { behavior: 'deny', message, toolUseID: entry.toolUseId });
    }
  }
}
