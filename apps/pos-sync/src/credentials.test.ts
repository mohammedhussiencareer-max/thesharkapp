import { describe, expect, it } from 'vitest';
import {
  assertExactOrigin,
  assertOwnerToken,
  assertPublishableKey,
} from './credentials.ts';
import { fakeJwt, OWNER_TOKEN, PUBLISHABLE_KEY } from './desktop-test-kit.ts';
import { createOwnerDb } from './supabase-write.ts';
import { PosSyncError } from './safe-error.ts';

function refused(call: () => void, code: 'credentialRefused'): void {
  try {
    call();
  } catch (error) {
    expect(PosSyncError.hasCode(error, code)).toBe(true);
    return;
  }
  throw new Error('expected a refusal');
}

describe('the publishable key (apikey)', () => {
  it('accepts a publishable key and the anon key of a local project', () => {
    expect(() => {
      assertPublishableKey(PUBLISHABLE_KEY);
    }).not.toThrow();
    expect(() => {
      assertPublishableKey(fakeJwt('anon'));
    }).not.toThrow();
  });

  it('refuses a secret key and a service-role key', () => {
    refused(() => {
      assertPublishableKey('sb_secret_syntheticSecretKey0123456789');
    }, 'credentialRefused');
    refused(() => {
      assertPublishableKey(fakeJwt('service_role'));
    }, 'credentialRefused');
    refused(() => {
      assertPublishableKey(fakeJwt('supabase_admin'));
    }, 'credentialRefused');
    refused(() => {
      assertPublishableKey(OWNER_TOKEN);
    }, 'credentialRefused');
  });

  it('refuses values that are not a key', () => {
    for (const value of ['', 'short', 'a b c d e f g h i j k l m n', 'x.y.z']) {
      refused(() => {
        assertPublishableKey(value);
      }, 'credentialRefused');
    }
    refused(() => {
      assertPublishableKey(`${PUBLISHABLE_KEY}\n`);
    }, 'credentialRefused');
  });
});

describe('the owner token (Authorization)', () => {
  it('accepts the token of a signed-in user', () => {
    expect(() => {
      assertOwnerToken(OWNER_TOKEN);
    }).not.toThrow();
  });

  it('refuses a service-role key, a secret key and a key that is not a user token', () => {
    refused(() => {
      assertOwnerToken(fakeJwt('service_role'));
    }, 'credentialRefused');
    refused(() => {
      assertOwnerToken('sb_secret_syntheticSecretKey0123456789');
    }, 'credentialRefused');
    refused(() => {
      assertOwnerToken(fakeJwt('anon'));
    }, 'credentialRefused');
    refused(() => {
      assertOwnerToken(PUBLISHABLE_KEY);
    }, 'credentialRefused');
    refused(() => {
      assertOwnerToken('not-a-token-but-long-enough');
    }, 'credentialRefused');
  });
});

describe('the one allowed origin', () => {
  const allowed = 'https://example-project.supabase.co';

  it('accepts exactly that origin', () => {
    expect(() => {
      assertExactOrigin(allowed, allowed);
    }).not.toThrow();
    expect(() => {
      assertExactOrigin(`${allowed}/`, allowed);
    }).not.toThrow();
  });

  it('refuses every other origin', () => {
    for (const url of [
      'https://other-project.supabase.co',
      'http://example-project.supabase.co',
      'https://example-project.supabase.co:8443',
      'https://example-project.supabase.co.evil.example',
      'https://user:pass@example-project.supabase.co',
      'https://example-project.supabase.co/rest/v1',
      'https://example-project.supabase.co/?x=1',
      'https://example-project.supabase.co/#x',
      'http://127.0.0.1:55421',
      'ftp://example-project.supabase.co',
      'not a url',
    ]) {
      expect(() => {
        assertExactOrigin(url, allowed);
      }).toThrow(PosSyncError);
    }
  });
});

describe('createOwnerDb', () => {
  const origin = 'https://example-project.supabase.co';
  const start = {
    run_id: 7,
    status: 'running',
    from: '2026-11-01T00:00:00.000Z',
    scan_end: '2026-12-18T00:00:00.000Z',
    full: false,
    lease_until: '2026-12-16T00:01:00.000Z',
    open_shift_ids: [],
  };

  function recordingFetch(reply: unknown = start) {
    const calls: Array<{ url: string; init: RequestInit }> = [];
    const fetchImpl = (url: string, init: RequestInit): Promise<Response> => {
      calls.push({ url, init });
      return Promise.resolve(
        new Response(JSON.stringify(reply), { status: 200 }),
      );
    };
    return { calls, fetchImpl };
  }

  it('sends the publishable key as apikey and the owner token as Authorization, to the allowed origin only', async () => {
    const { calls, fetchImpl } = recordingFetch();
    const db = createOwnerDb({
      origin,
      publishableKey: PUBLISHABLE_KEY,
      accessToken: OWNER_TOKEN,
      fetchImpl,
    });
    await db.startPeriod('11111111-1111-4111-8111-111111111111', false);
    expect(calls).toHaveLength(1);
    expect(calls[0]?.url).toBe(`${origin}/rest/v1/rpc/start_pos_sync_period`);
    const init = calls[0]?.init;
    expect(init?.redirect).toBe('error');
    expect(init?.headers).toMatchObject({
      apikey: PUBLISHABLE_KEY,
      Authorization: `Bearer ${OWNER_TOKEN}`,
    });
  });

  it('refuses a service-role or secret key before any request', () => {
    const { calls, fetchImpl } = recordingFetch();
    const make = (publishableKey: string, accessToken: string) => () =>
      createOwnerDb({ origin, publishableKey, accessToken, fetchImpl });
    expect(make(fakeJwt('service_role'), OWNER_TOKEN)).toThrow(PosSyncError);
    expect(make(PUBLISHABLE_KEY, fakeJwt('service_role'))).toThrow(
      PosSyncError,
    );
    expect(make('sb_secret_syntheticSecretKey0123456789', OWNER_TOKEN)).toThrow(
      PosSyncError,
    );
    expect(
      make(PUBLISHABLE_KEY, 'sb_secret_syntheticSecretKey0123456789'),
    ).toThrow(PosSyncError);
    expect(calls).toHaveLength(0);
  });

  it('refuses an origin with a path or credentials', () => {
    const { fetchImpl } = recordingFetch();
    for (const bad of [
      `${origin}/rest/v1`,
      'https://user:pass@example-project.supabase.co',
    ]) {
      expect(() =>
        createOwnerDb({
          origin: bad,
          publishableKey: PUBLISHABLE_KEY,
          accessToken: OWNER_TOKEN,
          fetchImpl,
        }),
      ).toThrow(PosSyncError);
    }
  });

  it('has only the seven period calls', async () => {
    const { calls, fetchImpl } = recordingFetch();
    const db = createOwnerDb({
      origin,
      publishableKey: PUBLISHABLE_KEY,
      accessToken: OWNER_TOKEN,
      fetchImpl,
    });
    // The accounting calls and the old run calls exist on the type but are not
    // allowed to reach the network.
    const wide = db as unknown as {
      startRun(mode: string): Promise<number>;
      getNextWork(): Promise<unknown>;
      runAccountingWork(a: string, b: number, c: null): Promise<unknown>;
    };
    await expect(wide.startRun('recent')).rejects.toBeDefined();
    await expect(wide.getNextWork()).rejects.toBeDefined();
    await expect(wide.runAccountingWork('a', 1, null)).rejects.toBeDefined();
    expect(calls).toHaveLength(0);
  });
});
