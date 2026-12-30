import { beforeEach, describe, expect, it } from 'vitest';
import { ui, useUi, type MainView } from './ui.ts';

describe('showFleet', () => {
  beforeEach(() => useUi.setState({ engineFilter: 'all', view: 'session', selectedSessionId: null, drafts: {} }));

  it('closes the open chat and keeps its draft', () => {
    useUi.setState({ selectedSessionId: 'ses_1', drafts: { ses_1: 'half a thought' } });
    ui().showFleet('claude');
    expect(ui()).toMatchObject({ engineFilter: 'claude', view: 'session', selectedSessionId: null });
    expect(ui().drafts).toEqual({ ses_1: 'half a thought' });
  });

  it.each<MainView>(['inbox', 'analytics', 'automations'])('leaves the %s screen', (view) => {
    useUi.setState({ view });
    ui().showFleet('antigravity');
    expect(ui()).toMatchObject({ engineFilter: 'antigravity', view: 'session' });
  });

  it('comes back to the fleet when the active filter is clicked again', () => {
    useUi.setState({ engineFilter: 'claude', selectedSessionId: 'ses_1' });
    ui().showFleet('claude');
    expect(ui().selectedSessionId).toBeNull();
  });
});

describe('toggleFleetPhase', () => {
  beforeEach(() => useUi.setState({ fleetPhase: null }));

  it('picks a status, switches to another, and clears on a second click', () => {
    ui().toggleFleetPhase('running');
    expect(ui().fleetPhase).toBe('running');
    ui().toggleFleetPhase('completed');
    expect(ui().fleetPhase).toBe('completed');
    ui().toggleFleetPhase('completed');
    expect(ui().fleetPhase).toBeNull();
  });
});
