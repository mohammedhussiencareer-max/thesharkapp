import { describe, expect, it } from 'vitest';
import { compareId } from './hash.ts';
import {
  PAGE_ORDER_LIMIT,
  planPeriodPages,
  type PageLimits,
} from './period-pages.ts';
import { REFUND_TX_TYPE } from './read-period.ts';
import type { PosOrderIngest, PosShiftIngest } from './types.ts';

function order(id: string, shiftId: string): PosOrderIngest {
  return {
    id,
    order_number: null,
    shift_id: shiftId,
    status: 'complete',
    order_type: null,
    payment_type: null,
    ordered_at: '2026-11-05T10:00:00.000Z',
    subtotal: '1.00',
    discount: '0.00',
    tax: '0.00',
    service_tax: '0.00',
    delivery_fee: '0.00',
    total: '1.00',
    financial_revision: null,
    last_financial_operation_key: null,
    pos_update_time: '2026-11-05T10:00:00.000Z',
    content_hash: 'a'.repeat(64),
    lines: [],
  };
}

function shift(
  id: string,
  refundOf: string[] = [],
  extraTx = 0,
): PosShiftIngest {
  const transactions: PosShiftIngest['transactions'] = refundOf.map(
    (orderId, index) => ({
      tx_id: `tx-${id}-${index}`,
      order_id: orderId,
      tx_type: REFUND_TX_TYPE,
      amount: '1.00',
      occurred_at: '2026-11-05T11:00:00.000Z',
    }),
  );
  for (let index = 0; index < extraTx; index += 1) {
    transactions.push({
      tx_id: `tx-${id}-x${index}`,
      order_id: null,
      tx_type: 2,
      amount: '1.00',
      occurred_at: '2026-11-05T11:00:00.000Z',
    });
  }
  return {
    id,
    opened_at: '2026-11-05T08:00:00.000Z',
    closed_at: '2026-11-05T18:00:00.000Z',
    is_active: false,
    pos_update_time: '2026-11-05T18:00:00.000Z',
    drawer_cash_net: null,
    drawer_credit: null,
    transactions,
  };
}

// The rule: when a page holds a shift, every order that the shift needs is in
// that page or in an earlier one.
function ruleBroken(
  pages: ReturnType<typeof planPeriodPages>,
  shifts: readonly PosShiftIngest[],
  orders: readonly PosOrderIngest[],
): string | null {
  const ordersById = new Map(orders.map((o) => [o.id, o]));
  const sent = new Set<string>();
  const shiftsSeen = new Set<string>();
  for (const page of pages) {
    for (const o of page.orders) sent.add(o.id);
    for (const s of page.shifts) {
      shiftsSeen.add(s.id);
      const needs = new Set<string>();
      for (const o of orders) if (o.shift_id === s.id) needs.add(o.id);
      for (const tx of s.transactions) {
        if (
          tx.tx_type === REFUND_TX_TYPE &&
          tx.order_id !== null &&
          ordersById.has(tx.order_id)
        ) {
          needs.add(tx.order_id);
        }
      }
      for (const id of needs) if (!sent.has(id)) return `${s.id} before ${id}`;
    }
  }
  if (sent.size !== orders.length) return 'an order is missing';
  if (shiftsSeen.size !== shifts.length) return 'a shift is missing';
  return null;
}

describe('planPeriodPages', () => {
  it('sends a shift in the page of its last order, never before one', () => {
    const orders = Array.from({ length: 450 }, (_, i) =>
      order(`o-${String(i).padStart(4, '0')}`, 's-big'),
    );
    const shifts = [shift('s-big')];
    const pages = planPeriodPages({ shifts, orders });
    expect(pages.map((p) => p.orders.length)).toEqual([200, 200, 50]);
    expect(pages.map((p) => p.shifts.length)).toEqual([0, 0, 1]);
    expect(ruleBroken(pages, shifts, orders)).toBeNull();
  });

  it('puts the order of a refund before the shift with the refund', () => {
    // s-a is read first (by id) and refunds an order of s-z.
    const orders = [order('o-1', 's-z'), order('o-2', 's-a')];
    const shifts = [shift('s-a', ['o-1']), shift('s-z')];
    const pages = planPeriodPages({ shifts, orders });
    expect(ruleBroken(pages, shifts, orders)).toBeNull();
    const limits: PageLimits = { orders: 1, shifts: 1, transactions: 100 };
    const small = planPeriodPages({ shifts, orders }, limits);
    expect(small.length).toBeGreaterThan(1);
    expect(ruleBroken(small, shifts, orders)).toBeNull();
    const firstShiftPage = small.findIndex((p) =>
      p.shifts.some((s) => s.id === 's-a'),
    );
    const orderPage = small.findIndex((p) =>
      p.orders.some((o) => o.id === 'o-1'),
    );
    expect(orderPage).toBeLessThanOrEqual(firstShiftPage);
  });

  it('does not wait for a refund of an order that this read does not bring', () => {
    const shifts = [shift('s-a', ['o-known-in-mirror'])];
    const pages = planPeriodPages({ shifts, orders: [] });
    expect(pages).toEqual([{ shifts, orders: [] }]);
  });

  it('keeps orders of a shift that is not in the read, and sends nothing for nothing', () => {
    const orders = [order('o-1', 's-gone')];
    expect(planPeriodPages({ shifts: [], orders })).toEqual([
      { shifts: [], orders },
    ]);
    expect(planPeriodPages({ shifts: [], orders: [] })).toEqual([]);
  });

  it('splits by shifts and by transactions, and never splits one shift', () => {
    const shifts = [
      shift('s-1', [], 5),
      shift('s-2', [], 5),
      shift('s-3', [], 12),
    ];
    const pages = planPeriodPages(
      { shifts, orders: [] },
      { orders: 200, shifts: 20, transactions: 10 },
    );
    expect(pages.map((p) => p.shifts.map((s) => s.id))).toEqual([
      ['s-1', 's-2'],
      ['s-3'],
    ]);
    const byCount = planPeriodPages(
      { shifts, orders: [] },
      { orders: 200, shifts: 1, transactions: 1000 },
    );
    expect(byCount).toHaveLength(3);
  });

  it('refuses a limit that is not positive', () => {
    expect(() =>
      planPeriodPages(
        { shifts: [], orders: [] },
        { orders: 0, shifts: 1, transactions: 1 },
      ),
    ).toThrow(/batch size must be positive/);
    expect(PAGE_ORDER_LIMIT).toBe(200);
  });

  it('keeps the rule for 300 seeded inputs and small limits', () => {
    let seed = 0x2026_1216;
    const next = (): number => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed / 0x1_0000_0000;
    };
    for (let trial = 0; trial < 300; trial += 1) {
      const shiftIds = Array.from(
        { length: 1 + Math.floor(next() * 6) },
        (_, i) => `s-${i}`,
      );
      const orders: PosOrderIngest[] = [];
      const count = Math.floor(next() * 14);
      for (let i = 0; i < count; i += 1) {
        const shiftId =
          next() < 0.15
            ? 's-not-read'
            : (shiftIds[Math.floor(next() * shiftIds.length)] ?? 's-0');
        orders.push(order(`o-${i}`, shiftId));
      }
      const shifts = shiftIds.map((id) => {
        const refunds: string[] = [];
        for (let i = 0; i < 3; i += 1) {
          if (next() < 0.4) {
            refunds.push(
              next() < 0.8
                ? `o-${Math.floor(next() * (count + 1))}`
                : 'o-elsewhere',
            );
          }
        }
        return shift(id, [...new Set(refunds)], Math.floor(next() * 4));
      });
      const limits: PageLimits = {
        orders: 1 + Math.floor(next() * 4),
        shifts: 1 + Math.floor(next() * 3),
        transactions: 1 + Math.floor(next() * 8),
      };
      const pages = planPeriodPages({ shifts, orders }, limits);
      expect(ruleBroken(pages, shifts, orders), `trial ${trial}`).toBeNull();
      for (const page of pages) {
        expect(page.orders.length).toBeLessThanOrEqual(limits.orders);
        expect(page.shifts.length).toBeLessThanOrEqual(limits.shifts);
      }
      const ids = pages.flatMap((p) => p.orders.map((o) => o.id));
      expect(ids.length).toBe(new Set(ids).size);
      expect([...ids].sort(compareId)).toEqual(
        orders.map((o) => o.id).sort(compareId),
      );
    }
  });
});
