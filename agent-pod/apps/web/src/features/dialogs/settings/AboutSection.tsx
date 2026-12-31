import type { ReactNode } from 'react';
import { TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME, PROTOCOL_VERSION } from '@pod/protocol';
import { useData } from '../../../state/store.ts';
import { maskEmail } from '../logic/pairing.ts';
import { Note, SectionLabel } from '../parts.tsx';

function authSourceLabel(source: string | null): string {
  if (source === 'subscription') return 'Claude login';
  if (source === 'api_key') return 'API key from the environment';
  return source ?? 'Unknown';
}

function planLabel(plan: string | null): string {
  if (!plan) return 'Unknown';
  return plan.charAt(0).toUpperCase() + plan.slice(1).replace(/_/g, ' ');
}

function Fact({ label, children, mono }: { label: string; children: ReactNode; mono?: boolean }) {
  return (
    <div className="dlg-fact">
      <dt>{label}</dt>
      <dd className={mono ? 'mono' : undefined}>{children}</dd>
    </div>
  );
}

export function AboutSection() {
  const host = useData((s) => s.host);
  const account = useData((s) => s.account);
  const claude = host?.claude;
  const mismatch = host ? host.protocolVersion !== PROTOCOL_VERSION : false;

  return (
    <>
      <SectionLabel>{PRODUCT_NAME}</SectionLabel>
      <dl className="dlg-facts-list">
        <Fact label="Version" mono>
          {host?.podVersion ?? 'Unknown'}
        </Fact>
        <Fact label="Protocol" mono>
          {host ? host.protocolVersion : 'Unknown'}
        </Fact>
        <Fact label="Host">{host?.name ?? 'Unknown'}</Fact>
      </dl>
      {mismatch ? (
        <Note tone="warn" icon={<TriangleAlert size={15} aria-hidden="true" />}>
          This page speaks protocol {PROTOCOL_VERSION} and the daemon speaks {host?.protocolVersion}. Reload the page,
          or update {PRODUCT_NAME}, so both match.
        </Note>
      ) : null}

      <SectionLabel>Claude Code</SectionLabel>
      {claude && !claude.found ? (
        <Note tone="danger" icon={<TriangleAlert size={15} aria-hidden="true" />}>
          Claude Code was not found on this Mac. Install it, make sure the claude command works in a terminal, then
          restart {PRODUCT_NAME}. Sessions cannot start without it.
        </Note>
      ) : (
        <dl className="dlg-facts-list">
          <Fact label="Version" mono>
            {claude?.version ?? 'Unknown'}
          </Fact>
          <Fact label="Path" mono>
            {claude?.path ?? 'Unknown'}
          </Fact>
        </dl>
      )}

      <SectionLabel>Account</SectionLabel>
      {account ? (
        <dl className="dlg-facts-list">
          <Fact label="Plan">{planLabel(account.subscriptionType)}</Fact>
          <Fact label="Signed in with">{authSourceLabel(account.authSource)}</Fact>
          {account.email ? (
            <Fact label="Email" mono>
              {maskEmail(account.email)}
            </Fact>
          ) : null}
        </dl>
      ) : (
        <div className="dlg-empty-line">Not known yet. Claude Code reports the account when the first session starts.</div>
      )}

      <SectionLabel>How it works</SectionLabel>
      <p className="dlg-prose">
        Sessions run the Claude Code CLI installed on this Mac through the official Agent SDK, with the standard Claude
        Code system prompt and your own settings. So an agent here behaves the way it does in the terminal: same tools,
        same permission rules, same CLAUDE.md files.
      </p>
    </>
  );
}
