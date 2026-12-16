import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  discardPendingSave,
  guardSave,
  isSaveInFlight,
  readSaveGuard,
  resetSaveGuard,
  saveBlockedMessage,
  SaveGuardError,
  saveGuardKey,
  saveInProgressMessage,
  saveStorageMessage,
  subscribeSaveGuard,
} from '@/lib/save-guard';
import { isDefiniteRefusal, isPayloadRefusal } from '@/lib/write-outcome';

const ok = () => Promise.resolve({ data: 'id', error: null });
const refused =
  (code: string, message = 'x') =>
  () =>
    Promise.resolve({ data: null, error: { code, message } });
const lost = () => Promise.reject(new TypeError('Failed to fetch'));
const args = { p_purchase: { request_id: 'a', amount: '150.00' } };

const send = (
  call: () => PromiseLike<{ data: unknown; error: unknown }>,
  requestId = 'a',
  payload: object = args,
) => guardSave('record_purchase', requestId, payload, call);

async function failure(run: Promise<unknown>): Promise<unknown> {
  try {
    await run;
  } catch (error) {
    return error;
  }
  throw new Error('expected a failure');
}

/** What a restart keeps: the storage, and none of the module state. */
function restart(): void {
  const raw = window.localStorage.getItem(saveGuardKey);
  resetSaveGuard();
  if (raw !== null) window.localStorage.setItem(saveGuardKey, raw);
}

afterEach(() => {
  vi.restoreAllMocks();
});

describe('save guard', () => {
  it('stores the save before sending it and clears it on success', async () => {
    let during: unknown = null;
    await send(() => {
      during = readSaveGuard();
      return ok();
    });
    expect(during).toMatchObject({
      kind: 'pending',
      save: { operation: 'record_purchase', requestId: 'a', args },
    });
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it.each([
    ['a lost connection', lost],
    ['a gateway error', refused('')],
    ['a connection dropped after commit', refused('PGRST001')],
    ['a server timeout', refused('57014')],
    ['a request id race', refused('23505')],
  ])('keeps the save after %s', async (_name, call) => {
    await send(call).catch(() => undefined);
    expect(readSaveGuard()).toMatchObject({
      kind: 'pending',
      save: { requestId: 'a' },
    });
  });

  it.each(['22023', '23514', 'P0001', '42501', '40001', '40P01', '55000'])(
    'clears a first send refused with %s',
    async (code) => {
      await send(refused(code));
      expect(readSaveGuard()).toEqual({ kind: 'empty' });
    },
  );

  it('keeps a resend when the refusal does not prove the first send absent', async () => {
    for (const code of ['42501', '40001', '40P01', '55000']) {
      resetSaveGuard();
      await send(lost).catch(() => undefined);
      await send(refused(code));
      expect(readSaveGuard().kind).toBe('pending');
    }
  });

  it.each([
    ['P0001', 'x'],
    ['22023', 'x'],
    ['40001', 'conversion changed'],
    ['40001', 'configuration changed'],
    ['40001', 'the order changed since it was loaded'],
    ['40001', 'the waste document was already corrected'],
  ])('clears a resend refused with %s %s', async (code, message) => {
    await send(lost).catch(() => undefined);
    await send(refused(code, message));
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('keeps the save when storage was emptied between two sends of one id', async () => {
    await send(lost).catch(() => undefined);
    window.localStorage.removeItem(saveGuardKey);
    await send(refused('40001'));
    expect(readSaveGuard().kind).toBe('pending');
  });

  it('treats the next send as the first one after a proved refusal', async () => {
    await send(refused('22023'));
    await send(refused('42501'));
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('still remembers a lost first send after a later payload refusal', async () => {
    await send(lost).catch(() => undefined);
    await send(refused('22023'));
    await send(refused('42501'));
    expect(readSaveGuard().kind).toBe('pending');
  });

  it('keeps an unproved id unknown when its record is gone and cannot be stored again', async () => {
    await send(lost).catch(() => undefined);
    window.localStorage.removeItem(saveGuardKey);
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new DOMException('full', 'QuotaExceededError');
    });
    const error = await failure(send(ok));
    expect((error as Error).message).toBe(saveStorageMessage);
    expect(isDefiniteRefusal(error)).toBe(false);
  });

  it('survives a restart and resends the same id and payload', async () => {
    await send(lost).catch(() => undefined);
    restart();
    const state = readSaveGuard();
    if (state.kind !== 'pending') throw new Error('lost the save');
    const call = vi.fn(ok);
    await guardSave(
      state.save.operation,
      state.save.requestId,
      state.save.args,
      call,
    );
    expect(call).toHaveBeenCalledTimes(1);
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('refuses a different save while one is unproved, without sending it', async () => {
    await send(lost).catch(() => undefined);
    const call = vi.fn(ok);
    const error = await failure(send(call, 'b'));
    expect(error).toBeInstanceOf(SaveGuardError);
    expect((error as Error).message).toBe(saveBlockedMessage);
    expect(call).not.toHaveBeenCalled();
    expect(isPayloadRefusal(error)).toBe(true);
    expect(readSaveGuard()).toMatchObject({ save: { requestId: 'a' } });
  });

  it('refuses an edited payload under the unproved id and keeps it unknown', async () => {
    await send(lost).catch(() => undefined);
    const call = vi.fn(ok);
    const error = await failure(
      send(call, 'a', { p_purchase: { request_id: 'a', amount: '15.00' } }),
    );
    expect(call).not.toHaveBeenCalled();
    expect(isDefiniteRefusal(error)).toBe(false);
    expect(readSaveGuard()).toMatchObject({ save: { args } });
  });

  it('refuses a second press while the first is still running', async () => {
    let finish: (value: { data: string; error: null }) => void = () => {};
    const first = send(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    );
    expect(isSaveInFlight()).toBe(true);
    const call = vi.fn(ok);
    await expect(send(call)).rejects.toThrow(saveInProgressMessage);
    await expect(send(call, 'b')).rejects.toThrow(saveInProgressMessage);
    expect(call).not.toHaveBeenCalled();
    expect(discardPendingSave()).toBe(false);
    finish({ data: 'id', error: null });
    await first;
    expect(isSaveInFlight()).toBe(false);
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('keeps a lost save unknown when another save is running', async () => {
    await send(lost).catch(() => undefined);
    window.localStorage.removeItem(saveGuardKey);
    let finish: (value: { data: string; error: null }) => void = () => {};
    const other = send(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
      'b',
    );
    expect(isDefiniteRefusal(await failure(send(ok, 'a')))).toBe(false);
    finish({ data: 'id', error: null });
    await other;
  });

  it('does not send when the save cannot be stored', async () => {
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new DOMException('full', 'QuotaExceededError');
    });
    const call = vi.fn(ok);
    await expect(send(call)).rejects.toThrow(saveStorageMessage);
    expect(call).not.toHaveBeenCalled();
  });

  it('does not send when the stored save does not read back', async () => {
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {});
    const call = vi.fn(ok);
    await expect(send(call)).rejects.toThrow(saveStorageMessage);
    expect(call).not.toHaveBeenCalled();
  });

  it('does not send when storage cannot be read', async () => {
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
      throw new DOMException('denied', 'SecurityError');
    });
    const call = vi.fn(ok);
    await expect(send(call)).rejects.toThrow(saveStorageMessage);
    expect(call).not.toHaveBeenCalled();
  });

  it.each(['{', '[]', '{"operation":"drop","requestId":"a","args":{}}'])(
    'treats %s as a damaged save that blocks until it is discarded',
    async (raw) => {
      window.localStorage.setItem(saveGuardKey, raw);
      expect(readSaveGuard()).toEqual({ kind: 'damaged' });
      const call = vi.fn(ok);
      await expect(send(call)).rejects.toThrow(saveBlockedMessage);
      expect(call).not.toHaveBeenCalled();
      expect(discardPendingSave()).toBe(true);
      await send(call);
      expect(call).toHaveBeenCalledTimes(1);
    },
  );

  it('keeps the save when the cleanup after success fails, and a resend clears it', async () => {
    const remove = vi
      .spyOn(Storage.prototype, 'removeItem')
      .mockImplementation(() => {
        throw new DOMException('denied', 'SecurityError');
      });
    await send(ok);
    expect(readSaveGuard().kind).toBe('pending');
    remove.mockRestore();
    await send(ok);
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('tells listeners when the state changes here or in another window', async () => {
    const listener = vi.fn();
    const stop = subscribeSaveGuard(listener);
    await send(ok);
    expect(listener).toHaveBeenCalledTimes(2);
    window.dispatchEvent(new StorageEvent('storage', { key: saveGuardKey }));
    window.dispatchEvent(new StorageEvent('storage', { key: 'other' }));
    expect(listener).toHaveBeenCalledTimes(3);
    stop();
    window.dispatchEvent(new StorageEvent('storage', { key: saveGuardKey }));
    expect(listener).toHaveBeenCalledTimes(3);
  });
});
