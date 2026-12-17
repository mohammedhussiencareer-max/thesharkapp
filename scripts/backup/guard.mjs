import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { assertRoleSafe, planRestorePrep } from './checks.mjs';
import {
  BackupError,
  FORBIDDEN_USAGE_SCHEMAS,
  READER_EXECUTE_ALLOWLIST,
  SCOPE_SCHEMAS,
  assertMajors,
  checkDumpTarget,
  checkRestoreTarget,
  defaultConfigPath,
  isMain,
  parseDbPort,
  parseProjectId,
  readPinnedMajor,
  runCli,
} from './config.mjs';
import { runPsql, withoutTimeout } from './psql.mjs';

const roleSql = join(
  dirname(fileURLToPath(import.meta.url)),
  'sql',
  'role-check.sql',
);

function rows(output) {
  return String(output)
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean);
}

export function readServerVersionNum(psql = runPsql) {
  const [value] = rows(
    psql({
      sql: "select current_setting('server_version_num');",
      code: 'SERVER_QUERY_FAILED',
    }),
  );
  return value;
}

export function checkRole(psql = runPsql) {
  const output = psql({
    sql: readFileSync(roleSql, 'utf8'),
    vars: {
      forbidden_usage: JSON.stringify(FORBIDDEN_USAGE_SCHEMAS),
      allowed_functions: JSON.stringify(READER_EXECUTE_ALLOWLIST),
    },
    code: 'ROLE_QUERY_FAILED',
  });
  const [line] = rows(output).slice(-1);
  let facts = null;
  try {
    facts = line ? JSON.parse(line) : null;
  } catch {
    throw new BackupError('ROLE_QUERY_FAILED', 'role facts are not valid JSON');
  }
  assertRoleSafe(facts);
}

export function checkTargetEmpty(psql = runPsql) {
  const present = rows(
    psql({
      sql: `select nspname from pg_catalog.pg_namespace where nspname in (${SCOPE_SCHEMAS.map((s) => `'${s}'`).join(', ')}) order by 1;`,
      code: 'TARGET_QUERY_FAILED',
    }),
  );
  if (present.length > 0) {
    throw new BackupError(
      'TARGET_NOT_EMPTY',
      `the target already has schema ${present.join(', ')}; restore only into an empty project`,
    );
  }
}

export function prepareRestore({ metadata, psql = runPsql }) {
  const existingRoles = rows(
    psql({
      sql: 'select rolname from pg_catalog.pg_roles order by 1;',
      code: 'TARGET_QUERY_FAILED',
    }),
  );
  const existingExtensions = rows(
    psql({
      sql: 'select extname from pg_catalog.pg_extension order by 1;',
      code: 'TARGET_QUERY_FAILED',
    }),
  );
  const plan = planRestorePrep({ metadata, existingRoles, existingExtensions });
  if (plan.sql) {
    psql({
      sql: plan.sql,
      singleTransaction: true,
      code: 'RESTORE_PREP_FAILED',
    });
  }
  return plan;
}

// A table of migration 20261108090000_replay_checkpoint, which also adds the
// settlement identity and the audit function. An archive from before it has
// none of these, and the restore audit would have nothing to run. The check
// reads the archived tables and not the migration history: a restored project
// has an empty history until it is repaired, and a backup of it is still good.
export const CHECKPOINT_TABLE = 'app.replay_checkpoints';

export function assertArchiveCurrent(manifest) {
  if (!Object.hasOwn(manifest?.tables ?? {}, CHECKPOINT_TABLE)) {
    throw new BackupError(
      'ARCHIVE_TOO_OLD',
      'this archive was taken before migration 20261108090000_replay_checkpoint, so it has no settlement or checkpoint tables and cannot be audited; it cannot be restored with this release. Take a new backup, or restore it with the release that wrote it',
    );
  }
}

// Runs the accounting audit on the restored database. The manifest compare
// proves the restore copied the backup; it cannot prove the backup was sound.
// A pair total or a cap total that was wrong when the backup was taken matches
// its own manifest, and only this audit finds it. The message names the checks
// and their counts, never a row. The audit reads every ledger table and took
// almost 12 minutes on the 110,000-order benchmark database, so the statement
// runs with no timeout, in the same psql session as the query.
export function checkRestoredAccounting(psql = runPsql) {
  const lines = rows(
    psql({
      sql: withoutTimeout(
        'select check_name || chr(124) || count(*) from app.audit_accounting_state() group by check_name order by check_name;',
      ),
      code: 'RESTORE_AUDIT_QUERY_FAILED',
    }),
  );
  if (lines.length === 0) {
    return;
  }
  const counts = lines.map((line) => {
    const [name, count] = line.split('|');
    return { name, count: Number(count) };
  });
  const total = counts.reduce((sum, entry) => sum + entry.count, 0);
  throw new BackupError(
    'RESTORE_AUDIT_FAILED',
    `the restored accounting state fails its audit (${total} problem(s) in ${counts.length} check(s): ${counts
      .map((entry) => `${entry.name}=${entry.count}`)
      .join(
        ', ',
      )}); the backup already held wrong accounting data, so do not use this restore. The target holds the rejected restore: drop schemas app and ledger_scratch before retrying`,
  );
}

// A manifest that is not JSON is a bad archive, not a program fault.
export function parseManifestText(text) {
  try {
    return JSON.parse(text);
  } catch {
    throw new BackupError('MANIFEST_INVALID', 'the manifest is not valid JSON');
  }
}

function readManifestFile(path) {
  return parseManifestText(readFileSync(path, 'utf8'));
}

export function majorArgs(args) {
  const [serverNum, ...tools] = args;
  const clientVersions = {};
  for (const entry of tools) {
    const split = entry.indexOf('=');
    if (split < 1) {
      throw new BackupError('USAGE', 'client versions are <tool>=<text>');
    }
    clientVersions[entry.slice(0, split)] = entry.slice(split + 1);
  }
  return { serverNum, clientVersions };
}

const USAGE =
  'usage: guard.mjs pinned-major | db-port | project-id | dump-target | restore-target | ' +
  'assert-major <server_version_num> [tool=version text]... | server-version | ' +
  'role-check | target-empty | restore-prep <manifest.json> | archive-current <manifest.json> | restore-audit';

if (isMain(import.meta.url)) {
  runCli(() => {
    const [command, ...rest] = process.argv.slice(2);
    switch (command) {
      case 'pinned-major':
        return String(readPinnedMajor());
      case 'db-port':
        return String(parseDbPort(readFileSync(defaultConfigPath(), 'utf8')));
      case 'project-id':
        return parseProjectId(readFileSync(defaultConfigPath(), 'utf8'));
      case 'dump-target':
        return checkDumpTarget(process.env).enforceRole ? '1' : '0';
      case 'restore-target':
        return checkRestoreTarget(process.env).loopback ? '1' : '0';
      case 'assert-major': {
        const { serverNum, clientVersions } = majorArgs(rest);
        assertMajors({ pinned: readPinnedMajor(), serverNum, clientVersions });
        return '';
      }
      case 'server-version':
        return readServerVersionNum();
      case 'role-check':
        checkRole();
        return '';
      case 'target-empty':
        checkTargetEmpty();
        return '';
      case 'archive-current': {
        if (!rest[0]) {
          throw new BackupError('USAGE', USAGE);
        }
        assertArchiveCurrent(readManifestFile(rest[0]));
        return '';
      }
      case 'restore-audit':
        checkRestoredAccounting();
        return '';
      case 'restore-prep': {
        if (!rest[0]) {
          throw new BackupError('USAGE', USAGE);
        }
        const manifest = readManifestFile(rest[0]);
        if (!manifest.metadata?.ownerUuid) {
          throw new BackupError('MANIFEST_INVALID', 'manifest has no owner');
        }
        const plan = prepareRestore({ metadata: manifest.metadata });
        return `restore prep: ${plan.extensions.length} extension(s), ${plan.roles.length} placeholder role(s)`;
      }
      default:
        throw new BackupError('USAGE', USAGE);
    }
  });
}
