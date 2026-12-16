// Bundles the desktop program into one file with the Vite that the repository
// already has. The Supabase origin is fixed here, at bundle time:
//   production   (release, the installer)  the hosted project
//   development  (`desktop:dev`)           the local project, port 55421
//   e2e          (hand-run check)          the local project, with a fake POS
// POS_SYNC_DEV_ORIGIN may move the development and e2e origin to another
// loopback address. It is ignored in a production build.
import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vite';
import { assertLocalSupabaseUrl } from './src/local-guard.ts';

export const HOSTED_ORIGIN = 'https://pltkoohfodvvmymlsycz.supabase.co';
export const LOCAL_ORIGIN = 'http://127.0.0.1:55421';

export type BundleMode = 'production' | 'development' | 'e2e';

export function bundleOrigin(
  mode: string,
  devOrigin: string | undefined,
): string {
  if (mode === 'production') {
    return HOSTED_ORIGIN;
  }
  if (mode !== 'development' && mode !== 'e2e') {
    throw new Error('unknown bundle mode');
  }
  if (devOrigin === undefined || devOrigin.trim() === '') {
    return LOCAL_ORIGIN;
  }
  // Only a loopback address, with no path.
  assertLocalSupabaseUrl(devOrigin.trim());
  return new URL(devOrigin.trim()).origin;
}

export function bundleEntry(mode: string): string {
  return mode === 'e2e' ? './src/desktop-e2e-main.ts' : './src/desktop-main.ts';
}

export function bundleOutput(mode: string): { dir: string; file: string } {
  return mode === 'e2e'
    ? { dir: 'dist/e2e', file: 'pos-sync-e2e.mjs' }
    : { dir: 'dist/desktop', file: 'pos-sync.mjs' };
}

export default defineConfig(({ mode }) => {
  const origin = bundleOrigin(mode, process.env.POS_SYNC_DEV_ORIGIN);
  const output = bundleOutput(mode);
  return {
    root: fileURLToPath(new URL('.', import.meta.url)),
    clearScreen: false,
    logLevel: 'warn',
    define: { __POS_SYNC_ORIGIN__: JSON.stringify(origin) },
    ssr: { noExternal: true },
    build: {
      ssr: bundleEntry(mode),
      outDir: output.dir,
      emptyOutDir: true,
      target: 'node22',
      minify: false,
      sourcemap: false,
      reportCompressedSize: false,
      rollupOptions: {
        output: { format: 'es', entryFileNames: output.file },
      },
    },
  };
});
