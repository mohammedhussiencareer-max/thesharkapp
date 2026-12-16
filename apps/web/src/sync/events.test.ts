import { describe, expect, it } from 'vitest';
import { parseSyncEvent, parseSyncStatus, syncErrorCodes } from '@/sync/events';

const counts = {
  read: 1,
  inserted: 1,
  updated: 0,
  unchanged: 0,
  stale: 0,
  missing: 0,
  shiftsUpserted: 1,
  shiftsSkipped: 0,
  transactions: 0,
};

const result = {
  type: 'result',
  mode: 'period',
  complete: true,
  pages: 1,
  shiftsSent: 1,
  confirmedMissing: 0,
  missingShifts: 0,
  counts,
};

const progress = {
  type: 'progress',
  step: 'reading',
  pagesDone: 0,
  pagesTotal: 0,
  shiftsSent: 0,
  ordersSent: 0,
  round: 0,
};

describe('parseSyncEvent', () => {
  it('takes the three known shapes', () => {
    expect(parseSyncEvent(progress)).toMatchObject({ type: 'progress' });
    expect(parseSyncEvent(result)).toMatchObject({
      type: 'result',
      complete: true,
    });
    for (const code of syncErrorCodes) {
      expect(parseSyncEvent({ type: 'error', code })).toEqual({
        type: 'error',
        code,
      });
    }
  });

  it('drops everything else', () => {
    for (const value of [
      null,
      undefined,
      'error',
      [],
      {},
      { type: 'log', text: 'x' },
      { type: 'error', code: 'boom' },
      { type: 'error', code: 'other', message: 'order 12' },
      { ...progress, step: 'hacking' },
      { ...progress, pagesDone: -1 },
      { ...progress, orderId: 'x' },
      { ...result, mode: 'recent' },
      { ...result, complete: 'yes' },
      { ...result, counts: { ...counts, extra: 1 } },
      { ...result, counts: { ...counts, read: 1.5 } },
    ]) {
      expect(parseSyncEvent(value)).toBeNull();
    }
  });

  it('keeps only numbers and names of the known shape', () => {
    expect(Object.keys(parseSyncEvent(result) ?? {}).sort()).toEqual([
      'complete',
      'confirmedMissing',
      'missingShifts',
      'mode',
      'pages',
      'shiftsSent',
      'type',
    ]);
  });
});

describe('parseSyncStatus', () => {
  it('reads whether the program runs and its last event', () => {
    expect(parseSyncStatus({ running: false, last: null })).toEqual({
      running: false,
      last: null,
    });
    expect(parseSyncStatus({ running: true, last: progress })?.last?.type).toBe(
      'progress',
    );
    expect(parseSyncStatus({ running: true })).toEqual({
      running: true,
      last: null,
    });
    expect(parseSyncStatus({ running: 'yes' })).toBeNull();
    expect(parseSyncStatus({ running: true, last: { type: 'x' } })).toBeNull();
  });
});
