import { useEffect, useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import { messageFrom } from '@/items/errors';
import {
  listPurchases,
  listStockChoices,
  listUnitsAt,
  recordPurchase,
} from '@/purchases/api';
import {
  ConversionChangedError,
  genericPurchaseError,
} from '@/purchases/errors';
import { PurchaseForm } from '@/purchases/PurchaseForm';
import { PurchaseList } from '@/purchases/PurchaseList';
import type { Purchase, PurchaseDraft, StockChoice } from '@/purchases/types';
import {
  cairoDateStartIso,
  cairoNextDateStartIso,
  dateRangeError,
} from '@/purchases/time';

const shell =
  'mx-auto flex min-h-dvh w-full max-w-3xl flex-col gap-4 px-4 py-6 text-start';
const fieldClass = 'w-full rounded border border-neutral-300 px-3 py-2';
const secondaryButton =
  'w-fit rounded border border-neutral-300 px-3 py-2 disabled:opacity-60';

type Snapshot = {
  choices: StockChoice[];
  purchases: Purchase[];
  /** Last list read without a date filter. Null when this read has none. */
  history: Purchase[] | null;
};

/** A filtered read keeps the history that was read before it. */
function withHistory(current: Snapshot | null, next: Snapshot): Snapshot {
  return { ...next, history: next.history ?? current?.history ?? null };
}

export function PurchasesPage() {
  const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadId, setLoadId] = useState(0);
  const [saving, setSaving] = useState(false);
  const [needsReload, setNeedsReload] = useState(false);
  const [loads, setLoads] = useState(0);
  const [serverError, setServerError] = useState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);
  const [formEpoch, setFormEpoch] = useState(0);
  const [unitsNonce, setUnitsNonce] = useState(0);
  const [from, setFrom] = useState('');
  const [to, setTo] = useState('');
  const [filterError, setFilterError] = useState<string | null>(null);
  const seqRef = useRef(0);
  const loadsRef = useRef(0);
  const filterRef = useRef({ from: '', to: '' });
  const editingLocked = saving || needsReload;
  const busy = editingLocked || loads > 0;

  async function readSnapshot(afterSave = false): Promise<Snapshot | null> {
    const range = dateRangeError(filterRef.current.from, filterRef.current.to);
    if (range) {
      setFilterError(range);
      return null;
    }
    const fromIso = filterRef.current.from
      ? cairoDateStartIso(filterRef.current.from)
      : null;
    const toExclusive = filterRef.current.to
      ? cairoNextDateStartIso(filterRef.current.to)
      : null;
    if (
      (filterRef.current.from && !fromIso) ||
      (filterRef.current.to && !toExclusive)
    ) {
      setFilterError('التاريخ مش مظبوط');
      return null;
    }
    setFilterError(null);
    const seq = ++seqRef.current;
    loadsRef.current += 1;
    setLoads(loadsRef.current);
    try {
      const filtered = fromIso !== null || toExclusive !== null;
      const [choices, unfiltered, purchases] = await Promise.all([
        listStockChoices(),
        // Only the warning reads it, so a failed read keeps the older history.
        filtered && afterSave ? listPurchases().catch(() => null) : null,
        listPurchases({
          from: fromIso ?? undefined,
          toExclusive: toExclusive ?? undefined,
        }),
      ]);
      const history = filtered ? unfiltered : purchases;
      return seq === seqRef.current ? { choices, purchases, history } : null;
    } catch (error) {
      if (seq !== seqRef.current) return null;
      throw error;
    } finally {
      loadsRef.current -= 1;
      setLoads(loadsRef.current);
    }
  }

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const next = await readSnapshot();
        if (cancelled || !next) return;
        setSnapshot((current) => withHistory(current, next));
        setLoadError(null);
        setNeedsReload(false);
      } catch (error) {
        if (cancelled) return;
        setLoadError(messageFrom(error));
      } finally {
        if (!cancelled) setLoading(false);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [loadId]);

  async function reloadChoices() {
    const seq = ++seqRef.current;
    loadsRef.current += 1;
    setLoads(loadsRef.current);
    try {
      const choices = await listStockChoices();
      if (seq !== seqRef.current) return;
      setSnapshot((current) => (current ? { ...current, choices } : current));
    } catch (error) {
      if (seq !== seqRef.current) return;
      setLoadError(messageFrom(error));
    } finally {
      loadsRef.current -= 1;
      setLoads(loadsRef.current);
    }
  }

  function retry() {
    if (saving || loadsRef.current > 0) return;
    setLoading(true);
    setLoadError(null);
    setLoadId((value) => value + 1);
  }

  function changeFilter(next: { from: string; to: string }) {
    if (editingLocked) return;
    filterRef.current = next;
    setFrom(next.from);
    setTo(next.to);
    const range = dateRangeError(next.from, next.to);
    setFilterError(range);
    if (range) {
      // Drop a read that started for the previous range.
      seqRef.current += 1;
      return;
    }
    setLoadId((value) => value + 1);
  }

  async function handleSubmit(draft: PurchaseDraft) {
    if (busy || loadsRef.current > 0) return;
    setSaving(true);
    setServerError(null);
    setSuccess(null);
    let saved = false;
    try {
      await recordPurchase(draft);
      saved = true;
      setNeedsReload(true);
      setFormEpoch((value) => value + 1);
      setSuccess('اتسجلت المشتريات');
      const next = await readSnapshot(true);
      if (next) {
        setSnapshot((current) => withHistory(current, next));
        setLoadError(null);
        setNeedsReload(false);
      }
    } catch (error) {
      if (!saved) {
        setServerError(messageFrom(error));
        if (error instanceof ConversionChangedError) {
          // Same items and timestamp. The nonce is what makes the dated
          // lookup run again; remounting the form would drop the draft.
          setUnitsNonce((value) => value + 1);
          await reloadChoices();
        }
      } else {
        setNeedsReload(true);
        setLoadError(messageFrom(error));
      }
    } finally {
      setSaving(false);
    }
  }

  const choices = snapshot?.choices ?? [];

  return (
    <main className={shell}>
      <p>
        <Link className="underline" to="/">
          الرئيسية
        </Link>
      </p>
      <h1 className="text-2xl font-semibold">المشتريات</h1>
      {success ? <p role="status">{success}</p> : null}
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <label className="flex flex-col gap-1">
          من
          <input
            className={fieldClass}
            type="date"
            disabled={editingLocked}
            value={from}
            onChange={(event) =>
              changeFilter({
                from: event.target.value,
                to: filterRef.current.to,
              })
            }
          />
        </label>
        <label className="flex flex-col gap-1">
          إلى
          <input
            className={fieldClass}
            type="date"
            disabled={editingLocked}
            value={to}
            onChange={(event) =>
              changeFilter({
                from: filterRef.current.from,
                to: event.target.value,
              })
            }
          />
        </label>
      </div>
      {filterError ? <p role="alert">{filterError}</p> : null}
      {loading && snapshot === null ? <p>جاري تحميل المشتريات…</p> : null}
      {snapshot === null && !loading ? (
        <div className="flex flex-col gap-3">
          <p role="alert">{loadError ?? genericPurchaseError}</p>
          <button
            className={secondaryButton}
            type="button"
            disabled={saving || loads > 0}
            onClick={retry}
          >
            إعادة المحاولة
          </button>
        </div>
      ) : null}
      {snapshot !== null && loadError ? (
        <div className="flex flex-col gap-2">
          <p role="alert">{loadError}</p>
          <button
            className={secondaryButton}
            type="button"
            disabled={saving || loads > 0}
            onClick={retry}
          >
            إعادة المحاولة
          </button>
        </div>
      ) : null}
      {snapshot !== null ? (
        <>
          {choices.length === 0 ? (
            <p>لسه مفيش أصناف — ضيف صنف الأول</p>
          ) : (
            <PurchaseForm
              key={formEpoch}
              items={choices}
              locked={busy}
              submitting={saving}
              serverError={serverError}
              onClearServerError={() => setServerError(null)}
              onSubmit={(next) => void handleSubmit(next)}
              resolveUnits={listUnitsAt}
              reloadKey={unitsNonce}
              history={snapshot.history ?? []}
            />
          )}
          <PurchaseList purchases={snapshot.purchases} />
        </>
      ) : null}
    </main>
  );
}
