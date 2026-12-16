// Builds the real bundles (Vite, into a temporary folder) and looks inside.
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { build, type Plugin } from 'vite';
import { afterAll, describe, expect, it } from 'vitest';
import {
  bundleOrigin,
  HOSTED_ORIGIN,
  LOCAL_ORIGIN,
} from '../vite.desktop.config.ts';
import { DESCRIPTION_MARKER } from './period-test-kit.ts';

const root = fileURLToPath(new URL('..', import.meta.url));
const temp = mkdtempSync(join(tmpdir(), 'pos-sync-bundle-'));

afterAll(() => {
  rmSync(temp, { recursive: true, force: true });
});

type Built = { text: string; modules: string[] };

async function bundle(
  mode: 'production' | 'development' | 'e2e',
  devOrigin?: string,
): Promise<Built> {
  const modules: string[] = [];
  const capture: Plugin = {
    name: 'capture-modules',
    generateBundle(_options, output) {
      for (const chunk of Object.values(output)) {
        if (chunk.type === 'chunk') {
          modules.push(...chunk.moduleIds);
        }
      }
    },
  };
  const before = process.env.POS_SYNC_DEV_ORIGIN;
  if (devOrigin === undefined) {
    delete process.env.POS_SYNC_DEV_ORIGIN;
  } else {
    process.env.POS_SYNC_DEV_ORIGIN = devOrigin;
  }
  const outDir = join(
    temp,
    `${mode}-${String(modules.length)}-${Math.random().toString(36).slice(2)}`,
  );
  try {
    await build({
      root,
      configFile: join(root, 'vite.desktop.config.ts'),
      mode,
      logLevel: 'silent',
      plugins: [capture],
      build: { outDir },
    });
  } finally {
    if (before === undefined) {
      delete process.env.POS_SYNC_DEV_ORIGIN;
    } else {
      process.env.POS_SYNC_DEV_ORIGIN = before;
    }
  }
  const file = mode === 'e2e' ? 'pos-sync-e2e.mjs' : 'pos-sync.mjs';
  return { text: readFileSync(join(outDir, file), 'utf8'), modules };
}

describe('the origin of a bundle', () => {
  it('is the hosted project in a release build, whatever the environment says', () => {
    expect(bundleOrigin('production', undefined)).toBe(HOSTED_ORIGIN);
    expect(bundleOrigin('production', 'http://127.0.0.1:56421')).toBe(
      HOSTED_ORIGIN,
    );
    expect(bundleOrigin('production', 'https://evil.example')).toBe(
      HOSTED_ORIGIN,
    );
  });

  it('is the local project in development, or another loopback address', () => {
    expect(bundleOrigin('development', undefined)).toBe(LOCAL_ORIGIN);
    expect(bundleOrigin('development', '')).toBe(LOCAL_ORIGIN);
    expect(bundleOrigin('development', 'http://127.0.0.1:56421')).toBe(
      'http://127.0.0.1:56421',
    );
    expect(bundleOrigin('e2e', 'http://localhost:56421')).toBe(
      'http://localhost:56421',
    );
  });

  it('refuses a development origin that is not loopback', () => {
    for (const value of [
      'https://pltkoohfodvvmymlsycz.supabase.co',
      'http://192.168.1.5:55421',
      'http://127.0.0.1:55421/rest',
      'http://user:pw@127.0.0.1:55421',
      'ftp://127.0.0.1',
    ]) {
      expect(() => bundleOrigin('development', value)).toThrow();
      expect(() => bundleOrigin('e2e', value)).toThrow();
    }
  });

  it('refuses an unknown mode', () => {
    expect(() => bundleOrigin('staging', undefined)).toThrow();
  });
});

describe('the release bundle', () => {
  it('has the hosted origin, one entry and no way to a fake POS', async () => {
    const release = await bundle('production', 'http://127.0.0.1:56421');
    expect(release.text).toContain(`"${HOSTED_ORIGIN}"`);
    expect(release.text).not.toContain('127.0.0.1:5');
    expect(release.text).not.toContain('56421');
    expect(release.text).not.toContain('POS_SYNC_DEV_ORIGIN');

    // No fake POS, no fake database, no test helper, no local keys.
    expect(release.text).not.toContain(DESCRIPTION_MARKER);
    expect(release.text).not.toContain('e2e-fake-pos');
    expect(release.text).not.toContain('createFakePos');
    expect(release.text).not.toContain('FakeServer');
    expect(release.text).not.toContain('service_role');
    const names = release.modules.map((id) => id.replaceAll('\\', '/'));
    expect(names.some((id) => id.endsWith('/src/desktop-main.ts'))).toBe(true);
    for (const forbidden of [
      'test-kit',
      'e2e',
      '.test.',
      'local-supabase',
      'cli.ts',
      'node_modules/vitest',
    ]) {
      expect(names.filter((id) => id.includes(forbidden))).toEqual([]);
    }
  });

  it('no module of the program reads a fake-POS switch from the environment', () => {
    const entry = readFileSync(join(root, 'src', 'desktop-main.ts'), 'utf8');
    expect(entry).not.toMatch(/process\.env/);
    expect(entry).not.toMatch(/process\.argv/);
    expect(entry).not.toMatch(/period-test-kit|desktop-e2e/);
  });
});

describe('the development and e2e bundles', () => {
  it('development has the local origin', async () => {
    const dev = await bundle('development');
    expect(dev.text).toContain(`"${LOCAL_ORIGIN}"`);
    expect(dev.text).not.toContain('createFakePos');
  });

  it('e2e is a different file with a loopback origin and the fake POS', async () => {
    const e2e = await bundle('e2e', 'http://127.0.0.1:56421');
    expect(e2e.text).toContain('"http://127.0.0.1:56421"');
    expect(e2e.text).toContain('e2e-fake-pos');
    expect(e2e.modules.some((id) => id.includes('desktop-main.ts'))).toBe(
      false,
    );
  });
});
