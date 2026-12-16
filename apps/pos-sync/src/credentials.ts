import { PosSyncError } from './safe-error.ts';

// What a header may carry. No whitespace, no control characters.
const TOKEN_SHAPE = /^[A-Za-z0-9._~+/=-]{16,4096}$/;
const SECRET_PREFIX = 'sb_secret_';
const PUBLISHABLE_PREFIX = 'sb_publishable_';

function base64UrlJson(part: string | undefined): unknown {
  if (part === undefined || !/^[A-Za-z0-9_-]+$/.test(part)) {
    return undefined;
  }
  try {
    return JSON.parse(
      Buffer.from(part, 'base64url').toString('utf8'),
    ) as unknown;
  } catch {
    return undefined;
  }
}

// The `role` claim of a JWT, or null when the value is not a readable JWT.
function jwtRole(value: string): string | null {
  const parts = value.split('.');
  if (parts.length !== 3) {
    return null;
  }
  const payload = base64UrlJson(parts[1]);
  if (typeof payload !== 'object' || payload === null) {
    return null;
  }
  const role = (payload as { role?: unknown }).role;
  return typeof role === 'string' ? role : null;
}

function refuse(): never {
  throw new PosSyncError('credentialRefused');
}

// `apikey`: a publishable key, or the anon JWT of a local project. A secret
// key and any JWT with another role (service_role first of all) are refused.
export function assertPublishableKey(key: string): void {
  if (!TOKEN_SHAPE.test(key) || key.startsWith(SECRET_PREFIX)) {
    refuse();
  }
  if (key.startsWith(PUBLISHABLE_PREFIX)) {
    return;
  }
  if (jwtRole(key) !== 'anon') {
    refuse();
  }
}

// `Authorization`: the access token of a signed-in user (role authenticated).
export function assertOwnerToken(token: string): void {
  if (!TOKEN_SHAPE.test(token) || token.startsWith(SECRET_PREFIX)) {
    refuse();
  }
  if (jwtRole(token) !== 'authenticated') {
    refuse();
  }
}

function parseOrigin(value: string): URL | null {
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    return null;
  }
  if (
    (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') ||
    parsed.username !== '' ||
    parsed.password !== '' ||
    parsed.pathname !== '/' ||
    parsed.search !== '' ||
    parsed.hash !== ''
  ) {
    return null;
  }
  return parsed;
}

// Exactly one origin is allowed: the same scheme, host and port. A path, a
// query, a fragment or credentials make the value refused.
export function assertExactOrigin(url: string, allowed: string): void {
  const parsedAllowed = parseOrigin(allowed);
  const parsedUrl = parseOrigin(url);
  if (
    parsedAllowed === null ||
    parsedUrl === null ||
    parsedUrl.origin !== parsedAllowed.origin
  ) {
    throw new PosSyncError('foreignSupabaseOrigin');
  }
}
