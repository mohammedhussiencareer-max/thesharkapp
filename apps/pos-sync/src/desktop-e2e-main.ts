// Only for the hand-run end-to-end check (`pnpm --filter pos-sync build:e2e`).
// It is a separate bundle with a fake POS, never part of the installer: the
// release build has one entry, `desktop-main.ts`, which does not import this
// file or the test kit. `desktop-bundle.test.ts` proves it.
import { createStreamIo } from './desktop-io.ts';
import { runDesktop } from './desktop.ts';
import {
  addOrder,
  addShift,
  addTx,
  createFakePos,
  DAY_MS,
  emptyWorld,
  HOUR_MS,
} from './period-test-kit.ts';

const E2E_FAKE_POS = 'e2e-fake-pos-synthetic-world';

process.stdout.on('error', () => undefined);

const now = Date.now();
const world = emptyWorld();
addShift(
  world,
  'e2e-shift-1',
  now - 4 * DAY_MS,
  now - 4 * DAY_MS + 9 * HOUR_MS,
);
for (const [index, id] of [
  'e2e-order-1',
  'e2e-order-2',
  'e2e-order-3',
].entries()) {
  addOrder(
    world,
    id,
    'e2e-shift-1',
    now - 4 * DAY_MS + (index + 1) * HOUR_MS,
    20 + index,
  );
}
addTx(world, {
  txId: 'e2e-tx-1',
  shiftId: 'e2e-shift-1',
  type: 0,
  amount: 63,
  orderId: 'e2e-order-1',
  timestampMs: now - 4 * DAY_MS + HOUR_MS,
});
addShift(
  world,
  'e2e-shift-2',
  now - 2 * DAY_MS,
  now - 2 * DAY_MS + 8 * HOUR_MS,
);
addOrder(world, 'e2e-order-4', 'e2e-shift-2', now - 2 * DAY_MS + HOUR_MS, 35);
addTx(world, {
  txId: 'e2e-tx-2',
  shiftId: 'e2e-shift-2',
  type: 3,
  amount: 5,
  orderId: 'e2e-order-4',
  timestampMs: now - 2 * DAY_MS + 2 * HOUR_MS,
});
const pos = createFakePos(world);

const code = await runDesktop({
  // Set by the bundler to the loopback origin of the local project.
  origin: __POS_SYNC_ORIGIN__,
  io: createStreamIo(process.stdin, process.stdout),
  loadToken: () => Promise.resolve(E2E_FAKE_POS),
  createFirestore: () => pos.firestore,
});
process.exit(code);
