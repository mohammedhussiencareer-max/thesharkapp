import { describe, expect, it } from 'vitest';
import { compareId } from './hash.ts';
import {
  addOrder,
  addShift,
  addTx,
  closeShift,
  createFakePos,
  DAY_MS,
  differenceFromPos,
  emptyWorld,
  FakeServer,
  FaultyDb,
  HOUR_MS,
  iso,
  stamp,
  T0,
  type Fault,
  type FakeWorld,
  type ServerCall,
} from './period-test-kit.ts';
import { runPeriodSync, type PeriodResult } from './run-period.ts';

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

const CALLS: readonly ServerCall[] = [
  'start',
  'unknown',
  'page',
  'disappeared',
  'scope',
  'finish',
];

function int(rng: () => number, low: number, high: number): number {
  return low + Math.floor(rng() * (high - low + 1));
}

function pick<T>(rng: () => number, items: readonly T[]): T | undefined {
  return items[Math.floor(rng() * items.length)];
}

type Counter = { n: number };

function randomWorld(rng: () => number, serial: Counter): FakeWorld {
  const world = emptyWorld();
  const shiftCount = int(rng, 8, 24);
  for (let i = 0; i < shiftCount; i += 1) {
    const open = T0 + int(rng, -10, 49) * DAY_MS + int(rng, 0, 12) * HOUR_MS;
    const isOpen = i >= shiftCount - int(rng, 1, 3);
    const id = `s-${(serial.n += 1)}`;
    addShift(world, id, open, isOpen ? null : open + int(rng, 3, 12) * HOUR_MS);
    const orders = rng() < 0.15 ? 0 : int(rng, 1, 6);
    for (let k = 0; k < orders; k += 1) {
      addOrder(
        world,
        `o-${(serial.n += 1)}`,
        id,
        open + int(rng, 0, 3) * HOUR_MS + k * 60_000,
        int(rng, 5, 90),
      );
    }
  }
  const orderIds = [...world.orders.keys()].sort(compareId);
  for (const shift of [...world.shifts.values()]) {
    const refunds = rng() < 0.3 ? int(rng, 1, 2) : 0;
    for (let k = 0; k < refunds; k += 1) {
      addTx(world, {
        txId: `tx-${(serial.n += 1)}`,
        shiftId: shift.id,
        type: 3,
        amount: int(rng, 1, 40),
        orderId:
          rng() < 0.8 ? (pick(rng, orderIds) ?? null) : `o-ghost-${serial.n}`,
        timestampMs: Date.parse(shift.openingTime) + 30 * 60_000,
      });
    }
    if (rng() < 0.4) {
      addTx(world, {
        txId: `tx-${(serial.n += 1)}`,
        shiftId: shift.id,
        type: int(rng, 0, 2),
        amount: int(rng, 1, 90),
        orderId: null,
        timestampMs: Date.parse(shift.openingTime) + 45 * 60_000,
      });
    }
  }
  return world;
}

const KINDS = [
  'newOrder',
  'lateOrder',
  'changeOrder',
  'moveTime',
  'deleteOrder',
  'moveToOtherShift',
  'refund',
  'close',
  'newShift',
  'deleteShift',
] as const;

// Every change obeys the rule of the POS: a closed shift gets no new, changed
// or deleted orders, and no new transactions.
function change(
  rng: () => number,
  world: FakeWorld,
  serial: Counter,
  clockMs: number,
): string {
  const kind = pick(rng, KINDS);
  const open = [...world.shifts.values()]
    .filter((s) => s.isActive)
    .sort((a, b) => compareId(a.id, b.id));
  const openIds = new Set(open.map((s) => s.id));
  const editable = [...world.orders.values()]
    .filter((o) => openIds.has(o.shiftId))
    .sort((a, b) => compareId(a.id, b.id));
  const shift = pick(rng, open);
  const order = pick(rng, editable);
  const latest = clockMs + DAY_MS;
  if (kind === 'newShift') {
    addShift(
      world,
      `s-${(serial.n += 1)}`,
      latest - int(rng, 2, 20) * HOUR_MS,
      null,
    );
  } else if (kind === 'newOrder' && shift !== undefined) {
    addOrder(
      world,
      `o-${(serial.n += 1)}`,
      shift.id,
      Math.max(
        Date.parse(shift.openingTime),
        latest - int(rng, 1, 30) * HOUR_MS,
      ),
      int(rng, 5, 90),
    );
  } else if (kind === 'lateOrder' && shift !== undefined) {
    // An order with an old time reaches an open shift.
    addOrder(
      world,
      `o-${(serial.n += 1)}`,
      shift.id,
      T0 + int(rng, -8, 40) * DAY_MS,
      int(rng, 5, 90),
    );
  } else if (kind === 'close' && shift !== undefined) {
    closeShift(
      world,
      shift.id,
      Math.min(
        latest,
        Date.parse(shift.openingTime) + int(rng, 3, 12) * HOUR_MS,
      ),
    );
  } else if (kind === 'refund' && shift !== undefined) {
    const known = [...world.orders.keys()].sort(compareId);
    addTx(world, {
      txId: `tx-${(serial.n += 1)}`,
      shiftId: shift.id,
      type: 3,
      amount: int(rng, 1, 40),
      orderId: rng() < 0.7 ? (pick(rng, known) ?? null) : `o-ghost-${serial.n}`,
      timestampMs: Date.parse(shift.openingTime) + 60_000,
    });
  } else if (kind === 'deleteShift' && shift !== undefined) {
    for (const [id, o] of [...world.orders.entries()]) {
      if (o.shiftId === shift.id) world.orders.delete(id);
    }
    world.transactions.delete(shift.id);
    world.shifts.delete(shift.id);
  } else if (order !== undefined) {
    if (kind === 'changeOrder') {
      world.orders.set(order.id, {
        ...order,
        total: order.total + 1,
        updateTime: stamp(world),
      });
    } else if (kind === 'moveTime') {
      world.orders.set(order.id, {
        ...order,
        timestamp: iso(T0 + int(rng, -8, 49) * DAY_MS),
        updateTime: stamp(world),
      });
    } else if (kind === 'deleteOrder') {
      world.orders.delete(order.id);
    } else if (kind === 'moveToOtherShift') {
      const target = pick(
        rng,
        open.filter((s) => s.id !== order.shiftId),
      );
      if (target !== undefined) {
        world.orders.set(order.id, {
          ...order,
          shiftId: target.id,
          updateTime: stamp(world),
        });
      }
    }
  }
  return kind ?? 'none';
}

type Tally = {
  runs: number;
  marked: number;
  crashed: number;
  lostOnce: number;
  failed: number;
  changes: Record<string, number>;
  movedOutOfFrom: number;
  confirmedMissing: number;
};

describe('seeded random runs with crashes, lost replies and changes of the POS', () => {
  it('whenever the server marks a run complete, the mirror equals the POS, for 240 worlds', async () => {
    const tally: Tally = {
      runs: 0,
      marked: 0,
      crashed: 0,
      lostOnce: 0,
      failed: 0,
      changes: {},
      movedOutOfFrom: 0,
      confirmedMissing: 0,
    };
    for (let trial = 0; trial < 240; trial += 1) {
      const seed = 0x1216_2026 + trial * 7919;
      const rng = mulberry32(seed);
      const serial: Counter = { n: 0 };
      const world = randomWorld(rng, serial);
      const server = new FakeServer();
      server.clock = T0 + 50 * DAY_MS;
      server.historyStart = rng() < 0.9 ? T0 : null;
      const violations: string[] = [];
      server.afterCall = () => {
        const broken = server.brokenRule(world);
        if (broken !== null) violations.push(broken);
      };
      const checked = new Set<number>();
      const pageLimits = {
        orders: int(rng, 1, 8),
        shifts: int(rng, 1, 4),
        transactions: int(rng, 1, 20),
      };

      const rounds = int(rng, 3, 6);
      for (let round = 0; round < rounds; round += 1) {
        if (round > 0) {
          for (let k = int(rng, 0, 5); k > 0; k -= 1) {
            const kind = change(rng, world, serial, server.clock);
            tally.changes[kind] = (tally.changes[kind] ?? 0) + 1;
          }
        }
        const last = round === rounds - 1;
        const roll = last ? 1 : rng();
        let fault: ((index: number, name: ServerCall) => Fault | null) | null =
          null;
        if (roll < 0.2) {
          const point = int(rng, 1, 16);
          const kind: Fault = rng() < 0.5 ? 'die-before' : 'die-after';
          fault = (index) => (index === point ? kind : null);
          tally.crashed += 1;
        } else if (roll < 0.45) {
          const point = int(rng, 1, 16);
          const kind: Fault = rng() < 0.5 ? 'lost-reply' : 'lost-request';
          fault = (index) => (index === point ? kind : null);
          tally.lostOnce += 1;
        } else if (roll < 0.5) {
          const name = pick(rng, CALLS) ?? 'page';
          fault = (_index, call) => (call === name ? 'lost-reply' : null);
        }
        const db =
          fault === null ? server.db() : new FaultyDb(server.db(), fault);
        tally.runs += 1;
        let result: PeriodResult | undefined;
        try {
          result = await runPeriodSync({
            full: rng() < 0.1,
            firestore: createFakePos(world).firestore,
            db,
            sleep: async () => undefined,
            pageLimits,
          });
        } catch {
          tally.failed += 1;
        }
        // The server decides what is complete. Every run that it marked
        // since the last look must match the POS, which has not changed.
        for (const run of server.runs) {
          if (server.marks.has(run.id) && !checked.has(run.id)) {
            checked.add(run.id);
            tally.marked += 1;
            const difference = differenceFromPos(server, world, run.from);
            expect(difference, `seed ${seed} run ${run.id}`).toBeNull();
          }
        }
        if (result?.complete === true) {
          expect(server.marks.has(result.runId), `seed ${seed}`).toBe(true);
        }
        server.clock += int(rng, 90, 6 * 3600) * 1000;
      }
      expect(violations, `seed ${seed}`).toEqual([]);
      tally.confirmedMissing += [...server.orders.values()].filter(
        (o) => o.missing,
      ).length;
      tally.movedOutOfFrom += [...server.orders.values()].filter(
        (o) => !o.missing && Date.parse(o.data.ordered_at) < T0,
      ).length;
    }
    // The generator has to reach the cases that it is for.
    expect(tally.runs).toBeGreaterThan(700);
    expect(tally.marked).toBeGreaterThan(250);
    expect(tally.crashed).toBeGreaterThan(80);
    expect(tally.lostOnce).toBeGreaterThan(80);
    expect(tally.failed).toBeGreaterThan(40);
    expect(tally.confirmedMissing).toBeGreaterThan(50);
    for (const kind of [
      'newOrder',
      'lateOrder',
      'changeOrder',
      'moveTime',
      'deleteOrder',
      'moveToOtherShift',
      'refund',
      'close',
      'newShift',
      'deleteShift',
    ]) {
      expect(tally.changes[kind] ?? 0, kind).toBeGreaterThan(20);
    }
  }, 120_000);
});
