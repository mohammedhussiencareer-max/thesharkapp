import { describe, expect, it } from 'vitest';
import { isDefiniteRefusal, isUnknownOutcome } from '@/lib/write-outcome';
import {
  backDatedSortMessage,
  beforeOpeningSortMessage,
  isDefiniteRefusal as exportedDefiniteRefusal,
  isUnknownOutcome as exportedUnknownOutcome,
  mapSortError,
  mixedRequiredMessage,
  notEnoughStockMessage,
  phoneMessage,
  quantityScaleMessage,
  requestIdConflictMessage,
  retrySafeMessage,
  sizeNotChildMessage,
  sizesExceedMessage,
} from '@/sorting/errors';
import {
  clockBehindMessage,
  clockBehindServerMessage,
  futureTimeMessage,
  futureTimeServerMessage,
} from '@/lib/future-time';

describe('mapSortError', () => {
  it('translates the stable sort failures', () => {
    expect(
      mapSortError({
        code: '22023',
        message: 'not enough stock to sort',
      }),
    ).toBe(notEnoughStockMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'sum of sizes exceeds quantity taken',
      }),
    ).toBe(sizesExceedMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'size item is not a child of the mixed item',
      }),
    ).toBe(sizeNotChildMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'mixed item must be a fish_mixed item in kg',
      }),
    ).toBe(mixedRequiredMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'qty_taken must have at most 6 decimal places',
      }),
    ).toBe(quantityScaleMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'quantity must have at most 6 decimal places',
      }),
    ).toBe(quantityScaleMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'request_id already used for a different sort',
      }),
    ).toBe(requestIdConflictMessage);
    expect(
      mapSortError({
        code: '22023',
        message: 'مينفعش تكتب أرقام تليفونات أو أرقام قومية',
      }),
    ).toBe(phoneMessage);
  });

  it('keeps a retry safe when the unique key races or the reply is lost', () => {
    expect(mapSortError({ code: '23505', message: 'duplicate key' })).toBe(
      retrySafeMessage,
    );
  });

  it('names the item when a sort is before opening stock', () => {
    expect(
      mapSortError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: 'بوري',
      }),
    ).toBe(beforeOpeningSortMessage('بوري'));
    expect(
      mapSortError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: 'occurred_at 2026-10-22 is before opening',
      }),
    ).toBe(beforeOpeningSortMessage('الصنف'));
  });

  it('uses the shared back-dated sentence with the fallback item name', () => {
    expect(
      mapSortError({
        code: 'P0001',
        message: 'back-dated movement not supported yet',
        details: 'occurred_at 2026-10-22 is before last_occurred_at 2026-10-22',
      }),
    ).toBe(backDatedSortMessage('الصنف'));
  });
});

describe('write outcome re-export', () => {
  it('shares the allow-list classifier', () => {
    expect(exportedUnknownOutcome).toBe(isUnknownOutcome);
    expect(exportedDefiniteRefusal).toBe(isDefiniteRefusal);
  });
});

describe('a time in the future', () => {
  it('tells the owner to check the date and hour', () => {
    expect(
      mapSortError({ code: '22023', message: futureTimeServerMessage }),
    ).toBe(futureTimeMessage);
  });
});

describe('a server clock behind the last posting', () => {
  it('tells the owner to check the server clock', () => {
    expect(
      mapSortError({
        code: '55000',
        message: `${clockBehindServerMessage}: it reads x`,
      }),
    ).toBe(clockBehindMessage);
  });
});
