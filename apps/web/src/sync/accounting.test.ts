import { beforeEach, describe, expect, it, vi } from 'vitest';
import { runDeductions } from '@/accounting/api';
import {
  accountingRunSubject,
  zeroAccountingCounts,
  type RunOutcome,
} from '@/accounting/run';
import {
  beginAction,
  hasAction,
  resetHeldWrites,
  unknownAction,
} from '@/items/request-id';
import { runAccountingAfterUpdate } from '@/sync/accounting';

vi.mock('@/accounting/api', () => ({ runDeductions: vi.fn() }));

function outcome(patch: Partial<RunOutcome>): RunOutcome {
  return {
    stop: 'empty',
    calls: 1,
    counts: zeroAccountingCounts(),
    criticalOrderId: null,
    report: null,
    cause: null,
    ...patch,
  };
}

describe('runAccountingAfterUpdate', () => {
  beforeEach(() => {
    vi.mocked(runDeductions).mockReset();
    resetHeldWrites();
  });

  it('runs the accounting work of the page and releases its action', async () => {
    vi.mocked(runDeductions).mockResolvedValue(outcome({ stop: 'empty' }));
    await runAccountingAfterUpdate();
    expect(runDeductions).toHaveBeenCalledTimes(1);
    expect(hasAction(accountingRunSubject)).toBe(false);
  });

  it('does not double a run that is in flight or waits for its retry', async () => {
    beginAction(accountingRunSubject, (requestId) => ({
      requestId,
      report: null,
    }));
    await runAccountingAfterUpdate();
    expect(runDeductions).not.toHaveBeenCalled();
    expect(hasAction(accountingRunSubject)).toBe(true);
  });

  it('never throws: not for a thrown error, not for a failed call', async () => {
    vi.mocked(runDeductions).mockRejectedValueOnce(new Error('network'));
    await expect(runAccountingAfterUpdate()).resolves.toBeUndefined();
    vi.mocked(runDeductions).mockResolvedValueOnce(
      outcome({
        stop: 'call_failed',
        report: 'unreported',
        cause: new Error('x'),
      }),
    );
    await expect(runAccountingAfterUpdate()).resolves.toBeUndefined();
  });

  it('keeps an unreported failure for the page to retry', async () => {
    vi.mocked(runDeductions).mockResolvedValue(
      outcome({
        stop: 'call_failed',
        report: 'unreported',
        cause: new Error('socket'),
      }),
    );
    await runAccountingAfterUpdate();
    expect(hasAction(accountingRunSubject)).toBe(true);
    expect(unknownAction(accountingRunSubject)).not.toBeNull();
  });
});
