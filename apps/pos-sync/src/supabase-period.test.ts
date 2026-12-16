import { describe, expect, it } from 'vitest';
import { localServiceRoleKey } from './local-supabase.ts';
import {
  PosSyncError,
  safeErrorMessage,
  SupabaseRpcError,
  SyncDiagnostic,
} from './safe-error.ts';
import {
  createSupabaseDb,
  PERIOD_CALL_TIMEOUT_MS,
  PERIOD_PAGE_TIMEOUT_MS,
  UNKNOWN_ORDERS_CHUNK,
} from './supabase-write.ts';
import type { IngestCounts } from './types.ts';

const MARKER = 'SyntheticMarker7f3a';
const URL_BASE = 'http://127.0.0.1:55421';

const counts: IngestCounts = {
  inserted: 1,
  updated: 0,
  unchanged: 2,
  stale: 0,
  missing: 0,
  shifts_upserted: 1,
  shifts_skipped: 0,
  transactions: 3,
};

const startReply = {
  run_id: 12,
  status: 'running',
  from: '2026-10-12T00:00:00.123456+00:00',
  scan_end: '2026-12-18T09:00:00+00:00',
  full: false,
  lease_until: '2026-12-16T09:01:00.5+00:00',
  open_shift_ids: ['shift-b', 'shift-a'],
};

type Seen = { path: string; init: RequestInit; body: Record<string, unknown> };

function client(
  reply: (path: string, body: Record<string, unknown>) => Response,
): { db: ReturnType<typeof createSupabaseDb>; seen: Seen[] } {
  const seen: Seen[] = [];
  const db = createSupabaseDb(
    URL_BASE,
    localServiceRoleKey,
    async (url, init) => {
      const path = new URL(url).pathname.replace('/rest/v1/rpc/', '');
      const body = JSON.parse(
        typeof init.body === 'string' ? init.body : '{}',
      ) as Record<string, unknown>;
      seen.push({ path, init, body });
      return reply(path, body);
    },
  );
  return { db, seen };
}

function json(value: unknown, status = 200): Response {
  return new Response(JSON.stringify(value), { status });
}

describe('period calls of createSupabaseDb', () => {
  it('sends the seven calls with their arguments and a time limit', async () => {
    const { db, seen } = client((path, body) => {
      switch (path) {
        case 'start_pos_sync_period':
          return json(startReply);
        case 'heartbeat_pos_sync_run':
          return json({
            run_id: 12,
            status: 'running',
            lease_until: '2026-12-16T09:02:00+00:00',
          });
        case 'ingest_pos_sync_page':
          return json({ ...counts, lease_until: '2026-12-16T09:02:00+00:00' });
        case 'pos_sync_unknown_orders':
          return json(['o-2']);
        case 'pos_sync_disappeared_orders':
          return json(['o-9', 'o-8']);
        case 'apply_pos_sync_scope':
          return json(counts);
        case 'finish_pos_sync_period':
          return json({ run_id: 12, status: body.p_status, complete: true });
        default:
          throw new Error(`unexpected ${path}`);
      }
    });
    const start = await db.startPeriod(
      '1d0e9f0c-3e1d-4d8e-9c0e-2f4a1b7c9d11',
      false,
    );
    expect(start).toEqual({
      runId: 12,
      status: 'running',
      from: startReply.from,
      scanEnd: startReply.scan_end,
      full: false,
      leaseUntil: startReply.lease_until,
      openShiftIds: ['shift-b', 'shift-a'],
    });
    await expect(db.heartbeat(12)).resolves.toEqual({
      leaseUntil: '2026-12-16T09:02:00+00:00',
    });
    await expect(db.ingestPage(12, [], [])).resolves.toEqual({
      counts,
      leaseUntil: '2026-12-16T09:02:00+00:00',
    });
    await expect(db.unknownOrders(12, ['o-1', 'o-2'])).resolves.toEqual([
      'o-2',
    ]);
    await expect(db.disappearedOrders(12)).resolves.toEqual(['o-8', 'o-9']);
    await expect(db.applyScope(12, ['o-8'], ['s-1'])).resolves.toEqual(counts);
    await expect(db.finishPeriod(12, 'ok', { read: 3 }, null)).resolves.toEqual(
      {
        runId: 12,
        status: 'ok',
        complete: true,
      },
    );

    expect(seen.map((s) => [s.path, s.body])).toEqual([
      [
        'start_pos_sync_period',
        {
          p_client_start_id: '1d0e9f0c-3e1d-4d8e-9c0e-2f4a1b7c9d11',
          p_full: false,
        },
      ],
      ['heartbeat_pos_sync_run', { p_run_id: 12 }],
      ['ingest_pos_sync_page', { p_run_id: 12, p_shifts: [], p_orders: [] }],
      ['pos_sync_unknown_orders', { p_run_id: 12, p_ids: ['o-1', 'o-2'] }],
      ['pos_sync_disappeared_orders', { p_run_id: 12 }],
      [
        'apply_pos_sync_scope',
        {
          p_run_id: 12,
          p_confirmed_missing: ['o-8'],
          p_missing_shifts: ['s-1'],
        },
      ],
      [
        'finish_pos_sync_period',
        {
          p_run_id: 12,
          p_status: 'ok',
          p_counts: { read: 3 },
          p_error: null,
        },
      ],
    ]);
    for (const call of seen) {
      expect(call.init.signal).toBeInstanceOf(AbortSignal);
      expect(call.init.redirect).toBe('error');
      expect(
        (call.init.headers as Record<string, string>)['Content-Profile'],
      ).toBe('app');
    }
    expect(PERIOD_CALL_TIMEOUT_MS).toBeLessThan(PERIOD_PAGE_TIMEOUT_MS);
  });

  it('sends the safe text of a failed run, never the error itself', async () => {
    const { db, seen } = client(() =>
      json({ run_id: 12, status: 'failed', complete: false }),
    );
    await db.finishPeriod(
      12,
      'failed',
      {},
      SyncDiagnostic.fromError(
        Object.assign(new SupabaseRpcError('http', 400, '23505'), {
          message: MARKER,
        }),
      ),
    );
    expect(seen[0]?.body.p_error).toBe('Supabase RPC failed: HTTP 400 23505');
    expect(JSON.stringify(seen)).not.toContain(MARKER);
  });

  it.each([
    ['not an object', 'x'],
    ['an array', []],
    ['no run id', { ...startReply, run_id: undefined }],
    ['a run id of zero', { ...startReply, run_id: 0 }],
    ['a run id as text', { ...startReply, run_id: '12' }],
    ['an unknown status', { ...startReply, status: 'done' }],
    ['no status', { ...startReply, status: undefined }],
    ['a from that is not a time', { ...startReply, from: 'yesterday' }],
    [
      'a from without an offset',
      { ...startReply, from: '2026-10-12T00:00:00' },
    ],
    ['no scan end', { ...startReply, scan_end: null }],
    ['full as text', { ...startReply, full: 'false' }],
    ['no lease', { ...startReply, lease_until: undefined }],
    ['shift ids that are not a list', { ...startReply, open_shift_ids: 'a' }],
    ['a shift id that is not text', { ...startReply, open_shift_ids: [1] }],
    ['an unsafe shift id', { ...startReply, open_shift_ids: ['a/b'] }],
    ['an empty shift id', { ...startReply, open_shift_ids: [''] }],
    ['a repeated shift id', { ...startReply, open_shift_ids: ['a', 'a'] }],
  ])('refuses a start reply with %s', async (_name, reply) => {
    const { db } = client(() => json(reply));
    const error = await db.startPeriod('id', false).catch((e: unknown) => e);
    expect(SupabaseRpcError.is(error)).toBe(true);
    expect(safeErrorMessage(error)).toBe(
      'Supabase RPC failed: unexpected response',
    );
  });

  it.each([
    [
      'heartbeat of another run',
      (db: ReturnType<typeof createSupabaseDb>) => db.heartbeat(12),
      { run_id: 13, status: 'running', lease_until: '2026-12-16T09:02:00Z' },
    ],
    [
      'heartbeat of a run that is not running',
      (db: ReturnType<typeof createSupabaseDb>) => db.heartbeat(12),
      { run_id: 12, status: 'failed', lease_until: '2026-12-16T09:02:00Z' },
    ],
    [
      'heartbeat without a lease',
      (db: ReturnType<typeof createSupabaseDb>) => db.heartbeat(12),
      { run_id: 12, status: 'running' },
    ],
    [
      'page without a lease',
      (db: ReturnType<typeof createSupabaseDb>) => db.ingestPage(12, [], []),
      counts,
    ],
    [
      'page with a negative count',
      (db: ReturnType<typeof createSupabaseDb>) => db.ingestPage(12, [], []),
      { ...counts, inserted: -1, lease_until: '2026-12-16T09:02:00Z' },
    ],
    [
      'page with a count as text',
      (db: ReturnType<typeof createSupabaseDb>) => db.ingestPage(12, [], []),
      { ...counts, updated: '0', lease_until: '2026-12-16T09:02:00Z' },
    ],
    [
      'unknown orders that are not a list',
      (db: ReturnType<typeof createSupabaseDb>) =>
        db.unknownOrders(12, ['o-1']),
      { o: 1 },
    ],
    [
      'unknown orders that were not asked for',
      (db: ReturnType<typeof createSupabaseDb>) =>
        db.unknownOrders(12, ['o-1']),
      ['o-7'],
    ],
    [
      'an id with a slash',
      (db: ReturnType<typeof createSupabaseDb>) => db.disappearedOrders(12),
      ['o/1'],
    ],
    [
      'a repeated id',
      (db: ReturnType<typeof createSupabaseDb>) => db.disappearedOrders(12),
      ['o-1', 'o-1'],
    ],
    [
      'scope counts that are missing',
      (db: ReturnType<typeof createSupabaseDb>) => db.applyScope(12, [], []),
      { inserted: 1 },
    ],
    [
      'finish without complete',
      (db: ReturnType<typeof createSupabaseDb>) =>
        db.finishPeriod(12, 'ok', {}, null),
      { run_id: 12, status: 'ok' },
    ],
    [
      'finish with another status',
      (db: ReturnType<typeof createSupabaseDb>) =>
        db.finishPeriod(12, 'ok', {}, null),
      { run_id: 12, status: 'failed', complete: false },
    ],
    [
      'finish of another run',
      (db: ReturnType<typeof createSupabaseDb>) =>
        db.finishPeriod(12, 'ok', {}, null),
      { run_id: 3, status: 'ok', complete: true },
    ],
    [
      'finish with complete as text',
      (db: ReturnType<typeof createSupabaseDb>) =>
        db.finishPeriod(12, 'ok', {}, null),
      { run_id: 12, status: 'ok', complete: 'true' },
    ],
  ])('refuses a reply of %s', async (_name, call, reply) => {
    const { db } = client(() => json(reply));
    const error = await call(db).catch((e: unknown) => e);
    expect(SupabaseRpcError.is(error)).toBe(true);
    expect(safeErrorMessage(error)).toBe(
      'Supabase RPC failed: unexpected response',
    );
    expect(SupabaseRpcError.isUnknownOutcome(error)).toBe(true);
  });

  it('refuses a reply that is not JSON or is empty', async () => {
    for (const body of ['<html>', '']) {
      const { db } = client(() => new Response(body, { status: 200 }));
      const error = await db.disappearedOrders(1).catch((e: unknown) => e);
      expect(safeErrorMessage(error)).toBe(
        'Supabase RPC failed: unexpected response',
      );
    }
  });

  it('keeps the clear error when another sync is running', async () => {
    const { db } = client(() =>
      json({ code: '55P03', message: 'another POS sync is running' }, 400),
    );
    const error = await db.startPeriod('id', false).catch((e: unknown) => e);
    expect(PosSyncError.hasCode(error, 'syncAlreadyRunning')).toBe(true);
    expect(SupabaseRpcError.isUnknownOutcome(error)).toBe(false);
    // Any other 55P03 text is only a SQLSTATE.
    const other = client(() => json({ code: '55P03', message: MARKER }, 400));
    const failure = await other.db
      .startPeriod('id', false)
      .catch((e: unknown) => e);
    expect(safeErrorMessage(failure)).toBe(
      'Supabase RPC failed: HTTP 400 55P03',
    );
  });

  it('says that the run is no longer running, for every call of a run', async () => {
    const refusal = json(
      { code: '22023', message: 'pos_sync_run is not running' },
      400,
    );
    const { db } = client(() => refusal.clone());
    const calls = [
      () => db.heartbeat(1),
      () => db.ingestPage(1, [], []),
      () => db.unknownOrders(1, ['o']),
      () => db.disappearedOrders(1),
      () => db.applyScope(1, [], []),
      () => db.finishPeriod(1, 'ok', {}, null),
    ];
    for (const call of calls) {
      const error = await call().catch((e: unknown) => e);
      expect(PosSyncError.hasCode(error, 'syncLeaseLost')).toBe(true);
      expect(safeErrorMessage(error)).toBe('POS sync run is no longer running');
      expect(SupabaseRpcError.isUnknownOutcome(error)).toBe(false);
    }
  });

  it('keeps only the SQLSTATE of any other refusal', async () => {
    for (const [status, code] of [
      [400, '22023'],
      [400, '55000'],
      [401, '42501'],
      [500, 'XX000'],
    ] as const) {
      const { db } = client(() =>
        json({ code, message: MARKER, details: MARKER, hint: MARKER }, status),
      );
      const error = await db.applyScope(1, [], []).catch((e: unknown) => e);
      expect(safeErrorMessage(error)).toBe(
        `Supabase RPC failed: HTTP ${status} ${code}`,
      );
      expect(JSON.stringify([error, safeErrorMessage(error)])).not.toContain(
        MARKER,
      );
      expect(SupabaseRpcError.isUnknownOutcome(error)).toBe(status >= 500);
    }
    // A text that merely looks alike is not the run-not-running refusal.
    const { db } = client(() =>
      json({ code: '22023', message: 'pos_sync_run is not running now' }, 400),
    );
    const error = await db.heartbeat(1).catch((e: unknown) => e);
    expect(PosSyncError.is(error)).toBe(false);
    expect(safeErrorMessage(error)).toBe('Supabase RPC failed: HTTP 400 22023');
  });

  it('treats a lost connection and a timeout as an unknown outcome', async () => {
    const down = createSupabaseDb(URL_BASE, localServiceRoleKey, async () => {
      throw new TypeError(`fetch failed ${MARKER}`);
    });
    const error = await down.heartbeat(1).catch((e: unknown) => e);
    expect(safeErrorMessage(error)).toBe('Supabase RPC failed: network');
    expect(SupabaseRpcError.isUnknownOutcome(error)).toBe(true);
    expect(JSON.stringify(error)).not.toContain(MARKER);
  });

  it('asks about unknown orders in chunks and checks every chunk', async () => {
    const asked: number[] = [];
    const { db } = client((_path, body) => {
      const ids = body.p_ids as string[];
      asked.push(ids.length);
      return json(ids.filter((id) => id.endsWith('7')));
    });
    const ids = Array.from(
      { length: UNKNOWN_ORDERS_CHUNK + 5 },
      (_, i) => `o-${i}`,
    );
    const unknown = await db.unknownOrders(1, [...ids, ...ids]);
    expect(asked).toEqual([UNKNOWN_ORDERS_CHUNK, 5]);
    expect(unknown).toEqual(ids.filter((id) => id.endsWith('7')).sort());
  });

  it('refuses a hosted URL before any call', () => {
    expect(() =>
      createSupabaseDb('https://abc.supabase.co', localServiceRoleKey),
    ).toThrow(/Refusing non-local Supabase URL/);
  });
});
