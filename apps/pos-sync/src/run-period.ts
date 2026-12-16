import { randomUUID } from 'node:crypto';
import type { DrainOptions } from './accounting-drain.ts';
import { compareId } from './hash.ts';
import {
  planPeriodPages,
  type PageLimits,
  type PeriodPage,
} from './period-pages.ts';
import type { PosFirestore } from './pos-firestore.ts';
import { readPeriod, resolveDisappeared } from './read-period.ts';
import {
  classifySyncError,
  PosSyncCombinedError,
  PosSyncError,
  SupabaseRpcError,
  SyncDiagnostic,
} from './safe-error.ts';
import { drainAfterSync, type SyncCounts, type SyncLogger } from './sync.ts';
import {
  isUnknownOutcome,
  type AccountingDb,
  type PeriodDb,
} from './supabase-write.ts';
import type { IngestCounts, PeriodMode } from './types.ts';

export const HEARTBEAT_INTERVAL_MS = 15_000;
// The heartbeat stops when no request has finished for this long.
export const HEARTBEAT_STALL_MS = 120_000;
export const POS_REQUEST_TIMEOUT_MS = 60_000;
// Waits before the first, second and third repeat of a call whose outcome is
// not known.
export const RETRY_WAITS_MS: readonly number[] = [250, 1000, 3000];
export const MAX_DISAPPEARED_ROUNDS = 5;

export type PeriodStep =
  | 'starting'
  | 'reading'
  | 'sending'
  | 'checking_missing'
  | 'applying_scope'
  | 'finishing'
  | 'done';

// Numbers and a step name only: nothing that names an order, a shift, a person
// or a token may be added here.
export type PeriodProgress = {
  step: PeriodStep;
  pagesDone: number;
  pagesTotal: number;
  shiftsSent: number;
  ordersSent: number;
  round: number;
};

export type PeriodResult = {
  runId: number;
  mode: PeriodMode;
  complete: boolean;
  from: string;
  counts: SyncCounts;
  pages: number;
  shiftsSent: number;
  confirmedMissing: number;
  missingShifts: number;
};

export type PeriodSyncInput = {
  full: boolean;
  firestore: PosFirestore;
  db: PeriodDb;
  accountingDb?: AccountingDb;
  accountingOptions?: Partial<DrainOptions>;
  logger?: SyncLogger;
  onProgress?: (progress: PeriodProgress) => void;
  newId?: () => string;
  sleep?: (ms: number) => Promise<void>;
  now?: () => number;
  heartbeatIntervalMs?: number;
  heartbeatStallMs?: number;
  posTimeoutMs?: number;
  retryWaitsMs?: readonly number[];
  pageLimits?: PageLimits;
};

function defaultSleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function emptyCounts(): SyncCounts {
  return {
    read: 0,
    inserted: 0,
    updated: 0,
    unchanged: 0,
    stale: 0,
    missing: 0,
    shifts_upserted: 0,
    shifts_skipped: 0,
    transactions: 0,
  };
}

function addCounts(total: SyncCounts, chunk: IngestCounts): void {
  total.inserted += chunk.inserted;
  total.updated += chunk.updated;
  total.unchanged += chunk.unchanged;
  total.stale += chunk.stale;
  total.missing += chunk.missing;
  total.shifts_upserted += chunk.shifts_upserted;
  total.shifts_skipped += chunk.shifts_skipped;
  total.transactions += chunk.transactions;
}

// Shared by the main flow and the heartbeat. The first failure ends the run:
// every later call refuses at once, and a call that is waiting is dropped.
class RunState {
  readonly #now: () => number;
  readonly #aborted: Promise<never>;
  #reject: (error: unknown) => void = () => undefined;
  #failed = false;
  #failure: unknown;
  lastFinishedAt: number;

  constructor(now: () => number) {
    this.#now = now;
    this.lastFinishedAt = now();
    this.#aborted = new Promise<never>((_, reject) => {
      this.#reject = reject;
    });
    this.#aborted.catch(() => undefined);
  }

  get failed(): boolean {
    return this.#failed;
  }

  get failure(): unknown {
    return this.#failure;
  }

  fail(error: unknown): void {
    if (this.#failed) {
      return;
    }
    this.#failed = true;
    this.#failure = error;
    this.#reject(error);
  }

  assertOpen(): void {
    if (this.#failed) {
      throw this.#failure;
    }
  }

  // One request of the main flow. Its end, good or bad, counts as progress.
  async guard<T>(call: () => Promise<T>): Promise<T> {
    this.assertOpen();
    try {
      return await Promise.race([call(), this.#aborted]);
    } finally {
      this.lastFinishedAt = this.#now();
    }
  }
}

// Repeats a call whose outcome is not known, at most once for each wait. A
// refusal is thrown at once.
async function repeatUnknown<T>(
  call: () => Promise<T>,
  waits: readonly number[],
  sleep: (ms: number) => Promise<void>,
  isClosed: () => boolean,
): Promise<T> {
  for (let attempt = 0; ; attempt += 1) {
    try {
      return await call();
    } catch (error) {
      const wait = waits[attempt];
      if (wait === undefined || !isUnknownOutcome(error) || isClosed()) {
        throw error;
      }
      await sleep(wait);
      if (isClosed()) {
        throw error;
      }
    }
  }
}

async function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      reject(new PosSyncError('posRequestTimeout'));
    }, ms);
    // A run that has ended must not keep the process open.
    timer.unref();
  });
  try {
    return await Promise.race([promise, expired]);
  } finally {
    clearTimeout(timer);
  }
}
function guardFirestore(
  pos: PosFirestore,
  state: RunState,
  timeoutMs: number,
): PosFirestore {
  const run = <T>(call: () => Promise<T>): Promise<T> =>
    state.guard(() => withTimeout(call(), timeoutMs));
  return {
    list: (collection, query) => run(() => pos.list(collection, query)),
    listShiftTransactions: (shiftId, query) =>
      run(() => pos.listShiftTransactions(shiftId, query)),
    getShift: (id) => run(() => pos.getShift(id)),
    getOrder: (id) => run(() => pos.getOrder(id)),
    queryOrders: (body) => run(() => pos.queryOrders(body)),
  };
}

type Heartbeat = { stop(): Promise<void> };

function startHeartbeat(
  db: PeriodDb,
  runId: number,
  state: RunState,
  options: {
    intervalMs: number;
    stallMs: number;
    now: () => number;
    sleep: (ms: number) => Promise<void>;
    waits: readonly number[];
  },
): Heartbeat {
  let stopped = false;
  let inFlight: Promise<void> | null = null;

  async function beat(): Promise<void> {
    try {
      await repeatUnknown(
        () => db.heartbeat(runId),
        options.waits,
        options.sleep,
        () => stopped || state.failed,
      );
    } catch (error) {
      // An unknown outcome is not a refusal: the next beat tries again.
      if (!isUnknownOutcome(error)) {
        state.fail(error);
      }
    }
  }

  const timer = setInterval(() => {
    if (stopped || inFlight !== null) {
      return;
    }
    if (options.now() - state.lastFinishedAt >= options.stallMs) {
      stopped = true;
      clearInterval(timer);
      return;
    }
    const current = beat().finally(() => {
      inFlight = null;
    });
    inFlight = current;
  }, options.intervalMs);

  return {
    async stop() {
      stopped = true;
      clearInterval(timer);
      await inFlight;
    },
  };
}

export async function runPeriodSync(
  input: PeriodSyncInput,
): Promise<PeriodResult> {
  const now = input.now ?? Date.now;
  const sleep = input.sleep ?? defaultSleep;
  const waits = input.retryWaitsMs ?? RETRY_WAITS_MS;
  const db = input.db;
  const mode: PeriodMode = input.full ? 'period-full' : 'period';
  const state = new RunState(now);
  const progress = {
    step: 'starting' as PeriodStep,
    pagesDone: 0,
    pagesTotal: 0,
    shiftsSent: 0,
    ordersSent: 0,
    round: 0,
  };

  function report(step: PeriodStep): void {
    progress.step = step;
    try {
      input.onProgress?.({ ...progress });
    } catch {
      // A broken listener must not end the run.
    }
  }
  function log(line: string): void {
    try {
      input.logger?.(line);
    } catch {
      // Same for a broken logger.
    }
  }
  function call<T>(request: () => Promise<T>): Promise<T> {
    return repeatUnknown(
      () => state.guard(request),
      waits,
      sleep,
      () => state.failed,
    );
  }

  report('starting');
  // One id for every send of the start, so that a lost reply finds its run.
  const clientStartId = (input.newId ?? randomUUID)();
  const start = await repeatUnknown(
    () => db.startPeriod(clientStartId, input.full),
    waits,
    sleep,
    () => false,
  );
  if (start.full !== input.full) {
    throw new SupabaseRpcError('response');
  }
  if (start.status !== 'running') {
    throw new PosSyncError('syncLeaseLost');
  }
  const runId = start.runId;
  state.lastFinishedAt = now();

  const heartbeat = startHeartbeat(db, runId, state, {
    intervalMs: input.heartbeatIntervalMs ?? HEARTBEAT_INTERVAL_MS,
    stallMs: input.heartbeatStallMs ?? HEARTBEAT_STALL_MS,
    now,
    sleep,
    waits,
  });

  const counts = emptyCounts();
  const pos = guardFirestore(
    input.firestore,
    state,
    input.posTimeoutMs ?? POS_REQUEST_TIMEOUT_MS,
  );
  const unknownOrders = (ids: readonly string[]): Promise<string[]> =>
    call(() => db.unknownOrders(runId, ids));
  const readOrderIds = new Set<string>();
  const completedShiftIds = new Set<string>();
  const missingShiftIds = new Set<string>();

  async function send(pages: readonly PeriodPage[]): Promise<void> {
    progress.pagesTotal += pages.length;
    report('sending');
    for (const page of pages) {
      const reply = await call(() =>
        db.ingestPage(runId, page.shifts, page.orders),
      );
      addCounts(counts, reply.counts);
      progress.pagesDone += 1;
      progress.shiftsSent += page.shifts.length;
      progress.ordersSent += page.orders.length;
      report('sending');
    }
  }

  async function body(): Promise<{ confirmed: number; missingShifts: number }> {
    report('reading');
    const snapshot = await readPeriod(pos, {
      from: start.from,
      scanEnd: start.scanEnd,
      openShiftIds: start.openShiftIds,
      unknownOrders,
    });
    for (const shift of snapshot.shifts) {
      completedShiftIds.add(shift.id);
    }
    for (const id of snapshot.missingShiftIds) {
      missingShiftIds.add(id);
    }
    for (const order of snapshot.orders) {
      readOrderIds.add(order.id);
    }
    counts.read = readOrderIds.size;
    log(
      `pos period read shifts=${snapshot.shifts.length} orders=${snapshot.orders.length} transactions=${snapshot.shifts.reduce((sum, shift) => sum + shift.transactions.length, 0)} missing_shifts=${snapshot.missingShiftIds.length}`,
    );
    await send(planPeriodPages(snapshot, input.pageLimits));

    // Sending pages can change the list, so ask again until it holds only
    // orders that the POS confirmed as gone.
    const confirmedSoFar = new Set<string>();
    let finalList: string[] = [];
    for (let round = 1; ; round += 1) {
      progress.round = round;
      report('checking_missing');
      const list = await call(() => db.disappearedOrders(runId));
      const todo = list.filter((id) => !confirmedSoFar.has(id));
      if (todo.length === 0) {
        finalList = list;
        break;
      }
      if (round > MAX_DISAPPEARED_ROUNDS) {
        throw new PosSyncError('disappearedRoundLimit');
      }
      const resolved = await resolveDisappeared(pos, {
        candidateIds: todo,
        completedShiftIds: [...completedShiftIds],
        unknownOrders,
        scanEnd: start.scanEnd,
      });
      for (const id of resolved.confirmedMissing) {
        confirmedSoFar.add(id);
      }
      for (const shift of resolved.shifts) {
        completedShiftIds.add(shift.id);
      }
      for (const id of resolved.missingShiftIds) {
        missingShiftIds.add(id);
      }
      for (const order of resolved.orders) {
        readOrderIds.add(order.id);
      }
      counts.read = readOrderIds.size;
      log(
        `pos period resolved candidates=${todo.length} orders=${resolved.orders.length} shifts=${resolved.shifts.length} confirmed_missing=${resolved.confirmedMissing.length}`,
      );
      await send(planPeriodPages(resolved, input.pageLimits));
    }

    // A shift that this run presented is not missing, whatever an earlier read
    // said; the server refuses such a list.
    const missingShifts = [...missingShiftIds]
      .filter((id) => !completedShiftIds.has(id))
      .sort(compareId);
    report('applying_scope');
    const scope = await call(() =>
      db.applyScope(runId, finalList, missingShifts),
    );
    addCounts(counts, scope);
    log(
      `pos period scope confirmed_missing=${finalList.length} missing_shifts=${missingShifts.length}`,
    );
    return { confirmed: finalList.length, missingShifts: missingShifts.length };
  }

  let outcome: { confirmed: number; missingShifts: number };
  let complete: boolean;
  try {
    outcome = await body();
    // Nothing is sent after the heartbeat has stopped except the finish. A
    // refusal that arrived meanwhile ends the run here.
    await heartbeat.stop();
    state.assertOpen();
    report('finishing');
    const finished = await repeatUnknown(
      () => db.finishPeriod(runId, 'ok', { ...counts }, null),
      waits,
      sleep,
      () => false,
    );
    complete = finished.complete;
  } catch (error) {
    await heartbeat.stop();
    // A refused heartbeat is the reason, also when the main flow was waiting to
    // repeat a call and still holds that older error.
    const cause = state.failed ? state.failure : error;
    if (PosSyncError.hasCode(cause, 'syncLeaseLost')) {
      throw cause;
    }
    const failure = classifySyncError(cause);
    try {
      await repeatUnknown(
        () =>
          db.finishPeriod(
            runId,
            'failed',
            { ...counts },
            SyncDiagnostic.fromError(failure),
          ),
        waits,
        sleep,
        () => false,
      );
    } catch (finishError) {
      throw new PosSyncCombinedError(failure, finishError);
    }
    throw failure;
  }

  report('done');
  log(
    `pos period finished complete=${String(complete)} pages=${progress.pagesDone}`,
  );
  if (input.accountingDb !== undefined) {
    await drainAfterSync(
      input.accountingDb,
      input.logger,
      input.accountingOptions,
    );
  }
  return {
    runId,
    mode,
    complete,
    from: start.from,
    counts: { ...counts },
    pages: progress.pagesDone,
    shiftsSent: progress.shiftsSent,
    confirmedMissing: outcome.confirmed,
    missingShifts: outcome.missingShifts,
  };
}
