import { describe, expect, it } from 'vitest';
import { loadDesktopToken } from './desktop-gcloud.ts';
import { PosSyncError } from './safe-error.ts';

describe('loadDesktopToken', () => {
  it('says gcloud is missing when it is not found, and asks nothing of it', async () => {
    let asked = 0;
    await expect(
      loadDesktopToken({
        find: () => Promise.resolve(false),
        load: () => {
          asked += 1;
          return Promise.resolve('token');
        },
      }),
    ).rejects.toSatisfy((error: unknown) =>
      PosSyncError.hasCode(error, 'gcloudMissing'),
    );
    expect(asked).toBe(0);
  });

  it('says the login is missing when gcloud is there and gives no token', async () => {
    await expect(
      loadDesktopToken({
        find: () => Promise.resolve(true),
        load: () => Promise.reject(new PosSyncError('googleTokenUnavailable')),
      }),
    ).rejects.toSatisfy((error: unknown) =>
      PosSyncError.hasCode(error, 'googleTokenUnavailable'),
    );
  });

  it('gives up when gcloud never answers', async () => {
    await expect(
      loadDesktopToken({
        find: () => Promise.resolve(true),
        load: () => new Promise<string>(() => undefined),
        waitMs: 20,
      }),
    ).rejects.toSatisfy((error: unknown) =>
      PosSyncError.hasCode(error, 'googleTokenUnavailable'),
    );
  });

  it('never uses a token from the environment of the program', async () => {
    let seenEnv: NodeJS.ProcessEnv | undefined;
    const token = await loadDesktopToken({
      env: { POS_ACCESS_TOKEN: 'from-environment', PATH: 'x' },
      platform: 'win32',
      find: () => Promise.resolve(true),
      load: (env) => {
        seenEnv = env;
        return Promise.resolve('from-gcloud');
      },
    });
    expect(token).toBe('from-gcloud');
    expect(seenEnv?.POS_ACCESS_TOKEN).toBeUndefined();
    expect(seenEnv?.PATH).toBe('x');
  });
});
