import { isDefiniteRefusal, isPayloadRefusal } from '@/lib/write-outcome';

/**
 * Remembers the one financial save whose answer has not been proved yet.
 *
 * The record is stored before the request leaves, so a crash, a reload or a
 * lost connection cannot lose it. Every guarded server function replays a
 * request id it already stored, so sending the same record again never posts
 * twice. While a record is waiting, a different save is refused: typing the
 * same entry again under a new id is what would post it twice.
 */

export const guardedOperations = [
  'record_purchase',
  'record_opening_stock',
  'record_sort',
  'record_count',
  'record_waste',
  'set_order_disposition',
  'add_expense_entry',
  'void_expense_entry',
] as const;

export type GuardedOperation = (typeof guardedOperations)[number];

export type PendingSave = {
  operation: GuardedOperation;
  requestId: string;
  args: Record<string, unknown>;
  startedAt: string;
};

export type SaveGuardState =
  | { kind: 'empty' }
  | { kind: 'pending'; save: PendingSave }
  /** Something is stored but cannot be read back as a save. */
  | { kind: 'damaged' }
  /** The browser refused to read its storage. */
  | { kind: 'unavailable' };

export const saveGuardKey = 'shark.pending-save.v1';

export const saveBlockedMessage =
  'فيه حفظ قبل كده مش متأكد إنه اتسجل. خلّصه من الشريط اللي فوق الأول، وبعدين احفظ ده.';

export const saveInProgressMessage = 'الحفظ لسه شغال — استنى لحظة.';

export const saveStorageMessage =
  'الحفظ ما اتبعتش لأن الجهاز رفض يحتفظ بنسخة منه. اقفل البرنامج وافتحه وجرّب تاني.';

/**
 * The guard stopped a save before it was sent.
 *
 * `code` is set only when this request id was never sent, which lets the pages
 * treat it as a refusal that stored nothing. Without it the earlier send of the
 * same id is still unproved, so the outcome stays unknown.
 */
export class SaveGuardError extends Error {
  readonly code: string | undefined;

  constructor(message: string, neverSent: boolean) {
    super(message);
    this.name = 'SaveGuardError';
    this.code = neverSent ? 'P0001' : undefined;
  }
}

let flight: symbol | null = null;
const sentThisLoad = new Set<string>();
const startedThisLoad = new Set<string>();
const listeners = new Set<() => void>();
let cached: { raw: string | null; state: SaveGuardState } = {
  raw: null,
  state: { kind: 'empty' },
};
const unavailable: SaveGuardState = { kind: 'unavailable' };

function emit(): void {
  for (const listener of [...listeners]) listener();
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function parse(raw: string): SaveGuardState {
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return { kind: 'damaged' };
  }
  if (
    !isRecord(value) ||
    !guardedOperations.some((name) => name === value.operation) ||
    typeof value.requestId !== 'string' ||
    value.requestId === '' ||
    typeof value.startedAt !== 'string' ||
    !isRecord(value.args)
  ) {
    return { kind: 'damaged' };
  }
  return {
    kind: 'pending',
    save: {
      operation: value.operation as GuardedOperation,
      requestId: value.requestId,
      args: value.args,
      startedAt: value.startedAt,
    },
  };
}

export function readSaveGuard(): SaveGuardState {
  let raw: string | null;
  try {
    raw = window.localStorage.getItem(saveGuardKey);
  } catch {
    return unavailable;
  }
  if (raw !== cached.raw) {
    cached = { raw, state: raw === null ? { kind: 'empty' } : parse(raw) };
  }
  return cached.state;
}

export function isSaveInFlight(): boolean {
  return flight !== null;
}

/** Whether the save started in this page load, so a mounted form may still hold it. */
export function wasStartedThisLoad(requestId: string): boolean {
  return startedThisLoad.has(requestId);
}

export function subscribeSaveGuard(listener: () => void): () => void {
  function onStorage(event: StorageEvent) {
    if (event.key === null || event.key === saveGuardKey) listener();
  }
  listeners.add(listener);
  window.addEventListener('storage', onStorage);
  return () => {
    listeners.delete(listener);
    window.removeEventListener('storage', onStorage);
  };
}

function clear(requestId: string): void {
  const state = readSaveGuard();
  if (state.kind !== 'pending' || state.save.requestId !== requestId) return;
  try {
    window.localStorage.removeItem(saveGuardKey);
  } catch {
    // The record stays. Sending it again replays the stored result.
  }
}

/**
 * The owner checked the list and the save is not there, or the record is
 * damaged. Nothing else drops a record without proof from the server.
 */
export function discardPendingSave(): boolean {
  if (flight !== null) return false;
  try {
    window.localStorage.removeItem(saveGuardKey);
  } catch {
    return false;
  }
  emit();
  return readSaveGuard().kind === 'empty';
}

const storedNothingMessages: ReadonlySet<string> = new Set([
  // Raised with 40001 after the request-id replay lookup of each writer.
  'configuration changed',
  'conversion changed',
  'the order changed since it was loaded',
  'the waste document was already corrected',
]);

function provesNothingStored(error: unknown, sentBefore: boolean): boolean {
  if (!sentBefore) return isDefiniteRefusal(error);
  if (isPayloadRefusal(error)) return true;
  const { code, message } = error as { code?: unknown; message?: unknown };
  return (
    code === '40001' &&
    typeof message === 'string' &&
    storedNothingMessages.has(message)
  );
}

/**
 * Stores the save, sends it once, and drops the record only on proof: the
 * server answered, or it refused in a way that shows nothing was stored.
 */
export async function guardSave<R extends { error: unknown }>(
  operation: GuardedOperation,
  requestId: string,
  args: object,
  send: () => PromiseLike<R>,
): Promise<R> {
  const before = readSaveGuard();
  const resend =
    before.kind === 'pending' && before.save.requestId === requestId;
  if (flight !== null) {
    throw new SaveGuardError(saveInProgressMessage, !resend);
  }
  if (before.kind === 'unavailable') {
    throw new SaveGuardError(saveStorageMessage, !sentThisLoad.has(requestId));
  }
  // The record can vanish while the page still holds the id. An earlier send
  // of it is still unproved then.
  const sentBefore = resend || sentThisLoad.has(requestId);
  const argsText = JSON.stringify(args);
  if (resend) {
    if (
      before.save.operation !== operation ||
      JSON.stringify(before.save.args) !== argsText
    ) {
      throw new SaveGuardError(saveBlockedMessage, false);
    }
  } else {
    if (before.kind !== 'empty') {
      throw new SaveGuardError(saveBlockedMessage, !sentBefore);
    }
    const raw = JSON.stringify({
      operation,
      requestId,
      args: JSON.parse(argsText) as unknown,
      startedAt: new Date().toISOString(),
    });
    let stored: boolean;
    try {
      window.localStorage.setItem(saveGuardKey, raw);
      stored = window.localStorage.getItem(saveGuardKey) === raw;
    } catch {
      stored = false;
    }
    if (!stored) {
      throw new SaveGuardError(saveStorageMessage, !sentBefore);
    }
  }

  const ticket = Symbol(requestId);
  flight = ticket;
  sentThisLoad.add(requestId);
  if (!resend) startedThisLoad.add(requestId);
  emit();
  try {
    const result = await send();
    if (result.error === null || result.error === undefined) {
      clear(requestId);
    } else if (provesNothingStored(result.error, sentBefore)) {
      // Its only send stored nothing, so the next one is a first send.
      if (!sentBefore) sentThisLoad.delete(requestId);
      clear(requestId);
    }
    return result;
  } finally {
    if (flight === ticket) flight = null;
    emit();
  }
}

/** Test isolation only. */
export function resetSaveGuard(): void {
  flight = null;
  sentThisLoad.clear();
  startedThisLoad.clear();
  try {
    window.localStorage.removeItem(saveGuardKey);
  } catch {
    // A test replaced the storage; it restores it itself.
  }
  emit();
}
