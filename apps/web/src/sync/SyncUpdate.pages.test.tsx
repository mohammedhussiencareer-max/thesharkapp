import { act, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { runDeductions } from '@/accounting/api';
import { zeroAccountingCounts } from '@/accounting/run';
import { listCounts, listDailyItems, listPendingCounts } from '@/counts/api';
import { resetHeldWrites } from '@/items/request-id';
import { CountsPage } from '@/pages/CountsPage';
import { SalesPage } from '@/pages/SalesPage';
import { loadSalesHome } from '@/sales/api';
import { runAccountingAfterUpdate } from '@/sync/accounting';
import { loadLastSyncAt } from '@/sync/api';
import { setSyncStoreForTests } from '@/sync/store';
import { harness, resultEvent, settle, type Harness } from '@/sync/test-kit';

vi.mock('@/sales/api', () => ({ loadSalesHome: vi.fn() }));
vi.mock('@/sync/api', () => ({ loadLastSyncAt: vi.fn() }));
vi.mock('@/counts/api', () => ({
  listDailyItems: vi.fn(),
  listWeeklyItems: vi.fn(),
  listCounts: vi.fn(),
  listPendingCounts: vi.fn(),
  recordCount: vi.fn(),
  recordWeeklyCount: vi.fn(),
  recordStoredCount: vi.fn(),
}));
vi.mock('@/accounting/api', () => ({
  loadProcessingSummary: vi.fn(() =>
    Promise.resolve({
      activated: false,
      pendingCount: '0',
      blockedCount: '0',
      failedCount: '0',
      processedEventCount: '0',
      openEventCount: '0',
      openSpanCount: '0',
      coverage: null,
      parked: [],
      parkedCount: '0',
      parkedTruncated: false,
    }),
  ),
  loadShiftStatuses: vi.fn(() =>
    Promise.resolve({ byId: new Map(), capped: false }),
  ),
  runDeductions: vi.fn(),
  recordRunFailure: vi.fn(),
  retryParkedOrder: vi.fn(),
}));

function install(h: Harness): void {
  setSyncStoreForTests(h.store);
}

describe('the update on the pages', () => {
  beforeEach(() => {
    resetHeldWrites();
    vi.mocked(loadLastSyncAt).mockResolvedValue('2026-12-16T10:00:00.000Z');
    vi.mocked(loadSalesHome).mockReset();
    vi.mocked(loadSalesHome).mockResolvedValue({
      shifts: [],
      lastSyncAt: null,
    });
    vi.mocked(runDeductions).mockReset();
    vi.mocked(runDeductions).mockResolvedValue({
      stop: 'empty',
      calls: 1,
      counts: zeroAccountingCounts(),
      criticalOrderId: null,
      report: null,
      cause: null,
    });
    vi.mocked(listDailyItems).mockReset();
    vi.mocked(listDailyItems).mockResolvedValue([]);
    vi.mocked(listCounts).mockReset();
    vi.mocked(listCounts).mockResolvedValue([]);
    vi.mocked(listPendingCounts).mockReset();
    vi.mocked(listPendingCounts).mockResolvedValue([]);
  });

  afterEach(() => {
    setSyncStoreForTests(null);
  });

  it('the sales page shows the button, reloads its data after a good result and runs the accounting', async () => {
    // The real accounting start of the app, not the counting fake.
    const h = harness({ runAccounting: runAccountingAfterUpdate });
    install(h);
    render(
      <MemoryRouter>
        <SalesPage />
      </MemoryRouter>,
    );
    expect(
      await screen.findByRole('button', { name: 'تحديث المبيعات' }),
    ).toBeInTheDocument();
    await waitFor(() => {
      expect(loadSalesHome).toHaveBeenCalledTimes(1);
    });

    await act(async () => {
      screen.getByRole('button', { name: 'تحديث المبيعات' }).click();
      await settle();
    });
    expect(h.fake.starts).toHaveLength(1);
    await act(async () => {
      h.fake.emit(resultEvent(true));
      await settle();
    });
    await waitFor(() => {
      expect(runDeductions).toHaveBeenCalledTimes(1);
    });
    // The page reads its data again after the result (and again after the
    // accounting when React does not batch the two).
    await waitFor(() => {
      expect(vi.mocked(loadSalesHome).mock.calls.length).toBeGreaterThanOrEqual(
        2,
      );
    });
  });

  it('the sales page says that updating works in the desktop program only, outside it', async () => {
    install(harness({ desktop: false }));
    render(
      <MemoryRouter>
        <SalesPage />
      </MemoryRouter>,
    );
    expect(
      await screen.findByText('تحديث المبيعات بيشتغل من برنامج سطح المكتب بس.'),
    ).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'تحديث المبيعات' })).toBeNull();
  });

  it('the counts page has the same button and reads its data again after a result', async () => {
    const h = harness();
    install(h);
    render(
      <MemoryRouter>
        <CountsPage />
      </MemoryRouter>,
    );
    expect(
      await screen.findByRole('button', { name: 'تحديث المبيعات' }),
    ).toBeInTheDocument();
    await waitFor(() => {
      expect(listCounts).toHaveBeenCalledTimes(1);
    });
    await act(async () => {
      screen.getByRole('button', { name: 'تحديث المبيعات' }).click();
      await settle();
    });
    await act(async () => {
      h.fake.emit(resultEvent(false));
      await settle();
    });
    await waitFor(() => {
      expect(vi.mocked(listCounts).mock.calls.length).toBeGreaterThanOrEqual(2);
    });
    expect(
      screen.getByText('التحديث اتحفظ بس مش كامل. التحديث الجاي هيحاول تاني.'),
    ).toBeInTheDocument();
  });

  it('the counts page outside the desktop program has no button', async () => {
    install(harness({ desktop: false }));
    render(
      <MemoryRouter>
        <CountsPage />
      </MemoryRouter>,
    );
    expect(
      await screen.findByText('تحديث المبيعات بيشتغل من برنامج سطح المكتب بس.'),
    ).toBeInTheDocument();
  });
});
