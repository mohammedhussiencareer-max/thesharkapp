/* eslint-disable @typescript-eslint/require-await */
// Shared fakes for the period sync tests: a fake POS (Firestore REST) and a
// fake database that follows the contract of
// supabase/migrations/20261216090000_pos_sync_period.sql. Synthetic data only.
import { compareId } from './hash.ts';
import {
  mapOrderDocument,
  mapShiftDocument,
  mapShiftTransactions,
} from './mapper.ts';
import type { FirestoreRestDocument, PosFirestore } from './pos-firestore.ts';
import { REFUND_TX_TYPE } from './read-period.ts';
import {
  PosSyncError,
  SupabaseRpcError,
  SyncDiagnostic,
} from './safe-error.ts';
import type {
  PeriodDb,
  PeriodFinish,
  PeriodPageResult,
  PeriodStart,
} from './supabase-write.ts';
import type { IngestCounts, PosOrderIngest, PosShiftIngest } from './types.ts';

export const SECOND_MS = 1000;
export const HOUR_MS = 3_600_000;
export const DAY_MS = 86_400_000;
export const T0 = Date.parse('2026-11-01T00:00:00.000Z');

export function iso(ms: number): string {
  return new Date(ms).toISOString();
}

// ---------------------------------------------------------------------------
// Fake POS
// ---------------------------------------------------------------------------

export const DESCRIPTION_MARKER = 'SYNTHETIC-DESCRIPTION-7f3a';
const DOC = 'projects/thesharkrestaurant/databases/(default)/documents';

export type FakeShift = {
  id: string;
  openingTime: string;
  closingTime: string | null;
  isActive: boolean;
  updateTime: string;
};

export type FakeOrder = {
  id: string;
  shiftId: string;
  timestamp: string;
  updateTime: string;
  total: number;
};

export type FakeTx = {
  txId: string;
  shiftId: string;
  type: number;
  amount: number;
  timestamp: string;
  orderId: string | null;
};

export type FakeWorld = {
  shifts: Map<string, FakeShift>;
  orders: Map<string, FakeOrder>;
  transactions: Map<string, FakeTx[]>;
  tick: number;
};

export function emptyWorld(): FakeWorld {
  return {
    shifts: new Map(),
    orders: new Map(),
    transactions: new Map(),
    tick: 0,
  };
}

// A new update time, later than every earlier one.
export function stamp(world: FakeWorld): string {
  world.tick += 1;
  return iso(T0 + world.tick * SECOND_MS);
}

export function addShift(
  world: FakeWorld,
  id: string,
  openMs: number,
  closeMs: number | null,
): FakeShift {
  const shift: FakeShift = {
    id,
    openingTime: iso(openMs),
    closingTime: closeMs === null ? null : iso(closeMs),
    isActive: closeMs === null,
    updateTime: stamp(world),
  };
  world.shifts.set(id, shift);
  return shift;
}

export function addOrder(
  world: FakeWorld,
  id: string,
  shiftId: string,
  timestampMs: number,
  total = 10,
): FakeOrder {
  const order: FakeOrder = {
    id,
    shiftId,
    timestamp: iso(timestampMs),
    updateTime: stamp(world),
    total,
  };
  world.orders.set(id, order);
  return order;
}

export function addTx(
  world: FakeWorld,
  tx: Omit<FakeTx, 'timestamp'> & { timestampMs: number },
): void {
  const list = world.transactions.get(tx.shiftId) ?? [];
  list.push({
    txId: tx.txId,
    shiftId: tx.shiftId,
    type: tx.type,
    amount: tx.amount,
    orderId: tx.orderId,
    timestamp: iso(tx.timestampMs),
  });
  world.transactions.set(tx.shiftId, list);
}

export function closeShift(
  world: FakeWorld,
  id: string,
  closeMs: number,
): void {
  const shift = world.shifts.get(id);
  if (shift === undefined) {
    throw new Error('unknown shift');
  }
  world.shifts.set(id, {
    ...shift,
    isActive: false,
    closingTime: iso(closeMs),
    updateTime: stamp(world),
  });
}

export function toShiftDoc(shift: FakeShift): FirestoreRestDocument {
  return {
    name: `${DOC}/custody_shifts/${shift.id}`,
    updateTime: shift.updateTime,
    fields: {
      id: { stringValue: shift.id },
      opening_time: { timestampValue: shift.openingTime },
      closingTime:
        shift.closingTime === null
          ? { nullValue: null }
          : { timestampValue: shift.closingTime },
      isActive: { booleanValue: shift.isActive },
    },
  };
}

export function toOrderDoc(order: FakeOrder): FirestoreRestDocument {
  return {
    name: `${DOC}/orders/${order.id}`,
    updateTime: order.updateTime,
    fields: {
      status: { stringValue: 'complete' },
      shiftId: { stringValue: order.shiftId },
      timestamp: { timestampValue: order.timestamp },
      subtotalAmount: { doubleValue: order.total },
      discountAmount: { integerValue: '0' },
      taxTotalAmount: { integerValue: '0' },
      serviceTaxAmount: { integerValue: '0' },
      totalAmount: { doubleValue: order.total },
    },
  };
}

function toTxDoc(tx: FakeTx): FirestoreRestDocument {
  const fields: Record<string, unknown> = {
    type: { integerValue: String(tx.type) },
    amount: { doubleValue: tx.amount },
    timestamp: { timestampValue: tx.timestamp },
    // The program never reads this field; tests look for it in every output.
    description: { stringValue: DESCRIPTION_MARKER },
  };
  if (tx.orderId !== null) {
    fields.orderId = { stringValue: tx.orderId };
  }
  return {
    name: `${DOC}/custody_shifts/${tx.shiftId}/transactions/${tx.txId}`,
    fields,
  };
}

function utf8Compare(left: string, right: string): number {
  return Buffer.compare(Buffer.from(left, 'utf8'), Buffer.from(right, 'utf8'));
}

type StructuredQuery = {
  from: [{ collectionId: 'orders' | 'custody_shifts' }];
  select: { fields: Array<{ fieldPath: string }> };
  where?: {
    compositeFilter?: {
      filters: Array<{
        fieldFilter: { value: { timestampValue?: string } };
      }>;
    };
    fieldFilter?: {
      field: { fieldPath: string };
      op: string;
      value: { timestampValue?: string; stringValue?: string };
    };
  };
  startAt?: { values: [{ referenceValue: string }] };
  limit: number;
};

export type PosOp = 'getShift' | 'getOrder' | 'listShiftTransactions' | 'query';

export type FakePos = {
  firestore: PosFirestore;
  requests: () => number;
};

// Answers the queries of `readPeriod` and `resolveDisappeared` from `world`.
// `beforeRequest` runs before each request and may change the world, the way
// the POS changes while a program reads it.
export function createFakePos(
  world: FakeWorld,
  beforeRequest?: (n: number, op: PosOp, detail: string) => void,
): FakePos {
  let count = 0;
  const record = (op: PosOp, detail: string): void => {
    count += 1;
    beforeRequest?.(count, op, detail);
  };
  const firestore: PosFirestore = {
    async list() {
      throw new Error('list is not used by the period sync');
    },
    async getShift(id) {
      record('getShift', id);
      const shift = world.shifts.get(id);
      return shift === undefined ? null : toShiftDoc(shift);
    },
    async getOrder(id) {
      record('getOrder', id);
      const order = world.orders.get(id);
      return order === undefined ? null : toOrderDoc(order);
    },
    async listShiftTransactions(shiftId, query) {
      record('listShiftTransactions', `${shiftId}:${query.pageToken ?? '0'}`);
      const all = [...(world.transactions.get(shiftId) ?? [])].sort((a, b) =>
        compareId(a.txId, b.txId),
      );
      const offset =
        query.pageToken === undefined ? 0 : Number(query.pageToken);
      const slice = all.slice(offset, offset + query.pageSize);
      const next = offset + slice.length;
      return {
        documents: slice.map(toTxDoc),
        nextPageToken: next < all.length ? String(next) : undefined,
      };
    },
    async queryOrders(body) {
      const sq = (body as { structuredQuery: StructuredQuery }).structuredQuery;
      const collection = sq.from[0].collectionId;
      const isProbe =
        sq.select.fields.length === 1 &&
        sq.select.fields[0]?.fieldPath === '__name__';
      const composite = sq.where?.compositeFilter;
      const ff = sq.where?.fieldFilter;
      const ms = (value: string | undefined): number => Date.parse(value ?? '');

      if (collection === 'custody_shifts') {
        if (composite !== undefined) {
          const [startF, endF] = composite.filters;
          const start = ms(startF?.fieldFilter.value.timestampValue);
          const end = ms(endF?.fieldFilter.value.timestampValue);
          record('query', 'shiftsRange');
          return [...world.shifts.values()]
            .filter(
              (s) => ms(s.openingTime) >= start && ms(s.openingTime) < end,
            )
            .sort(
              (a, b) =>
                ms(a.openingTime) - ms(b.openingTime) || compareId(a.id, b.id),
            )
            .slice(0, sq.limit)
            .map(toShiftDoc);
        }
        if (ff?.op === 'GREATER_THAN_OR_EQUAL' && isProbe) {
          const start = ms(ff.value.timestampValue);
          record('query', 'shiftsProbe');
          return [...world.shifts.values()]
            .filter((s) => ms(s.openingTime) >= start)
            .sort((a, b) => compareId(a.id, b.id))
            .slice(0, sq.limit)
            .map((s) => ({ name: `${DOC}/custody_shifts/${s.id}` }));
        }
        if (ff?.op === 'LESS_THAN') {
          const before = ms(ff.value.timestampValue);
          record('query', 'shiftsBefore');
          return [...world.shifts.values()]
            .filter((s) => ms(s.openingTime) < before)
            .sort(
              (a, b) =>
                ms(b.openingTime) - ms(a.openingTime) || compareId(b.id, a.id),
            )
            .slice(0, sq.limit)
            .map(toShiftDoc);
        }
        throw new Error('unexpected custody_shifts query');
      }

      if (composite !== undefined) {
        const [startF, endF] = composite.filters;
        const start = ms(startF?.fieldFilter.value.timestampValue);
        const end = ms(endF?.fieldFilter.value.timestampValue);
        record('query', 'ordersRange');
        return [...world.orders.values()]
          .filter((o) => ms(o.timestamp) >= start && ms(o.timestamp) < end)
          .sort(
            (a, b) =>
              ms(a.timestamp) - ms(b.timestamp) || compareId(a.id, b.id),
          )
          .slice(0, sq.limit)
          .map(toOrderDoc);
      }
      if (ff?.op === 'GREATER_THAN_OR_EQUAL' && isProbe) {
        const start = ms(ff.value.timestampValue);
        record('query', 'ordersProbe');
        return [...world.orders.values()]
          .filter((o) => ms(o.timestamp) >= start)
          .sort((a, b) => compareId(a.id, b.id))
          .slice(0, sq.limit)
          .map((o) => ({ name: `${DOC}/orders/${o.id}` }));
      }
      if (ff?.op === 'EQUAL' && ff.field.fieldPath === 'shiftId') {
        const shiftId = ff.value.stringValue ?? '';
        const cursor = sq.startAt?.values[0].referenceValue;
        record('query', `ordersByShift:${shiftId}`);
        return [...world.orders.values()]
          .filter((o) => o.shiftId === shiftId)
          .map(toOrderDoc)
          .sort((a, b) => utf8Compare(a.name, b.name))
          .filter((doc) =>
            cursor === undefined ? true : utf8Compare(doc.name, cursor) > 0,
          )
          .slice(0, sq.limit);
      }
      throw new Error('unexpected orders query');
    },
  };
  return { firestore, requests: () => count };
}

// What the mapper makes of the POS data: the rows a perfect run would store.
export function expectedShift(world: FakeWorld, id: string): PosShiftIngest {
  const shift = world.shifts.get(id);
  if (shift === undefined) {
    throw new Error('unknown shift');
  }
  const docs = (world.transactions.get(id) ?? []).map(toTxDoc);
  return {
    ...mapShiftDocument(toShiftDoc(shift)),
    transactions: mapShiftTransactions(id, docs),
  };
}

export function expectedOrder(world: FakeWorld, id: string): PosOrderIngest {
  const order = world.orders.get(id);
  if (order === undefined) {
    throw new Error('unknown order');
  }
  return mapOrderDocument(toOrderDoc(order));
}

// ---------------------------------------------------------------------------
// Fake database
// ---------------------------------------------------------------------------

const LEASE_MS = 60_000;

type Run = {
  id: number;
  clientStartId: string;
  status: 'running' | 'ok' | 'failed';
  full: boolean;
  startedAt: number;
  finishedAt: number | null;
  leaseUntil: number;
  from: number;
  scanEnd: number;
  presentedShifts: Set<string>;
  orderIds: Set<string>;
  scopeApplied: boolean;
  confirmed: string[] | null;
  missingShifts: string[] | null;
  scopeResult: IngestCounts | null;
};

type MirrorOrder = {
  data: PosOrderIngest;
  missing: boolean;
  lastSyncedAt: number;
};

export type Snapshot = {
  shifts: PosShiftIngest[];
  orders: Array<{ data: PosOrderIngest; missing: boolean }>;
};

function refuse(): SupabaseRpcError {
  return new SupabaseRpcError('http', 400, '22023');
}

function network(): SupabaseRpcError {
  return new SupabaseRpcError('network');
}

export type ServerCall =
  | 'start'
  | 'heartbeat'
  | 'page'
  | 'unknown'
  | 'disappeared'
  | 'scope'
  | 'finish';

export class FakeServer {
  // The server clock. A test moves it; nothing else does.
  clock = T0 + 20 * DAY_MS;
  // The history start of an activated database; null before activation.
  historyStart: number | null = T0;
  runs: Run[] = [];
  marks = new Set<number>();
  shifts = new Map<string, PosShiftIngest>();
  orders = new Map<string, MirrorOrder>();
  // Every call that reached the server, in order, with the run it named.
  calls: Array<{ call: ServerCall; runId: number | null }> = [];
  // Runs after every call that reached the server, also a refused one.
  afterCall: (call: ServerCall) => void = () => undefined;
  // Runs before the call is handled: a test may change the server here.
  beforeCall: (call: ServerCall, runId: number | null) => void = () =>
    undefined;

  db(): PeriodDb {
    const reach = async <T>(
      call: ServerCall,
      runId: number | null,
      handler: () => T,
    ): Promise<T> => {
      try {
        this.beforeCall(call, runId);
        this.calls.push({ call, runId });
        return handler();
      } finally {
        this.afterCall(call);
      }
    };
    return {
      startPeriod: (id, full) =>
        reach('start', null, () => this.start(id, full)),
      heartbeat: (runId) =>
        reach('heartbeat', runId, () => this.heartbeat(runId)),
      ingestPage: (runId, shifts, orders) =>
        reach('page', runId, () => this.page(runId, shifts, orders)),
      unknownOrders: (runId, ids) =>
        reach('unknown', runId, () => this.unknown(runId, ids)),
      disappearedOrders: (runId) =>
        reach('disappeared', runId, () => this.disappeared(runId)),
      applyScope: (runId, confirmed, missing) =>
        reach('scope', runId, () => this.scope(runId, confirmed, missing)),
      finishPeriod: (runId, status, _counts, error) =>
        reach('finish', runId, () => this.finish(runId, status, error)),
    };
  }

  private lock(runId: number, mustRun: boolean): Run {
    const run = this.runs.find((candidate) => candidate.id === runId);
    if (run === undefined) {
      throw refuse();
    }
    if (mustRun && run.status !== 'running') {
      throw new PosSyncError('syncLeaseLost');
    }
    return run;
  }

  private openShiftIds(): string[] {
    return [...this.shifts.values()]
      .filter((shift) => shift.is_active || shift.closed_at === null)
      .map((shift) => shift.id)
      .sort(compareId);
  }

  private newestMark(): Run | null {
    const marked = this.runs.filter((run) => this.marks.has(run.id));
    marked.sort((a, b) => b.startedAt - a.startedAt || b.id - a.id);
    return marked[0] ?? null;
  }

  private pickFrom(full: boolean, now: number): number {
    if (this.historyStart === null) {
      return now - 35 * DAY_MS;
    }
    if (full) {
      return this.historyStart;
    }
    const last = this.newestMark();
    if (last === null) {
      return this.historyStart;
    }
    return Math.max(
      this.historyStart,
      Math.min(now - 35 * DAY_MS, last.startedAt - DAY_MS),
    );
  }

  private startReply(run: Run): PeriodStart {
    return {
      runId: run.id,
      status: run.status,
      from: iso(run.from),
      scanEnd: iso(run.scanEnd),
      full: run.full,
      leaseUntil: iso(run.leaseUntil),
      openShiftIds: this.openShiftIds(),
    };
  }

  private start(clientStartId: string, full: boolean): PeriodStart {
    const existing = this.runs.find(
      (run) => run.clientStartId === clientStartId,
    );
    if (existing !== undefined) {
      return this.startReply(existing);
    }
    for (const run of this.runs) {
      if (run.status === 'running' && run.leaseUntil < this.clock) {
        run.status = 'failed';
        run.finishedAt = this.clock;
        run.orderIds = new Set();
      }
    }
    if (this.runs.some((run) => run.status === 'running')) {
      throw new PosSyncError('syncAlreadyRunning');
    }
    const run: Run = {
      id: this.runs.length + 1,
      clientStartId,
      status: 'running',
      full,
      startedAt: this.clock,
      finishedAt: null,
      leaseUntil: this.clock + LEASE_MS,
      from: this.pickFrom(full, this.clock),
      scanEnd: this.clock + 2 * DAY_MS,
      presentedShifts: new Set(),
      orderIds: new Set(),
      scopeApplied: false,
      confirmed: null,
      missingShifts: null,
      scopeResult: null,
    };
    this.runs.push(run);
    return this.startReply(run);
  }

  private heartbeat(runId: number): { leaseUntil: string } {
    const run = this.lock(runId, true);
    run.leaseUntil = this.clock + LEASE_MS;
    return { leaseUntil: iso(run.leaseUntil) };
  }

  // ingest_pos_batch without a scope.
  private ingest(
    run: Run,
    shifts: readonly PosShiftIngest[],
    orders: readonly PosOrderIngest[],
  ): IngestCounts {
    const counts: IngestCounts = {
      inserted: 0,
      updated: 0,
      unchanged: 0,
      stale: 0,
      missing: 0,
      shifts_upserted: 0,
      shifts_skipped: 0,
      transactions: 0,
    };
    for (const shift of [...shifts].sort((a, b) => compareId(a.id, b.id))) {
      const existing = this.shifts.get(shift.id);
      const write =
        existing === undefined ||
        Date.parse(existing.pos_update_time) <=
          Date.parse(shift.pos_update_time);
      if (write) {
        this.shifts.set(shift.id, structuredClone(shift));
        counts.shifts_upserted += 1;
      } else {
        // The transactions are replaced even when the shift row is older.
        existing.transactions = structuredClone(shift.transactions);
        counts.shifts_skipped += 1;
      }
      counts.transactions += shift.transactions.length;
      run.presentedShifts.add(shift.id);
    }
    for (const order of [...orders].sort((a, b) => compareId(a.id, b.id))) {
      run.orderIds.add(order.id);
      const existing = this.orders.get(order.id);
      if (existing === undefined) {
        this.orders.set(order.id, {
          data: structuredClone(order),
          missing: false,
          lastSyncedAt: this.clock,
        });
        counts.inserted += 1;
        continue;
      }
      const incoming = Date.parse(order.pos_update_time);
      const stored = Date.parse(existing.data.pos_update_time);
      if (incoming < stored) {
        existing.missing = false;
        counts.stale += 1;
      } else if (
        incoming === stored &&
        order.content_hash === existing.data.content_hash
      ) {
        if (existing.missing) {
          existing.missing = false;
          existing.lastSyncedAt = this.clock;
          counts.updated += 1;
        } else {
          counts.unchanged += 1;
        }
      } else {
        existing.data = structuredClone(order);
        existing.missing = false;
        existing.lastSyncedAt = this.clock;
        counts.updated += 1;
      }
    }
    return counts;
  }

  private page(
    runId: number,
    shifts: readonly PosShiftIngest[],
    orders: readonly PosOrderIngest[],
  ): PeriodPageResult {
    const run = this.lock(runId, true);
    const counts = this.ingest(run, shifts, orders);
    run.leaseUntil = this.clock + LEASE_MS;
    return { counts, leaseUntil: iso(run.leaseUntil) };
  }

  private unknown(runId: number, ids: readonly string[]): string[] {
    this.lock(runId, true);
    return [...new Set(ids)]
      .filter((id) => !this.orders.has(id))
      .sort(compareId);
  }

  private disappearedOf(run: Run): string[] {
    return [...this.orders.values()]
      .filter(
        (order) =>
          Date.parse(order.data.ordered_at) >= run.from &&
          !order.missing &&
          !run.orderIds.has(order.data.id),
      )
      .map((order) => order.data.id)
      .sort(compareId);
  }

  private disappeared(runId: number): string[] {
    return this.disappearedOf(this.lock(runId, true));
  }

  private scope(
    runId: number,
    confirmedInput: readonly string[],
    missingInput: readonly string[],
  ): IngestCounts {
    const run = this.lock(runId, true);
    const confirmed = [...new Set(confirmedInput)].sort(compareId);
    const missingShifts = [...new Set(missingInput)].sort(compareId);
    if (run.scopeApplied) {
      if (
        JSON.stringify(run.confirmed) === JSON.stringify(confirmed) &&
        JSON.stringify(run.missingShifts) === JSON.stringify(missingShifts) &&
        run.scopeResult !== null
      ) {
        return run.scopeResult;
      }
      throw refuse();
    }
    if (missingShifts.some((id) => run.presentedShifts.has(id))) {
      throw refuse();
    }
    if (confirmed.some((id) => run.orderIds.has(id))) {
      throw refuse();
    }
    const candidates = this.disappearedOf(run);
    if (
      confirmed.some((id) => !candidates.includes(id)) ||
      candidates.some((id) => !confirmed.includes(id))
    ) {
      throw refuse();
    }
    const counts = this.ingest(run, [], []);
    for (const id of confirmed) {
      const order = this.orders.get(id);
      if (order === undefined || order.lastSyncedAt >= run.startedAt) {
        throw new SupabaseRpcError('http', 400, '55000');
      }
      order.missing = true;
      counts.missing += 1;
    }
    run.scopeApplied = true;
    run.confirmed = confirmed;
    run.missingShifts = missingShifts;
    run.scopeResult = counts;
    run.leaseUntil = this.clock + LEASE_MS;
    return counts;
  }

  private shiftsOk(run: Run): boolean {
    const required = new Set<string>();
    for (const shift of this.shifts.values()) {
      if (
        Date.parse(shift.opened_at) >= run.from ||
        shift.is_active ||
        shift.closed_at === null
      ) {
        required.add(shift.id);
      }
    }
    for (const order of this.orders.values()) {
      if (Date.parse(order.data.ordered_at) >= run.from && !order.missing) {
        required.add(order.data.shift_id);
      }
    }
    for (const id of required) {
      if (run.presentedShifts.has(id)) {
        continue;
      }
      const letGo =
        run.missingShifts?.includes(id) === true &&
        ![...this.orders.values()].some(
          (order) => order.data.shift_id === id && !order.missing,
        ) &&
        (this.shifts.get(id)?.transactions.length ?? 0) === 0;
      if (!letGo) {
        return false;
      }
    }
    return true;
  }

  private standsOn(run: Run): boolean {
    if (this.historyStart !== null && run.from <= this.historyStart) {
      return true;
    }
    return this.runs.some(
      (mark) =>
        this.marks.has(mark.id) &&
        mark.id !== run.id &&
        mark.startedAt <= run.startedAt &&
        run.from <= mark.startedAt - DAY_MS,
    );
  }

  private finish(
    runId: number,
    status: 'ok' | 'failed',
    error: SyncDiagnostic | null,
  ): PeriodFinish {
    const run = this.lock(runId, false);
    if (run.status !== 'running') {
      if (run.status === status) {
        return { runId, status, complete: this.marks.has(runId) };
      }
      throw new PosSyncError('syncLeaseLost');
    }
    run.status = status;
    run.finishedAt = this.clock;
    if (status === 'failed') {
      // The text is not needed here; it only has to be safe to render.
      void (error === null ? '' : SyncDiagnostic.render(error));
    }
    if (
      status === 'ok' &&
      run.scopeApplied &&
      this.shiftsOk(run) &&
      this.standsOn(run)
    ) {
      this.marks.add(runId);
    }
    return { runId, status, complete: this.marks.has(runId) };
  }

  snapshot(): Snapshot {
    return {
      shifts: [...this.shifts.values()]
        .sort((a, b) => compareId(a.id, b.id))
        .map((shift) => structuredClone(shift)),
      orders: [...this.orders.values()]
        .sort((a, b) => compareId(a.data.id, b.data.id))
        .map((order) => ({
          data: structuredClone(order.data),
          missing: order.missing,
        })),
    };
  }

  // The rule of the mirror at every moment: a closed shift has every order
  // that the POS lists for it, and a refund names an order that the mirror has
  // when the POS has it. Returns the first broken rule, or null.
  brokenRule(world: FakeWorld): string | null {
    for (const shift of this.shifts.values()) {
      if (!shift.is_active && shift.closed_at !== null) {
        for (const order of world.orders.values()) {
          if (order.shiftId === shift.id && !this.orders.has(order.id)) {
            return 'closed shift without all its orders';
          }
        }
      }
      for (const tx of shift.transactions) {
        if (
          tx.tx_type === REFUND_TX_TYPE &&
          tx.order_id !== null &&
          world.orders.has(tx.order_id) &&
          !this.orders.has(tx.order_id)
        ) {
          return 'refund of an order that the mirror does not know';
        }
      }
    }
    return null;
  }
}

// After a run that says complete: the mirror holds what the POS holds for the
// period that the server chose. Returns the first difference, or null.
export function differenceFromPos(
  server: FakeServer,
  world: FakeWorld,
  fromMs: number,
): string | null {
  const posOrders = [...world.orders.values()];
  for (const order of posOrders) {
    if (Date.parse(order.timestamp) < fromMs) {
      continue;
    }
    const stored = server.orders.get(order.id);
    if (stored === undefined || stored.missing) {
      return 'an order of the period is missing in the mirror';
    }
    if (
      JSON.stringify(stored.data) !==
      JSON.stringify(expectedOrder(world, order.id))
    ) {
      return 'an order differs from the POS';
    }
  }
  for (const stored of server.orders.values()) {
    if (stored.missing && world.orders.has(stored.data.id)) {
      return 'an order that the POS still has is marked as missing';
    }
    if (stored.missing || Date.parse(stored.data.ordered_at) < fromMs) {
      continue;
    }
    if (!world.orders.has(stored.data.id)) {
      return 'the mirror holds an order that the POS no longer has';
    }
  }
  const needed = new Set<string>();
  for (const shift of world.shifts.values()) {
    if (Date.parse(shift.openingTime) >= fromMs || shift.isActive) {
      needed.add(shift.id);
    }
  }
  for (const order of posOrders) {
    if (Date.parse(order.timestamp) >= fromMs) {
      needed.add(order.shiftId);
    }
  }
  for (const id of needed) {
    const stored = server.shifts.get(id);
    if (stored === undefined) {
      return 'a shift of the period is missing in the mirror';
    }
    if (JSON.stringify(stored) !== JSON.stringify(expectedShift(world, id))) {
      return 'a shift differs from the POS';
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Faults
// ---------------------------------------------------------------------------

// lost-request: the call never reaches the server.
// lost-reply: the call runs, the reply is lost.
// die-before / die-after: the program stops right before sending the call, or
// right after the server ran it. Nothing is sent afterwards.
export type Fault = 'lost-request' | 'lost-reply' | 'die-before' | 'die-after';

export class FaultyDb implements PeriodDb {
  readonly #inner: PeriodDb;
  readonly #plan: (index: number, name: ServerCall) => Fault | null;
  index = 0;
  dead = false;
  sent: ServerCall[] = [];

  constructor(
    inner: PeriodDb,
    plan: (index: number, name: ServerCall) => Fault | null,
  ) {
    this.#inner = inner;
    this.#plan = plan;
  }

  async #run<T>(name: ServerCall, call: () => Promise<T>): Promise<T> {
    if (this.dead) {
      throw network();
    }
    this.index += 1;
    const fault = this.#plan(this.index, name);
    if (fault === 'die-before') {
      this.dead = true;
      throw network();
    }
    if (fault === 'lost-request') {
      throw network();
    }
    this.sent.push(name);
    const result = await call();
    if (fault === 'lost-reply') {
      throw network();
    }
    if (fault === 'die-after') {
      this.dead = true;
      throw network();
    }
    return result;
  }

  startPeriod: PeriodDb['startPeriod'] = (id, full) =>
    this.#run('start', () => this.#inner.startPeriod(id, full));
  heartbeat: PeriodDb['heartbeat'] = (runId) =>
    this.#run('heartbeat', () => this.#inner.heartbeat(runId));
  ingestPage: PeriodDb['ingestPage'] = (runId, shifts, orders) =>
    this.#run('page', () => this.#inner.ingestPage(runId, shifts, orders));
  unknownOrders: PeriodDb['unknownOrders'] = (runId, ids) =>
    this.#run('unknown', () => this.#inner.unknownOrders(runId, ids));
  disappearedOrders: PeriodDb['disappearedOrders'] = (runId) =>
    this.#run('disappeared', () => this.#inner.disappearedOrders(runId));
  applyScope: PeriodDb['applyScope'] = (runId, confirmed, missing) =>
    this.#run('scope', () => this.#inner.applyScope(runId, confirmed, missing));
  finishPeriod: PeriodDb['finishPeriod'] = (runId, status, counts, error) =>
    this.#run('finish', () =>
      this.#inner.finishPeriod(runId, status, counts, error),
    );
}
