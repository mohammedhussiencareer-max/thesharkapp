import { unitLabels } from '@/items/labels';
import type { BaseUnit } from '@/items/types';

/*
 * Advisory only. These checks catch a misplaced digit or a wrong unit before a
 * save. Floating point is fine here: no result is stored or sent.
 */

const historySize = 5;
const priceTimes = 1.5;
const quantityTimes = 5;
const quantityHistory = 3;
const expenseTimes = 3;
const countShare = 0.5;
const countValue = 500;

type PurchaseHistory = {
  lines: readonly {
    itemId: string;
    baseQuantity: string;
    amountPaid: string;
  }[];
};

type DraftLine = {
  itemId: string;
  itemName: string;
  baseUnit: BaseUnit;
  baseQuantity: string;
  unitCost: string;
};

function median(values: readonly number[]): number | null {
  const sorted = values
    .filter((value) => Number.isFinite(value) && value > 0)
    .sort((left, right) => left - right);
  return sorted[Math.floor((sorted.length - 1) / 2)] ?? null;
}

function isFar(value: number, usual: number, times: number): boolean {
  return value > usual * times || value * times < usual;
}

function shown(value: number): string {
  return String(
    Number(Math.abs(value) < 0.01 ? value.toFixed(6) : value.toFixed(2)),
  );
}

/** `history` is newest first. A price needs one earlier purchase, a quantity three. */
export function unusualPurchase(
  lines: readonly DraftLine[],
  history: readonly PurchaseHistory[],
): string[] {
  const messages: string[] = [];
  for (const line of lines) {
    const past = history
      .flatMap((purchase) => purchase.lines)
      .filter((row) => row.itemId === line.itemId)
      .slice(0, historySize);
    const unit = unitLabels[line.baseUnit];
    const price = Number(line.unitCost);
    const usualPrice = median(
      past.map((row) => Number(row.amountPaid) / Number(row.baseQuantity)),
    );
    if (usualPrice !== null && isFar(price, usualPrice, priceTimes)) {
      messages.push(
        `${line.itemName}: سعر ${unit} ${shown(price)} ج.م، والمعتاد حوالي ${shown(usualPrice)} ج.م`,
      );
    }
    const quantity = Number(line.baseQuantity);
    const usualQuantity =
      past.length >= quantityHistory
        ? median(past.map((row) => Number(row.baseQuantity)))
        : null;
    if (
      usualQuantity !== null &&
      isFar(quantity, usualQuantity, quantityTimes)
    ) {
      messages.push(
        `${line.itemName}: الكمية ${shown(quantity)} ${unit}، والمعتاد حوالي ${shown(usualQuantity)} ${unit}`,
      );
    }
  }
  return messages;
}

/** Waste cannot normally be more than what is on hand. */
export function unusualWaste(
  lines: readonly {
    name: string;
    baseUnit: BaseUnit;
    baseQuantity: string;
    onHandQty: string | undefined;
  }[],
): string[] {
  return lines.flatMap((line) => {
    if (line.onHandQty === undefined) return [];
    const quantity = Number(line.baseQuantity);
    const onHand = Number(line.onHandQty);
    const unit = unitLabels[line.baseUnit];
    return quantity > onHand
      ? [
          `${line.name}: الهالك ${shown(quantity)} ${unit}، والرصيد ${shown(onHand)} ${unit}`,
        ]
      : [];
  });
}

export function unusualExpense(
  name: string,
  amount: string,
  recent: readonly string[],
): string[] {
  const value = Number(amount);
  const usual = median(recent.slice(0, historySize).map(Number));
  return usual !== null && isFar(value, usual, expenseTimes)
    ? [
        `${name}: المبلغ ${shown(value)} ج.م، والمعتاد حوالي ${shown(usual)} ج.م`,
      ]
    : [];
}

/** A count that moves more than half the stock and a real amount of money. */
export function unusualCount(
  lines: readonly { itemId: string; deltaQty: string; deltaValue: string }[],
  items: readonly {
    id: string;
    name: string;
    baseUnit: BaseUnit;
    onHandQty: string;
  }[],
): string[] {
  return lines.flatMap((line) => {
    const item = items.find((row) => row.id === line.itemId);
    if (!item) return [];
    const delta = Number(line.deltaQty);
    const onHand = Number(item.onHandQty);
    if (
      Math.abs(delta) <= Math.abs(onHand) * countShare ||
      Math.abs(Number(line.deltaValue)) < countValue
    ) {
      return [];
    }
    const unit = unitLabels[item.baseUnit];
    return [
      `${item.name}: المعدود ${shown(onHand + delta)} ${unit}، والرصيد ${shown(onHand)} ${unit}`,
    ];
  });
}
