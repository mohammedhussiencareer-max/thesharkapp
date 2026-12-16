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

export type DisappearedResolution = {
  orders: PosOrderIngest[];
  shifts: PosShiftIngest[];
  confirmedMissing: string[];
  missingShiftIds: string[];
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

function collectUnreadRefundOrderIds(
  shiftsById: ReadonlyMap<string, PosShiftIngest>,
  ordersById: ReadonlyMap<string, PosOrderIngest>,
  missingOrderIds: ReadonlySet<string>,
  knownToMirrorOrderIds: ReadonlySet<string>,
): string[] {
  const candidates = new Set<string>();
  for (const shift of shiftsById.values()) {
    for (const tx of shift.transactions) {
      if (tx.tx_type !== REFUND_TX_TYPE || tx.order_id === null) {
        continue;
      }
      if (
        !ordersById.has(tx.order_id) &&
        !missingOrderIds.has(tx.order_id) &&
        !knownToMirrorOrderIds.has(tx.order_id)
      ) {
        candidates.add(tx.order_id);
      }
    }
  }
  return [...candidates].sort(compareId);
}

export async function readPeriod(
  firestore: PosFirestore,
  input: ReadPeriodInput,
): Promise<PeriodSnapshot> {
  const fromNanos = isoToNanos(input.from);
  const scanEndNanos = isoToNanos(input.scanEnd);
  if (scanEndNanos <= fromNanos) {
    throw new PosSyncError('invalidPeriod');
  }

  const shiftsById = new Map<string, PosShiftIngest>();
  const ordersById = new Map<string, PosOrderIngest>();
  const missingShiftIds = new Set<string>();
  const missingOrderIds = new Set<string>();

  // 1. Shift documents: opened in [from, scanEnd), probe >= scanEnd, ten newest
  //    before from, and each of openShiftIds by id. Read before orders and
  //    transactions so a closed shift never misses a late order or refund.
  const rangeShiftDocs = await collectShiftOpeningRange(
    firestore,
    input.from,
    input.scanEnd,
  );
  for (const document of rangeShiftDocs) {
    upsertShift(shiftsById, mapPeriodShift(document, scanEndNanos));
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
    upsertShift(shiftsById, mapPeriodShift(document, scanEndNanos));
  }
  for (const shiftId of [...new Set(input.openShiftIds)].sort(compareId)) {
    if (shiftsById.has(shiftId)) {
      continue;
    }
    const document = await firestore.getShift(shiftId);
    if (document === null) {
      missingShiftIds.add(shiftId);
      continue;
    }
    upsertShift(shiftsById, mapPeriodShift(document, scanEndNanos, shiftId));
  }

  // 2. Orders with timestamp in [from, scanEnd), with bisection and later probe.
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
    upsertOrder(ordersById, mapOrderDocument(document));
  }

  // 3. Shifts named by step 2 orders that step 1 did not read.
  const step3Candidates = new Set<string>();
  for (const order of ordersById.values()) {
    if (!shiftsById.has(order.shift_id)) {
      step3Candidates.add(order.shift_id);
    }
  }
  const step3ShiftIds = new Set<string>();
  for (const shiftId of [...step3Candidates].sort(compareId)) {
    const document = await firestore.getShift(shiftId);
    if (document === null) {
      missingShiftIds.add(shiftId);
      continue;
    }
    missingShiftIds.delete(shiftId);
    shiftsById.set(shiftId, mapPeriodShift(document, scanEndNanos, shiftId));
    step3ShiftIds.add(shiftId);
  }

  // 4. Orders by shift, one shift at a time with paging, for shifts opened
  //    before from and for shifts read in step 3.
  for (const shiftId of [...shiftsById.keys()].sort(compareId)) {
    const shift = shiftsById.get(shiftId);
    if (shift === undefined) {
      continue;
    }
    if (isoToNanos(shift.opened_at) < fromNanos || step3ShiftIds.has(shiftId)) {
      const shiftOrders = await readOrdersForShift(firestore, shiftId);
      for (const order of shiftOrders) {
        upsertOrder(ordersById, order);
      }
    }
  }

  // 5. Transactions of every shift that was read.
  for (const shiftId of [...shiftsById.keys()].sort(compareId)) {
    const shift = shiftsById.get(shiftId);
    if (shift === undefined) {
      continue;
    }
    const txDocs = await listShiftTransactions(firestore, shiftId);
    shiftsById.set(shiftId, {
      ...shift,
      transactions: mapShiftTransactions(shiftId, txDocs),
    });
  }

  // 6. Refund transactions naming an unread order: ask unknownOrders, GET each
  //    unknown id, and read any newly named shift with its orders and
  //    transactions until nothing new is named (bounded by MAX_REFUND_ROUNDS).
  const knownToMirrorOrderIds = new Set<string>();
  for (let round = 0; ; round += 1) {
    const candidateIds = collectUnreadRefundOrderIds(
      shiftsById,
      ordersById,
      missingOrderIds,
      knownToMirrorOrderIds,
    );
    if (candidateIds.length === 0) {
      break;
    }
    if (round >= MAX_REFUND_ROUNDS) {
      throw new PosSyncError('refundChainLimit');
    }
    const candidateSet = new Set(candidateIds);
    const requestedUnknown = await input.unknownOrders(candidateIds);
    const unknownSet = new Set<string>();
    for (const id of requestedUnknown) {
      if (!candidateSet.has(id)) {
        throw new PosSyncError('unexpectedUnknownOrder');
      }
      unknownSet.add(id);
    }
    for (const id of candidateIds) {
      if (!unknownSet.has(id)) {
        knownToMirrorOrderIds.add(id);
      }
    }
    const unknownIds = [...unknownSet].sort(compareId);
    if (unknownIds.length === 0) {
      break;
    }

    const newShiftIds = new Set<string>();
    for (const orderId of unknownIds) {
      const document = await firestore.getOrder(orderId);
      if (document === null) {
        missingOrderIds.add(orderId);
        continue;
      }
      const order = mapOrderDocument(document);
      if (order.id !== orderId) {
        throw new PosSyncError('firestoreInvalidResponse');
      }
      upsertOrder(ordersById, order);
      if (!shiftsById.has(order.shift_id)) {
        newShiftIds.add(order.shift_id);
      }
    }

    for (const shiftId of [...newShiftIds].sort(compareId)) {
      if (shiftsById.has(shiftId)) {
        continue;
      }
      const shiftDoc = await firestore.getShift(shiftId);
      if (shiftDoc === null) {
        missingShiftIds.add(shiftId);
        continue;
      }
      missingShiftIds.delete(shiftId);
      const shift = mapPeriodShift(shiftDoc, scanEndNanos, shiftId);
      shiftsById.set(shiftId, shift);
      const shiftOrders = await readOrdersForShift(firestore, shiftId);
      for (const order of shiftOrders) {
        upsertOrder(ordersById, order);
      }
      const txDocs = await listShiftTransactions(firestore, shiftId);
      shiftsById.set(shiftId, {
        ...shift,
        transactions: mapShiftTransactions(shiftId, txDocs),
      });
    }
  }

  return {
    shifts: [...shiftsById.values()].sort((left, right) =>
      compareId(left.id, right.id),
    ),
    orders: [...ordersById.values()].sort((left, right) =>
      compareId(left.id, right.id),
    ),
    missingShiftIds: [...missingShiftIds].sort(compareId),
    missingOrderIds: [...missingOrderIds].sort(compareId),
  };
}

export async function resolveDisappeared(
  firestore: PosFirestore,
  candidateIds: readonly string[],
  knownShiftIds: readonly string[] | ReadonlySet<string>,
): Promise<DisappearedResolution> {
  const uniqueCandidates = [...new Set(candidateIds)].sort(compareId);
  const knownShifts = new Set(knownShiftIds);
  const ordersById = new Map<string, PosOrderIngest>();
  const confirmedMissing: string[] = [];
  const shiftsToRead = new Set<string>();
  const shiftsById = new Map<string, PosShiftIngest>();
  const missingShiftIds = new Set<string>();

  for (const orderId of uniqueCandidates) {
    const document = await firestore.getOrder(orderId);
    if (document === null) {
      confirmedMissing.push(orderId);
      continue;
    }
    const order = mapOrderDocument(document);
    if (order.id !== orderId) {
      throw new PosSyncError('firestoreInvalidResponse');
    }
    upsertOrder(ordersById, order);
    if (!knownShifts.has(order.shift_id)) {
      shiftsToRead.add(order.shift_id);
    }
  }

  for (const shiftId of [...shiftsToRead].sort(compareId)) {
    const document = await firestore.getShift(shiftId);
    if (document === null) {
      missingShiftIds.add(shiftId);
      continue;
    }
    const shift = mapShiftDocument(document);
    if (shift.id !== shiftId) {
      throw new PosSyncError('firestoreInvalidResponse');
    }
    const txDocs = await listShiftTransactions(firestore, shiftId);
    shiftsById.set(shiftId, {
      ...shift,
      transactions: mapShiftTransactions(shiftId, txDocs),
    });
  }

  return {
    orders: [...ordersById.values()].sort((left, right) =>
      compareId(left.id, right.id),
    ),
    shifts: [...shiftsById.values()].sort((left, right) =>
      compareId(left.id, right.id),
    ),
    confirmedMissing,
    missingShiftIds: [...missingShiftIds].sort(compareId),
  };
}
