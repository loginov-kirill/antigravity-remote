# Pod: notes for agents working in this repository

Pod is a local cockpit for parallel Claude Code sessions: a Node daemon (`apps/server`), a React web
app (`apps/web`), a native Mac shell (`apps/desktop`) and a shared protocol (`packages/protocol`).
Read `README.md` for what it does and `docs/SECURITY.md` for the security model.

## Ground rules

- English only, everywhere: code, comments, UI strings, commit messages, docs.
- Plain ASCII punctuation in all text. No em-dashes or en-dashes, no Unicode arrows, no curly quotes,
  no ellipsis character. The middle dot `·` is the one separator the interface uses.
- Never commit secrets or anything personal: tokens, emails, usernames, home paths, IP addresses,
  Apple team identifiers.
- Sessions must keep running the real Claude Code: the installed `claude` binary through
  `@anthropic-ai/claude-agent-sdk` with `systemPrompt: { type: 'preset', preset: 'claude_code' }`
  and `settingSources: ['user', 'project', 'local']`. Do not replace the system prompt, drop setting
  sources, or default to a bypass permission mode.
- The security checks in `apps/server/src/core/http.ts` (Host allowlist, Origin allowlist, token on
  every route and socket, loopback-only bind) are not optional. A change that weakens one needs an
  explicit decision from the owner.

## Layout

- `packages/protocol/src/index.ts` is the contract: every REST body, every WebSocket frame and the
  route table. Change it first, additively, then the server and the clients.
- `apps/server/src/core`: config, auth, event bus, persistence (`Db`, `TranscriptStore`), HTTP and
  WebSocket setup, network exposure. `apps/server/src/modules/<name>`: one `PodModule` each
  (`system`, `projects`, `claude`, `git`, `files`, `terminal`, `automations`, `analytics`).
  `antigravity` mirrors the Google Antigravity desktop app: it reads the app's data folder and drives
  the running app over its DevTools port; sessions with `engine: "antigravity"` are handed to it by
  the session routes. Modules talk to each other only through `ctx.services`.
- `apps/web/src/state/store.ts` holds server data and applies events. `state/ui.ts` holds layout and
  dialog state. `lib/actions.ts` is where user actions live. `features/<name>` owns its components
  and CSS, with a class prefix per feature. Shared primitives are in `components` and
  `styles/base.css`. Colors come from `styles/tokens.css`, never from literals.

## Conventions

- TypeScript is strict with `noUncheckedIndexedAccess` and `verbatimModuleSyntax`. Relative imports
  carry the `.ts` / `.tsx` extension. The server runs from source with `tsx`.
- Server state changes go through `ctx.db.<collection>.upsert / update / remove`, which persist and
  broadcast. External programs run through `run` / `git` in `util/exec.ts`, never through a shell.
  Client-supplied paths go through `resolveInside`.
- zustand selectors must return stable values. Derive arrays and objects with `useMemo` or
  `useShallow`.
- Tests use a throwaway data directory (`createTestApp` in `apps/server/test/helpers.ts`). Never
  point a test or a manual run at `~/.agent-pod`: use `POD_HOME` and `POD_PORT`.

## Check your work

```bash
npm run typecheck
npm test
npm run build
```

For anything visual, run `npm run dev` and look at the page in both themes and at phone width.
