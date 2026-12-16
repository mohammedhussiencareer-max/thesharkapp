import { describe, expect, it } from 'vitest';
import { main, type CliDeps } from './cli.ts';
import {
  addOrder,
  addShift,
  createFakePos,
  DAY_MS,
  emptyWorld,
  FakeServer,
  HOUR_MS,
  T0,
} from './period-test-kit.ts';
import { runPeriodSync, type PeriodResult } from './run-period.ts';
import { PosSyncError, SyncDiagnostic } from './safe-error.ts';
import { runPosSync, type SyncResult } from './sync.ts';
import { SupabaseRpcError } from './supabase-write.ts';

const result: SyncResult = {
  mode: 'recent',
  shiftIds: ['shift-test-1'],
  counts: {
    read: 2,
    inserted: 1,
    updated: 0,
    unchanged: 1,
    stale: 0,
    missing: 0,
    shifts_upserted: 1,
    shifts_skipped: 0,
    transactions: 0,
  },
};

const unusedPeriod: CliDeps['runPeriod'] = async () => {
  throw new Error('a period run was not expected');
};

describe('main', () => {
  it('parses arguments before requesting a token', async () => {
    let loaded = 0;
    const errors: string[] = [];
    const code = await main({
      argv: ['--mode', 'ya29.SECRET'],
      env: {},
      runPeriod: unusedPeriod,
      loadToken: async () => {
        loaded += 1;
        return 'ya29.SECRET';
      },
      runSync: async () => result,
      log: () => undefined,
      error: (line) => errors.push(line),
    });
    expect(code).toBe(1);
    expect(loaded).toBe(0);
    expect(errors).toEqual(['pos sync failed: Unknown mode']);
  });

  it('logs shift counts without shift ids or the token', async () => {
    const logs: string[] = [];
    const code = await main({
      argv: ['--mode', 'recent'],
      env: { POS_SUPABASE_URL: 'http://127.0.0.1:55421' },
      runPeriod: unusedPeriod,
      loadToken: async () => 'ya29.SECRET',
      runSync: async (input) => {
        expect(input.token).toBe('ya29.SECRET');
        expect(input.supabaseUrl).toBe('http://127.0.0.1:55421');
        return result;
      },
      log: (line) => logs.push(line),
      error: () => {
        throw new Error('should not log an error');
      },
    });
    expect(code).toBe(0);
    expect(logs).toEqual([
      'pos sync ok mode=recent shifts_read=1 read=2 inserted=1 updated=0 unchanged=1 stale=0 missing=0 shifts=1',
    ]);
    expect(logs.join('\n')).not.toContain('ya29');
  });

  it.each([
    ['when the failed run is saved', false, ''],
    [
      'when saving the failed run also fails',
      true,
      '; Supabase RPC failed: HTTP 503 08006',
    ],
  ] as const)(
    'keeps RPC diagnostics on stderr %s',
    async (_case, failFinish, suffix) => {
      const errors: string[] = [];
      const finished: Array<[string, string | null]> = [];
      const marker = 'SyntheticMarker7f3a';
      const code = await main({
        argv: ['--mode', 'recent'],
        env: { POS_SUPABASE_SERVICE_ROLE_KEY: 'local-test-key' },
        runPeriod: unusedPeriod,
        loadToken: async () => 'test-token',
        runSync: ({ mode, supabaseUrl, serviceRoleKey }) =>
          runPosSync({
            mode,
            supabaseUrl,
            serviceRoleKey,
            reader: {
              async read() {
                return {
                  shifts: [],
                  orders: [],
                  scope: { shift_ids: [] },
                  missingShiftIds: [],
                };
              },
            },
            db: {
              async startRun() {
                return 9;
              },
              async ingest() {
                throw Object.assign(
                  new SupabaseRpcError('http', 400, '23505'),
                  { message: marker },
                );
              },
              async finishRun(_runId, status, _counts, error) {
                finished.push([
                  status,
                  error === null ? null : SyncDiagnostic.render(error),
                ]);
                if (failFinish)
                  throw Object.assign(
                    new SupabaseRpcError('http', 503, '08006'),
                    { message: marker },
                  );
              },
            },
          }),
        log: () => undefined,
        error: (line) => errors.push(line),
      });
      expect(code).toBe(1);
      expect(finished).toEqual([
        ['failed', 'Supabase RPC failed: HTTP 400 23505'],
      ]);
      expect(errors.join('\n')).not.toContain(marker);
      expect(errors).toEqual([
        `pos sync failed: Supabase RPC failed: HTTP 400 23505${suffix}`,
      ]);
    },
  );

  it.each([
    ['when the failed run is saved', false, ''],
    [
      'when saving the failed run also fails',
      true,
      '; Supabase RPC failed: HTTP 503 08006',
    ],
  ] as const)(
    'parses HTTP RPC SQLSTATE through the real adapter into p_error and stderr %s',
    async (_case, failFinish, suffix) => {
      const errors: string[] = [];
      const finishBodies: Array<Record<string, unknown>> = [];
      const marker = 'SyntheticMarker7f3a';
      const code = await main({
        argv: ['--mode', 'recent'],
        env: { POS_SUPABASE_SERVICE_ROLE_KEY: 'local-test-key' },
        runPeriod: unusedPeriod,
        loadToken: async () => 'test-token',
        runSync: ({ mode, supabaseUrl, serviceRoleKey }) =>
          runPosSync({
            mode,
            supabaseUrl,
            serviceRoleKey,
            reader: {
              async read() {
                return {
                  shifts: [],
                  orders: [],
                  scope: { shift_ids: [] },
                  missingShiftIds: [],
                };
              },
            },
            fetchImpl: async (url, init) => {
              const path = new URL(url).pathname;
              if (path.endsWith('/start_pos_sync_run')) {
                return new Response('9', { status: 200 });
              }
              if (path.endsWith('/ingest_pos_batch')) {
                return new Response(
                  JSON.stringify({
                    code: '23505',
                    message: `duplicate key ${marker}`,
                    details: marker,
                    hint: marker,
                  }),
                  { status: 400 },
                );
              }
              if (path.endsWith('/finish_pos_sync_run')) {
                if (typeof init.body !== 'string') {
                  throw new Error('request body is not a string');
                }
                finishBodies.push(
                  JSON.parse(init.body) as Record<string, unknown>,
                );
                if (failFinish) {
                  return new Response(
                    JSON.stringify({
                      code: '08006',
                      message: `connection failure ${marker}`,
                      details: marker,
                    }),
                    { status: 503 },
                  );
                }
                return new Response(null, { status: 204 });
              }
              throw new Error(`unexpected RPC path: ${path}`);
            },
          }),
        log: () => undefined,
        error: (line) => errors.push(line),
      });
      expect(code).toBe(1);
      expect(finishBodies).toHaveLength(1);
      expect(finishBodies[0]?.p_status).toBe('failed');
      expect(finishBodies[0]?.p_error).toBe(
        'Supabase RPC failed: HTTP 400 23505',
      );
      expect(JSON.stringify(finishBodies)).not.toContain(marker);
      expect(errors.join('\n')).not.toContain(marker);
      expect(errors).toEqual([
        `pos sync failed: Supabase RPC failed: HTTP 400 23505${suffix}`,
      ]);
    },
  );

  it('returns exit code 1 when a dependency throws a forged RPC error with a throwing getter', async () => {
    const marker = 'SyntheticMarker7f3a';
    const forged = Object.create(SupabaseRpcError.prototype) as Error;
    Object.defineProperty(forged, 'kind', {
      get() {
        throw new Error(`hostile getter ${marker}`);
      },
      configurable: true,
    });
    const errors: string[] = [];
    const code = await main({
      argv: ['--mode', 'recent'],
      env: {},
      runPeriod: unusedPeriod,
      loadToken: async () => 'test-token',
      runSync: async () => {
        throw forged;
      },
      log: () => undefined,
      error: (line) => errors.push(line),
    });
    expect(code).toBe(1);
    expect(errors).toEqual(['pos sync failed: sync failed']);
    expect(errors.join('\n')).not.toContain(marker);
  });

  it('drops arbitrary dependency errors from stderr', async () => {
    const marker = 'SyntheticMarker7f3a';
    const errors: string[] = [];
    const code = await main({
      argv: [],
      env: {},
      runPeriod: unusedPeriod,
      loadToken: async () => {
        throw new Error(`unexpected ${marker}`);
      },
      runSync: async () => result,
      log: () => undefined,
      error: (line) => errors.push(line),
    });
    expect(code).toBe(1);
    expect(errors).toEqual(['pos sync failed: sync failed']);
  });

  it('refuses a hosted URL before requesting a token', async () => {
    let loaded = 0;
    const errors: string[] = [];
    const code = await main({
      argv: [],
      env: { POS_SUPABASE_URL: 'https://abc.supabase.co' },
      runPeriod: unusedPeriod,
      loadToken: async () => {
        loaded += 1;
        return 'ya29.SECRET';
      },
      runSync: async () => result,
      log: () => undefined,
      error: (line) => errors.push(line),
    });
    expect(code).toBe(1);
    expect(loaded).toBe(0);
    expect(errors[0]).toContain('Refusing non-local');
    expect(errors.join('\n')).not.toContain('ya29');
  });

  it('prints when another POS sync is running', async () => {
    const errors: string[] = [];
    const code = await main({
      argv: ['--mode', 'recent'],
      env: { POS_SUPABASE_URL: 'http://127.0.0.1:55421' },
      runPeriod: unusedPeriod,
      loadToken: async () => 'ya29.SECRET',
      runSync: async () => {
        throw new PosSyncError('syncAlreadyRunning');
      },
      log: () => undefined,
      error: (line) => errors.push(line),
    });
    expect(code).toBe(1);
    expect(errors).toEqual(['pos sync failed: another POS sync is running']);
    expect(errors.join('\n')).not.toContain('ya29');
  });
});

const periodResult: PeriodResult = {
  runId: 5,
  mode: 'period',
  complete: true,
  from: '2026-11-01T00:00:00.000Z',
  counts: { ...result.counts, read: 8 },
  pages: 2,
  shiftsSent: 3,
  confirmedMissing: 0,
  missingShifts: 0,
};

describe('main with a period mode', () => {
  it.each([
    ['period', false],
    ['period-full', true],
  ] as const)(
    'runs the period sync for %s and not the old one',
    async (mode, full) => {
      const logs: string[] = [];
      const seen: unknown[] = [];
      const code = await main({
        argv: ['--mode', mode],
        env: { POS_SUPABASE_URL: 'http://127.0.0.1:56421' },
        loadToken: async () => 'ya29.SECRET',
        runSync: async () => {
          throw new Error('the old sync was not expected');
        },
        runPeriod: async (input) => {
          seen.push([input.full, input.supabaseUrl, input.token]);
          return { ...periodResult, mode };
        },
        log: (line) => logs.push(line),
        error: () => {
          throw new Error('should not log an error');
        },
      });
      expect(code).toBe(0);
      expect(seen).toEqual([[full, 'http://127.0.0.1:56421', 'ya29.SECRET']]);
      expect(logs).toEqual([
        `pos sync ok mode=${mode} complete=true pages=2 read=8 inserted=1 updated=0 unchanged=1 stale=0 missing=0 shifts=1`,
      ]);
      expect(logs.join('\n')).not.toContain('ya29');
    },
  );

  it.each(['recent', 'window35', 'full'])(
    'keeps %s on the old sync',
    async (mode) => {
      let old = 0;
      const code = await main({
        argv: ['--mode', mode],
        env: {},
        loadToken: async () => 'ya29.SECRET',
        runSync: async (input) => {
          old += 1;
          expect(input.mode).toBe(mode);
          return result;
        },
        runPeriod: unusedPeriod,
        log: () => undefined,
        error: () => undefined,
      });
      expect(code).toBe(0);
      expect(old).toBe(1);
    },
  );

  it.each(['period', 'period-full'])(
    'refuses a hosted URL before the token, in mode %s',
    async (mode) => {
      let loaded = 0;
      const errors: string[] = [];
      const code = await main({
        argv: ['--mode', mode],
        env: { POS_SUPABASE_URL: 'https://abc.supabase.co' },
        loadToken: async () => {
          loaded += 1;
          return 'ya29.SECRET';
        },
        runSync: async () => result,
        runPeriod: unusedPeriod,
        log: () => undefined,
        error: (line) => errors.push(line),
      });
      expect(code).toBe(1);
      expect(loaded).toBe(0);
      expect(errors).toEqual([
        'pos sync failed: Refusing non-local Supabase URL',
      ]);
    },
  );

  it('prints a safe message when the period sync fails', async () => {
    const errors: string[] = [];
    const code = await main({
      argv: ['--mode', 'period'],
      env: {},
      loadToken: async () => 'ya29.SECRET',
      runSync: async () => result,
      runPeriod: async () => {
        throw new PosSyncError('syncAlreadyRunning');
      },
      log: () => undefined,
      error: (line) => errors.push(line),
    });
    expect(code).toBe(1);
    expect(errors).toEqual(['pos sync failed: another POS sync is running']);
  });

  it('runs a whole period through the real flow without leaking the token', async () => {
    const world = emptyWorld();
    addShift(world, 's-1', T0 + 2 * DAY_MS, T0 + 2 * DAY_MS + 8 * HOUR_MS);
    addOrder(world, 'o-1', 's-1', T0 + 2 * DAY_MS + HOUR_MS);
    const server = new FakeServer();
    const logs: string[] = [];
    const errors: string[] = [];
    const code = await main({
      argv: ['--mode', 'period'],
      env: {},
      loadToken: async () => 'ya29.SECRET',
      runSync: async () => result,
      runPeriod: (input) =>
        runPeriodSync({
          full: input.full,
          firestore: createFakePos(world).firestore,
          db: server.db(),
          logger: input.log,
        }),
      log: (line) => logs.push(line),
      error: (line) => errors.push(line),
    });
    expect(errors).toEqual([]);
    expect(code).toBe(0);
    expect(logs.at(-1)).toMatch(
      /^pos sync ok mode=period complete=true pages=1 read=1 /,
    );
    expect(logs.join('\n')).not.toMatch(/ya29|s-1|o-1/);
  });
});
