import { invoke, isTauri } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import {
  parseSyncEvent,
  parseSyncStatus,
  type SyncEvent,
  type SyncMode,
  type SyncStatus,
} from '@/sync/events';

/** Why the shell did not start the program. */
export type StartFailure = 'already_running' | 'bad_input' | 'cannot_start';

export class StartRefused extends Error {
  readonly reason: StartFailure;

  constructor(reason: StartFailure) {
    super(reason);
    this.name = 'StartRefused';
    this.reason = reason;
  }
}

/** The desktop shell, as the page sees it. Tests give their own. */
export type SyncBridge = {
  isDesktop(): boolean;
  start(
    mode: SyncMode,
    publishableKey: string,
    accessToken: string,
  ): Promise<void>;
  status(): Promise<SyncStatus>;
  /** Calls `handler` for each known event. Returns the way to stop. */
  listen(handler: (event: SyncEvent) => void): Promise<() => void>;
};

const EVENT_NAME = 'pos-sync-event';

function startFailure(error: unknown): StartFailure {
  if (error === 'already_running' || error === 'bad_input') return error;
  return 'cannot_start';
}

export const tauriBridge: SyncBridge = {
  isDesktop: () => isTauri(),
  async start(mode, publishableKey, accessToken) {
    try {
      // The only arguments: the mode name and the two credentials.
      await invoke('start_sync', { mode, publishableKey, accessToken });
    } catch (error) {
      throw new StartRefused(startFailure(error));
    }
  },
  async status() {
    const status = parseSyncStatus(await invoke('sync_status'));
    if (status === null) throw new StartRefused('cannot_start');
    return status;
  },
  async listen(handler) {
    return listen<unknown>(EVENT_NAME, (message) => {
      const event = parseSyncEvent(message.payload);
      if (event !== null) handler(event);
    });
  },
};
