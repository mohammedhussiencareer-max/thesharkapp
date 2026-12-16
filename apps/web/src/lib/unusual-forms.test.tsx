import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { CountForm } from '@/counts/CountForm';
import { ExpenseForm } from '@/expenses/ExpenseForm';
import { PurchaseForm } from '@/purchases/PurchaseForm';
import type { Purchase } from '@/purchases/types';
import { stockChoice } from '@/waste/test-fixtures';
import { WasteForm } from '@/waste/WasteForm';
import { freshStart } from '@/waste/format';

vi.mock('@/purchases/api', () => ({
  listUnitsAt: vi.fn(() => Promise.resolve({})),
}));

const agree = 'راجعت الأرقام وهي صح';

function type(label: string | RegExp, value: string) {
  fireEvent.change(screen.getByLabelText(label), { target: { value } });
}

function press(name: string) {
  fireEvent.click(screen.getByRole('button', { name }));
}

describe('unusual values in the forms', () => {
  it('holds a purchase until its warning is confirmed', () => {
    const item = stockChoice();
    const history: Purchase[] = [
      {
        id: 'p1',
        purchasedAt: '2026-12-01T10:00:00Z',
        supplier: null,
        invoiceNo: null,
        note: null,
        totalPaid: '900.00',
        lines: [
          {
            lineNo: 1,
            itemId: item.id,
            itemName: item.name,
            baseUnit: item.baseUnit,
            quantity: '10',
            unit: item.baseUnit,
            baseQuantity: '10',
            amountPaid: '900.00',
          },
        ],
      },
    ];
    const onSubmit = vi.fn();
    render(
      <PurchaseForm
        items={[item]}
        locked={false}
        submitting={false}
        serverError={null}
        onClearServerError={vi.fn()}
        onSubmit={onSubmit}
        history={history}
      />,
    );
    type('الصنف', item.id);
    type('الكمية', '10');
    type('المبلغ', '9000');
    press('مراجعة');
    expect(screen.getByRole('alert')).toHaveTextContent('والمعتاد حوالي 90');
    press('حفظ');
    expect(onSubmit).not.toHaveBeenCalled();
    fireEvent.click(screen.getByLabelText(agree));
    // Ten times the quantity at the same price gives the same warning text.
    press('رجوع');
    type('الكمية', '100');
    type('المبلغ', '90000');
    press('مراجعة');
    expect(screen.getByLabelText(agree)).not.toBeChecked();
    press('حفظ');
    expect(onSubmit).not.toHaveBeenCalled();
    fireEvent.click(screen.getByLabelText(agree));
    press('حفظ');
    expect(onSubmit).toHaveBeenCalledTimes(1);
  });

  it('asks again when a confirmed count changes to another unusual value', () => {
    const onSubmit = vi.fn();
    render(
      <CountForm
        items={[
          {
            id: 'fish',
            name: 'بلطي',
            baseUnit: 'kg',
            onHandQty: '10',
            onHandValue: '1000.00',
            avgCost: '100',
          },
        ]}
        locked={false}
        submitting={false}
        serverError={null}
        pending={null}
        waiting={null}
        requestKey={0}
        onClearServerError={vi.fn()}
        onSubmit={onSubmit}
      />,
    );
    type('الكمية المعدودة بلطي', '100');
    press('حفظ');
    fireEvent.click(screen.getByLabelText(agree));
    type('الكمية المعدودة بلطي', '1000');
    press('حفظ');
    expect(onSubmit).not.toHaveBeenCalled();
    expect(screen.getByLabelText(agree)).not.toBeChecked();
    type('الكمية المعدودة بلطي', '9');
    press('حفظ');
    expect(onSubmit).toHaveBeenCalledTimes(1);
  });

  it('holds an expense far from the recent amounts', () => {
    const onSubmit = vi.fn();
    render(
      <ExpenseForm
        categories={[{ id: 'gas', name: 'غاز', kind: 'daily', active: true }]}
        month="2026-12"
        disabled={false}
        serverError={null}
        recentAmounts={{ gas: ['500'] }}
        onMonthChange={vi.fn()}
        onSubmit={onSubmit}
      />,
    );
    type('التصنيف', 'gas');
    type('التاريخ', '2026-12-10');
    type(/^المبلغ/, '5000');
    press('حفظ المصروف');
    expect(onSubmit).not.toHaveBeenCalled();
    fireEvent.click(screen.getByLabelText(agree));
    press('حفظ المصروف');
    expect(onSubmit).toHaveBeenCalledTimes(1);
  });

  it('holds new waste above the balance but not a correction', async () => {
    const item = { ...stockChoice(), onHandQty: '10' };
    for (const predecessorId of [null, 'previous']) {
      const send = vi.fn();
      const start = freshStart();
      const line = start.values.lines[0];
      if (!line) throw new Error('a fresh form has one line');
      const view = render(
        <WasteForm
          choices={[item]}
          action={{
            saving: false,
            held: null,
            notice: null,
            clearNotice: vi.fn(),
            send,
            retry: vi.fn(),
          }}
          start={{
            ...start,
            values: {
              ...start.values,
              reason: 'spoilage',
              lines: [
                {
                  ...line,
                  itemId: item.id,
                  unit: item.baseUnit,
                  quantity: '50',
                },
              ],
            },
          }}
          predecessorId={predecessorId}
          label="هالك"
          submitLabel="سجّل"
        />,
      );
      await vi.waitFor(() =>
        expect(screen.getByRole('button', { name: 'سجّل' })).toBeEnabled(),
      );
      press('سجّل');
      expect(send).toHaveBeenCalledTimes(predecessorId === null ? 0 : 1);
      view.unmount();
    }
  });
});
