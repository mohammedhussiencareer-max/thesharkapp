import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  addOrder,
  addShift,
  addTx,
  createFakePos,
  DAY_MS,
  emptyWorld,
  FakeServer,
  HOUR_MS,
  T0,
  type FakeWorld,
} from './period-test-kit.ts';
import {
  HEARTBEAT_INTERVAL_MS,
  HEARTBEAT_STALL_MS,
  runPeriodSync,
  type PeriodResult,
} from './run-period.ts';
import { PosSyncError, SupabaseRpcError } from './safe-error.ts';
import type { PeriodDb } from './supabase-write.ts';

function world(): FakeWorld {
  const w = emptyWorld();
  for (let i = 0; i < 4; i += 1) {
    const open = T0 + (2 + i) * DAY_MS;
    addShift(w, `s-${i}`, open, open + 8 * HOUR_MS);
    addOrder(w, `o-${i}a`, `s-${i}`, open + HOUR_MS);
    addOrder(w, `o-${i}b`, `s-${i}`, open + 2 * HOUR_MS);
    addTx(w, {
      txId: `tx-${i}`,
      shiftId: `s-${i}`,
      type: 0,
      amount: 5,
      orderId: `o-${i}a`,
      timestampMs: open + HOUR_MS,
    });
  }
  return w;
}

type Setup = {
  server: FakeServer;
  heartbeats: number[];
  calls: string[];
  start: (db: PeriodDb) => Promise<PeriodResult>;
};

function setup(options: { pages?: boolean } = {}): Setup {
  const server = new FakeServer();
  const heartbeats: number[] = [];
  const calls: string[] = [];
  const w = world();
  const start = (db: PeriodDb): Promise<PeriodResult> =>
    runPeriodSync({
      full: false,
      firestore: createFakePos(w).firestore,
      db,
      sleep: async () => undefined,
      pageLimits:
        options.pages === true
          ? { orders: 2, shifts: 1, transactions: 50 }
          : undefined,
    });
  return { server, heartbeats, calls, start };
}

// The real database, except that some calls wait for the test.
function wrapped(s: Setup, overrides: Partial<PeriodDb>): PeriodDb {
  const inner = s.server.db();
  return {
    ...inner,
    heartbeat: async (runId) => {
      s.heartbeats.push(Date.now());
      return inner.heartbeat(runId);
    },
    ...overrides,
  };
}

function later(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

describe('heartbeat of runPeriodSync', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-12-16T09:00:00.000Z'));
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  it('beats every 15 seconds while a call is slow, and stops with the run', async () => {
    const s = setup();
    let release: () => void = () => undefined;
    const inner = s.server.db();
    const db = wrapped(s, {
      ingestPage: (runId, shifts, orders) =>
        new Promise((resolve, reject) => {
          release = () => {
            inner.ingestPage(runId, shifts, orders).then(resolve, reject);
          };
        }),
    });
    const t0 = Date.now();
    const running = s.start(db);
    await vi.advanceTimersByTimeAsync(HEARTBEAT_INTERVAL_MS - 1);
    expect(s.heartbeats).toHaveLength(0);
    await vi.advanceTimersByTimeAsync(1);
    expect(s.heartbeats).toEqual([t0 + 15_000]);
    await vi.advanceTimersByTimeAsync(45_000);
    expect(s.heartbeats.map((at) => at - t0)).toEqual([
      15_000, 30_000, 45_000, 60_000,
    ]);

    release();
    const result = await running;
    expect(result.complete).toBe(true);
    // One timer, and it is gone: no beat after the end.
    expect(vi.getTimerCount()).toBe(0);
    await vi.advanceTimersByTimeAsync(10 * HEARTBEAT_INTERVAL_MS);
    expect(s.heartbeats).toHaveLength(4);
  });

  it('reports the refused beat, not the older error of a call that waits to be repeated', async () => {
    const s = setup();
    const real = s.server.db();
    const finish = vi.fn<PeriodDb['finishPeriod']>((...args) =>
      real.finishPeriod(...args),
    );
    const running = runPeriodSync({
      full: false,
      firestore: createFakePos(world()).firestore,
      db: wrapped(s, {
        heartbeat: async () => {
          throw new PosSyncError('syncLeaseLost');
        },
        ingestPage: async () => {
          throw new SupabaseRpcError('network');
        },
        finishPeriod: finish,
      }),
      sleep: later,
      retryWaitsMs: [2 * HEARTBEAT_INTERVAL_MS],
    });
    const outcome = running.catch((error: unknown) => error);
    await vi.advanceTimersByTimeAsync(3 * HEARTBEAT_INTERVAL_MS);
    expect(PosSyncError.hasCode(await outcome, 'syncLeaseLost')).toBe(true);
    expect(finish).not.toHaveBeenCalled();
  });

  it('does not finish a run when the last beat is refused', async () => {
    const s = setup();
    const inner = s.server.db();
    const finish = vi.fn<PeriodDb['finishPeriod']>((...args) =>
      inner.finishPeriod(...args),
    );
    let refuse: () => void = () => undefined;
    let release: () => void = () => undefined;
    const running = s.start(
      wrapped(s, {
        heartbeat: () =>
          new Promise((_, reject) => {
            refuse = () => {
              reject(new PosSyncError('syncLeaseLost'));
            };
          }),
        applyScope: (runId, confirmed, shifts) =>
          new Promise((resolve, reject) => {
            release = () => {
              inner.applyScope(runId, confirmed, shifts).then(resolve, reject);
            };
          }),
        finishPeriod: finish,
      }),
    );
    const outcome = running.catch((error: unknown) => error);
    await vi.advanceTimersByTimeAsync(HEARTBEAT_INTERVAL_MS);
    release();
    await vi.advanceTimersByTimeAsync(1);
    refuse();
    expect(PosSyncError.hasCode(await outcome, 'syncLeaseLost')).toBe(true);
    expect(finish).not.toHaveBeenCalled();
  });

  it('does not start a beat while the last one is still waiting', async () => {
    const s = setup();
    let answer: () => void = () => undefined;
    let slowBeats = 0;
    const inner = s.server.db();
    let release: () => void = () => undefined;
    const db = wrapped(s, {
      heartbeat: (runId) => {
        slowBeats += 1;
        return new Promise((resolve) => {
          answer = () => {
            void inner.heartbeat(runId).then(resolve);
          };
        });
      },
      ingestPage: (runId, shifts, orders) =>
        new Promise((resolve, reject) => {
          release = () => {
            inner.ingestPage(runId, shifts, orders).then(resolve, reject);
          };
        }),
    });
    const running = s.start(db);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(slowBeats).toBe(1);
    answer();
    await vi.advanceTimersByTimeAsync(15_000);
    expect(slowBeats).toBe(2);
    answer();
    release();
    await running;
    expect(vi.getTimerCount()).toBe(0);
  });

  it('stops after two minutes in which no request has finished', async () => {
    const s = setup();
    let release: () => void = () => undefined;
    const inner = s.server.db();
    const db = wrapped(s, {
      ingestPage: (runId, shifts, orders) =>
        new Promise((resolve, reject) => {
          release = () => {
            inner.ingestPage(runId, shifts, orders).then(resolve, reject);
          };
        }),
    });
    const t0 = Date.now();
    const running = s.start(db);
    await vi.advanceTimersByTimeAsync(10 * 60_000);
    // The beats do not count as progress, so they end at the two minutes.
    const beats = s.heartbeats.map((at) => at - t0);
    expect(beats[0]).toBe(15_000);
    expect(beats.at(-1)).toBeLessThan(HEARTBEAT_STALL_MS);
    expect(beats).toHaveLength(7);
    expect(vi.getTimerCount()).toBe(0);
    release();
    await running;
  });

  it('keeps beating while requests keep finishing, however long the run is', async () => {
    const s = setup({ pages: true });
    const inner = s.server.db();
    const db = wrapped(s, {
      ingestPage: async (runId, shifts, orders) => {
        await later(100_000);
        return inner.ingestPage(runId, shifts, orders);
      },
    });
    let outcome: PeriodResult | undefined;
    void s.start(db).then((result) => {
      outcome = result;
    });
    for (let step = 0; step < 400 && outcome === undefined; step += 1) {
      await vi.advanceTimersByTimeAsync(5_000);
    }
    expect(outcome?.complete).toBe(true);
    // Four pages of 100 seconds, one beat every 15 seconds: far past the two
    // minutes that a stuck program would be given.
    expect(s.heartbeats.length).toBeGreaterThan(20);
    expect(vi.getTimerCount()).toBe(0);
  });

  it('stops its timer after an error as well', async () => {
    const s = setup();
    const db = wrapped(s, {
      ingestPage: async () => {
        await later(20_000);
        throw new SupabaseRpcError('http', 400, '23505');
      },
    });
    const outcome = s.start(db).catch((e: unknown) => e);
    await vi.advanceTimersByTimeAsync(25_000);
    const error = await outcome;
    expect(error).toBeInstanceOf(SupabaseRpcError);
    expect(s.heartbeats).toHaveLength(1);
    expect(vi.getTimerCount()).toBe(0);
    await vi.advanceTimersByTimeAsync(120_000);
    expect(s.heartbeats).toHaveLength(1);
  });

  it('ends the run at once when a beat is refused, and sends nothing more', async () => {
    const s = setup({ pages: true });
    const inner = s.server.db();
    const sent: string[] = [];
    const db: PeriodDb = {
      ...inner,
      heartbeat: async () => {
        s.heartbeats.push(Date.now());
        throw new PosSyncError('syncLeaseLost');
      },
      ingestPage: async (runId, shifts, orders) => {
        sent.push('page');
        await later(40_000);
        return inner.ingestPage(runId, shifts, orders);
      },
      applyScope: async (...args) => {
        sent.push('scope');
        return inner.applyScope(...args);
      },
      finishPeriod: async (...args) => {
        sent.push('finish');
        return inner.finishPeriod(...args);
      },
    };
    const outcome = s.start(db).catch((e: unknown) => e);
    await vi.advanceTimersByTimeAsync(16_000);
    const error = await outcome;
    expect(PosSyncError.hasCode(error, 'syncLeaseLost')).toBe(true);
    expect(sent).toEqual(['page']);
    // The slow page ends later; nothing follows it.
    await vi.advanceTimersByTimeAsync(300_000);
    expect(sent).toEqual(['page']);
    expect(vi.getTimerCount()).toBe(0);
  });

  it('ends the run as failed when a beat is refused for another reason', async () => {
    const s = setup();
    const inner = s.server.db();
    const finished: string[] = [];
    const db: PeriodDb = {
      ...inner,
      heartbeat: async () => {
        throw new SupabaseRpcError('http', 403, '42501');
      },
      ingestPage: async (runId, shifts, orders) => {
        await later(40_000);
        return inner.ingestPage(runId, shifts, orders);
      },
      finishPeriod: async (runId, status, counts, error) => {
        finished.push(status);
        return inner.finishPeriod(runId, status, counts, error);
      },
    };
    const outcome = s.start(db).catch((e: unknown) => e);
    await vi.advanceTimersByTimeAsync(16_000);
    const error = await outcome;
    expect(error).toBeInstanceOf(SupabaseRpcError);
    expect(finished).toEqual(['failed']);
  });

  it('does not end the run for a beat whose outcome is unknown', async () => {
    const s = setup();
    const inner = s.server.db();
    let beats = 0;
    const db: PeriodDb = {
      ...inner,
      heartbeat: async (runId) => {
        beats += 1;
        if (beats <= 4) {
          throw new SupabaseRpcError('network');
        }
        return inner.heartbeat(runId);
      },
      ingestPage: async (runId, shifts, orders) => {
        await later(50_000);
        return inner.ingestPage(runId, shifts, orders);
      },
    };
    let outcome: PeriodResult | undefined;
    void s.start(db).then((result) => {
      outcome = result;
    });
    await vi.advanceTimersByTimeAsync(60_000);
    expect(outcome?.complete).toBe(true);
    // One beat is sent again at most three times; the next tick sends a new one.
    expect(beats).toBeGreaterThanOrEqual(5);
  });
});
