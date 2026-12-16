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
import {
  mapOrderDocument,
  mapShiftDocument,
  mapShiftTransactions,
} from './mapper.ts';
import type { FirestoreRestDocument, PosFirestore } from './pos-firestore.ts';
import {
  MAX_REFUND_ROUNDS,
  readPeriod,
  RECENT_BEFORE_SHIFT_LIMIT,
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
    beforeRequest?: (n: number, world: FakeWorld) => void;
    txPageSize?: number;
  },
): FakeFirestoreHandle {
  const events: FakeRequestEvent[] = [];
  let requestCount = 0;

  function record(op: FakeRequestEvent['op'], detail: string): void {
    requestCount += 1;
    options?.beforeRequest?.(requestCount, world);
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
    ['shift range limit 0', shiftOpeningRangeQuery(A, B, 0)],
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
      addShift(world, {
        id: isLongOpen ? 'shift-long-open' : `shift-before-${day}`,
        openingTime: isLongOpen
          ? '2026-09-25T08:00:00Z'
          : `2026-10-0${i}T08:00:00Z`,
        closingTime: isLongOpen ? null : `2026-10-0${i}T18:00:00Z`,
        isActive: isLongOpen,
        updateTime: `2026-10-0${i}T18:05:00Z`,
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
    const result = await resolveDisappeared(
      firestore,
      [
        'order-deleted',
        'order-moved-old-shift',
        'order-moved-known-shift',
        'order-deleted',
      ],
      ['shift-known'],
    );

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
          name: `${DOC}/orders/order-broken`,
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
      const client = createPosFirestore('test-token', async (url) => {
        if (url.includes('/orders/order-deleted?')) {
          return new Response('missing', { status: 404 });
        }
        return response();
      });

      await expect(
        resolveDisappeared(client, ['order-deleted', 'order-broken'], []),
      ).rejects.toThrow(pattern);
    },
  );
});

// ---------------------------------------------------------------------------
// 7. Seeded random test: several hundred cases vs independent reference oracle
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

/**
 * Independent reference calculation directly from the fake's raw data,
 * following the six rules in the specification without sharing readPeriod code.
 */
function referenceReadPeriod(
  world: FakeWorld,
  from: string,
  scanEnd: string,
  openShiftIds: readonly string[],
  mirrorKnownOrders: ReadonlySet<string>,
): PeriodSnapshot | { error: string } {
  const fromMs = Date.parse(from);
  const scanEndMs = Date.parse(scanEnd);
  if (scanEndMs <= fromMs) {
    return { error: 'invalidPeriod' };
  }

  for (const s of world.shifts.values()) {
    if (Date.parse(s.openingTime) >= scanEndMs) {
      return { error: 'shiftsAfterScanWindow' };
    }
  }
  for (const o of world.orders.values()) {
    if (Date.parse(o.timestamp) >= scanEndMs) {
      return { error: 'ordersAfterScanWindow' };
    }
  }

  const shifts = new Map<string, FakeShift>();
  const orders = new Map<string, FakeOrder>();
  const missingShiftIds = new Set<string>();
  const missingOrderIds = new Set<string>();

  // Rule 1: shifts in [from, scanEnd), 10 newest < from, openShiftIds
  for (const s of world.shifts.values()) {
    const ms = Date.parse(s.openingTime);
    if (ms >= fromMs && ms < scanEndMs) {
      shifts.set(s.id, s);
    }
  }
  const newestBefore = [...world.shifts.values()]
    .filter((s) => Date.parse(s.openingTime) < fromMs)
    .sort(
      (a, b) =>
        Date.parse(b.openingTime) - Date.parse(a.openingTime) ||
        compareId(b.id, a.id),
    )
    .slice(0, RECENT_BEFORE_SHIFT_LIMIT);
  for (const s of newestBefore) {
    shifts.set(s.id, s);
  }
  for (const id of openShiftIds) {
    if (shifts.has(id)) continue;
    const found = world.shifts.get(id);
    if (found === undefined) {
      missingShiftIds.add(id);
    } else {
      shifts.set(found.id, found);
    }
  }

  // Rule 2: orders in [from, scanEnd)
  for (const o of world.orders.values()) {
    const ms = Date.parse(o.timestamp);
    if (ms >= fromMs && ms < scanEndMs) {
      orders.set(o.id, o);
    }
  }

  // Rule 3: shifts named by step 2 orders not read in step 1
  const step3ShiftIds = new Set<string>();
  for (const o of orders.values()) {
    if (shifts.has(o.shiftId)) continue;
    const found = world.shifts.get(o.shiftId);
    if (found === undefined) {
      missingShiftIds.add(o.shiftId);
    } else {
      missingShiftIds.delete(found.id);
      shifts.set(found.id, found);
      step3ShiftIds.add(found.id);
    }
  }

  // Rule 4: orders by shift for shifts opened < from and shifts of step 3
  for (const s of shifts.values()) {
    if (Date.parse(s.openingTime) < fromMs || step3ShiftIds.has(s.id)) {
      for (const o of world.orders.values()) {
        if (o.shiftId === s.id) {
          orders.set(o.id, o);
        }
      }
    }
  }

  // Rule 5 & 6: transactions and refund closure
  const checkedKnown = new Set<string>();
  for (let round = 0; ; round += 1) {
    const unreadRefundOrderIds = new Set<string>();
    for (const s of shifts.values()) {
      for (const tx of world.transactions.get(s.id) ?? []) {
        if (tx.type !== REFUND_TX_TYPE || tx.orderId === null) continue;
        if (
          !orders.has(tx.orderId) &&
          !missingOrderIds.has(tx.orderId) &&
          !checkedKnown.has(tx.orderId)
        ) {
          unreadRefundOrderIds.add(tx.orderId);
        }
      }
    }
    if (unreadRefundOrderIds.size === 0) {
      break;
    }
    if (round >= MAX_REFUND_ROUNDS) {
      return { error: 'refundChainLimit' };
    }
    const unknown: string[] = [];
    for (const id of unreadRefundOrderIds) {
      if (mirrorKnownOrders.has(id)) {
        checkedKnown.add(id);
      } else {
        unknown.push(id);
      }
    }
    if (unknown.length === 0) {
      break;
    }
    const newShiftIds = new Set<string>();
    for (const id of unknown) {
      const o = world.orders.get(id);
      if (o === undefined) {
        missingOrderIds.add(id);
      } else {
        orders.set(o.id, o);
        if (!shifts.has(o.shiftId)) {
          newShiftIds.add(o.shiftId);
        }
      }
    }
    for (const shiftId of newShiftIds) {
      const s = world.shifts.get(shiftId);
      if (s === undefined) {
        missingShiftIds.add(shiftId);
      } else {
        missingShiftIds.delete(s.id);
        shifts.set(s.id, s);
        for (const o of world.orders.values()) {
          if (o.shiftId === s.id) {
            orders.set(o.id, o);
          }
        }
      }
    }
  }

  const mappedShifts: PosShiftIngest[] = [...shifts.values()]
    .map((s) => ({
      ...mapShiftDocument(toShiftDoc(s)),
      transactions: mapShiftTransactions(
        s.id,
        (world.transactions.get(s.id) ?? []).map(toTxDoc),
      ),
    }))
    .sort((a, b) => compareId(a.id, b.id));

  const mappedOrders: PosOrderIngest[] = [...orders.values()]
    .map((o) => mapOrderDocument(toOrderDoc(o)))
    .sort((a, b) => compareId(a.id, b.id));

  return {
    shifts: mappedShifts,
    orders: mappedOrders,
    missingShiftIds: [...missingShiftIds].sort(compareId),
    missingOrderIds: [...missingOrderIds].sort(compareId),
  };
}

describe('seeded random verification', () => {
  it('matches the independent reference rules across 300 random worlds for readPeriod and resolveDisappeared', async () => {
    const rng = mulberry32(0x5a17_2026);
    const FROM = '2026-10-10T00:00:00.000Z';
    const SCAN_END = '2026-10-20T00:00:00.000Z';
    const fromMs = Date.parse(FROM);
    const scanEndMs = Date.parse(SCAN_END);
    const DAY = 24 * 60 * 60_000;

    let refundHitCases = 0;
    let movedTimeCases = 0;
    let missingShiftCases = 0;
    let missingOrderCases = 0;

    for (let trial = 0; trial < 300; trial += 1) {
      const world = emptyWorld();
      const shiftCount = randInt(rng, 0, 22);
      const shiftIds: string[] = [];

      // Create shifts spread across [from - 30d, scanEnd - 1h)
      for (let i = 0; i < shiftCount; i += 1) {
        const id = `s-${String(trial).padStart(3, '0')}-${String(i).padStart(2, '0')}`;
        const bucket = rng();
        let openMs: number;
        if (bucket < 0.55) {
          // Before from (some recent, some very old)
          openMs = fromMs - randInt(rng, 1, 30 * 24) * 3_600_000 - i * 1000;
        } else {
          // Inside [from, scanEnd)
          openMs = randInt(rng, fromMs, scanEndMs - 3_600_000);
        }
        const isActive = rng() < 0.25;
        const closeMs = isActive
          ? null
          : Math.min(
              scanEndMs - 1000,
              openMs + randInt(rng, 1, 12) * 3_600_000,
            );
        addShift(world, {
          id,
          openingTime: new Date(openMs).toISOString(),
          closingTime:
            closeMs === null ? null : new Date(closeMs).toISOString(),
          isActive,
          updateTime: new Date(
            (closeMs ?? openMs) + randInt(rng, 0, 60_000),
          ).toISOString(),
        });
        shiftIds.push(id);
      }

      // Create orders with normal times, moved-back times, moved-forward times, and occasional orphan shift
      const orderCount = randInt(rng, 0, 40);
      const allOrderIds: string[] = [];
      for (let i = 0; i < orderCount; i += 1) {
        const id = `o-${String(trial).padStart(3, '0')}-${String(i).padStart(2, '0')}`;
        const orphan = shiftIds.length === 0 || rng() < 0.05;
        const shiftId = orphan
          ? `s-missing-${trial}-${i % 2}`
          : (shiftIds[randInt(rng, 0, shiftIds.length - 1)] ?? 's-missing');
        const shift = world.shifts.get(shiftId);
        let orderMs: number;
        const moveRoll = rng();
        if (moveRoll < 0.2 && shift !== undefined) {
          // Moved before from
          orderMs = fromMs - randInt(rng, 1, 20 * 24) * 3_600_000;
          movedTimeCases += 1;
        } else if (moveRoll < 0.35) {
          // Moved into [from, scanEnd)
          orderMs = randInt(rng, fromMs, scanEndMs - 1000);
          movedTimeCases += 1;
        } else if (shift !== undefined) {
          const base = Date.parse(shift.openingTime);
          orderMs = Math.min(
            scanEndMs - 1000,
            base + randInt(rng, 0, 8 * 3_600_000),
          );
        } else {
          orderMs = randInt(rng, fromMs - 10 * DAY, scanEndMs - 1000);
        }
        addOrder(world, {
          id,
          shiftId,
          timestamp: new Date(orderMs).toISOString(),
          updateTime: new Date(
            Math.min(scanEndMs - 500, orderMs + randInt(rng, 1000, 300_000)),
          ).toISOString(),
          total: randInt(rng, 5, 250),
        });
        allOrderIds.push(id);
      }

      // Create random transactions (types 0, 2, 3), including refunds naming old or missing orders
      for (const shiftId of shiftIds) {
        const txCount = randInt(rng, 0, 4);
        const shift = world.shifts.get(shiftId)!;
        const baseMs = Date.parse(shift.openingTime);
        for (let t = 0; t < txCount; t += 1) {
          const typeRoll = rng();
          const type = typeRoll < 0.3 ? 0 : typeRoll < 0.5 ? 2 : REFUND_TX_TYPE;
          let orderId: string | null = null;
          if (type === REFUND_TX_TYPE) {
            const targetRoll = rng();
            if (targetRoll < 0.15) {
              orderId = `o-ghost-${trial}-${t}`;
            } else if (targetRoll < 0.25) {
              orderId = null;
            } else if (allOrderIds.length > 0) {
              orderId = allOrderIds[randInt(rng, 0, allOrderIds.length - 1)]!;
            }
          } else if (type === 0 && allOrderIds.length > 0 && rng() < 0.5) {
            orderId = allOrderIds[randInt(rng, 0, allOrderIds.length - 1)]!;
          }
          addTx(world, {
            txId: `tx-${shiftId}-${t}`,
            shiftId,
            type,
            amount: randInt(rng, 1, 100),
            timestamp: new Date(
              Math.min(scanEndMs - 1000, baseMs + (t + 1) * 60_000),
            ).toISOString(),
            orderId,
          });
        }
      }

      // Random openShiftIds (mix of existing and non-existing)
      const openShiftIds: string[] = [];
      for (const sId of shiftIds) {
        if (rng() < 0.15) openShiftIds.push(sId);
      }
      if (rng() < 0.25) {
        openShiftIds.push(`s-open-gone-${trial}`);
      }

      // Random subset of orders already known to the mirror
      const mirrorKnown = new Set<string>();
      for (const oId of allOrderIds) {
        if (rng() < 0.4) mirrorKnown.add(oId);
      }

      const expected = referenceReadPeriod(
        world,
        FROM,
        SCAN_END,
        openShiftIds,
        mirrorKnown,
      );
      const { firestore } = createFakeFirestore(world);

      if ('error' in expected) {
        await expect(
          readPeriod(firestore, {
            from: FROM,
            scanEnd: SCAN_END,
            openShiftIds,
            unknownOrders: async (ids) =>
              ids.filter((id) => !mirrorKnown.has(id)),
          }),
        ).rejects.toBeInstanceOf(PosSyncError);
        continue;
      }

      const actual = await readPeriod(firestore, {
        from: FROM,
        scanEnd: SCAN_END,
        openShiftIds,
        unknownOrders: async (ids) => ids.filter((id) => !mirrorKnown.has(id)),
      });

      expect(actual, `trial ${trial}`).toEqual(expected);
      if (actual.missingShiftIds.length > 0) missingShiftCases += 1;
      if (actual.missingOrderIds.length > 0) missingOrderCases += 1;
      if (
        actual.shifts.some((s) =>
          s.transactions.some((tx) => tx.tx_type === REFUND_TX_TYPE),
        )
      ) {
        refundHitCases += 1;
      }

      // Also verify resolveDisappeared on random candidates (orders not presented + deleted ids)
      const presentedOrders = new Set(actual.orders.map((o) => o.id));
      const knownShifts = new Set(actual.shifts.map((s) => s.id));
      const disappearedCandidates: string[] = [];
      for (const oId of allOrderIds) {
        if (!presentedOrders.has(oId) && rng() < 0.5) {
          disappearedCandidates.push(oId);
        }
      }
      if (rng() < 0.5) {
        disappearedCandidates.push(`o-deleted-${trial}`);
      }

      const resolved = await resolveDisappeared(
        firestore,
        disappearedCandidates,
        knownShifts,
      );

      // Independent reference for resolveDisappeared
      const uniqueCand = [...new Set(disappearedCandidates)].sort(compareId);
      const expOrders: PosOrderIngest[] = [];
      const expMissing: string[] = [];
      const expShiftIds = new Set<string>();
      for (const id of uniqueCand) {
        const o = world.orders.get(id);
        if (o === undefined) {
          expMissing.push(id);
        } else {
          expOrders.push(mapOrderDocument(toOrderDoc(o)));
          if (!knownShifts.has(o.shiftId)) {
            expShiftIds.add(o.shiftId);
          }
        }
      }
      const expShifts: PosShiftIngest[] = [];
      const expMissingShifts: string[] = [];
      for (const sId of [...expShiftIds].sort(compareId)) {
        const s = world.shifts.get(sId);
        if (s === undefined) {
          expMissingShifts.push(sId);
        } else {
          expShifts.push({
            ...mapShiftDocument(toShiftDoc(s)),
            transactions: mapShiftTransactions(
              sId,
              (world.transactions.get(sId) ?? []).map(toTxDoc),
            ),
          });
        }
      }
      expect(resolved, `resolveDisappeared trial ${trial}`).toEqual({
        orders: expOrders.sort((a, b) => compareId(a.id, b.id)),
        shifts: expShifts.sort((a, b) => compareId(a.id, b.id)),
        confirmedMissing: expMissing,
        missingShiftIds: expMissingShifts,
      });
    }

    // Sanity check that the random generator actually exercised every phenomenon
    expect(refundHitCases).toBeGreaterThan(100);
    expect(movedTimeCases).toBeGreaterThan(100);
    expect(missingShiftCases).toBeGreaterThan(50);
    expect(missingOrderCases).toBeGreaterThan(50);
  });
});
