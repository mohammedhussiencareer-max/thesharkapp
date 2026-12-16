import { compareId } from './hash.ts';
import { REFUND_TX_TYPE } from './read-period.ts';
import { ORDER_BATCH_SIZE } from './scope.ts';
import { PosSyncError } from './safe-error.ts';
import type { PosOrderIngest, PosShiftIngest } from './types.ts';

export const PAGE_ORDER_LIMIT = ORDER_BATCH_SIZE;
export const PAGE_SHIFT_LIMIT = 20;
// A shift replaces its whole transaction set, so one shift is never split. A
// shift with more transactions than this goes alone in its page.
export const PAGE_TRANSACTION_LIMIT = 1000;

export type PeriodPage = {
  shifts: PosShiftIngest[];
  orders: PosOrderIngest[];
};

export type PageLimits = {
  orders: number;
  shifts: number;
  transactions: number;
};

const DEFAULT_LIMITS: PageLimits = {
  orders: PAGE_ORDER_LIMIT,
  shifts: PAGE_SHIFT_LIMIT,
  transactions: PAGE_TRANSACTION_LIMIT,
};

type Item =
  | { kind: 'order'; order: PosOrderIngest }
  | { kind: 'shift'; shift: PosShiftIngest };

// Splits one read into pages so that a run which stops after any page leaves
// the mirror consistent. A shift follows every order that it needs, in the same
// page or an earlier one:
//   - the orders that the POS lists for it, and
//   - the orders that its refunds name, when this read brought them.
// Orders have no such need, so they go first. A refund that names an order the
// mirror already has, or that the POS no longer has, is not in `orders` and
// does not delay anything.
export function planPeriodPages(
  input: {
    shifts: readonly PosShiftIngest[];
    orders: readonly PosOrderIngest[];
  },
  limits: PageLimits = DEFAULT_LIMITS,
): PeriodPage[] {
  if (
    ![limits.orders, limits.shifts, limits.transactions].every(
      (limit) => Number.isInteger(limit) && limit >= 1,
    )
  ) {
    throw new PosSyncError('batchSizeNotPositive');
  }
  const ordersById = new Map<string, PosOrderIngest>();
  for (const order of input.orders) {
    ordersById.set(order.id, order);
  }
  const ordersByShift = new Map<string, PosOrderIngest[]>();
  for (const order of ordersById.values()) {
    const list = ordersByShift.get(order.shift_id) ?? [];
    list.push(order);
    ordersByShift.set(order.shift_id, list);
  }

  const items: Item[] = [];
  const queued = new Set<string>();
  const queue = (order: PosOrderIngest): void => {
    if (!queued.has(order.id)) {
      queued.add(order.id);
      items.push({ kind: 'order', order });
    }
  };

  const shifts = [...new Map(input.shifts.map((s) => [s.id, s])).values()].sort(
    (left, right) => compareId(left.id, right.id),
  );
  // Orders that no shift of this read needs come first.
  const needed = new Set<string>();
  for (const shift of shifts) {
    for (const order of needsOf(shift, ordersByShift, ordersById)) {
      needed.add(order.id);
    }
  }
  for (const order of [...ordersById.values()].sort((a, b) =>
    compareId(a.id, b.id),
  )) {
    if (!needed.has(order.id)) {
      queue(order);
    }
  }
  for (const shift of shifts) {
    for (const order of needsOf(shift, ordersByShift, ordersById)) {
      queue(order);
    }
    items.push({ kind: 'shift', shift });
  }

  const pages: PeriodPage[] = [];
  let current: PeriodPage = { shifts: [], orders: [] };
  let transactions = 0;
  const flush = (): void => {
    if (current.shifts.length > 0 || current.orders.length > 0) {
      pages.push(current);
    }
    current = { shifts: [], orders: [] };
    transactions = 0;
  };
  for (const item of items) {
    if (item.kind === 'order') {
      if (current.orders.length >= limits.orders) {
        flush();
      }
      current.orders.push(item.order);
      continue;
    }
    const count = item.shift.transactions.length;
    if (
      count > limits.transactions ||
      (current.shifts.length > 0 &&
        (current.shifts.length >= limits.shifts ||
          transactions + count > limits.transactions))
    ) {
      flush();
    }
    current.shifts.push(item.shift);
    transactions += count;
  }
  flush();
  return pages;
}

function needsOf(
  shift: PosShiftIngest,
  ordersByShift: ReadonlyMap<string, readonly PosOrderIngest[]>,
  ordersById: ReadonlyMap<string, PosOrderIngest>,
): PosOrderIngest[] {
  const needs = new Map<string, PosOrderIngest>();
  for (const order of ordersByShift.get(shift.id) ?? []) {
    needs.set(order.id, order);
  }
  for (const tx of shift.transactions) {
    if (tx.tx_type !== REFUND_TX_TYPE || tx.order_id === null) {
      continue;
    }
    const order = ordersById.get(tx.order_id);
    if (order !== undefined) {
      needs.set(order.id, order);
    }
  }
  return [...needs.values()].sort((left, right) =>
    compareId(left.id, right.id),
  );
}
