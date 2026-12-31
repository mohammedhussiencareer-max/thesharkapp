import { describe, expect, it } from 'vitest';
import {
  backDatedMessage,
  beforeOpeningMessage,
  genericPurchaseError,
  mapPurchaseError,
  permissionMessage,
} from '@/purchases/errors';
import {
  clockBehindMessage,
  clockBehindServerMessage,
  futureTimeMessage,
  futureTimeServerMessage,
} from '@/lib/future-time';

describe('mapPurchaseError', () => {
  it('names the item on a back-dated ledger error', () => {
    expect(
      mapPurchaseError({
        code: 'P0001',
        message: 'back-dated movement not supported yet',
        details: 'زيت',
      }),
    ).toBe(backDatedMessage('زيت'));
    expect(backDatedMessage('زيت')).toBe(
      'مينفعش تسجّل حركة لـ زيت بتاريخ أقدم من آخر حركة ليه — التعديل بأثر رجعي جاي في مرحلة لاحقة',
    );
  });

  it('names the item when a movement is before opening stock', () => {
    expect(
      mapPurchaseError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: 'زيت',
      }),
    ).toBe(beforeOpeningMessage('زيت'));
    expect(
      mapPurchaseError({
        code: 'P0001',
        message: 'movement is before opening stock',
        details: 'occurred_at 2026-10-21 is before opening',
      }),
    ).toBe(beforeOpeningMessage('الصنف'));
  });

  it('points to the saved list when a request id was reused with edits', () => {
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'request_id already used for a different purchase',
      }),
    ).toBe(
      'الحفظ اللي فات ممكن يكون اتسجل قبل التعديل. راجع قايمة المشتريات قبل ما تسجّل تاني',
    );
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'request_id already used for a different opening',
      }),
    ).toBe(
      'الحفظ اللي فات ممكن يكون اتسجل قبل التعديل. راجع الأرصدة قبل ما تسجّل تاني',
    );
  });

  it('maps permission, validation, and unknown failures', () => {
    expect(
      mapPurchaseError({ code: '42501', message: 'permission denied' }),
    ).toBe(permissionMessage);
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'item already has movements: جمبري',
      }),
    ).toBe(
      'مينفعش تسجّل رصيد افتتاحي لـ جمبري — الصنف عليه حركات قبل كده. علّمه «صفر صريح» وقت تفعيل المخزون وبعدين ظبّط رصيده بجرد',
    );
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'duplicate opening item: زيت',
      }),
    ).toBe('الصنف زيت متكرر في الرصيد الافتتاحي');
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'unknown unit "دلو" for item زيت',
      }),
    ).toBe('الوحدة دلو مش معرّفة للصنف زيت');
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'amount_paid must be in piasters',
      }),
    ).toBe('المبلغ لأقرب قرش');
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'unit_cost must have at most 6 decimal places',
      }),
    ).toBe('تكلفة الوحدة مينفعش تبقى أدق من 6 خانات');
    expect(
      mapPurchaseError({
        code: '22023',
        message: 'opening stock date is before the restatement window',
      }),
    ).toBe('تاريخ الرصيد الافتتاحي أقدم من فترة الـ 35 يوم المسموحة');
    expect(mapPurchaseError({ code: '22023', message: 'something new' })).toBe(
      'البيانات مش مظبوطة',
    );
    expect(mapPurchaseError({ message: 'boom' })).toBe(genericPurchaseError);
    expect(mapPurchaseError(null)).toBe(genericPurchaseError);
  });
});

describe('a time in the future', () => {
  it('tells the owner to check the date and hour', () => {
    expect(
      mapPurchaseError({ code: '22023', message: futureTimeServerMessage }),
    ).toBe(futureTimeMessage);
  });
});

describe('a server clock behind the last posting', () => {
  it('tells the owner to check the server clock', () => {
    expect(
      mapPurchaseError({
        code: '55000',
        message: `${clockBehindServerMessage}: it reads x`,
      }),
    ).toBe(clockBehindMessage);
  });
});
