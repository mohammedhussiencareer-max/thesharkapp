import { useState, useSyncExternalStore } from 'react';
import { Link } from 'react-router-dom';
import { mapCountError } from '@/counts/errors';
import { mapExpenseError } from '@/expenses/errors';
import { genericCatalogError } from '@/items/errors';
import { releaseRequest } from '@/items/request-id';
import {
  discardPendingSave,
  guardSave,
  isSaveInFlight,
  readSaveGuard,
  SaveGuardError,
  subscribeSaveGuard,
  wasStartedThisLoad,
  type GuardedOperation,
  type PendingSave,
} from '@/lib/save-guard';
import { supabase } from '@/lib/supabase';
import { mapDecisionError } from '@/order-decisions/errors';
import { mapPurchaseError } from '@/purchases/errors';
import { mapSortError } from '@/sorting/errors';
import { mapWasteError } from '@/waste/errors';

type ServerError = { code?: string; message?: string };

const operations: Record<
  GuardedOperation,
  { label: string; path: string; explain: (error: ServerError) => string }
> = {
  record_purchase: {
    label: 'مشتريات',
    path: '/purchases',
    explain: mapPurchaseError,
  },
  record_opening_stock: {
    label: 'رصيد افتتاحي',
    path: '/opening',
    explain: mapPurchaseError,
  },
  record_sort: { label: 'فرز', path: '/sorting', explain: mapSortError },
  record_count: { label: 'جرد', path: '/counts', explain: mapCountError },
  record_waste: { label: 'هالك', path: '/waste', explain: mapWasteError },
  set_order_disposition: {
    label: 'قرار طلب',
    path: '/order-decisions',
    explain: mapDecisionError,
  },
  add_expense_entry: {
    label: 'مصروف',
    path: '/expenses',
    explain: mapExpenseError,
  },
  void_expense_entry: {
    label: 'إلغاء مصروف',
    path: '/expenses',
    explain: mapExpenseError,
  },
};

const startedFormat = new Intl.DateTimeFormat('ar-EG-u-nu-latn', {
  timeZone: 'Africa/Cairo',
  dateStyle: 'short',
  timeStyle: 'short',
});

function pagePath(save: PendingSave): string {
  const count = save.args.p_count;
  return save.operation === 'record_count' &&
    typeof count === 'object' &&
    count !== null &&
    (count as { frequency?: unknown }).frequency === 'weekly'
    ? '/counts/weekly'
    : operations[save.operation].path;
}

function startedLabel(iso: string): string {
  const at = new Date(iso);
  return Number.isNaN(at.getTime()) ? '' : startedFormat.format(at);
}

function statusOf(data: unknown): unknown {
  return typeof data === 'object' && data !== null
    ? (data as { status?: unknown }).status
    : undefined;
}

async function sendAgain(save: PendingSave): Promise<{
  data: unknown;
  error: ServerError | null;
}> {
  return guardSave(save.operation, save.requestId, save.args, async () => {
    if (!supabase) throw new Error(genericCatalogError);
    const { data, error } = await supabase
      .schema('app')
      .rpc(save.operation, save.args as never);
    return { data: data as unknown, error };
  });
}

const box =
  'mx-auto flex w-full max-w-3xl flex-col gap-2 rounded border border-amber-500 bg-amber-50 px-4 py-3 text-start';
const button =
  'w-fit rounded border border-neutral-400 bg-white px-3 py-2 disabled:opacity-60';

/**
 * Shown on every owner page while a financial save has no proved answer.
 * `onSettled` remounts the page when the save came from this page load, so a
 * form that still holds the same entry cannot post it again as a new one.
 */
export function PendingSaveBanner({ onSettled }: { onSettled: () => void }) {
  const state = useSyncExternalStore(subscribeSaveGuard, readSaveGuard);
  const inFlight = useSyncExternalStore(subscribeSaveGuard, isSaveInFlight);
  const [retrying, setRetrying] = useState(false);
  const [failedId, setFailedId] = useState<string | null>(null);
  const [failure, setFailure] = useState<string | null>(null);
  const [asking, setAsking] = useState(false);
  const [result, setResult] = useState<string | null>(null);
  const recordKey =
    state.kind === 'pending'
      ? `${state.save.requestId} ${state.save.startedAt}`
      : state.kind;
  const [shownKey, setShownKey] = useState(recordKey);
  if (shownKey !== recordKey) {
    // Another save, or the page settled this one: the old answer is not about it.
    setShownKey(recordKey);
    setFailedId(null);
    setFailure(null);
    setAsking(false);
    if (recordKey !== 'empty') setResult(null);
  }

  function settled(requestId: string, text: string) {
    releaseRequest(requestId);
    setFailedId(null);
    setFailure(null);
    setAsking(false);
    setResult(text);
    if (wasStartedThisLoad(requestId)) onSettled();
  }

  async function retry(save: PendingSave) {
    const { label, explain } = operations[save.operation];
    const fromThisPage = wasStartedThisLoad(save.requestId);
    setRetrying(true);
    setResult(null);
    setFailure(null);
    setAsking(false);
    try {
      const { data, error } = await sendAgain(save);
      if (error === null && readSaveGuard().kind !== 'empty') {
        setFailure(
          'الحفظ وصل للسيرفر، بس الجهاز رفض يمسح النسخة المعلّقة. اقفل البرنامج وافتحه.',
        );
        return;
      }
      if (
        error === null &&
        save.operation === 'set_order_disposition' &&
        statusOf(data) === 'not_activated'
      ) {
        settled(save.requestId, `${label}: ما اتسجلش. المخزون لسه ما اتفعّلش.`);
        return;
      }
      if (error === null) {
        const waiting =
          save.operation === 'record_count' &&
          statusOf(data) === 'waiting_for_sync';
        releaseRequest(save.requestId);
        setFailedId(null);
        setResult(
          waiting
            ? 'الجرد اتحفظ ومستني مزامنة. كمّله من صفحة الجرد.'
            : `${label}: اتأكدنا إنه اتسجل مرة واحدة.`,
        );
        if (fromThisPage) onSettled();
        return;
      }
      const now = readSaveGuard();
      if (now.kind === 'pending' && now.save.requestId === save.requestId) {
        setFailedId(save.requestId);
        setFailure(`لسه مش متأكدين. ${explain(error)}`);
        return;
      }
      settled(save.requestId, `${label}: ما اتسجلش. ${explain(error)}`);
    } catch (error) {
      setFailedId(save.requestId);
      setFailure(
        error instanceof SaveGuardError
          ? error.message
          : 'لسه مش متأكدين. اتأكد من النت وجرّب تاني.',
      );
    } finally {
      setRetrying(false);
    }
  }

  function discard(requestId: string | null) {
    if (!discardPendingSave()) {
      setFailure('مقدرناش نمسح التسجيل ده. اقفل البرنامج وافتحه وجرّب تاني.');
      return;
    }
    if (requestId !== null) {
      settled(requestId, 'اتشال الحفظ المعلّق. تقدر تسجّل تاني.');
    } else {
      setAsking(false);
      setResult('اتشال الحفظ المعلّق. تقدر تسجّل تاني.');
    }
  }

  const hidden = state.kind === 'empty' || (inFlight && !retrying);
  if (hidden) {
    if (result === null) return null;
    return (
      <div className={box} role="status">
        <p>{result}</p>
        <button
          className={button}
          type="button"
          onClick={() => setResult(null)}
        >
          تمام
        </button>
      </div>
    );
  }

  if (state.kind === 'unavailable') {
    return (
      <div className={box} role="alert">
        <p>
          الجهاز مش سامح للبرنامج يحتفظ بالحفظ المعلّق، فالتسجيل واقف. اقفل
          البرنامج وافتحه.
        </p>
      </div>
    );
  }

  const save = state.kind === 'pending' ? state.save : null;
  const canDiscard = save === null || failedId === save.requestId;
  return (
    <section className={box} aria-label="حفظ مش متأكد">
      {save === null ? (
        <p>
          فيه حفظ قديم بياناته اتلفت، فمش هنقدر نبعته تاني. راجع آخر حاجة
          سجّلتها قبل ما تكمّل.
        </p>
      ) : (
        <p>
          {`آخر حفظ مش متأكد إنه اتسجل: ${operations[save.operation].label} (${startedLabel(save.startedAt)}). إعادة المحاولة مش هتسجله مرتين.`}
        </p>
      )}
      {failure ? <p role="alert">{failure}</p> : null}
      <div className="flex flex-wrap gap-2">
        {save === null ? null : (
          <button
            className={button}
            type="button"
            disabled={retrying}
            onClick={() => void retry(save)}
          >
            إعادة المحاولة
          </button>
        )}
        {canDiscard && !asking ? (
          <button
            className={button}
            type="button"
            disabled={retrying}
            onClick={() => setAsking(true)}
          >
            شيل الحفظ المعلّق
          </button>
        ) : null}
      </div>
      {canDiscard && asking ? (
        <div className="flex flex-col gap-2">
          <p>
            {save === null ? (
              'راجع القوايم الأول. لو الحاجة متسجلة متسجلهاش تاني.'
            ) : (
              <>
                {'افتح '}
                <Link className="underline" to={pagePath(save)}>
                  {`صفحة ${operations[save.operation].label}`}
                </Link>
                {' واتأكد إن الحفظ ده مش موجود. لو موجود متسجلهوش تاني.'}
              </>
            )}
          </p>
          <button
            className={button}
            type="button"
            disabled={retrying}
            onClick={() => discard(save?.requestId ?? null)}
          >
            راجعت، شيله
          </button>
        </div>
      ) : null}
    </section>
  );
}
