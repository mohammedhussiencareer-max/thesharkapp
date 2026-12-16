// The lines that the desktop shell forwards from the "update sales" program.
// Same shapes as `apps/desktop/src-tauri/src/sync.rs`. Anything else is dropped.

export type SyncMode = 'period' | 'period-full';

export const syncSteps = [
  'starting',
  'reading',
  'sending',
  'checking_missing',
  'applying_scope',
  'finishing',
  'done',
] as const;
export type SyncStep = (typeof syncSteps)[number];

export const syncErrorCodes = [
  'sync_running',
  'run_lost',
  'gcloud_missing',
  'gcloud_login',
  'pos_refused',
  'session_invalid',
  'network',
  'other',
] as const;
export type SyncErrorCode = (typeof syncErrorCodes)[number];

export type SyncProgress = {
  type: 'progress';
  step: SyncStep;
  pagesDone: number;
  pagesTotal: number;
  shiftsSent: number;
  ordersSent: number;
  round: number;
};

export type SyncResult = {
  type: 'result';
  mode: SyncMode;
  complete: boolean;
  pages: number;
  shiftsSent: number;
  confirmedMissing: number;
  missingShifts: number;
};

export type SyncFailure = { type: 'error'; code: SyncErrorCode };

export type SyncEvent = SyncProgress | SyncResult | SyncFailure;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function count(value: unknown): number | null {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0
    ? value
    : null;
}

function hasOnly(value: Record<string, unknown>, keys: string[]): boolean {
  const own = Object.keys(value);
  return own.length === keys.length && keys.every((key) => key in value);
}

const countKeys = [
  'read',
  'inserted',
  'updated',
  'unchanged',
  'stale',
  'missing',
  'shiftsUpserted',
  'shiftsSkipped',
  'transactions',
];

/** One value from the shell into one known event, or null. */
export function parseSyncEvent(value: unknown): SyncEvent | null {
  if (!isRecord(value)) return null;
  if (value.type === 'error') {
    if (!hasOnly(value, ['type', 'code'])) return null;
    return (syncErrorCodes as readonly unknown[]).includes(value.code)
      ? { type: 'error', code: value.code as SyncErrorCode }
      : null;
  }
  if (value.type === 'progress') {
    if (
      !hasOnly(value, [
        'type',
        'step',
        'pagesDone',
        'pagesTotal',
        'shiftsSent',
        'ordersSent',
        'round',
      ])
    ) {
      return null;
    }
    const numbers = [
      count(value.pagesDone),
      count(value.pagesTotal),
      count(value.shiftsSent),
      count(value.ordersSent),
      count(value.round),
    ];
    if (
      !(syncSteps as readonly unknown[]).includes(value.step) ||
      numbers.some((n) => n === null)
    ) {
      return null;
    }
    const [pagesDone, pagesTotal, shiftsSent, ordersSent, round] =
      numbers as number[];
    return {
      type: 'progress',
      step: value.step as SyncStep,
      pagesDone: pagesDone as number,
      pagesTotal: pagesTotal as number,
      shiftsSent: shiftsSent as number,
      ordersSent: ordersSent as number,
      round: round as number,
    };
  }
  if (value.type === 'result') {
    if (
      !hasOnly(value, [
        'type',
        'mode',
        'complete',
        'pages',
        'shiftsSent',
        'confirmedMissing',
        'missingShifts',
        'counts',
      ])
    ) {
      return null;
    }
    const counts = value.counts;
    if (
      !isRecord(counts) ||
      !hasOnly(counts, countKeys) ||
      countKeys.some((key) => count(counts[key]) === null)
    ) {
      return null;
    }
    const pages = count(value.pages);
    const shiftsSent = count(value.shiftsSent);
    const confirmedMissing = count(value.confirmedMissing);
    const missingShifts = count(value.missingShifts);
    if (
      (value.mode !== 'period' && value.mode !== 'period-full') ||
      typeof value.complete !== 'boolean' ||
      pages === null ||
      shiftsSent === null ||
      confirmedMissing === null ||
      missingShifts === null
    ) {
      return null;
    }
    return {
      type: 'result',
      mode: value.mode,
      complete: value.complete,
      pages,
      shiftsSent,
      confirmedMissing,
      missingShifts,
    };
  }
  return null;
}

/** The answer of `sync_status`. */
export type SyncStatus = { running: boolean; last: SyncEvent | null };

export function parseSyncStatus(value: unknown): SyncStatus | null {
  if (!isRecord(value) || typeof value.running !== 'boolean') return null;
  if (value.last === null || value.last === undefined) {
    return { running: value.running, last: null };
  }
  const last = parseSyncEvent(value.last);
  return last === null ? null : { running: value.running, last };
}
