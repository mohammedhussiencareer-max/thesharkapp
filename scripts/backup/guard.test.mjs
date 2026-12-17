import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { READER_EXECUTE_ALLOWLIST } from './config.mjs';
import {
  assertArchiveCurrent,
  checkRestoredAccounting,
  checkRole,
  checkTargetEmpty,
  majorArgs,
  parseManifestText,
  prepareRestore,
  readServerVersionNum,
} from './guard.mjs';

const safeRole = {
  canLogin: true,
  bypassRls: true,
  super: false,
  createRole: false,
  createDb: false,
  replication: false,
  memberships: [],
  writable: [],
  sequenceWrite: [],
  executable: [],
  storageAccess: [],
  schemaCreate: [],
  forbiddenUsage: [],
};

test('the role check allows no function execution and says so to the query', () => {
  const calls = [];
  checkRole((call) => {
    calls.push(call);
    return `${JSON.stringify(safeRole)}\n`;
  });
  assert.deepEqual(JSON.parse(calls[0].vars.allowed_functions), []);
  assert.deepEqual(READER_EXECUTE_ALLOWLIST, []);
  const sql = calls[0].sql;
  assert.match(sql, /'executable'/);
  assert.match(sql, /has_function_privilege\(r\.oid, p\.oid, 'EXECUTE'\)/);
  assert.match(sql, /n\.nspname in \('app', 'ledger_scratch'\)/);
  assert.match(sql, /n\.nspname = 'public'\s+and p\.prosecdef/);
  assert.match(sql, /:'allowed_functions'::jsonb/);
  assert.throws(
    () =>
      checkRole(() =>
        JSON.stringify({
          ...safeRole,
          executable: ['app.rename_expense_category(p_id uuid, p_name text)'],
        }),
      ),
    {
      code: 'ROLE_UNSAFE',
      message: /execute application functions: app\.rename_expense_category/,
    },
  );
});

test('the role check asks about the forbidden platform schemas', () => {
  const calls = [];
  const psql = (call) => {
    calls.push(call);
    return `${JSON.stringify(safeRole)}\n`;
  };
  checkRole(psql);
  assert.deepEqual(JSON.parse(calls[0].vars.forbidden_usage), [
    'auth',
    'cron',
    'net',
    'vault',
  ]);
  assert.throws(
    () =>
      checkRole(() =>
        JSON.stringify({ ...safeRole, forbiddenUsage: ['cron'] }),
      ),
    { code: 'ROLE_UNSAFE', message: /platform schemas: cron/ },
  );
});

test('server version is read from the first output line', () => {
  assert.equal(
    readServerVersionNum(() => '170004\n'),
    '170004',
  );
});

test('a safe backup role passes the role check', () => {
  assert.doesNotThrow(() => checkRole(() => `${JSON.stringify(safeRole)}\n`));
});

test('a writable or superuser role fails the role check', () => {
  const bad = { ...safeRole, super: true, writable: ['stock_items'] };
  assert.throws(() => checkRole(() => JSON.stringify(bad)), {
    code: 'ROLE_UNSAFE',
    message: /SUPERUSER.*stock_items/,
  });
  assert.throws(() => checkRole(() => 'not json'), {
    code: 'ROLE_QUERY_FAILED',
  });
});

test('an empty target passes and a populated one is refused', () => {
  assert.doesNotThrow(() => checkTargetEmpty(() => ''));
  assert.throws(() => checkTargetEmpty(() => 'app\nledger_scratch\n'), {
    code: 'TARGET_NOT_EMPTY',
    message: /app, ledger_scratch/,
  });
});

test('restore prep creates missing extensions and placeholder roles only', () => {
  const calls = [];
  const psql = (call) => {
    calls.push(call);
    if (call.sql.includes('pg_roles')) {
      return 'anon\nauthenticated\npostgres\nservice_role\n';
    }
    if (call.sql.includes('pg_extension')) {
      return 'plpgsql\n';
    }
    return '';
  };
  const plan = prepareRestore({
    metadata: {
      extensions: [{ name: 'btree_gist', schema: 'extensions' }],
      aclRoles: ['anon', 'backup_reader', 'postgres'],
    },
    psql,
  });
  assert.deepEqual(plan.extensions, ['btree_gist']);
  assert.deepEqual(plan.roles, ['backup_reader']);
  const run = calls.at(-1);
  assert.equal(run.singleTransaction, true);
  assert.match(run.sql, /create extension if not exists "btree_gist"/);
  assert.match(run.sql, /create role "backup_reader" nologin/);
});

test('restore prep runs nothing when the target is ready', () => {
  const calls = [];
  prepareRestore({
    metadata: { extensions: [], aclRoles: [] },
    psql: (call) => {
      calls.push(call);
      return '';
    },
  });
  assert.equal(calls.length, 2);
});

test('client version arguments split on the first equals sign', () => {
  assert.deepEqual(
    majorArgs(['170004', 'pg_dump=pg_dump (PostgreSQL) 17.2', 'psql=a=b']),
    {
      serverNum: '170004',
      clientVersions: { pg_dump: 'pg_dump (PostgreSQL) 17.2', psql: 'a=b' },
    },
  );
  assert.throws(() => majorArgs(['170004', 'nonsense']), { code: 'USAGE' });
});

test('an archive from before the checkpoint migration is refused with a clear message', () => {
  const entry = { rows: 0, hash: 'a'.repeat(32) };
  const tables = { 'app.owner': entry, 'app.replay_checkpoints': entry };
  assert.doesNotThrow(() =>
    assertArchiveCurrent({
      metadata: {
        migrationEntries: [
          { version: '2', name: 'replay_checkpoint', hash: 'b'.repeat(32) },
        ],
      },
      tables,
    }),
  );
  // A backup of a restored project whose migration history is not repaired yet.
  assert.doesNotThrow(() =>
    assertArchiveCurrent({ metadata: { migrationEntries: [] }, tables }),
  );
  for (const old of [
    { metadata: {}, tables: { 'app.owner': entry } },
    { metadata: {}, tables: {} },
    { metadata: {} },
    {},
  ]) {
    assert.throws(() => assertArchiveCurrent(old), {
      code: 'ARCHIVE_TOO_OLD',
      message:
        /taken before migration 20261108090000_replay_checkpoint.*take a new backup/i,
    });
  }
});

test('the restore audit passes on no row and fails with the checks and their counts, never a row', () => {
  const calls = [];
  assert.doesNotThrow(() =>
    checkRestoredAccounting((call) => {
      calls.push(call);
      return '\n';
    }),
  );
  assert.match(calls[0].sql, /app\.audit_accounting_state\(\)/);
  assert.match(calls[0].sql, /group by check_name/);
  // No timeout, set in the same psql session before the audit query runs.
  assert.match(calls[0].sql, /^set statement_timeout = 0;\n/);
  assert.ok(
    calls[0].sql.indexOf('set statement_timeout = 0') <
      calls[0].sql.indexOf('audit_accounting_state'),
  );
  assert.equal(calls[0].code, 'RESTORE_AUDIT_QUERY_FAILED');
  assert.doesNotMatch(calls[0].sql, /\bsubject\b|\bexpected\b|\bfound\b/);
  assert.throws(
    () =>
      checkRestoredAccounting(
        () => 'dependent_heads_vs_classes|2\nsettlement_pairs_vs_events|1\n',
      ),
    {
      code: 'RESTORE_AUDIT_FAILED',
      message:
        /3 problem\(s\) in 2 check\(s\): dependent_heads_vs_classes=2, settlement_pairs_vs_events=1.*drop schemas app and ledger_scratch before retrying/,
    },
  );
});

test('every whole-table session of a dump or restore runs without a statement timeout', () => {
  const dir = join(dirname(fileURLToPath(import.meta.url)), 'sql');
  // The dump and manifest session, and the functional checks after a restore.
  assert.match(
    readFileSync(join(dir, 'session.sql'), 'utf8'),
    /^set local statement_timeout = 0;$/m,
  );
  assert.doesNotMatch(
    readFileSync(join(dir, 'session.sql'), 'utf8'),
    /statement_timeout = '/,
  );
  assert.match(
    readFileSync(join(dir, 'functional-checks.sql'), 'utf8'),
    /^set\s+statement_timeout = 0;$/m,
  );
});

test('a manifest that is not JSON is MANIFEST_INVALID, not an internal error', () => {
  assert.deepEqual(parseManifestText('{"tables": {}}'), { tables: {} });
  for (const text of ['', '{', 'not json']) {
    assert.throws(() => parseManifestText(text), { code: 'MANIFEST_INVALID' });
  }
});
