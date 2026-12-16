import { assertOwnerToken, assertPublishableKey } from './credentials.ts';
import { isRecord } from './decode.ts';
import type { PeriodProgress, PeriodResult, PeriodStep } from './run-period.ts';
import {
  PosSyncCombinedError,
  PosSyncError,
  SupabaseRpcError,
} from './safe-error.ts';
import type { PeriodMode } from './types.ts';

// The only mistakes the screen can tell apart. Nothing else leaves the program.
export const ERROR_CODES = [
  'sync_running',
  'run_lost',
  'gcloud_missing',
  'gcloud_login',
  'pos_refused',
  'session_invalid',
  'network',
  'other',
] as const;
export type ErrorCode = (typeof ERROR_CODES)[number];

export type ProgressEvent = {
  type: 'progress';
  step: PeriodStep;
  pagesDone: number;
  pagesTotal: number;
  shiftsSent: number;
  ordersSent: number;
  round: number;
};

export type ResultEvent = {
  type: 'result';
  mode: PeriodMode;
  complete: boolean;
  pages: number;
  shiftsSent: number;
  confirmedMissing: number;
  missingShifts: number;
  counts: {
    read: number;
    inserted: number;
    updated: number;
    unchanged: number;
    stale: number;
    missing: number;
    shiftsUpserted: number;
    shiftsSkipped: number;
    transactions: number;
  };
};

export type ErrorEvent = { type: 'error'; code: ErrorCode };

export type DesktopEvent = ProgressEvent | ResultEvent | ErrorEvent;

export type DesktopInput = {
  mode: PeriodMode;
  publishableKey: string;
  accessToken: string;
};

// The first line on stdin is at most this long. Keys and tokens are far
// shorter.
export const MAX_INPUT_BYTES = 16 * 1024;

const INPUT_KEYS = ['mode', 'publishableKey', 'accessToken'] as const;

// One JSON line: the mode and the two credentials. An unknown field, a missing
// field or an unknown mode is refused. A service-role or secret key is refused
// here, before anything else happens.
export function parseDesktopInput(line: string): DesktopInput {
  if (Buffer.byteLength(line, 'utf8') > MAX_INPUT_BYTES) {
    throw new PosSyncError('desktopInputInvalid');
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(line) as unknown;
  } catch {
    throw new PosSyncError('desktopInputInvalid');
  }
  if (!isRecord(parsed) || Array.isArray(parsed)) {
    throw new PosSyncError('desktopInputInvalid');
  }
  const keys = Object.keys(parsed);
  if (
    keys.length !== INPUT_KEYS.length ||
    !INPUT_KEYS.every((key) => Object.hasOwn(parsed, key))
  ) {
    throw new PosSyncError('desktopInputInvalid');
  }
  const { mode, publishableKey, accessToken } = parsed;
  if (
    (mode !== 'period' && mode !== 'period-full') ||
    typeof publishableKey !== 'string' ||
    typeof accessToken !== 'string'
  ) {
    throw new PosSyncError('desktopInputInvalid');
  }
  assertPublishableKey(publishableKey);
  assertOwnerToken(accessToken);
  return { mode, publishableKey, accessToken };
}

function count(value: number): number {
  return Number.isSafeInteger(value) && value >= 0 ? value : 0;
}

export function progressEvent(progress: PeriodProgress): ProgressEvent {
  return {
    type: 'progress',
    step: progress.step,
    pagesDone: count(progress.pagesDone),
    pagesTotal: count(progress.pagesTotal),
    shiftsSent: count(progress.shiftsSent),
    ordersSent: count(progress.ordersSent),
    round: count(progress.round),
  };
}

// Counts and one flag, picked one by one. Nothing else of the result is sent.
export function resultEvent(result: PeriodResult): ResultEvent {
  const counts = result.counts;
  return {
    type: 'result',
    mode: result.mode,
    complete: result.complete === true,
    pages: count(result.pages),
    shiftsSent: count(result.shiftsSent),
    confirmedMissing: count(result.confirmedMissing),
    missingShifts: count(result.missingShifts),
    counts: {
      read: count(counts.read),
      inserted: count(counts.inserted),
      updated: count(counts.updated),
      unchanged: count(counts.unchanged),
      stale: count(counts.stale),
      missing: count(counts.missing),
      shiftsUpserted: count(counts.shifts_upserted),
      shiftsSkipped: count(counts.shifts_skipped),
      transactions: count(counts.transactions),
    },
  };
}

export function errorEvent(code: ErrorCode): ErrorEvent {
  return { type: 'error', code };
}

function isAuthRefusal(status: number | null): boolean {
  return status === 401 || status === 403;
}

// One code for one failure. The text, the ids and the cause of an error are
// never read here.
export function classifyDesktopError(error: unknown): ErrorCode {
  if (PosSyncCombinedError.is(error)) {
    return classifyDesktopError(PosSyncCombinedError.primaryOf(error));
  }
  if (PosSyncError.hasCode(error, 'syncAlreadyRunning')) {
    return 'sync_running';
  }
  if (PosSyncError.hasCode(error, 'syncLeaseLost')) {
    return 'run_lost';
  }
  if (PosSyncError.hasCode(error, 'gcloudMissing')) {
    return 'gcloud_missing';
  }
  if (
    PosSyncError.hasCode(error, 'googleTokenUnavailable') ||
    PosSyncError.hasCode(error, 'gcloudFailed') ||
    PosSyncError.hasCode(error, 'emptyToken')
  ) {
    return 'gcloud_login';
  }
  if (
    PosSyncError.hasHttpStatus(error, 401) ||
    PosSyncError.hasHttpStatus(error, 403)
  ) {
    return 'pos_refused';
  }
  if (
    PosSyncError.hasCode(error, 'firestoreNetwork') ||
    PosSyncError.hasCode(error, 'posRequestTimeout')
  ) {
    return 'network';
  }
  if (SupabaseRpcError.is(error)) {
    if (error.kind === 'network') {
      return 'network';
    }
    if (error.kind === 'http' && isAuthRefusal(error.status)) {
      return 'session_invalid';
    }
  }
  return 'other';
}

export function isErrorCode(value: unknown): value is ErrorCode {
  return (
    typeof value === 'string' &&
    (ERROR_CODES as readonly string[]).includes(value)
  );
}
