import { describe, expect, it } from 'vitest';
import { compareId } from './hash.ts';
import {
  addOrder,
  addShift,
  addTx,
  closeShift,
  createFakePos,
  DAY_MS,
  DESCRIPTION_MARKER,
  differenceFromPos,
  emptyWorld,
  expectedOrder,
  FakeServer,
  FaultyDb,
  HOUR_MS,
  iso,
  stamp,
  T0,
  type FakeWorld,
  type PosOp,
  type ServerCall,
} from './period-test-kit.ts';
import type { PageLimits } from './period-pages.ts';
import {
  MAX_DISAPPEARED_ROUNDS,
  runPeriodSync,
  type PeriodProgress,
  type PeriodResult,
  type PeriodSyncInput,
} from './run-period.ts';
import {
  PosSyncCombinedError,
  PosSyncError,
  safeErrorMessage,
  SupabaseRpcError,
  SyncDiagnostic,
} from './safe-error.ts';
import type { PeriodDb } from './supabase-write.ts';

const SMALL_PAGES: PageLimits = { orders: 2, shifts: 2, transactions: 50 };

// The server picks `from` = T0 (the history start). The clock is T0 + 20 days.
function standardWorld(): FakeWorld {
  const world = emptyWorld();
  addShift(
    world,
    's-ancient',
    T0 - 30 * DAY_MS,
    T0 - 30 * DAY_MS + 8 * HOUR_MS,
  );
  addOrder(world, 'o-ancient', 's-ancient', T0 - 30 * DAY_MS + HOUR_MS, 7);

  addShift(world, 's-a', T0 + 2 * DAY_MS, T0 + 2 * DAY_MS + 10 * HOUR_MS);
  for (const [i, id] of ['o-a1', 'o-a2', 'o-a3'].entries()) {
    addOrder(world, id, 's-a', T0 + 2 * DAY_MS + (i + 1) * HOUR_MS, 10 + i);
  }
  addTx(world, {
    txId: 'tx-a1',
    shiftId: 's-a',
    type: 0,
    amount: 30,
    orderId: 'o-a1',
    timestampMs: T0 + 2 * DAY_MS + HOUR_MS,
  });
  addTx(world, {
    txId: 'tx-a2',
    shiftId: 's-a',
    type: 3,
    amount: 7,
    orderId: 'o-ancient',
    timestampMs: T0 + 2 * DAY_MS + 5 * HOUR_MS,
  });

  addShift(world, 's-b', T0 + 3 * DAY_MS, T0 + 3 * DAY_MS + 9 * HOUR_MS);
  addOrder(world, 'o-b1', 's-b', T0 + 3 * DAY_MS + HOUR_MS, 20);
  addOrder(world, 'o-b2', 's-b', T0 + 3 * DAY_MS + 2 * HOUR_MS, 21);
  addTx(world, {
    txId: 'tx-b1',
    shiftId: 's-b',
    type: 3,
    amount: 4,
    orderId: 'o-ghost',
    timestampMs: T0 + 3 * DAY_MS + 3 * HOUR_MS,
  });

  addShift(world, 's-c', T0 + 4 * DAY_MS, T0 + 4 * DAY_MS + 6 * HOUR_MS);

  addShift(world, 's-d', T0 + 19 * DAY_MS, null);
  addOrder(world, 'o-d1', 's-d', T0 + 19 * DAY_MS + HOUR_MS, 15);
  addOrder(world, 'o-d2', 's-d', T0 + 19 * DAY_MS + 2 * HOUR_MS, 16);
  return world;
}

type Harness = {
  server: FakeServer;
  world: FakeWorld;
  violations: string[];
};

function harness(world: FakeWorld = standardWorld()): Harness {
  const server = new FakeServer();
  const violations: string[] = [];
  server.afterCall = () => {
    const broken = server.brokenRule(world);
    if (broken !== null) {
      violations.push(broken);
    }
  };
  return { server, world, violations };
}

type RunOptions = Partial<PeriodSyncInput> & {
  posHook?: (n: number, op: PosOp, detail: string) => void;
};

function run(h: Harness, options: RunOptions = {}): Promise<PeriodResult> {
  const { posHook, ...input } = options;
  return runPeriodSync({
    full: false,
    firestore: createFakePos(h.world, posHook).firestore,
    db: h.server.db(),
    sleep: async () => undefined,
    ...input,
  });
}

function mirrorFrom(h: Harness, result: PeriodResult): string | null {
  return differenceFromPos(h.server, h.world, Date.parse(result.from));
}

function callNames(server: FakeServer): ServerCall[] {
  return server.calls.map((entry) => entry.call);
}

async function cleanReference(limits: PageLimits | undefined): Promise<{
  snapshot: ReturnType<FakeServer['snapshot']>;
  calls: ServerCall[];
}> {
  const h = harness();
  const result = await run(h, { pageLimits: limits });
  expect(result.complete).toBe(true);
  expect(mirrorFrom(h, result)).toBeNull();
  return { snapshot: h.server.snapshot(), calls: callNames(h.server) };
}

describe('runPeriodSync, a normal run', () => {
  it('makes the calls in their order and reports the counts', async () => {
    const h = harness();
    const logs: string[] = [];
    const progress: PeriodProgress[] = [];
    const result = await run(h, {
      logger: (line) => logs.push(line),
      onProgress: (p) => progress.push(p),
    });

    expect(callNames(h.server)).toEqual([
      'start',
      'unknown',
      'page',
      'disappeared',
      'scope',
      'finish',
    ]);
    expect(result).toMatchObject({
      mode: 'period',
      complete: true,
      pages: 1,
      shiftsSent: 5,
      confirmedMissing: 0,
      missingShifts: 0,
    });
    expect(result.from).toBe(iso(T0));
    expect(result.counts).toMatchObject({
      read: 8,
      inserted: 8,
      updated: 0,
      missing: 0,
      shifts_upserted: 5,
      transactions: 3,
    });
    expect(h.server.runs[0]?.status).toBe('ok');
    expect(mirrorFrom(h, result)).toBeNull();
    expect(h.violations).toEqual([]);
    expect(progress.map((p) => p.step)).toEqual([
      'starting',
      'reading',
      'sending',
      'sending',
      'checking_missing',
      'applying_scope',
      'finishing',
      'done',
    ]);
    expect(progress.at(-1)).toMatchObject({
      pagesDone: 1,
      pagesTotal: 1,
      shiftsSent: 5,
      ordersSent: 8,
      round: 1,
    });
    expect(logs).toEqual([
      'pos period read shifts=5 orders=8 transactions=3 missing_shifts=0',
      'pos period scope confirmed_missing=0 missing_shifts=0',
      'pos period finished complete=true pages=1',
    ]);
  });

  it('passes full to the server and reads from the history start', async () => {
    const h = harness();
    const result = await run(h, { full: true });
    expect(result.mode).toBe('period-full');
    expect(h.server.runs[0]?.full).toBe(true);
    expect(result.complete).toBe(true);
  });

  it('sends the same data again as unchanged and still completes', async () => {
    const h = harness();
    await run(h);
    h.server.clock += 5 * 60_000;
    const again = await run(h);
    expect(again.counts).toMatchObject({ inserted: 0, unchanged: 8 });
    expect(again.complete).toBe(true);
    expect(mirrorFrom(h, again)).toBeNull();
  });

  it('never lets a description, an id or a token into a log line or progress', async () => {
    const h = harness();
    const logs: string[] = [];
    const progress: PeriodProgress[] = [];
    await run(h, {
      pageLimits: SMALL_PAGES,
      logger: (line) => logs.push(line),
      onProgress: (p) => progress.push(p),
    });
    const text = JSON.stringify([logs, progress]);
    for (const id of [...h.world.shifts.keys(), ...h.world.orders.keys()]) {
      expect(text).not.toContain(id);
    }
    expect(text).not.toContain(DESCRIPTION_MARKER);
    expect(JSON.stringify(h.server.snapshot())).not.toContain(
      DESCRIPTION_MARKER,
    );
    for (const entry of progress) {
      expect(Object.values(entry).every((v) => typeof v !== 'object')).toBe(
        true,
      );
      expect(Object.keys(entry).sort()).toEqual([
        'ordersSent',
        'pagesDone',
        'pagesTotal',
        'round',
        'shiftsSent',
        'step',
      ]);
    }
  });

  it('does not stop for a progress listener or a logger that throws', async () => {
    const h = harness();
    const result = await run(h, {
      logger: () => {
        throw new Error('log failed');
      },
      onProgress: () => {
        throw new Error('listener failed');
      },
    });
    expect(result.complete).toBe(true);
  });
});

describe('runPeriodSync, page order', () => {
  it('never leaves a closed shift without its orders or a refund without its order, at any page size', async () => {
    for (const limits of [
      { orders: 1, shifts: 1, transactions: 1 },
      { orders: 2, shifts: 1, transactions: 50 },
      { orders: 3, shifts: 3, transactions: 2 },
    ]) {
      const h = harness();
      // A refund in the first shift (by id) of an order of the last one.
      addTx(h.world, {
        txId: 'tx-a3',
        shiftId: 's-a',
        type: 3,
        amount: 1,
        orderId: 'o-d1',
        timestampMs: T0 + 2 * DAY_MS + 6 * HOUR_MS,
      });
      const result = await run(h, { pageLimits: limits });
      expect(result.complete).toBe(true);
      expect(h.violations, JSON.stringify(limits)).toEqual([]);
      expect(
        h.server.calls.filter((c) => c.call === 'page').length,
      ).toBeGreaterThan(1);
      expect(mirrorFrom(h, result)).toBeNull();
    }
  });

  it('can see a broken rule: a closed shift alone in the mirror', async () => {
    // The check itself must be able to fail: send a closed shift alone.
    const h = harness();
    const start = await h.server.db().startPeriod('id-manual', false);
    const shiftOnly = await h.server.db().ingestPage(
      start.runId,
      [
        {
          id: 's-a',
          opened_at: iso(T0 + 2 * DAY_MS),
          closed_at: iso(T0 + 2 * DAY_MS + 10 * HOUR_MS),
          is_active: false,
          pos_update_time: iso(T0 + 3 * DAY_MS),
          drawer_cash_net: null,
          drawer_credit: null,
          transactions: [],
        },
      ],
      [],
    );
    expect(shiftOnly.counts.shifts_upserted).toBe(1);
    expect(h.violations).toEqual(['closed shift without all its orders']);
  });
});

describe('runPeriodSync, a program that dies', () => {
  for (const limits of [undefined, SMALL_PAGES]) {
    it(`leaves a mirror that a new run repairs, at every call (${limits === undefined ? 'one page' : 'small pages'})`, async () => {
      const clean = await cleanReference(limits);
      const points = clean.calls.length;
      expect(points).toBeGreaterThanOrEqual(6);
      const seen = new Set<string>();
      for (let point = 1; point <= points + 2; point += 1) {
        for (const kind of ['die-before', 'die-after'] as const) {
          const h = harness();
          const faulty = new FaultyDb(h.server.db(), (index) =>
            index === point ? kind : null,
          );
          const dead = run(h, { db: faulty, pageLimits: limits });
          if (point <= points) {
            await expect(dead).rejects.toBeDefined();
            seen.add(`${kind}:${clean.calls[point - 1] ?? 'none'}`);
          } else {
            await dead;
          }
          h.server.clock += 120_000;
          const next = await run(h, { pageLimits: limits });
          expect(next.complete, `${kind} ${point}`).toBe(true);
          expect(h.server.snapshot(), `${kind} ${point}`).toEqual(
            clean.snapshot,
          );
          expect(mirrorFrom(h, next)).toBeNull();
          expect(h.violations, `${kind} ${point}`).toEqual([]);
        }
      }
      // The dead run stopped before and after every kind of call.
      for (const name of [
        'start',
        'unknown',
        'page',
        'disappeared',
        'scope',
        'finish',
      ]) {
        expect(seen.has(`die-before:${name}`), name).toBe(true);
        expect(seen.has(`die-after:${name}`), name).toBe(true);
      }
    });
  }

  it('is refused while the lease of the dead run is alive and takes over after it', async () => {
    const h = harness();
    const dead = new FaultyDb(h.server.db(), (index) =>
      index === 3 ? 'die-after' : null,
    );
    await expect(
      run(h, { db: dead, pageLimits: SMALL_PAGES }),
    ).rejects.toBeDefined();
    h.server.clock += 30_000;
    await expect(run(h)).rejects.toThrow(/another POS sync is running/);
    h.server.clock += 40_000;
    const next = await run(h);
    expect(next.complete).toBe(true);
    expect(h.server.runs.map((r) => r.status)).toEqual(['failed', 'ok']);
  });
});

describe('runPeriodSync, lost replies', () => {
  it('sends the call again once and ends the same as a clean run, for every call', async () => {
    const clean = await cleanReference(SMALL_PAGES);
    for (const kind of ['lost-reply', 'lost-request'] as const) {
      for (let point = 1; point <= clean.calls.length; point += 1) {
        const h = harness();
        const faulty = new FaultyDb(h.server.db(), (index) =>
          index === point ? kind : null,
        );
        const result = await run(h, { db: faulty, pageLimits: SMALL_PAGES });
        expect(result.complete, `${kind} ${point}`).toBe(true);
        expect(h.server.snapshot(), `${kind} ${point}`).toEqual(clean.snapshot);
        expect(faulty.index).toBe(clean.calls.length + 1);
        expect(h.violations).toEqual([]);
        expect(mirrorFrom(h, result)).toBeNull();
      }
    }
  });

  it('gives up after three repeats, and the next run is not hurt', async () => {
    const clean = await cleanReference(SMALL_PAGES);
    const waits: number[] = [];
    for (const name of [
      'start',
      'unknown',
      'page',
      'disappeared',
      'scope',
      'finish',
    ] as const) {
      const h = harness();
      const faulty = new FaultyDb(h.server.db(), (_index, call) =>
        call === name ? 'lost-reply' : null,
      );
      waits.length = 0;
      await expect(
        run(h, {
          db: faulty,
          pageLimits: SMALL_PAGES,
          sleep: async (ms) => {
            waits.push(ms);
          },
        }),
      ).rejects.toBeDefined();
      // One send and three repeats. After a lost finish the program also
      // tries the failed finish, which the server refuses once, not repeated.
      expect(faulty.sent.filter((call) => call === name)).toHaveLength(
        name === 'finish' ? 5 : 4,
      );
      expect(waits.slice(0, 3)).toEqual([250, 1000, 3000]);
      h.server.clock += 120_000;
      const next = await run(h, { pageLimits: SMALL_PAGES });
      expect(next.complete, name).toBe(true);
      expect(h.server.snapshot(), name).toEqual(clean.snapshot);
      expect(h.violations).toEqual([]);
    }
  });

  it('never repeats a refusal, and ends the run as failed with a safe reason', async () => {
    const h = harness();
    const inner = h.server.db();
    let pages = 0;
    const db: PeriodDb = {
      ...inner,
      ingestPage: async () => {
        pages += 1;
        throw Object.assign(new SupabaseRpcError('http', 400, '22023'), {
          message: 'SyntheticMarker7f3a',
        });
      },
    };
    const finished: string[] = [];
    const error = await run(h, {
      db: {
        ...db,
        finishPeriod: (runId, status, counts, diagnostic) => {
          finished.push(
            diagnostic === null ? '' : SyncDiagnostic.render(diagnostic),
          );
          return inner.finishPeriod(runId, status, counts, diagnostic);
        },
      },
    }).catch((e: unknown) => e);
    expect(pages).toBe(1);
    expect(safeErrorMessage(error)).toBe('Supabase RPC failed: HTTP 400 22023');
    expect(finished).toEqual(['Supabase RPC failed: HTTP 400 22023']);
    expect(h.server.runs[0]?.status).toBe('failed');
    expect(callNames(h.server).at(-1)).toBe('finish');
  });

  it('reports both errors when the failed run cannot be saved either', async () => {
    const h = harness();
    const inner = h.server.db();
    const db: PeriodDb = {
      ...inner,
      ingestPage: async () => {
        throw new SupabaseRpcError('http', 400, '23505');
      },
      finishPeriod: async () => {
        throw new SupabaseRpcError('http', 503, '08006');
      },
    };
    const error = await run(h, { db }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(PosSyncCombinedError);
    expect(safeErrorMessage(error)).toBe(
      'Supabase RPC failed: HTTP 400 23505; Supabase RPC failed: HTTP 503 08006',
    );
  });

  it('keeps the clear error when another sync is running, and sends nothing else', async () => {
    const h = harness();
    await h.server.db().startPeriod('someone-else', false);
    const error = await run(h).catch((e: unknown) => e);
    expect(PosSyncError.hasCode(error, 'syncAlreadyRunning')).toBe(true);
    expect(safeErrorMessage(error)).toBe('another POS sync is running');
    expect(callNames(h.server)).toEqual(['start', 'start']);
  });

  it('stops when the start reply says that the run is not running', async () => {
    const h = harness();
    await h.server.db().startPeriod('lost-start', false);
    h.server.clock += 120_000;
    await h.server.db().startPeriod('someone-else', false);
    const error = await run(h, { newId: () => 'lost-start' }).catch(
      (e: unknown) => e,
    );
    expect(PosSyncError.hasCode(error, 'syncLeaseLost')).toBe(true);
    expect(callNames(h.server)).toEqual(['start', 'start', 'start']);
  });
});

describe('runPeriodSync, a lost lease', () => {
  it('stops at once, sends nothing more, and leaves the new run alone', async () => {
    const h = harness();
    let pageNumber = 0;
    const later: { run?: Promise<PeriodResult> } = {};
    h.server.beforeCall = (call, runId) => {
      if (call === 'page' && runId === 1) {
        pageNumber += 1;
        if (pageNumber === 2) {
          // The first run is slow; its lease passes and another press begins.
          h.server.clock += 61_000;
          later.run = run(h, { pageLimits: SMALL_PAGES });
        }
      }
    };
    const first = await run(h, { pageLimits: SMALL_PAGES }).catch(
      (e: unknown) => e,
    );
    expect(PosSyncError.hasCode(first, 'syncLeaseLost')).toBe(true);
    const result = await later.run;
    expect(result?.complete).toBe(true);

    const firstRunCalls = h.server.calls.filter((c) => c.runId === 1);
    // The refused page is the last thing that the first run sent.
    expect(firstRunCalls.at(-1)?.call).toBe('page');
    expect(firstRunCalls.filter((c) => c.call === 'finish')).toHaveLength(0);
    expect(h.server.runs.map((r) => r.status)).toEqual(['failed', 'ok']);
    expect(mirrorFrom(h, result as PeriodResult)).toBeNull();
    expect(h.violations).toEqual([]);
    const clean = await cleanReference(SMALL_PAGES);
    expect(h.server.snapshot()).toEqual(clean.snapshot);
  });
  it('does not finish a run that the server already ended', async () => {
    const h = harness();
    h.server.afterCall = (call) => {
      if (call === 'scope') {
        // Taken over right after the scope was applied.
        h.server.clock += 61_000;
        void h.server.db().startPeriod('other-press', false);
      }
    };
    const error = await run(h).catch((e: unknown) => e);
    expect(PosSyncError.hasCode(error, 'syncLeaseLost')).toBe(true);
    expect(h.server.runs[0]?.status).toBe('failed');
    expect(callNames(h.server).filter((c) => c === 'finish')).toHaveLength(1);
  });
});

describe('runPeriodSync, changes in the POS', () => {
  it('keeps an order that moved to before from and to a shift that is not read', async () => {
    const h = harness();
    // Ten newer shifts before from push the ancient shift out of the ten.
    for (let i = 0; i < 10; i += 1) {
      addShift(
        h.world,
        `s-pre-${i}`,
        T0 - (10 - i) * DAY_MS,
        T0 - (10 - i) * DAY_MS + HOUR_MS,
      );
    }
    addShift(h.world, 's-far', T0 - 60 * DAY_MS, T0 - 60 * DAY_MS + HOUR_MS);
    // The mirror does not know this one, so the page order of the second read
    // matters, too.
    addOrder(h.world, 'o-far', 's-far', T0 - 60 * DAY_MS + HOUR_MS / 2);
    const first = await run(h);
    expect(first.complete).toBe(true);
    expect(h.server.orders.get('o-d2')?.missing).toBe(false);
    expect(h.server.orders.has('o-far')).toBe(false);

    // o-d2 is in an open shift; it moves to the far shift and to a time
    // before from.
    h.server.clock += 5 * 60_000;
    const moving = h.world.orders.get('o-d2');
    if (moving === undefined) throw new Error('missing fixture');
    h.world.orders.set('o-d2', {
      ...moving,
      shiftId: 's-far',
      timestamp: iso(T0 - 59 * DAY_MS),
      updateTime: stamp(h.world),
    });
    const second = await run(h, { pageLimits: SMALL_PAGES });
    expect(second.complete).toBe(true);
    const stored = h.server.orders.get('o-d2');
    expect(stored?.missing).toBe(false);
    expect(stored?.data.shift_id).toBe('s-far');
    expect(Date.parse(stored?.data.ordered_at ?? '')).toBe(T0 - 59 * DAY_MS);
    expect(h.server.shifts.has('s-far')).toBe(true);
    expect(h.server.orders.has('o-far')).toBe(true);
    expect(second.confirmedMissing).toBe(0);
    expect(mirrorFrom(h, second)).toBeNull();
    expect(h.violations).toEqual([]);
  });

  it('marks an order that the POS deleted, and only that one', async () => {
    const h = harness();
    await run(h);
    h.server.clock += 5 * 60_000;
    h.world.orders.delete('o-d2');
    const second = await run(h);
    expect(second.complete).toBe(true);
    expect(second.confirmedMissing).toBe(1);
    expect(second.counts.missing).toBe(1);
    expect(h.server.orders.get('o-d2')?.missing).toBe(true);
    expect(h.server.orders.get('o-d1')?.missing).toBe(false);
    expect(mirrorFrom(h, second)).toBeNull();
  });

  it('lets go of a deleted shift that has no orders or transactions left', async () => {
    const h = harness();
    addShift(h.world, 's-e', T0 + 19 * DAY_MS + 6 * HOUR_MS, null);
    addOrder(h.world, 'o-e1', 's-e', T0 + 19 * DAY_MS + 7 * HOUR_MS, 9);
    await run(h);
    expect(h.server.shifts.has('s-e')).toBe(true);
    h.server.clock += 5 * 60_000;
    h.world.shifts.delete('s-e');
    h.world.orders.delete('o-e1');
    const second = await run(h);
    expect(second.missingShifts).toBe(1);
    expect(second.confirmedMissing).toBe(1);
    expect(second.complete).toBe(true);
    expect(h.server.runs[1]?.missingShifts).toEqual(['s-e']);
    expect(h.violations).toEqual([]);
  });

  it('ends well but not complete when a deleted shift still has transactions in the mirror', async () => {
    const h = harness();
    addShift(h.world, 's-e', T0 + 19 * DAY_MS + 6 * HOUR_MS, null);
    addTx(h.world, {
      txId: 'tx-e1',
      shiftId: 's-e',
      type: 2,
      amount: 5,
      orderId: null,
      timestampMs: T0 + 19 * DAY_MS + 7 * HOUR_MS,
    });
    await run(h);
    h.server.clock += 5 * 60_000;
    h.world.shifts.delete('s-e');
    h.world.transactions.delete('s-e');
    const second = await run(h);
    expect(second.missingShifts).toBe(1);
    expect(h.server.runs[1]?.status).toBe('ok');
    expect(second.complete).toBe(false);
  });

  it('is not disturbed by an order that appears while the disappeared orders are read', async () => {
    const h = harness();
    await run(h);
    h.server.clock += 5 * 60_000;
    h.world.orders.delete('o-d2');
    let added = false;
    const second = await run(h, {
      posHook: (_n, op, detail) => {
        // The first by-id read of the disappeared order is the one that the
        // reader makes for its candidate list.
        if (!added && op === 'getOrder' && detail === 'o-d2') {
          added = true;
          addOrder(
            h.world,
            'o-late',
            's-d',
            T0 + 19 * DAY_MS + 3 * HOUR_MS,
            12,
          );
        }
      },
    });
    expect(added).toBe(true);
    expect(second.complete).toBe(true);
    expect(h.server.orders.get('o-d2')?.missing).toBe(true);
    expect(h.server.orders.has('o-late')).toBe(false);
    // The next press brings it in.
    h.server.clock += 5 * 60_000;
    const third = await run(h);
    expect(third.complete).toBe(true);
    expect(h.server.orders.get('o-late')?.missing).toBe(false);
    expect(mirrorFrom(h, third)).toBeNull();
    expect(h.violations).toEqual([]);
  });

  it('asks again after the pages of a round and stops after the round limit', async () => {
    const h = harness();
    const inner = h.server.db();
    let asked = 0;
    const db: PeriodDb = {
      ...inner,
      // A candidate that never leaves the list, however often it is sent.
      disappearedOrders: async () => {
        asked += 1;
        return ['o-a1'];
      },
    };
    const error = await run(h, { db }).catch((e: unknown) => e);
    expect(PosSyncError.hasCode(error, 'disappearedRoundLimit')).toBe(true);
    expect(asked).toBe(MAX_DISAPPEARED_ROUNDS + 1);
    expect(h.server.runs[0]?.status).toBe('failed');
  });

  it('sends the missing shifts of the first read and of the second read together', async () => {
    const h = harness();
    addShift(h.world, 's-e', T0 + 19 * DAY_MS + 6 * HOUR_MS, null);
    await run(h);
    h.server.clock += 5 * 60_000;
    // First read: s-e is open in the mirror and gone from the POS. Second read:
    // an order moved to before from, into a shift that the POS does not have.
    h.world.shifts.delete('s-e');
    const moving = h.world.orders.get('o-d2');
    if (moving === undefined) throw new Error('missing fixture');
    h.world.orders.set('o-d2', {
      ...moving,
      shiftId: 's-nowhere',
      timestamp: iso(T0 - 3 * DAY_MS),
      updateTime: stamp(h.world),
    });
    const scopes: Array<{
      confirmed: readonly string[];
      missing: readonly string[];
    }> = [];
    const inner = h.server.db();
    const result = await run(h, {
      db: {
        ...inner,
        applyScope: async (runId, confirmed, missing) => {
          scopes.push({ confirmed, missing });
          return inner.applyScope(runId, confirmed, missing);
        },
      },
    });
    expect(scopes).toEqual([{ confirmed: [], missing: ['s-e', 's-nowhere'] }]);
    expect(result.missingShifts).toBe(2);
    expect(result.complete).toBe(true);
    expect(h.server.runs[1]?.missingShifts).toEqual(['s-e', 's-nowhere']);
    expect(h.violations).toEqual([]);
  });

  it('applies the missing shifts of both reads and not a shift that was presented', async () => {
    const h = harness();
    addShift(h.world, 's-e', T0 + 19 * DAY_MS + 6 * HOUR_MS, null);
    addShift(h.world, 's-f', T0 + 19 * DAY_MS + 7 * HOUR_MS, null);
    addOrder(h.world, 'o-f1', 's-f', T0 + 19 * DAY_MS + 8 * HOUR_MS, 9);
    await run(h);
    h.server.clock += 5 * 60_000;
    h.world.shifts.delete('s-e');
    // s-f vanishes at the first read. Its order moves to before from, so the
    // second read finds the order by id, and s-f is back by then.
    const fShift = h.world.shifts.get('s-f');
    const fOrder = h.world.orders.get('o-f1');
    if (fShift === undefined || fOrder === undefined) {
      throw new Error('missing fixture');
    }
    h.world.shifts.delete('s-f');
    h.world.orders.set('o-f1', {
      ...fOrder,
      timestamp: iso(T0 - 2 * DAY_MS),
      updateTime: stamp(h.world),
    });
    let restored = false;
    const scopes: Array<{
      confirmed: readonly string[];
      missing: readonly string[];
    }> = [];
    const inner = h.server.db();
    const db: PeriodDb = {
      ...inner,
      applyScope: async (runId, confirmed, missing) => {
        scopes.push({ confirmed, missing });
        return inner.applyScope(runId, confirmed, missing);
      },
    };
    const result = await run(h, {
      db,
      posHook: (_n, op, detail) => {
        if (!restored && op === 'getOrder' && detail === 'o-f1') {
          restored = true;
          h.world.shifts.set('s-f', fShift);
        }
      },
    });
    expect(restored).toBe(true);
    // s-e came from the first read; s-f was missing there and presented later.
    expect(scopes).toEqual([{ confirmed: [], missing: ['s-e'] }]);
    expect(result.missingShifts).toBe(1);
    expect(result.complete).toBe(true);
    expect(h.server.shifts.has('s-f')).toBe(true);
    expect(Date.parse(h.server.orders.get('o-f1')?.data.ordered_at ?? '')).toBe(
      T0 - 2 * DAY_MS,
    );
    expect(h.violations).toEqual([]);
  });
});
describe('runPeriodSync, after a good finish', () => {
  it('runs accounting work and a failure of it never changes the result', async () => {
    const h = harness();
    const logs: string[] = [];
    let calls = 0;
    const result = await run(h, {
      logger: (line) => logs.push(line),
      accountingDb: {
        getNextWork: async () => {
          calls += 1;
          throw new SupabaseRpcError('http', 500, 'XX000');
        },
        runAccountingWork: async () => {
          throw new Error('not expected');
        },
        recordAccountingCallFailure: async () => 'recorded',
        recordAccountingRecomputeTimeout: async () => 'recorded',
        recoverAccountingAttempt: async () => 'absent',
      },
    });
    expect(calls).toBeGreaterThan(0);
    expect(result.complete).toBe(true);
    expect(logs.some((line) => line.startsWith('accounting drain'))).toBe(true);
    expect(h.server.runs[0]?.status).toBe('ok');
  });

  it('does not run accounting work after a failed run', async () => {
    const h = harness();
    let calls = 0;
    const inner = h.server.db();
    const error = await run(h, {
      db: {
        ...inner,
        applyScope: async () => {
          throw new SupabaseRpcError('http', 400, '22023');
        },
      },
      accountingDb: {
        getNextWork: async () => {
          calls += 1;
          return { status: 'empty', head: null };
        },
        runAccountingWork: async () => {
          throw new Error('not expected');
        },
        recordAccountingCallFailure: async () => 'recorded',
        recordAccountingRecomputeTimeout: async () => 'recorded',
        recoverAccountingAttempt: async () => 'absent',
      },
    }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(SupabaseRpcError);
    expect(calls).toBe(0);
  });
});

describe('runPeriodSync, a POS that does not answer', () => {
  it('fails the request after the time limit and ends the run as failed', async () => {
    const h = harness();
    const inner = createFakePos(h.world).firestore;
    const error = await runPeriodSync({
      full: false,
      db: h.server.db(),
      sleep: async () => undefined,
      posTimeoutMs: 20,
      firestore: {
        ...inner,
        queryOrders: () => new Promise(() => undefined),
      },
    }).catch((e: unknown) => e);
    expect(safeErrorMessage(error)).toBe('POS request timed out');
    expect(h.server.runs[0]?.status).toBe('failed');
  });
});

describe('runPeriodSync, order read helpers', () => {
  it('compares to the mapper, not to its own result', () => {
    const world = standardWorld();
    expect(expectedOrder(world, 'o-a1').total).toBe('10.00');
    expect([...world.orders.keys()].sort(compareId)).toContain('o-ancient');
    closeShift(world, 's-d', T0 + 19 * DAY_MS + 9 * HOUR_MS);
    expect(world.shifts.get('s-d')?.isActive).toBe(false);
  });
});
