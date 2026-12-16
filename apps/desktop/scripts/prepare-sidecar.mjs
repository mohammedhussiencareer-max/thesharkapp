// Prepares what the desktop app packs for the "update sales" program:
//   1. the program as one file (apps/pos-sync, built by Vite), with the hosted
//      Supabase origin in a release build and the local one in dev;
//   2. the Node runtime that runs the build, as Tauri's external binary
//      `src-tauri/binaries/node-<target triple>[.exe]`. The binary is not
//      committed.
// Usage: node scripts/prepare-sidecar.mjs dev|release
import { execFileSync } from 'node:child_process';
import { copyFileSync, mkdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

// "22", "22.x" or "^22.1" all mean major 22.
export function wantedMajor(enginesNode) {
  const match = /^\D*(\d+)/.exec(String(enginesNode ?? ''));
  if (match === null) {
    throw new Error('the repository does not name a Node major version');
  }
  return Number(match[1]);
}

export function assertNodeMajor(actualVersion, wanted) {
  const actual = Number(String(actualVersion).split('.')[0]);
  if (actual !== wanted) {
    throw new Error(
      `this Node is ${actualVersion}, the repository needs major ${wanted}: it is the binary that ships in the installer`,
    );
  }
}

export function hostTriple(rustcVersionOutput) {
  const match = /^host:\s*(\S+)\s*$/m.exec(rustcVersionOutput);
  if (match === null) {
    throw new Error('rustc did not report its host target');
  }
  return match[1];
}

export function sidecarFileName(triple) {
  return `node-${triple}${triple.includes('windows') ? '.exe' : ''}`;
}

function run(command, args, options = {}) {
  return execFileSync(command, args, {
    stdio: 'inherit',
    shell: process.platform === 'win32' && command === 'pnpm',
    ...options,
  });
}

function main(mode) {
  if (mode !== 'dev' && mode !== 'release') {
    throw new Error('usage: prepare-sidecar.mjs dev|release');
  }
  const here = dirname(fileURLToPath(import.meta.url));
  const desktop = resolve(here, '..');
  const root = resolve(desktop, '..', '..');
  const rootPackage = JSON.parse(
    readFileSync(join(root, 'package.json'), 'utf8'),
  );
  assertNodeMajor(
    process.versions.node,
    wantedMajor(rootPackage.engines?.node),
  );

  run('pnpm', [
    '--filter',
    'pos-sync',
    mode === 'dev' ? 'build:desktop:dev' : 'build:desktop',
  ]);

  const triple = hostTriple(
    execFileSync('rustc', ['-vV'], { encoding: 'utf8' }),
  );
  const target = join(
    desktop,
    'src-tauri',
    'binaries',
    sidecarFileName(triple),
  );
  mkdirSync(dirname(target), { recursive: true });
  let current = -1;
  try {
    current = statSync(target).size;
  } catch {
    // Not there yet.
  }
  if (current !== statSync(process.execPath).size) {
    copyFileSync(process.execPath, target);
  }
  console.log(`node ${process.versions.node} -> ${target}`);
}

if (
  process.argv[1] !== undefined &&
  import.meta.url === pathToFileURL(process.argv[1]).href
) {
  try {
    main(process.argv[2]);
  } catch (error) {
    console.error(error instanceof Error ? error.message : 'prepare failed');
    process.exitCode = 1;
  }
}
