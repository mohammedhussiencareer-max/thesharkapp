import { describe, expect, it } from 'vitest';
import {
  EXIT_BAD_INPUT,
  EXIT_FAILED,
  EXIT_OK,
  EXIT_STOPPED,
  runDesktop,
  type DesktopDeps,
} from './desktop.ts';
import { ERROR_CODES, isErrorCode } from './desktop-protocol.ts';
import {
  fakeJwt,
  inputLine,
  memoryIo,
  ORIGIN,
  OWNER_TOKEN,
  PUBLISHABLE_KEY,
  type MemoryIo,
} from './desktop-test-kit.ts';
import {
  addOrder,
  addShift,
  addTx,
  createFakePos,
  DAY_MS,
  DESCRIPTION_MARKER,
  emptyWorld,
  FakeServer,
  HOUR_MS,
  T0,
} from './period-test-kit.ts';
import { runPeriodSync } from './run-period.ts';
import { PosSyncError, SupabaseRpcError } from './safe-error.ts';
import type { PosFirestore } from './pos-firestore.ts';

const GOOGLE_TOKEN = 'synthetic-google-access-token-0123456789';
const idle: PosFirestore = createFakePos(emptyWorld()).firestore;

function deps(m: MemoryIo, overrides: Partial<DesktopDeps> = {}): DesktopDeps {
  return {
    origin: ORIGIN,
    io: m.io,
    loadToken: () => Promise.resolve(GOOGLE_TOKEN),
    createFirestore: () => idle,
    ...overrides,
  };
}

function events(m: MemoryIo): Array<Record<string, unknown>> {
  return m.written.map((line) => JSON.parse(line) as Record<string, unknown>);
}

function syntheticWorld() {
  const world = emptyWorld();
  addShift(
    world,
    'secret-shift-id',
    T0 + 2 * DAY_MS,
    T0 + 2 * DAY_MS + 9 * HOUR_MS,
  );
  for (const [i, id] of ['secret-order-1', 'secret-order-2'].entries()) {
    addOrder(
      world,
      id,
      'secret-shift-id',
      T0 + 2 * DAY_MS + (i + 1) * HOUR_MS,
      12,
    );
  }
  addTx(world, {
    txId: 'secret-tx-1',
    shiftId: 'secret-shift-id',
    type: 0,
    amount: 24,
    orderId: 'secret-order-1',
    timestampMs: T0 + 2 * DAY_MS + HOUR_MS,
  });
  return world;
}

describe('runDesktop, a good run', () => {
  it('writes progress lines and one result line, and exits 0', async () => {
    const m = memoryIo();
    const server = new FakeServer();
    const pos = createFakePos(syntheticWorld());
    m.send(inputLine());
    const code = await runDesktop(
      deps(m, {
        createFirestore: () => pos.firestore,
        runPeriod: (input) =>
          runPeriodSync({
            ...input,
            db: server.db(),
            sleep: () => Promise.resolve(),
          }),
      }),
    );
    expect(code).toBe(EXIT_OK);
    const out = events(m);
    expect(out.slice(0, -1).every((event) => event.type === 'progress')).toBe(
      true,
    );
    expect(out.length).toBeGreaterThan(2);
    expect(out.at(-1)).toMatchObject({
      type: 'result',
      mode: 'period',
      complete: true,
      counts: { read: 2, inserted: 2, shiftsUpserted: 1, transactions: 1 },
    });
    expect(out.filter((event) => event.type === 'result')).toHaveLength(1);
    expect(out.some((event) => event.type === 'error')).toBe(false);
  });

  it('runs the full mode when asked, and no accounting work', async () => {
    const m = memoryIo();
    let seen: { full: boolean; accounting: boolean } | null = null;
    m.send(inputLine({ mode: 'period-full' }));
    await runDesktop(
      deps(m, {
        runPeriod: (input) => {
          seen = {
            full: input.full,
            accounting: input.accountingDb !== undefined,
          };
          return Promise.reject(new PosSyncError('syncFailed'));
        },
      }),
    );
    expect(seen).toEqual({ full: true, accounting: false });
  });

  it('holds no token, key, id, description or url in any line', async () => {
    const m = memoryIo();
    const server = new FakeServer();
    const pos = createFakePos(syntheticWorld());
    m.send(inputLine());
    await runDesktop(
      deps(m, {
        createFirestore: () => pos.firestore,
        runPeriod: (input) =>
          runPeriodSync({
            ...input,
            db: server.db(),
            sleep: () => Promise.resolve(),
            logger: (line) => {
              m.written.push(`LOG ${line}`);
            },
          }),
      }),
    );
    // Log lines never reach the output of the real program; only JSON does.
    const text = m.written
      .filter((line) => !line.startsWith('LOG '))
      .join('\n');
    for (const secret of [
      GOOGLE_TOKEN,
      OWNER_TOKEN,
      PUBLISHABLE_KEY,
      'secret-shift-id',
      'secret-order',
      'secret-tx',
      DESCRIPTION_MARKER,
      'http',
      ORIGIN,
      'supabase',
    ]) {
      expect(text).not.toContain(secret);
    }
  });
});

describe('runDesktop, every error code', () => {
  const cases: Array<[string, () => Promise<never>, string]> = [
    [
      'another sync is running',
      () => Promise.reject(new PosSyncError('syncAlreadyRunning')),
      'sync_running',
    ],
    [
      'the run was lost to another one',
      () => Promise.reject(new PosSyncError('syncLeaseLost')),
      'run_lost',
    ],
    [
      'the POS refused',
      () => Promise.reject(new PosSyncError('firestoreHttp', 403)),
      'pos_refused',
    ],
    [
      'the session of the owner is not valid',
      () => Promise.reject(new SupabaseRpcError('http', 401, null)),
      'session_invalid',
    ],
    [
      'no network',
      () => Promise.reject(new SupabaseRpcError('network')),
      'network',
    ],
    ['anything else', () => Promise.reject(new Error('boom')), 'other'],
  ];

  for (const [name, fail, code] of cases) {
    it(`${name}: ${code}`, async () => {
      const m = memoryIo();
      m.send(inputLine());
      const exit = await runDesktop(deps(m, { runPeriod: fail }));
      expect(exit).toBe(EXIT_FAILED);
      expect(events(m)).toEqual([{ type: 'error', code }]);
    });
  }

  it('gcloud is not installed: gcloud_missing', async () => {
    const m = memoryIo();
    m.send(inputLine());
    const exit = await runDesktop(
      deps(m, {
        loadToken: () => Promise.reject(new PosSyncError('gcloudMissing')),
      }),
    );
    expect(exit).toBe(EXIT_FAILED);
    expect(events(m)).toEqual([{ type: 'error', code: 'gcloud_missing' }]);
  });

  it('gcloud has no login: gcloud_login', async () => {
    const m = memoryIo();
    m.send(inputLine());
    const exit = await runDesktop(
      deps(m, {
        loadToken: () =>
          Promise.reject(new PosSyncError('googleTokenUnavailable')),
      }),
    );
    expect(exit).toBe(EXIT_FAILED);
    expect(events(m)).toEqual([{ type: 'error', code: 'gcloud_login' }]);
  });

  it('every code that is written belongs to the fixed list', () => {
    expect(ERROR_CODES).toHaveLength(8);
    expect(isErrorCode('other')).toBe(true);
    expect(isErrorCode('Error: something')).toBe(false);
  });

  it('an error text with a token, an id or a url never reaches the output', async () => {
    const m = memoryIo();
    m.send(inputLine());
    await runDesktop(
      deps(m, {
        runPeriod: () =>
          Promise.reject(
            new Error(
              `failed for ${OWNER_TOKEN} order secret-order-9 at https://x.example/${GOOGLE_TOKEN}`,
            ),
          ),
      }),
    );
    const text = m.written.join('\n');
    expect(text).toBe('{"type":"error","code":"other"}');
  });
});

describe('runDesktop, bad input', () => {
  it('refuses a line with a service-role key before any request or token', async () => {
    const m = memoryIo();
    let tokenCalls = 0;
    let fetchCalls = 0;
    m.send(inputLine({ accessToken: fakeJwt('service_role') }));
    const exit = await runDesktop(
      deps(m, {
        loadToken: () => {
          tokenCalls += 1;
          return Promise.resolve(GOOGLE_TOKEN);
        },
        fetchImpl: () => {
          fetchCalls += 1;
          return Promise.reject(new Error('no'));
        },
      }),
    );
    expect(exit).toBe(EXIT_BAD_INPUT);
    expect(events(m)).toEqual([{ type: 'error', code: 'other' }]);
    expect(tokenCalls).toBe(0);
    expect(fetchCalls).toBe(0);
  });

  it('refuses an unknown field, such as an origin', async () => {
    const m = memoryIo();
    m.send(inputLine({ origin: 'https://evil.example' }));
    const exit = await runDesktop(deps(m));
    expect(exit).toBe(EXIT_BAD_INPUT);
    expect(events(m)).toEqual([{ type: 'error', code: 'other' }]);
  });

  it('never sends a request to an origin that is not the bundled one', async () => {
    const m = memoryIo();
    const urls: string[] = [];
    m.send(inputLine());
    await runDesktop(
      deps(m, {
        runPeriod: (input) =>
          runPeriodSync({ ...input, sleep: () => Promise.resolve() }),
        fetchImpl: (url) => {
          urls.push(url);
          return Promise.reject(new Error('offline'));
        },
      }),
    );
    expect(urls.length).toBeGreaterThan(0);
    expect(urls.every((url) => url.startsWith(`${ORIGIN}/rest/v1/rpc/`))).toBe(
      true,
    );
    expect(events(m).at(-1)).toEqual({ type: 'error', code: 'network' });
  });
});

describe('runDesktop, stdin closed', () => {
  it('stops at once when stdin closes before the line', async () => {
    const m = memoryIo();
    m.close();
    const exit = await runDesktop(deps(m));
    expect(exit).toBe(EXIT_STOPPED);
    expect(m.written).toEqual([]);
  });

  it('stops in the middle of a run and writes nothing more', async () => {
    const m = memoryIo();
    let started: () => void = () => undefined;
    const running = new Promise<void>((resolve) => {
      started = resolve;
    });
    m.send(inputLine());
    const done = runDesktop(
      deps(m, {
        runPeriod: (input) => {
          input.onProgress?.({
            step: 'reading',
            pagesDone: 0,
            pagesTotal: 0,
            shiftsSent: 0,
            ordersSent: 0,
            round: 0,
          });
          started();
          return new Promise(() => undefined);
        },
      }),
    );
    await running;
    m.close();
    expect(await done).toBe(EXIT_STOPPED);
    expect(events(m).map((event) => event.type)).toEqual(['progress']);
  });

  it('a pipe that cannot be written does not crash the run', async () => {
    const m = memoryIo();
    m.writesFail();
    m.send(inputLine());
    const exit = await runDesktop(
      deps(m, { runPeriod: () => Promise.reject(new Error('x')) }),
    );
    expect(exit).toBe(EXIT_FAILED);
  });
});
