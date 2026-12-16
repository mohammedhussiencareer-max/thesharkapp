// The program that the desktop app starts. This file is the only entry of the
// release bundle. It has no switch, no environment variable and no argument
// that changes where it reads or writes.
import { loadDesktopToken } from './desktop-gcloud.ts';
import { createStreamIo } from './desktop-io.ts';
import { EXIT_FAILED, runDesktop } from './desktop.ts';
import { createPosFirestore } from './firestore-read.ts';

process.stdout.on('error', () => undefined);

function stopNow(): void {
  process.exit(EXIT_FAILED);
}
// Nothing about an unexpected failure is printed: stderr stays empty.
process.on('uncaughtException', stopNow);
process.on('unhandledRejection', stopNow);

const code = await runDesktop({
  origin: __POS_SYNC_ORIGIN__,
  io: createStreamIo(process.stdin, process.stdout),
  loadToken: () => loadDesktopToken(),
  createFirestore: (token) => createPosFirestore(token),
});
process.exit(code);
