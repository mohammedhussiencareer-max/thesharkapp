// Two real sessions against the local database. No session-level advisory lock
// is used as a stand-in. Each holder sleeps inside the open transaction so the
// waiter has to block on the real function's lock. Synthetic ids only.

import { spawn } from 'node:child_process';

const owner = 'c9e00000-0000-4000-8000-0000000000a1';
const itemA = 'c9e00000-0000-4000-8000-000000000001';
const itemB = 'c9e00000-0000-4000-8000-000000000002';
const itemC = 'c9e00000-0000-4000-8000-000000000003';
const holdMs = 1.2;
const minWaitMs = 700;
let raceShiftOpened = '';
let raceShiftClosed = '';
let workerShiftOpened = '';
let workerShiftClosed = '';

function claims() {
  return `select set_config('request.jwt.claims', jsonb_build_object('sub', '${owner}', 'role', 'authenticated')::text, true);`;
}

function dockerText(args, sql) {
  return new Promise((resolve, reject) => {
    const child = spawn('docker', args, { stdio: ['pipe', 'pipe', 'pipe'] });
    let out = '';
    let err = '';
    child.stdout.on('data', (chunk) => {
      out += chunk;
    });
    child.stderr.on('data', (chunk) => {
      err += chunk;
    });
    child.on('close', (code) => {
      const text = `${out}\n${err}`.trim();
      if (code === 0) resolve(text);
      else reject(new Error(text.slice(0, 1500)));
    });
    if (sql !== undefined) child.stdin.end(sql);
  });
}

async function containerName() {
  if (process.env.E2E_SUPABASE_DB_CONTAINER) {
    return process.env.E2E_SUPABASE_DB_CONTAINER;
  }
  const names = await dockerText(['ps', '--format', '{{.Names}}']);
  const lines = names
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0);
  const found =
    lines.find((line) => line === 'supabase_db_thesharkapp') ??
    (lines.filter((line) => line.startsWith('supabase_db_')).length === 1
      ? lines.find((line) => line.startsWith('supabase_db_'))
      : undefined);
  if (!found)
    throw new Error('the local supabase database container is not running');
  return found;
}

let container = '';

function psql(sql) {
  const started = Date.now();
  return dockerText(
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
    sql,
  ).then(
    (out) => ({ ok: true, out, ms: Date.now() - started }),
    (error) => ({ ok: false, out: error.message, ms: Date.now() - started }),
  );
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// After the activation a count needs a complete sync. These runs read the shift of the
// count. Shortcut: the server gives a 'recent' run no mark; the fixture writes one and
// assumes that the run read every shift that the count needs.
const completeMark = `insert into app.pos_sync_complete_runs (run_id, from_at, started_at, finished_at, history_start)
select r.id, app.pos_sync_history_start(), r.started_at, r.finished_at, app.pos_sync_history_start()
from app.pos_sync_runs r where r.id = :run_id;`;

async function race(holderSql, waiterSql) {
  const holder = psql(holderSql);
  await sleep(300);
  const waiter = await psql(waiterSql);
  return { holder: await holder, waiter };
}

async function raceTwo(holderSql, waiterSql, secondSql, thirdSql) {
  const holder = psql(holderSql);
  await sleep(300);
  const waiter = psql(waiterSql);
  const second = psql(secondSql);
  const third = thirdSql ? psql(thirdSql) : null;
  return {
    holder: await holder,
    waiter: await waiter,
    second: await second,
    third: third ? await third : null,
  };
}

function line(result) {
  const state = result.ok ? 'ok' : 'error';
  return `${state} ${result.ms}ms ${result.out.replace(/\s+/g, ' ').slice(0, 400)}`;
}

const report = [];

function add(
  name,
  holder,
  waiter,
  note,
  expectHolder,
  expectWaiter,
  requireBlock = true,
) {
  const blocked = waiter.ms >= minWaitMs;
  const holderExpected = Array.isArray(expectHolder)
    ? expectHolder
    : [expectHolder];
  const holderOk =
    expectHolder == null
      ? holder.ok
      : holderExpected.some((part) => holder.out.includes(part));
  const expected = Array.isArray(expectWaiter) ? expectWaiter : [expectWaiter];
  const waiterOk =
    expectWaiter == null
      ? waiter.ok
      : expected.some((part) => waiter.out.includes(part));
  report.push({
    name,
    blocked: requireBlock ? blocked : true,
    holderOk,
    waiterOk,
    note,
    holder: line(holder),
    waiter: line(waiter),
  });
  process.stdout.write(
    `\n${name}\n  blocked: ${blocked}\n  block required: ${requireBlock}\n  holder outcome: ${holderOk}\n  waiter outcome: ${waiterOk}\n  ${note}\n  holder: ${line(holder)}\n  waiter: ${line(waiter)}\n`,
  );
}

async function execOk(sql) {
  const result = await psql(sql);
  if (!result.ok) throw new Error(result.out);
  return result.out;
}

function shiftJson(stamp) {
  return JSON.stringify({
    id: 'race-shift',
    opened_at: raceShiftOpened,
    closed_at: raceShiftClosed,
    is_active: false,
    pos_update_time: stamp,
    transactions: [],
  }).replaceAll("'", "''");
}

async function dbClock() {
  return (
    await execOk(
      `select to_char(pg_catalog.clock_timestamp() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');`,
    )
  ).trim();
}

function workerShiftJson(stamp) {
  return JSON.stringify({
    id: 'race-w-shift',
    opened_at: workerShiftOpened,
    closed_at: workerShiftClosed,
    is_active: false,
    pos_update_time: stamp,
    transactions: [],
  }).replaceAll("'", "''");
}

async function waitUntil(at) {
  await execOk(`
select pg_sleep(
  greatest(0, extract(epoch from ('${at}'::timestamptz - pg_catalog.clock_timestamp()))) + 0.1
);
`);
}

// Marks just after every movement so far: a sale, then a count, then a later
// sale, some seconds ahead. A count that names a time ahead of the clock is
// stored at the clock, and the worker leaves an order dated after the clock in
// the queue. So the first sale is due when this returns, which puts it before
// the count, and queueDeductible waits until its sale is due.
async function pinForwardMarks() {
  const line = (
    await execOk(`
select
  to_char((t.base + interval '1 second') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  || '|' ||
  to_char((t.base + interval '5 seconds') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  || '|' ||
  to_char((t.base + interval '10 seconds') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
from (
  select greatest(
    app.restatement_window_start() + interval '1 day',
    coalesce(
      (
        select balance.last_occurred_at
        from app.item_balances balance
        where balance.item_id = '${itemA}'
      ),
      '-infinity'::timestamptz
    ),
    pg_catalog.clock_timestamp()
  ) as base
) t;
`)
  )
    .trim()
    .split('|');
  await waitUntil(line[0]);
  return { early: line[0], mid: line[1], late: line[2] };
}

function movementSql(type, at) {
  const cost = type === 'purchase' ? `, 'unit_cost', 10` : '';
  return `select app.post_movements(jsonb_build_array(jsonb_build_object(
    'item_id', '${itemA}',
    'movement_type', '${type}',
    'occurred_at', '${at}',
    'quantity', 1${cost}
  )));`;
}

function countPayload(requestId, qty, countedAt, raw = false) {
  const at = raw ? countedAt : `'${countedAt}'`;
  return `jsonb_build_object(
    'request_id', '${requestId}',
    'frequency', 'daily',
    'counted_at', ${at},
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', '${itemA}',
      'counted_qty', '${qty}',
      'expected_base_unit', 'kg'
    ))
  )`;
}

function workerSql(orderId, generation, sleep) {
  const args =
    orderId === null
      ? 'gen_random_uuid(), 1'
      : `gen_random_uuid(), 1, '${orderId}', ${generation}`;
  return `
\\set VERBOSITY verbose
begin;
${claims()}
select app.run_accounting_work(${args});
${sleep ? `select pg_sleep(${holdMs});` : ''}
commit;
`;
}

function lossSql(requestId, pct, at, sleep) {
  return `
\\set VERBOSITY verbose
begin;
${claims()}
select app.set_item_loss(
  '${requestId}'::uuid,
  '${itemA}'::uuid,
  ${pct},
  '${at}'::timestamptz,
  null,
  (select app.schedule_token('loss', '${itemA}'::uuid, null)),
  'fixture'
);
${sleep ? `select pg_sleep(${holdMs});` : ''}
commit;
`;
}

async function head() {
  const line = (
    await execOk(`
begin;
${claims()}
select coalesce(app.accounting_next_work() -> 'head' ->> 'order_id', '')
  || '|' ||
  coalesce(app.accounting_next_work() -> 'head' ->> 'work_generation', '');
commit;
`)
  )
    .split(/\r?\n/)
    .map((part) => part.trim())
    .find((part) => part.includes('|'));
  if (!line) throw new Error('the worker queue has no head');
  const [orderId, generation] = line.split('|');
  return { orderId, generation };
}

async function orderFacts(orderId) {
  const row = (
    await execOk(`
select
  (select count(*) from app.accounting_work_events e
    where e.order_id = '${orderId}' and e.processed_at is null)::text
  || '|' ||
  (select count(*) from app.order_cost_state s
    join app.order_cost_applications a on a.id = s.owner_application_id
    where s.order_id = '${orderId}' and a.receipt_kind = 'posting')::text
  || '|' ||
  (select coalesce(failed_at::text, '') from app.accounting_work_state
    where order_id = '${orderId}');
`)
  ).trim();
  const [openEvents, receipts, failedAt] = row.split('|');
  return { openEvents, receipts, failedAt };
}

async function drain() {
  await execOk(`
begin;
${claims()}
do $drain$
declare
  h jsonb;
  v jsonb;
  n integer := 0;
begin
  loop
    h := app.accounting_next_work() -> 'head';
    exit when h is null or coalesce(h ->> 'order_id', '') = '';
    v := app.run_accounting_work(
      gen_random_uuid(),
      1,
      h ->> 'order_id',
      (h ->> 'work_generation')::integer
    );
    n := n + 1;
    if coalesce((v ->> 'failed')::integer, 0) > 0 then
      raise exception 'worker failed %', v;
    end if;
    exit when v ->> 'status' is distinct from 'processed' or n >= 40;
  end loop;
end
$drain$;
commit;
`);
}

async function checkLedger(
  tag,
  orderId,
  requireReceipt = true,
  settle = false,
) {
  const row = (
    await execOk(`
select
  (select on_hand_qty from app.item_balances where item_id = '${itemA}')::text
  || '|' ||
  (select coalesce(sum(quantity), 0) from app.stock_movements where item_id = '${itemA}')::text;
`)
  ).trim();
  const [onHand, summed] = row.split('|');
  const order = orderId ? await orderFacts(orderId) : null;
  process.stdout.write(
    `\n${tag} ledger on_hand=${onHand} movements=${summed}${
      order
        ? ` open_events=${order.openEvents} posting_receipts=${order.receipts} failed=${order.failedAt || 'no'}`
        : ''
    }\n`,
  );
  if (onHand !== summed) {
    throw new Error(`${tag}: balance ${onHand} != movements ${summed}`);
  }
  if (order && order.failedAt) {
    throw new Error(`${tag}: ${orderId} failed at ${order.failedAt}`);
  }
  if (order && settle && order.openEvents !== '0') {
    throw new Error(
      `${tag}: ${orderId} still has ${order.openEvents} open events`,
    );
  }
  if (order && requireReceipt && order.receipts === '0') {
    throw new Error(`${tag}: ${orderId} has no posting receipt`);
  }
}

async function queueDeductible(orderId, at) {
  await execOk(`
begin;
${claims()}
insert into app.pos_orders (
  id, shift_id, status, order_type, ordered_at, subtotal, discount, tax,
  service_tax, delivery_fee, total, pos_update_time, content_hash, missing_from_pos
) values (
  '${orderId}', 'race-w-shift', 'complete', 'hall-race', ${at},
  0, 0, 0, 0, 0, 0, ${at}, rpad(md5('${orderId}'), 64, 'a'), false
);
insert into app.pos_order_lines (
  order_id, line_id, item_id, item_name, quantity, options, line_total
) values (
  '${orderId}', 'l1', 'race-pos', 'x', 1, '[]'::jsonb, 0
);
select app.append_pos_cost_input('${orderId}', null, 'sync');
commit;
`);
  // `at` is the SQL literal of the time.
  await waitUntil(at.slice(1, -1));
  const queued = await head();
  if (queued.orderId !== orderId || !queued.generation) {
    throw new Error(
      `expected ${orderId} at the head, got ${queued.orderId}|${queued.generation}`,
    );
  }
  return queued;
}

async function countedTarget() {
  const text = (
    await execOk(`
select trim_scale(on_hand_qty - 2)::text
from app.item_balances
where item_id = '${itemA}';
`)
  ).trim();
  if (!text || text.startsWith('-')) {
    throw new Error(`counted target is not usable: ${text}`);
  }
  return text;
}

function workerSkipped(result) {
  const out = result?.out ?? '';
  return (
    !result?.ok ||
    out.includes('"status": "busy"') ||
    out.includes('"status": "sync_running"')
  );
}

async function retryDeduction(result, orderId, generation) {
  const out = result?.out ?? '';
  if (out.includes('"status": "stale"')) {
    throw new Error(`worker missed ${orderId}: ${out.slice(0, 400)}`);
  }
  if (!workerSkipped(result)) return;
  const again = await execOk(workerSql(orderId, generation, false));
  if (!again.includes('"status": "processed"')) {
    throw new Error(
      `worker retry did not deduct ${orderId}: ${again.slice(0, 400)}`,
    );
  }
}

async function assertCountRace(tag, orderId, requestId, counted) {
  await checkLedger(tag, orderId, true, true);
  const facts = (
    await execOk(`
select
  (select trim_scale(coalesce(sum(sm.quantity), 0))::text
    from app.stock_movements sm
    join app.order_cost_movement_links l on l.movement_id = sm.id
    where l.order_id = '${orderId}' and sm.movement_type = 'sale')
  || '|' ||
  (select count(*)::text from app.stock_count_postings p
    join app.stock_counts c on c.id = p.count_id
    where c.request_id = '${requestId}'::uuid)
  || '|' ||
  (select (on_hand_qty = '${counted}'::numeric)::text
    from app.item_balances where item_id = '${itemA}')
  || '|' ||
  (select trim_scale(on_hand_qty)::text
    from app.item_balances where item_id = '${itemA}');
`)
  ).trim();
  const [sold, postings, matches, onHand] = facts.split('|');
  process.stdout.write(
    `\n${tag} sale_qty=${sold} count_postings=${postings} on_hand=${onHand} expected=${counted}\n`,
  );
  if (sold !== '-1') {
    throw new Error(`${tag}: ${orderId} sale quantity ${sold}`);
  }
  if (postings === '0') {
    throw new Error(`${tag}: count ${requestId} has no posting receipt`);
  }
  if (matches !== 'true') {
    throw new Error(`${tag}: on_hand ${onHand} != counted ${counted}`);
  }
}

async function main() {
  container = await containerName();
  // Derive every fixture timestamp from the database clock so the script does
  // not depend on the calendar day on which it runs. Anchoring 15 days before
  // Cairo midnight keeps the opening stock, purchases, dated losses, and early
  // worker shift comfortably inside the 35-day restatement window (even across
  // Cairo midnight or DST transitions) and strictly before today's timeline.
  const baseLine = (
    await execOk(`
select
  to_char((base + interval '8 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '1 day 8 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '1 day 9 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '1 day 10 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '5 days') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '6 days') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 8 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 20 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 10 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 11 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 12 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 21 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  || '|' ||
  to_char((base + interval '9 days 22 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
from (
  select (
    (date_trunc('day', pg_catalog.clock_timestamp() at time zone 'Africa/Cairo') - interval '15 days')
    at time zone 'Africa/Cairo'
  ) as base
) t;
`)
  )
    .trim()
    .split('|');
  const [
    openingAAt,
    openingBAt,
    sale1At,
    purchase1At,
    sale2At,
    loss1At,
    loss2At,
    wShiftOpen,
    wShiftClose,
    wOrder1At,
    wOrder2At,
    wDecisionAt,
    wShiftUpdate1,
    wShiftUpdate2,
  ] = baseLine;
  workerShiftOpened = wShiftOpen;
  workerShiftClosed = wShiftClose;
  await execOk(`
\\set VERBOSITY verbose
begin;
insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password,
  email_confirmed_at, confirmation_token, recovery_token,
  email_change_token_new, email_change
) values (
  '00000000-0000-0000-0000-000000000000', '${owner}',
  'authenticated', 'authenticated', 'owner-race@theshark.test', '',
  '2026-01-01 00:00:00+00', '', '', '', ''
) on conflict (id) do nothing;
insert into app.owner (user_id) values ('${owner}')
on conflict (id) do update set user_id = excluded.user_id;
create or replace function app.accounting_scaling_ready() returns boolean
language sql stable security definer set search_path = '' as $$ select true; $$;
${claims()}
insert into app.stock_items (id, name, kind, base_unit, count_frequency)
values ('${itemA}', 'race fish a', 'seafood', 'kg', 'daily');
select app.record_opening_stock(
  '${openingAAt}',
  jsonb_build_array(jsonb_build_object(
    'item_id', '${itemA}', 'quantity', '20', 'unit', 'kg',
    'unit_cost', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'
  )),
  'c9e00000-0000-4000-8000-000000000101'
);
commit;
`);
  const tokenA = (await execOk(`select app.opening_manifest_token();`)).trim();

  const insertHolds = await race(
    `
\\set VERBOSITY verbose
begin;
insert into app.stock_items (id, name, kind, base_unit, count_frequency)
values ('${itemB}', 'race fish b', 'seafood', 'kg', 'daily');
select pg_sleep(${holdMs});
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.activate_inventory(
  'c9e00000-0000-4000-8000-000000000011',
  '${tokenA}',
  '{}'::uuid[]
);
commit;
`,
  );
  add(
    'catalog insert holds, activate waits',
    insertHolds.holder,
    insertHolds.waiter,
    'activate should wait, then refuse the stale token with 40001',
    null,
    'opening manifest changed',
  );

  await execOk(`
begin;
${claims()}
select app.record_opening_stock(
  '${openingBAt}',
  jsonb_build_array(jsonb_build_object(
    'item_id', '${itemB}', 'quantity', '5', 'unit', 'kg',
    'unit_cost', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'
  )),
  'c9e00000-0000-4000-8000-000000000102'
);
commit;
`);
  // Activation needs a good period sync that began after the opening stock.
  await execOk(`
begin;
${claims()}
select (app.start_pos_sync_period(gen_random_uuid()) ->> 'run_id')::bigint as run_id \\gset
select app.ingest_pos_sync_page(:run_id, '[]'::jsonb, '[]'::jsonb);
select app.apply_pos_sync_scope(:run_id, app.pos_sync_disappeared_orders(:run_id), '{}'::text[]);
select app.finish_pos_sync_period(:run_id, 'ok', '{}'::jsonb, null);
commit;
`);
  const tokenAB = (await execOk(`select app.opening_manifest_token();`)).trim();

  const activateHolds = await raceTwo(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.activate_inventory(
  'c9e00000-0000-4000-8000-000000000012',
  '${tokenAB}',
  '{}'::uuid[]
);
select pg_sleep(${holdMs});
commit;
`,
    `
\\set VERBOSITY verbose
begin;
insert into app.stock_items (id, name, kind, base_unit, count_frequency)
values ('${itemC}', 'race fish c', 'seafood', 'kg', 'daily');
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
${movementSql('sale', sale1At)}
commit;
`,
  );
  add(
    'activate holds, catalog insert waits',
    activateHolds.holder,
    activateHolds.waiter,
    'the insert should wait, then commit after activation',
    '"activated": true',
    null,
  );
  add(
    'activate holds, sync start waits',
    activateHolds.holder,
    activateHolds.second,
    'the sync should wait for SHARE on pos_sync_runs, then finish',
    '"activated": true',
    null,
  );
  add(
    'activate holds, sale waits',
    activateHolds.holder,
    activateHolds.third,
    'the sale waits for the ledger lock, then activation commits and the sale is refused',
    '"activated": true',
    'disallowed movement_type in post_movements: sale',
  );

  const purchaseHolds = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
${movementSql('purchase', purchase1At)}
select pg_sleep(${holdMs});
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
${movementSql('sale', sale2At)}
commit;
`,
  );
  add(
    'purchase holds, sale waits',
    purchaseHolds.holder,
    purchaseHolds.waiter,
    'the sale waits on another ledger write after activation has committed, then is refused',
    null,
    'disallowed movement_type in post_movements: sale',
  );
  const sales = (
    await execOk(
      `select count(*) from app.stock_movements where item_id = '${itemA}' and movement_type = 'sale';`,
    )
  ).trim();
  if (sales !== '0') throw new Error(`a public sale was stored: ${sales}`);

  const tokenNow = (
    await execOk(`select app.opening_manifest_token();`)
  ).trim();

  const syncHolds = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select pg_sleep(${holdMs});
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.activate_inventory(
  'c9e00000-0000-4000-8000-000000000014',
  '${tokenNow}',
  '{}'::uuid[]
);
commit;
`,
  );
  add(
    'sync holds, activate waits',
    syncHolds.holder,
    syncHolds.waiter,
    'activate should wait on SHARE, then refuse because inventory is already activated',
    null,
    'inventory is already activated',
  );

  const timeline = (
    await execOk(`
select
  to_char((t.base - interval '6 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  || '|' ||
  to_char((t.base - interval '1 second') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  || '|' ||
  to_char((t.base + interval '2 seconds') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  || '|' ||
  to_char((t.base + interval '2 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  || '|' ||
  to_char((t.base + interval '3 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
from (
  select greatest(
    app.restatement_window_start() + interval '1 day',
    coalesce(
      (
        select balance.last_occurred_at
        from app.item_balances balance
        where balance.item_id = '${itemA}'
      ),
      '-infinity'::timestamptz
    ),
    pg_catalog.clock_timestamp()
  ) as base
) t;
`)
  )
    .trim()
    .split('|');
  const [shiftOpen, shiftClose, purchasedAt, countAt1, countAt2] = timeline;
  raceShiftOpened = shiftOpen;
  raceShiftClosed = shiftClose;

  await execOk(`
begin;
${claims()}
${movementSql('purchase', purchasedAt)}
insert into app.pos_shifts (id, opened_at, closed_at, is_active, pos_update_time)
values (
  'race-shift',
  '${shiftOpen}',
  '${shiftClose}',
  false,
  '${shiftClose}'
);
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000021', '19', countAt1)});
commit;
`);
  await execOk(`
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array('${shiftJson(await dbClock())}'::jsonb),
  '[]'::jsonb,
  '{"shift_ids":["race-shift"]}'::jsonb
);
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`);

  const countHolds = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000021', '19', countAt1)});
select pg_sleep(${holdMs});
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array('${shiftJson(await dbClock())}'::jsonb),
  '[]'::jsonb,
  '{"shift_ids":["race-shift"]}'::jsonb
);
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`,
  );
  add(
    'record_count posting holds, ingest waits',
    countHolds.holder,
    countHolds.waiter,
    'the posting call holds SHARE on pos_shifts; ingest should wait, then finish',
    '"status": "posted"',
    '"shifts_upserted": 1',
  );

  await execOk(`
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000022', '18', countAt2)});
commit;
`);
  await execOk(`
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array('${shiftJson(await dbClock())}'::jsonb),
  '[]'::jsonb,
  '{"shift_ids":["race-shift"]}'::jsonb
);
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`);

  const ingestHolds = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array('${shiftJson(await dbClock())}'::jsonb),
  '[]'::jsonb,
  '{"shift_ids":["race-shift"]}'::jsonb
);
select pg_sleep(${holdMs});
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`,
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000022', '18', countAt2)});
commit;
`,
  );
  add(
    'ingest holds, record_count posting waits',
    ingestHolds.holder,
    ingestHolds.waiter,
    'record_count should wait on SHARE, then post the non-zero count',
    '"shifts_upserted": 1',
    '"status": "posted"',
  );

  await execOk(`
begin;
${claims()}
select app.set_item_loss(
  'c9e00000-0000-4000-8000-000000000201'::uuid,
  '${itemA}'::uuid,
  0,
  '2020-01-01 00:00:00+00',
  null,
  (select app.schedule_token('loss', '${itemA}'::uuid, null)),
  'fixture'
);
select app.set_pos_option_policy(
  md5('opt|race-pos')::uuid, 'race-pos', '["none"]'::jsonb,
  '2020-01-01 00:00:00+00', null, 'none_expected',
  (select app.pos_base_schedule('race-pos', '["none"]'::jsonb) ->> 'token'),
  'fixture'
);
select app.set_base_packaging(
  md5('bpk|race-pos')::uuid, 'race-pos', '["none"]'::jsonb,
  '2020-01-01 00:00:00+00', null, '{"none": true}'::jsonb,
  (select app.packaging_base_schedule('race-pos', '["none"]'::jsonb) ->> 'token'),
  'fixture'
);
select app.set_pos_base_mapping(
  md5('map|race-pos')::uuid, 'race-pos', '["none"]'::jsonb,
  '2020-01-01 00:00:00+00', null,
  jsonb_build_object('stock_item_id', '${itemA}', 'quantity_per_basis', '1', 'unit', 'kg'),
  (select app.pos_base_schedule('race-pos', '["none"]'::jsonb) ->> 'token'),
  'fixture'
);
select app.set_order_type_packaging(
  md5('ot|race')::uuid, 'hall-race', '2020-01-01 00:00:00+00', null,
  '{"none": true}'::jsonb,
  (select app.packaging_order_type_schedule('hall-race') ->> 'token'),
  'fixture'
);
update app.accounting_rederive_spans
set completed_at = pg_catalog.clock_timestamp()
where completed_at is null;
insert into app.pos_shifts (id, opened_at, closed_at, is_active, pos_update_time)
values (
  'race-w-shift',
  '${workerShiftOpened}',
  '${workerShiftClosed}',
  false,
  '${workerShiftClosed}'
);
insert into app.pos_orders (
  id, shift_id, status, order_type, ordered_at, subtotal, discount, tax,
  service_tax, delivery_fee, total, pos_update_time, content_hash, missing_from_pos
) values
  ('race-w1', 'race-w-shift', 'complete', 'hall-race', '${wOrder1At}', 0, 0, 0, 0, 0, 0, '${wOrder1At}', rpad(md5('race-w1'), 64, 'a'), false),
  ('race-w2', 'race-w-shift', 'complete', 'hall-race', '${wOrder2At}', 0, 0, 0, 0, 0, 0, '${wOrder2At}', rpad(md5('race-w2'), 64, 'a'), false),
  ('race-d1', 'race-w-shift', 'canceled', 'hall-race', '${wDecisionAt}', 0, 0, 0, 0, 0, 0, '${wDecisionAt}', rpad(md5('race-d1'), 64, 'c'), false);
insert into app.pos_order_lines (
  order_id, line_id, item_id, item_name, quantity, options, line_total
) values
  ('race-w1', 'l1', 'race-pos', 'x', 1, '[]'::jsonb, 0),
  ('race-w2', 'l1', 'race-pos', 'x', 1, '[]'::jsonb, 0),
  ('race-d1', 'l1', 'race-pos', 'x', 1, '[]'::jsonb, 0);
select app.append_pos_cost_input('race-w1', null, 'sync');
select app.append_pos_cost_input('race-w2', null, 'sync');
select app.append_pos_cost_input('race-d1', null, 'sync');
commit;
`);

  const firstHead = await head();
  if (firstHead.orderId !== 'race-w1') {
    throw new Error(`expected race-w1 at the head, got ${firstHead.orderId}`);
  }
  const workerHoldsIngest = await race(
    workerSql(firstHead.orderId, firstHead.generation, true),
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array('${workerShiftJson(wShiftUpdate1)}'::jsonb),
  '[]'::jsonb,
  '{"shift_ids":["race-w-shift"]}'::jsonb
);
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`,
  );
  add(
    'worker holds, ingest waits',
    workerHoldsIngest.holder,
    workerHoldsIngest.waiter,
    'ingest waits for the worker lock, then finishes',
    '"status": "processed"',
    '"shifts_upserted": 1',
  );
  await checkLedger('worker holds, ingest waits', 'race-w1');

  const secondHead = await head();
  if (!secondHead.orderId || !secondHead.generation) {
    throw new Error(
      `the reverse worker race has no queued order: ${secondHead.orderId}`,
    );
  }
  const ingestHoldsWorker = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array('${workerShiftJson(wShiftUpdate2)}'::jsonb),
  '[]'::jsonb,
  '{"shift_ids":["race-w-shift"]}'::jsonb
);
select pg_sleep(${holdMs});
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`,
    workerSql(secondHead.orderId, secondHead.generation, false),
  );
  add(
    'ingest holds, worker waits',
    ingestHoldsWorker.holder,
    ingestHoldsWorker.waiter,
    'the worker does not wait out the lock; it returns busy or sync_running',
    '"shifts_upserted": 1',
    ['"status": "busy"', '"status": "sync_running"'],
    false,
  );
  if (!ingestHoldsWorker.waiter.ok) {
    await execOk(workerSql(secondHead.orderId, secondHead.generation, false));
  }
  await checkLedger('ingest holds, worker waits', secondHead.orderId);

  await drain();
  const countedFirst = await countedTarget();
  const firstMarks = await pinForwardMarks();
  const saleAtFirst = firstMarks.early;
  const countedAtFirst = firstMarks.mid;
  await execOk(`
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000025', countedFirst, countedAtFirst)});
commit;
`);
  const stampFirst = await dbClock();
  await execOk(`
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array(
    '${shiftJson(stampFirst)}'::jsonb,
    '${workerShiftJson(stampFirst)}'::jsonb
  ),
  '[]'::jsonb,
  '{"shift_ids":["race-shift","race-w-shift"]}'::jsonb
);
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`);
  const countOrder = await queueDeductible('race-c1', `'${saleAtFirst}'`);
  const workerHoldsCount = await race(
    workerSql(countOrder.orderId, countOrder.generation, true),
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000025', countedFirst, countedAtFirst)});
commit;
`,
  );
  add(
    'worker holds, record_count posting waits',
    workerHoldsCount.holder,
    workerHoldsCount.waiter,
    'the worker deducts the bound order, then the count posts',
    '"status": "processed"',
    '"status": "posted"',
  );
  await assertCountRace(
    'worker holds, record_count posting waits',
    countOrder.orderId,
    'c9e00000-0000-4000-8000-000000000025',
    countedFirst,
  );

  await drain();
  const countedSecond = await countedTarget();
  const secondMarks = await pinForwardMarks();
  const countedAtSecond = secondMarks.mid;
  const saleAtSecond = secondMarks.late;
  await execOk(`
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000026', countedSecond, countedAtSecond)});
commit;
`);
  const stampSecond = await dbClock();
  await execOk(`
begin;
${claims()}
select app.start_pos_sync_run('recent') as run_id \\gset
select app.ingest_pos_batch(
  :run_id,
  jsonb_build_array(
    '${shiftJson(stampSecond)}'::jsonb,
    '${workerShiftJson(stampSecond)}'::jsonb
  ),
  '[]'::jsonb,
  '{"shift_ids":["race-shift","race-w-shift"]}'::jsonb
);
select app.finish_pos_sync_run(:run_id, 'ok', '{}'::jsonb, '');
${completeMark}
commit;
`);
  await drain();
  const reverseOrder = await queueDeductible('race-c2', `'${saleAtSecond}'`);
  const countHoldsWorker = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.record_count(${countPayload('c9e00000-0000-4000-8000-000000000026', countedSecond, countedAtSecond)});
select pg_sleep(${holdMs});
commit;
`,
    workerSql(reverseOrder.orderId, reverseOrder.generation, false),
  );
  add(
    'record_count posting holds, worker waits',
    countHoldsWorker.holder,
    countHoldsWorker.waiter,
    'the bound worker returns busy while the count holds the ledger lock',
    '"status": "posted"',
    ['"status": "busy"', '"status": "sync_running"'],
    false,
  );
  await retryDeduction(
    countHoldsWorker.waiter,
    reverseOrder.orderId,
    reverseOrder.generation,
  );
  const countedAfterReverseSale = (
    await execOk(`select trim_scale('${countedSecond}'::numeric - 1)::text;`)
  ).trim();
  await assertCountRace(
    'record_count posting holds, worker waits',
    reverseOrder.orderId,
    'c9e00000-0000-4000-8000-000000000026',
    countedAfterReverseSale,
  );

  const lossHoldsWorker = await race(
    lossSql('c9e00000-0000-4000-8000-000000000202', '0.01', loss1At, true),
    workerSql(null, null, false),
  );
  add(
    'dated loss holds, worker waits',
    lossHoldsWorker.holder,
    lossHoldsWorker.waiter,
    'the dated loss opens a rederive span and the worker returns busy',
    null,
    ['"status": "busy"', '"status": "sync_running"'],
    false,
  );
  await execOk(workerSql(null, null, false));
  await checkLedger('dated loss holds, worker waits');

  const workerHoldsLoss = await race(
    workerSql(null, null, true),
    lossSql('c9e00000-0000-4000-8000-000000000203', '0', loss2At, false),
  );
  add(
    'worker holds, dated loss waits',
    workerHoldsLoss.holder,
    workerHoldsLoss.waiter,
    'the dated loss waits for the worker lock, then opens its span',
    ['"status": "processed"', '"status": "empty"'],
    null,
  );
  await execOk(workerSql(null, null, false));
  await checkLedger('worker holds, dated loss waits');

  await drain();
  await checkLedger('queue drained before decisions', 'race-w1', true, true);
  await checkLedger('queue drained before decisions', 'race-w2', true, true);
  const decision = (
    await execOk(`
select coalesce(token, '') || '|' || is_open::text
from app.order_disposition_state
where order_id = 'race-d1';
`)
  ).trim();
  const [decisionToken, decisionOpen] = decision.split('|');
  if (decisionOpen !== 'true' || !decisionToken) {
    throw new Error(`race-d1 is not an open decision: ${decision}`);
  }
  const dispositionHolds = await race(
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.set_order_disposition(
  'c9e00000-0000-4000-8000-000000000301'::uuid,
  'race-d1',
  'not_made',
  '${decisionToken}',
  'race decision',
  null
);
select pg_sleep(${holdMs});
commit;
`,
    workerSql(null, null, false),
  );
  add(
    'disposition holds, worker waits',
    dispositionHolds.holder,
    dispositionHolds.waiter,
    'the decision holds the ledger lock and the worker returns busy',
    null,
    ['"status": "busy"', '"status": "sync_running"'],
    false,
  );
  await checkLedger('disposition holds, worker waits', 'race-d1', false);

  const nextDecision = (
    await execOk(`
select coalesce(token, '') || '|' || is_open::text
from app.order_disposition_state
where order_id = 'race-d1';
`)
  ).trim();
  const [nextToken, nextOpen] = nextDecision.split('|');
  if (nextOpen !== 'true' || !nextToken) {
    throw new Error(
      `race-d1 closed before the reverse decision race: ${nextDecision}`,
    );
  }
  const workerHoldsDisposition = await race(
    workerSql(null, null, true),
    `
\\set VERBOSITY verbose
begin;
${claims()}
select app.set_order_disposition(
  'c9e00000-0000-4000-8000-000000000302'::uuid,
  'race-d1',
  'made',
  '${nextToken}',
  'race decision',
  null
);
commit;
`,
  );
  add(
    'worker holds, disposition waits',
    workerHoldsDisposition.holder,
    workerHoldsDisposition.waiter,
    'the decision waits for the worker lock, then records',
    ['"status": "processed"', '"status": "empty"'],
    null,
  );
  await checkLedger('worker holds, disposition waits', 'race-d1');

  const failed = report.filter(
    (row) => !row.blocked || !row.holderOk || !row.waiterOk,
  );
  if (failed.length > 0) process.exitCode = 1;
}

main().catch((error) => {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
});
