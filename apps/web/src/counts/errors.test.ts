import { describe, expect, it } from 'vitest';
import { isPayloadRefusal, isUnknownOutcome } from '@/lib/write-outcome';
import {
  backDatedCountMessage,
  beforeOpeningCountMessage,
  baseUnitChangedMessage,
  frequencyMessage,
  inactiveItemMessage,
  insideShiftMessage,
  isPayloadRefusal as exportedPayloadRefusal,
  mapCountError,
  openShiftMessage,
  phoneMessage,
  quantityScaleMessage,
  requestIdConflictMessage,
  retrySafeMessage,
  unknownItemMessage,
  waitingForSyncMessage,
} from '@/counts/errors';
import {
  clockBehindMessage,
  clockBehindServerMessage,
  futureTimeMessage,
  futureTimeServerMessage,
} from '@/lib/future-time';

describe('mapCountError', () => {
  it('translates the stable count refusals', () => {
    expect(
      mapCountError({
        code: '22023',
        message: 'count time is inside a shift',
      }),
    ).toBe(insideShiftMessage);
    expect(
      mapCountError({ code: '22023', message: 'a shift is still open' }),
    ).toBe(openShiftMessage);
    expect(waitingForSyncMessage).toBe(
      'الجرد اتحفظ ومستني مزامنة جديدة تبدأ بعد دلوقتي. بعد المزامنة دوس «سجّل الجرد» تاني.',
    );
    expect(
      mapCountError({
        code: '22023',
        message: 'item count frequency does not match',
      }),
    ).toBe(frequencyMessage);
    expect(mapCountError({ code: '22023', message: 'item is inactive' })).toBe(
      inactiveItemMessage,
    );
    expect(
      mapCountError({ code: '22023', message: 'unknown stock item' }),
    ).toBe(unknownItemMessage);
    expect(
      mapCountError({ code: '22023', message: 'item base unit changed' }),
    ).toBe(baseUnitChangedMessage);
    expect(
      isPayloadRefusal({ code: '22023', message: 'item base unit changed' }),
    ).toBe(true);
    expect(
      mapCountError({
        code: '22023',
        message: 'counted_qty must have at most 6 decimal places',
      }),
    ).toBe(quantityScaleMessage);
    expect(
      mapCountError({
        code: '22023',
        message: 'request_id already used for a different count',
      }),
    ).toBe(requestIdConflictMessage);
    expect(
      mapCountError({
        code: '22023',
        message: 'مينفعش تكتب أرقام تليفونات أو أرقام قومية',
      }),
    ).toBe(phoneMessage);
  });

  it('keeps a retry safe when the unique key races', () => {
    expect(mapCountError({ code: '23505', message: 'duplicate key' })).toBe(
      retrySafeMessage,
    );
    expect(isUnknownOutcome({ code: '23505', message: 'duplicate key' })).toBe(
      true,
    );
  });

  it('uses the item name, and falls back when the detail is the ledger timestamp', () => {
    expect(
      mapCountError({
        code: 'P0001',
        message: 'back-dated movement not supported yet',
        details: 'بلطي',
      }),
    ).toBe(backDatedCountMessage('بلطي'));
    expect(
      mapCountError({
        code: 'P0001',
        message: 'back-dated movement not supported yet',
        details: 'occurred_at 2026-10-22 is before last_occurred_at',
      }),
    ).toBe(backDatedCountMessage('الصنف'));
    expect(exportedPayloadRefusal({ code: 'P0001', message: 'x' })).toBe(
      isPayloadRefusal({ code: 'P0001', message: 'x' }),
    );
  });

  it('names the item when a count is before opening stock', () => {
    expect(
      mapCountError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: 'بلطي',
      }),
    ).toBe(beforeOpeningCountMessage('بلطي'));
    expect(
      mapCountError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: 'occurred_at 2026-10-22 is before opening',
      }),
    ).toBe(beforeOpeningCountMessage('الصنف'));
    expect(
      mapCountError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: '',
      }),
    ).toBe(beforeOpeningCountMessage('الصنف'));
    expect(
      mapCountError({
        code: 'P0001',
        message: 'movement is before opening stock',
      }),
    ).toBe(beforeOpeningCountMessage('الصنف'));
    expect(beforeOpeningCountMessage('بلطي')).toBe(
      'مينفعش تسجّل حركة لـ بلطي قبل رصيده الافتتاحي',
    );
  });
});

describe('a time in the future', () => {
  it('tells the owner to check the date and hour', () => {
    expect(
      mapCountError({ code: '22023', message: futureTimeServerMessage }),
    ).toBe(futureTimeMessage);
  });
});

describe('a server clock behind the last posting', () => {
  it('tells the owner to check the server clock', () => {
    expect(
      mapCountError({
        code: '55000',
        message: `${clockBehindServerMessage}: it reads x`,
      }),
    ).toBe(clockBehindMessage);
  });
});
