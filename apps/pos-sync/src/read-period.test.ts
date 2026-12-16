import { describe, expect, it } from 'vitest';
import {
  FIRESTORE_FIELD_PATHS,
  ORDER_FIELD_PATHS,
} from './firestore-projection.ts';
import {
  assertFirestoreReadAllowed,
  createPosFirestore,
  firestoreGetUrl,
  firestoreRunQueryUrl,
  firestoreTransactionsUrl,
} from './firestore-read.ts';
import { compareId } from './hash.ts';
import type { FirestoreRestDocument, PosFirestore } from './pos-firestore.ts';
import {
  MAX_REFUND_ROUNDS,
  readPeriod,
  REFUND_TX_TYPE,
  resolveDisappeared,
  shiftOpeningProbeQuery,
  shiftOpeningRangeQuery,
  shiftOrdersQuery,
  shiftsBeforeQuery,
  type PeriodSnapshot,
} from './read-period.ts';
import {
  RANGE_LIMIT,
  recentOrdersQuery,
  timestampProbeQuery,
  timestampRangeQuery,
} from './read-pos.ts';
import { PosSyncError } from './safe-error.ts';
import type { PosOrderIngest, PosShiftIngest } from './types.ts';

const DOC = 'projects/thesharkrestaurant/databases/(default)/documents';
const QUERY_URL = firestoreRunQueryUrl();

const ORDER_SELECT = {
  fields: ORDER_FIELD_PATHS.map((fieldPath) => ({ fieldPath })),
};
const SHIFT_SELECT = {
  fields: FIRESTORE_FIELD_PATHS.custody_shifts.map((fieldPath) => ({
    fieldPath,
  })),
};
const NAME_SELECT = { fields: [{ fieldPath: '__name__' }] };

type FakeShift = {
  id: string;
  openingTime: string;
  closingTime: string | null;
  isActive: boolean;
  updateTime: string;
  cashNet?: number;
  credit?: number;
};

type FakeOrder = {
  id: string;
  shiftId: string;
  timestamp: string;
  updateTime: string;
  total: number;
  status?: 'complete' | 'canceled' | 'active';
};

type FakeTx = {
  txId: string;
  shiftId: string;
  type: number;
  amount: number;
  timestamp: string;
  orderId: string | null;
};

type FakeWorld = {
  shifts: Map<string, FakeShift>;
  orders: Map<string, FakeOrder>;
  transactions: Map<string, FakeTx[]>;
};

function toShiftDoc(shift: FakeShift): FirestoreRestDocument {
  const fields: Record<string, unknown> = {
    id: { stringValue: shift.id },
    opening_time: { timestampValue: shift.openingTime },
    closingTime:
      shift.closingTime === null
        ? { nullValue: null }
        : { timestampValue: shift.closingTime },
    isActive: { booleanValue: shift.isActive },
  };
  if (shift.cashNet !== undefined) {
    fields.cash_payments_net = { doubleValue: shift.cashNet };
  }
  if (shift.credit !== undefined) {
    fields.credit_payments = { doubleValue: shift.credit };
  }
  return {
    name: `${DOC}/custody_shifts/${shift.id}`,
    updateTime: shift.updateTime,
    fields,
  };
}

function toOrderDoc(order: FakeOrder): FirestoreRestDocument {
  return {
    name: `${DOC}/orders/${order.id}`,
    updateTime: order.updateTime,
    fields: {
      status: { stringValue: order.status ?? 'complete' },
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

function parseIsoMs(iso: string): number {
  return Date.parse(iso);
}

type FakeRequestEvent = {
  n: number;
  op: 'getShift' | 'getOrder' | 'listShiftTransactions' | 'query';
  detail: string;
};

type FakeFirestoreHandle = {
  firestore: PosFirestore;
  events: FakeRequestEvent[];
  world: FakeWorld;
};

function createFakeFirestore(
  world: FakeWorld,
  options?: {
    beforeRequest?: (
      n: number,
      world: FakeWorld,
      op: FakeRequestEvent['op'],
      detail: string,
    ) => void;
    txPageSize?: number;
  },
): FakeFirestoreHandle {
  const events: FakeRequestEvent[] = [];
  let requestCount = 0;

  function record(op: FakeRequestEvent['op'], detail: string): void {
    requestCount += 1;
    options?.beforeRequest?.(requestCount, world, op, detail);
    events.push({ n: requestCount, op, detail });
  }

  const firestore: PosFirestore = {
    async list() {
      throw new Error('list should not be called by readPeriod');
    },

    async getShift(id) {
      assertFirestoreReadAllowed('GET', firestoreGetUrl('custody_shifts', id));
      record('getShift', id);
      const shift = world.shifts.get(id);
      return shift === undefined ? null : toShiftDoc(shift);
    },

    async getOrder(id) {
      assertFirestoreReadAllowed('GET', firestoreGetUrl('orders', id));
      record('getOrder', id);
      const order = world.orders.get(id);
      return order === undefined ? null : toOrderDoc(order);
    },

    async listShiftTransactions(shiftId, query) {
      assertFirestoreReadAllowed(
        'GET',
        firestoreTransactionsUrl(shiftId, query),
      );
      record('listShiftTransactions', `${shiftId}:${query.pageToken ?? '0'}`);
      const all = [...(world.transactions.get(shiftId) ?? [])].sort((a, b) =>
        compareId(a.txId, b.txId),
      );
      const offset =
        query.pageToken === undefined ? 0 : Number(query.pageToken);
      const pageSize = options?.txPageSize ?? query.pageSize;
      const slice = all.slice(offset, offset + pageSize);
      const nextOffset = offset + slice.length;
      return {
        documents: slice.map(toTxDoc),
        nextPageToken: nextOffset < all.length ? String(nextOffset) : undefined,
      };
    },

    async queryOrders(body) {
      assertFirestoreReadAllowed('POST', QUERY_URL, body);
      const sq = (
        body as {
          structuredQuery: {
            from: [{ collectionId: 'orders' | 'custody_shifts' }];
            select: { fields: Array<{ fieldPath: string }> };
            where?: {
              compositeFilter?: {
                filters: Array<{
                  fieldFilter: {
                    field: { fieldPath: string };
                    op: string;
                    value: { timestampValue?: string; stringValue?: string };
                  };
                }>;
              };
              fieldFilter?: {
                field: { fieldPath: string };
                op: string;
                value: { timestampValue?: string; stringValue?: string };
              };
            };
            orderBy?: Array<{
              field: { fieldPath: string };
              direction: 'ASCENDING' | 'DESCENDING';
            }>;
            startAt?: {
              values: [{ referenceValue: string }];
              before: false;
            };
            limit: number;
          };
        }
      ).structuredQuery;

      const collection = sq.from[0].collectionId;
      const isProbe =
        sq.select.fields.length === 1 &&
        sq.select.fields[0]?.fieldPath === '__name__';

      if (collection === 'custody_shifts') {
        if (sq.where?.compositeFilter !== undefined) {
          const [startF, endF] = sq.where.compositeFilter.filters;
          const start = startF?.fieldFilter.value.timestampValue ?? '';
          const end = endF?.fieldFilter.value.timestampValue ?? '';
          record('query', `shiftsRange:${start}:${end}`);
          const startMs = parseIsoMs(start);
          const endMs = parseIsoMs(end);
          return [...world.shifts.values()]
            .filter((s) => {
              const ms = parseIsoMs(s.openingTime);
              return ms >= startMs && ms < endMs;
            })
            .sort(
              (a, b) =>
                parseIsoMs(a.openingTime) - parseIsoMs(b.openingTime) ||
                compareId(a.id, b.id),
            )
            .slice(0, sq.limit)
            .map(toShiftDoc);
        }
        const ff = sq.where?.fieldFilter;
        if (ff?.op === 'GREATER_THAN_OR_EQUAL' && isProbe) {
          const start = ff.value.timestampValue ?? '';
          record('query', `shiftsProbe:${start}`);
          const startMs = parseIsoMs(start);
          const found = [...world.shifts.values()]
            .filter((s) => parseIsoMs(s.openingTime) >= startMs)
            .sort((a, b) => compareId(a.id, b.id))
            .slice(0, sq.limit);
          return found.map((s) => ({ name: `${DOC}/custody_shifts/${s.id}` }));
        }
        if (ff?.op === 'LESS_THAN') {
          const before = ff.value.timestampValue ?? '';
          record('query', `shiftsBefore:${before}`);
          const beforeMs = parseIsoMs(before);
          return [...world.shifts.values()]
            .filter((s) => parseIsoMs(s.openingTime) < beforeMs)
            .sort(
              (a, b) =>
                parseIsoMs(b.openingTime) - parseIsoMs(a.openingTime) ||
                compareId(b.id, a.id),
            )
            .slice(0, sq.limit)
            .map(toShiftDoc);
        }
        throw new Error('unexpected custody_shifts query shape');
      }

      if (sq.where?.compositeFilter !== undefined) {
        const [startF, endF] = sq.where.compositeFilter.filters;
        const start = startF?.fieldFilter.value.timestampValue ?? '';
        const end = endF?.fieldFilter.value.timestampValue ?? '';
        record('query', `ordersRange:${start}:${end}`);
        const startMs = parseIsoMs(start);
        const endMs = parseIsoMs(end);
        return [...world.orders.values()]
          .filter((o) => {
            const ms = parseIsoMs(o.timestamp);
            return ms >= startMs && ms < endMs;
          })
          .sort(
            (a, b) =>
              parseIsoMs(a.timestamp) - parseIsoMs(b.timestamp) ||
              compareId(a.id, b.id),
          )
          .slice(0, sq.limit)
          .map(toOrderDoc);
      }

      const ff = sq.where?.fieldFilter;
      if (ff?.op === 'GREATER_THAN_OR_EQUAL' && isProbe) {
        const start = ff.value.timestampValue ?? '';
        record('query', `ordersProbe:${start}`);
        const startMs = parseIsoMs(start);
        const found = [...world.orders.values()]
          .filter((o) => parseIsoMs(o.timestamp) >= startMs)
          .sort((a, b) => compareId(a.id, b.id))
          .slice(0, sq.limit);
        return found.map((o) => ({ name: `${DOC}/orders/${o.id}` }));
      }

      if (ff?.op === 'EQUAL' && ff.field.fieldPath === 'shiftId') {
        const shiftId = ff.value.stringValue ?? '';
        const cursor = sq.startAt?.values[0].referenceValue;
        record('query', `ordersByShift:${shiftId}:${cursor ?? 'start'}`);
        return [...world.orders.values()]
          .filter((o) => o.shiftId === shiftId)
          .map(toOrderDoc)
          .sort((a, b) => utf8Compare(a.name, b.name))
          .filter((doc) =>
            cursor === undefined ? true : utf8Compare(doc.name, cursor) > 0,
          )
          .slice(0, sq.limit);
      }

      throw new Error('unexpected orders query shape');
    },
  };

  return { firestore, events, world };
}

function emptyWorld(): FakeWorld {
  return {
    shifts: new Map(),
    orders: new Map(),
    transactions: new Map(),
  };
}

function addShift(world: FakeWorld, shift: FakeShift): void {
  world.shifts.set(shift.id, shift);
}

function addOrder(world: FakeWorld, order: FakeOrder): void {
  world.orders.set(order.id, order);
}

function addTx(world: FakeWorld, tx: FakeTx): void {
  const existing = world.transactions.get(tx.shiftId) ?? [];
  existing.push(tx);
  world.transactions.set(tx.shiftId, existing);
}

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status });
}

// ---------------------------------------------------------------------------
// 1. Guard & HTTP client tests
// ---------------------------------------------------------------------------

describe('Firestore read guard for period reader shapes', () => {
  const A = '2026-10-01T00:00:00.000Z';
  const B = '2026-10-18T00:00:00.000Z';
  const ORDER_REF = `${DOC}/orders/order-1`;

  it('allows every new request shape as a whole', () => {
    expect(() =>
      assertFirestoreReadAllowed('GET', firestoreGetUrl('orders', 'order-1')),
    ).not.toThrow();

    for (const body of [
      shiftOpeningRangeQuery(A, B, 300),
      shiftsBeforeQuery(A, 10),
      shiftOpeningProbeQuery(B),
      shiftOrdersQuery('shift-1', 300),
      shiftOrdersQuery('shift-1', 300, ORDER_REF),
    ]) {
      expect(() =>
        assertFirestoreReadAllowed('POST', QUERY_URL, body),
      ).not.toThrow();
    }
  });

  it.each<[string, unknown]>([
    // custody_shifts opening_time range near misses
    ['shift range limit 301', shiftOpeningRangeQuery(A, B, 301)],
    ['shift range limit 299', shiftOpeningRangeQuery(A, B, 299)],
    ['shift range limit 1', shiftOpeningRangeQuery(A, B, 1)],
    ['shift range limit 0', shiftOpeningRangeQuery(A, B, 0)],
    ['shifts before limit 9', shiftsBeforeQuery(A, 9)],
    ['shifts before limit 1', shiftsBeforeQuery(A, 1)],
    ['orders by shift limit 299', shiftOrdersQuery('shift-1', 299)],
    [
      'orders by shift limit 299 with cursor',
      shiftOrdersQuery('shift-1', 299, ORDER_REF),
    ],
    [
      'orders by shift limit 301 with cursor',
      shiftOrdersQuery('shift-1', 301, ORDER_REF),
    ],
    [
      'shift range with orderBy',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            compositeFilter: {
              op: 'AND',
              filters: [
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { timestampValue: A },
                  },
                },
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'LESS_THAN',
                    value: { timestampValue: B },
                  },
                },
              ],
            },
          },
          orderBy: [
            { field: { fieldPath: 'opening_time' }, direction: 'DESCENDING' },
          ],
          limit: 300,
        },
      },
    ],
    [
      'shift range with startAt cursor',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            compositeFilter: {
              op: 'AND',
              filters: [
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { timestampValue: A },
                  },
                },
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'LESS_THAN',
                    value: { timestampValue: B },
                  },
                },
              ],
            },
          },
          startAt: { values: [{ referenceValue: ORDER_REF }], before: false },
          limit: 300,
        },
      },
    ],
    [
      'shift range with __name__ select',
      {
        structuredQuery: {
          select: NAME_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            compositeFilter: {
              op: 'AND',
              filters: [
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { timestampValue: A },
                  },
                },
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'LESS_THAN',
                    value: { timestampValue: B },
                  },
                },
              ],
            },
          },
          limit: 300,
        },
      },
    ],
    [
      'shift range with stringValue instead of timestampValue',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            compositeFilter: {
              op: 'AND',
              filters: [
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { stringValue: A },
                  },
                },
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'LESS_THAN',
                    value: { timestampValue: B },
                  },
                },
              ],
            },
          },
          limit: 300,
        },
      },
    ],
    [
      'shift range with invalid timestamp string',
      shiftOpeningRangeQuery('not-a-time', B, 300),
    ],
    [
      'shift range with duplicate GREATER_THAN_OR_EQUAL',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            compositeFilter: {
              op: 'AND',
              filters: [
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { timestampValue: A },
                  },
                },
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { timestampValue: B },
                  },
                },
              ],
            },
          },
          limit: 300,
        },
      },
    ],
    [
      'shift range with OR compositeFilter',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            compositeFilter: {
              op: 'OR',
              filters: [
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'GREATER_THAN_OR_EQUAL',
                    value: { timestampValue: A },
                  },
                },
                {
                  fieldFilter: {
                    field: { fieldPath: 'opening_time' },
                    op: 'LESS_THAN',
                    value: { timestampValue: B },
                  },
                },
              ],
            },
          },
          limit: 300,
        },
      },
    ],

    // custody_shifts before-from near misses
    ['shifts before limit 11', shiftsBeforeQuery(A, 11)],
    ['shifts before limit 0', shiftsBeforeQuery(A, 0)],
    [
      'shifts before without orderBy',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'LESS_THAN',
              value: { timestampValue: A },
            },
          },
          limit: 10,
        },
      },
    ],
    [
      'shifts before with ASCENDING orderBy',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'LESS_THAN',
              value: { timestampValue: A },
            },
          },
          orderBy: [
            { field: { fieldPath: 'opening_time' }, direction: 'ASCENDING' },
          ],
          limit: 10,
        },
      },
    ],
    [
      'shifts before with __name__ orderBy',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'LESS_THAN',
              value: { timestampValue: A },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'DESCENDING' },
          ],
          limit: 10,
        },
      },
    ],
    [
      'shifts before with startAt',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'LESS_THAN',
              value: { timestampValue: A },
            },
          },
          orderBy: [
            { field: { fieldPath: 'opening_time' }, direction: 'DESCENDING' },
          ],
          startAt: {
            values: [{ referenceValue: `${DOC}/custody_shifts/s1` }],
            before: false,
          },
          limit: 10,
        },
      },
    ],
    [
      'shifts before with __name__ select',
      {
        structuredQuery: {
          select: NAME_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'LESS_THAN',
              value: { timestampValue: A },
            },
          },
          orderBy: [
            { field: { fieldPath: 'opening_time' }, direction: 'DESCENDING' },
          ],
          limit: 10,
        },
      },
    ],

    // custody_shifts probe near misses
    [
      'shift probe with limit 2',
      {
        structuredQuery: {
          select: NAME_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'GREATER_THAN_OR_EQUAL',
              value: { timestampValue: B },
            },
          },
          limit: 2,
        },
      },
    ],
    [
      'shift probe with full shift select',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'GREATER_THAN_OR_EQUAL',
              value: { timestampValue: B },
            },
          },
          limit: 1,
        },
      },
    ],
    [
      'shift probe with orderBy',
      {
        structuredQuery: {
          select: NAME_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'GREATER_THAN_OR_EQUAL',
              value: { timestampValue: B },
            },
          },
          orderBy: [
            { field: { fieldPath: 'opening_time' }, direction: 'DESCENDING' },
          ],
          limit: 1,
        },
      },
    ],
    [
      'custody_shifts unfiltered query',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          limit: 10,
        },
      },
    ],
    [
      'custody_shifts with opening_time EQUAL',
      {
        structuredQuery: {
          select: SHIFT_SELECT,
          from: [{ collectionId: 'custody_shifts' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'EQUAL',
              value: { timestampValue: A },
            },
          },
          limit: 10,
        },
      },
    ],

    // orders by shiftId EQUAL near misses
    ['orders by shift limit 301', shiftOrdersQuery('shift-1', 301)],
    ['orders by shift limit 0', shiftOrdersQuery('shift-1', 0)],
    ['orders by shift unsafe shiftId', shiftOrdersQuery('../other', 300)],
    ['orders by shift empty shiftId', shiftOrdersQuery('', 300)],
    [
      'orders by shift EQUAL without orderBy',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          limit: 300,
        },
      },
    ],
    [
      'orders by shift with DESCENDING __name__',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'DESCENDING' },
          ],
          limit: 300,
        },
      },
    ],
    [
      'orders by shift ordered by timestamp',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          orderBy: [
            { field: { fieldPath: 'timestamp' }, direction: 'ASCENDING' },
          ],
          limit: 300,
        },
      },
    ],
    [
      'orders by shift with startAt before: true',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
          startAt: { values: [{ referenceValue: ORDER_REF }], before: true },
          limit: 300,
        },
      },
    ],
    [
      'orders by shift with startAt pointing to custody_shifts',
      shiftOrdersQuery('shift-1', 300, `${DOC}/custody_shifts/shift-1`),
    ],
    [
      'orders by shift with startAt pointing to another project',
      shiftOrdersQuery(
        'shift-1',
        300,
        'projects/other/databases/(default)/documents/orders/order-1',
      ),
    ],
    [
      'orders by shift with startAt stringValue instead of referenceValue',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
          startAt: { values: [{ stringValue: ORDER_REF }], before: false },
          limit: 300,
        },
      },
    ],
    [
      'orders by shift with two startAt values',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
          startAt: {
            values: [
              { referenceValue: ORDER_REF },
              { referenceValue: `${DOC}/orders/order-2` },
            ],
            before: false,
          },
          limit: 300,
        },
      },
    ],
    [
      'orders by shift with __name__ select',
      {
        structuredQuery: {
          select: NAME_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'shiftId' },
              op: 'EQUAL',
              value: { stringValue: 'shift-1' },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
          limit: 300,
        },
      },
    ],
    [
      'orders with opening_time filter',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'opening_time' },
              op: 'GREATER_THAN_OR_EQUAL',
              value: { timestampValue: A },
            },
          },
          limit: 10,
        },
      },
    ],
    [
      'orders with timestamp EQUAL',
      {
        structuredQuery: {
          select: ORDER_SELECT,
          from: [{ collectionId: 'orders' }],
          where: {
            fieldFilter: {
              field: { fieldPath: 'timestamp' },
              op: 'EQUAL',
              value: { timestampValue: A },
            },
          },
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
          limit: 10,
        },
      },
    ],
    [
      'orders IN query with orderBy',
      {
        structuredQuery: {
          ...(recentOrdersQuery(['shift-1']) as { structuredQuery: object })
            .structuredQuery,
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
        },
      },
    ],
    [
      'orders timestamp range query with startAt',
      {
        structuredQuery: {
          ...(timestampRangeQuery(A, B, 300) as { structuredQuery: object })
            .structuredQuery,
          startAt: { values: [{ referenceValue: ORDER_REF }], before: false },
        },
      },
    ],
    [
      'orders timestamp probe with orderBy',
      {
        structuredQuery: {
          ...(timestampProbeQuery(B) as { structuredQuery: object })
            .structuredQuery,
          orderBy: [
            { field: { fieldPath: '__name__' }, direction: 'ASCENDING' },
          ],
        },
      },
    ],
  ])('refuses near miss: %s', (_label, body) => {
    expect(() => assertFirestoreReadAllowed('POST', QUERY_URL, body)).toThrow(
      /^Firestore read refused$/,
    );
  });

  it('implements getOrder on createPosFirestore with exact projection and strict error handling', async () => {
    const requestedUrls: string[] = [];
    const order = toOrderDoc({
      id: 'order-1',
      shiftId: 'shift-1',
      timestamp: '2026-10-10T10:00:00Z',
      updateTime: '2026-10-10T10:05:00Z',
      total: 42,
    });
    const okClient = createPosFirestore('test-token', async (url) => {
      requestedUrls.push(url);
      return jsonResponse(order);
    });
    await expect(okClient.getOrder('order-1')).resolves.toEqual(order);
    expect(requestedUrls).toEqual([firestoreGetUrl('orders', 'order-1')]);

    // 404 returns null
    const notFound = createPosFirestore(
      'test-token',
      async () => new Response('not found', { status: 404 }),
    );
    await expect(notFound.getOrder('order-missing')).resolves.toBeNull();

    // 403 and 500 fail
    const forbidden = createPosFirestore(
      'test-token',
      async () => new Response('denied', { status: 403 }),
    );
    await expect(forbidden.getOrder('order-1')).rejects.toThrow(
      /^Firestore read failed: HTTP 403$/,
    );

    const serverErr = createPosFirestore(
      'test-token',
      async () => new Response('err', { status: 500 }),
    );
    await expect(serverErr.getOrder('order-1')).rejects.toThrow(
      /^Firestore read failed: HTTP 500$/,
    );

    // Wrong document id or wrong collection fails
    const wrongId = createPosFirestore('test-token', async () =>
      jsonResponse({
        ...order,
        name: `${DOC}/orders/order-other`,
      }),
    );
    await expect(wrongId.getOrder('order-1')).rejects.toThrow(
      /^Firestore read failed: invalid response$/,
    );

    // Shift probe rejects document with fields
    const leakyProbe = createPosFirestore('test-token', async () =>
      jsonResponse([
        {
          document: {
            name: `${DOC}/custody_shifts/shift-future`,
            fields: { isActive: { booleanValue: true } },
          },
          readTime: '2026-10-18T00:00:00Z',
        },
      ]),
    );
    await expect(
      leakyProbe.queryOrders(shiftOpeningProbeQuery(B)),
    ).rejects.toThrow(/^Firestore read failed: invalid response$/);
  });
});

// ---------------------------------------------------------------------------
// 2. Shift coverage: empty, refund-only, long-open, openShiftIds not in top 10
// ---------------------------------------------------------------------------

describe('readPeriod shift sources and transactions', () => {
  const FROM = '2026-10-10T00:00:00.000Z';
  const SCAN_END = '2026-10-20T00:00:00.000Z';

  it('reads empty shift, refund-only shift, long-open shift in top 10, and openShiftIds outside top 10 with all transactions', async () => {
    const world = emptyWorld();

    // Shift without orders inside [from, scanEnd)
    addShift(world, {
      id: 'shift-empty',
      openingTime: '2026-10-12T08:00:00Z',
      closingTime: '2026-10-12T16:00:00Z',
      isActive: false,
      updateTime: '2026-10-12T16:05:00Z',
    });

    // Shift with only a refund inside [from, scanEnd)
    addShift(world, {
      id: 'shift-refund-only',
      openingTime: '2026-10-13T08:00:00Z',
      closingTime: '2026-10-13T16:00:00Z',
      isActive: false,
      updateTime: '2026-10-13T16:05:00Z',
    });
    addTx(world, {
      txId: 'tx-ref-1',
      shiftId: 'shift-refund-only',
      type: REFUND_TX_TYPE,
      amount: 25,
      timestamp: '2026-10-13T12:00:00Z',
      orderId: 'order-known-in-mirror',
    });

    // 10 newer shifts before from, one of which opened long before from and is still open
    for (let i = 1; i <= 10; i += 1) {
      const day = String(i).padStart(2, '0');
      const isLongOpen = i === 1;
      const padDay = String(10 + i).padStart(2, '0');
      addShift(world, {
        id: isLongOpen ? 'shift-long-open' : `shift-before-${day}`,
        openingTime: isLongOpen
          ? '2026-09-25T08:00:00Z'
          : `2026-09-${padDay}T08:00:00Z`,
        closingTime: isLongOpen ? null : `2026-09-${padDay}T18:00:00Z`,
        isActive: isLongOpen,
        updateTime: `2026-09-${padDay}T18:05:00Z`,
      });
      if (isLongOpen) {
        addOrder(world, {
          id: 'order-in-long-open',
          shiftId: 'shift-long-open',
          timestamp: '2026-09-25T10:00:00Z',
          updateTime: '2026-09-25T10:01:00Z',
          total: 30,
        });
        addTx(world, {
          txId: 'tx-long-open',
          shiftId: 'shift-long-open',
          type: 2,
          amount: 10,
          timestamp: '2026-09-25T11:00:00Z',
          orderId: null,
        });
      }
    }

    // Shift opened way before the 10 newest, still in openShiftIds
    addShift(world, {
      id: 'shift-old-open-mirror',
      openingTime: '2026-08-01T08:00:00Z',
      closingTime: null,
      isActive: true,
      updateTime: '2026-08-01T09:00:00Z',
    });
    addOrder(world, {
      id: 'order-in-old-open',
      shiftId: 'shift-old-open-mirror',
      timestamp: '2026-08-01T09:00:00Z',
      updateTime: '2026-08-01T09:05:00Z',
      total: 15,
    });
    addTx(world, {
      txId: 'tx-old-open',
      shiftId: 'shift-old-open-mirror',
      type: 0,
      amount: 15,
      timestamp: '2026-08-01T09:01:00Z',
      orderId: 'order-in-old-open',
    });

    // Shift in openShiftIds that no longer exists in POS
    const { firestore } = createFakeFirestore(world);
    const snapshot = await readPeriod(firestore, {
      from: FROM,
      scanEnd: SCAN_END,
      openShiftIds: ['shift-old-open-mirror', 'shift-deleted-in-pos'],
      unknownOrders: async () => [],
    });

    const shiftById = new Map(snapshot.shifts.map((s) => [s.id, s]));
    expect(shiftById.get('shift-empty')?.transactions).toEqual([]);
    expect(
      shiftById.get('shift-refund-only')?.transactions.map((t) => t.tx_id),
    ).toEqual(['tx-ref-1']);
    expect(shiftById.get('shift-long-open')?.is_active).toBe(true);
    expect(
      shiftById.get('shift-long-open')?.transactions.map((t) => t.tx_id),
    ).toEqual(['tx-long-open']);
    expect(shiftById.get('shift-old-open-mirror')?.is_active).toBe(true);
    expect(
      shiftById.get('shift-old-open-mirror')?.transactions.map((t) => t.tx_id),
    ).toEqual(['tx-old-open']);
    expect(snapshot.orders.map((o) => o.id)).toEqual([
      'order-in-long-open',
      'order-in-old-open',
    ]);
    expect(snapshot.missingShiftIds).toEqual(['shift-deleted-in-pos']);
    expect(snapshot.missingOrderIds).toEqual([]);
    // All nine padding shifts before `from` are read as well (dates are valid).
    expect(snapshot.shifts.map((s) => s.id)).toEqual(
      [
        'shift-before-02',
        'shift-before-03',
        'shift-before-04',
        'shift-before-05',
        'shift-before-06',
        'shift-before-07',
        'shift-before-08',
        'shift-before-09',
        'shift-before-10',
        'shift-empty',
        'shift-long-open',
        'shift-old-open-mirror',
        'shift-refund-only',
      ].sort(compareId),
    );
  });

  it('fails when a shift or order exists at or after scanEnd, or when period is invalid', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-future',
      openingTime: SCAN_END,
      closingTime: null,
      isActive: true,
      updateTime: SCAN_END,
    });
    const fake1 = createFakeFirestore(world);
    await expect(
      readPeriod(fake1.firestore, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).rejects.toThrow(/shifts exist after the scan window/);

    const world2 = emptyWorld();
    addOrder(world2, {
      id: 'order-future',
      shiftId: 'shift-1',
      timestamp: SCAN_END,
      updateTime: SCAN_END,
      total: 10,
    });
    const fake2 = createFakeFirestore(world2);
    await expect(
      readPeriod(fake2.firestore, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).rejects.toThrow(/orders exist after the scan window/);

    await expect(
      readPeriod(fake2.firestore, {
        from: SCAN_END,
        scanEnd: FROM,
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).rejects.toThrow(/sync period end must be after start/);
  });
});

// ---------------------------------------------------------------------------
// 3. Concurrency / interleaving: shift closes and gets last order before n-th request
// ---------------------------------------------------------------------------

describe('readPeriod interleaving safety', () => {
  const FROM = '2026-10-10T00:00:00.000Z';
  const SCAN_END = '2026-10-20T00:00:00.000Z';

  it.each([
    {
      label: 'shift opened inside [from, scanEnd)',
      setup: (world: FakeWorld) => {
        addShift(world, {
          id: 'shift-target',
          openingTime: '2026-10-12T08:00:00Z',
          closingTime: null,
          isActive: true,
          updateTime: '2026-10-12T08:00:00Z',
        });
        addShift(world, {
          id: 'shift-earlier',
          openingTime: '2026-10-09T08:00:00Z',
          closingTime: '2026-10-09T18:00:00Z',
          isActive: false,
          updateTime: '2026-10-09T18:00:00Z',
        });
        addOrder(world, {
          id: 'order-initial',
          shiftId: 'shift-target',
          timestamp: '2026-10-12T09:00:00Z',
          updateTime: '2026-10-12T09:00:00Z',
          total: 20,
        });
      },
      openShiftIds: [] as string[],
      lastOrderTime: '2026-10-12T17:59:00Z',
    },
    {
      label: 'shift opened before from (in top 10 before from)',
      setup: (world: FakeWorld) => {
        addShift(world, {
          id: 'shift-target',
          openingTime: '2026-10-09T20:00:00Z',
          closingTime: null,
          isActive: true,
          updateTime: '2026-10-09T20:00:00Z',
        });
        addOrder(world, {
          id: 'order-initial',
          shiftId: 'shift-target',
          timestamp: '2026-10-09T21:00:00Z',
          updateTime: '2026-10-09T21:00:00Z',
          total: 20,
        });
      },
      openShiftIds: [] as string[],
      lastOrderTime: '2026-10-09T23:55:00Z',
    },
    {
      label: 'shift in openShiftIds outside top 10',
      setup: (world: FakeWorld) => {
        for (let i = 1; i <= 10; i += 1) {
          const day = String(i).padStart(2, '0');
          addShift(world, {
            id: `shift-pad-${day}`,
            openingTime: `2026-10-01T${day}:00:00Z`,
            closingTime: `2026-10-01T${day}:30:00Z`,
            isActive: false,
            updateTime: `2026-10-01T${day}:30:00Z`,
          });
        }
        addShift(world, {
          id: 'shift-target',
          openingTime: '2026-09-01T08:00:00Z',
          closingTime: null,
          isActive: true,
          updateTime: '2026-09-01T08:00:00Z',
        });
      },
      openShiftIds: ['shift-target'],
      lastOrderTime: '2026-09-01T23:00:00Z',
    },
    {
      label: 'shift discovered in step 3 from an order in [from, scanEnd)',
      setup: (world: FakeWorld) => {
        for (let i = 1; i <= 10; i += 1) {
          const day = String(i).padStart(2, '0');
          addShift(world, {
            id: `shift-pad-${day}`,
            openingTime: `2026-10-01T${day}:00:00Z`,
            closingTime: `2026-10-01T${day}:30:00Z`,
            isActive: false,
            updateTime: `2026-10-01T${day}:30:00Z`,
          });
        }
        addShift(world, {
          id: 'shift-target',
          openingTime: '2026-08-15T08:00:00Z',
          closingTime: null,
          isActive: true,
          updateTime: '2026-08-15T08:00:00Z',
        });
        addOrder(world, {
          id: 'order-in-window',
          shiftId: 'shift-target',
          timestamp: '2026-10-12T10:00:00Z',
          updateTime: '2026-10-12T10:00:00Z',
          total: 25,
        });
      },
      openShiftIds: [] as string[],
      lastOrderTime: '2026-10-12T18:00:00Z',
    },
  ])(
    'holds last order and last tx or shows shift open at every request boundary ($label)',
    async ({ setup, openShiftIds, lastOrderTime }) => {
      // First run without mutation to discover the exact total request count.
      const baselineWorld = emptyWorld();
      setup(baselineWorld);
      const baseline = createFakeFirestore(baselineWorld);
      await readPeriod(baseline.firestore, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds,
        unknownOrders: async () => [],
      });
      const totalRequests = baseline.events.length;
      expect(totalRequests).toBeGreaterThan(3);

      let sawClosedWithOrder = false;
      let sawOpen = false;

      // Apply the close + last order + last tx right before the n-th request for every n.
      for (let triggerAt = 1; triggerAt <= totalRequests + 2; triggerAt += 1) {
        const world = emptyWorld();
        setup(world);
        let applied = false;
        const { firestore } = createFakeFirestore(world, {
          beforeRequest(n, current) {
            if (n === triggerAt && !applied) {
              applied = true;
              const existing = current.shifts.get('shift-target');
              if (existing !== undefined) {
                current.shifts.set('shift-target', {
                  ...existing,
                  isActive: false,
                  closingTime: '2026-10-12T18:05:00Z',
                  updateTime: '2026-10-12T18:05:00Z',
                });
              }
              addOrder(current, {
                id: 'order-last',
                shiftId: 'shift-target',
                timestamp: lastOrderTime,
                updateTime: '2026-10-12T18:04:00Z',
                total: 99,
              });
              addTx(current, {
                txId: 'tx-last',
                shiftId: 'shift-target',
                type: 2,
                amount: 5,
                timestamp: '2026-10-12T18:04:30Z',
                orderId: null,
              });
            }
          },
        });

        const snapshot = await readPeriod(firestore, {
          from: FROM,
          scanEnd: SCAN_END,
          openShiftIds,
          unknownOrders: async () => [],
        });

        const shift = snapshot.shifts.find((s) => s.id === 'shift-target');
        expect(shift).toBeDefined();
        const hasLastOrder = snapshot.orders.some((o) => o.id === 'order-last');
        const hasLastTx =
          shift?.transactions.some((t) => t.tx_id === 'tx-last') ?? false;

        if (shift?.is_active) {
          sawOpen = true;
        } else {
          expect(hasLastOrder, `triggerAt=${triggerAt}`).toBe(true);
          expect(hasLastTx, `triggerAt=${triggerAt}`).toBe(true);
          sawClosedWithOrder = true;
        }
      }

      expect(sawClosedWithOrder).toBe(true);
      expect(sawOpen).toBe(true);
    },
  );
});

// ---------------------------------------------------------------------------
// 4. Scale & paging: 3,500 orders in 70 shifts, >300, exactly 300, stuck/repeated cursor
// ---------------------------------------------------------------------------

describe('readPeriod scale and shift order cursor paging', () => {
  it('reads 3,500 orders across 70 shifts including >300 and exactly 300 in pre-from shifts', async () => {
    const world = emptyWorld();
    const FROM = '2026-10-01T00:00:00.000Z';
    const SCAN_END = '2026-11-10T00:00:00.000Z';
    const fromMs = Date.parse(FROM);
    let orderCounter = 0;

    // Shift 1 (opened before from): 350 orders (> 300, requires 2 cursor pages)
    addShift(world, {
      id: 'shift-001',
      openingTime: '2026-09-29T08:00:00Z',
      closingTime: '2026-09-30T22:00:00Z',
      isActive: false,
      updateTime: '2026-09-30T22:05:00Z',
    });
    for (let i = 0; i < 350; i += 1) {
      orderCounter += 1;
      addOrder(world, {
        id: `ord-${String(orderCounter).padStart(5, '0')}`,
        shiftId: 'shift-001',
        timestamp: new Date(
          Date.parse('2026-09-29T09:00:00Z') + i * 60_000,
        ).toISOString(),
        updateTime: '2026-09-30T22:00:00Z',
        total: 10,
      });
    }

    // Shift 2 (opened before from): exactly 300 orders (requires 2 queries, 2nd returns [])
    addShift(world, {
      id: 'shift-002',
      openingTime: '2026-09-30T08:00:00Z',
      closingTime: '2026-09-30T23:00:00Z',
      isActive: false,
      updateTime: '2026-09-30T23:05:00Z',
    });
    for (let i = 0; i < 300; i += 1) {
      orderCounter += 1;
      addOrder(world, {
        id: `ord-${String(orderCounter).padStart(5, '0')}`,
        shiftId: 'shift-002',
        timestamp: new Date(
          Date.parse('2026-09-30T09:00:00Z') + i * 60_000,
        ).toISOString(),
        updateTime: '2026-09-30T23:00:00Z',
        total: 10,
      });
    }

    // Remaining 68 shifts inside [from, scanEnd): total 2,850 orders (triggers order range bisection)
    const remainingOrders = 3500 - 350 - 300; // 2850
    for (let s = 3; s <= 70; s += 1) {
      const shiftId = `shift-${String(s).padStart(3, '0')}`;
      const shiftOpenMs = fromMs + (s - 3) * 12 * 60 * 60_000;
      addShift(world, {
        id: shiftId,
        openingTime: new Date(shiftOpenMs).toISOString(),
        closingTime: new Date(shiftOpenMs + 10 * 60 * 60_000).toISOString(),
        isActive: false,
        updateTime: new Date(shiftOpenMs + 10 * 60 * 60_000).toISOString(),
      });
      const count =
        Math.floor(remainingOrders / 68) +
        (s - 3 < remainingOrders % 68 ? 1 : 0);
      for (let i = 0; i < count; i += 1) {
        orderCounter += 1;
        addOrder(world, {
          id: `ord-${String(orderCounter).padStart(5, '0')}`,
          shiftId,
          timestamp: new Date(shiftOpenMs + (i + 1) * 60_000).toISOString(),
          updateTime: new Date(shiftOpenMs + 10 * 60 * 60_000).toISOString(),
          total: 12.5,
        });
      }
    }

    expect(orderCounter).toBe(3500);
    const { firestore, events } = createFakeFirestore(world);
    const snapshot = await readPeriod(firestore, {
      from: FROM,
      scanEnd: SCAN_END,
      openShiftIds: [],
      unknownOrders: async () => [],
    });

    expect(snapshot.shifts).toHaveLength(70);
    expect(snapshot.orders).toHaveLength(3500);
    expect(snapshot.missingShiftIds).toEqual([]);
    expect(snapshot.missingOrderIds).toEqual([]);

    // Verify shift-001 paged twice and shift-002 paged twice (second page empty)
    const s1Queries = events.filter((e) =>
      e.detail.startsWith('ordersByShift:shift-001:'),
    );
    const s2Queries = events.filter((e) =>
      e.detail.startsWith('ordersByShift:shift-002:'),
    );
    expect(s1Queries).toHaveLength(2);
    expect(s2Queries).toHaveLength(2);
  });

  it('fails when shift order cursor repeats or is stuck', async () => {
    const FROM = '2026-10-10T00:00:00.000Z';
    const SCAN_END = '2026-10-20T00:00:00.000Z';
    const shiftDoc = toShiftDoc({
      id: 'shift-early',
      openingTime: '2026-10-09T08:00:00Z',
      closingTime: '2026-10-09T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-09T18:00:00Z',
    });
    const fullPage = Array.from({ length: RANGE_LIMIT }, (_, i) =>
      toOrderDoc({
        id: `ord-${String(i).padStart(4, '0')}`,
        shiftId: 'shift-early',
        timestamp: '2026-10-09T10:00:00Z',
        updateTime: '2026-10-09T18:00:00Z',
        total: 5,
      }),
    );

    // Case 1: repeated page (returns same 300 orders again on page 2)
    let pageCalls = 0;
    const repeating: PosFirestore = {
      async list() {
        throw new Error('unused');
      },
      async listShiftTransactions() {
        return { documents: [] };
      },
      async getShift() {
        return shiftDoc;
      },
      async getOrder() {
        return null;
      },
      async queryOrders(body) {
        assertFirestoreReadAllowed('POST', QUERY_URL, body);
        const text = JSON.stringify(body);
        if (text.includes('"custody_shifts"')) {
          return text.includes('"DESCENDING"') ? [shiftDoc] : [];
        }
        if (text.includes('"EQUAL"')) {
          pageCalls += 1;
          return fullPage;
        }
        return [];
      },
    };
    await expect(
      readPeriod(repeating, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).rejects.toThrow(/repeated or stuck Firestore query cursor/);
    expect(pageCalls).toBe(2);

    // Case 2: stuck cursor (page 2 returns just the last document of page 1)
    let stuckCalls = 0;
    const stuck: PosFirestore = {
      ...repeating,
      async queryOrders(body) {
        assertFirestoreReadAllowed('POST', QUERY_URL, body);
        const text = JSON.stringify(body);
        if (text.includes('"custody_shifts"')) {
          return text.includes('"DESCENDING"') ? [shiftDoc] : [];
        }
        if (text.includes('"EQUAL"')) {
          stuckCalls += 1;
          const last = fullPage.at(-1);
          if (stuckCalls === 1) return fullPage;
          return last === undefined ? [] : [last];
        }
        return [];
      },
    };
    await expect(
      readPeriod(stuck, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).rejects.toThrow(/repeated or stuck Firestore query cursor/);
    expect(stuckCalls).toBe(2);
  });

  it('keeps the newer updateTime when an order arrives twice without failing', async () => {
    const FROM = '2026-10-10T00:00:00.000Z';
    const SCAN_END = '2026-10-20T00:00:00.000Z';
    const earlyShift = toShiftDoc({
      id: 'shift-early',
      openingTime: '2026-10-09T22:00:00Z',
      closingTime: '2026-10-10T06:00:00Z',
      isActive: false,
      updateTime: '2026-10-10T06:00:00Z',
    });
    const olderA = toOrderDoc({
      id: 'order-a',
      shiftId: 'shift-early',
      timestamp: '2026-10-10T01:00:00Z',
      updateTime: '2026-10-10T01:05:00Z',
      total: 10,
    });
    const newerA = toOrderDoc({
      id: 'order-a',
      shiftId: 'shift-early',
      timestamp: '2026-10-10T01:00:00Z',
      updateTime: '2026-10-10T02:00:00Z',
      total: 15,
    });
    const newerB = toOrderDoc({
      id: 'order-b',
      shiftId: 'shift-early',
      timestamp: '2026-10-10T01:10:00Z',
      updateTime: '2026-10-10T03:00:00Z',
      total: 40,
    });
    const olderB = toOrderDoc({
      id: 'order-b',
      shiftId: 'shift-early',
      timestamp: '2026-10-10T01:10:00Z',
      updateTime: '2026-10-10T01:15:00Z',
      total: 35,
    });

    const firestore: PosFirestore = {
      async list() {
        throw new Error('unused');
      },
      async listShiftTransactions() {
        return { documents: [] };
      },
      async getShift() {
        return earlyShift;
      },
      async getOrder() {
        return null;
      },
      async queryOrders(body) {
        assertFirestoreReadAllowed('POST', QUERY_URL, body);
        const text = JSON.stringify(body);
        if (text.includes('"custody_shifts"')) {
          return text.includes('"DESCENDING"') ? [earlyShift] : [];
        }
        if (text.includes('"EQUAL"')) {
          // Step 4 returns newerA and olderB
          return [newerA, olderB];
        }
        if (text.includes('"compositeFilter"')) {
          // Step 2 returns olderA and newerB
          return [olderA, newerB];
        }
        return [];
      },
    };

    const snapshot = await readPeriod(firestore, {
      from: FROM,
      scanEnd: SCAN_END,
      openShiftIds: [],
      unknownOrders: async () => [],
    });
    expect(snapshot.orders.map((o) => [o.id, o.total])).toEqual([
      ['order-a', '15.00'],
      ['order-b', '40.00'],
    ]);
  });
});

// ---------------------------------------------------------------------------
// 5. Refunds of orders from before `from`: known, unknown, missing, chains, cap
// ---------------------------------------------------------------------------

describe('readPeriod refund backfill', () => {
  const FROM = '2026-10-10T00:00:00.000Z';
  const SCAN_END = '2026-10-20T00:00:00.000Z';

  it('handles refunds for known, unknown (with its shift/orders/txs), and missing-in-POS orders', async () => {
    const world = emptyWorld();

    // Pad 10 shifts before from so old-shift is NOT read in step 1
    for (let i = 1; i <= 10; i += 1) {
      const day = String(i).padStart(2, '0');
      addShift(world, {
        id: `shift-pad-${day}`,
        openingTime: `2026-10-01T${day}:00:00Z`,
        closingTime: `2026-10-01T${day}:30:00Z`,
        isActive: false,
        updateTime: `2026-10-01T${day}:30:00Z`,
      });
    }

    // Current shift inside [from, scanEnd) with 3 refunds:
    // 1) order-known: already in mirror -> unknownOrders excludes it -> never fetched
    // 2) order-unknown: unknown to mirror -> fetched by GET, pulls in shift-old + sibling order + shift-old txs
    // 3) order-gone: unknown to mirror -> GET returns null -> goes into missingOrderIds
    addShift(world, {
      id: 'shift-now',
      openingTime: '2026-10-12T08:00:00Z',
      closingTime: '2026-10-12T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-12T18:00:00Z',
    });
    addTx(world, {
      txId: 'tx-1',
      shiftId: 'shift-now',
      type: REFUND_TX_TYPE,
      amount: 10,
      timestamp: '2026-10-12T10:00:00Z',
      orderId: 'order-known',
    });
    addTx(world, {
      txId: 'tx-2',
      shiftId: 'shift-now',
      type: REFUND_TX_TYPE,
      amount: 20,
      timestamp: '2026-10-12T11:00:00Z',
      orderId: 'order-unknown',
    });
    addTx(world, {
      txId: 'tx-3',
      shiftId: 'shift-now',
      type: REFUND_TX_TYPE,
      amount: 30,
      timestamp: '2026-10-12T12:00:00Z',
      orderId: 'order-gone',
    });

    // Old shift + orders + transactions
    addShift(world, {
      id: 'shift-old',
      openingTime: '2026-08-01T08:00:00Z',
      closingTime: '2026-08-01T18:00:00Z',
      isActive: false,
      updateTime: '2026-08-01T18:00:00Z',
    });
    addOrder(world, {
      id: 'order-known',
      shiftId: 'shift-other-old',
      timestamp: '2026-07-01T10:00:00Z',
      updateTime: '2026-07-01T10:05:00Z',
      total: 10,
    });
    addOrder(world, {
      id: 'order-unknown',
      shiftId: 'shift-old',
      timestamp: '2026-08-01T10:00:00Z',
      updateTime: '2026-08-01T10:05:00Z',
      total: 20,
    });
    addOrder(world, {
      id: 'order-old-sibling',
      shiftId: 'shift-old',
      timestamp: '2026-08-01T11:00:00Z',
      updateTime: '2026-08-01T11:05:00Z',
      total: 45,
    });
    addTx(world, {
      txId: 'tx-old-1',
      shiftId: 'shift-old',
      type: 2,
      amount: 5,
      timestamp: '2026-08-01T12:00:00Z',
      orderId: null,
    });

    const askedBatches: string[][] = [];
    const { firestore, events } = createFakeFirestore(world);
    const snapshot = await readPeriod(firestore, {
      from: FROM,
      scanEnd: SCAN_END,
      openShiftIds: [],
      unknownOrders: async (ids) => {
        askedBatches.push([...ids]);
        return ids.filter((id) => id !== 'order-known');
      },
    });

    expect(askedBatches).toEqual([
      ['order-gone', 'order-known', 'order-unknown'],
    ]);
    expect(snapshot.orders.map((o) => o.id)).toEqual([
      'order-old-sibling',
      'order-unknown',
    ]);
    expect(snapshot.missingOrderIds).toEqual(['order-gone']);
    expect(snapshot.missingShiftIds).toEqual([]);

    const oldShift = snapshot.shifts.find((s) => s.id === 'shift-old');
    expect(oldShift?.transactions.map((t) => t.tx_id)).toEqual(['tx-old-1']);

    // Verify shift-old document was read before its orders and transactions
    const shiftGetIdx = events.findIndex(
      (e) => e.op === 'getShift' && e.detail === 'shift-old',
    );
    const shiftOrdersIdx = events.findIndex(
      (e) =>
        e.op === 'query' && e.detail.startsWith('ordersByShift:shift-old:'),
    );
    const shiftTxIdx = events.findIndex(
      (e) =>
        e.op === 'listShiftTransactions' && e.detail.startsWith('shift-old:'),
    );
    expect(shiftGetIdx).toBeGreaterThan(-1);
    expect(shiftOrdersIdx).toBeGreaterThan(shiftGetIdx);
    expect(shiftTxIdx).toBeGreaterThan(shiftGetIdx);
  });

  it('fails when the refund chain passes MAX_REFUND_ROUNDS', async () => {
    const world = emptyWorld();
    for (let i = 1; i <= 10; i += 1) {
      const day = String(i).padStart(2, '0');
      addShift(world, {
        id: `shift-pad-${day}`,
        openingTime: `2026-10-01T${day}:00:00Z`,
        closingTime: `2026-10-01T${day}:30:00Z`,
        isActive: false,
        updateTime: `2026-10-01T${day}:30:00Z`,
      });
    }

    // Build a chain of length MAX_REFUND_ROUNDS + 1 hops
    for (let hop = 0; hop <= MAX_REFUND_ROUNDS + 1; hop += 1) {
      const shiftId = `shift-hop-${String(hop).padStart(2, '0')}`;
      const openingTime =
        hop === 0
          ? '2026-10-12T08:00:00Z'
          : new Date(
              Date.parse('2026-08-01T08:00:00Z') - hop * 24 * 60 * 60_000,
            ).toISOString();
      addShift(world, {
        id: shiftId,
        openingTime,
        closingTime: openingTime,
        isActive: false,
        updateTime: openingTime,
      });
      if (hop > 0) {
        addOrder(world, {
          id: `order-hop-${String(hop).padStart(2, '0')}`,
          shiftId,
          timestamp: openingTime,
          updateTime: openingTime,
          total: 10,
        });
      }
      if (hop <= MAX_REFUND_ROUNDS) {
        addTx(world, {
          txId: `tx-hop-${String(hop).padStart(2, '0')}`,
          shiftId,
          type: REFUND_TX_TYPE,
          amount: 10,
          timestamp: openingTime,
          orderId: `order-hop-${String(hop + 1).padStart(2, '0')}`,
        });
      }
    }

    const { firestore } = createFakeFirestore(world);
    await expect(
      readPeriod(firestore, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds: [],
        unknownOrders: async (ids) => ids,
      }),
    ).rejects.toThrow(/refund order backfill loop limit exceeded/);
  });

  it('fails if unknownOrders returns an id that was not asked for', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-1',
      openingTime: '2026-10-12T08:00:00Z',
      closingTime: '2026-10-12T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-12T18:00:00Z',
    });
    addTx(world, {
      txId: 'tx-1',
      shiftId: 'shift-1',
      type: REFUND_TX_TYPE,
      amount: 10,
      timestamp: '2026-10-12T12:00:00Z',
      orderId: 'order-asked',
    });

    const { firestore } = createFakeFirestore(world);
    await expect(
      readPeriod(firestore, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds: [],
        unknownOrders: async () => ['order-unsolicited'],
      }),
    ).rejects.toThrow(/unexpected unknown order id/);
  });
});

// ---------------------------------------------------------------------------
// 6. resolveDisappeared
// ---------------------------------------------------------------------------

const RESOLVE_SCAN_END = '2026-10-20T00:00:00.000Z';

describe('resolveDisappeared', () => {
  it('returns an order moved before from (with unknown shift and txs) and confirms only 404s as missing', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-known',
      openingTime: '2026-10-11T08:00:00Z',
      closingTime: '2026-10-11T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-11T18:00:00Z',
    });
    addShift(world, {
      id: 'shift-older',
      openingTime: '2026-09-01T08:00:00Z',
      closingTime: '2026-09-01T18:00:00Z',
      isActive: false,
      updateTime: '2026-09-01T18:00:00Z',
    });
    addTx(world, {
      txId: 'tx-older-1',
      shiftId: 'shift-older',
      type: REFUND_TX_TYPE,
      amount: 5,
      timestamp: '2026-09-01T12:00:00Z',
      orderId: 'order-moved-old-shift',
    });
    addOrder(world, {
      id: 'order-moved-known-shift',
      shiftId: 'shift-known',
      timestamp: '2026-09-05T10:00:00Z',
      updateTime: '2026-10-12T10:00:00Z',
      total: 50,
    });
    addOrder(world, {
      id: 'order-moved-old-shift',
      shiftId: 'shift-older',
      timestamp: '2026-09-01T10:00:00Z',
      updateTime: '2026-10-12T10:00:00Z',
      total: 75,
    });

    const { firestore, events } = createFakeFirestore(world);
    const result = await resolveDisappeared(firestore, {
      candidateIds: [
        'order-deleted',
        'order-moved-old-shift',
        'order-moved-known-shift',
        'order-deleted',
      ],
      completedShiftIds: ['shift-known'],
      unknownOrders: async () => [],
      scanEnd: RESOLVE_SCAN_END,
    });

    expect(result.orders.map((o) => o.id)).toEqual([
      'order-moved-known-shift',
      'order-moved-old-shift',
    ]);
    expect(result.shifts.map((s) => s.id)).toEqual(['shift-older']);
    expect(result.shifts[0]?.transactions.map((t) => t.tx_id)).toEqual([
      'tx-older-1',
    ]);
    expect(result.confirmedMissing).toEqual(['order-deleted']);
    expect(result.missingShiftIds).toEqual([]);
    // Never re-read knownShiftIds
    expect(
      events.some((e) => e.op === 'getShift' && e.detail === 'shift-known'),
    ).toBe(false);
  });

  it.each([
    {
      label: 'HTTP 403',
      response: () => new Response('denied', { status: 403 }),
      pattern: /^Firestore read failed: HTTP 403$/,
    },
    {
      label: 'HTTP 500',
      response: () => new Response('boom', { status: 500 }),
      pattern: /^Firestore read failed: HTTP 500$/,
    },
    {
      label: 'invalid JSON body',
      response: () => new Response('{not json', { status: 200 }),
      pattern: /^Firestore read failed: invalid response$/,
    },
    {
      label: 'broken order body (missing required fields)',
      response: () =>
        jsonResponse({
          name: `${DOC}/orders/order-z-broken`,
          updateTime: '2026-10-12T10:00:00Z',
          fields: { status: { stringValue: 'complete' } },
        }),
      pattern: /^shift id is required$/,
    },
    {
      label: 'wrong document id in response',
      response: () =>
        jsonResponse(
          toOrderDoc({
            id: 'order-different',
            shiftId: 'shift-1',
            timestamp: '2026-10-12T10:00:00Z',
            updateTime: '2026-10-12T10:00:00Z',
            total: 10,
          }),
        ),
      pattern: /^Firestore read failed: invalid response$/,
    },
  ])(
    'fails the whole call and confirms nothing when a read fails with $label',
    async ({ response, pattern }) => {
      // `order-deleted` sorts before `order-z-broken`: the 404 is answered
      // first, and the failure comes after a successful "not found".
      const requested: string[] = [];
      const client = createPosFirestore('test-token', async (url) => {
        requested.push(url);
        if (url.includes('/orders/order-deleted?')) {
          return new Response('missing', { status: 404 });
        }
        return response();
      });

      await expect(
        resolveDisappeared(client, {
          candidateIds: ['order-z-broken', 'order-deleted'],
          completedShiftIds: [],
          unknownOrders: async () => [],
          scanEnd: RESOLVE_SCAN_END,
        }),
      ).rejects.toThrow(pattern);
      expect(requested).toHaveLength(2);
      expect(requested[0]).toContain('/orders/order-deleted?');
    },
  );
});

// ---------------------------------------------------------------------------
// 7. Completeness per shift (review findings 1, 2, 3, 5, 7)
// ---------------------------------------------------------------------------

// Independent of the source: every shift that a result shows as closed holds
// exactly the orders and transactions that the POS holds for it at the end.
function expectClosedShiftsMatchSource(
  shifts: readonly PosShiftIngest[],
  orders: readonly PosOrderIngest[],
  world: FakeWorld,
  label: string,
): number {
  let checked = 0;
  for (const shift of shifts) {
    if (shift.is_active) {
      continue;
    }
    checked += 1;
    const source = [...world.orders.values()]
      .filter((order) => order.shiftId === shift.id)
      .sort((a, b) => compareId(a.id, b.id));
    const got = orders
      .filter((order) => order.shift_id === shift.id)
      .sort((a, b) => compareId(a.id, b.id));
    expect(
      got.map((order) => order.id),
      `${label}: orders of closed shift ${shift.id}`,
    ).toEqual(source.map((order) => order.id));
    expect(
      got.map((order) => Number(order.total)),
      `${label}: totals of closed shift ${shift.id}`,
    ).toEqual(source.map((order) => order.total));
    const sourceTxIds = (world.transactions.get(shift.id) ?? [])
      .map((tx) => tx.txId)
      .sort(compareId);
    expect(
      shift.transactions.map((tx) => tx.tx_id).sort(compareId),
      `${label}: transactions of closed shift ${shift.id}`,
    ).toEqual(sourceTxIds);
  }
  return checked;
}

const FIX_FROM = '2026-10-10T00:00:00.000Z';
const FIX_SCAN_END = '2026-10-20T00:00:00.000Z';

function addPaddingShifts(world: FakeWorld): void {
  for (let i = 1; i <= 10; i += 1) {
    const hour = String(i).padStart(2, '0');
    addShift(world, {
      id: `shift-pad-${hour}`,
      openingTime: `2026-10-01T${hour}:00:00Z`,
      closingTime: `2026-10-01T${hour}:30:00Z`,
      isActive: false,
      updateTime: `2026-10-01T${hour}:30:00Z`,
    });
  }
}

function closeWorldShift(world: FakeWorld, id: string, at: string): void {
  const shift = world.shifts.get(id);
  if (shift !== undefined) {
    world.shifts.set(id, {
      ...shift,
      isActive: false,
      closingTime: at,
      updateTime: at,
    });
  }
}

describe('readPeriod completes every shift it returns', () => {
  it('drops an order that was deleted before its shift closed (finding 1)', async () => {
    const world = emptyWorld();
    addPaddingShifts(world);
    addShift(world, {
      id: 'shift-old',
      openingTime: '2026-08-01T08:00:00Z',
      closingTime: null,
      isActive: true,
      updateTime: '2026-08-01T08:00:00Z',
    });
    for (const [id, timestamp] of [
      ['order-gone', '2026-10-12T10:00:00Z'],
      ['order-stay', '2026-10-12T11:00:00Z'],
    ] as const) {
      addOrder(world, {
        id,
        shiftId: 'shift-old',
        timestamp,
        updateTime: timestamp,
        total: 10,
      });
    }
    let applied = false;
    const { firestore } = createFakeFirestore(world, {
      beforeRequest(_n, current, op, detail) {
        if (!applied && op === 'getShift' && detail === 'shift-old') {
          applied = true;
          current.orders.delete('order-gone');
          closeWorldShift(current, 'shift-old', '2026-10-12T12:00:00Z');
        }
      },
    });
    const snapshot = await readPeriod(firestore, {
      from: FIX_FROM,
      scanEnd: FIX_SCAN_END,
      openShiftIds: [],
      unknownOrders: async () => [],
    });
    expect(applied).toBe(true);
    expect(snapshot.shifts.find((s) => s.id === 'shift-old')?.is_active).toBe(
      false,
    );
    expect(snapshot.orders.map((o) => o.id)).toEqual(['order-stay']);
  });

  it('drops a refunded order that was deleted before its shift closed (finding 1, refund path)', async () => {
    const world = emptyWorld();
    addPaddingShifts(world);
    addShift(world, {
      id: 'shift-now',
      openingTime: '2026-10-12T08:00:00Z',
      closingTime: '2026-10-12T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-12T18:00:00Z',
    });
    addTx(world, {
      txId: 'tx-refund',
      shiftId: 'shift-now',
      type: REFUND_TX_TYPE,
      amount: 10,
      timestamp: '2026-10-12T10:00:00Z',
      orderId: 'order-r1',
    });
    addShift(world, {
      id: 'shift-t',
      openingTime: '2026-08-01T08:00:00Z',
      closingTime: null,
      isActive: true,
      updateTime: '2026-08-01T08:00:00Z',
    });
    for (const id of ['order-r1', 'order-r2']) {
      addOrder(world, {
        id,
        shiftId: 'shift-t',
        timestamp: '2026-08-01T10:00:00Z',
        updateTime: '2026-08-01T10:00:00Z',
        total: 10,
      });
    }
    let applied = false;
    const { firestore } = createFakeFirestore(world, {
      beforeRequest(_n, current, op, detail) {
        if (!applied && op === 'getShift' && detail === 'shift-t') {
          applied = true;
          current.orders.delete('order-r1');
          closeWorldShift(current, 'shift-t', '2026-10-12T12:00:00Z');
        }
      },
    });
    const snapshot = await readPeriod(firestore, {
      from: FIX_FROM,
      scanEnd: FIX_SCAN_END,
      openShiftIds: [],
      unknownOrders: async (ids) => ids,
    });
    expect(applied).toBe(true);
    expect(snapshot.orders.map((o) => o.id)).toEqual(['order-r2']);
    expect(snapshot.missingOrderIds).toEqual(['order-r1']);
    expect(snapshot.shifts.find((s) => s.id === 'shift-t')?.is_active).toBe(
      false,
    );
  });

  it('reads the orders of a shift opened inside the period when an order time was moved before it (finding 2)', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-in',
      openingTime: '2026-10-10T09:01:00Z',
      closingTime: '2026-10-10T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-10T18:00:00Z',
    });
    addOrder(world, {
      id: 'order-moved',
      shiftId: 'shift-in',
      timestamp: '2026-10-09T23:59:00Z',
      updateTime: '2026-10-10T09:30:00Z',
      total: 33,
    });
    addOrder(world, {
      id: 'order-normal',
      shiftId: 'shift-in',
      timestamp: '2026-10-10T10:00:00Z',
      updateTime: '2026-10-10T10:00:00Z',
      total: 12,
    });
    const { firestore } = createFakeFirestore(world);
    const snapshot = await readPeriod(firestore, {
      from: FIX_FROM,
      scanEnd: FIX_SCAN_END,
      openShiftIds: [],
      unknownOrders: async () => [],
    });
    expect(snapshot.orders.map((o) => o.id)).toEqual([
      'order-moved',
      'order-normal',
    ]);
  });

  it('does not list a refunded order as missing when it was found later (finding 5)', async () => {
    const world = emptyWorld();
    addPaddingShifts(world);
    addShift(world, {
      id: 'shift-now',
      openingTime: '2026-10-12T08:00:00Z',
      closingTime: '2026-10-12T18:00:00Z',
      isActive: false,
      updateTime: '2026-10-12T18:00:00Z',
    });
    for (const id of ['order-a', 'order-b']) {
      addTx(world, {
        txId: `tx-${id}`,
        shiftId: 'shift-now',
        type: REFUND_TX_TYPE,
        amount: 10,
        timestamp: '2026-10-12T10:00:00Z',
        orderId: id,
      });
    }
    addShift(world, {
      id: 'shift-new',
      openingTime: '2026-09-01T08:00:00Z',
      closingTime: null,
      isActive: true,
      updateTime: '2026-09-01T08:00:00Z',
    });
    addOrder(world, {
      id: 'order-b',
      shiftId: 'shift-new',
      timestamp: '2026-09-01T10:00:00Z',
      updateTime: '2026-09-01T10:00:00Z',
      total: 20,
    });
    let applied = false;
    const { firestore } = createFakeFirestore(world, {
      beforeRequest(_n, current, op, detail) {
        if (
          !applied &&
          op === 'query' &&
          detail.startsWith('ordersByShift:shift-new:')
        ) {
          applied = true;
          addOrder(current, {
            id: 'order-a',
            shiftId: 'shift-new',
            timestamp: '2026-09-01T11:00:00Z',
            updateTime: '2026-09-01T11:00:00Z',
            total: 10,
          });
        }
      },
    });
    const snapshot = await readPeriod(firestore, {
      from: FIX_FROM,
      scanEnd: FIX_SCAN_END,
      openShiftIds: [],
      unknownOrders: async (ids) => ids,
    });
    expect(applied).toBe(true);
    expect(snapshot.orders.map((o) => o.id)).toEqual(['order-a', 'order-b']);
    expect(snapshot.missingOrderIds).toEqual([]);
  });

  it('fails with invalidPeriod when both ends fall into one millisecond (finding 7)', async () => {
    const world = emptyWorld();
    const { firestore, events } = createFakeFirestore(world);
    await expect(
      readPeriod(firestore, {
        from: '2026-10-10T00:00:00.000100Z',
        scanEnd: '2026-10-10T00:00:00.000900Z',
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).rejects.toThrow(/sync period end must be after start/);
    expect(events).toHaveLength(0);

    // Two different milliseconds are a valid period.
    await expect(
      readPeriod(firestore, {
        from: '2026-10-10T00:00:00.000Z',
        scanEnd: '2026-10-10T00:00:00.001Z',
        openShiftIds: [],
        unknownOrders: async () => [],
      }),
    ).resolves.toMatchObject({ shifts: [], orders: [] });
  });

  it('reads the shift range by bisection when more than 300 shifts opened inside the period', async () => {
    const world = emptyWorld();
    const fromMs = Date.parse(FIX_FROM);
    for (let i = 0; i < 640; i += 1) {
      const openMs = fromMs + (i + 1) * 60_000;
      addShift(world, {
        id: `shift-many-${String(i).padStart(4, '0')}`,
        openingTime: new Date(openMs).toISOString(),
        closingTime: new Date(openMs + 30_000).toISOString(),
        isActive: false,
        updateTime: new Date(openMs + 30_000).toISOString(),
      });
    }
    const { firestore, events } = createFakeFirestore(world);
    const snapshot = await readPeriod(firestore, {
      from: FIX_FROM,
      scanEnd: FIX_SCAN_END,
      openShiftIds: [],
      unknownOrders: async () => [],
    });
    expect(snapshot.shifts).toHaveLength(640);
    expect(
      events.filter((e) => e.detail.startsWith('shiftsRange:')).length,
    ).toBeGreaterThan(1);
  });

  it('needs about three requests per shift: 36 shifts with 100 orders each', async () => {
    const world = emptyWorld();
    const fromMs = Date.parse(FIX_FROM);
    for (let s = 0; s < 36; s += 1) {
      const openMs = fromMs + s * 6 * 3_600_000;
      const shiftId = `shift-cnt-${String(s).padStart(2, '0')}`;
      addShift(world, {
        id: shiftId,
        openingTime: new Date(openMs).toISOString(),
        closingTime: new Date(openMs + 5 * 3_600_000).toISOString(),
        isActive: false,
        updateTime: new Date(openMs + 5 * 3_600_000).toISOString(),
      });
      for (let i = 0; i < 100; i += 1) {
        addOrder(world, {
          id: `ord-cnt-${String(s).padStart(2, '0')}-${String(i).padStart(3, '0')}`,
          shiftId,
          timestamp: new Date(openMs + (i + 1) * 60_000).toISOString(),
          updateTime: new Date(openMs + 5 * 3_600_000).toISOString(),
          total: 7,
        });
      }
    }
    const { firestore, events } = createFakeFirestore(world);
    const snapshot = await readPeriod(firestore, {
      from: FIX_FROM,
      scanEnd: '2026-11-20T00:00:00.000Z',
      openShiftIds: [],
      unknownOrders: async () => [],
    });
    expect(snapshot.shifts).toHaveLength(36);
    expect(snapshot.orders).toHaveLength(3600);
    // Per shift: one by-shift read and one transaction read. The fixed part is
    // the shift range, the two probes, the ten-before query and the order range
    // bisection. A read per order (3,600) or per order and shift would break it.
    expect(events.length).toBeLessThanOrEqual(36 * 3 + REQUEST_FIXED_MARGIN);
  });
});

const REQUEST_FIXED_MARGIN = 40;

describe('resolveDisappeared completes the shifts it names', () => {
  it('reads the other orders and the refunds of a named shift that closed just before its document was read (finding 3)', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-t',
      openingTime: '2026-09-01T08:00:00Z',
      closingTime: null,
      isActive: true,
      updateTime: '2026-09-01T08:00:00Z',
    });
    addOrder(world, {
      id: 'order-moved',
      shiftId: 'shift-t',
      timestamp: '2026-09-01T10:00:00Z',
      updateTime: '2026-10-12T10:00:00Z',
      total: 50,
    });
    addTx(world, {
      txId: 'tx-t-refund',
      shiftId: 'shift-t',
      type: REFUND_TX_TYPE,
      amount: 5,
      timestamp: '2026-09-01T12:00:00Z',
      orderId: 'order-w',
    });
    addShift(world, {
      id: 'shift-u',
      openingTime: '2026-08-01T08:00:00Z',
      closingTime: '2026-08-01T18:00:00Z',
      isActive: false,
      updateTime: '2026-08-01T18:00:00Z',
    });
    for (const id of ['order-w', 'order-u2']) {
      addOrder(world, {
        id,
        shiftId: 'shift-u',
        timestamp: '2026-08-01T10:00:00Z',
        updateTime: '2026-08-01T10:00:00Z',
        total: 8,
      });
    }
    addTx(world, {
      txId: 'tx-u-1',
      shiftId: 'shift-u',
      type: 2,
      amount: 3,
      timestamp: '2026-08-01T12:00:00Z',
      orderId: null,
    });
    let applied = false;
    const asked: string[][] = [];
    const { firestore } = createFakeFirestore(world, {
      beforeRequest(_n, current, op, detail) {
        if (!applied && op === 'getShift' && detail === 'shift-t') {
          applied = true;
          addOrder(current, {
            id: 'order-last',
            shiftId: 'shift-t',
            timestamp: '2026-09-01T20:00:00Z',
            updateTime: '2026-09-01T20:00:00Z',
            total: 9,
          });
          addTx(current, {
            txId: 'tx-t-last',
            shiftId: 'shift-t',
            type: 2,
            amount: 9,
            timestamp: '2026-09-01T20:00:00Z',
            orderId: null,
          });
          closeWorldShift(current, 'shift-t', '2026-09-01T21:00:00Z');
        }
      },
    });
    const result = await resolveDisappeared(firestore, {
      candidateIds: ['order-moved', 'order-deleted'],
      completedShiftIds: ['shift-other'],
      unknownOrders: async (ids) => {
        asked.push([...ids]);
        return ids;
      },
      scanEnd: FIX_SCAN_END,
    });
    expect(applied).toBe(true);
    expect(result.confirmedMissing).toEqual(['order-deleted']);
    expect(result.orders.map((o) => o.id)).toEqual([
      'order-last',
      'order-moved',
      'order-u2',
      'order-w',
    ]);
    expect(result.shifts.map((s) => s.id)).toEqual(['shift-t', 'shift-u']);
    expect(result.shifts[0]?.is_active).toBe(false);
    expect(result.shifts[0]?.transactions.map((t) => t.tx_id)).toEqual([
      'tx-t-last',
      'tx-t-refund',
    ]);
    expect(result.shifts[1]?.transactions.map((t) => t.tx_id)).toEqual([
      'tx-u-1',
    ]);
    expect(asked).toEqual([['order-w']]);
    expect(result.missingShiftIds).toEqual([]);
    expect(result.missingOrderIds).toEqual([]);
  });

  it('completes a shift that the mirror knows when this run did not complete it', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-known',
      openingTime: '2026-09-01T08:00:00Z',
      closingTime: '2026-09-01T21:00:00Z',
      isActive: false,
      updateTime: '2026-09-01T21:00:00Z',
    });
    addOrder(world, {
      id: 'order-moved',
      shiftId: 'shift-known',
      timestamp: '2026-09-01T10:00:00Z',
      updateTime: '2026-10-12T10:00:00Z',
      total: 50,
    });
    addOrder(world, {
      id: 'order-sibling',
      shiftId: 'shift-known',
      timestamp: '2026-09-01T11:00:00Z',
      updateTime: '2026-09-01T11:00:00Z',
      total: 5,
    });
    const { firestore } = createFakeFirestore(world);
    const result = await resolveDisappeared(firestore, {
      candidateIds: ['order-moved'],
      completedShiftIds: [],
      unknownOrders: async () => [],
      scanEnd: FIX_SCAN_END,
    });
    expect(result.orders.map((o) => o.id)).toEqual([
      'order-moved',
      'order-sibling',
    ]);
    expect(result.shifts.map((s) => s.id)).toEqual(['shift-known']);
  });

  it('removes a candidate that is deleted before its named shift closes and confirms it missing', async () => {
    const world = emptyWorld();
    addShift(world, {
      id: 'shift-t',
      openingTime: '2026-09-01T08:00:00Z',
      closingTime: null,
      isActive: true,
      updateTime: '2026-09-01T08:00:00Z',
    });
    addOrder(world, {
      id: 'order-cand',
      shiftId: 'shift-t',
      timestamp: '2026-09-01T10:00:00Z',
      updateTime: '2026-09-01T10:00:00Z',
      total: 5,
    });
    let applied = false;
    const { firestore } = createFakeFirestore(world, {
      beforeRequest(_n, current, op, detail) {
        if (!applied && op === 'getShift' && detail === 'shift-t') {
          applied = true;
          current.orders.delete('order-cand');
          closeWorldShift(current, 'shift-t', '2026-09-01T21:00:00Z');
        }
      },
    });
    const result = await resolveDisappeared(firestore, {
      candidateIds: ['order-cand'],
      completedShiftIds: [],
      unknownOrders: async () => [],
      scanEnd: FIX_SCAN_END,
    });
    expect(applied).toBe(true);
    expect(result.orders).toEqual([]);
    expect(result.confirmedMissing).toEqual(['order-cand']);
    expect(result.shifts.map((s) => s.id)).toEqual(['shift-t']);
  });
});

// ---------------------------------------------------------------------------
// 8. A change before the n-th request, for every n
// ---------------------------------------------------------------------------

type InterleavingCase = {
  label: string;
  setup: (world: FakeWorld) => void;
  change: (world: FakeWorld) => void;
  openShiftIds?: string[];
};

function twoShiftMoveCase(
  label: string,
  fromShift: string,
  toShift: string,
): InterleavingCase {
  return {
    label,
    setup: (world) => {
      // Both shifts are older than the ten newest before `from`: they are
      // named only by orders of the period.
      addPaddingShifts(world);
      for (const [id, openingTime] of [
        ['shift-a', '2026-08-01T08:00:00Z'],
        ['shift-b', '2026-08-02T08:00:00Z'],
      ] as const) {
        addShift(world, {
          id,
          openingTime,
          closingTime: null,
          isActive: true,
          updateTime: openingTime,
        });
      }
      addOrder(world, {
        id: 'order-x',
        shiftId: fromShift,
        timestamp: '2026-10-12T10:00:00Z',
        updateTime: '2026-10-12T10:00:00Z',
        total: 11,
      });
      addOrder(world, {
        id: 'order-y',
        shiftId: toShift,
        timestamp: '2026-10-12T11:00:00Z',
        updateTime: '2026-10-12T11:00:00Z',
        total: 22,
      });
    },
    change: (world) => {
      const moved = world.orders.get('order-x');
      if (moved !== undefined) {
        world.orders.set('order-x', {
          ...moved,
          shiftId: toShift,
          updateTime: '2026-10-12T12:00:00Z',
        });
      }
      closeWorldShift(world, 'shift-a', '2026-10-12T12:05:00Z');
      closeWorldShift(world, 'shift-b', '2026-10-12T12:06:00Z');
    },
  };
}

const INTERLEAVING_CASES: InterleavingCase[] = [
  {
    label: 'an order is deleted before the shift closes',
    setup: (world) => {
      addPaddingShifts(world);
      addShift(world, {
        id: 'shift-target',
        openingTime: '2026-08-01T08:00:00Z',
        closingTime: null,
        isActive: true,
        updateTime: '2026-08-01T08:00:00Z',
      });
      for (const [id, timestamp] of [
        ['order-gone', '2026-10-12T10:00:00Z'],
        ['order-stay', '2026-10-12T11:00:00Z'],
      ] as const) {
        addOrder(world, {
          id,
          shiftId: 'shift-target',
          timestamp,
          updateTime: timestamp,
          total: 10,
        });
      }
    },
    change: (world) => {
      world.orders.delete('order-gone');
      closeWorldShift(world, 'shift-target', '2026-10-12T12:00:00Z');
    },
  },
  {
    label: 'an order time moves before the opening of the shift',
    setup: (world) => {
      addShift(world, {
        id: 'shift-target',
        openingTime: '2026-10-12T08:00:00Z',
        closingTime: null,
        isActive: true,
        updateTime: '2026-10-12T08:00:00Z',
      });
      for (const [id, timestamp] of [
        ['order-moves', '2026-10-12T09:00:00Z'],
        ['order-stays', '2026-10-12T10:00:00Z'],
      ] as const) {
        addOrder(world, {
          id,
          shiftId: 'shift-target',
          timestamp,
          updateTime: timestamp,
          total: 10,
        });
      }
    },
    change: (world) => {
      const order = world.orders.get('order-moves');
      if (order !== undefined) {
        world.orders.set('order-moves', {
          ...order,
          timestamp: '2026-10-09T10:00:00Z',
          updateTime: '2026-10-12T11:00:00Z',
        });
      }
      closeWorldShift(world, 'shift-target', '2026-10-12T12:00:00Z');
    },
  },
  {
    label: 'a shift opens inside the period, gets orders and closes',
    setup: (world) => {
      addPaddingShifts(world);
      addShift(world, {
        id: 'shift-base',
        openingTime: '2026-10-11T08:00:00Z',
        closingTime: '2026-10-11T18:00:00Z',
        isActive: false,
        updateTime: '2026-10-11T18:00:00Z',
      });
    },
    change: (world) => {
      addShift(world, {
        id: 'shift-late',
        openingTime: '2026-10-13T08:00:00Z',
        closingTime: '2026-10-13T18:00:00Z',
        isActive: false,
        updateTime: '2026-10-13T18:00:00Z',
      });
      addOrder(world, {
        id: 'order-late-in',
        shiftId: 'shift-late',
        timestamp: '2026-10-13T09:00:00Z',
        updateTime: '2026-10-13T09:00:00Z',
        total: 5,
      });
      addOrder(world, {
        id: 'order-late-before',
        shiftId: 'shift-late',
        timestamp: '2026-10-09T09:00:00Z',
        updateTime: '2026-10-13T09:30:00Z',
        total: 6,
      });
      addTx(world, {
        txId: 'tx-late',
        shiftId: 'shift-late',
        type: 2,
        amount: 5,
        timestamp: '2026-10-13T09:00:00Z',
        orderId: null,
      });
    },
  },
  {
    label: 'a refund is added and the shift closes',
    setup: (world) => {
      addShift(world, {
        id: 'shift-target',
        openingTime: '2026-10-12T08:00:00Z',
        closingTime: null,
        isActive: true,
        updateTime: '2026-10-12T08:00:00Z',
      });
      addOrder(world, {
        id: 'order-1',
        shiftId: 'shift-target',
        timestamp: '2026-10-12T09:00:00Z',
        updateTime: '2026-10-12T09:00:00Z',
        total: 10,
      });
      addTx(world, {
        txId: 'tx-first',
        shiftId: 'shift-target',
        type: 2,
        amount: 10,
        timestamp: '2026-10-12T09:01:00Z',
        orderId: null,
      });
    },
    change: (world) => {
      addTx(world, {
        txId: 'tx-refund-late',
        shiftId: 'shift-target',
        type: REFUND_TX_TYPE,
        amount: 4,
        timestamp: '2026-10-12T11:00:00Z',
        orderId: 'order-1',
      });
      addTx(world, {
        txId: 'tx-refund-ghost',
        shiftId: 'shift-target',
        type: REFUND_TX_TYPE,
        amount: 4,
        timestamp: '2026-10-12T11:01:00Z',
        orderId: 'order-ghost',
      });
      closeWorldShift(world, 'shift-target', '2026-10-12T12:00:00Z');
    },
  },
  twoShiftMoveCase(
    'an order moves from shift-a to shift-b',
    'shift-a',
    'shift-b',
  ),
  twoShiftMoveCase(
    'an order moves from shift-b to shift-a',
    'shift-b',
    'shift-a',
  ),
];

describe('readPeriod with a change before the n-th request', () => {
  it.each(INTERLEAVING_CASES)(
    'a closed shift holds what the POS holds at the end, for every n ($label)',
    async ({ setup, change, openShiftIds }) => {
      const run = async (
        triggerAt: number,
      ): Promise<{
        snapshot: PeriodSnapshot;
        world: FakeWorld;
        requests: number;
      }> => {
        const world = emptyWorld();
        setup(world);
        let applied = false;
        const { firestore, events } = createFakeFirestore(world, {
          beforeRequest(n, current) {
            if (n === triggerAt && !applied) {
              applied = true;
              change(current);
            }
          },
        });
        const snapshot = await readPeriod(firestore, {
          from: FIX_FROM,
          scanEnd: FIX_SCAN_END,
          openShiftIds: openShiftIds ?? [],
          unknownOrders: async (ids) => ids,
        });
        return { snapshot, world, requests: events.length };
      };

      const baseline = await run(Number.MAX_SAFE_INTEGER);
      let closedChecked = 0;
      for (
        let triggerAt = 1;
        triggerAt <= baseline.requests + 2;
        triggerAt += 1
      ) {
        const { snapshot, world } = await run(triggerAt);
        closedChecked += expectClosedShiftsMatchSource(
          snapshot.shifts,
          snapshot.orders,
          world,
          `triggerAt=${triggerAt}`,
        );
        expect(
          snapshot.missingOrderIds.filter((id) =>
            snapshot.orders.some((o) => o.id === id),
          ),
        ).toEqual([]);
      }
      expect(closedChecked).toBeGreaterThan(0);
    },
  );
});

// ---------------------------------------------------------------------------
// 9. Seeded random tests. The expected values are calculated from the fake's
//    own data here, with no constants or mappers from the source.
// ---------------------------------------------------------------------------

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randInt(rng: () => number, min: number, max: number): number {
  return min + Math.floor(rng() * (max - min + 1));
}

function pick<T>(rng: () => number, items: readonly T[]): T | undefined {
  return items.length === 0
    ? undefined
    : items[randInt(rng, 0, items.length - 1)];
}

const RANDOM_FROM = '2026-10-10T00:00:00.000Z';
const RANDOM_SCAN_END = '2026-10-20T00:00:00.000Z';
const RANDOM_FROM_MS = Date.parse(RANDOM_FROM);
const RANDOM_SCAN_END_MS = Date.parse(RANDOM_SCAN_END);
const DAY_MS = 24 * 60 * 60_000;
const HOUR_MS = 60 * 60_000;
// Rules of the reader, written again here on purpose.
const REFUND_TYPE = 3;
const NEWEST_BEFORE_FROM = 10;
const MAX_ROUNDS = 10;

type Clock = { tick: number };

function stamp(clock: Clock): string {
  clock.tick += 1;
  return new Date(
    Date.parse('2026-11-01T00:00:00Z') + clock.tick * 1000,
  ).toISOString();
}

type RandomWorld = {
  world: FakeWorld;
  allOrderIds: string[];
  openShiftIds: string[];
  mirrorKnown: Set<string>;
};

function buildRandomWorld(
  rng: () => number,
  trial: number,
  clock: Clock,
): RandomWorld {
  const world = emptyWorld();
  const shiftCount = randInt(rng, 0, 22);
  const shiftIds: string[] = [];
  const tag = String(trial).padStart(3, '0');

  for (let i = 0; i < shiftCount; i += 1) {
    const id = `s-${tag}-${String(i).padStart(2, '0')}`;
    const openMs =
      rng() < 0.55
        ? RANDOM_FROM_MS - randInt(rng, 1, 30 * 24) * HOUR_MS - i * 1000
        : randInt(rng, RANDOM_FROM_MS, RANDOM_SCAN_END_MS - HOUR_MS);
    const isActive = rng() < 0.5;
    const closeMs = isActive
      ? null
      : Math.min(
          RANDOM_SCAN_END_MS - 1000,
          openMs + randInt(rng, 1, 12) * HOUR_MS,
        );
    addShift(world, {
      id,
      openingTime: new Date(openMs).toISOString(),
      closingTime: closeMs === null ? null : new Date(closeMs).toISOString(),
      isActive,
      updateTime: stamp(clock),
    });
    shiftIds.push(id);
  }

  const allOrderIds: string[] = [];
  const orderCount = randInt(rng, 0, 40);
  for (let i = 0; i < orderCount; i += 1) {
    const id = `o-${tag}-${String(i).padStart(2, '0')}`;
    const orphan = shiftIds.length === 0 || rng() < 0.05;
    const shiftId = orphan
      ? `s-missing-${trial}-${i % 2}`
      : (pick(rng, shiftIds) ?? 's-missing');
    const shift = world.shifts.get(shiftId);
    const moveRoll = rng();
    let orderMs: number;
    if (moveRoll < 0.2 && shift !== undefined) {
      orderMs = RANDOM_FROM_MS - randInt(rng, 1, 20 * 24) * HOUR_MS;
    } else if (moveRoll < 0.35) {
      orderMs = randInt(rng, RANDOM_FROM_MS, RANDOM_SCAN_END_MS - 1000);
    } else if (shift !== undefined) {
      orderMs = Math.min(
        RANDOM_SCAN_END_MS - 1000,
        Date.parse(shift.openingTime) + randInt(rng, 0, 8 * HOUR_MS),
      );
    } else {
      orderMs = randInt(
        rng,
        RANDOM_FROM_MS - 10 * DAY_MS,
        RANDOM_SCAN_END_MS - 1000,
      );
    }
    addOrder(world, {
      id,
      shiftId,
      timestamp: new Date(orderMs).toISOString(),
      updateTime: stamp(clock),
      total: randInt(rng, 5, 250),
    });
    allOrderIds.push(id);
  }

  for (const shiftId of shiftIds) {
    const shift = world.shifts.get(shiftId);
    if (shift === undefined) {
      continue;
    }
    const baseMs = Date.parse(shift.openingTime);
    const txCount = randInt(rng, 0, 4);
    for (let t = 0; t < txCount; t += 1) {
      const roll = rng();
      const type = roll < 0.3 ? 0 : roll < 0.5 ? 2 : REFUND_TYPE;
      let orderId: string | null = null;
      if (type === REFUND_TYPE) {
        const target = rng();
        if (target < 0.15) {
          orderId = `o-ghost-${trial}-${t}`;
        } else if (target >= 0.25) {
          orderId = pick(rng, allOrderIds) ?? null;
        }
      } else if (type === 0 && rng() < 0.5) {
        orderId = pick(rng, allOrderIds) ?? null;
      }
      addTx(world, {
        txId: `tx-${shiftId}-${t}`,
        shiftId,
        type,
        amount: randInt(rng, 1, 100),
        timestamp: new Date(
          Math.min(RANDOM_SCAN_END_MS - 1000, baseMs + (t + 1) * 60_000),
        ).toISOString(),
        orderId,
      });
    }
  }

  const openShiftIds: string[] = [];
  for (const id of shiftIds) {
    if (rng() < 0.15) openShiftIds.push(id);
  }
  if (rng() < 0.25) {
    openShiftIds.push(`s-open-gone-${trial}`);
  }
  const mirrorKnown = new Set<string>();
  for (const id of allOrderIds) {
    if (rng() < 0.4) mirrorKnown.add(id);
  }
  return { world, allOrderIds, openShiftIds, mirrorKnown };
}

// --- static worlds: the full result, calculated from the rules ---------------

type Projection = {
  shifts: Array<{ id: string; active: boolean; txIds: string[] }>;
  orders: Array<{ id: string; shiftId: string; total: number }>;
  missingShiftIds: string[];
  missingOrderIds: string[];
  confirmedMissing?: string[];
};

function projectResult(result: {
  shifts: readonly PosShiftIngest[];
  orders: readonly PosOrderIngest[];
  missingShiftIds: readonly string[];
  missingOrderIds: readonly string[];
  confirmedMissing?: readonly string[];
}): Projection {
  const projection: Projection = {
    shifts: result.shifts.map((s) => ({
      id: s.id,
      active: s.is_active,
      txIds: s.transactions.map((t) => t.tx_id).sort(compareId),
    })),
    orders: result.orders.map((o) => ({
      id: o.id,
      shiftId: o.shift_id,
      total: Number(o.total),
    })),
    missingShiftIds: [...result.missingShiftIds],
    missingOrderIds: [...result.missingOrderIds],
  };
  if (result.confirmedMissing !== undefined) {
    projection.confirmedMissing = [...result.confirmedMissing];
  }
  return projection;
}

function referenceClosure(
  world: FakeWorld,
  held: Map<string, FakeOrder>,
  docShiftIds: ReadonlySet<string>,
  mirrorKnown: ReadonlySet<string>,
  completedBefore: ReadonlySet<string>,
  missingShifts: Set<string>,
): Projection | { error: string } {
  const completed = new Set<string>();
  const missingOrders = new Set<string>();
  const known = new Set<string>();
  for (let round = 0; ; round += 1) {
    for (;;) {
      const named = new Set<string>(docShiftIds);
      for (const order of held.values()) named.add(order.shiftId);
      const next = [...named]
        .sort(compareId)
        .find(
          (id) =>
            !completed.has(id) &&
            !completedBefore.has(id) &&
            !missingShifts.has(id),
        );
      if (next === undefined) break;
      if (!world.shifts.has(next)) {
        missingShifts.add(next);
        continue;
      }
      completed.add(next);
      for (const order of world.orders.values()) {
        if (order.shiftId === next) held.set(order.id, order);
      }
    }
    const candidates = new Set<string>();
    for (const id of completed) {
      for (const tx of world.transactions.get(id) ?? []) {
        if (
          tx.type === REFUND_TYPE &&
          tx.orderId !== null &&
          !held.has(tx.orderId) &&
          !missingOrders.has(tx.orderId) &&
          !known.has(tx.orderId)
        ) {
          candidates.add(tx.orderId);
        }
      }
    }
    if (candidates.size === 0) {
      return {
        shifts: [...completed].sort(compareId).map((id) => ({
          id,
          active: world.shifts.get(id)?.isActive ?? false,
          txIds: (world.transactions.get(id) ?? [])
            .map((t) => t.txId)
            .sort(compareId),
        })),
        orders: [...held.values()]
          .sort((a, b) => compareId(a.id, b.id))
          .map((o) => ({ id: o.id, shiftId: o.shiftId, total: o.total })),
        missingShiftIds: [...missingShifts].sort(compareId),
        missingOrderIds: [...missingOrders]
          .filter((id) => !held.has(id))
          .sort(compareId),
      };
    }
    if (round >= MAX_ROUNDS) {
      return { error: 'refundChainLimit' };
    }
    for (const id of [...candidates].sort(compareId)) {
      if (mirrorKnown.has(id)) {
        known.add(id);
        continue;
      }
      const order = world.orders.get(id);
      if (order === undefined) {
        missingOrders.add(id);
      } else {
        held.set(order.id, order);
      }
    }
  }
}

function referenceReadPeriod(
  world: FakeWorld,
  openShiftIds: readonly string[],
  mirrorKnown: ReadonlySet<string>,
): Projection | { error: string } {
  for (const s of world.shifts.values()) {
    if (Date.parse(s.openingTime) >= RANDOM_SCAN_END_MS) {
      return { error: 'shiftsAfterScanWindow' };
    }
  }
  for (const o of world.orders.values()) {
    if (Date.parse(o.timestamp) >= RANDOM_SCAN_END_MS) {
      return { error: 'ordersAfterScanWindow' };
    }
  }
  const docShiftIds = new Set<string>();
  const missingShifts = new Set<string>();
  for (const s of world.shifts.values()) {
    const ms = Date.parse(s.openingTime);
    if (ms >= RANDOM_FROM_MS && ms < RANDOM_SCAN_END_MS) docShiftIds.add(s.id);
  }
  [...world.shifts.values()]
    .filter((s) => Date.parse(s.openingTime) < RANDOM_FROM_MS)
    .sort(
      (a, b) =>
        Date.parse(b.openingTime) - Date.parse(a.openingTime) ||
        compareId(b.id, a.id),
    )
    .slice(0, NEWEST_BEFORE_FROM)
    .forEach((s) => docShiftIds.add(s.id));
  for (const id of openShiftIds) {
    if (docShiftIds.has(id)) continue;
    if (world.shifts.has(id)) docShiftIds.add(id);
    else missingShifts.add(id);
  }
  const held = new Map<string, FakeOrder>();
  for (const o of world.orders.values()) {
    const ms = Date.parse(o.timestamp);
    if (ms >= RANDOM_FROM_MS && ms < RANDOM_SCAN_END_MS) held.set(o.id, o);
  }
  return referenceClosure(
    world,
    held,
    docShiftIds,
    mirrorKnown,
    new Set(),
    missingShifts,
  );
}

function referenceResolve(
  world: FakeWorld,
  candidateIds: readonly string[],
  completedBefore: ReadonlySet<string>,
  mirrorKnown: ReadonlySet<string>,
): Projection | { error: string } {
  const held = new Map<string, FakeOrder>();
  const confirmed: string[] = [];
  for (const id of [...new Set(candidateIds)].sort(compareId)) {
    const order = world.orders.get(id);
    if (order === undefined) confirmed.push(id);
    else held.set(id, order);
  }
  const result = referenceClosure(
    world,
    held,
    new Set(),
    mirrorKnown,
    completedBefore,
    new Set(),
  );
  if ('error' in result) return result;
  return { ...result, confirmedMissing: confirmed };
}

describe('seeded random worlds without changes', () => {
  it('matches the rules, calculated from the fake data, for 300 worlds (readPeriod and resolveDisappeared)', async () => {
    let refundCases = 0;
    let missingShiftCases = 0;
    let missingOrderCases = 0;
    let resolvedShiftCases = 0;
    for (let trial = 0; trial < 300; trial += 1) {
      const seed = 0x5a17_2026 + trial;
      const rng = mulberry32(seed);
      const clock: Clock = { tick: 0 };
      const { world, allOrderIds, openShiftIds, mirrorKnown } =
        buildRandomWorld(rng, trial, clock);
      const expected = referenceReadPeriod(world, openShiftIds, mirrorKnown);
      const { firestore } = createFakeFirestore(world);
      const input = {
        from: RANDOM_FROM,
        scanEnd: RANDOM_SCAN_END,
        openShiftIds,
        unknownOrders: async (ids: readonly string[]) =>
          ids.filter((id) => !mirrorKnown.has(id)),
      };
      if ('error' in expected) {
        await expect(
          readPeriod(firestore, input),
          `seed ${seed}`,
        ).rejects.toBeInstanceOf(PosSyncError);
        continue;
      }
      const actual = await readPeriod(firestore, input);
      expect(projectResult(actual), `seed ${seed}`).toEqual(expected);
      if (expected.shifts.some((s) => s.txIds.length > 0)) refundCases += 1;
      if (expected.missingShiftIds.length > 0) missingShiftCases += 1;
      if (expected.missingOrderIds.length > 0) missingOrderCases += 1;

      const presented = new Set(actual.orders.map((o) => o.id));
      const candidates = allOrderIds.filter(
        (id) => !presented.has(id) && rng() < 0.5,
      );
      if (rng() < 0.5) candidates.push(`o-deleted-${trial}`);
      const completedBefore = new Set(actual.shifts.map((s) => s.id));
      const resolved = await resolveDisappeared(firestore, {
        candidateIds: candidates,
        completedShiftIds: [...completedBefore],
        unknownOrders: async (ids) => ids.filter((id) => !mirrorKnown.has(id)),
        scanEnd: RANDOM_SCAN_END,
      });
      const expectedResolve = referenceResolve(
        world,
        candidates,
        completedBefore,
        mirrorKnown,
      );
      if ('error' in expectedResolve) {
        throw new Error(`seed ${seed}: reference resolve failed`);
      }
      expect(projectResult(resolved), `resolve seed ${seed}`).toEqual(
        expectedResolve,
      );
      if (expectedResolve.shifts.length > 0) resolvedShiftCases += 1;
    }
    expect(refundCases).toBeGreaterThan(100);
    expect(missingShiftCases).toBeGreaterThan(40);
    expect(missingOrderCases).toBeGreaterThan(40);
    expect(resolvedShiftCases).toBeGreaterThan(5);
  });
});

// --- worlds that change while they are read ---------------------------------

const CHANGE_KINDS = [
  'newOrder',
  'changeOrder',
  'moveTime',
  'deleteOrder',
  'moveToOtherShift',
  'refund',
  'close',
  'newShift',
] as const;

type ChangeKind = (typeof CHANGE_KINDS)[number];

// Every change respects the rule of the POS: a closed shift gets no new,
// changed or deleted orders and no new transactions.
function applyRandomChange(
  rng: () => number,
  world: FakeWorld,
  clock: Clock,
  serial: number,
  applied: Record<ChangeKind, number>,
): void {
  const kind = CHANGE_KINDS[randInt(rng, 0, CHANGE_KINDS.length - 1)];
  if (kind === undefined) return;
  const openShifts = [...world.shifts.values()]
    .filter((s) => s.isActive)
    .sort((a, b) => compareId(a.id, b.id));
  const openIds = new Set(openShifts.map((s) => s.id));
  const editable = [...world.orders.values()]
    .filter((o) => openIds.has(o.shiftId))
    .sort((a, b) => compareId(a.id, b.id));

  if (kind === 'newShift') {
    addShift(world, {
      id: `s-new-${serial}`,
      openingTime: new Date(
        randInt(rng, RANDOM_FROM_MS, RANDOM_SCAN_END_MS - HOUR_MS),
      ).toISOString(),
      closingTime: null,
      isActive: true,
      updateTime: stamp(clock),
    });
    applied[kind] += 1;
    return;
  }
  const shift = pick(rng, openShifts);
  if (kind === 'newOrder' && shift !== undefined) {
    const openMs = Date.parse(shift.openingTime);
    const orderMs =
      rng() < 0.3
        ? randInt(rng, RANDOM_FROM_MS - 5 * DAY_MS, RANDOM_SCAN_END_MS - 1000)
        : randInt(rng, openMs, RANDOM_SCAN_END_MS - 1000);
    addOrder(world, {
      id: `o-new-${serial}`,
      shiftId: shift.id,
      timestamp: new Date(orderMs).toISOString(),
      updateTime: stamp(clock),
      total: randInt(rng, 5, 250),
    });
    applied[kind] += 1;
  } else if (kind === 'close' && shift !== undefined) {
    const at = new Date(
      Math.min(
        RANDOM_SCAN_END_MS - 1000,
        Date.parse(shift.openingTime) + randInt(rng, 1, 12) * HOUR_MS,
      ),
    ).toISOString();
    world.shifts.set(shift.id, {
      ...shift,
      isActive: false,
      closingTime: at,
      updateTime: stamp(clock),
    });
    applied[kind] += 1;
  } else if (kind === 'refund' && shift !== undefined) {
    const known = [...world.orders.keys()].sort(compareId);
    addTx(world, {
      txId: `tx-new-${serial}`,
      shiftId: shift.id,
      type: REFUND_TYPE,
      amount: randInt(rng, 1, 100),
      timestamp: new Date(
        Math.min(
          RANDOM_SCAN_END_MS - 1000,
          Date.parse(shift.openingTime) + 60_000,
        ),
      ).toISOString(),
      orderId:
        rng() < 0.7 ? (pick(rng, known) ?? null) : `o-ghost-new-${serial}`,
    });
    applied[kind] += 1;
  } else {
    const order = pick(rng, editable);
    if (order === undefined) return;
    if (kind === 'changeOrder') {
      world.orders.set(order.id, {
        ...order,
        total: order.total + 1,
        updateTime: stamp(clock),
      });
      applied[kind] += 1;
    } else if (kind === 'moveTime') {
      world.orders.set(order.id, {
        ...order,
        timestamp: new Date(
          randInt(rng, RANDOM_FROM_MS - 5 * DAY_MS, RANDOM_SCAN_END_MS - 1000),
        ).toISOString(),
        updateTime: stamp(clock),
      });
      applied[kind] += 1;
    } else if (kind === 'deleteOrder') {
      world.orders.delete(order.id);
      applied[kind] += 1;
    } else if (kind === 'moveToOtherShift') {
      const target = pick(
        rng,
        openShifts.filter((s) => s.id !== order.shiftId),
      );
      if (target === undefined) return;
      world.orders.set(order.id, {
        ...order,
        shiftId: target.id,
        updateTime: stamp(clock),
      });
      applied[kind] += 1;
    }
  }
}

describe('seeded random worlds that change while they are read', () => {
  it('every closed shift in the result equals the POS at the end, for 400 worlds', async () => {
    const applied = Object.fromEntries(
      CHANGE_KINDS.map((kind) => [kind, 0]),
    ) as Record<ChangeKind, number>;
    let closedChecked = 0;
    for (let trial = 0; trial < 400; trial += 1) {
      const seed = 0x7e11_0000 + trial;
      const rng = mulberry32(seed);
      const clock: Clock = { tick: 0 };
      const { world, openShiftIds, mirrorKnown } = buildRandomWorld(
        rng,
        trial,
        clock,
      );
      let serial = 0;
      const { firestore } = createFakeFirestore(world, {
        beforeRequest(_n, current) {
          if (rng() < 0.35) {
            for (let k = randInt(rng, 1, 2); k > 0; k -= 1) {
              serial += 1;
              applyRandomChange(rng, current, clock, serial, applied);
            }
          }
        },
      });
      const label = `seed ${seed} (world ${trial})`;
      let snapshot: PeriodSnapshot;
      try {
        snapshot = await readPeriod(firestore, {
          from: RANDOM_FROM,
          scanEnd: RANDOM_SCAN_END,
          openShiftIds,
          unknownOrders: async (ids) =>
            ids.filter((id) => !mirrorKnown.has(id)),
        });
      } catch (error) {
        throw new Error(`${label}: readPeriod failed: ${String(error)}`, {
          cause: error,
        });
      }
      closedChecked += expectClosedShiftsMatchSource(
        snapshot.shifts,
        snapshot.orders,
        world,
        label,
      );
      const orderIds = snapshot.orders.map((o) => o.id);
      expect(new Set(orderIds).size, label).toBe(orderIds.length);
      expect(
        snapshot.missingOrderIds.filter((id) => orderIds.includes(id)),
        label,
      ).toEqual([]);
      const shiftIds = snapshot.shifts.map((s) => s.id);
      expect(
        snapshot.missingShiftIds.filter((id) => shiftIds.includes(id)),
        label,
      ).toEqual([]);
    }
    expect(closedChecked).toBeGreaterThan(1000);
    for (const kind of CHANGE_KINDS) {
      expect(applied[kind], kind).toBeGreaterThan(100);
    }
  });
});
