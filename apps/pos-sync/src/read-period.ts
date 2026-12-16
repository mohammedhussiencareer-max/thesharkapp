import { splitDocumentName } from './decode.ts';
import { FIRESTORE_FIELD_PATHS } from './firestore-projection.ts';
import { compareId } from './hash.ts';
import {
  mapOrderDocument,
  mapShiftDocument,
  mapShiftTransactions,
} from './mapper.ts';
import type { FirestoreRestDocument, PosFirestore } from './pos-firestore.ts';
import {
  collectRangeByBisection,
  collectTimestampRange,
  listShiftTransactions,
  MAX_LIST_PAGES,
  orderProjection,
  RANGE_LIMIT,
  timestampProbeQuery,
} from './read-pos.ts';
import { PosSyncError } from './safe-error.ts';
import type { PosOrderIngest, PosShiftIngest } from './types.ts';

export const RECENT_BEFORE_SHIFT_LIMIT = 10;
export const REFUND_TX_TYPE = 3;
export const MAX_REFUND_ROUNDS = 10;

export type ReadPeriodInput = {
  from: string;
  scanEnd: string;
  openShiftIds: readonly string[];
  unknownOrders: (ids: readonly string[]) => Promise<readonly string[]>;
};

export type PeriodSnapshot = {
  shifts: PosShiftIngest[];
  orders: PosOrderIngest[];
  missingShiftIds: string[];
  missingOrderIds: string[];
};

export type ResolveDisappearedInput = {
  // Orders that the mirror holds and the run did not present.
  candidateIds: readonly string[];
  // Ids of the shifts that `readPeriod` completed in this run (its `shifts`).
  completedShiftIds: readonly string[];
  unknownOrders: (ids: readonly string[]) => Promise<readonly string[]>;
  scanEnd: string;
};

export type DisappearedResolution = {
  orders: PosOrderIngest[];
  // Every shift that this call completed (document, orders, transactions).
  shifts: PosShiftIngest[];
  confirmedMissing: string[];
  missingShiftIds: string[];
  // Refunded orders that neither the mirror nor the POS has.
  missingOrderIds: string[];
};

const RFC3339_PATTERN =
  /^(\d{4}-\d{2}-\d{2})[Tt](\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?([Zz]|[+-]\d{2}:\d{2})$/;

function shiftProjection(): { fields: Array<{ fieldPath: string }> } {
  return {
    fields: FIRESTORE_FIELD_PATHS.custody_shifts.map((fieldPath) => ({
      fieldPath,
    })),
  };
}

export function shiftOpeningRangeQuery(
  start: string,
  end: string,
  limit = RANGE_LIMIT,
): unknown {
  return {
    structuredQuery: {
      select: shiftProjection(),
      from: [{ collectionId: 'custody_shifts' }],
      where: {
        compositeFilter: {
          op: 'AND',
          filters: [
            {
              fieldFilter: {
                field: { fieldPath: 'opening_time' },
                op: 'GREATER_THAN_OR_EQUAL',
                value: { timestampValue: start },
              },
            },
            {
              fieldFilter: {
                field: { fieldPath: 'opening_time' },
                op: 'LESS_THAN',
                value: { timestampValue: end },
              },
            },
          ],
        },
      },
      limit,
    },
  };
}

export function shiftsBeforeQuery(
  before: string,
  limit = RECENT_BEFORE_SHIFT_LIMIT,
): unknown {
  return {
    structuredQuery: {
      select: shiftProjection(),
      from: [{ collectionId: 'custody_shifts' }],
      where: {
        fieldFilter: {
          field: { fieldPath: 'opening_time' },
          op: 'LESS_THAN',
          value: { timestampValue: before },
        },
      },
      orderBy: [
        {
          field: { fieldPath: 'opening_time' },
          direction: 'DESCENDING',
        },
      ],
      limit,
    },
  };
}

export function shiftOpeningProbeQuery(start: string): unknown {
  return {
    structuredQuery: {
      select: { fields: [{ fieldPath: '__name__' }] },
      from: [{ collectionId: 'custody_shifts' }],
      where: {
        fieldFilter: {
          field: { fieldPath: 'opening_time' },
          op: 'GREATER_THAN_OR_EQUAL',
          value: { timestampValue: start },
        },
      },
      limit: 1,
    },
  };
}

export function shiftOrdersQuery(
  shiftId: string,
  limit = RANGE_LIMIT,
  startAfterName?: string,
): unknown {
  const structuredQuery: Record<string, unknown> = {
    select: orderProjection(),
    from: [{ collectionId: 'orders' }],
    where: {
      fieldFilter: {
        field: { fieldPath: 'shiftId' },
        op: 'EQUAL',
        value: { stringValue: shiftId },
      },
    },
    orderBy: [
      {
        field: { fieldPath: '__name__' },
        direction: 'ASCENDING',
      },
    ],
    limit,
  };
  if (startAfterName !== undefined) {
    structuredQuery.startAt = {
      values: [{ referenceValue: startAfterName }],
      before: false,
    };
  }
  return { structuredQuery };
}

function isoToNanos(value: string): bigint {
  const match = RFC3339_PATTERN.exec(value);
  if (match === null) {
    throw new PosSyncError('invalidTimestamp');
  }
  const date = match[1];
  const time = match[2];
  const fraction = match[3] ?? '';
  const offset = match[4];
  if (date === undefined || time === undefined || offset === undefined) {
    throw new PosSyncError('invalidTimestamp');
  }
  const baseMs = Date.parse(`${date}T${time}Z`);
  if (!Number.isFinite(baseMs)) {
    throw new PosSyncError('invalidTimestamp');
  }
  let offsetMinutes = 0;
  if (offset !== 'Z' && offset !== 'z') {
    const sign = offset[0] === '-' ? -1 : 1;
    const hours = Number(offset.slice(1, 3));
    const minutes = Number(offset.slice(4, 6));
    if (hours > 23 || minutes > 59) {
      throw new PosSyncError('invalidTimestamp');
    }
    offsetMinutes = sign * (hours * 60 + minutes);
  }
  const utcMs = baseMs - offsetMinutes * 60_000;
  return BigInt(utcMs) * 1_000_000n + BigInt(fraction.padEnd(9, '0'));
}

function utf8Compare(left: string, right: string): number {
  return Buffer.compare(Buffer.from(left, 'utf8'), Buffer.from(right, 'utf8'));
}

function upsertOrder(
  ordersById: Map<string, PosOrderIngest>,
  order: PosOrderIngest,
): void {
  const existing = ordersById.get(order.id);
  if (
    existing === undefined ||
    compareId(order.pos_update_time, existing.pos_update_time) > 0
  ) {
    ordersById.set(order.id, order);
  }
}

function upsertShift(
  shiftsById: Map<string, PosShiftIngest>,
  shift: PosShiftIngest,
): void {
  const existing = shiftsById.get(shift.id);
  if (
    existing === undefined ||
    compareId(shift.pos_update_time, existing.pos_update_time) > 0
  ) {
    shiftsById.set(shift.id, shift);
  }
}

function mapPeriodShift(
  document: FirestoreRestDocument,
  scanEndNanos: bigint,
  expectedId?: string,
): PosShiftIngest {
  const shift = mapShiftDocument(document);
  if (expectedId !== undefined && shift.id !== expectedId) {
    throw new PosSyncError('firestoreInvalidResponse');
  }
  if (isoToNanos(shift.opened_at) >= scanEndNanos) {
    throw new PosSyncError('shiftsAfterScanWindow');
  }
  return shift;
}

async function collectShiftOpeningRange(
  firestore: PosFirestore,
  startIso: string,
  endIso: string,
): Promise<FirestoreRestDocument[]> {
  return collectRangeByBisection(
    (start, end, limit) =>
      firestore.queryOrders(shiftOpeningRangeQuery(start, end, limit)),
    startIso,
    endIso,
  );
}

async function readOrdersForShift(
  firestore: PosFirestore,
  shiftId: string,
): Promise<PosOrderIngest[]> {
  const orders: PosOrderIngest[] = [];
  const seenCursors = new Set<string>();
  let cursor: string | undefined;
  for (let page = 0; page < MAX_LIST_PAGES; page += 1) {
    const documents = await firestore.queryOrders(
      shiftOrdersQuery(shiftId, RANGE_LIMIT, cursor),
    );
    if (documents.length > RANGE_LIMIT) {
      throw new PosSyncError('firestoreInvalidResponse');
    }
    let previousName = cursor;
    for (const document of documents) {
      const parsed = splitDocumentName(document.name);
      if (parsed.collection !== 'orders') {
        throw new PosSyncError('firestoreInvalidResponse');
      }
      if (
        previousName !== undefined &&
        utf8Compare(document.name, previousName) <= 0
      ) {
        throw new PosSyncError('firestoreRepeatedCursor');
      }
      previousName = document.name;
      const order = mapOrderDocument(document);
      if (order.shift_id !== shiftId) {
        throw new PosSyncError('firestoreInvalidResponse');
      }
      orders.push(order);
    }
    if (documents.length < RANGE_LIMIT) {
      return orders;
    }
    const nextCursor = documents.at(-1)?.name;
    if (
      nextCursor === undefined ||
      seenCursors.has(nextCursor) ||
      (cursor !== undefined && utf8Compare(nextCursor, cursor) <= 0)
    ) {
      throw new PosSyncError('firestoreRepeatedCursor');
    }
    seenCursors.add(nextCursor);
    cursor = nextCursor;
  }
  throw new PosSyncError('firestorePageLimit');
}

// Shared state of one call. A call is either `readPeriod` or `resolveDisappeared`;
// both complete shifts through the same private functions below.
type ReadState = {
  firestore: PosFirestore;
  scanEndNanos: bigint;
  unknownOrders: ReadPeriodInput['unknownOrders'];
  // Shifts of which this call has read the document (no transactions yet).
  shiftDocs: Map<string, PosShiftIngest>;
  // Shifts that this call completed: document, then orders, then transactions.
  completed: Map<string, PosShiftIngest>;
  // Shifts that an earlier call completed; this call does not complete them again.
  completedBefore: ReadonlySet<string>;
  ordersById: Map<string, PosOrderIngest>;
  missingShiftIds: Set<string>;
  missingOrderIds: Set<string>;
  knownToMirrorOrderIds: Set<string>;
  // `resolveDisappeared` only: ids that the mirror holds and the run did not present.
  candidateIds: ReadonlySet<string>;
  confirmedMissing: Set<string>;
};

function newReadState(
  firestore: PosFirestore,
  scanEndNanos: bigint,
  unknownOrders: ReadPeriodInput['unknownOrders'],
  completedBefore: ReadonlySet<string>,
  candidateIds: ReadonlySet<string>,
): ReadState {
  return {
    firestore,
    scanEndNanos,
    unknownOrders,
    shiftDocs: new Map(),
    completed: new Map(),
    completedBefore,
    ordersById: new Map(),
    missingShiftIds: new Set(),
    missingOrderIds: new Set(),
    knownToMirrorOrderIds: new Set(),
    candidateIds,
    confirmedMissing: new Set(),
  };
}

// An order that this call holds and that names `shiftId`, but that the by-shift
// read did not return, was deleted or moved. Read it by id: "not found" removes
// it, otherwise the version with the newer updateTime stays.
async function settleDoubtfulOrder(
  state: ReadState,
  orderId: string,
): Promise<void> {
  const document = await state.firestore.getOrder(orderId);
  if (document === null) {
    state.ordersById.delete(orderId);
    if (state.candidateIds.has(orderId)) {
      state.confirmedMissing.add(orderId);
    }
    return;
  }
  const order = mapOrderDocument(document);
  if (order.id !== orderId) {
    throw new PosSyncError('firestoreInvalidResponse');
  }
  upsertOrder(state.ordersById, order);
}

// Complete a shift. The only way a shift gets into the result:
//   1. its document (read here, or earlier in this call by a shift query),
//   2. all its orders by shiftId, with paging,
//   3. its transactions,
//   4. the orders that this call holds for it and the by-shift read did not return.
// Nothing that was read before the document counts as proof for the shift.
async function completeShift(state: ReadState, shiftId: string): Promise<void> {
  let shift = state.shiftDocs.get(shiftId);
  if (shift === undefined) {
    const document = await state.firestore.getShift(shiftId);
    if (document === null) {
      state.missingShiftIds.add(shiftId);
      return;
    }
    shift = mapPeriodShift(document, state.scanEndNanos, shiftId);
    state.shiftDocs.set(shiftId, shift);
  }

  const shiftOrders = await readOrdersForShift(state.firestore, shiftId);
  const returnedIds = new Set<string>();
  for (const order of shiftOrders) {
    returnedIds.add(order.id);
    upsertOrder(state.ordersById, order);
  }

  const txDocs = await listShiftTransactions(state.firestore, shiftId);

  const doubtfulIds = [...state.ordersById.values()]
    .filter((order) => order.shift_id === shiftId && !returnedIds.has(order.id))
    .map((order) => order.id)
    .sort(compareId);
  for (const orderId of doubtfulIds) {
    await settleDoubtfulOrder(state, orderId);
  }

  state.completed.set(shiftId, {
    ...shift,
    transactions: mapShiftTransactions(shiftId, txDocs),
  });
}

function nextPendingShiftId(state: ReadState): string | undefined {
  const named = new Set<string>(state.shiftDocs.keys());
  for (const order of state.ordersById.values()) {
    named.add(order.shift_id);
  }
  let next: string | undefined;
  for (const shiftId of named) {
    if (
      state.completed.has(shiftId) ||
      state.completedBefore.has(shiftId) ||
      state.missingShiftIds.has(shiftId)
    ) {
      continue;
    }
    if (next === undefined || compareId(shiftId, next) < 0) {
      next = shiftId;
    }
  }
  return next;
}

function collectUnreadRefundOrderIds(state: ReadState): string[] {
  const candidates = new Set<string>();
  for (const shift of state.completed.values()) {
    for (const tx of shift.transactions) {
      if (tx.tx_type !== REFUND_TX_TYPE || tx.order_id === null) {
        continue;
      }
      if (
        !state.ordersById.has(tx.order_id) &&
        !state.missingOrderIds.has(tx.order_id) &&
        !state.confirmedMissing.has(tx.order_id) &&
        !state.knownToMirrorOrderIds.has(tx.order_id)
      ) {
        candidates.add(tx.order_id);
      }
    }
  }
  return [...candidates].sort(compareId);
}

// Complete the set. Why the order document, then orders, then transactions:
// a closed shift in the POS gets no new, changed or deleted orders and no new
// transactions, so anything read after its (closed) document is final. Anything
// read before the document may be stale, so no earlier read is proof. The loop
// completes every shift that a held order names, and fetches refunded orders
// that neither this call nor the mirror has; they may name more shifts. It ends
// when nothing new is named. The fixed limit counts the refund rounds.
async function completeSet(state: ReadState): Promise<void> {
  for (let round = 0; ; round += 1) {
    for (;;) {
      const shiftId = nextPendingShiftId(state);
      if (shiftId === undefined) {
        break;
      }
      await completeShift(state, shiftId);
    }

    const candidateIds = collectUnreadRefundOrderIds(state);
    if (candidateIds.length === 0) {
      return;
    }
    if (round >= MAX_REFUND_ROUNDS) {
      throw new PosSyncError('refundChainLimit');
    }
    const candidateSet = new Set(candidateIds);
    const requestedUnknown = await state.unknownOrders(candidateIds);
    const unknownSet = new Set<string>();
    for (const id of requestedUnknown) {
      if (!candidateSet.has(id)) {
        throw new PosSyncError('unexpectedUnknownOrder');
      }
      unknownSet.add(id);
    }
    for (const id of candidateIds) {
      if (!unknownSet.has(id)) {
        state.knownToMirrorOrderIds.add(id);
      }
    }
    for (const orderId of [...unknownSet].sort(compareId)) {
      const document = await state.firestore.getOrder(orderId);
      if (document === null) {
        state.missingOrderIds.add(orderId);
        continue;
      }
      const order = mapOrderDocument(document);
      if (order.id !== orderId) {
        throw new PosSyncError('firestoreInvalidResponse');
      }
      upsertOrder(state.ordersById, order);
    }
  }
}

function sortedById<T extends { id: string }>(rows: Iterable<T>): T[] {
  return [...rows].sort((left, right) => compareId(left.id, right.id));
}

// The final lists never hold an id that is also in the result.
function idsNotIn(
  ids: ReadonlySet<string>,
  ordersById: ReadonlyMap<string, PosOrderIngest>,
): string[] {
  return [...ids].filter((id) => !ordersById.has(id)).sort(compareId);
}

export async function readPeriod(
  firestore: PosFirestore,
  input: ReadPeriodInput,
): Promise<PeriodSnapshot> {
  const fromNanos = isoToNanos(input.from);
  const scanEndNanos = isoToNanos(input.scanEnd);
  // The queries work in whole milliseconds: both ends in one millisecond would
  // read nothing.
  if (
    scanEndNanos <= fromNanos ||
    scanEndNanos / 1_000_000n <= fromNanos / 1_000_000n
  ) {
    throw new PosSyncError('invalidPeriod');
  }

  const state = newReadState(
    firestore,
    scanEndNanos,
    input.unknownOrders,
    new Set(),
    new Set(),
  );

  // 1. Shift documents: opened in [from, scanEnd), probe >= scanEnd, ten newest
  //    before from, and each of openShiftIds by id. These documents are read
  //    before any order or transaction of the same call.
  const rangeShiftDocs = await collectShiftOpeningRange(
    firestore,
    input.from,
    input.scanEnd,
  );
  for (const document of rangeShiftDocs) {
    upsertShift(state.shiftDocs, mapPeriodShift(document, scanEndNanos));
  }
  const shiftProbe = await firestore.queryOrders(
    shiftOpeningProbeQuery(input.scanEnd),
  );
  if (shiftProbe.length > 0) {
    throw new PosSyncError('shiftsAfterScanWindow');
  }
  const recentBeforeDocs = await firestore.queryOrders(
    shiftsBeforeQuery(input.from, RECENT_BEFORE_SHIFT_LIMIT),
  );
  for (const document of recentBeforeDocs) {
    upsertShift(state.shiftDocs, mapPeriodShift(document, scanEndNanos));
  }
  for (const shiftId of [...new Set(input.openShiftIds)].sort(compareId)) {
    if (state.shiftDocs.has(shiftId)) {
      continue;
    }
    const document = await firestore.getShift(shiftId);
    if (document === null) {
      state.missingShiftIds.add(shiftId);
      continue;
    }
    upsertShift(
      state.shiftDocs,
      mapPeriodShift(document, scanEndNanos, shiftId),
    );
  }

  // 2. Orders with timestamp in [from, scanEnd), with bisection and later probe.
  //    They are only a source of names and versions; the by-shift read decides.
  const windowOrderDocs = await collectTimestampRange(
    firestore,
    input.from,
    input.scanEnd,
  );
  const orderProbe = await firestore.queryOrders(
    timestampProbeQuery(input.scanEnd),
  );
  if (orderProbe.length > 0) {
    throw new PosSyncError('ordersAfterScanWindow');
  }
  for (const document of windowOrderDocs) {
    upsertOrder(state.ordersById, mapOrderDocument(document));
  }

  // 3. Complete every shift that was read or named, and the refund closure.
  await completeSet(state);

  return {
    shifts: sortedById(state.completed.values()),
    orders: sortedById(state.ordersById.values()),
    missingShiftIds: [...state.missingShiftIds].sort(compareId),
    missingOrderIds: idsNotIn(state.missingOrderIds, state.ordersById),
  };
}

export async function resolveDisappeared(
  firestore: PosFirestore,
  input: ResolveDisappearedInput,
): Promise<DisappearedResolution> {
  const scanEndNanos = isoToNanos(input.scanEnd);
  const uniqueCandidates = [...new Set(input.candidateIds)].sort(compareId);
  const state = newReadState(
    firestore,
    scanEndNanos,
    input.unknownOrders,
    new Set(input.completedShiftIds),
    new Set(uniqueCandidates),
  );

  for (const orderId of uniqueCandidates) {
    const document = await firestore.getOrder(orderId);
    if (document === null) {
      state.confirmedMissing.add(orderId);
      continue;
    }
    const order = mapOrderDocument(document);
    if (order.id !== orderId) {
      throw new PosSyncError('firestoreInvalidResponse');
    }
    upsertOrder(state.ordersById, order);
  }

  await completeSet(state);

  return {
    orders: sortedById(state.ordersById.values()),
    shifts: sortedById(state.completed.values()),
    confirmedMissing: idsNotIn(state.confirmedMissing, state.ordersById),
    missingShiftIds: [...state.missingShiftIds].sort(compareId),
    missingOrderIds: idsNotIn(state.missingOrderIds, state.ordersById),
  };
}
