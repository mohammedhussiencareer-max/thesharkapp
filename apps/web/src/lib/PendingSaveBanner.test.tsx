import { act, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { PendingSaveBanner } from '@/lib/PendingSaveBanner';
import {
  guardSave,
  readSaveGuard,
  resetSaveGuard,
  saveGuardKey,
} from '@/lib/save-guard';

const rpc = vi.hoisted(() => vi.fn());

vi.mock('@/lib/supabase', () => ({
  supabase: { schema: () => ({ rpc }) },
}));

const args = { p_purchase: { request_id: 'a', amount: '150.00' } };
const retryName = 'إعادة المحاولة';
const discardName = 'شيل الحفظ المعلّق';

async function loseSave(): Promise<void> {
  await guardSave('record_purchase', 'a', args, () =>
    Promise.reject(new TypeError('Failed to fetch')),
  ).catch(() => undefined);
}

async function loseSaveBeforeRestart(): Promise<void> {
  await loseSave();
  const raw = window.localStorage.getItem(saveGuardKey) ?? '';
  resetSaveGuard();
  window.localStorage.setItem(saveGuardKey, raw);
}

function show() {
  const onSettled = vi.fn();
  render(
    <MemoryRouter>
      <PendingSaveBanner onSettled={onSettled} />
    </MemoryRouter>,
  );
  return onSettled;
}

async function press(name: string): Promise<void> {
  await act(async () => {
    fireEvent.click(screen.getByRole('button', { name }));
    await Promise.resolve();
  });
}

beforeEach(() => {
  rpc.mockReset();
});

describe('PendingSaveBanner', () => {
  it('shows nothing when no save is waiting', () => {
    show();
    expect(screen.queryByRole('region')).not.toBeInTheDocument();
  });

  it('after a restart, sends the same save again and reports it once', async () => {
    await loseSaveBeforeRestart();
    rpc.mockResolvedValue({ data: 'id', error: null });
    const onSettled = show();
    expect(screen.getByText(/آخر حفظ مش متأكد/)).toHaveTextContent('مشتريات');
    await press(retryName);
    expect(rpc.mock.calls).toEqual([['record_purchase', args]]);
    expect(screen.getByRole('status')).toHaveTextContent('اتسجل مرة واحدة');
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
    expect(onSettled).not.toHaveBeenCalled();
  });

  it('remounts the page when the save came from this page load', async () => {
    await loseSave();
    rpc.mockResolvedValue({ data: 'id', error: null });
    const onSettled = show();
    await press(retryName);
    expect(onSettled).toHaveBeenCalledTimes(1);
  });

  it('offers to drop the save only after a retry stays unproved, and asks first', async () => {
    await loseSaveBeforeRestart();
    rpc.mockRejectedValue(new TypeError('Failed to fetch'));
    show();
    expect(
      screen.queryByRole('button', { name: discardName }),
    ).not.toBeInTheDocument();
    await press(retryName);
    expect(screen.getByRole('alert')).toHaveTextContent('لسه مش متأكدين');
    await press(discardName);
    expect(readSaveGuard().kind).toBe('pending');
    expect(screen.getByRole('link', { name: 'صفحة مشتريات' })).toHaveAttribute(
      'href',
      '/purchases',
    );
    await press('راجعت، شيله');
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('says the save was not stored when the server proves it', async () => {
    await loseSaveBeforeRestart();
    rpc.mockResolvedValue({
      data: null,
      error: { code: '22023', message: 'purchased_at is required' },
    });
    show();
    await press(retryName);
    expect(screen.getByRole('status')).toHaveTextContent('ما اتسجلش');
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });

  it('points a waiting count to the counts page', async () => {
    await guardSave('record_count', 'c', { p_count: {} }, () =>
      Promise.reject(new TypeError('Failed to fetch')),
    ).catch(() => undefined);
    rpc.mockResolvedValue({
      data: { status: 'waiting_for_sync' },
      error: null,
    });
    show();
    await press(retryName);
    expect(screen.getByRole('status')).toHaveTextContent('مستني مزامنة');
  });

  it('does not remount a page when a save from before the restart is refused', async () => {
    await loseSaveBeforeRestart();
    rpc.mockResolvedValue({
      data: null,
      error: { code: '40001', message: 'conversion changed' },
    });
    const onSettled = show();
    await press(retryName);
    expect(screen.getByRole('status')).toHaveTextContent(
      'معامل التحويل اتغيّر',
    );
    expect(onSettled).not.toHaveBeenCalled();
  });

  it('says the save arrived when the stored copy cannot be removed', async () => {
    await loseSaveBeforeRestart();
    rpc.mockResolvedValue({ data: 'id', error: null });
    show();
    const remove = vi
      .spyOn(Storage.prototype, 'removeItem')
      .mockImplementation(() => {
        throw new Error('read only');
      });
    await press(retryName);
    expect(screen.getByRole('alert')).toHaveTextContent('الحفظ وصل للسيرفر');
    expect(
      screen.queryByRole('button', { name: discardName }),
    ).not.toBeInTheDocument();
    remove.mockRestore();
  });

  it('forgets the old answer when the next save is lost too', async () => {
    await loseSaveBeforeRestart();
    rpc.mockRejectedValue(new TypeError('Failed to fetch'));
    show();
    await press(retryName);
    await press(discardName);
    await act(async () => {
      await guardSave('record_purchase', 'a', args, () =>
        Promise.resolve({ error: null }),
      );
      await guardSave('record_purchase', 'b', args, () =>
        Promise.reject(new TypeError('Failed to fetch')),
      ).catch(() => undefined);
    });
    expect(screen.getByRole('button', { name: retryName })).toBeEnabled();
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
    expect(
      screen.queryByRole('button', { name: 'راجعت، شيله' }),
    ).not.toBeInTheDocument();
  });

  it.each([
    ['refused', { data: null, error: { code: '22023', message: 'x' } }],
    ['saved', { data: 'id', error: null }],
  ])(
    'drops the answer about the last save when the next one is %s by the page',
    async (_name, answer) => {
      await loseSaveBeforeRestart();
      rpc.mockResolvedValue({ data: 'id', error: null });
      show();
      await press(retryName);
      expect(screen.getByRole('status')).toBeInTheDocument();
      let finish: (value: typeof answer) => void = () => {};
      let next: Promise<unknown> = Promise.resolve();
      act(() => {
        next = guardSave(
          'record_purchase',
          'b',
          args,
          () =>
            new Promise<typeof answer>((resolve) => {
              finish = resolve;
            }),
        );
      });
      await act(async () => {
        finish(answer);
        await next;
      });
      expect(readSaveGuard()).toEqual({ kind: 'empty' });
      expect(screen.queryByRole('status')).not.toBeInTheDocument();
    },
  );

  it('does not call a decision saved when the stock is not active', async () => {
    await guardSave('set_order_disposition', 'd', { p_request_id: 'd' }, () =>
      Promise.reject(new TypeError('Failed to fetch')),
    ).catch(() => undefined);
    rpc.mockResolvedValue({ data: { status: 'not_activated' }, error: null });
    show();
    await press(retryName);
    expect(screen.getByRole('status')).toHaveTextContent('ما اتسجلش');
  });

  it('explains a damaged save and drops it after confirmation', async () => {
    window.localStorage.setItem(saveGuardKey, '{');
    show();
    expect(
      screen.queryByRole('button', { name: retryName }),
    ).not.toBeInTheDocument();
    await press(discardName);
    await press('راجعت، شيله');
    expect(readSaveGuard()).toEqual({ kind: 'empty' });
  });
});
