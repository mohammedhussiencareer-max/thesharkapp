// Two real sessions against one local database, for the period sync. Each
// holder sleeps inside its open transaction so the waiter has to block on the
// real lock. Synthetic ids only. The container must be named in
// E2E_SUPABASE_DB_CONTAINER: this script never guesses one, because another job
// may be using a different local database. It commits rows, so reset the
// database afterwards (pnpm db:reset).

import { spawn } from 'node:child_process';

const container = process.env.E2E_SUPABASE_DB_CONTAINER;
if (!container) {
  console.error('Set E2E_SUPABASE_DB_CONTAINER to the database container.');
  process.exit(2);
}

const claims =
  'select set_config(\'request.jwt.claims\', \'{"role":"service_role"}\', true);';
const id = (n) => `5c000000-0000-4000-8000-${String(n).padStart(12, '0')}`;

function psql(sql) {
  const started = Date.now();
  return new Promise((resolve) => {
    const child = spawn(
      'docker',
      [
        'exec',
        '-i',
        '-e',
        'PGCLIENTENCODING=UTF8',
        container,
        'psql',
        '-U',
        'postgres',
        '-d',
        'postgres',
        '-v',
        'ON_ERROR_STOP=1',
        '-X',
        '-q',
        '-A',
        '-t',
      ],
      { stdio: ['pipe', 'pipe', 'pipe'] },
    );
    let out = '';
    child.stdout.on('data', (c) => (out += c));
    child.stderr.on('data', (c) => (out += c));
    child.on('close', (code) =>
      resolve({ ok: code === 0, out: out.trim(), ms: Date.now() - started }),
    );
    child.stdin.end(sql);
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const results = [];

function check(name, condition, detail) {
  results.push({ name, ok: Boolean(condition), detail });
}

async function reset() {
  // lapse nothing: simply fail and remove every run of this script
  const r = await psql(`
    delete from app.pos_sync_run_orders where run_id in (select id from app.pos_sync_runs where mode in ('period','period_full'));
    delete from app.pos_shifts where id like 'race-%';
    delete from app.pos_sync_runs where mode in ('period','period_full');
  `);
  if (!r.ok) throw new Error(`cleanup failed: ${r.out}`);
}

async function main() {
  await reset();

  // 1. Two starts at once with different ids: one run, the other is refused.
  {
    const holder = psql(
      `begin; ${claims} select (app.start_pos_sync_period('${id(1)}', false)) ->> 'run_id'; select pg_sleep(1.2); commit;`,
    );
    await sleep(300);
    const waiter = await psql(
      `begin; ${claims} select app.start_pos_sync_period('${id(2)}', false); commit;`,
    );
    const h = await holder;
    check('two starts: holder wins', h.ok && /^\d+$/m.test(h.out), h.out);
    check(
      'two starts: waiter waits, then is refused with 55P03',
      !waiter.ok &&
        /another POS sync is running/.test(waiter.out) &&
        waiter.ms > 700,
      `${waiter.ms}ms ${waiter.out}`,
    );
    const n = await psql(
      `select count(*) from app.pos_sync_runs where mode = 'period' and status = 'running';`,
    );
    check('two starts: exactly one running run', n.out === '1', n.out);
  }

  // 2. The same start id from two sessions: both get the same run.
  {
    await reset();
    const holder = psql(
      `begin; ${claims} select (app.start_pos_sync_period('${id(3)}', false)) ->> 'run_id'; select pg_sleep(1.2); commit;`,
    );
    await sleep(300);
    const waiter = await psql(
      `begin; ${claims} select (app.start_pos_sync_period('${id(3)}', false)) ->> 'run_id'; commit;`,
    );
    const h = await holder;
    const first = h.out.split('\n').find((l) => /^\d+$/.test(l.trim()));
    check(
      'same start id twice at once: the same run',
      h.ok &&
        waiter.ok &&
        first &&
        waiter.out.split('\n').includes(first.trim()),
      `${h.out} / ${waiter.out}`,
    );
  }

  // 3. Takeover at once from two sessions: one takes over, one is refused.
  {
    await reset();
    await psql(
      `begin; ${claims} select app.start_pos_sync_period('${id(4)}', false); update app.pos_sync_runs set lease_until = now() - interval '1 minute' where client_start_id = '${id(4)}'; commit;`,
    );
    const holder = psql(
      `begin; ${claims} select (app.start_pos_sync_period('${id(5)}', false)) ->> 'run_id'; select pg_sleep(1.2); commit;`,
    );
    await sleep(300);
    const waiter = await psql(
      `begin; ${claims} select app.start_pos_sync_period('${id(6)}', false); commit;`,
    );
    const h = await holder;
    const abandoned = await psql(
      `select count(*) from app.pos_sync_runs where error = 'abandoned';`,
    );
    check('takeover race: one session takes over', h.ok, h.out);
    check(
      'takeover race: the other is refused',
      !waiter.ok && /another POS sync is running/.test(waiter.out),
      waiter.out,
    );
    check(
      'takeover race: abandoned once',
      abandoned.out === '1',
      abandoned.out,
    );
  }

  // 4. A page that is already writing when the takeover arrives finishes first;
  // a page that arrives while the takeover holds the run is refused.
  {
    await reset();
    const started = await psql(
      `begin; ${claims} select (app.start_pos_sync_period('${id(7)}', false)) ->> 'run_id'; update app.pos_sync_runs set lease_until = now() - interval '1 minute' where client_start_id = '${id(7)}'; commit;`,
    );
    const run = started.out
      .split('\n')
      .find((l) => /^\d+$/.test(l.trim()))
      ?.trim();
    const page = `select app.ingest_pos_sync_page(${run}, jsonb_build_array(jsonb_build_object('id','race-shift','opened_at', now(), 'closed_at', null, 'is_active', true, 'pos_update_time', now(), 'transactions', '[]'::jsonb)), '[]'::jsonb);`;
    const taker = psql(
      `begin; ${claims} select app.start_pos_sync_period('${id(8)}', false); select pg_sleep(1.2); commit;`,
    );
    await sleep(300);
    const late = await psql(`begin; ${claims} ${page} commit;`);
    await taker;
    const stored = await psql(
      `select count(*) from app.pos_shifts where id = 'race-shift';`,
    );
    check(
      'late page racing with the takeover is refused',
      !late.ok && /pos_sync_run is not running/.test(late.out) && late.ms > 700,
      `${late.ms}ms ${late.out}`,
    );
    check('late page wrote nothing', stored.out === '0', stored.out);
  }

  await reset();
}

try {
  await main();
} catch (error) {
  console.error(error.message);
  process.exit(1);
}

let failed = 0;
for (const r of results) {
  if (!r.ok) failed += 1;
  console.log(
    `${r.ok ? 'ok' : 'FAIL'} - ${r.name}${r.ok ? '' : ` :: ${r.detail}`}`,
  );
}
console.log(failed === 0 ? 'all races ok' : `${failed} race checks failed`);
process.exit(failed === 0 ? 0 : 1);
