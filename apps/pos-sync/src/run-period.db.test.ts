// The period sync against a real local Supabase database, with the fake POS.
//
// Skipped unless both variables are set:
//   POS_SYNC_LOCAL_URL         http://127.0.0.1:<api port> of a local project
//   POS_SYNC_LOCAL_DB_CONTAINER  the name of its database container
// The test commits rows, and it needs a database with no sync run: run
// `pnpm db:reset` first. It pins the database clock for a moment and puts it
// back. It never reads the real POS or any remote host.
import { execFileSync } from 'node:child_process';
import { describe, expect, it } from 'vitest';
import { compareId } from './hash.ts';
import { localServiceRoleKey } from './local-supabase.ts';
import {
  addOrder,
  addShift,
  addTx,
  createFakePos,
  DAY_MS,
  emptyWorld,
  expectedOrder,
  expectedShift,
  FaultyDb,
  HOUR_MS,
  type FakeWorld,
} from './period-test-kit.ts';
import { runPeriodSync, type PeriodResult } from './run-period.ts';
import { createSupabaseDb, type PeriodDb } from './supabase-write.ts';

const url = process.env.POS_SYNC_LOCAL_URL;
const container = process.env.POS_SYNC_LOCAL_DB_CONTAINER;
const enabled = url !== undefined && url !== '' && container !== undefined;

function sql(statement: string): string {
  if (container === undefined || !/^supabase_db_[\w-]+$/.test(container)) {
    throw new Error('POS_SYNC_LOCAL_DB_CONTAINER is not a Supabase database');
  }
  return execFileSync(
    'docker',
    [
      'exec',
      '-i',
      '-e',
      'PGCLIENTENCODING=UTF8',
      container,
      'psql',
      '-U',
      'postgres',
      '-d',
      'postgres',
      '-v',
      'ON_ERROR_STOP=1',
      '-X',
      '-q',
      '-A',
      '-t',
      '-c',
      statement,
    ],
    { encoding: 'utf8' },
  ).trim();
}

function rows<T>(statement: string): T[] {
  return JSON.parse(sql(statement)) as T[];
}

type MirrorShift = { id: string; active: boolean; tx: number };
type MirrorOrder = {
  id: string;
  shift: string;
  total: string;
  missing: boolean;
};
type MirrorRun = { id: number; status: string; error: string | null };

function mirror(): {
  shifts: MirrorShift[];
  orders: MirrorOrder[];
  runs: MirrorRun[];
} {
  return {
    shifts: rows<MirrorShift>(
      `select coalesce(json_agg(json_build_object('id', s.id, 'active', s.is_active, 'tx', (select count(*) from app.pos_shift_transactions t where t.shift_id = s.id)) order by s.id), '[]') from app.pos_shifts s`,
    ),
    orders: rows<MirrorOrder>(
      `select coalesce(json_agg(json_build_object('id', id, 'shift', shift_id, 'total', total::text, 'missing', missing_from_pos) order by id), '[]') from app.pos_orders`,
    ),
    runs: rows<MirrorRun>(
      `select coalesce(json_agg(json_build_object('id', id, 'status', status, 'error', error) order by id), '[]') from app.pos_sync_runs`,
    ),
  };
}

// What a perfect run leaves for the shifts and orders of `world` that the
// server's period covers.
function expectedMirror(
  world: FakeWorld,
  fromMs: number,
): {
  shifts: MirrorShift[];
  orders: MirrorOrder[];
} {
  const shifts = [...world.shifts.values()]
    .filter((s) => Date.parse(s.openingTime) >= fromMs || s.isActive)
    .map((s) => expectedShift(world, s.id))
    .map((s) => ({
      id: s.id,
      active: s.is_active,
      tx: s.transactions.length,
    }))
    .sort((a, b) => compareId(a.id, b.id));
  const orders = [...world.orders.values()]
    .filter((o) => Date.parse(o.timestamp) >= fromMs)
    .map((o) => expectedOrder(world, o.id))
    .map((o) => ({
      id: o.id,
      shift: o.shift_id,
      total: o.total,
      missing: false,
    }))
    .sort((a, b) => compareId(a.id, b.id));
  return { shifts, orders };
}

function buildWorld(historyMs: number, nowMs: number): FakeWorld {
  const world = emptyWorld();
  const first = historyMs + DAY_MS;
  for (let i = 0; i < 8; i += 1) {
    const open = first + i * 2 * DAY_MS;
    const id = `dbt-s-${i}`;
    const isLast = i === 7;
    addShift(world, id, open, isLast ? null : open + 9 * HOUR_MS);
    for (let k = 0; k < 4; k += 1) {
      addOrder(world, `dbt-o-${i}-${k}`, id, open + (k + 1) * HOUR_MS, 10 + k);
    }
    addTx(world, {
      txId: `dbt-tx-${i}-0`,
      shiftId: id,
      type: 0,
      amount: 40,
      orderId: null,
      timestampMs: open + HOUR_MS,
    });
  }
  // A refund in the first shift of an order that belongs to a later shift,
  // and a refund of an order that the POS no longer has.
  addTx(world, {
    txId: 'dbt-tx-ref-1',
    shiftId: 'dbt-s-0',
    type: 3,
    amount: 3,
    orderId: 'dbt-o-5-1',
    timestampMs: first + 5 * HOUR_MS,
  });
  addTx(world, {
    txId: 'dbt-tx-ref-2',
    shiftId: 'dbt-s-1',
    type: 3,
    amount: 2,
    orderId: 'dbt-o-ghost',
    timestampMs: first + 2 * DAY_MS + 5 * HOUR_MS,
  });
  // A big shift: more orders than one page holds.
  const bigOpen = Math.min(nowMs - 30 * HOUR_MS, first + 20 * DAY_MS);
  addShift(world, 'dbt-s-big', bigOpen, bigOpen + 6 * HOUR_MS);
  for (let k = 0; k < 230; k += 1) {
    addOrder(
      world,
      `dbt-o-big-${String(k).padStart(3, '0')}`,
      'dbt-s-big',
      bigOpen + k * 1000,
      5,
    );
  }
  return world;
}

function periodRun(
  world: FakeWorld,
  db: PeriodDb,
  extra: Partial<Parameters<typeof runPeriodSync>[0]> = {},
): Promise<PeriodResult> {
  return runPeriodSync({
    full: false,
    firestore: createFakePos(world).firestore,
    db,
    sleep: async () => undefined,
    ...extra,
  });
}

describe.skipIf(!enabled)('the period sync against a local database', () => {
  it('runs in full, repeats after a lost reply, and starts over after a dead run', async () => {
    if (url === undefined || /:(554|543)\d\d(\/|$)/.test(url)) {
      throw new Error(
        'POS_SYNC_LOCAL_URL names a database that this test must not use',
      );
    }
    const db = createSupabaseDb(url, localServiceRoleKey);
    expect(
      sql('select count(*) from app.pos_sync_runs'),
      'reset the database first (pnpm db:reset)',
    ).toBe('0');

    sql(
      `insert into app.inventory_activation (id, stock_started_at, request_id, opening_manifest_hash) values (1, pg_catalog.date_trunc('day', pg_catalog.now()) - interval '20 days', gen_random_uuid(), repeat('0', 32)) on conflict do nothing`,
    );
    const historyMs = Number(
      sql(
        `select (extract(epoch from app.pos_sync_history_start()) * 1000)::bigint`,
      ),
    );
    const world = buildWorld(historyMs, Date.now());
    const wanted = expectedMirror(world, historyMs);
    const checkMirror = (): void => {
      const now = mirror();
      expect(
        now.shifts.filter((s) => wanted.shifts.some((w) => w.id === s.id)),
      ).toEqual(wanted.shifts);
      expect(now.orders).toEqual(wanted.orders);
    };

    // 1. A full run: two pages for the big shift, a refund of a later order, a
    //    refund of an order that is gone, accounting work afterwards.
    const first = await periodRun(world, db, { accountingDb: db });
    expect(first.complete).toBe(true);
    expect(first.pages).toBeGreaterThanOrEqual(2);
    expect(first.counts.read).toBe(wanted.orders.length);
    expect(Date.parse(first.from)).toBe(historyMs);
    checkMirror();
    expect(mirror().runs.map((r) => r.status)).toEqual(['ok']);

    // 2. A lost reply at every kind of call: the same call is sent again and
    //    the run still ends complete.
    const seen = new Set<string>();
    const lostOnce = new FaultyDb(db, (_index, name) => {
      if (seen.has(name)) return null;
      seen.add(name);
      return name === 'page' ||
        name === 'scope' ||
        name === 'finish' ||
        name === 'start'
        ? 'lost-reply'
        : null;
    });
    const second = await periodRun(world, lostOnce);
    expect(second.complete).toBe(true);
    expect(second.counts.inserted).toBe(0);
    expect(lostOnce.sent.filter((n) => n === 'finish')).toHaveLength(2);
    expect(lostOnce.sent.filter((n) => n === 'scope')).toHaveLength(2);
    checkMirror();

    // 3. A new shift with three orders, sent one order to a page. The program
    //    dies before the last page. The mirror holds two orders, not the shift.
    const open = historyMs + 17 * DAY_MS;
    addShift(world, 'dbt-s-new', open, open + 5 * HOUR_MS);
    for (let k = 0; k < 3; k += 1) {
      addOrder(
        world,
        `dbt-o-new-${k}`,
        'dbt-s-new',
        open + (k + 1) * HOUR_MS,
        8,
      );
    }
    addTx(world, {
      txId: 'dbt-tx-new-ref',
      shiftId: 'dbt-s-new',
      type: 3,
      amount: 1,
      orderId: 'dbt-o-new-2',
      timestampMs: open + 4 * HOUR_MS,
    });
    // One order for each page: the last page holds the last order and the
    // shift, and the program dies right before it.
    let pagesSeen = 0;
    const dying = new FaultyDb(db, (_index, name) => {
      if (name !== 'page') return null;
      pagesSeen += 1;
      return pagesSeen === world.orders.size ? 'die-before' : null;
    });
    await expect(
      periodRun(world, dying, {
        pageLimits: { orders: 1, shifts: 20, transactions: 1000 },
      }),
    ).rejects.toBeDefined();
    const partial = mirror();
    expect(partial.orders.map((o) => o.id)).toContain('dbt-o-new-0');
    expect(partial.orders.map((o) => o.id)).toContain('dbt-o-new-1');
    expect(partial.orders.map((o) => o.id)).not.toContain('dbt-o-new-2');
    expect(partial.shifts.map((s) => s.id)).not.toContain('dbt-s-new');
    expect(partial.runs.at(-1)?.status).toBe('running');

    // 4. The lease of the dead run has not passed: another press is refused.
    await expect(periodRun(world, db)).rejects.toThrow(
      /another POS sync is running/,
    );

    // 5. After the lease: the next press takes over and ends the same as a
    //    run that never died.
    sql(
      `update app.pos_sync_clock set pinned_at = pg_catalog.now() + interval '3 minutes'`,
    );
    try {
      const third = await periodRun(world, db);
      expect(third.complete).toBe(true);
    } finally {
      sql(`update app.pos_sync_clock set pinned_at = null`);
    }
    const wantedNow = expectedMirror(world, historyMs);
    const finalMirror = mirror();
    expect(
      finalMirror.shifts.filter((s) =>
        wantedNow.shifts.some((w) => w.id === s.id),
      ),
    ).toEqual(wantedNow.shifts);
    expect(finalMirror.orders).toEqual(wantedNow.orders);
    expect(finalMirror.runs.map((r) => [r.status, r.error])).toEqual([
      ['ok', null],
      ['ok', null],
      ['failed', 'abandoned'],
      ['ok', null],
    ]);
  }, 120_000);
});
