import {
  StartRefused,
  type StartFailure,
  type SyncBridge,
} from '@/sync/bridge';
import type { SyncEvent, SyncMode, SyncStatus } from '@/sync/events';
import {
  createSyncStore,
  type SyncSession,
  type SyncStoreDeps,
} from '@/sync/store';

export type FakeBridge = {
  bridge: SyncBridge;
  starts: Array<{
    mode: SyncMode;
    publishableKey: string;
    accessToken: string;
  }>;
  listens: () => number;
  /** The program sends a line. */
  emit(event: SyncEvent): void;
  setStatus(status: SyncStatus): void;
  /** The next `start` is refused by the shell. */
  refuseStart(reason: StartFailure): void;
  /** `start` waits until `release` is called. */
  holdStart(): { release: () => void };
};

export function fakeBridge(desktop = true): FakeBridge {
  let handler: ((event: SyncEvent) => void) | null = null;
  let listens = 0;
  let status: SyncStatus = { running: false, last: null };
  let refusal: StartFailure | null = null;
  let gate: Promise<void> | null = null;
  const starts: FakeBridge['starts'] = [];
  const bridge: SyncBridge = {
    isDesktop: () => desktop,
    async start(mode, publishableKey, accessToken) {
      starts.push({ mode, publishableKey, accessToken });
      if (gate) await gate;
      if (refusal !== null) {
        const reason = refusal;
        refusal = null;
        throw new StartRefused(reason);
      }
    },
    status: () => Promise.resolve(status),
    listen(next) {
      listens += 1;
      handler = next;
      return Promise.resolve(() => {
        handler = null;
      });
    },
  };
  return {
    bridge,
    starts,
    listens: () => listens,
    emit(event) {
      handler?.(event);
    },
    setStatus(next) {
      status = next;
    },
    refuseStart(reason) {
      refusal = reason;
    },
    holdStart() {
      let release: () => void = () => undefined;
      gate = new Promise<void>((resolve) => {
        release = () => {
          gate = null;
          resolve();
        };
      });
      return { release };
    },
  };
}

export const NOW = Date.parse('2026-12-16T12:00:00.000Z');
export const PUBLISHABLE = 'sb_publishable_syntheticKey0123456789abcdef';

export function session(token: string, secondsLeft: number): SyncSession {
  return { accessToken: token, expiresAt: NOW + secondsLeft * 1000 };
}

export type Harness = {
  fake: FakeBridge;
  deps: SyncStoreDeps;
  store: ReturnType<typeof createSyncStore>;
  calls: { refresh: number; accounting: number };
};

export function harness(
  overrides: Partial<SyncStoreDeps> & { desktop?: boolean } = {},
): Harness {
  const { desktop, ...rest } = overrides;
  const fake = fakeBridge(desktop ?? true);
  const calls = { refresh: 0, accounting: 0 };
  const deps: SyncStoreDeps = {
    bridge: fake.bridge,
    getSession: () => Promise.resolve(session('token-current', 3600)),
    refreshSession: () => {
      calls.refresh += 1;
      return Promise.resolve(session('token-refreshed', 3600));
    },
    publishableKey: () => PUBLISHABLE,
    now: () => NOW,
    runAccounting: () => {
      calls.accounting += 1;
      return Promise.resolve();
    },
    ...rest,
  };
  return { fake, deps, store: createSyncStore(deps), calls };
}

export const progressEvent = (
  patch: Partial<Extract<SyncEvent, { type: 'progress' }>> = {},
): SyncEvent => ({
  type: 'progress',
  step: 'sending',
  pagesDone: 1,
  pagesTotal: 4,
  shiftsSent: 2,
  ordersSent: 30,
  round: 0,
  ...patch,
});

export const resultEvent = (complete: boolean): SyncEvent => ({
  type: 'result',
  mode: 'period',
  complete,
  pages: 4,
  shiftsSent: 2,
  confirmedMissing: 0,
  missingShifts: 0,
});

export async function settle(): Promise<void> {
  for (let i = 0; i < 10; i += 1) {
    await Promise.resolve();
  }
}
