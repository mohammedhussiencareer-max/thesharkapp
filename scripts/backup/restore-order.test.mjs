import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const restore = readFileSync(
  join(dirname(fileURLToPath(import.meta.url)), 'restore.sh'),
  'utf8',
);

test('restore applies constraints before the manifest compare', () => {
  const constraints = restore.indexOf(
    'restoring constraints, indexes, triggers and policies (post-data)',
  );
  const compare = restore.indexOf(
    'comparing the restored database with the backup manifest',
  );
  assert.ok(constraints > 0);
  assert.ok(compare > constraints);
  assert.equal(restore.includes('replay_checkpoint_invalidations'), false);
});

test('restore refuses an old archive before it changes the target and audits after the manifest compare', () => {
  const verify = restore.indexOf('verifying the archive');
  const current = restore.indexOf('guard archive-current');
  const empty = restore.indexOf('checking the target is empty');
  const prep = restore.indexOf('preparing extensions and placeholder roles');
  assert.ok(verify > 0);
  assert.ok(current > verify, 'the archive is read before it is judged');
  assert.ok(
    current < empty,
    'an old archive is refused before the target is read',
  );
  assert.ok(
    current < prep,
    'an old archive is refused before anything is created',
  );
  const compare = restore.indexOf(
    'comparing the restored database with the backup manifest',
  );
  const audit = restore.indexOf('guard restore-audit');
  const functional = restore.indexOf('running functional checks');
  assert.ok(audit > compare, 'the audit runs after the manifest compare');
  assert.ok(audit < functional);
  assert.match(
    restore,
    /info "restore complete: manifest matches, the accounting audit is clean/,
  );
});
