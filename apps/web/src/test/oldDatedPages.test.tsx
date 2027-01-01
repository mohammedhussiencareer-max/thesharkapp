/**
 * The owner's pages after documents of a closed period. oldDatedRows.json holds
 * real rows: written through the database writers, with a date in the closed
 * period or written while open and closed since, then read with the columns that
 * each page selects. Every page must parse them.
 */
import { render, screen } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  loadCountDerivation,
  loadOpeningReview,
  loadOrderCost,
  loadShiftStatuses,
} from '@/accounting/api';
import { movementLabel } from '@/accounting/labels';
import { listCounts, listDailyItems, listPendingCounts } from '@/counts/api';
import { loadQueuePage, loadUnlinkedRefunds } from '@/order-decisions/api';
import { listItems } from '@/items/api';
import { listPurchases } from '@/purchases/api';
import { listSorts } from '@/sorting/api';
import { SortList } from '@/sorting/SortList';
import raw from '@/test/oldDatedRows.json?raw';
import { loadHistoryPage } from '@/waste/api';

const rows = JSON.parse(raw) as Record<string, Record<string, unknown>[]>;

const mocks = vi.hoisted(() => ({
  schema: vi.fn(),
}));

vi.mock('@/lib/supabase', () => ({
  supabase: { schema: mocks.schema },
}));

const tables: Record<string, string> = {
  sort_history: 'sorts',
  sort_batch_lines: 'sortLines',
  stock_count_history: 'counts',
  stock_count_pending: 'pendingCounts',
  waste_history: 'waste',
  purchases: 'purchases',
  purchase_lines: 'purchaseLines',
  order_decision_queue: 'decisions',
  unlinked_refunds: 'unlinked',
  stock_items: 'countItems',
};

const functions: Record<string, string> = {
  order_cost_detail: 'orderCost',
  stock_count_derivation_detail: 'countDetail',
  list_shift_accounting_status: 'shifts',
  opening_activation_review: 'opening',
};

function table(data: unknown) {
  const chain: Record<string, unknown> = {};
  for (const op of [
    'select',
    'order',
    'eq',
    'gt',
    'gte',
    'lt',
    'in',
    'or',
    'range',
    'limit',
  ]) {
    chain[op] = () => chain;
  }
  chain.then = (resolve: (value: unknown) => unknown) =>
    Promise.resolve({ data, error: null }).then(resolve);
  return chain;
}

function fixture(key: string | undefined): Record<string, unknown>[] {
  const found = key === undefined ? undefined : rows[key];
  if (!found) throw new Error(`no rows for ${String(key)}`);
  return structuredClone(found);
}

beforeEach(() => {
  mocks.schema.mockReset();
  mocks.schema.mockReturnValue({
    from: (name: string) => table(fixture(tables[name])),
    rpc: (name: string) => {
      const found = fixture(functions[name]);
      // The shift list returns an array; the other readers one object.
      const value =
        name === 'list_shift_accounting_status'
          ? found.map((row) => row.v)
          : found[0]?.v;
      return Promise.resolve({ data: value, error: null });
    },
  });
});

describe('pages after documents of a closed period', () => {
  it('lists an open sort that closed and an old-dated sort', async () => {
    const sorts = await listSorts();
    expect(
      sorts.map((sort) => [
        sort.qtyTaken,
        sort.sizesQty,
        sort.lossQty,
        sort.lossValue,
        sort.costPerKg,
      ]),
    ).toEqual([
      ['4.000000', '3.000000', '1.000000', '75.00', '75.000000'],
      ['4.000000', '3.000000', '1.000000', '50.00', '50.000000'],
    ]);
  });

  it('keeps the sort list when one row has no cost per kilo', async () => {
    mocks.schema.mockReturnValue({
      from: (name: string) =>
        table(
          name === 'sort_history'
            ? fixture('sorts').map((row) => ({
                ...row,
                cost_per_kg_text: null,
              }))
            : fixture(tables[name]),
        ),
    });
    const sorts = await listSorts();
    expect(sorts.map((sort) => sort.costPerKg)).toEqual([null, null]);
    render(<SortList sorts={sorts} />);
    expect(screen.getAllByText('تكلفة الكيلو —')).toHaveLength(2);
  });

  it('lists counts, a waiting count and the items to count', async () => {
    const [count] = await listCounts();
    expect([count?.shortageValue, count?.surplusValue]).toEqual([
      '442.30',
      '20.00',
    ]);
    expect((await listPendingCounts()).map((row) => row.itemCount)).toEqual([
      1,
    ]);
    expect((await listDailyItems()).map((item) => item.name)).toEqual([
      '8w A',
      '8w B',
      '8w M',
    ]);
  });

  it('opens the detail of an old-dated count with its ledger rows', async () => {
    const detail = await loadCountDerivation(
      '8009bf0e-f671-480a-a9bd-8926c4757785',
    );
    expect(
      detail.lines.flatMap((line) =>
        line.postings.map((posting) => [
          posting.role,
          movementLabel(posting.movementType),
          posting.totalCost,
        ]),
      ),
    ).toEqual([
      ['original', movementLabel('closed_period'), '20'],
      ['original', movementLabel('closed_period'), '-442.3'],
    ]);
    expect(movementLabel('closed_period')).not.toBe('closed_period');
  });

  it('lists waste documents and purchases', async () => {
    const page = await loadHistoryPage(null);
    expect(page.entries.map((entry) => Number(entry.value))).toEqual([150, 50]);
    const [purchase] = await listPurchases();
    expect(purchase?.totalPaid).toBe('500.00');
    expect(purchase?.lines.map((line) => line.amountPaid)).toEqual(['500.00']);
  });

  it('lists the decision queue and unlinked refunds', async () => {
    const queue = await loadQueuePage('all', null);
    expect(queue.rows.map((row) => row.orderId)).toEqual(['o1']);
    expect((await loadUnlinkedRefunds()).map((row) => row.txId)).toEqual([
      'tx-old',
    ]);
  });

  it('opens the order cost detail', async () => {
    const detail = await loadOrderCost('o1');
    const posted = detail.applications.flatMap((entry) => entry.posted);
    expect(posted.map((row) => row.movementType)).toEqual([
      'closed_period',
      'closed_period',
      'closed_period',
    ]);
  });

  it('loads the shift status and the opening page', async () => {
    const shifts = await loadShiftStatuses(['sh-8u']);
    expect(shifts.byId.get('sh-8u')?.shiftId).toBe('sh-8u');
    const opening = await loadOpeningReview();
    expect(opening.roster.map((item) => item.name)).toHaveLength(3);
  });

  it('shows the item list with the balances of those documents', async () => {
    mocks.schema.mockReturnValue({
      from: () =>
        table(
          fixture('countItems').map((row) => {
            const balance = row.item_balances as Record<string, string>;
            return {
              ...row,
              kind: 'seafood',
              parent_item_id: null,
              item_balances: {
                on_hand_qty: Number(balance.on_hand_qty_text),
                avg_cost: Number(balance.avg_cost_text),
                on_hand_value: Number(balance.on_hand_value_text),
              },
              item_loss_versions: [],
              item_conversion_versions: [],
              item_opening_prices: [],
            };
          }),
        ),
    });
    expect(
      (await listItems()).map((item) => [item.onHandQty, item.onHandValue]),
    ).toEqual([
      [3, 66.35],
      [12, 120],
      [4, 300],
    ]);
  });
});
