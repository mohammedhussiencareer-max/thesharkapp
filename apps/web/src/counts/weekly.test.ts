import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  listWeeklyItems,
  recordStoredCount,
  recordWeeklyCount,
} from '@/counts/api';
import { readSaveGuard } from '@/lib/save-guard';

const mocks = vi.hoisted(() => ({ schema: vi.fn() }));

vi.mock('@/lib/supabase', () => ({ supabase: { schema: mocks.schema } }));

function item(id: string, frequency: string, active = true) {
  return {
    id,
    name: id,
    base_unit: 'piece',
    active,
    count_frequency: frequency,
    item_balances: null,
  };
}

describe('weekly counts api', () => {
  beforeEach(() => {
    mocks.schema.mockReset();
  });

  it('lists only active weekly items', async () => {
    const result = {
      data: [
        item('bag', 'weekly'),
        item('fish', 'daily'),
        item('old', 'weekly', false),
      ],
      error: null,
    };
    const chain: Record<string, unknown> = {};
    for (const step of ['select', 'order', 'range']) chain[step] = () => chain;
    chain.then = (resolve: (value: unknown) => unknown) =>
      Promise.resolve(result).then(resolve);
    mocks.schema.mockReturnValue({ from: () => chain });
    expect((await listWeeklyItems()).map((row) => row.id)).toEqual(['bag']);
  });

  it('sends the weekly frequency with the same request id', async () => {
    const rpc = vi.fn().mockResolvedValue({
      data: { status: 'waiting_for_sync' },
      error: null,
    });
    mocks.schema.mockReturnValue({ rpc });
    await expect(
      recordWeeklyCount({
        requestId: 'w1',
        countedAt: '2026-12-16T10:00:00.000Z',
        note: null,
        lines: [{ itemId: 'bag', countedQty: '0', expectedBaseUnit: 'piece' }],
      }),
    ).resolves.toEqual({ status: 'waiting_for_sync' });
    expect(rpc).toHaveBeenCalledWith('record_count', {
      p_count: {
        request_id: 'w1',
        frequency: 'weekly',
        counted_at: '2026-12-16T10:00:00.000Z',
        note: null,
        lines: [
          { item_id: 'bag', counted_qty: '0', expected_base_unit: 'piece' },
        ],
      },
    });
  });

  it('finishes a lost count from its waiting card, in the form the server stored', async () => {
    const rpc = vi.fn().mockRejectedValueOnce(new TypeError('Failed to fetch'));
    mocks.schema.mockReturnValue({ rpc });
    await recordWeeklyCount({
      requestId: 'w2',
      countedAt: '2026-12-16T10:00:00.000Z',
      note: null,
      lines: [{ itemId: 'bag', countedQty: '5', expectedBaseUnit: 'piece' }],
    }).catch(() => undefined);
    expect(readSaveGuard().kind).toBe('pending');
    rpc.mockResolvedValue({
      data: { status: 'posted', count_id: 'saved' },
      error: null,
    });
    await expect(
      recordStoredCount({
        note: null,
        lines: [
          {
            item_id: 'bag',
            counted_qty: '5.000000',
            expected_base_unit: 'piece',
          },
        ],
        frequency: 'weekly',
        counted_at: '2026-12-16T10:00:00+00:00',
        request_id: 'w2',
      }),
    ).resolves.toEqual({ status: 'posted', countId: 'saved' });
    expect(rpc.mock.calls[1]).toEqual(rpc.mock.calls[0]);
    expect(readSaveGuard().kind).toBe('empty');
  });
});
