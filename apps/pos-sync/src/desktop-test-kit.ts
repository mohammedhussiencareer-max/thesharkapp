// Helpers for the desktop program tests. Synthetic values only.
import type { DesktopIo } from './desktop.ts';

function base64Url(value: unknown): string {
  return Buffer.from(JSON.stringify(value), 'utf8').toString('base64url');
}

// A JWT-shaped value with the given role. It is not signed by anyone.
export function fakeJwt(role: string, extra: Record<string, unknown> = {}) {
  return `${base64Url({ alg: 'HS256', typ: 'JWT' })}.${base64Url({ role, ...extra })}.c2lnbmF0dXJlLXNpZ25hdHVyZQ`;
}

export const PUBLISHABLE_KEY = 'sb_publishable_syntheticKey0123456789abcdef';
export const OWNER_TOKEN = fakeJwt('authenticated', { sub: 'synthetic-owner' });
export const ORIGIN = 'https://example-project.supabase.co';

export function inputLine(
  overrides: Record<string, unknown> = {},
  omit: string[] = [],
): string {
  const value: Record<string, unknown> = {
    mode: 'period',
    publishableKey: PUBLISHABLE_KEY,
    accessToken: OWNER_TOKEN,
    ...overrides,
  };
  for (const key of omit) {
    delete value[key];
  }
  return JSON.stringify(value);
}

export type MemoryIo = {
  io: DesktopIo;
  written: string[];
  // The app sends its line.
  send(line: string): void;
  // The app closes the pipe.
  close(): void;
  writesFail(): void;
};

export function memoryIo(): MemoryIo {
  let first: (line: string | null) => void = () => undefined;
  let closed: () => void = () => undefined;
  let firstDone = false;
  let failWrites = false;
  const written: string[] = [];
  const io: DesktopIo = {
    firstLine: new Promise((resolve) => {
      first = resolve;
    }),
    closed: new Promise((resolve) => {
      closed = resolve;
    }),
    write(line) {
      if (failWrites) {
        return Promise.reject(new Error('pipe closed'));
      }
      written.push(line);
      return Promise.resolve();
    },
  };
  return {
    io,
    written,
    send(line) {
      firstDone = true;
      first(line);
    },
    close() {
      if (!firstDone) {
        firstDone = true;
        first(null);
      }
      closed();
    },
    writesFail() {
      failWrites = true;
    },
  };
}
