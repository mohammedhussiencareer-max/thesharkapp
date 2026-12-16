import { describe, expect, it } from 'vitest';
import { syncErrorCodes } from '@/sync/events';
import {
  harness,
  progressEvent,
  PUBLISHABLE,
  resultEvent,
  session,
  settle,
} from '@/sync/test-kit';
import { RefreshNetworkError, REFRESH_MARGIN_MS } from '@/sync/store';

describe('start', () => {
  it('gives the shell the mode, the publishable key and the token, and nothing else', async () => {
    const h = harness();
    await h.store.start('period');
    expect(h.fake.starts).toEqual([
      {
        mode: 'period',
        publishableKey: PUBLISHABLE,
        accessToken: 'token-current',
      },
    ]);
    expect(h.store.getState().phase).toBe('running');
    expect(h.calls.refresh).toBe(0);
  });

  it('does not start, and does not wait for ever, when the shell does not answer', async () => {
    const h = harness();
    h.fake.bridge.status = () => Promise.reject(new Error('no shell'));
    await h.store.start();
    expect(h.fake.starts).toEqual([]);
    expect(h.store.getState()).toMatchObject({
      phase: 'failed',
      error: 'other',
    });

    h.fake.bridge.status = () =>
      Promise.resolve({ running: false, last: null });
    await h.store.start();
    expect(h.fake.starts).toHaveLength(1);
    expect(h.store.getState().phase).toBe('running');
  });

  it('listens before it starts, so no line is missed', async () => {
    const h = harness();
    await h.store.start();
    expect(h.fake.listens()).toBe(1);
  });

  it('refreshes the token first when it has less than ten minutes left', async () => {
    const h = harness({
      getSession: () =>
        Promise.resolve(session('token-old', REFRESH_MARGIN_MS / 1000 - 1)),
    });
    await h.store.start();
    expect(h.calls.refresh).toBe(1);
    expect(h.fake.starts[0]?.accessToken).toBe('token-refreshed');
  });

  it('keeps a token that has exactly ten minutes left', async () => {
    const h = harness({
      getSession: () =>
        Promise.resolve(session('token-edge', REFRESH_MARGIN_MS / 1000)),
    });
    await h.store.start();
    expect(h.calls.refresh).toBe(0);
    expect(h.fake.starts[0]?.accessToken).toBe('token-edge');
  });

  it('does not start without a session', async () => {
    const h = harness({ getSession: () => Promise.resolve(null) });
    await h.store.start();
    expect(h.fake.starts).toEqual([]);
    expect(h.store.getState()).toMatchObject({
      phase: 'failed',
      error: 'session_invalid',
    });
  });

  it('does not start when the refresh gives no session', async () => {
    const h = harness({
      getSession: () => Promise.resolve(session('token-old', 5)),
      refreshSession: () => Promise.resolve(null),
    });
    await h.store.start();
    expect(h.fake.starts).toEqual([]);
    expect(h.store.getState().error).toBe('session_invalid');
  });

  it('says no network when the refresh cannot reach the server', async () => {
    const h = harness({
      getSession: () => Promise.resolve(session('token-old', 5)),
      refreshSession: () => Promise.reject(new RefreshNetworkError()),
    });
    await h.store.start();
    expect(h.fake.starts).toEqual([]);
    expect(h.store.getState().error).toBe('network');
  });

  it('a double click starts one program', async () => {
    const h = harness();
    const hold = h.fake.holdStart();
    const first = h.store.start();
    const second = h.store.start();
    await settle();
    expect(h.fake.starts).toHaveLength(1);
    hold.release();
    await Promise.all([first, second]);
    expect(h.fake.starts).toHaveLength(1);
    // Also while the program runs.
    await h.store.start();
    expect(h.fake.starts).toHaveLength(1);
  });

  it('starts again after the end', async () => {
    const h = harness();
    await h.store.start();
    h.fake.emit(resultEvent(true));
    await settle();
    await h.store.start();
    expect(h.fake.starts).toHaveLength(2);
  });

  it('follows a program that already runs when the shell says so', async () => {
    const h = harness();
    h.fake.refuseStart('already_running');
    await h.store.start();
    expect(h.store.getState().phase).toBe('running');
  });

  it('shows an error when the shell cannot start the program', async () => {
    const h = harness();
    h.fake.refuseStart('cannot_start');
    await h.store.start();
    expect(h.store.getState()).toMatchObject({
      phase: 'failed',
      error: 'other',
    });
  });

  it('does nothing outside the desktop program', async () => {
    const h = harness({ desktop: false });
    await h.store.start();
    await h.store.attach();
    expect(h.fake.starts).toEqual([]);
    expect(h.fake.listens()).toBe(0);
    expect(h.store.getState().phase).toBe('idle');
  });
});

describe('events', () => {
  it('shows the progress of the run', async () => {
    const h = harness();
    await h.store.start();
    h.fake.emit(
      progressEvent({ step: 'reading', pagesTotal: 0, pagesDone: 0 }),
    );
    expect(h.store.getState().progress?.step).toBe('reading');
    h.fake.emit(progressEvent({ pagesDone: 2, pagesTotal: 4 }));
    expect(h.store.getState()).toMatchObject({
      phase: 'running',
      progress: { pagesDone: 2, pagesTotal: 4 },
    });
  });

  it('every error code of the list ends the run as failed with that code', async () => {
    for (const code of syncErrorCodes) {
      const h = harness();
      await h.store.start();
      h.fake.emit({ type: 'error', code });
      expect(h.store.getState()).toMatchObject({
        phase: 'failed',
        error: code,
      });
      expect(h.calls.accounting).toBe(0);
    }
  });

  it('a complete result reloads the data and starts the accounting', async () => {
    const order: string[] = [];
    const h = harness({
      runAccounting: () => {
        order.push('accounting');
        return Promise.resolve();
      },
    });
    h.store.subscribe(() => {
      order.push(`v${String(h.store.getState().dataVersion)}`);
    });
    await h.store.start();
    h.fake.emit(resultEvent(true));
    await settle();
    expect(h.store.getState()).toMatchObject({
      phase: 'finished',
      result: { complete: true },
    });
    // The page reloads at once, runs the accounting, and reloads again.
    expect(order.filter((entry) => entry.startsWith('v1'))).toHaveLength(1);
    expect(order).toContain('accounting');
    expect(order.indexOf('v1')).toBeLessThan(order.indexOf('accounting'));
    expect(h.store.getState().dataVersion).toBe(2);
  });

  it('a result that is not complete is saved, shown as such, and still reloads', async () => {
    const h = harness();
    await h.store.start();
    h.fake.emit(resultEvent(false));
    await settle();
    expect(h.store.getState()).toMatchObject({
      phase: 'finished',
      result: { complete: false },
    });
    expect(h.store.getState().dataVersion).toBe(2);
    expect(h.calls.accounting).toBe(1);
  });

  it('a failure of the accounting does not change the result', async () => {
    const h = harness({
      runAccounting: () => Promise.reject(new Error('accounting down')),
    });
    await h.store.start();
    h.fake.emit(resultEvent(true));
    await settle();
    expect(h.store.getState()).toMatchObject({
      phase: 'finished',
      error: null,
      result: { complete: true },
    });
    expect(h.store.getState().dataVersion).toBe(2);
  });

  it('a failed run does not start the accounting or reload', async () => {
    const h = harness();
    await h.store.start();
    h.fake.emit({ type: 'error', code: 'network' });
    await settle();
    expect(h.calls.accounting).toBe(0);
    expect(h.store.getState().dataVersion).toBe(0);
  });
});

describe('leaving the page and coming back', () => {
  it('the state lives in the store, so a later reader sees it', async () => {
    const h = harness();
    await h.store.start();
    const gone = h.store.subscribe(() => undefined);
    gone();
    h.fake.emit(
      progressEvent({ step: 'sending', pagesDone: 1, pagesTotal: 3 }),
    );
    h.fake.emit(resultEvent(true));
    await settle();
    expect(h.store.getState().phase).toBe('finished');
    expect(h.calls.accounting).toBe(1);
  });

  it('after a window reload it finds the program that still runs', async () => {
    const h = harness();
    h.fake.setStatus({
      running: true,
      last: progressEvent({ step: 'reading' }),
    });
    await h.store.attach();
    expect(h.store.getState()).toMatchObject({
      phase: 'running',
      progress: { step: 'reading' },
    });
    // A click now starts nothing.
    await h.store.start();
    expect(h.fake.starts).toEqual([]);
  });

  it('a click before the shell has answered follows the program that runs', async () => {
    const h = harness();
    h.fake.setStatus({
      running: true,
      last: progressEvent({ step: 'sending' }),
    });
    const attaching = h.store.attach();
    const clicked = h.store.start();
    await Promise.all([attaching, clicked]);
    expect(h.fake.starts).toEqual([]);
    expect(h.store.getState().phase).toBe('running');
    h.fake.emit(resultEvent(true));
    await settle();
    expect(h.store.getState().phase).toBe('finished');
  });

  it('a click before the shell has answered starts an update after an old result', async () => {
    const h = harness();
    h.fake.setStatus({ running: false, last: resultEvent(true) });
    const attaching = h.store.attach();
    await Promise.all([attaching, h.store.start()]);
    expect(h.fake.starts).toHaveLength(1);
    expect(h.store.getState()).toMatchObject({
      phase: 'running',
      result: null,
    });
  });

  it('an event during the wait for the session is not overwritten', async () => {
    let answer: (value: null) => void = () => undefined;
    const h = harness({
      getSession: () =>
        new Promise((resolve) => {
          answer = resolve;
        }),
    });
    const started = h.store.start();
    await settle();
    h.fake.emit(progressEvent());
    answer(null);
    await started;
    expect(h.store.getState().phase).toBe('running');
    expect(h.fake.starts).toEqual([]);
  });

  it('after a window reload it shows how the last run ended, without new work', async () => {
    const h = harness();
    h.fake.setStatus({
      running: false,
      last: { type: 'error', code: 'gcloud_login' },
    });
    await h.store.attach();
    expect(h.store.getState()).toMatchObject({
      phase: 'failed',
      error: 'gcloud_login',
    });
    const done = harness();
    done.fake.setStatus({ running: false, last: resultEvent(false) });
    await done.store.attach();
    expect(done.store.getState()).toMatchObject({
      phase: 'finished',
      result: { complete: false },
    });
    expect(done.calls.accounting).toBe(0);
    expect(done.store.getState().dataVersion).toBe(0);
  });

  it('attaching twice listens once', async () => {
    const h = harness();
    await Promise.all([h.store.attach(), h.store.attach()]);
    await h.store.attach();
    expect(h.fake.listens()).toBe(1);
  });
});
