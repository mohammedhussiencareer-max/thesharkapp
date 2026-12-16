import { beforeEach, describe, expect, it, vi } from 'vitest';
import { invoke, isTauri } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { StartRefused, tauriBridge } from '@/sync/bridge';

vi.mock('@tauri-apps/api/core', () => ({
  invoke: vi.fn(),
  isTauri: vi.fn(),
}));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn() }));

describe('tauriBridge', () => {
  beforeEach(() => {
    vi.mocked(invoke).mockReset();
    vi.mocked(isTauri).mockReset();
    vi.mocked(listen).mockReset();
  });

  it('knows the desktop program from the browser', () => {
    vi.mocked(isTauri).mockReturnValue(true);
    expect(tauriBridge.isDesktop()).toBe(true);
    vi.mocked(isTauri).mockReturnValue(false);
    expect(tauriBridge.isDesktop()).toBe(false);
  });

  it('calls the command with the mode and the two credentials only', async () => {
    vi.mocked(invoke).mockResolvedValue(undefined);
    await tauriBridge.start('period-full', 'key-value', 'token-value');
    expect(invoke).toHaveBeenCalledWith('start_sync', {
      mode: 'period-full',
      publishableKey: 'key-value',
      accessToken: 'token-value',
    });
  });

  it('maps what the shell says to a reason', async () => {
    for (const [answer, reason] of [
      ['already_running', 'already_running'],
      ['bad_input', 'bad_input'],
      ['cannot_start', 'cannot_start'],
      ['something else', 'cannot_start'],
      [new Error('x'), 'cannot_start'],
    ] as const) {
      vi.mocked(invoke).mockRejectedValueOnce(answer);
      await expect(tauriBridge.start('period', 'k', 't')).rejects.toMatchObject(
        {
          reason,
        },
      );
    }
    expect(new StartRefused('bad_input')).toBeInstanceOf(Error);
  });

  it('reads the status strictly', async () => {
    vi.mocked(invoke).mockResolvedValueOnce({ running: true, last: null });
    await expect(tauriBridge.status()).resolves.toEqual({
      running: true,
      last: null,
    });
    vi.mocked(invoke).mockResolvedValueOnce({ running: 'yes' });
    await expect(tauriBridge.status()).rejects.toBeInstanceOf(StartRefused);
  });

  it('passes known events on and drops the rest', async () => {
    let deliver: (message: { payload: unknown }) => void = () => undefined;
    vi.mocked(listen).mockImplementation((name, handler) => {
      expect(name).toBe('pos-sync-event');
      deliver = handler as typeof deliver;
      return Promise.resolve(() => undefined);
    });
    const seen: unknown[] = [];
    await tauriBridge.listen((event) => seen.push(event));
    deliver({ payload: { type: 'error', code: 'network' } });
    deliver({ payload: { type: 'error', code: 'raw error text' } });
    deliver({ payload: 'not an event' });
    deliver({ payload: { type: 'log', text: 'token' } });
    expect(seen).toEqual([{ type: 'error', code: 'network' }]);
  });
});
