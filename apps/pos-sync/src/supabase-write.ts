import {
  assertExactOrigin,
  assertOwnerToken,
  assertPublishableKey,
} from './credentials.ts';
import { assertLocalSupabaseUrl } from './local-guard.ts';
import { isRecord, isSafeDocumentId } from './decode.ts';
import { compareId } from './hash.ts';
import {
  POS_SYNC_ALREADY_RUNNING,
  PosSyncError,
  SupabaseRpcError,
  SyncDiagnostic,
} from './safe-error.ts';
import type {
  IngestCounts,
  PosOrderIngest,
  PosShiftIngest,
  SyncMode,
  SyncScope,
} from './types.ts';

type FetchLike = (input: string, init: RequestInit) => Promise<Response>;

const RPC_NAMES = new Set([
  'start_pos_sync_run',
  'ingest_pos_batch',
  'finish_pos_sync_run',
  'start_pos_sync_period',
  'heartbeat_pos_sync_run',
  'ingest_pos_sync_page',
  'pos_sync_unknown_orders',
  'pos_sync_disappeared_orders',
  'apply_pos_sync_scope',
  'finish_pos_sync_period',
  'run_accounting_work',
  'record_accounting_call_failure',
  'record_accounting_recompute_timeout',
  'recover_accounting_attempt',
  'accounting_next_work',
]);

const ACCOUNTING_CALL_TIMEOUT_MS = 20_000;
export const PERIOD_CALL_TIMEOUT_MS = 20_000;
export const PERIOD_PAGE_TIMEOUT_MS = 45_000;
// The server refuses a longer list; stay well below it.
export const UNKNOWN_ORDERS_CHUNK = 10_000;

const SERVER_RUN_NOT_RUNNING = 'pos_sync_run is not running';
// Calls that lock a period run row. All of them refuse with the same message
// once the run has ended or was taken over.
const RUN_BOUND_RPCS = new Set([
  'heartbeat_pos_sync_run',
  'ingest_pos_sync_page',
  'pos_sync_unknown_orders',
  'pos_sync_disappeared_orders',
  'apply_pos_sync_scope',
  'finish_pos_sync_period',
]);

function localFetch(input: string, init: RequestInit): Promise<Response> {
  return fetch(input, init);
}

export {
  SupabaseRpcError,
  SyncDiagnostic,
  type RpcFailureKind,
} from './safe-error.ts';

// True when the call may have reached the database and its outcome is not
// known: no reply, a server error, a statement timeout, or a reply that cannot
// be read. A refusal (4xx other than a timeout) means the call did not run.
export function isUnknownOutcome(error: unknown): boolean {
  return SupabaseRpcError.isUnknownOutcome(error);
}

export type AccountingStatus =
  | 'processed'
  | 'stale'
  | 'empty'
  | 'busy'
  | 'sync_running'
  | 'not_activated'
  | 'critical';

export type AccountingCounts = {
  processed: number;
  applied: number;
  unchanged: number;
  incomplete: number;
  none: number;
  blocked: number;
  disposition_pending: number;
  failed: number;
  remaining: number;
};

export type AccountingOrderRef = { orderId: string; workGeneration: number };

export type AccountingRun = {
  status: AccountingStatus;
  counts: AccountingCounts;
  head: AccountingOrderRef | null;
  critical: AccountingOrderRef | null;
};

export type FailureReport =
  'recorded' | 'committed' | 'duplicate' | 'no_work' | 'stale' | 'busy';

export type PosDb = {
  startRun(mode: SyncMode): Promise<number>;
  ingest(
    runId: number,
    shifts: PosShiftIngest[],
    orders: PosOrderIngest[],
    scope: SyncScope | null,
  ): Promise<IngestCounts>;
  finishRun(
    runId: number,
    status: 'ok' | 'failed',
    counts: Record<string, number>,
    error: SyncDiagnostic | null,
  ): Promise<void>;
};

export type PeriodRunStatus = 'running' | 'ok' | 'failed';

export type PeriodStart = {
  runId: number;
  status: PeriodRunStatus;
  from: string;
  scanEnd: string;
  full: boolean;
  leaseUntil: string;
  openShiftIds: string[];
};

export type PeriodPageResult = {
  counts: IngestCounts;
  leaseUntil: string;
};

export type PeriodFinish = {
  runId: number;
  status: 'ok' | 'failed';
  complete: boolean;
};

// One call each. The calls that change data are safe to send again with the
// same arguments; `startPeriod` is safe with the same client start id.
export type PeriodDb = {
  startPeriod(clientStartId: string, full: boolean): Promise<PeriodStart>;
  heartbeat(runId: number): Promise<{ leaseUntil: string }>;
  ingestPage(
    runId: number,
    shifts: PosShiftIngest[],
    orders: PosOrderIngest[],
  ): Promise<PeriodPageResult>;
  unknownOrders(runId: number, ids: readonly string[]): Promise<string[]>;
  disappearedOrders(runId: number): Promise<string[]>;
  applyScope(
    runId: number,
    confirmedMissing: readonly string[],
    missingShifts: readonly string[],
  ): Promise<IngestCounts>;
  finishPeriod(
    runId: number,
    status: 'ok' | 'failed',
    counts: Record<string, number>,
    error: SyncDiagnostic | null,
  ): Promise<PeriodFinish>;
};

export type NextWork = {
  status: 'ok' | 'empty' | 'not_activated';
  head: AccountingOrderRef | null;
};

// A worker call is bound to the order it may process; a failure report names
// that same order and generation, so it can only ever charge that order. An
// unbound call (null) is maintenance: it processes no order.
export type AccountingDb = {
  getNextWork(): Promise<NextWork>;
  runAccountingWork(
    attemptId: string,
    limit: number,
    binding: AccountingOrderRef | null,
  ): Promise<AccountingRun>;
  recordAccountingCallFailure(
    attemptId: string,
    orderId: string,
    workGeneration: number,
  ): Promise<FailureReport>;
  recordAccountingRecomputeTimeout(
    attemptId: string,
    orderId: string,
    workGeneration: number,
  ): Promise<FailureReport>;
  recoverAccountingAttempt(attemptId: string): Promise<'committed' | 'absent'>;
};

export function createSupabaseDb(
  supabaseUrl: string,
  serviceRoleKey: string,
  fetchImpl: FetchLike = localFetch,
): PosDb & AccountingDb & PeriodDb {
  assertLocalSupabaseUrl(supabaseUrl);
  if (serviceRoleKey.trim().length === 0) {
    throw new PosSyncError('supabaseKeyRequired');
  }
  return createRpcDb({
    baseUrl: supabaseUrl,
    assertBase: assertLocalSupabaseUrl,
    apikey: serviceRoleKey,
    bearer: serviceRoleKey,
    fetchImpl,
    allowedRpc: RPC_NAMES,
  });
}

// The seven calls of the period sync. The desktop program may call these and
// nothing else.
export const PERIOD_RPC_NAMES: ReadonlySet<string> = new Set([
  'start_pos_sync_period',
  'heartbeat_pos_sync_run',
  'ingest_pos_sync_page',
  'pos_sync_unknown_orders',
  'pos_sync_disappeared_orders',
  'apply_pos_sync_scope',
  'finish_pos_sync_period',
]);

// The database client of the desktop program: the publishable key as `apikey`
// and the signed-in owner's token as Authorization. Only the exact allowed
// origin is used, a service-role or secret key is refused before any request,
// and only the period calls exist.
export function createOwnerDb(input: {
  origin: string;
  publishableKey: string;
  accessToken: string;
  fetchImpl?: FetchLike;
}): PeriodDb {
  assertExactOrigin(input.origin, input.origin);
  assertPublishableKey(input.publishableKey);
  assertOwnerToken(input.accessToken);
  const allowedOrigin = input.origin;
  return createRpcDb({
    baseUrl: input.origin,
    assertBase: (url) => {
      assertExactOrigin(url, allowedOrigin);
    },
    apikey: input.publishableKey,
    bearer: input.accessToken,
    fetchImpl: input.fetchImpl ?? localFetch,
    allowedRpc: PERIOD_RPC_NAMES,
  });
}

type RpcConfig = {
  baseUrl: string;
  assertBase: (url: string) => void;
  apikey: string;
  bearer: string;
  fetchImpl: FetchLike;
  allowedRpc: ReadonlySet<string>;
};

function createRpcDb(config: RpcConfig): PosDb & AccountingDb & PeriodDb {
  const supabaseUrl = config.baseUrl;
  const fetchImpl = config.fetchImpl;

  async function rpc(
    name: string,
    body: unknown,
    timeoutMs: number | null = null,
  ): Promise<unknown> {
    if (!config.allowedRpc.has(name)) {
      throw unexpectedResponse();
    }
    const url = rpcUrl(supabaseUrl, name, config.assertBase);
    let response: Response;
    try {
      response = await fetchImpl(url, {
        method: 'POST',
        redirect: 'error',
        headers: {
          apikey: config.apikey,
          Authorization: `Bearer ${config.bearer}`,
          'Content-Type': 'application/json',
          'Content-Profile': 'app',
          Accept: 'application/json',
          'Accept-Profile': 'app',
        },
        body: JSON.stringify(body),
        ...(timeoutMs === null
          ? {}
          : { signal: AbortSignal.timeout(timeoutMs) }),
      });
    } catch {
      throw new SupabaseRpcError('network');
    }
    if (!response.ok) {
      let text: string;
      try {
        text = await response.text();
      } catch {
        text = '';
      }
      if (
        (name === 'start_pos_sync_run' || name === 'start_pos_sync_period') &&
        isAnotherPosSyncRunning(text)
      ) {
        throw new PosSyncError('syncAlreadyRunning');
      }
      if (RUN_BOUND_RPCS.has(name) && isRunNotRunning(text)) {
        throw new PosSyncError('syncLeaseLost');
      }
      throw new SupabaseRpcError('http', response.status, errorSqlstate(text));
    }
    const text = await readBody(response);
    if (text.trim().length === 0) {
      return null;
    }
    try {
      return JSON.parse(text) as unknown;
    } catch {
      throw unexpectedResponse();
    }
  }

  return {
    async startRun(mode) {
      return parseRunId(await rpc('start_pos_sync_run', { p_mode: mode }));
    },
    async ingest(runId, shifts, orders, scope) {
      return parseCounts(
        await rpc('ingest_pos_batch', {
          p_run_id: runId,
          p_shifts: shifts,
          p_orders: orders,
          p_scope: scope,
        }),
      );
    },
    async finishRun(runId, status, counts, error) {
      await rpc('finish_pos_sync_run', {
        p_run_id: runId,
        p_status: status,
        p_counts: counts,
        p_error: error === null ? null : SyncDiagnostic.render(error),
      });
    },
    async startPeriod(clientStartId, full) {
      return parsePeriodStart(
        await rpc(
          'start_pos_sync_period',
          { p_client_start_id: clientStartId, p_full: full },
          PERIOD_CALL_TIMEOUT_MS,
        ),
      );
    },
    async heartbeat(runId) {
      const reply = await rpc(
        'heartbeat_pos_sync_run',
        { p_run_id: runId },
        PERIOD_CALL_TIMEOUT_MS,
      );
      if (
        !isRecord(reply) ||
        reply.run_id !== runId ||
        reply.status !== 'running'
      ) {
        throw unexpectedResponse();
      }
      return { leaseUntil: timestampField(reply.lease_until) };
    },
    async ingestPage(runId, shifts, orders) {
      const reply = await rpc(
        'ingest_pos_sync_page',
        { p_run_id: runId, p_shifts: shifts, p_orders: orders },
        PERIOD_PAGE_TIMEOUT_MS,
      );
      return {
        counts: parseCounts(reply),
        leaseUntil: timestampField(
          isRecord(reply) ? reply.lease_until : undefined,
        ),
      };
    },
    async unknownOrders(runId, ids) {
      const unique = [...new Set(ids)];
      const found: string[] = [];
      for (
        let index = 0;
        index < unique.length;
        index += UNKNOWN_ORDERS_CHUNK
      ) {
        const chunk = unique.slice(index, index + UNKNOWN_ORDERS_CHUNK);
        const reply = parseIdList(
          await rpc(
            'pos_sync_unknown_orders',
            { p_run_id: runId, p_ids: chunk },
            PERIOD_CALL_TIMEOUT_MS,
          ),
        );
        const asked = new Set(chunk);
        if (reply.some((id) => !asked.has(id))) {
          throw unexpectedResponse();
        }
        found.push(...reply);
      }
      return found.sort(compareId);
    },
    async disappearedOrders(runId) {
      return parseIdList(
        await rpc(
          'pos_sync_disappeared_orders',
          { p_run_id: runId },
          PERIOD_CALL_TIMEOUT_MS,
        ),
      ).sort(compareId);
    },
    async applyScope(runId, confirmedMissing, missingShifts) {
      return parseCounts(
        await rpc(
          'apply_pos_sync_scope',
          {
            p_run_id: runId,
            p_confirmed_missing: confirmedMissing,
            p_missing_shifts: missingShifts,
          },
          PERIOD_PAGE_TIMEOUT_MS,
        ),
      );
    },
    async finishPeriod(runId, status, counts, error) {
      const reply = await rpc(
        'finish_pos_sync_period',
        {
          p_run_id: runId,
          p_status: status,
          p_counts: counts,
          p_error: error === null ? null : SyncDiagnostic.render(error),
        },
        PERIOD_CALL_TIMEOUT_MS,
      );
      if (
        !isRecord(reply) ||
        reply.run_id !== runId ||
        reply.status !== status ||
        typeof reply.complete !== 'boolean'
      ) {
        throw unexpectedResponse();
      }
      return { runId, status, complete: reply.complete };
    },
    async getNextWork() {
      return parseNextWork(
        await rpc('accounting_next_work', {}, ACCOUNTING_CALL_TIMEOUT_MS),
      );
    },
    async runAccountingWork(attemptId, limit, binding) {
      return parseAccountingRun(
        await rpc(
          'run_accounting_work',
          {
            p_attempt_id: attemptId,
            p_limit: limit,
            p_order_id: binding?.orderId ?? null,
            p_work_generation: binding?.workGeneration ?? null,
          },
          ACCOUNTING_CALL_TIMEOUT_MS,
        ),
      );
    },
    async recordAccountingCallFailure(attemptId, orderId, workGeneration) {
      return parseFailureReport(
        await rpc(
          'record_accounting_call_failure',
          {
            p_attempt_id: attemptId,
            p_order_id: orderId,
            p_work_generation: workGeneration,
          },
          ACCOUNTING_CALL_TIMEOUT_MS,
        ),
      );
    },
    async recoverAccountingAttempt(attemptId) {
      const row = await rpc(
        'recover_accounting_attempt',
        { p_attempt_id: attemptId },
        ACCOUNTING_CALL_TIMEOUT_MS,
      );
      if (
        !isRecord(row) ||
        (row.status !== 'committed' && row.status !== 'absent')
      ) {
        throw new SupabaseRpcError('response');
      }
      return row.status;
    },
    async recordAccountingRecomputeTimeout(attemptId, orderId, workGeneration) {
      return parseFailureReport(
        await rpc(
          'record_accounting_recompute_timeout',
          {
            p_attempt_id: attemptId,
            p_order_id: orderId,
            p_work_generation: workGeneration,
          },
          ACCOUNTING_CALL_TIMEOUT_MS,
        ),
      );
    },
  };
}

function unexpectedResponse(): SupabaseRpcError {
  return new SupabaseRpcError('response');
}

async function readBody(response: Response): Promise<string> {
  try {
    return await response.text();
  } catch {
    throw unexpectedResponse();
  }
}

function rpcUrl(
  base: string,
  name: string,
  assertBase: (url: string) => void,
): string {
  assertBase(base);
  const url = new URL(`/rest/v1/rpc/${name}`, base);
  const baseUrl = new URL(base);
  if (
    url.origin !== baseUrl.origin ||
    url.pathname !== `/rest/v1/rpc/${name}`
  ) {
    throw new PosSyncError('nonLocalSupabase');
  }
  return url.toString();
}

function isAnotherPosSyncRunning(body: string): boolean {
  let parsed: unknown;
  try {
    parsed = JSON.parse(body) as unknown;
  } catch {
    return false;
  }
  return (
    isRecord(parsed) &&
    parsed.code === '55P03' &&
    parsed.message === POS_SYNC_ALREADY_RUNNING
  );
}

function isRunNotRunning(body: string): boolean {
  let parsed: unknown;
  try {
    parsed = JSON.parse(body) as unknown;
  } catch {
    return false;
  }
  return (
    isRecord(parsed) &&
    parsed.code === '22023' &&
    parsed.message === SERVER_RUN_NOT_RUNNING
  );
}

// Only the five-character SQLSTATE is kept. The message, details and hint of a
// database error are never read.
function errorSqlstate(body: string): string | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(body) as unknown;
  } catch {
    return null;
  }
  if (
    isRecord(parsed) &&
    typeof parsed.code === 'string' &&
    /^[0-9A-Z]{5}$/.test(parsed.code)
  ) {
    return parsed.code;
  }
  return null;
}

function parseRunId(value: unknown): number {
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 1) {
    throw unexpectedResponse();
  }
  return value;
}

const TIMESTAMP_PATTERN =
  /^\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:[Zz]|[+-]\d{2}:\d{2})$/;

function timestampField(value: unknown): string {
  if (
    typeof value !== 'string' ||
    !TIMESTAMP_PATTERN.test(value) ||
    !Number.isFinite(Date.parse(value))
  ) {
    throw unexpectedResponse();
  }
  return value;
}

const PERIOD_RUN_STATUSES = new Set<string>(['running', 'ok', 'failed']);

function parsePeriodStart(value: unknown): PeriodStart {
  if (
    !isRecord(value) ||
    typeof value.status !== 'string' ||
    !PERIOD_RUN_STATUSES.has(value.status) ||
    typeof value.full !== 'boolean'
  ) {
    throw unexpectedResponse();
  }
  return {
    runId: parseRunId(value.run_id),
    status: value.status as PeriodRunStatus,
    from: timestampField(value.from),
    scanEnd: timestampField(value.scan_end),
    full: value.full,
    leaseUntil: timestampField(value.lease_until),
    openShiftIds: parseIdList(value.open_shift_ids),
  };
}

// Ids that the server sends back become document ids in POS requests, so each
// one must be a safe id. The server's sort order is not checked: it follows the
// database collation, not ours.
function parseIdList(value: unknown): string[] {
  if (!Array.isArray(value)) {
    throw unexpectedResponse();
  }
  const seen = new Set<string>();
  for (const id of value as unknown[]) {
    if (typeof id !== 'string' || !isSafeDocumentId(id) || seen.has(id)) {
      throw unexpectedResponse();
    }
    seen.add(id);
  }
  return [...seen];
}

function parseCounts(value: unknown): IngestCounts {
  if (!isRecord(value)) {
    throw unexpectedResponse();
  }
  return {
    inserted: countField(value.inserted),
    updated: countField(value.updated),
    unchanged: countField(value.unchanged),
    stale: countField(value.stale),
    missing: countField(value.missing),
    shifts_upserted: countField(value.shifts_upserted),
    shifts_skipped: countField(value.shifts_skipped),
    transactions: countField(value.transactions),
  };
}

function countField(value: unknown): number {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < 0) {
    throw unexpectedResponse();
  }
  return value;
}

const ACCOUNTING_STATUSES = new Set<string>([
  'processed',
  'stale',
  'empty',
  'busy',
  'sync_running',
  'not_activated',
  'critical',
]);

const IDLE_STATUSES = new Set<string>([
  'busy',
  'sync_running',
  'not_activated',
]);

const FAILURE_REPORTS = new Set<string>([
  'recorded',
  'committed',
  'duplicate',
  'no_work',
  'stale',
  'busy',
]);

function parseAccountingRun(value: unknown): AccountingRun {
  if (
    !isRecord(value) ||
    typeof value.status !== 'string' ||
    !ACCOUNTING_STATUSES.has(value.status)
  ) {
    throw unexpectedResponse();
  }
  const status = value.status as AccountingStatus;
  if (IDLE_STATUSES.has(status)) {
    return {
      status,
      counts: zeroAccountingCounts(),
      head: null,
      critical: null,
    };
  }
  if (status === 'stale') {
    return {
      status,
      counts: zeroAccountingCounts(),
      head: parseOrderRef(value.head),
      critical: null,
    };
  }
  const counts: AccountingCounts = {
    processed: countField(value.processed),
    applied: countField(value.applied),
    unchanged: countField(value.unchanged),
    incomplete: countField(value.incomplete),
    none: countField(value.none),
    blocked: countField(value.blocked),
    disposition_pending: countField(value.disposition_pending),
    failed: countField(value.failed),
    remaining: countField(value.remaining),
  };
  const head = parseOrderRef(value.head);
  const critical = parseOrderRef(value.critical);
  if ((status === 'critical') !== (critical !== null)) {
    throw unexpectedResponse();
  }
  return { status, counts, head, critical };
}

const NEXT_WORK_STATUSES = new Set<string>(['ok', 'empty', 'not_activated']);

function parseNextWork(value: unknown): NextWork {
  if (
    !isRecord(value) ||
    typeof value.status !== 'string' ||
    !NEXT_WORK_STATUSES.has(value.status)
  ) {
    throw unexpectedResponse();
  }
  const head = parseOrderRef(value.head);
  if ((value.status === 'ok') !== (head !== null)) {
    throw unexpectedResponse();
  }
  return { status: value.status as NextWork['status'], head };
}

function parseOrderRef(value: unknown): AccountingOrderRef | null {
  if (value === null || value === undefined) {
    return null;
  }
  if (
    !isRecord(value) ||
    typeof value.order_id !== 'string' ||
    !isSafeDocumentId(value.order_id) ||
    typeof value.work_generation !== 'number' ||
    !Number.isInteger(value.work_generation) ||
    value.work_generation < 1
  ) {
    throw unexpectedResponse();
  }
  return { orderId: value.order_id, workGeneration: value.work_generation };
}

function parseFailureReport(value: unknown): FailureReport {
  if (
    !isRecord(value) ||
    typeof value.status !== 'string' ||
    !FAILURE_REPORTS.has(value.status)
  ) {
    throw unexpectedResponse();
  }
  return value.status as FailureReport;
}

export function zeroAccountingCounts(): AccountingCounts {
  return {
    processed: 0,
    applied: 0,
    unchanged: 0,
    incomplete: 0,
    none: 0,
    blocked: 0,
    disposition_pending: 0,
    failed: 0,
    remaining: 0,
  };
}
