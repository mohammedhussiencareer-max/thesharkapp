begin;

select
  no_plan ();

-- Synthetic ids only. No POS documents, no customer data, no description.
--
-- This file stands in for the POS with three temp tables (src_shift, src_order,
-- src_tx), plays the part of the program that reads the POS (pg_temp.sim),
-- and compares the mirror with the source whenever a run claims the complete
-- mark (pg_temp.check_run). Virtual time is in 2040, after the real clock,
-- because ingest_pos_batch stamps last_synced_at with the real now() and marks
-- an order missing only when that is earlier than the start of the run.
-- Every scenario and every history runs in a subtransaction that is rolled
-- back, so nothing leaks into the next one.
select
  set_config(
    'request.jwt.claims',
    '{"role":"service_role"}',
    true
  );

create temp sequence src_v;

create temp table src_shift (
  id text primary key,
  opened_at timestamptz not null,
  closed_at timestamptz null,
  is_active boolean not null,
  v int not null,
  born timestamptz not null
);

create temp table src_order (
  id text primary key,
  shift_id text not null,
  ordered_at timestamptz not null,
  total numeric not null,
  v int not null,
  deleted boolean not null default false,
  born timestamptz not null
);

create temp table src_tx (
  shift_id text not null,
  tx_id text not null,
  order_id text null,
  amount numeric not null,
  occurred_at timestamptz not null,
  primary key (shift_id, tx_id)
);

create function pg_temp.pin (p timestamptz) returns void language sql as $$
  update app.pos_sync_clock set pinned_at = p;
$$;

create function pg_temp.cid (p_n int) returns uuid language sql as $$
  select ('5b000000-0000-4000-8000-' || lpad(p_n::text, 12, '0'))::uuid;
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

-- A digest of everything the sync touches, without the lease.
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

-- Runs one query that returns text inside a subtransaction, rolls everything
-- back, and returns the text (or the error). The text travels in the detail of
-- the sentinel error, which is the only thing that survives the rollback.
create function pg_temp.isolated (p_sql text) returns text language plpgsql as $$
declare
  v_out text;
begin
  begin
    execute p_sql into v_out;

    raise exception 'sentinel'
      using errcode = 'P0099', detail = coalesce(v_out, '');
  exception
    when others then
      if sqlstate = 'P0099' then
        get stacked diagnostics v_out = pg_exception_detail;

        return v_out;
      end if;

      return 'ERROR ' || sqlstate || ': ' || sqlerrm;
  end;
end;
$$;

-- ----------------------------------------------------------------------------
-- The source (the POS). Times are the device clock; v is a global counter that
-- orders every change, and pos_update_time is built from it.
-- ----------------------------------------------------------------------------
create function pg_temp.ohash (p_id text, p_v int, p_total numeric) returns text language sql as $$
  select md5(p_id || ':' || p_v::text || ':' || p_total::text) || md5(p_v::text || p_id);
$$;

create function pg_temp.sdoc (p_id text) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', s.id,
      'opened_at', s.opened_at,
      'closed_at', s.closed_at,
      'is_active', s.is_active,
      'pos_update_time', timestamptz '2040-01-01T00:00:00Z' + make_interval(mins => s.v),
      'transactions', coalesce(
        (
          select
            jsonb_agg(
              jsonb_build_object(
                'tx_id', t.tx_id,
                'order_id', t.order_id,
                'tx_type', 3,
                'amount', t.amount,
                'occurred_at', t.occurred_at
              )
              order by t.tx_id
            )
          from src_tx t
          where t.shift_id = s.id
        ),
        '[]'::jsonb
      )
    )
  from src_shift s
  where s.id = p_id;
$$;

create function pg_temp.odoc (p_id text) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', o.id,
      'order_number', 1,
      'shift_id', o.shift_id,
      'status', 'complete',
      'order_type', 'takeaway',
      'payment_type', 'cash',
      'ordered_at', o.ordered_at,
      'subtotal', o.total,
      'discount', 0,
      'tax', 0,
      'service_tax', 0,
      'delivery_fee', 0,
      'total', o.total,
      'pos_update_time', timestamptz '2040-01-01T00:00:00Z' + make_interval(mins => o.v),
      'content_hash', pg_temp.ohash (o.id, o.v, o.total),
      'lines', jsonb_build_array(
        jsonb_build_object(
          'line_id', 'l1',
          'item_id', 'item-sync-a',
          'quantity', 1,
          'unit_price', o.total,
          'options', '[]'::jsonb
        )
      )
    )
  from src_order o
  where o.id = p_id;
$$;

create function pg_temp.add_shift (
  p_id text,
  p_opened timestamptz,
  p_closed timestamptz,
  p_born timestamptz
) returns void language sql as $$
  -- a null p_closed is an open shift; the real POS then repeats the opening time
  insert into
    src_shift (id, opened_at, closed_at, is_active, v, born)
  values
    (p_id, p_opened, coalesce(p_closed, p_opened), p_closed is null, nextval('src_v'), p_born);
$$;

create function pg_temp.add_order (
  p_id text,
  p_shift text,
  p_at timestamptz,
  p_born timestamptz,
  p_total numeric default 10
) returns void language sql as $$
  insert into
    src_order (id, shift_id, ordered_at, total, v, born)
  values
    (p_id, p_shift, p_at, p_total, nextval('src_v'), p_born);
$$;

create function pg_temp.add_tx (
  p_shift text,
  p_tx text,
  p_order text,
  p_amount numeric,
  p_at timestamptz
) returns void language sql as $$
  insert into
    src_tx (shift_id, tx_id, order_id, amount, occurred_at)
  values
    (p_shift, p_tx, p_order, p_amount, p_at);
$$;

-- ----------------------------------------------------------------------------
-- The program. It reads the source the way the design says and talks to the
-- server only through the seven API functions.
-- ----------------------------------------------------------------------------
-- Shifts to present: opened at or after from, open in the mirror, the ten
-- newest that opened before from, and the ones named by an order. With
-- p_required_only the ten newest are left out (the server does not require
-- them).
create function pg_temp.collect_shifts (
  p_from timestamptz,
  p_open text[],
  p_orders text[],
  p_required_only boolean
) returns text[] language sql as $$
  select
    coalesce(array_agg(distinct s.id order by s.id), '{}'::text[])
  from
    src_shift s
  where
    s.opened_at >= p_from
    or s.id = any (p_open)
    or s.id in (select o.shift_id from src_order o where o.id = any (p_orders))
    or (
      not p_required_only
      and s.id in (
        select
          x.id
        from
          src_shift x
        where
          x.opened_at < p_from
        order by
          x.opened_at desc
        limit
          10
      )
    );
$$;

-- The orders and shifts of one read, closed over refunds that name an order
-- the mirror lacks.
create function pg_temp.build_read (
  p_run bigint,
  p_from timestamptz,
  p_end timestamptz,
  p_open text[],
  p_extra text[],
  p_skip text,
  out o_orders text[],
  out o_shifts text[]
) returns record language plpgsql as $$
declare
  v_unknown text[];
  v_extra text[];
begin
  o_orders := coalesce(
    array(
      select
        o.id
      from
        src_order o
      where
        not o.deleted
        and o.ordered_at >= p_from
        and o.ordered_at <= p_end
        or o.id = any (p_extra)
      order by
        o.id
    ),
    '{}'::text[]
  );

  for i in 1..5 loop
    o_shifts := array_remove(pg_temp.collect_shifts (p_from, p_open, o_orders, false), p_skip);

    v_unknown := app.pos_sync_unknown_orders (
      p_run,
      array(
        select distinct
          t.order_id
        from
          src_tx t
        where
          t.shift_id = any (o_shifts)
          and t.order_id is not null
      )
    );

    v_extra := array(
      select
        o.id
      from
        src_order o
      where
        o.id = any (v_unknown)
        and not o.deleted
        and o.id <> all (o_orders)
    );

    exit when cardinality(v_extra) = 0;

    o_orders := o_orders || v_extra;
  end loop;
end;
$$;

create function pg_temp.docs_shifts (p_ids text[]) returns jsonb language sql as $$
  select
    coalesce(jsonb_agg(pg_temp.sdoc (s.id) order by s.id), '[]'::jsonb)
  from
    src_shift s
  where
    s.id = any (p_ids);
$$;

create function pg_temp.docs_orders (p_ids text[]) returns jsonb language sql as $$
  select
    coalesce(jsonb_agg(pg_temp.odoc (o.id) order by o.id), '[]'::jsonb)
  from
    src_order o
  where
    o.id = any (p_ids);
$$;

-- A late order that reaches the POS while the run is reading. The device
-- clock stamps it just now, so it is at most an hour older than the start.
create function pg_temp.inject (p_at timestamptz, p_skew interval, p_n int) returns void language plpgsql as $$
declare
  v_shift text;
begin
  select
    id
  into v_shift
  from
    src_shift
  order by
    opened_at desc
  limit
    1;

  if v_shift is null then
    return;
  end if;

  insert into
    src_order (id, shift_id, ordered_at, total, v, born)
  values
    (
      'o-inj-' || p_n::text,
      v_shift,
      p_at + p_skew - random() * interval '1 hour',
      7,
      nextval('src_v'),
      p_at + interval '1 second'
    );
end;
$$;

-- Options: full, poke_naive, poke_from, skip_shift (an id, or 'random'),
-- crash (start, page1, page2, disappeared, scope), scope (api, none,
-- direct_same, direct_late), finish (ok, failed, none), stale_run, inject,
-- skew_hours.
create function pg_temp.sim (p_cid uuid, p_opts jsonb default '{}'::jsonb) returns jsonb language plpgsql as $$
declare
  v_at timestamptz := app.pos_sync_now ();
  v_start jsonb;
  v_run bigint;
  v_from timestamptz;
  v_end timestamptz;
  v_open text[];
  v_orders text[];
  v_shifts text[];
  v_sent_orders text[] := '{}'::text[];
  v_sent_shifts text[] := '{}'::text[];
  v_new_orders text[];
  v_new_shifts text[];
  v_skip text := null;
  v_half int;
  v_dis text[];
  v_resend text[];
  v_confirmed text[];
  v_stale bigint := nullif(p_opts ->> 'stale_run', '')::bigint;
  v_snap text;
  v_sql text;
  v_state text;
  v_read record;
  v_finish jsonb;
  v_complete boolean := false;
  v_scope text := coalesce(p_opts ->> 'scope', 'api');
  v_crash text := p_opts ->> 'crash';
begin
  v_start := app.start_pos_sync_period (p_cid, coalesce((p_opts ->> 'full')::boolean, false));
  v_run := (v_start ->> 'run_id')::bigint;
  v_from := (v_start ->> 'from')::timestamptz;
  v_end := (v_start ->> 'scan_end')::timestamptz;
  v_open := array(select jsonb_array_elements_text(v_start -> 'open_shift_ids'));

  if coalesce((p_opts ->> 'poke_naive')::boolean, false) then
    -- A server that chose 35 days and forgot the earlier complete run.
    v_from := greatest(app.pos_sync_history_start (), v_at - interval '35 days');

    update app.pos_sync_runs
    set
      expected_from = v_from
    where
      id = v_run;
  elsif p_opts ? 'poke_from' then
    v_from := (p_opts ->> 'poke_from')::timestamptz;

    update app.pos_sync_runs
    set
      expected_from = v_from
    where
      id = v_run;
  end if;

  -- The slow old process of an abandoned run wakes up. Nothing is stored.
  if v_stale is not null then
    v_snap := pg_temp.snap ();

    foreach v_sql in array array[
      format('select app.ingest_pos_sync_page(%s, ''[]''::jsonb, jsonb_build_array(jsonb_build_object(''id'', ''o-stale'')))', v_stale),
      format('select app.heartbeat_pos_sync_run(%s)', v_stale),
      format('select app.apply_pos_sync_scope(%s, ''{}''::text[])', v_stale),
      format('select app.finish_pos_sync_period(%s, ''ok'', null, null)', v_stale)
    ] loop
      v_state := pg_temp.sqlstate_of (v_sql);

      if v_state not like '22023 pos_sync_run is not running%' then
        raise exception 'a late write of an abandoned run was not refused: % gave %', v_sql, v_state;
      end if;
    end loop;

    if pg_temp.snap () <> v_snap then
      raise exception 'a late write of an abandoned run changed the mirror';
    end if;
  end if;

  if v_crash = 'start' then
    return jsonb_build_object('run', v_run, 'from', v_from, 'at', v_at, 'crashed', true, 'complete', false);
  end if;

  if p_opts ? 'skip_shift' then
    if p_opts ->> 'skip_shift' = 'random' then
      select
        s.id
      into v_skip
      from
        src_shift s
      where
        s.id = any (pg_temp.collect_shifts (
          v_from,
          v_open,
          array(select o.id from src_order o where not o.deleted and o.ordered_at >= v_from and o.ordered_at <= v_end),
          true
        ))
      order by
        random ()
      limit
        1;
    else
      v_skip := p_opts ->> 'skip_shift';
    end if;
  end if;

  select * into v_read from pg_temp.build_read (v_run, v_from, v_end, v_open, '{}'::text[], v_skip);

  v_orders := v_read.o_orders;
  v_shifts := v_read.o_shifts;
  v_half := (cardinality(v_orders) + 1) / 2;

  perform app.ingest_pos_sync_page (v_run, pg_temp.docs_shifts (v_shifts), pg_temp.docs_orders (v_orders[1:v_half]));

  v_sent_shifts := v_shifts;
  v_sent_orders := v_orders[1:v_half];

  if v_crash = 'page1' then
    return jsonb_build_object('run', v_run, 'from', v_from, 'at', v_at, 'crashed', true, 'complete', false);
  end if;

  perform app.ingest_pos_sync_page (v_run, '[]'::jsonb, pg_temp.docs_orders (v_orders[v_half + 1:]));

  v_sent_orders := v_orders;

  if v_crash = 'page2' then
    return jsonb_build_object('run', v_run, 'from', v_from, 'at', v_at, 'crashed', true, 'complete', false);
  end if;

  -- Orders that disappeared: read each by its id.
  v_dis := app.pos_sync_disappeared_orders (v_run);
  v_resend := array(select o.id from src_order o where o.id = any (v_dis) and not o.deleted);
  v_confirmed := array(select d from unnest(v_dis) as d where d <> all (v_resend));

  if cardinality(v_resend) > 0 then
    select * into v_read from pg_temp.build_read (v_run, v_from, v_end, v_open, v_orders || v_resend, v_skip);

    v_new_orders := array(select x from unnest(v_read.o_orders) as x where x <> all (v_sent_orders));
    v_new_shifts := array(select x from unnest(v_read.o_shifts) as x where x <> all (v_sent_shifts));

    perform app.ingest_pos_sync_page (v_run, pg_temp.docs_shifts (v_new_shifts), pg_temp.docs_orders (v_new_orders));
  end if;

  if v_crash = 'disappeared' then
    return jsonb_build_object('run', v_run, 'from', v_from, 'at', v_at, 'crashed', true, 'complete', false);
  end if;

  if coalesce((p_opts ->> 'inject')::boolean, false) then
    perform pg_temp.inject (v_at, (coalesce((p_opts ->> 'skew_hours')::numeric, 0) * interval '1 hour'), v_run::int);
  end if;

  if v_scope = 'api' then
    perform app.apply_pos_sync_scope (v_run, v_confirmed);
  elsif v_scope = 'direct_same' then
    perform app.ingest_pos_batch (v_run, '[]'::jsonb, '[]'::jsonb, jsonb_build_object('from', v_from));
  elsif v_scope = 'direct_late' then
    perform app.ingest_pos_batch (v_run, '[]'::jsonb, '[]'::jsonb, jsonb_build_object('from', v_from + interval '2 days'));
  end if;

  if v_crash = 'scope' then
    return jsonb_build_object('run', v_run, 'from', v_from, 'at', v_at, 'crashed', true, 'complete', false);
  end if;

  if coalesce(p_opts ->> 'finish', 'ok') = 'ok' then
    v_finish := app.finish_pos_sync_period (v_run, 'ok', null, null);
    v_complete := (v_finish ->> 'complete')::boolean;
  elsif p_opts ->> 'finish' = 'failed' then
    v_finish := app.finish_pos_sync_period (v_run, 'failed', null, 'test');
  else
    return jsonb_build_object('run', v_run, 'from', v_from, 'at', v_at, 'crashed', true, 'complete', false);
  end if;

  return jsonb_build_object(
    'run', v_run,
    'from', v_from,
    'at', v_at,
    'crashed', false,
    'complete', v_complete,
    'status', v_finish ->> 'status'
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- The oracle. It does not use the server's from: it works out its own from
-- from the marks that existed before the run. Whenever a run has the mark, the
-- mirror must equal the source for everything from the history start on that
-- existed when the run began, except changes to orders older than that from
-- (the limit that the design names).
-- ----------------------------------------------------------------------------
create function pg_temp.check_run (
  p_run bigint,
  p_at timestamptz,
  p_full boolean default false
) returns text language plpgsql as $$
declare
  v_h timestamptz := app.pos_sync_history_start ();
  v_last timestamptz;
  v_ref timestamptz;
  r record;
  v_fresh timestamptz;
  v_cov record;
begin
  select
    max(mark.started_at)
  into v_last
  from
    app.pos_sync_complete_runs mark
  where
    mark.run_id <> p_run;

  v_ref := case
    when p_full
    or v_last is null then v_h
    else greatest(v_h, least(p_at - interval '35 days', v_last - interval '1 day'))
  end;

  for r in
    select
      o.id,
      o.shift_id,
      o.ordered_at,
      o.total,
      o.v,
      o.deleted,
      m.id as mid,
      m.ordered_at as mt,
      m.missing_from_pos as mmiss,
      m.content_hash as mh,
      m.shift_id as msh
    from
      src_order o
      left join app.pos_orders m on m.id = o.id
    where
      o.born <= p_at
      and greatest(o.ordered_at, coalesce(m.ordered_at, '-infinity'::timestamptz)) >= v_h
  loop
    if not r.deleted then
      if r.mid is not null
      and not r.mmiss
      and r.mh = pg_temp.ohash (r.id, r.v, r.total)
      and r.mt = r.ordered_at
      and r.msh = r.shift_id then
        continue;
      end if;

      -- Older than from, and the mirror does not hold it at or after from.
      if r.ordered_at < v_ref
      and (r.mid is null or r.mmiss or r.mt < v_ref) then
        continue;
      end if;

      return format(
        'order %s differs from the source (source time %s, mirror time %s, missing %s, reference from %s)',
        r.id, r.ordered_at, r.mt, r.mmiss, v_ref
      );
    else
      if r.mid is null
      or r.mmiss
      or r.mt < v_ref then
        continue;
      end if;

      return format(
        'order %s was deleted in the source but is live in the mirror (mirror time %s, reference from %s)',
        r.id, r.mt, v_ref
      );
    end if;
  end loop;

  for r in
    select
      s.id,
      s.opened_at,
      s.closed_at,
      s.is_active,
      m.id as mid,
      m.opened_at as mo,
      m.closed_at as mc,
      m.is_active as ma
    from
      src_shift s
      left join app.pos_shifts m on m.id = s.id
    where
      s.born <= p_at
      and s.opened_at >= v_h
  loop
    if r.mid is null
    or r.mo <> r.opened_at
    or r.mc is distinct from r.closed_at
    or r.ma <> r.is_active then
      return format('shift %s differs from the source', r.id);
    end if;

    if exists (
      select
        1
      from
        src_tx t
      where
        t.shift_id = r.id
        and not exists (
          select
            1
          from
            app.pos_shift_transactions x
          where
            x.shift_id = t.shift_id
            and x.tx_id = t.tx_id
            and x.order_id is not distinct from t.order_id
            and x.amount = t.amount
            and x.occurred_at = t.occurred_at
        )
    )
    or exists (
      select
        1
      from
        app.pos_shift_transactions x
      where
        x.shift_id = r.id
        and not exists (
          select
            1
          from
            src_tx t
          where
            t.shift_id = x.shift_id
            and t.tx_id = x.tx_id
            and t.order_id is not distinct from x.order_id
            and t.amount = x.amount
            and t.occurred_at = x.occurred_at
        )
    ) then
      return format('the transactions of shift %s differ from the source', r.id);
    end if;
  end loop;

  -- The helper that the readers will use agrees with the mark.
  select
    mark.finished_at
  into v_fresh
  from
    app.pos_sync_complete_runs mark
  where
    mark.run_id = p_run;

  for r in
    select
      s.id
    from
      src_shift s
    where
      s.born <= p_at
      and s.opened_at >= v_h
  loop
    select * into v_cov from app.pos_sync_shift_covered (r.id);

    if v_cov.covered is not true
    or v_cov.fresh_since is distinct from v_fresh then
      return format('shift %s is not covered by the run that has the mark', r.id);
    end if;
  end loop;

  return null;
end;
$$;

-- ----------------------------------------------------------------------------
-- The changes of the source between two runs.
-- ----------------------------------------------------------------------------
create function pg_temp.mutate (
  p_now timestamptz,
  p_gap numeric,
  p_iter int,
  p_skew interval
) returns void language plpgsql as $$
declare
  v_dev timestamptz := p_now + p_skew;
  v_n int;
  v_k int;
  v_j int;
  v_id text;
  v_open timestamptz;
  v_close timestamptz;
  v_t timestamptz;
  v_shift text;
  v_order text;
begin
  -- shifts that were open: most are closed now
  update src_shift
  set
    is_active = false,
    closed_at = greatest(opened_at + interval '1 hour', least(v_dev - random () * interval '3 hours', opened_at + interval '14 hours')),
    v = nextval('src_v')
  where
    is_active
    and random () < 0.75;

  v_n := case
    when p_gap <= 3 then 1 + (random () < 0.3)::int
    else least(floor(p_gap)::int, 4)
  end;

  for v_k in 1..v_n loop
    v_id := 'sh-' || p_iter::text || '-' || v_k::text;

    if v_k = v_n then
      v_open := v_dev - random () * interval '10 hours';
    else
      v_open := v_dev - random () * p_gap * interval '1 day';
    end if;

    if v_k = v_n
    and random () < 0.35 then
      perform pg_temp.add_shift (v_id, v_open, null, p_now);
    else
      perform pg_temp.add_shift (v_id, v_open, least(v_open + interval '8 hours', v_dev), p_now);
    end if;

    for v_j in 1..floor(random () * 4)::int loop
      v_t := least(v_open + random () * interval '8 hours', v_dev);

      perform pg_temp.add_order ('o-' || p_iter::text || '-' || v_k::text || '-' || v_j::text, v_id, v_t, p_now, (5 + floor(random () * 20))::numeric);
    end loop;
  end loop;

  -- late orders: they reach the POS now, with an older time
  if random () < 0.3 then
    for v_j in 1..(1 + (random () < 0.4)::int) loop
      v_t := v_dev - (1 + random () * 50) * interval '1 day';

      select
        id
      into v_shift
      from
        src_shift
      where
        opened_at <= v_t
      order by
        opened_at desc
      limit
        1;

      if v_shift is null then
        select id into v_shift from src_shift order by opened_at limit 1;
      end if;

      perform pg_temp.add_order ('o-late-' || p_iter::text || '-' || v_j::text, v_shift, v_t, p_now, 9);
    end loop;
  end if;

  -- a changed time
  if random () < 0.3 then
    select id into v_order from src_order where not deleted order by random () limit 1;

    if v_order is not null then
      update src_order
      set
        ordered_at = v_dev - random () * 20 * interval '1 day',
        v = nextval('src_v')
      where
        id = v_order;
    end if;
  end if;

  -- a changed amount
  if random () < 0.2 then
    select id into v_order from src_order where not deleted order by random () limit 1;

    if v_order is not null then
      update src_order
      set
        total = total + 1,
        v = nextval('src_v')
      where
        id = v_order;
    end if;
  end if;

  -- a deleted order
  if random () < 0.3 then
    select id into v_order from src_order where not deleted order by random () limit 1;

    if v_order is not null then
      update src_order
      set
        deleted = true
      where
        id = v_order;
    end if;
  end if;

  -- a refund in a shift that is open, naming any order (also an old one)
  if random () < 0.35 then
    select id into v_shift from src_shift where is_active order by random () limit 1;
    select id into v_order from src_order where not deleted order by random () limit 1;

    if v_shift is not null
    and v_order is not null then
      insert into
        src_tx (shift_id, tx_id, order_id, amount, occurred_at)
      values
        (v_shift, 'tx-' || nextval('src_v')::text, v_order, 1 + floor(random () * 9), v_dev - random () * interval '3 hours');
    end if;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- One history: activation, then p_iters runs with changes, gaps, crashes,
-- failures, mistakes of the program and late writes of abandoned runs.
-- ----------------------------------------------------------------------------
create function pg_temp.history_body (p_seed int, p_iters int, p_opts jsonb) returns text language plpgsql as $$
declare
  v0 constant timestamptz := '2040-06-01T00:00:00Z';
  v_h timestamptz := '2040-06-01T00:00:00Z'::timestamptz + interval '1 day';
  v_now timestamptz;
  v_skew interval;
  v_gap numeric;
  v_r numeric;
  v_i int;
  v_o jsonb;
  v_res jsonb;
  v_runs int := 0;
  v_marks int := 0;
  v_bug_rate numeric := coalesce((p_opts ->> 'bug_rate')::numeric, 0.2);
  v_kinds text[] := coalesce(array(select jsonb_array_elements_text(p_opts -> 'bug_kinds')), array['skip', 'late_scope', 'same_scope', 'poke']);
  v_kind text;
  v_stale bigint := null;
  v_msg text;
  v_state text;
  v_flag boolean;
  v_stages text[] := array['start', 'page1', 'page2', 'disappeared', 'scope'];
begin
  perform setseed (p_seed::float8 / 1000000.0);
  perform pg_temp.pin (v0);

  insert into
    app.inventory_activation (stock_started_at, request_id, opening_manifest_hash)
  values
    (v0 + interval '3 days', gen_random_uuid (), repeat('a', 32));

  -- the device clock differs from the server clock by less than one day
  v_skew := (random () * 44 - 22) * interval '1 hour';

  perform pg_temp.add_shift ('sh-pre', v0 - interval '10 days', v0 - interval '10 days' + interval '8 hours', v0);
  perform pg_temp.add_order ('o-pre-1', 'sh-pre', v0 - interval '10 days' + interval '1 hour', v0, 11);
  perform pg_temp.add_order ('o-pre-2', 'sh-pre', v0 - interval '10 days' + interval '2 hours', v0, 12);

  v_now := v0 + interval '4 days';

  for v_i in 1..p_iters loop
    v_r := random ();

    v_gap := case
      when v_i = 1 then 0
      when v_r < 0.55 then 1
      when v_r < 0.70 then 2
      when v_r < 0.78 then 3
      when v_r < 0.88 then 10
      when v_r < 0.94 then 40
      else 60
    end;

    v_now := v_now + v_gap * interval '1 day';

    perform pg_temp.pin (v_now);
    perform pg_temp.mutate (v_now, greatest(v_gap, 1), v_i, v_skew);

    v_o := jsonb_build_object('skew_hours', extract(epoch from v_skew) / 3600.0);
    v_r := random ();

    if v_r < 0.10 then
      v_o := v_o || jsonb_build_object('crash', v_stages[1 + floor(random () * 5)::int]);
    elsif v_r < 0.16 then
      v_o := v_o || jsonb_build_object('finish', 'failed');
    elsif v_r < 0.16 + v_bug_rate then
      v_kind := v_kinds[1 + floor(random () * cardinality(v_kinds))::int];

      v_o := v_o || case v_kind
        when 'skip' then jsonb_build_object('skip_shift', 'random')
        when 'late_scope' then jsonb_build_object('scope', 'direct_late')
        when 'same_scope' then jsonb_build_object('scope', 'direct_same')
        else jsonb_build_object('poke_naive', true)
      end;
    end if;

    if random () < 0.25 then
      v_o := v_o || jsonb_build_object('inject', true);
    end if;

    if random () < 0.04 then
      v_o := v_o || jsonb_build_object('full', true);
    end if;

    if v_stale is not null then
      v_o := v_o || jsonb_build_object('stale_run', v_stale);
      v_stale := null;
    end if;

    v_res := pg_temp.sim (pg_temp.cid (v_i), v_o);
    v_runs := v_runs + 1;

    if (v_res ->> 'from')::timestamptz < v_h then
      return format('FAIL seed=%s iter=%s the server chose a from before the history start', p_seed, v_i);
    end if;

    if (v_res ->> 'crashed')::boolean then
      -- the lease protects the dead run for 60 seconds
      v_state := pg_temp.sqlstate_of (format('select app.start_pos_sync_period(%L, false)', pg_temp.cid (5000 + v_i)));

      if v_state not like '55P03%' then
        return format('FAIL seed=%s iter=%s a run that crashed a moment ago was not protected by its lease: %s', p_seed, v_i, v_state);
      end if;

      v_stale := (v_res ->> 'run')::bigint;
    end if;

    select
      exists (
        select
          1
        from
          app.pos_sync_complete_runs mark
        where
          mark.run_id = (v_res ->> 'run')::bigint
      )
    into v_flag;

    if v_flag is distinct from (v_res ->> 'complete')::boolean then
      return format('FAIL seed=%s iter=%s the finish reply and the mark table disagree', p_seed, v_i);
    end if;

    if v_flag then
      v_marks := v_marks + 1;

      v_msg := pg_temp.check_run (
        (v_res ->> 'run')::bigint,
        (v_res ->> 'at')::timestamptz,
        coalesce((v_o ->> 'full')::boolean, false) and not coalesce((v_o ->> 'poke_naive')::boolean, false)
      );

      if v_msg is not null then
        return format('FAIL seed=%s iter=%s %s %s', p_seed, v_i, v_msg, v_o::text);
      end if;
    end if;
  end loop;

  return format('OK runs=%s marks=%s', v_runs, v_marks);
end;
$$;

create function pg_temp.random_histories (
  p_first int,
  p_count int,
  p_iters int,
  p_opts jsonb
) returns text language plpgsql as $$
declare
  v_seed int;
  v_out text;
  v_runs int := 0;
  v_marks int := 0;
  v_m text[];
begin
  for v_seed in p_first..(p_first + p_count - 1) loop
    v_out := pg_temp.isolated (format('select pg_temp.history_body(%s, %s, %L::jsonb)', v_seed, p_iters, p_opts::text));

    if v_out not like 'OK %' then
      return 'seed ' || v_seed::text || ' ' || v_out;
    end if;

    v_m := regexp_match(v_out, 'runs=([0-9]+) marks=([0-9]+)');
    v_runs := v_runs + v_m[1]::int;
    v_marks := v_marks + v_m[2]::int;
  end loop;

  return format('OK histories=%s runs=%s marks=%s', p_count, v_runs, v_marks);
end;
$$;

-- Runs the histories with one function of the mark weakened, in a subtransaction
-- that is rolled back, and returns what the histories said.
create function pg_temp.weakened (
  p_ddl text,
  p_first int,
  p_count int,
  p_opts jsonb
) returns text language plpgsql as $$
declare
  v_out text;
begin
  begin
    execute p_ddl;

    v_out := pg_temp.random_histories (p_first, p_count, 12, p_opts);

    raise exception 'sentinel'
      using errcode = 'P0098', detail = v_out;
  exception
    when others then
      if sqlstate = 'P0098' then
        get stacked diagnostics v_out = pg_exception_detail;

        return v_out;
      end if;

      raise;
  end;
end;
$$;

-- ============================================================================
-- Scenarios on a fixed calendar. Day n runs at R(n); the stock start is on
-- 2040-06-04 and the history start two days before it.
-- ============================================================================
create function pg_temp.r (p_n int) returns timestamptz language sql as $$
  select timestamptz '2040-06-04T00:00:00Z' + p_n * interval '1 day' + interval '1 hour';
$$;

create function pg_temp.activate () returns void language sql as $$
  insert into
    app.inventory_activation (stock_started_at, request_id, opening_manifest_hash)
  values
    ('2040-06-04T00:00:00Z', gen_random_uuid (), repeat('a', 32));
$$;

-- One quiet day: a closed shift and one order, then a run at R(n).
create function pg_temp.day (p_n int, p_opts jsonb default '{}'::jsonb) returns jsonb language plpgsql as $$
declare
  v_res jsonb;
begin
  perform pg_temp.pin (pg_temp.r (p_n));

  if not exists (select 1 from src_shift where id = 'sh-' || p_n::text) then
    perform pg_temp.add_shift ('sh-' || p_n::text, pg_temp.r (p_n) - interval '6 hours', pg_temp.r (p_n) - interval '1 hour', pg_temp.r (p_n));
    perform pg_temp.add_order ('o-' || p_n::text, 'sh-' || p_n::text, pg_temp.r (p_n) - interval '4 hours', pg_temp.r (p_n));
  end if;

  v_res := pg_temp.sim (pg_temp.cid (p_n + 10000 * coalesce((p_opts ->> 'salt')::int, 0)), p_opts);

  return v_res;
end;
$$;

create function pg_temp.flags (p_from int, p_to int) returns text language plpgsql as $$
declare
  v_out text := '';
begin
  for i in p_from..p_to loop
    v_out := v_out || case when (pg_temp.day (i) ->> 'complete')::boolean then 't' else 'f' end;
  end loop;

  return v_out;
end;
$$;

create function pg_temp.flag (p_res jsonb) returns text language sql as $$
  select case when (p_res ->> 'complete')::boolean then 't' else 'f' end;
$$;

-- Each case builds a short chain of complete days and then breaks one thing.
create function pg_temp.sc (p_case text) returns text language plpgsql as $$
declare
  v_res jsonb;
  v_out text := '';
  v_h timestamptz := '2040-06-02T00:00:00Z';
  v_msg text;
begin
  if p_case = 'pre_activation' then
    perform pg_temp.pin (pg_temp.r (0));
    v_res := pg_temp.sim (pg_temp.cid (1));
    v_out := format('from_35_days=%s complete=%s marks=%s', (v_res ->> 'from')::timestamptz = pg_temp.r (0) - interval '35 days', pg_temp.flag (v_res), (select count(*) from app.pos_sync_complete_runs));
    perform pg_temp.activate ();
    v_res := pg_temp.day (1, '{"salt":3}');
    return v_out || format(' first_after_activation_from_history_start=%s complete=%s', (v_res ->> 'from')::timestamptz = v_h, pg_temp.flag (v_res));
  end if;

  perform pg_temp.activate ();

  if p_case = 'control' then
    return pg_temp.flags (1, 3);
  elsif p_case = 'scope_none' then
    v_out := pg_temp.flags (1, 3);
    return v_out || pg_temp.flag (pg_temp.day (4, '{"scope":"none"}'));
  elsif p_case = 'scope_direct_same' then
    v_out := pg_temp.flags (1, 3);
    return v_out || pg_temp.flag (pg_temp.day (4, '{"scope":"direct_same"}'));
  elsif p_case = 'scope_direct_late' then
    v_out := pg_temp.flags (1, 3);
    return v_out || pg_temp.flag (pg_temp.day (4, '{"scope":"direct_late"}'));
  elsif p_case = 'new_shift_skipped' then
    v_out := pg_temp.flags (1, 3);
    return v_out || pg_temp.flag (pg_temp.day (4, '{"skip_shift":"sh-4"}'));
  elsif p_case = 'open_shift_skipped' then
    -- shift sh-open opens on day 1 and stays open; from moves past it on day 40
    perform pg_temp.pin (pg_temp.r (1));
    perform pg_temp.add_shift ('sh-open', pg_temp.r (1) - interval '9 hours', null, pg_temp.r (1));
    v_out := pg_temp.flags (1, 39);
    v_res := pg_temp.day (40, '{"skip_shift":"sh-open"}');
    return (v_out = repeat('t', 39))::text || ':' || pg_temp.flag (v_res);
  elsif p_case = 'open_shift_presented' then
    perform pg_temp.pin (pg_temp.r (1));
    perform pg_temp.add_shift ('sh-open', pg_temp.r (1) - interval '9 hours', null, pg_temp.r (1));
    v_out := pg_temp.flags (1, 39);
    return (v_out = repeat('t', 39))::text || ':' || pg_temp.flag (pg_temp.day (40));
  elsif p_case = 'order_shift_skipped' then
    -- an old closed shift is named by a late order that is in scope on day 40
    v_out := pg_temp.flags (1, 39);
    perform pg_temp.add_order ('o-late', 'sh-1', pg_temp.r (30), pg_temp.r (40));
    return (v_out = repeat('t', 39))::text || ':' || pg_temp.flag (pg_temp.day (40, '{"skip_shift":"sh-1"}'));
  elsif p_case = 'order_shift_presented' then
    v_out := pg_temp.flags (1, 39);
    perform pg_temp.add_order ('o-late', 'sh-1', pg_temp.r (30), pg_temp.r (40));
    v_res := pg_temp.day (40);
    return (v_out = repeat('t', 39))::text || ':' || pg_temp.flag (v_res) || ':' || (select count(*) from app.pos_orders where id = 'o-late')::text;
  elsif p_case = 'order_shift_missing' then
    -- an order whose shift the POS side does not have: the program cannot present it
    v_out := pg_temp.flags (1, 2);
    perform pg_temp.add_order ('o-ghost', 'sh-ghost', pg_temp.r (3) - interval '2 hours', pg_temp.r (3));
    v_out := v_out || pg_temp.flag (pg_temp.day (3));
    perform pg_temp.add_shift ('sh-ghost', pg_temp.r (3) - interval '5 hours', pg_temp.r (3) - interval '1 hour', pg_temp.r (3));
    return v_out || pg_temp.flag (pg_temp.day (4));
  elsif p_case = 'first_run_from_too_late' then
    v_out := pg_temp.flag (pg_temp.day (1, jsonb_build_object('poke_from', v_h + interval '1 day')));
    return v_out || pg_temp.flag (pg_temp.day (2, '{"salt":1}'));
  elsif p_case = 'gap_without_chain' then
    v_out := pg_temp.flags (1, 40);
    v_res := pg_temp.day (100, '{"poke_naive":true}');
    return (v_out = repeat('t', 40))::text || ':' || pg_temp.flag (v_res);
  elsif p_case = 'gap_with_chain' then
    v_out := pg_temp.flags (1, 40);
    v_res := pg_temp.day (100);
    v_msg := pg_temp.check_run ((v_res ->> 'run')::bigint, (v_res ->> 'at')::timestamptz);
    return pg_temp.flag (v_res) || ':' || coalesce(v_msg, 'matches')
      || ':' || ((v_res ->> 'from')::timestamptz = pg_temp.r (40) - interval '1 day')::text;
  elsif p_case = 'failed_run' then
    v_out := pg_temp.flags (1, 3);
    v_res := pg_temp.day (4, '{"finish":"failed"}');
    v_out := v_out || pg_temp.flag (v_res);
    v_res := pg_temp.day (5);
    return v_out || pg_temp.flag (v_res) || ':' || (select count(*) from app.pos_sync_complete_runs)::text;
  elsif p_case = 'abandoned_run' then
    v_out := pg_temp.flags (1, 3);
    v_res := pg_temp.day (4, '{"crash":"scope"}');
    v_out := v_out || pg_temp.flag (v_res);
    v_res := pg_temp.day (5);
    return v_out || pg_temp.flag (v_res) || ':' || (select count(*) from app.pos_sync_complete_runs)::text;
  elsif p_case = 'from_series' then
    declare
      v_from timestamptz;
      v_all_ok boolean := true;
      v_d1 boolean;
      v_d2 boolean;
      v_d33 boolean;
      v_d34 boolean;
      v_d45 boolean;
      v_complete int := 0;
    begin
      for i in 1..45 loop
        v_res := pg_temp.day (i);
        v_from := (v_res ->> 'from')::timestamptz;
        v_all_ok := v_all_ok and v_from >= v_h;
        v_complete := v_complete + (case when (v_res ->> 'complete')::boolean then 1 else 0 end);

        if i = 1 then v_d1 := v_from = v_h; end if;
        if i = 2 then v_d2 := v_from = v_h; end if;
        if i = 32 then v_d33 := v_from = v_h; end if;
        if i = 33 then v_d34 := v_from = pg_temp.r (33) - interval '35 days'; end if;
        if i = 45 then v_d45 := v_from = pg_temp.r (45) - interval '35 days'; end if;
      end loop;

      return format('first=%s second=%s day32=%s day33=%s day45=%s never_before_history_start=%s complete=%s', v_d1, v_d2, v_d33, v_d34, v_d45, v_all_ok, v_complete);
    end;
  elsif p_case = 'full_kind' then
    v_out := pg_temp.flags (1, 40);
    v_res := pg_temp.day (41, '{"full":true}');
    v_msg := pg_temp.check_run ((v_res ->> 'run')::bigint, (v_res ->> 'at')::timestamptz, true);
    return format(
      'from_is_history_start=%s mode=%s complete=%s oracle=%s',
      (v_res ->> 'from')::timestamptz = v_h,
      (select mode from app.pos_sync_runs where id = (v_res ->> 'run')::bigint),
      pg_temp.flag (v_res),
      coalesce(v_msg, 'matches')
    );
  elsif p_case = 'cover_series' then
    declare
      v_c43 text;
      v_c400 text;
      v_marks bigint;
    begin
      for i in 1..400 loop
        v_res := pg_temp.day (i);

        if i = 43 then
          select format('%s/%s', covered, fresh_since = (select max(finished_at) from app.pos_sync_complete_runs)) into v_c43 from app.pos_sync_shift_covered ('sh-1');
        end if;
      end loop;

      select format('%s/%s', covered, fresh_since = (select max(finished_at) from app.pos_sync_complete_runs)) into v_c400 from app.pos_sync_shift_covered ('sh-1');
      select count(*) into v_marks from app.pos_sync_complete_runs;

      return format('day43=%s day400=%s marks=%s last_from_is_35_days=%s', v_c43, v_c400, v_marks, (v_res ->> 'from')::timestamptz = pg_temp.r (400) - interval '35 days');
    end;
  elsif p_case like 'kill_%' then
    declare
      v_stage text := substr(p_case, 6);
      v_refused text;
      v_run bigint;
    begin
      v_out := pg_temp.flags (1, 39);
      perform pg_temp.add_order ('o-m', 'sh-39', pg_temp.r (39) - interval '5 hours', pg_temp.r (39));
      perform pg_temp.add_order ('o-x', 'sh-39', pg_temp.r (39) - interval '5 hours', pg_temp.r (39));
      v_res := pg_temp.day (39, '{"salt":7}');
      -- after the clean run: one order moves to before the next from, one is deleted, a new one arrives
      update src_order set ordered_at = pg_temp.r (40) - interval '36 days', v = nextval('src_v') where id = 'o-m';
      update src_order set deleted = true where id = 'o-x';
      perform pg_temp.add_order ('o-new', 'sh-39', pg_temp.r (40) - interval '3 hours', pg_temp.r (40));
      v_res := pg_temp.day (40, jsonb_build_object('crash', v_stage, 'salt', 1));
      v_run := (v_res ->> 'run')::bigint;
      perform pg_temp.pin (pg_temp.r (40) + interval '30 seconds');
      v_refused := pg_temp.sqlstate_of (format('select app.start_pos_sync_period(%L, false)', pg_temp.cid (777)));
      perform pg_temp.pin (pg_temp.r (40) + interval '61 seconds');
      v_res := pg_temp.sim (pg_temp.cid (778), jsonb_build_object('stale_run', v_run));
      v_msg := pg_temp.check_run ((v_res ->> 'run')::bigint, (v_res ->> 'at')::timestamptz);
      return format(
        'first39=%s crashed=%s refused_30s=%s next_press_61s=%s oracle=%s moved_kept=%s deleted_marked=%s',
        v_out = repeat('t', 39),
        (select status || '/' || coalesce(error, '') from app.pos_sync_runs where id = v_run),
        left(v_refused, 5),
        pg_temp.flag (v_res),
        coalesce(v_msg, 'matches'),
        (select not missing_from_pos from app.pos_orders where id = 'o-m'),
        (select missing_from_pos from app.pos_orders where id = 'o-x')
      );
    end;
  elsif p_case = 'empty_shift' then
    v_out := pg_temp.flags (1, 2);
    perform pg_temp.add_shift ('sh-empty', pg_temp.r (3) - interval '3 hours', pg_temp.r (3) - interval '2 hours', pg_temp.r (3));
    v_res := pg_temp.day (3);
    return v_out || pg_temp.flag (v_res) || ':' || (select covered::text from app.pos_sync_shift_covered ('sh-empty')) || ':' || (select count(*) from app.pos_shifts where id = 'sh-empty')::text;
  elsif p_case = 'empty_shift_never_read' then
    -- The limit of the check: a new shift with no order that the program never
    -- reads is not in the mirror, so the server cannot know it was missed.
    v_out := pg_temp.flags (1, 2);
    perform pg_temp.add_shift ('sh-empty', pg_temp.r (3) - interval '3 hours', pg_temp.r (3) - interval '2 hours', pg_temp.r (3));
    v_res := pg_temp.day (3, '{"skip_shift":"sh-empty"}');
    return v_out || pg_temp.flag (v_res) || ':' || (select count(*) from app.pos_shifts where id = 'sh-empty')::text;  elsif p_case = 'refund_only' then
    perform pg_temp.add_shift ('sh-pre', pg_temp.r (0) - interval '20 days', pg_temp.r (0) - interval '20 days' + interval '8 hours', pg_temp.r (0));
    perform pg_temp.add_order ('o-pre', 'sh-pre', pg_temp.r (0) - interval '20 days' + interval '2 hours', pg_temp.r (0));
    perform pg_temp.add_shift ('sh-ro', pg_temp.r (1) - interval '5 hours', pg_temp.r (1) - interval '1 hour', pg_temp.r (1));
    perform pg_temp.add_tx ('sh-ro', 'tx-ro', 'o-pre', 4, pg_temp.r (1) - interval '2 hours');
    v_res := pg_temp.day (1);
    v_msg := pg_temp.check_run ((v_res ->> 'run')::bigint, (v_res ->> 'at')::timestamptz);
    return format(
      'complete=%s oracle=%s pre_order_in_mirror=%s pre_shift_in_mirror=%s refund_revisions=%s covered=%s',
      pg_temp.flag (v_res),
      coalesce(v_msg, 'matches'),
      (select count(*) from app.pos_orders where id = 'o-pre'),
      (select count(*) from app.pos_shifts where id = 'sh-pre'),
      (select count(*) from app.pos_refund_revisions where tx_id = 'tx-ro'),
      (select covered::text from app.pos_sync_shift_covered ('sh-ro'))
    );  end if;

  return 'unknown case ' || p_case;
end;
$$;

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('control')$$),
    'ttt',
    'control'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('scope_none')$$),
    'tttf',
    'scope none'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('scope_direct_same')$$),
    'tttf',
    'scope same'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('scope_direct_late')$$),
    'tttf',
    'scope late'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('new_shift_skipped')$$),
    'tttf',
    'new shift skipped'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('open_shift_skipped')$$),
    'true:f',
    'open shift skipped'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('open_shift_presented')$$),
    'true:t',
    'open shift presented'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('order_shift_skipped')$$),
    'true:f',
    'order shift skipped'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('order_shift_presented')$$),
    'true:t:1',
    'order shift presented'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('order_shift_missing')$$),
    'ttft',
    'order shift missing'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('first_run_from_too_late')$$),
    'ft',
    'first run too late'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('gap_without_chain')$$),
    'true:f',
    'gap w/o chain'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('gap_with_chain')$$),
    't:matches:true',
    'gap with chain'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('failed_run')$$),
    'tttft:4',
    'failed run'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('abandoned_run')$$),
    'tttft:4',
    'abandoned'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('pre_activation')$$),
    'from_35_days=t complete=f marks=0 first_after_activation_from_history_start=t complete=t',
    'before activation from is 35 days ago and no run has the mark; the first run after it reads from the history start and has it'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('from_series')$$),
    'first=t second=t day32=t day33=t day45=t never_before_history_start=t complete=45',
    'from is the history start for 33 days, then 35 days ago after a normal day, never before the history start, and every day is complete'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('full_kind')$$),
    'from_is_history_start=t mode=period_full complete=t oracle=matches',
    'the full kind reads from the history start and has the mark'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('cover_series')$$),
    'day43=t/t day400=t/t marks=400 last_from_is_35_days=t',
    'day 1 stays covered and fresh on day 43 and on day 400 with a run every day'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('empty_shift')$$),
    'ttt:true:1',
    'an empty shift that the program read is in the mirror and covered'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('empty_shift_never_read')$$),
    'ttt:0',
    'LIMIT: a new empty shift that the program never read is not known to the server, so no mark can be refused for it'
  );

select
  is (
    pg_temp.isolated ($$select pg_temp.sc('refund_only')$$),
    'complete=t oracle=matches pre_order_in_mirror=1 pre_shift_in_mirror=1 refund_revisions=1 covered=true',
    'a shift with only a refund of an order from before the history start brings that order into the mirror'
  );

select
  is (
    pg_temp.isolated (format($$select pg_temp.sc('kill_%s')$$, stage)),
    'first39=t crashed=failed/abandoned refused_30s=55P03 next_press_61s=t oracle=matches moved_kept=t deleted_marked=t',
    'the program is killed at ' || stage || ': the next press works after the lease and the mirror equals the source'
  )
from
  unnest(
    array['start', 'page1', 'page2', 'disappeared', 'scope']
  ) as stage;

-- ============================================================================
-- A hundred random histories. A failing history prints its seed.
-- ============================================================================
create temp table t_hist (k text primary key, r text);

insert into
  t_hist (k, r)
values
  (
    'main',
    pg_temp.random_histories (1, 100, 12, '{}')
  );

select
  diag ('random histories: ' || r)
from
  t_hist
where
  k = 'main';

select
  matches (
    r,
    '^OK histories=100 ',
    'a hundred random histories: whenever a run has the mark, the mirror equals the source'
  )
from
  t_hist
where
  k = 'main';

select
  ok (
    (regexp_match(r, 'runs=([0-9]+) marks=([0-9]+)')) [2]::int * 2 > (regexp_match(r, 'runs=([0-9]+) marks=([0-9]+)')) [1]::int,
    'more than half of the runs in the histories have the mark, so the check is not empty'
  )
from
  t_hist
where
  k = 'main';

-- The same histories with the mistakes of the program turned up: the intact
-- code still passes.
insert into
  t_hist (k, r)
values
  (
    'intact-bugs',
    pg_temp.random_histories (1000, 40, 12, '{"bug_rate":0.5}')
  );

select
  matches (
    r,
    '^OK histories=40 ',
    'with the mistakes of the program turned up, the intact marks still hold'
  )
from
  t_hist
where
  k = 'intact-bugs';

-- Break one condition of the mark at a time, in a subtransaction that is rolled
-- back. The histories must notice.
insert into
  t_hist (k, r)
values
  (
    'weak-shifts',
    pg_temp.weakened (
      $ddl$create or replace function app.pos_sync_shifts_ok (p_run_id bigint) returns boolean language sql security definer
         set search_path = '' as $f$ select true $f$$ddl$,
      1000,
      100,
      '{"bug_rate":0.5,"bug_kinds":["skip"]}'
    )
  ),
  (
    'weak-chain',
    pg_temp.weakened (
      $ddl$create or replace function app.pos_sync_stands_on (p_run_id bigint) returns table (ok boolean, based_on_run_id bigint) language sql security definer
         set search_path = '' as $f$
           select true, (select m.run_id from app.pos_sync_complete_runs m where m.run_id <> p_run_id order by m.started_at desc limit 1)
         $f$$ddl$,
      1000,
      100,
      '{"bug_rate":0.5,"bug_kinds":["poke"]}'
    )
  ),
  (
    'weak-scope',
    pg_temp.weakened (
      $ddl$create or replace function app.pos_sync_scope_ok (p_run_id bigint) returns boolean language sql security definer
         set search_path = '' as $f$
           select coalesce((select r.scope_applied from app.pos_sync_runs r where r.id = p_run_id), false)
         $f$$ddl$,
      1000,
      100,
      '{"bug_rate":0.5,"bug_kinds":["late_scope","same_scope"]}'
    )
  );

select
  diag ('weakened ' || k || ': ' || r)
from
  t_hist
where
  k like 'weak-%'
order by
  k;

select
  ok (
    r not like 'OK %',
    'breaking one condition of the mark is noticed (' || k || ')'
  )
from
  t_hist
where
  k like 'weak-%'
order by
  k;

select
  matches (
    r,
    '^OK histories=20 ',
    'after the weakened subtransactions were rolled back, the intact code passes again'
  )
from
  (
    select
      pg_temp.random_histories (1000, 20, 12, '{"bug_rate":0.5}') as r
  ) as x;

select
  *
from
  finish ();

rollback;

-- The rolled back rows stay behind as dead pages, hundreds of them in a table
-- that is nearly empty in this database. Later files measure how many pages a
-- call reads, so this file cleans up.
vacuum app.pos_shifts,
app.pos_sync_runs,
app.pos_sync_run_orders,
app.pos_order_snapshots,
app.pos_orders,
app.pos_order_lines;
