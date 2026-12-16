import { useEffect, useState } from 'react';
import { formatCairo } from '@/lib/cairo';
import { primaryButton } from '@/lib/page-style';
import { loadLastSyncAt } from '@/sync/api';
import {
  desktopOnlyNotice,
  errorTexts,
  lastSyncPrefix,
  progressText,
  resultText,
  updateButtonLabel,
  updateRunningLabel,
} from '@/sync/labels';
import { useSyncUpdate } from '@/sync/store';

/**
 * The "update sales" part of the sales page and the counts page: the button,
 * what the update is doing, how the last one ended, and when the last good one
 * finished. Outside the desktop program there is no button, only a sentence.
 */
export function SyncUpdate({ refreshKey = 0 }: { refreshKey?: number }) {
  const { state, desktop, start } = useSyncUpdate();
  const [lastSyncAt, setLastSyncAt] = useState<string | null>(null);
  const busy = state.phase === 'starting' || state.phase === 'running';

  useEffect(() => {
    if (busy) return;
    let cancelled = false;
    void (async () => {
      try {
        const loaded = await loadLastSyncAt();
        if (!cancelled) setLastSyncAt(loaded);
      } catch {
        // The time is only a hint; a failed read leaves the old one.
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [busy, state.dataVersion, refreshKey]);

  return (
    <section aria-label="تحديث المبيعات" className="flex flex-col gap-2">
      {lastSyncAt ? (
        <p>
          {lastSyncPrefix} {formatCairo(lastSyncAt)}
        </p>
      ) : null}
      {desktop ? (
        <>
          <button
            className={primaryButton}
            type="button"
            disabled={busy}
            onClick={() => void start('period')}
          >
            {busy ? updateRunningLabel : updateButtonLabel}
          </button>
          {busy ? <p role="status">{progressText(state.progress)}</p> : null}
          {state.phase === 'finished' && state.result ? (
            <p role="status">{resultText(state.result)}</p>
          ) : null}
          {state.phase === 'failed' && state.error ? (
            <p role="alert">{errorTexts[state.error]}</p>
          ) : null}
        </>
      ) : (
        <p>{desktopOnlyNotice}</p>
      )}
    </section>
  );
}
