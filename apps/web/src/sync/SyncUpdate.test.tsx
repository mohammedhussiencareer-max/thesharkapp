import { act, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { formatCairo } from '@/lib/cairo';
import { loadLastSyncAt } from '@/sync/api';
import { errorTexts, incompleteText, completeText } from '@/sync/labels';
import { syncErrorCodes } from '@/sync/events';
import { SyncUpdate } from '@/sync/SyncUpdate';
import { setSyncStoreForTests } from '@/sync/store';
import {
  harness,
  progressEvent,
  resultEvent,
  session,
  settle,
  type Harness,
} from '@/sync/test-kit';

vi.mock('@/sync/api', () => ({ loadLastSyncAt: vi.fn() }));

const lastSync = '2026-12-16T10:00:00.000Z';

function show(h: Harness, props: { refreshKey?: number } = {}) {
  setSyncStoreForTests(h.store);
  return render(<SyncUpdate {...props} />);
}

async function press(): Promise<void> {
  await act(async () => {
    fireEvent.click(screen.getByRole('button', { name: 'تحديث المبيعات' }));
    await settle();
  });
}

describe('SyncUpdate', () => {
  beforeEach(() => {
    vi.mocked(loadLastSyncAt).mockReset();
    vi.mocked(loadLastSyncAt).mockResolvedValue(lastSync);
  });

  afterEach(() => {
    setSyncStoreForTests(null);
  });

  describe('outside the desktop program', () => {
    it('has no button, says where updating works, and still shows the last time', async () => {
      show(harness({ desktop: false }));
      expect(screen.queryByRole('button')).toBeNull();
      expect(
        screen.getByText('تحديث المبيعات بيشتغل من برنامج سطح المكتب بس.'),
      ).toBeInTheDocument();
      expect(
        await screen.findByText(`آخر مزامنة ${formatCairo(lastSync)}`),
      ).toBeInTheDocument();
    });

    it('shows no time when no update has ended well yet', async () => {
      vi.mocked(loadLastSyncAt).mockResolvedValue(null);
      show(harness({ desktop: false }));
      await act(async () => {
        await settle();
      });
      expect(screen.queryByText(/آخر مزامنة/)).toBeNull();
    });

    it('does not fail when the time cannot be read', async () => {
      vi.mocked(loadLastSyncAt).mockRejectedValue(new Error('x'));
      show(harness({ desktop: false }));
      await act(async () => {
        await settle();
      });
      expect(screen.queryByRole('alert')).toBeNull();
    });
  });

  describe('in the desktop program', () => {
    it('has the button and the last time', async () => {
      show(harness());
      expect(
        screen.getByRole('button', { name: 'تحديث المبيعات' }),
      ).toBeEnabled();
      expect(
        await screen.findByText(`آخر مزامنة ${formatCairo(lastSync)}`),
      ).toBeInTheDocument();
      expect(screen.queryByText(/بيشتغل من برنامج سطح المكتب/)).toBeNull();
    });

    it('starts the update, shows each step as a short sentence, and disables the button', async () => {
      const h = harness();
      show(h);
      await press();
      expect(h.fake.starts).toHaveLength(1);
      expect(screen.getByRole('button')).toBeDisabled();
      expect(screen.getByRole('button')).toHaveTextContent(
        'جاري تحديث المبيعات…',
      );
      expect(screen.getByRole('status')).toHaveTextContent('بنبدأ التحديث…');

      const steps: Array<[Parameters<typeof progressEvent>[0], string]> = [
        [
          { step: 'reading', pagesTotal: 0, pagesDone: 0 },
          'بنقرا المبيعات من الكاشير…',
        ],
        [
          { step: 'sending', pagesDone: 1, pagesTotal: 4 },
          'بنحفظ المبيعات، صفحة 2 من 4…',
        ],
        [
          { step: 'checking_missing' },
          'بنراجع الطلبات اللي اتشالت من الكاشير…',
        ],
        [{ step: 'applying_scope' }, 'بنثبّت نتيجة التحديث…'],
        [{ step: 'finishing' }, 'بننهي التحديث…'],
      ];
      for (const [patch, text] of steps) {
        act(() => {
          h.fake.emit(progressEvent(patch));
        });
        expect(screen.getByRole('status')).toHaveTextContent(text);
      }
    });

    it('a double click starts one program', async () => {
      const h = harness();
      const hold = h.fake.holdStart();
      show(h);
      const button = screen.getByRole('button', { name: 'تحديث المبيعات' });
      await act(async () => {
        fireEvent.click(button);
        fireEvent.click(button);
        await settle();
      });
      expect(h.fake.starts).toHaveLength(1);
      await act(async () => {
        hold.release();
        await settle();
      });
      expect(h.fake.starts).toHaveLength(1);
    });

    it('a good complete result says so, and the button is back', async () => {
      const h = harness();
      show(h);
      await press();
      await act(async () => {
        h.fake.emit(resultEvent(true));
        await settle();
      });
      expect(screen.getByRole('status')).toHaveTextContent(completeText);
      expect(screen.queryByRole('alert')).toBeNull();
      expect(screen.getByRole('button')).toBeEnabled();
    });

    it('a result that is not complete does not look like a success', async () => {
      const h = harness();
      show(h);
      await press();
      await act(async () => {
        h.fake.emit(resultEvent(false));
        await settle();
      });
      const text = screen.getByRole('status').textContent ?? '';
      expect(text).toBe(incompleteText);
      expect(text).toContain('مش كامل');
      expect(text).toContain('التحديث الجاي هيحاول تاني');
      expect(text).not.toBe(completeText);
    });

    for (const code of syncErrorCodes) {
      it(`shows what to do for the error ${code}`, async () => {
        const h = harness();
        show(h);
        await press();
        await act(async () => {
          h.fake.emit({ type: 'error', code });
          await settle();
        });
        expect(screen.getByRole('alert')).toHaveTextContent(errorTexts[code]);
        expect(screen.getByRole('button')).toBeEnabled();
      });
    }

    it('says the session is not valid when there is none, and starts nothing', async () => {
      const h = harness({ getSession: () => Promise.resolve(null) });
      show(h);
      await press();
      expect(h.fake.starts).toEqual([]);
      expect(screen.getByRole('alert')).toHaveTextContent(
        errorTexts.session_invalid,
      );
    });

    it('refreshes the token that is about to end before it starts', async () => {
      const h = harness({
        getSession: () => Promise.resolve(session('token-old', 120)),
      });
      show(h);
      await press();
      expect(h.calls.refresh).toBe(1);
      expect(h.fake.starts[0]?.accessToken).toBe('token-refreshed');
    });

    it('after a good result it reads the last time again', async () => {
      const h = harness();
      show(h);
      await screen.findByText(`آخر مزامنة ${formatCairo(lastSync)}`);
      const next = '2026-12-16T11:30:00.000Z';
      vi.mocked(loadLastSyncAt).mockResolvedValue(next);
      await press();
      await act(async () => {
        h.fake.emit(resultEvent(true));
        await settle();
      });
      expect(
        await screen.findByText(`آخر مزامنة ${formatCairo(next)}`),
      ).toBeInTheDocument();
    });

    it('leaving the page does not stop the update; coming back shows its state', async () => {
      const h = harness();
      const first = show(h);
      await press();
      act(() => {
        h.fake.emit(
          progressEvent({ step: 'sending', pagesDone: 2, pagesTotal: 5 }),
        );
      });
      first.unmount();
      // The update goes on while no page shows it.
      act(() => {
        h.fake.emit(
          progressEvent({ step: 'sending', pagesDone: 3, pagesTotal: 5 }),
        );
      });
      show(h);
      expect(screen.getByRole('button')).toBeDisabled();
      expect(screen.getByRole('status')).toHaveTextContent(
        'بنحفظ المبيعات، صفحة 4 من 5…',
      );
      expect(h.fake.starts).toHaveLength(1);
      // And it ends on its own, with its work done.
      await act(async () => {
        h.fake.emit(resultEvent(true));
        await settle();
      });
      expect(screen.getByRole('status')).toHaveTextContent(completeText);
      expect(h.calls.accounting).toBe(1);
    });
  });
});
