import { useEffect, useRef, useSyncExternalStore } from 'react';
import { supabase, readSupabaseEnv } from '@/lib/supabase';
import { runAccountingAfterUpdate } from '@/sync/accounting';
import { StartRefused, tauriBridge, type SyncBridge } from '@/sync/bridge';
import type {
  SyncErrorCode,
  SyncEvent,
  SyncMode,
  SyncProgress,
  SyncResult,
} from '@/sync/events';

/** A token with less than this left is refreshed before the program starts. */
export const REFRESH_MARGIN_MS = 10 * 60 * 1000;

export type SyncSession = { accessToken: string; expiresAt: number };

/** Thrown by a session refresh that could not reach the server. */
export class RefreshNetworkError extends Error {
  constructor() {
    super('refresh network failure');
    this.name = 'RefreshNetworkError';
  }
}

export type SyncPhase = 'idle' | 'starting' | 'running' | 'finished' | 'failed';

export type SyncState = {
  phase: SyncPhase;
  progress: SyncProgress | null;
  result: SyncResult | null;
  error: SyncErrorCode | null;
  /** Goes up when stored data changed: a page reloads its data when it does. */
  dataVersion: number;
};

export type SyncStoreDeps = {
  bridge: SyncBridge;
  getSession(): Promise<SyncSession | null>;
  refreshSession(): Promise<SyncSession | null>;
  publishableKey(): string | null;
  now(): number;
  runAccounting(): Promise<void>;
};

export type SyncStore = {
  getState: () => SyncState;
  subscribe: (listener: () => void) => () => void;
  isDesktop: () => boolean;
  /** Listens to the shell and learns whether a program already runs. */
  attach: () => Promise<void>;
  start: (mode?: SyncMode) => Promise<void>;
};

const initialState: SyncState = {
  phase: 'idle',
  progress: null,
  result: null,
  error: null,
  dataVersion: 0,
};

/**
 * The state of the update lives here, outside any page: leaving a page does not
 * stop the update, and coming back shows where it is.
 */
export function createSyncStore(deps: SyncStoreDeps): SyncStore {
  let state: SyncState = initialState;
  const listeners = new Set<() => void>();
  let attached: Promise<void> | null = null;

  // The phase can change during any wait; read it again, never keep it.
  function phaseNow(): SyncPhase {
    return state.phase;
  }

  function set(patch: Partial<SyncState>): void {
    state = { ...state, ...patch };
    for (const listener of listeners) listener();
  }

  function fail(code: SyncErrorCode): void {
    set({ phase: 'failed', error: code, progress: null, result: null });
  }

  async function afterGoodResult(): Promise<void> {
    // The data is stored, whether the run is complete or not: show it now.
    set({ dataVersion: state.dataVersion + 1 });
    try {
      await deps.runAccounting();
    } catch {
      // The accounting result never changes the message about the update.
    }
    set({ dataVersion: state.dataVersion + 1 });
  }

  function onEvent(event: SyncEvent): void {
    if (event.type === 'progress') {
      set({ phase: 'running', progress: event, result: null, error: null });
      return;
    }
    if (event.type === 'error') {
      fail(event.code);
      return;
    }
    set({ phase: 'finished', result: event, progress: null, error: null });
    void afterGoodResult();
  }

  function attach(): Promise<void> {
    if (!deps.bridge.isDesktop()) return Promise.resolve();
    attached ??= (async () => {
      let stopListening: (() => void) | null = null;
      try {
        stopListening = await deps.bridge.listen(onEvent);
        const status = await deps.bridge.status();
        // A click can come first: then the phase is 'starting', and the program
        // that already runs is followed instead of starting another.
        if (phaseNow() !== 'idle' && phaseNow() !== 'starting') return;
        if (status.running) {
          set({
            phase: 'running',
            progress: status.last?.type === 'progress' ? status.last : null,
          });
        } else if (phaseNow() === 'starting') {
          // Nothing runs, and the owner asked for a new update.
          return;
        } else if (status.last?.type === 'error') {
          fail(status.last.code);
        } else if (status.last?.type === 'result') {
          // The window was reloaded after the run: show how it ended, and do
          // nothing more.
          set({ phase: 'finished', result: status.last });
        }
      } catch {
        // Without the shell the button cannot run; it says so when pressed.
        // The next try listens again, so this one must not stay.
        void Promise.resolve(stopListening?.()).catch(() => undefined);
        attached = null;
      }
    })();
    return attached;
  }

  async function currentSession(): Promise<SyncSession | null> {
    const session = await deps.getSession();
    if (session === null) return null;
    if (session.expiresAt - deps.now() >= REFRESH_MARGIN_MS) return session;
    return deps.refreshSession();
  }

  async function start(mode: SyncMode = 'period'): Promise<void> {
    if (!deps.bridge.isDesktop()) return;
    // Set before any wait, so that a second click starts nothing.
    if (state.phase === 'starting' || state.phase === 'running') return;
    set({ phase: 'starting', progress: null, result: null, error: null });
    try {
      await attach();
      // Without the events of the shell the page would wait for ever.
      if (attached === null) {
        fail('other');
        return;
      }
      if (phaseNow() !== 'starting') return;
      let session: SyncSession | null;
      try {
        session = await currentSession();
      } catch (error) {
        if (phaseNow() !== 'starting') return;
        fail(
          error instanceof RefreshNetworkError ? 'network' : 'session_invalid',
        );
        return;
      }
      // An event that came during the wait has the last word.
      if (phaseNow() !== 'starting') return;
      if (session === null) {
        fail('session_invalid');
        return;
      }
      const key = deps.publishableKey();
      if (key === null) {
        fail('other');
        return;
      }
      await deps.bridge.start(mode, key, session.accessToken);
      // An event may already have moved the state on.
      if (phaseNow() === 'starting') set({ phase: 'running' });
    } catch (error) {
      if (error instanceof StartRefused && error.reason === 'already_running') {
        // A program of this app runs: follow it through its events.
        if (phaseNow() === 'starting') set({ phase: 'running' });
        return;
      }
      if (phaseNow() === 'starting') fail('other');
    }
  }

  return {
    getState: () => state,
    subscribe(listener) {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
    isDesktop: () => deps.bridge.isDesktop(),
    attach,
    start,
  };
}

function toSession(session: {
  access_token: string;
  expires_at?: number;
}): SyncSession {
  return {
    accessToken: session.access_token,
    // Seconds in the session, milliseconds here. A missing value counts as
    // expired, so the token is refreshed.
    expiresAt: (session.expires_at ?? 0) * 1000,
  };
}

function defaultDeps(): SyncStoreDeps {
  return {
    bridge: tauriBridge,
    async getSession() {
      if (!supabase) return null;
      const { data, error } = await supabase.auth.getSession();
      // An expired token is refreshed inside this call, which needs the network.
      if (error?.name === 'AuthRetryableFetchError') {
        throw new RefreshNetworkError();
      }
      return data.session ? toSession(data.session) : null;
    },
    async refreshSession() {
      if (!supabase) return null;
      const { data, error } = await supabase.auth.refreshSession();
      if (error) {
        if (error.name === 'AuthRetryableFetchError') {
          throw new RefreshNetworkError();
        }
        return null;
      }
      return data.session ? toSession(data.session) : null;
    },
    publishableKey: () => readSupabaseEnv()?.anonKey ?? null,
    now: () => Date.now(),
    runAccounting: runAccountingAfterUpdate,
  };
}

let store: SyncStore | null = null;

export function getSyncStore(): SyncStore {
  store ??= createSyncStore(defaultDeps());
  return store;
}

/** Test isolation: use `null` to go back to the real store. */
export function setSyncStoreForTests(next: SyncStore | null): void {
  store = next;
}

export function useSyncUpdate(): {
  state: SyncState;
  desktop: boolean;
  start: (mode?: SyncMode) => Promise<void>;
} {
  const current = getSyncStore();
  const state = useSyncExternalStore(
    current.subscribe,
    current.getState,
    current.getState,
  );
  useEffect(() => {
    void current.attach();
  }, [current]);
  return { state, desktop: current.isDesktop(), start: current.start };
}

/** Runs `onChange` when an update has stored new data, not on the first render. */
export function useOnSyncData(onChange: () => void): void {
  const current = getSyncStore();
  const version = useSyncExternalStore(
    current.subscribe,
    () => current.getState().dataVersion,
    () => current.getState().dataVersion,
  );
  const seen = useRef(version);
  const callback = useRef(onChange);
  useEffect(() => {
    callback.current = onChange;
  });
  useEffect(() => {
    if (seen.current === version) return;
    seen.current = version;
    callback.current();
  }, [version]);
}
