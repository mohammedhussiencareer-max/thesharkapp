import { createOwnerDb } from './supabase-write.ts';
import {
  classifyDesktopError,
  errorEvent,
  parseDesktopInput,
  progressEvent,
  resultEvent,
  type DesktopEvent,
} from './desktop-protocol.ts';
import type { PosFirestore } from './pos-firestore.ts';
import {
  runPeriodSync,
  type PeriodProgress,
  type PeriodResult,
  type PeriodSyncInput,
} from './run-period.ts';
import type { PeriodDb } from './supabase-write.ts';

// The two ends of the program. `firstLine` is the one input line, or null when
// stdin closed before a whole line came. `closed` settles when stdin ends: the
// app is gone or has stopped the program.
export type DesktopIo = {
  firstLine: Promise<string | null>;
  closed: Promise<void>;
  write(line: string): Promise<void>;
};

export type DesktopDeps = {
  // The one Supabase origin this build may use. It is set when the program is
  // bundled and is never read from the input or the environment.
  origin: string;
  io: DesktopIo;
  loadToken: () => Promise<string>;
  createFirestore: (token: string) => PosFirestore;
  fetchImpl?: (input: string, init: RequestInit) => Promise<Response>;
  runPeriod?: (input: PeriodSyncInput) => Promise<PeriodResult>;
};

export const EXIT_OK = 0;
export const EXIT_FAILED = 1;
export const EXIT_BAD_INPUT = 2;
export const EXIT_STOPPED = 3;

type Outcome =
  | { kind: 'done'; result: PeriodResult }
  | { kind: 'failed'; error: unknown }
  | { kind: 'stopped' };

// Reads one line, runs the period sync, and writes one JSON object per line:
// progress, then one result or one error. Returns the exit code. When stdin
// closes before the end, nothing more is written and the code is EXIT_STOPPED.
// Accounting work is not run here; the app does that.
export async function runDesktop(deps: DesktopDeps): Promise<number> {
  const { io } = deps;
  const send = (event: DesktopEvent): Promise<void> =>
    io.write(JSON.stringify(event));
  // Writes can fail when the app is gone; that is the same as a closed stdin.
  const sendQuiet = (event: DesktopEvent): void => {
    void send(event).catch(() => undefined);
  };

  const line = await io.firstLine;
  if (line === null) {
    return EXIT_STOPPED;
  }
  let input: ReturnType<typeof parseDesktopInput>;
  try {
    input = parseDesktopInput(line);
  } catch {
    await send(errorEvent('other')).catch(() => undefined);
    return EXIT_BAD_INPUT;
  }

  const run = deps.runPeriod ?? runPeriodSync;
  const work: Promise<Outcome> = (async (): Promise<Outcome> => {
    try {
      const token = await deps.loadToken();
      const db: PeriodDb = createOwnerDb({
        origin: deps.origin,
        publishableKey: input.publishableKey,
        accessToken: input.accessToken,
        fetchImpl: deps.fetchImpl,
      });
      const result = await run({
        full: input.mode === 'period-full',
        firestore: deps.createFirestore(token),
        db,
        onProgress: (progress: PeriodProgress) => {
          sendQuiet(progressEvent(progress));
        },
      });
      return { kind: 'done', result };
    } catch (error) {
      return { kind: 'failed', error };
    }
  })();

  const outcome = await Promise.race([
    work,
    io.closed.then((): Outcome => ({ kind: 'stopped' })),
  ]);
  if (outcome.kind === 'stopped') {
    return EXIT_STOPPED;
  }
  if (outcome.kind === 'done') {
    await send(resultEvent(outcome.result)).catch(() => undefined);
    return EXIT_OK;
  }
  await send(errorEvent(classifyDesktopError(outcome.error))).catch(
    () => undefined,
  );
  return EXIT_FAILED;
}
