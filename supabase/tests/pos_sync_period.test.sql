begin;

select
  no_plan ();

-- Synthetic ids only. No POS documents, no customer data, no description.
--
-- The tests run as the database owner with a service_role claim, so that
-- app.assert_pos_write_allowed passes and the tests can move the sync clock
-- (app.pos_sync_clock) and poke rows the way the older POS tests do. Real roles
-- are used for the privilege checks. Virtual time is in 2040, after the real
-- clock, because ingest_pos_batch stamps last_synced_at with the real now() and
-- marks an order missing only when that is earlier than the start of the run.
select
  set_config(
    'request.jwt.claims',
    '{"role":"service_role"}',
    true
  );

create temp table t_json (k text primary key, v jsonb);

create temp table t_n (k text primary key, n bigint);

create temp table t_s (k text primary key, s text);

create function pg_temp.pin (p timestamptz) returns void language sql as $$
  update app.pos_sync_clock set pinned_at = p;
$$;

create function pg_temp.cid (p_n int) returns uuid language sql as $$
  select ('5a000000-0000-4000-8000-' || lpad(p_n::text, 12, '0'))::uuid;
$$;

-- start, remember the reply under a key, return the run id
create function pg_temp.st (
  p_key text,
  p_cid int,
  p_full boolean default false
) returns bigint language plpgsql as $$
declare
  v_reply jsonb;
begin
  v_reply := app.start_pos_sync_period (pg_temp.cid (p_cid), p_full);

  insert into
    t_json (k, v)
  values
    (p_key, v_reply)
  on conflict (k) do update
  set
    v = excluded.v;

  return (v_reply ->> 'run_id')::bigint;
end;
$$;

create function pg_temp.sh (
  p_id text,
  p_opened timestamptz,
  p_closed timestamptz,
  p_active boolean,
  p_txs jsonb default '[]'::jsonb,
  p_upd timestamptz default null
) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', p_id,
      'opened_at', p_opened,
      'closed_at', p_closed,
      'is_active', p_active,
      'pos_update_time', coalesce(p_upd, p_closed, p_opened),
      'transactions', p_txs
    );
$$;

create function pg_temp.tx (
  p_id text,
  p_order text,
  p_amount numeric,
  p_at timestamptz
) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'tx_id', p_id,
      'order_id', p_order,
      'tx_type', 3,
      'amount', p_amount,
      'occurred_at', p_at
    );
$$;

create function pg_temp.od (
  p_id text,
  p_shift text,
  p_at timestamptz,
  p_v int default 1,
  p_total numeric default 10
) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', p_id,
      'order_number', 1,
      'shift_id', p_shift,
      'status', 'complete',
      'order_type', 'takeaway',
      'payment_type', 'cash',
      'ordered_at', p_at,
      'subtotal', p_total,
      'discount', 0,
      'tax', 0,
      'service_tax', 0,
      'delivery_fee', 0,
      'total', p_total,
      'pos_update_time', timestamptz '2040-01-01T00:00:00Z' + make_interval(mins => p_v),
      'content_hash', md5(p_id || ':' || p_v::text || ':' || p_total::text) || md5(p_v::text || p_id),
      'lines', jsonb_build_array(
        jsonb_build_object(
          'line_id', 'l1',
          'item_id', 'item-sync-a',
          'quantity', 1,
          'unit_price', p_total,
          'options', '[]'::jsonb
        )
      )
    );
$$;

-- A digest of everything the sync touches, without the lease (a page moves it).
create function pg_temp.snap () returns text language sql as $$
  select
    md5(
      concat_ws(
        '|',
        (select coalesce(jsonb_agg(to_jsonb(x) - 'lease_until' order by x.id), '[]') from app.pos_sync_runs x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from app.pos_orders x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.order_id, x.line_id), '[]') from app.pos_order_lines x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from app.pos_shifts x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.shift_id, x.tx_id), '[]') from app.pos_shift_transactions x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.run_id, x.order_id), '[]') from app.pos_sync_run_orders x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from app.pos_order_snapshots x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from app.pos_refund_revisions x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from app.pos_cost_inputs x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.run_id), '[]') from app.pos_sync_coverage x)::text,
        (select coalesce(jsonb_agg(to_jsonb(x) order by x.run_id), '[]') from app.pos_sync_complete_runs x)::text
      )
    );
$$;

create function pg_temp.sqlstate_of (p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception
  when others then
    return sqlstate || ' ' || sqlerrm;
end;
$$;

-- ============================================================================
-- 1. Catalog and grants.
-- ============================================================================
select
  has_table (
    'app',
    'pos_sync_complete_runs',
    'the complete mark table exists'
  );

select
  has_table ('app', 'pos_sync_clock', 'the clock table exists');

select
  is (
    (
      select
        count(*)
      from
        pg_class cls
      where
        cls.oid in (
          'app.pos_sync_complete_runs'::regclass,
          'app.pos_sync_settled_shifts'::regclass,
          'app.pos_sync_clock'::regclass
        )
        and cls.relrowsecurity
    ),
    3::bigint,
    'the new tables have row level security'
  );

select
  is (
    (
      select
        count(*)
      from
        pg_policy pol
      where
        pol.polrelid in (
          'app.pos_sync_complete_runs'::regclass,
          'app.pos_sync_settled_shifts'::regclass,
          'app.pos_sync_clock'::regclass
        )
    ),
    0::bigint,
    'no policy opens a new table'
  );

select
  is (
    (
      select
        count(*)
      from
        (
          values
            ('anon'),
            ('authenticated'),
            ('service_role')
        ) as r (role),
        (
          values
            ('app.pos_sync_complete_runs'),
            ('app.pos_sync_settled_shifts'),
            ('app.pos_sync_clock')
        ) as t (tbl)
      where
        has_table_privilege(
          r.role,
          t.tbl,
          'select, insert, update, delete, truncate, references, trigger'
        )
    ),
    0::bigint,
    'anon, authenticated and service_role have no privilege on the new tables'
  );

select
  is (
    (
      select
        count(*)
      from
        (
          values
            ('anon'),
            ('authenticated'),
            ('service_role')
        ) as r (role),
        (
          values
            ('app.pos_sync_now()'),
            ('app.pos_sync_history_start()'),
            ('app.pos_sync_open_shift_ids()'),
            ('app.pos_sync_unsettled_shift_ids()'),
            ('app.pos_sync_shift_is_empty(text)'),
            ('app.pos_sync_shift_is_settled(text)'),
            ('app.pos_sync_pick_from(boolean,timestamptz)'),
            ('app.pos_sync_start_reply(bigint)'),
            ('app.pos_sync_lock_run(bigint,boolean)'),
            ('app.pos_sync_disappeared(bigint)'),
            ('app.pos_sync_scope_ok(bigint)'),
            ('app.pos_sync_shifts_ok(bigint)'),
            ('app.pos_sync_stands_on(bigint)'),
            ('app.pos_sync_try_mark(bigint)'),
            ('app.pos_sync_newest_complete_run(timestamptz)'),
            ('app.pos_sync_shift_covered(text)')
        ) as f (sig)
      where
        has_function_privilege(r.role, f.sig, 'execute')
    ),
    0::bigint,
    'the private helpers are closed to anon, authenticated and service_role'
  );

select
  is (
    (
      select
        count(*)
      from
        (
          values
            ('app.start_pos_sync_period(uuid,boolean)'),
            ('app.heartbeat_pos_sync_run(bigint)'),
            ('app.ingest_pos_sync_page(bigint,jsonb,jsonb)'),
            ('app.pos_sync_unknown_orders(bigint,text[])'),
            ('app.pos_sync_disappeared_orders(bigint)'),
            ('app.apply_pos_sync_scope(bigint,text[],text[])'),
            (
              'app.finish_pos_sync_period(bigint,text,jsonb,text)'
            )
        ) as f (sig)
      where
        has_function_privilege('authenticated', f.sig, 'execute')
        and has_function_privilege('service_role', f.sig, 'execute')
        and not has_function_privilege('anon', f.sig, 'execute')
    ),
    7::bigint,
    'the seven API functions run for authenticated and service_role, not for anon'
  );

select
  is (
    (
      select
        prosecdef
        and proconfig = array['search_path=""']
      from
        pg_proc
      where
        oid = 'app.start_pos_sync_period(uuid,boolean)'::regprocedure
    ),
    true,
    'start_pos_sync_period is security definer with an empty search_path'
  );

select
  is (
    (
      select
        count(*)
      from
        pg_proc proc
      where
        proc.pronamespace = 'app'::regnamespace
        and (
          proc.proname like 'pos_sync\_%'
          or proc.proname in (
            'start_pos_sync_period',
            'heartbeat_pos_sync_run',
            'ingest_pos_sync_page',
            'apply_pos_sync_scope',
            'finish_pos_sync_period'
          )
        )
        and (
          not proc.prosecdef
          or proc.proconfig is distinct from array['search_path=""']
        )
    ),
    0::bigint,
    'every new function is security definer with an empty search_path'
  );

reset role;

set
  local role authenticated;

select
  throws_ok (
    'select * from app.pos_sync_complete_runs',
    '42501',
    null::text,
    'authenticated cannot read the complete mark table'
  );

select
  throws_ok (
    'select * from app.pos_sync_clock',
    '42501',
    null::text,
    'authenticated cannot read the clock'
  );

select
  throws_ok (
    'update app.pos_sync_clock set pinned_at = now()',
    '42501',
    null::text,
    'authenticated cannot pin the clock'
  );

select
  throws_ok (
    'select app.pos_sync_now()',
    '42501',
    null::text,
    'authenticated cannot call the clock function'
  );

reset role;

set
  local role service_role;

select
  throws_ok (
    'insert into app.pos_sync_complete_runs (run_id, from_at, started_at, finished_at, history_start) values (1, now(), now(), now(), now())',
    '42501',
    null::text,
    'service_role cannot write a complete mark'
  );

select
  throws_ok (
    'update app.pos_sync_clock set pinned_at = now()',
    '42501',
    null::text,
    'service_role cannot pin the clock'
  );

select
  throws_ok (
    'select app.pos_sync_try_mark(1)',
    '42501',
    null::text,
    'service_role cannot call the marker'
  );

reset role;

set
  local role anon;

select
  throws_ok (
    $$select app.start_pos_sync_period('5a000000-0000-4000-8000-000000000001', false)$$,
    '42501',
    null::text,
    'anon cannot start a period run'
  );

reset role;

set
  local role authenticated;

select
  set_config(
    'request.jwt.claims',
    '{"sub":"c4e8a1b2-6d70-4f11-8a22-2b3c4d5e6f70","role":"authenticated"}',
    true
  );

select
  throws_ok (
    $$select app.start_pos_sync_period('5a000000-0000-4000-8000-000000000001', false)$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot start a period run'
  );

select
  throws_ok (
    $$select app.heartbeat_pos_sync_run(1)$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot send a heartbeat'
  );

select
  throws_ok (
    $$select app.ingest_pos_sync_page(1, '[]'::jsonb, '[]'::jsonb)$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot send a page'
  );

select
  throws_ok (
    $$select app.pos_sync_unknown_orders(1, array['a'])$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot ask for unknown orders'
  );

select
  throws_ok (
    $$select app.pos_sync_disappeared_orders(1)$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot list disappeared orders'
  );

select
  throws_ok (
    $$select app.apply_pos_sync_scope(1, '{}'::text[], '{}'::text[])$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot apply a scope'
  );

select
  throws_ok (
    $$select app.finish_pos_sync_period(1, 'ok', '{}'::jsonb, null)$$,
    '42501',
    'insufficient_privilege',
    'a signed-in user who is not the owner cannot finish a run'
  );

reset role;

select
  set_config(
    'request.jwt.claims',
    '{"role":"service_role"}',
    true
  );

-- ============================================================================
-- 2. Starts: two starts, the same id twice, takeover, 40 minutes of heartbeats.
-- ============================================================================
select
  pg_temp.pin ('2040-03-01T12:00:00Z');

select
  is (
    app.pos_sync_now (),
    '2040-03-01T12:00:00Z'::timestamptz,
    'the clock function returns the pinned time'
  );

select
  pg_temp.st ('a', 1);

select
  is (
    (
      select
        v ->> 'status'
      from
        t_json
      where
        k = 'a'
    ),
    'running',
    'a start returns a running run'
  );

select
  is (
    (
      select
        (v ->> 'from')::timestamptz
      from
        t_json
      where
        k = 'a'
    ),
    '2040-03-01T12:00:00Z'::timestamptz - interval '35 days',
    'before activation from is 35 days ago'
  );

select
  is (
    (
      select
        (v ->> 'scan_end')::timestamptz
      from
        t_json
      where
        k = 'a'
    ),
    '2040-03-01T12:00:00Z'::timestamptz + interval '2 days',
    'scan_end is the server clock plus two days'
  );

select
  is (
    (
      select
        v -> 'open_shift_ids'
      from
        t_json
      where
        k = 'a'
    ),
    '[]'::jsonb,
    'no shift is open in an empty mirror'
  );

select
  is (
    (
      select
        (
          mode,
          status,
          lease_until,
          expected_from,
          scan_end,
          client_start_id
        )::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'a'
        )
    ),
    (
      '(period,running,"2040-03-01 12:01:00+00","2040-01-26 12:00:00+00","2040-03-03 12:00:00+00",' || pg_temp.cid (1)::text || ')'
    ),
    'the run row holds the mode, the lease, the chosen from and the scan end'
  );

insert into
  t_s (k, s)
values
  ('before-replay', pg_temp.snap ());

select
  is (
    app.start_pos_sync_period (pg_temp.cid (1), false),
    (
      select
        v
      from
        t_json
      where
        k = 'a'
    ),
    'the same start id returns the same reply'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'before-replay'
    ),
    'the same start id changes nothing'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_sync_runs
    ),
    1::bigint,
    'the same start id did not open a second run'
  );

select
  throws_ok (
    $$select app.start_pos_sync_period('5a000000-0000-4000-8000-000000000002', false)$$,
    '55P03',
    'another POS sync is running',
    'a second start while the lease is alive is refused'
  );

select
  throws_ok (
    $$select app.start_pos_sync_run('recent')$$,
    '55P03',
    'another POS sync is running',
    'the old start is refused while a lease is alive'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'before-replay'
    ),
    'the refused starts changed nothing'
  );

select
  pg_temp.pin ('2040-03-01T12:00:30Z');

select
  is (
    (
      select
        (
          app.heartbeat_pos_sync_run (
            (
              select
                (v ->> 'run_id')::bigint
              from
                t_json
              where
                k = 'a'
            )
          ) ->> 'lease_until'
        )::timestamptz
    ),
    '2040-03-01T12:01:30Z'::timestamptz,
    'a heartbeat moves the lease to the clock plus 60 seconds'
  );

select
  pg_temp.pin ('2040-03-01T12:01:29Z');

select
  throws_ok (
    $$select app.start_pos_sync_period('5a000000-0000-4000-8000-000000000003', false)$$,
    '55P03',
    'another POS sync is running',
    'one second before the lease ends the run is not taken over'
  );

select
  throws_ok (
    $$select app.start_pos_sync_run('recent')$$,
    '55P03',
    'another POS sync is running',
    'the old start does not abandon a run with a lease that is alive'
  );

select
  pg_temp.pin ('2040-03-01T12:01:31Z');

select
  pg_temp.st ('b', 3);

select
  is (
    (
      select
        (status, error, finished_at)::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'a'
        )
    ),
    '(failed,abandoned,"2040-03-01 12:01:31+00")',
    'a run whose lease has passed is marked failed with abandoned'
  );

select
  isnt (
    (
      select
        v ->> 'run_id'
      from
        t_json
      where
        k = 'b'
    ),
    (
      select
        v ->> 'run_id'
      from
        t_json
      where
        k = 'a'
    ),
    'the takeover opened a new run'
  );

select
  is (
    (
      select
        (v ->> 'from')::timestamptz
      from
        t_json
      where
        k = 'b'
    ),
    '2040-03-01T12:01:31Z'::timestamptz - interval '35 days',
    'the new run takes its own from'
  );

-- A slow old process wakes after the takeover. Nothing it sends is stored, and
-- the run row is checked before the arguments (null arguments give the same
-- error).
insert into
  t_s (k, s)
values
  ('after-takeover', pg_temp.snap ());

select
  throws_ok (
    format(
      $$select app.ingest_pos_sync_page(%s, jsonb_build_array(pg_temp.sh('sh-late', now(), null, true)), jsonb_build_array(pg_temp.od('o-late', 'sh-late', '2040-03-01T10:00:00Z')))$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a late page of an abandoned run is refused'
  );

select
  throws_ok (
    format(
      $$select app.ingest_pos_sync_page(%s, null, null)$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'the run is checked before the arguments of a page'
  );

select
  throws_ok (
    format(
      $$select app.heartbeat_pos_sync_run(%s)$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a late heartbeat of an abandoned run is refused'
  );

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, array['o-late']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a late scope of an abandoned run is refused'
  );

select
  throws_ok (
    format(
      $$select app.finish_pos_sync_period(%s, 'ok', null, null)$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a late good finish of an abandoned run is refused'
  );

select
  throws_ok (
    format(
      $$select app.pos_sync_unknown_orders(%s, array['x']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a late unknown-orders question of an abandoned run is refused'
  );

select
  throws_ok (
    format(
      $$select app.pos_sync_disappeared_orders(%s)$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a late disappeared-orders question of an abandoned run is refused'
  );

select
  lives_ok (
    format(
      $$select app.finish_pos_sync_period(%s, 'failed', null, 'late')$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'a'
      )
    ),
    'a late failed finish of an abandoned run returns without a change'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'after-takeover'
    ),
    'nothing a late process sent was stored'
  );

select
  is (
    app.start_pos_sync_period (pg_temp.cid (1), false) ->> 'status',
    'failed',
    'the same start id after the run failed returns the failed run'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_sync_runs
    ),
    2::bigint,
    'that start opened no new run'
  );

select
  is (
    (
      select
        app.start_pos_sync_period (pg_temp.cid (3), false) -> 'run_id'
    ),
    (
      select
        v -> 'run_id'
      from
        t_json
      where
        k = 'b'
    ),
    'the same start id of the live run returns it'
  );

-- finish b, and the same start id after the run finished
select
  is (
    app.finish_pos_sync_period (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'b'
      ),
      'failed',
      null,
      'stop'
    ),
    jsonb_build_object(
      'run_id',
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'b'
      ),
      'status',
      'failed',
      'complete',
      false
    ),
    'a failed finish returns the run, not complete'
  );

select
  is (
    app.start_pos_sync_period (pg_temp.cid (3), false) ->> 'status',
    'failed',
    'the same start id after the run finished returns it with its status'
  );

-- A run of 40 minutes that keeps its lease is never taken over.
select
  pg_temp.pin ('2040-03-01T14:00:00Z');

select
  pg_temp.st ('c', 10);

create function pg_temp.forty_minutes () returns int language plpgsql as $$
declare
  v_run bigint := (select (v ->> 'run_id')::bigint from t_json where k = 'c');
  v_refused int := 0;
  v_state text;
begin
  for i in 1..160 loop
    perform pg_temp.pin ('2040-03-01T14:00:00Z'::timestamptz + make_interval(secs => 15 * i));
    perform app.heartbeat_pos_sync_run (v_run);

    if i % 20 = 0 then
      v_state := pg_temp.sqlstate_of (format('select app.start_pos_sync_period(%L, false)', pg_temp.cid (100 + i)));
      if v_state like '55P03%' then
        v_refused := v_refused + 1;
      end if;

      v_state := pg_temp.sqlstate_of ('select app.start_pos_sync_run(''full'')');
      if v_state like '55P03%' then
        v_refused := v_refused + 1;
      end if;
    end if;
  end loop;

  return v_refused;
end;
$$;

select
  is (
    pg_temp.forty_minutes (),
    16,
    'eight starts and eight old starts during 40 minutes of heartbeats are all refused'
  );

select
  is (
    (
      select
        (status, error)::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'c'
        )
    ),
    '(running,)',
    'a run of 40 minutes with heartbeats is still running'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_sync_runs
      where
        error = 'abandoned'
    ),
    1::bigint,
    'only the first run was ever abandoned'
  );

-- The heartbeats stop: 61 seconds after the last one the run is taken over.
select
  pg_temp.pin (
    '2040-03-01T14:40:00Z'::timestamptz + interval '61 seconds'
  );

select
  pg_temp.st ('d', 11);

select
  is (
    (
      select
        (status, error)::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'c'
        )
    ),
    '(failed,abandoned)',
    'the run that stopped its heartbeats is abandoned'
  );

select
  app.finish_pos_sync_period (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'd'
    ),
    'failed',
    null,
    null
  );

-- The old kind of run has no lease: the 30 minute rule.
select
  pg_temp.pin ('2040-03-02T08:00:00Z');

insert into
  t_n (k, n)
values
  ('old1', app.start_pos_sync_run ('recent'));

select
  is (
    (
      select
        (mode, lease_until, expected_from, client_start_id)::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            n
          from
            t_n
          where
            k = 'old1'
        )
    ),
    '(recent,,,)',
    'a run of the old kind has no lease and no chosen from'
  );

select
  pg_temp.pin ('2040-03-02T08:29:00Z');

select
  throws_ok (
    $$select app.start_pos_sync_period('5a000000-0000-4000-8000-000000000020', false)$$,
    '55P03',
    'another POS sync is running',
    'a run of the old kind without a lease is not abandoned before 30 minutes'
  );

select
  pg_temp.pin ('2040-03-02T08:31:00Z');

select
  pg_temp.st ('e', 21);

select
  is (
    (
      select
        (status, error)::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            n
          from
            t_n
          where
            k = 'old1'
        )
    ),
    '(failed,abandoned)',
    'a run of the old kind is abandoned after 30 minutes'
  );

select
  pg_temp.pin ('2040-03-02T08:33:00Z');

insert into
  t_n (k, n)
values
  ('old2', app.start_pos_sync_run ('window35'));

select
  is (
    (
      select
        (status, error)::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'e'
        )
    ),
    '(failed,abandoned)',
    'the old start abandons a run whose lease has passed'
  );

select
  throws_ok (
    $$select app.start_pos_sync_period('5a000000-0000-4000-8000-000000000022', false)$$,
    '55P03',
    'another POS sync is running',
    'a period start is refused while a run of the old kind is young'
  );

select
  app.finish_pos_sync_run (
    (
      select
        n
      from
        t_n
      where
        k = 'old2'
    ),
    'failed',
    null,
    null
  );

select
  throws_ok (
    $$insert into app.pos_sync_runs (mode, status) values ('period', 'running')$$,
    '23514',
    null::text,
    'a period run cannot be inserted without its lease fields'
  );

-- The new functions refuse a run of the old kind.
select
  pg_temp.pin ('2040-03-02T09:00:00Z');

insert into
  t_n (k, n)
values
  ('old3', app.start_pos_sync_run ('recent'));

select
  throws_ok (
    format(
      $$select app.heartbeat_pos_sync_run(%s)$$,
      (
        select
          n
        from
          t_n
        where
          k = 'old3'
      )
    ),
    '22023',
    'pos_sync_run is not a period run',
    'a heartbeat of a run of the old kind is refused'
  );

select
  throws_ok (
    format(
      $$select app.ingest_pos_sync_page(%s, '[]', '[]')$$,
      (
        select
          n
        from
          t_n
        where
          k = 'old3'
      )
    ),
    '22023',
    'pos_sync_run is not a period run',
    'a page of a run of the old kind is refused'
  );

select
  app.finish_pos_sync_run (
    (
      select
        n
      from
        t_n
      where
        k = 'old3'
    ),
    'failed',
    null,
    null
  );

select
  throws_ok (
    $$select app.ingest_pos_sync_page(987654, '[]', '[]')$$,
    '22023',
    'unknown pos_sync_run id',
    'a page of an unknown run is refused'
  );

-- ============================================================================
-- 3. Pages: the same page again is harmless, with refunds and cost inputs.
-- ============================================================================
select
  pg_temp.pin ('2040-03-03T10:00:00Z');

select
  pg_temp.st ('p', 30);

create temp table t_page (k text primary key, shifts jsonb, orders jsonb);

insert into
  t_page (k, shifts, orders)
values
  (
    'one',
    jsonb_build_array(
      pg_temp.sh (
        'sh-1',
        '2040-02-27T08:00:00Z',
        '2040-02-27T20:00:00Z',
        false,
        jsonb_build_array(
          pg_temp.tx ('tx-1', 'o-1', 5, '2040-02-27T12:00:00Z')
        )
      ),
      pg_temp.sh (
        'sh-2',
        '2040-03-02T08:00:00Z',
        '2040-03-02T08:00:00Z',
        true
      )
    ),
    jsonb_build_array(
      pg_temp.od ('o-1', 'sh-1', '2040-02-27T10:00:00Z', 1),
      pg_temp.od ('o-2', 'sh-1', '2040-02-27T11:00:00Z', 1),
      pg_temp.od ('o-3', 'sh-1', '2040-02-27T11:30:00Z', 1)
    )
  );

select
  pg_temp.pin ('2040-03-03T10:00:20Z');

insert into
  t_json (k, v)
select
  'page1',
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'p'
    ),
    shifts,
    orders
  )
from
  t_page
where
  k = 'one';

select
  is (
    (
      select
        v ->> 'inserted'
      from
        t_json
      where
        k = 'page1'
    ),
    '3',
    'the first page inserts its orders'
  );

select
  is (
    (
      select
        (v ->> 'lease_until')::timestamptz
      from
        t_json
      where
        k = 'page1'
    ),
    '2040-03-03T10:01:20Z'::timestamptz,
    'an accepted page moves the lease to the clock plus 60 seconds'
  );

select
  is (
    (
      select
        lease_until
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'p'
        )
    ),
    '2040-03-03T10:01:20Z'::timestamptz,
    'the run row holds that lease'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_refund_revisions
    ),
    1::bigint,
    'the refund has one revision'
  );

insert into
  t_s (k, s)
values
  ('page-before', pg_temp.snap ());

insert into
  t_n (k, n)
select
  'cost-before',
  count(*)
from
  app.pos_cost_inputs;

insert into
  t_n (k, n)
select
  'snap-before',
  count(*)
from
  app.pos_order_snapshots;

select
  pg_temp.pin ('2040-03-03T10:00:40Z');

insert into
  t_json (k, v)
select
  'page1-again',
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'p'
    ),
    shifts,
    orders
  )
from
  t_page
where
  k = 'one';

select
  is (
    (
      select
        v ->> 'inserted'
      from
        t_json
      where
        k = 'page1-again'
    ),
    '0',
    'the same page again inserts nothing'
  );

select
  is (
    (
      select
        v ->> 'unchanged'
      from
        t_json
      where
        k = 'page1-again'
    ),
    '3',
    'the same page again finds the three orders unchanged'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'page-before'
    ),
    'the same page again changes nothing (mirror, snapshots, refunds, cost inputs)'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_cost_inputs
    ),
    (
      select
        n
      from
        t_n
      where
        k = 'cost-before'
    ),
    'the same page again appends no cost input'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_refund_revisions
    ),
    1::bigint,
    'the same page again appends no refund revision'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_order_snapshots
    ),
    (
      select
        n
      from
        t_n
      where
        k = 'snap-before'
    ),
    'the same page again appends no snapshot'
  );

select
  is (
    (
      select
        lease_until
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'p'
        )
    ),
    '2040-03-03T10:01:40Z'::timestamptz,
    'the repeated page moved the lease again'
  );

-- a changed order and a changed refund make one new version each, once
insert into
  t_page (k, shifts, orders)
values
  (
    'two',
    jsonb_build_array(
      pg_temp.sh (
        'sh-1',
        '2040-02-27T08:00:00Z',
        '2040-02-27T20:00:00Z',
        false,
        jsonb_build_array(
          pg_temp.tx ('tx-1', 'o-1', 7, '2040-02-27T12:00:00Z')
        )
      )
    ),
    jsonb_build_array(
      pg_temp.od ('o-2', 'sh-1', '2040-02-27T11:00:00Z', 2, 12)
    )
  );

select
  is (
    (
      select
        app.ingest_pos_sync_page (
          (
            select
              (v ->> 'run_id')::bigint
            from
              t_json
            where
              k = 'p'
          ),
          shifts,
          orders
        ) ->> 'updated'
      from
        t_page
      where
        k = 'two'
    ),
    '1',
    'a changed order is updated once'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_refund_revisions
    ),
    2::bigint,
    'a changed refund amount makes a second revision'
  );

insert into
  t_s (k, s)
values
  ('page-two-before', pg_temp.snap ());

select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'p'
    ),
    shifts,
    orders
  )
from
  t_page
where
  k = 'two';

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'page-two-before'
    ),
    'the changed page again makes no further revision, snapshot or cost input'
  );

-- unknown orders: a refund names an order the mirror does not have
select
  is (
    app.pos_sync_unknown_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'p'
      ),
      array['o-old', 'o-1', 'o-old', ' ', 'o-9']::text[]
    ),
    array['o-9', 'o-old']::text[],
    'unknown orders are the ids the mirror lacks, sorted, distinct, without blanks'
  );

select
  is (
    app.pos_sync_unknown_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'p'
      ),
      '{}'::text[]
    ),
    '{}'::text[],
    'no ids, no unknown ids'
  );

select
  throws_ok (
    format(
      $$select app.pos_sync_unknown_orders(%s, null)$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'p'
      )
    ),
    '22023',
    'p_ids is required',
    'unknown orders needs the ids'
  );

select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'p'
    ),
    '[]'::jsonb,
    jsonb_build_array(
      pg_temp.od ('o-old', 'sh-0', '2039-12-01T10:00:00Z', 1)
    )
  );

select
  is (
    app.pos_sync_unknown_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'p'
      ),
      array['o-old', 'o-1']::text[]
    ),
    '{}'::text[],
    'an order that was sent is not unknown any more'
  );

select
  app.finish_pos_sync_period (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'p'
    ),
    'failed',
    null,
    null
  );

-- ============================================================================
-- 4. Scope: disappeared orders, confirmation, lost replies.
-- ============================================================================
delete from t_json;

delete from t_s;

-- Run q1 builds a mirror. F1 is its from. Orders: a, b stay; c will move to
-- before from; d will be deleted; e is older than the next from.
select
  pg_temp.pin ('2040-05-01T10:00:00Z');

select
  pg_temp.st ('q1', 40);

create temp table t_f (k text primary key, f timestamptz);

insert into
  t_f (k, f)
select
  'f1',
  (v ->> 'from')::timestamptz
from
  t_json
where
  k = 'q1';

select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q1'
    ),
    jsonb_build_array(
      pg_temp.sh (
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '5 days',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '5 days 10 hours',
        false
      )
    ),
    jsonb_build_array(
      pg_temp.od (
        'o-a',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '10 days',
        1
      ),
      pg_temp.od (
        'o-b',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '11 days',
        1
      ),
      pg_temp.od (
        'o-c',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '12 days',
        1
      ),
      pg_temp.od (
        'o-d',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '13 days',
        1
      ),
      pg_temp.od (
        'o-e',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '0.5 days',
        1
      )
    )
  );

select
  is (
    app.pos_sync_disappeared_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q1'
      )
    ),
    '{}'::text[],
    'every order of this run was presented, none disappeared'
  );

select
  app.apply_pos_sync_scope (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q1'
    ),
    '{}'::text[]
  );

select
  app.finish_pos_sync_period (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q1'
    ),
    'ok',
    null,
    null
  );

-- Run q2 one day later: from is one day later, so o-e (0.5 days after f1) is older than from
select
  pg_temp.pin ('2040-05-02T10:00:00Z');

select
  pg_temp.st ('q2', 41);

select
  is (
    (
      select
        (v ->> 'from')::timestamptz
      from
        t_json
      where
        k = 'q2'
    ),
    (
      select
        f + interval '1 day'
      from
        t_f
      where
        k = 'f1'
    ),
    'the next day reads from one day later'
  );

-- q2 presents a and b unchanged, and nothing else yet
select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q2'
    ),
    '[]'::jsonb,
    jsonb_build_array(
      pg_temp.od (
        'o-a',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '10 days',
        1
      ),
      pg_temp.od (
        'o-b',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '11 days',
        1
      )
    )
  );

select
  is (
    app.pos_sync_disappeared_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      )
    ),
    array['o-c', 'o-d']::text[],
    'the orders in the mirror at or after from that this run did not present'
  );

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, '{}')$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'a disappeared order is neither presented nor confirmed missing',
    'an unconfirmed disappeared order blocks the scope'
  );

-- o-c is read by its id and still exists with a moved time before from: it is sent again
select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q2'
    ),
    '[]'::jsonb,
    jsonb_build_array(
      pg_temp.od (
        'o-c',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) - interval '5 days',
        2
      )
    )
  );

select
  is (
    app.pos_sync_disappeared_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      )
    ),
    array['o-d']::text[],
    'an order that was sent again with a moved time is no longer a candidate'
  );

insert into
  t_s (k, s)
values
  ('scope-before', pg_temp.snap ());

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, array['o-d','o-a']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'a confirmed missing order was presented by this run',
    'a confirmed id that this run presented is refused'
  );

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, array['o-d','o-nope']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'a confirmed missing order is not in the list of disappeared orders',
    'a confirmed id that is not in the list is refused'
  );

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, array['o-d','o-e']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'a confirmed missing order is not in the list of disappeared orders',
    'an order older than from is not in the list and cannot be confirmed'
  );

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, array['o-d', '']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'confirmed_missing and missing_shifts must hold non-empty ids',
    'a blank id is refused'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'scope-before'
    ),
    'the refused scopes changed nothing'
  );

insert into
  t_json (k, v)
values
  (
    'scope-1',
    app.apply_pos_sync_scope (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      ),
      array['o-d', 'o-d']::text[]
    )
  );

select
  is (
    (
      select
        (v ->> 'missing')::int
      from
        t_json
      where
        k = 'scope-1'
    ),
    1,
    'exactly one order is newly marked missing'
  );

select
  is (
    (
      select
        array_agg(
          id
          order by
            id
        )
      from
        app.pos_orders
      where
        missing_from_pos
    ),
    array['o-d']::text[],
    'exactly the confirmed order is marked missing'
  );

select
  is (
    (
      select
        (
          version,
          ordered_at = (
            select
              f
            from
              t_f
            where
              k = 'f1'
          ) - interval '5 days'
        )::text
      from
        app.pos_orders
      where
        id = 'o-c'
    ),
    '(2,t)',
    'the moved order that was sent again is not marked and has its new time'
  );

select
  is (
    (
      select
        (
          scope_applied,
          scope_kind,
          scope_from,
          scope_confirmed_missing
        )::text
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'q2'
        )
    ),
    '(t,from,"' || to_char(
      (
        select
          f + interval '1 day'
        from
          t_f
        where
          k = 'f1'
      ) at time zone 'UTC',
      'YYYY-MM-DD HH24:MI:SS'
    ) || '+00",{o-d})',
    'the run holds the applied scope and the confirmed set'
  );

insert into
  t_s (k, s)
values
  ('scope-after', pg_temp.snap ());

select
  is (
    app.apply_pos_sync_scope (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      ),
      array['o-d']::text[]
    ),
    (
      select
        v
      from
        t_json
      where
        k = 'scope-1'
    ),
    'a second call with the same set returns the same result'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'scope-after'
    ),
    'a second call with the same set changes nothing'
  );

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, '{}')$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'scope already applied with a different confirmed_missing',
    'a second call with another set is refused'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'scope-after'
    ),
    'the refused second scope changed nothing'
  );

-- A page after the scope is harmless (a lost reply that arrives late).
select
  is (
    app.ingest_pos_sync_page (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      ),
      '[]'::jsonb,
      jsonb_build_array(
        pg_temp.od (
          'o-a',
          'sh-q',
          (
            select
              f
            from
              t_f
            where
              k = 'f1'
          ) + interval '10 days',
          1
        )
      )
    ) ->> 'unchanged',
    '1',
    'a repeated page after the scope changes nothing'
  );

-- finish: a lost reply is read again
insert into
  t_json (k, v)
values
  (
    'fin-1',
    app.finish_pos_sync_period (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      ),
      'ok',
      '{"x":1}',
      null
    )
  );

select
  is (
    (
      select
        v ->> 'status'
      from
        t_json
      where
        k = 'fin-1'
    ),
    'ok',
    'a good finish returns ok'
  );

select
  is (
    (
      select
        v ->> 'complete'
      from
        t_json
      where
        k = 'fin-1'
    ),
    'false',
    'before activation there is no complete mark'
  );

insert into
  t_s (k, s)
values
  ('fin-after', pg_temp.snap ());

select
  is (
    app.finish_pos_sync_period (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q2'
      ),
      'ok',
      '{"x":2}',
      'other'
    ),
    (
      select
        v
      from
        t_json
      where
        k = 'fin-1'
    ),
    'finishing again with the same status returns the same reply'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'fin-after'
    ),
    'finishing again with the same status changes nothing (not even the counts)'
  );

select
  throws_ok (
    format(
      $$select app.finish_pos_sync_period(%s, 'failed', null, null)$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'finishing again with another status is refused'
  );

select
  throws_ok (
    format(
      $$select app.ingest_pos_sync_page(%s, '[]', '[]')$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q2'
      )
    ),
    '22023',
    'pos_sync_run is not running',
    'a page after the finish is refused'
  );

-- The rule that marks missing only when last_synced_at is earlier than the
-- start of the run can leave a confirmed order unmarked. The scope then fails
-- and changes nothing.
select
  pg_temp.pin ('2040-05-03T10:00:00Z');

select
  pg_temp.st ('q3', 42);

select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q3'
    ),
    '[]'::jsonb,
    jsonb_build_array(
      pg_temp.od (
        'o-a',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '10 days',
        1
      ),
      pg_temp.od (
        'o-c',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) - interval '5 days',
        2
      )
    )
  );

-- o-b is written after the run started by a page that was already in flight
update app.pos_orders
set
  last_synced_at = '2040-05-03T10:00:01Z'
where
  id = 'o-b';

select
  is (
    app.pos_sync_disappeared_orders (
      (
        select
          (v ->> 'run_id')::bigint
        from
          t_json
        where
          k = 'q3'
      )
    ),
    array['o-b']::text[],
    'the order is a candidate'
  );

insert into
  t_s (k, s)
values
  ('q3-before', pg_temp.snap ());

select
  throws_ok (
    format(
      $$select app.apply_pos_sync_scope(%s, array['o-b']::text[])$$,
      (
        select
          v ->> 'run_id'
        from
          t_json
        where
          k = 'q3'
      )
    ),
    '55000',
    'a confirmed missing order could not be marked; start a new run',
    'a confirmed order that ingest_pos_batch skips makes the scope fail instead of staying unmarked'
  );

select
  is (
    pg_temp.snap (),
    (
      select
        s
      from
        t_s
      where
        k = 'q3-before'
    ),
    'the failed scope changed nothing and the run can still be finished or retried'
  );

select
  is (
    (
      select
        scope_applied
      from
        app.pos_sync_runs
      where
        id = (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'q3'
        )
    ),
    false,
    'the scope is not applied'
  );

select
  app.finish_pos_sync_period (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q3'
    ),
    'failed',
    null,
    'blocked'
  );

-- the next run starts later, so it marks the order
select
  pg_temp.pin ('2040-05-03T10:05:00Z');

select
  pg_temp.st ('q4', 43);

select
  app.ingest_pos_sync_page (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q4'
    ),
    '[]'::jsonb,
    jsonb_build_array(
      pg_temp.od (
        'o-a',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) + interval '10 days',
        1
      ),
      pg_temp.od (
        'o-c',
        'sh-q',
        (
          select
            f
          from
            t_f
          where
            k = 'f1'
        ) - interval '5 days',
        2
      )
    )
  );

select
  is (
    (
      app.apply_pos_sync_scope (
        (
          select
            (v ->> 'run_id')::bigint
          from
            t_json
          where
            k = 'q4'
        ),
        array['o-b']::text[]
      ) ->> 'missing'
    )::int,
    1,
    'a run that starts later marks it'
  );

select
  app.finish_pos_sync_period (
    (
      select
        (v ->> 'run_id')::bigint
      from
        t_json
      where
        k = 'q4'
    ),
    'failed',
    null,
    null
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_sync_complete_runs
    ),
    0::bigint,
    'no run so far has a complete mark: there was no activation'
  );

select
  is (
    (
      select
        count(*)
      from
        app.pos_sync_runs
      where
        status = 'running'
    ),
    0::bigint,
    'no run is left running'
  );

select
  *
from
  finish ();

rollback;
