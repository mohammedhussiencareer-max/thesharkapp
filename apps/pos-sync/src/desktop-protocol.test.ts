import { describe, expect, it } from 'vitest';
import {
  classifyDesktopError,
  ERROR_CODES,
  MAX_INPUT_BYTES,
  parseDesktopInput,
  progressEvent,
  resultEvent,
} from './desktop-protocol.ts';
import {
  fakeJwt,
  inputLine,
  OWNER_TOKEN,
  PUBLISHABLE_KEY,
} from './desktop-test-kit.ts';
import {
  PosSyncCombinedError,
  PosSyncError,
  SupabaseRpcError,
} from './safe-error.ts';

describe('parseDesktopInput', () => {
  it('reads the mode and the two credentials', () => {
    expect(parseDesktopInput(inputLine())).toEqual({
      mode: 'period',
      publishableKey: PUBLISHABLE_KEY,
      accessToken: OWNER_TOKEN,
    });
    expect(parseDesktopInput(inputLine({ mode: 'period-full' })).mode).toBe(
      'period-full',
    );
  });

  it('refuses an unknown field, a missing field and an unknown mode', () => {
    for (const line of [
      inputLine({ origin: 'https://evil.example' }),
      inputLine({ extra: 1 }),
      inputLine({}, ['mode']),
      inputLine({}, ['publishableKey']),
      inputLine({}, ['accessToken']),
      inputLine({ mode: 'recent' }),
      inputLine({ mode: 'full' }),
      inputLine({ mode: 1 }),
      inputLine({ publishableKey: 1 }),
      inputLine({ accessToken: null }),
      '[]',
      'null',
      '"period"',
      'not json',
      '',
    ]) {
      expect(() => parseDesktopInput(line)).toThrow(PosSyncError);
    }
  });

  it('refuses a service-role key and a secret key in either place', () => {
    for (const line of [
      inputLine({ publishableKey: fakeJwt('service_role') }),
      inputLine({ accessToken: fakeJwt('service_role') }),
      inputLine({ publishableKey: 'sb_secret_syntheticSecretKey0123456789' }),
      inputLine({ accessToken: 'sb_secret_syntheticSecretKey0123456789' }),
    ]) {
      expect(() => parseDesktopInput(line)).toThrow(PosSyncError);
    }
  });

  it('refuses a line that is too long', () => {
    const line = inputLine({ accessToken: 'a'.repeat(MAX_INPUT_BYTES) });
    expect(() => parseDesktopInput(line)).toThrow(PosSyncError);
  });
});

describe('classifyDesktopError', () => {
  const rpc = (status: number) => new SupabaseRpcError('http', status, null);

  it('gives one code for each kind of failure', () => {
    const cases: Array<[unknown, string]> = [
      [new PosSyncError('syncAlreadyRunning'), 'sync_running'],
      [new PosSyncError('syncLeaseLost'), 'run_lost'],
      [new PosSyncError('gcloudMissing'), 'gcloud_missing'],
      [new PosSyncError('googleTokenUnavailable'), 'gcloud_login'],
      [new PosSyncError('gcloudFailed'), 'gcloud_login'],
      [new PosSyncError('emptyToken'), 'gcloud_login'],
      [new PosSyncError('firestoreHttp', 403), 'pos_refused'],
      [new PosSyncError('firestoreHttp', 401), 'pos_refused'],
      [rpc(401), 'session_invalid'],
      [rpc(403), 'session_invalid'],
      [new SupabaseRpcError('network'), 'network'],
      [new PosSyncError('firestoreNetwork'), 'network'],
      [new PosSyncError('posRequestTimeout'), 'network'],
      [rpc(400), 'other'],
      [rpc(500), 'other'],
      [new SupabaseRpcError('response'), 'other'],
      [new PosSyncError('firestoreHttp', 500), 'other'],
      [new PosSyncError('firestoreReadRefused'), 'other'],
      [new PosSyncError('credentialRefused'), 'other'],
      [new Error('anything'), 'other'],
      ['text', 'other'],
      [undefined, 'other'],
    ];
    for (const [error, code] of cases) {
      expect(classifyDesktopError(error)).toBe(code);
    }
  });

  it('classifies a failed run by the failure of the run, not the failed finish', () => {
    const combined = new PosSyncCombinedError(
      new PosSyncError('firestoreHttp', 403),
      new SupabaseRpcError('network'),
    );
    expect(classifyDesktopError(combined)).toBe('pos_refused');
  });

  it('every code of the list is reachable', () => {
    const reached = new Set([
      classifyDesktopError(new PosSyncError('syncAlreadyRunning')),
      classifyDesktopError(new PosSyncError('syncLeaseLost')),
      classifyDesktopError(new PosSyncError('gcloudMissing')),
      classifyDesktopError(new PosSyncError('googleTokenUnavailable')),
      classifyDesktopError(new PosSyncError('firestoreHttp', 403)),
      classifyDesktopError(rpc(401)),
      classifyDesktopError(new SupabaseRpcError('network')),
      classifyDesktopError(new Error('x')),
    ]);
    expect([...reached].sort()).toEqual([...ERROR_CODES].sort());
  });
});

describe('events', () => {
  it('a progress event holds a step and numbers only', () => {
    const event = progressEvent({
      step: 'sending',
      pagesDone: 1,
      pagesTotal: 4,
      shiftsSent: 2,
      ordersSent: 30,
      round: 0,
    });
    expect(Object.keys(event).sort()).toEqual([
      'ordersSent',
      'pagesDone',
      'pagesTotal',
      'round',
      'shiftsSent',
      'step',
      'type',
    ]);
  });

  it('a result event picks counts one by one and drops anything else', () => {
    const event = resultEvent({
      runId: 99,
      mode: 'period',
      complete: false,
      from: '2026-11-01T00:00:00.000Z',
      counts: {
        read: 8,
        inserted: 7,
        updated: 1,
        unchanged: 0,
        stale: 0,
        missing: 0,
        shifts_upserted: 2,
        shifts_skipped: 0,
        transactions: 3,
      },
      pages: 2,
      shiftsSent: 2,
      confirmedMissing: 0,
      missingShifts: 0,
    });
    expect(event).toEqual({
      type: 'result',
      mode: 'period',
      complete: false,
      pages: 2,
      shiftsSent: 2,
      confirmedMissing: 0,
      missingShifts: 0,
      counts: {
        read: 8,
        inserted: 7,
        updated: 1,
        unchanged: 0,
        stale: 0,
        missing: 0,
        shiftsUpserted: 2,
        shiftsSkipped: 0,
        transactions: 3,
      },
    });
    expect(JSON.stringify(event)).not.toContain('99');
    expect(JSON.stringify(event)).not.toContain('2026');
  });
});
