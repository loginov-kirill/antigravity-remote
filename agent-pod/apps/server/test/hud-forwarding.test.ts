import fs from 'node:fs';
import { describe, expect, it } from 'vitest';
import { parse, requestResponseSchema, sendMessageSchema } from '../src/modules/claude/routes.ts';

/**
 * The Mac HUD forwards replies from the phone to Pod (`antigravity-hud/src/PodSessionCore.swift`).
 * Its own suite checks that it builds exactly these bodies, this one that Pod still takes them.
 */
const fixtures = JSON.parse(
  fs.readFileSync(new URL('../../../../antigravity-hud/tests/fixtures/pod_request_bodies.json', import.meta.url), 'utf8'),
) as { name: string; route: 'messages' | 'requests'; body: Record<string, unknown> }[];

describe('bodies sent by the HUD', () => {
  it.each(fixtures)('$route: $name', ({ route, body }) => {
    const parsed = route === 'messages' ? parse(sendMessageSchema, body) : parse(requestResponseSchema, body);
    // Nothing the HUD says is dropped on the way in.
    expect(parsed).toMatchObject(body);
  });
});
