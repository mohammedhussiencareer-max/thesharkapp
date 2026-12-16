import { describe, expect, it } from 'vitest';
import {
  unusualCount,
  unusualExpense,
  unusualPurchase,
  unusualWaste,
} from '@/lib/unusual';

const past = (amountPaid: string, baseQuantity = '10') => ({
  lines: [{ itemId: 'fish', baseQuantity, amountPaid }],
});

const line = (unitCost: string, baseQuantity = '10') => [
  {
    itemId: 'fish',
    itemName: 'بلطي',
    baseUnit: 'kg' as const,
    baseQuantity,
    unitCost,
  },
];

describe('unusual purchase', () => {
  it('flags a price ten times the usual and names both prices', () => {
    expect(unusualPurchase(line('900'), [past('900')])).toEqual([
      'بلطي: سعر كيلو 900 ج.م، والمعتاد حوالي 90 ج.م',
    ]);
  });

  it('accepts a normal market move and an item with no history', () => {
    expect(unusualPurchase(line('120'), [past('900')])).toEqual([]);
    expect(unusualPurchase(line('900'), [])).toEqual([]);
  });

  it('flags a zero or very low price', () => {
    expect(unusualPurchase(line('0'), [past('900')])).toHaveLength(1);
    expect(unusualPurchase(line('9'), [past('900')])).toHaveLength(1);
  });

  it('shows a price below one piaster instead of zero', () => {
    expect(unusualPurchase(line('0.03'), [past('3', '1000')])).toEqual([
      'بلطي: سعر كيلو 0.03 ج.م، والمعتاد حوالي 0.003 ج.م',
    ]);
  });

  it('compares the quantity only after three earlier purchases', () => {
    const history = [past('900'), past('900'), past('900')];
    expect(unusualPurchase(line('90', '100'), history.slice(1))).toEqual([]);
    expect(unusualPurchase(line('90', '100'), history)).toEqual([
      'بلطي: الكمية 100 كيلو، والمعتاد حوالي 10 كيلو',
    ]);
  });

  it('uses the five newest purchases, so one old mistake does not move it', () => {
    const history = [
      past('900'),
      past('9000'),
      past('900'),
      past('900'),
      past('900'),
      past('1'),
      past('1'),
    ];
    expect(unusualPurchase(line('90'), history)).toEqual([]);
  });
});

describe('other checks', () => {
  it('flags waste above the balance and skips an unknown balance', () => {
    const waste = { name: 'بلطي', baseUnit: 'kg' as const, baseQuantity: '50' };
    expect(unusualWaste([{ ...waste, onHandQty: '10' }])).toHaveLength(1);
    expect(unusualWaste([{ ...waste, onHandQty: '50' }])).toEqual([]);
    expect(unusualWaste([{ ...waste, onHandQty: undefined }])).toEqual([]);
  });

  it('flags an expense far from the recent ones in its category', () => {
    expect(unusualExpense('غاز', '5000', ['500', '480'])).toHaveLength(1);
    expect(unusualExpense('غاز', '700', ['500', '480'])).toEqual([]);
    expect(unusualExpense('غاز', '5000', [])).toEqual([]);
  });

  it('flags a count only when both the share and the money are large', () => {
    const items = [
      { id: 'fish', name: 'بلطي', baseUnit: 'kg' as const, onHandQty: '10' },
    ];
    const count = (deltaQty: string, deltaValue: string) =>
      unusualCount([{ itemId: 'fish', deltaQty, deltaValue }], items);
    expect(count('90', '9000.00')).toEqual([
      'بلطي: المعدود 100 كيلو، والرصيد 10 كيلو',
    ]);
    expect(count('-10', '-100.00')).toEqual([]);
    expect(count('-2', '-2000.00')).toEqual([]);
  });
});
