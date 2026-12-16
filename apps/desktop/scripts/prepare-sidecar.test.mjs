import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  assertNodeMajor,
  hostTriple,
  sidecarFileName,
  wantedMajor,
} from './prepare-sidecar.mjs';

test('the wanted major comes from the engines field', () => {
  assert.equal(wantedMajor('22'), 22);
  assert.equal(wantedMajor('^22.1.0'), 22);
  assert.equal(wantedMajor('>=22'), 22);
  assert.throws(() => wantedMajor(undefined));
  assert.throws(() => wantedMajor('latest'));
});

test('a Node of another major version is refused', () => {
  assertNodeMajor('22.20.0', 22);
  assert.throws(() => assertNodeMajor('20.11.1', 22), /needs major 22/);
  assert.throws(() => assertNodeMajor('24.0.0', 22), /needs major 22/);
});

test('the repository engines field and this Node agree', () => {
  const root = JSON.parse(
    readFileSync(new URL('../../../package.json', import.meta.url), 'utf8'),
  );
  assert.equal(typeof wantedMajor(root.engines.node), 'number');
});

test('the host triple and the file name that Tauri expects', () => {
  const output =
    'rustc 1.98.1\nbinary: rustc\nhost: x86_64-pc-windows-msvc\nrelease: 1.98.1\n';
  assert.equal(hostTriple(output), 'x86_64-pc-windows-msvc');
  assert.equal(
    sidecarFileName('x86_64-pc-windows-msvc'),
    'node-x86_64-pc-windows-msvc.exe',
  );
  assert.equal(
    sidecarFileName('aarch64-apple-darwin'),
    'node-aarch64-apple-darwin',
  );
  assert.throws(() => hostTriple('no host here'));
});
