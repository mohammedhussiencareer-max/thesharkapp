import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  listCounts,
  listDailyItems,
  listPendingCounts,
  listWeeklyItems,
  recordCount,
  recordWeeklyCount,
} from '@/counts/api';
import type { CountItem, CountRecord, PendingCount } from '@/counts/types';
import { CountsPage } from '@/pages/CountsPage';

vi.mock('@/counts/api', () => ({
  listDailyItems: vi.fn(),
  listWeeklyItems: vi.fn(),
  listCounts: vi.fn(),
  listPendingCounts: vi.fn(),
  recordCount: vi.fn(),
  recordStoredCount: vi.fn(),
  recordWeeklyCount: vi.fn(),
}));

const bag: CountItem = {
  id: 'bag',
  name: 'كيس',
  baseUnit: 'piece',
  onHandQty: '10',
  onHandValue: '20.00',
  avgCost: '2',
};

function waitingCount(requestId: string, frequency: string): PendingCount {
  return {
    requestId,
    preparedAt: '2026-12-16T10:00:00.000Z',
    countedAt: '2026-12-16T10:00:00.000Z',
    itemCount: 1,
    payload: { request_id: requestId, frequency, lines: [] },
  };
}

function show(frequency: 'daily' | 'weekly') {
  render(
    <MemoryRouter>
      <CountsPage frequency={frequency} />
    </MemoryRouter>,
  );
}

describe('weekly CountsPage', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    vi.mocked(listDailyItems).mockResolvedValue([]);
    vi.mocked(listWeeklyItems).mockResolvedValue([bag]);
    vi.mocked(listCounts).mockResolvedValue([]);
    vi.mocked(listPendingCounts).mockResolvedValue([]);
    vi.mocked(recordWeeklyCount).mockResolvedValue({
      status: 'posted',
      countId: 'saved',
    });
  });

  it('counts the weekly items and posts them as a weekly count', async () => {
    show('weekly');
    expect(
      screen.getByRole('heading', { name: 'الجرد الأسبوعي' }),
    ).toBeInTheDocument();
    fireEvent.change(await screen.findByLabelText('الكمية المعدودة كيس'), {
      target: { value: '8' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'حفظ' }));
    expect(await screen.findByRole('status')).toHaveTextContent('اتسجل الجرد');
    expect(recordWeeklyCount).toHaveBeenCalledTimes(1);
    expect(recordCount).not.toHaveBeenCalled();
    expect(listDailyItems).not.toHaveBeenCalled();
  });

  it('shows a waiting count only on the page of its frequency', async () => {
    vi.mocked(listPendingCounts).mockResolvedValue([
      waitingCount('weekly-one', 'weekly'),
      waitingCount('daily-one', 'daily'),
    ]);
    show('weekly');
    await waitFor(() => {
      expect(
        screen.getAllByRole('button', { name: 'سجّل الجرد' }),
      ).toHaveLength(1);
    });
  });

  it('lists only the results of its own frequency', async () => {
    const record = (
      id: string,
      frequency: 'daily' | 'weekly',
    ): CountRecord => ({
      id,
      countedAt: '2026-12-16T10:00:00.000Z',
      frequency,
      createdAt: '2026-12-16T10:00:00.000Z',
      note: `ملاحظة ${id}`,
      itemCount: 1,
      shortageValue: '0.00',
      surplusValue: '0.00',
      hasSurplus: false,
      revisedDifference: '0.00',
      compensatorSum: '0.00',
      hasCompensator: false,
    });
    vi.mocked(listCounts).mockResolvedValue([
      record('one', 'weekly'),
      record('two', 'daily'),
    ]);
    show('weekly');
    expect(await screen.findByText(/ملاحظة one/)).toBeInTheDocument();
    expect(screen.queryByText(/ملاحظة two/)).not.toBeInTheDocument();
  });
});
