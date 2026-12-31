-- PR 63 round 8w.
-- N: a new entry is a new event. P: the open value of the pieces of one event is
-- a function of its total and the open quantities. W: one window per posting.
-- M: the ledger clock strictly increases and knows every stored time. D: the
-- decision queue shows a token that the writer accepts.
-- Scene numbers are worked out by hand. Every scene opens its own stock and
-- leaves nothing behind.
begin;

create extension if not exists pgtap
with
  schema extensions;

set
  local search_path = public,
  extensions;

select
  no_plan ();

select
  set_config('app.test_clock', '2026-10-01 08:00:00+00', true);

insert into
  auth.users (
    instance_id,
    id,
    aud,
    role,
    email,
    encrypted_password,
    email_confirmed_at,
    confirmation_token,
    recovery_token,
    email_change_token_new,
    email_change
  )
values
  (
    '00000000-0000-4000-8000-000000000000',
    'cf000000-0000-4000-8000-0000000000f1',
    'authenticated',
    'authenticated',
    'round8w@theshark.test',
    '',
    '2026-01-01 00:00:00+00',
    '',
    '',
    '',
    ''
  );

insert into
  app.owner (user_id)
values
  ('cf000000-0000-4000-8000-0000000000f1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"cf000000-0000-4000-8000-0000000000f1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('cf000000-0000-4000-8000-0000000000f4', 'A'),
  ('cf000000-0000-4000-8000-0000000000f5', 'B');

insert into
  app.stock_items (
    id,
    name,
    kind,
    base_unit,
    count_frequency,
    loss_pct
  )
values
  (
    'cf000000-0000-4000-8000-0000000000f6',
    '8w M',
    'fish_mixed',
    'kg',
    'daily',
    0
  );

insert into
  app.stock_items (
    id,
    name,
    kind,
    base_unit,
    count_frequency,
    loss_pct,
    parent_item_id
  )
select
  k.id,
  '8w ' || k.name,
  case
    when k.name = 'A' then 'fish_size'
    else 'seafood'
  end,
  'kg',
  'daily',
  0,
  case
    when k.name = 'A' then 'cf000000-0000-4000-8000-0000000000f6'::uuid
  end
from
  t_item k;

-- Opening of A and B (10 kg at 10 unless said otherwise) and of M, then the
-- activation.
create function pg_temp.open (
  p_qty numeric default 10,
  p_cost text default '10'
) returns void language plpgsql as $$
begin
  perform set_config('app.test_clock', '2026-10-01 08:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_opening_stock('2026-10-01T08:00:00Z',
    (select jsonb_agg(jsonb_build_object('item_id', k.id,
        'quantity', case when k.name = 'A' then p_qty::text else '10' end, 'unit', 'kg',
        'unit_cost', case when k.name = 'A' then p_cost when k.name = 'M' then '50' else '10' end,
        'expected_base_unit', 'kg', 'expected_factor', '1'))
      from (select id, name from t_item union all select 'cf000000-0000-4000-8000-0000000000f6'::uuid, 'M') k),
    gen_random_uuid());
  perform app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(), '{}'::uuid[]);
end;
$$;

create function pg_temp.at (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, true), set_config('app.t_change_chosen', '', true);
$$;

create function pg_temp.id (p_name text) returns uuid language sql as $$
  select id from t_item where name = p_name;
$$;

create function pg_temp.waste (
  p_at timestamptz,
  p_item text,
  p_qty numeric,
  p_reason text default 'spoilage'
) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_strip_nulls(jsonb_build_object('occurred_at', p_at, 'reason_code', p_reason,
    'explanation', case when p_reason = 'other' then 'x' end,
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id(p_item), 'quantity', p_qty::text, 'unit', 'kg'))))) ->> 'document_id';
$$;

create function pg_temp.correct (
  p_doc text,
  p_at timestamptz,
  p_lines jsonb,
  p_reason text default 'spoilage'
) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_strip_nulls(jsonb_build_object('predecessor_id', p_doc, 'occurred_at', p_at, 'reason_code', p_reason,
    'explanation', case when p_reason = 'other' then 'x' end,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id(e.key), 'quantity', e.value #>> '{}', 'unit', 'kg') order by e.key) from jsonb_each(p_lines) e)))) ->> 'document_id';
$$;

create function pg_temp.buy (p_at timestamptz, p_lines jsonb) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_purchase (jsonb_build_object('request_id', gen_random_uuid(), 'purchased_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id(e.key), 'quantity', e.value ->> 0, 'unit', 'kg', 'amount_paid', e.value ->> 1,
      'expected_base_unit', 'kg', 'expected_factor', '1') order by e.key desc) from jsonb_each(p_lines) e)));
$$;

create function pg_temp.map_item (p_pos text, p_item uuid) returns void language plpgsql as $$
declare v_tok text; v_cid bigint;
begin
  insert into app.costing_changes (request_id, kind, payload, result) values (gen_random_uuid(), 'owner', '{}'::jsonb, '{}'::jsonb) returning id into v_cid;
  if not exists (select 1 from app.item_loss_versions where item_id = p_item and superseded_change_id is null) then
    insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct) values ('2000-01-01 00:00:00+00', v_cid, p_item, 0);
  end if;
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8u');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8u');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8u');
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid(), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8u');
  end if;
end;
$$;

create function pg_temp.drain () returns void language plpgsql as $$
declare v_res jsonb; v_head jsonb; v_i int := 0;
begin
  loop
    v_i := v_i + 1; exit when v_i > 60;
    perform set_config('app.t_change_chosen', '', true);
    if exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
      perform app.run_accounting_work (gen_random_uuid(), 1, null, null); continue;
    end if;
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    v_res := app.run_accounting_work (gen_random_uuid(), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::int);
    exit when v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated');
  end loop;
end;
$$;

create function pg_temp.sell (
  p_oid text,
  p_at timestamptz,
  p_lines jsonb,
  p_rev int,
  p_status text default 'complete'
) returns void language plpgsql as $$
declare v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-8u', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', p_oid, 'order_number', 9101, 'shift_id', 'sh-8u', 'status', p_status, 'order_type', 'hall', 'payment_type', 'cash',
      'ordered_at', p_at, 'subtotal', 100, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 100,
      'financial_revision', p_rev, 'last_financial_operation_key', 'op-' || p_rev, 'pos_update_time', current_setting('app.test_clock')::timestamptz,
      'content_hash', repeat(substr(md5(p_oid || ':' || p_rev::text), 1, 2), 32),
      'lines', coalesce((select jsonb_agg(jsonb_build_object('line_id', 'l-' || e.key, 'item_id', 'dish-' || e.key, 'item_name', 'dish-' || e.key, 'size_name', null,
        'quantity', e.value, 'unit_price', 0, 'line_total', 0, 'options', '[]'::jsonb) order by e.key) from jsonb_each(p_lines) e), '[]'::jsonb))),
    null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  perform pg_temp.drain ();
end;
$$;

create function pg_temp.line (p_bucket text) returns numeric language sql as $$
  select coalesce(-sum(coalesce(s.amount, sm.total_cost)), 0)::numeric(14, 2)
  from app.stock_movements sm
  left join app.stock_movements t on t.id = sm.adjusts_movement_id
  left join app.reversal_settlement_splits s on s.reversal_movement_id = sm.id
  where coalesce(s.bucket, sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) = p_bucket;
$$;

create function pg_temp.count (p_at timestamptz, p_lines jsonb) returns text language plpgsql as $$
declare v_payload jsonb; v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_payload := jsonb_build_object('request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (e.key), 'counted_qty', e.value #>> '{}', 'expected_base_unit', 'kg') order by e.key desc) from jsonb_each(p_lines) e));
  perform app.record_count (v_payload);
  v_run := app.start_pos_sync_run ('window35');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-8u', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set started_at = greatest(r.started_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '2 seconds')
  where r.id = v_run;
  return app.record_count (v_payload) ->> 'status';
end;
$$;

create function pg_temp.take_back (p_doc text) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_build_object('predecessor_id', p_doc, 'lines', '[]'::jsonb));
$$;

-- What a second walk of each kind must leave untouched.
-- What a second walk of each kind must leave untouched: rows, balances, period
-- revisions, the open pieces with their value, and the checkpoints at one cut.
create function pg_temp.snap () returns text language sql as $$
  select concat_ws(' # ',
    (select md5(string_agg(concat_ws('|', sm.id, sm.item_id, sm.occurred_at, sm.quantity, sm.total_cost, sm.posting_bucket), ',' order by sm.id)) from app.stock_movements sm),
    (select string_agg(concat_ws('|', k.name, b.on_hand_qty::numeric(20, 6), b.on_hand_value), ' ' order by k.name) from app.item_balances b join t_item k on k.id = b.item_id),
    (select md5(string_agg(concat_ws('|', r.source_movement_id, r.shift_id, r.bucket, r.amount, r.item_id), ',' order by r.source_movement_id, r.bucket, r.amount, r.id)) from app.period_revisions r),
    (select 'q ' || string_agg(concat_ws('|', q.piece_id, q.qty_uncovered, q.value_uncovered), ',' order by q.piece_id) from app.open_deficit_queue q),
    (select 'd ' || string_agg(concat_ws('|', d.movement_id, d.qty_uncovered, d.value_uncovered), ',' order by d.movement_id) from app.provisional_deficits d where d.qty_uncovered > 0));
$$;

create function pg_temp.walks_change_nothing () returns boolean language plpgsql as $$
declare v_s0 text; v_s1 text; v_s2 text; v_items uuid[]; v_digests int;
begin
  select array_agg(id) || 'cf000000-0000-4000-8000-0000000000f6'::uuid into v_items from t_item;
  v_s0 := pg_temp.snap();
  begin
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s1 := pg_temp.snap();
    create temp table w_cp on commit drop as
      select item_id, cut_occurred_at, max_movement_id, digest from app.replay_checkpoints c
      where not exists (select 1 from app.replay_checkpoint_invalidations i where i.checkpoint_id = c.id);
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, 'entry_8u_full' from app.replay_checkpoints cp
    where not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s2 := pg_temp.snap();
    select count(*) into v_digests
    from w_cp a
    join app.replay_checkpoints c on c.item_id = a.item_id and c.cut_occurred_at = a.cut_occurred_at
      and c.max_movement_id = a.max_movement_id and c.digest <> a.digest
    where not exists (select 1 from app.replay_checkpoint_invalidations i where i.checkpoint_id = c.id);
    raise exception using errcode = 'ZZ002';
  exception when sqlstate 'ZZ002' then null;
  end;
  return v_s1 = v_s0 and v_s2 = v_s0 and v_digests = 0;
end;
$$;

create function pg_temp.told () returns text language sql as $$
  select format('%s cogs=%s waste=%s count=%s audit=%s work=%s walks=%s',
    (select string_agg(format('%s %s/%s', k.name, b.on_hand_qty::numeric(12, 2), b.on_hand_value), ' ' order by k.name)
      from app.item_balances b join t_item k on k.id = b.item_id),
    pg_temp.line('cogs'), pg_temp.line('waste'), pg_temp.line('count'),
    (select count(*) from app.audit_accounting_state()),
    (select count(*) from app.accounting_work_queue q where q.eligible)
      + (select count(*) from app.accounting_work_state w where w.failed_at is not null),
    case when pg_temp.walks_change_nothing() then 'same' else 'differ' end);
$$;

-- The open pieces, for a look at their values.
create function pg_temp.pieces () returns text language sql as $$
  select coalesce(string_agg(format('%s:%s/%s', k.piece_position, q.qty_uncovered::numeric(12, 2), q.value_uncovered), ' '
    order by q.occurred_at, q.event_position, q.piece_position, q.tie_breaker), '-')
  from app.open_deficit_queue q join app.accounting_piece_keys k on k.id = q.piece_id;
$$;

create function pg_temp.sync () returns void language plpgsql as $$
declare v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_run := app.start_pos_sync_run ('window35');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-8u', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set started_at = greatest(r.started_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '2 seconds')
  where r.id = v_run;
end;
$$;

create temp table w_count (payload jsonb) on
commit
drop;

create function pg_temp.prepare (p_at timestamptz, p_lines jsonb) returns text language plpgsql as $$
declare v_payload jsonb;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_payload := jsonb_build_object('request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (e.key), 'counted_qty', e.value #>> '{}', 'expected_base_unit', 'kg') order by e.key desc) from jsonb_each(p_lines) e));
  delete from w_count;
  insert into w_count values (v_payload);
  return app.record_count (v_payload) ->> 'status';
end;
$$;

create function pg_temp.complete () returns text language plpgsql as $$
declare v_payload jsonb;
begin
  select payload into v_payload from w_count;
  perform set_config('app.t_change_chosen', '', true);
  return app.record_count (v_payload) ->> 'status';
end;
$$;

-- Moves the clock between two statements of one call: after record_waste has
-- read its living movements and before its posting opens.
alter function app.recompute_item_set (uuid[])
rename to recompute_item_set_w;

do $do$
declare v_sig text;
begin
  select pg_get_function_result(p.oid) into v_sig from pg_proc p where p.proname = 'recompute_item_set_w';
  execute format($f$create function app.recompute_item_set (p_items uuid[]) returns %s language plpgsql security definer set search_path = '' as $b$
  begin
    if nullif(current_setting('app.w_jump', true), '') is not null then
      perform set_config('app.test_clock', current_setting('app.w_jump'), true);
      perform set_config('app.w_jump', '', true);
    end if;
    return app.recompute_item_set_w(p_items);
  end $b$$f$, v_sig);
end $do$;

-- N (finding 1). The old entry of A is returned in full by a closed
-- correction; A entered again is a new entry, and it stands after what was
-- written before it.
create function pg_temp.new_entry (p_late boolean) returns void language plpgsql as $$
declare d text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-12 10:00+00');
  d := pg_temp.waste('2026-11-12 10:00+00', 'B', 1);
  if not p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', 10); end if;
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"A": 12, "B": 1}');
  if p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', 10); end if;
  perform pg_temp.at('2026-11-13 12:00+00');
  d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"B": 1}');
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"B": 1}');
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"A": 1, "B": 1}');
  perform pg_temp.buy('2026-11-12 11:00+00', '{"A": [10, 100]}');
  perform pg_temp.buy('2026-11-12 12:00+00', '{"A": [1, 50]}');
end;
$$;

-- P (finding 2). 100.10 / 10. A waste of 10.5 is split at the stock; a late
-- waste leaves two open pieces; a purchase of 1 pays part of the first.
create function pg_temp.minimal () returns void language plpgsql as $$
begin
  perform pg_temp.open(10, '10.01');
  perform pg_temp.at('2026-10-03 12:00+00');
  perform pg_temp.waste('2026-10-03 12:00+00', 'A', 10.5);
  perform pg_temp.at('2026-10-03 12:30+00');
  perform pg_temp.waste('2026-10-03 11:00+00', 'A', 1.5);
  perform pg_temp.at('2026-10-03 13:00+00');
  perform pg_temp.buy('2026-10-03 13:00+00', '{"A": [1, 12]}');
  perform pg_temp.at('2026-11-13 12:00+00');
end;
$$;

-- P, with money: the two entries of one waste, then a further waste entered
-- while everything is open or after November 12 has closed.
create function pg_temp.chain (p_closed boolean) returns void language plpgsql as $$
declare d text;
begin
  perform pg_temp.open(8.5, '10.009412');
  perform pg_temp.at('2026-11-12 10:00+00');
  d := pg_temp.waste('2026-11-12 10:00+00', 'B', 1);
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"A": 10, "B": 1}');
  perform pg_temp.at('2026-11-13 12:00+00');
  d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"B": 1}');
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"B": 1}');
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"A": 0.5, "B": 1}');
  perform pg_temp.buy('2026-11-12 11:00+00', '{"A": [0.2, 2]}');
  if p_closed then perform pg_temp.at('2026-12-17 12:00+00'); end if;
  perform pg_temp.waste('2026-11-13 09:00+00', 'A', 1);
  perform pg_temp.at('2026-12-17 12:00+00');
end;
$$;

-- W (finding 3). The living movement of October 10 lies under a document of
-- November 12. The void is read on November 13 and posted on November 14.
create function pg_temp.midnight () returns void language plpgsql as $$
declare d text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-10-10 10:00+00');
  d := pg_temp.waste('2026-10-10 10:00+00', 'A', 2);
  perform pg_temp.at('2026-11-13 12:00+00');
  d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"A": 2}');
  d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"A": 2}');
  perform pg_temp.at('2026-11-13 21:59:59+00');
  perform set_config('app.w_jump', '2026-11-13 22:00:01+00', true);
  perform pg_temp.take_back(d);
end;
$$;

-- Rows of a physical movement dated before the window of their posting.
create function pg_temp.before_window () returns text language sql as $$
  select count(*)::text || ' ' || coalesce(sum(sm.total_cost), 0)::text
  from app.stock_movements sm join app.accounting_runs r on r.id = sm.accounting_run_id
  where sm.occurred_at < r.window_start and not r.historical_authorized
    and sm.movement_type::text not in ('closed_period', 'opening') and sm.reverses_movement_id is not null;
$$;

-- M (finding 4). The server clock goes back 8 minutes; the second return of a
-- waste must stand after the first one.
create function pg_temp.back_clock (p_more boolean) returns void language plpgsql as $$
declare d text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-12 10:00+00');
  d := pg_temp.waste('2026-11-12 10:00+00', 'A', 12);
  perform pg_temp.at('2026-11-13 12:00+00');
  perform pg_temp.buy('2026-11-13 12:00+00', '{"B": [1, 10]}');
  perform pg_temp.at('2026-11-13 11:52+00');
  perform pg_temp.count('2026-11-13 12:00+00', '{"A": 0}');
  d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"A": 1}');
  perform pg_temp.buy('2026-11-13 11:00+00', '{"A": [2, 20]}');
  perform pg_temp.take_back(d);
  if p_more then
    perform pg_temp.at('2026-11-13 13:00+00');
    perform pg_temp.waste('2026-11-11 10:00+00', 'A', 2);
  end if;
end;
$$;

-- M (finding 5). A count prepared at 12:05 and completed after the clock went
-- back to 12:01; a closed waste is entered at 12:02.
create function pg_temp.prepared (p_back boolean) returns void language plpgsql as $$
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-15 11:45+00');
  perform pg_temp.buy('2026-11-15 11:45+00', '{"B": [1, 10]}');
  perform pg_temp.at('2026-11-15 12:05+00');
  perform pg_temp.prepare('2026-11-15 12:05+00', '{"A": 10}');
  perform pg_temp.at('2026-11-15 12:06+00');
  perform pg_temp.sync();
  perform pg_temp.at(case when p_back then '2026-11-15 12:01+00' else '2026-11-15 12:07+00' end::timestamptz);
  perform pg_temp.complete();
  perform pg_temp.at(case when p_back then '2026-11-15 12:02+00' else '2026-11-15 12:08+00' end::timestamptz);
  perform pg_temp.waste('2026-10-02 10:00+00', 'A', 1);
end;
$$;

-- What a scene leaves, and one more fact about it.
create function pg_temp.scene2 (p_sql text, p_more text) returns text language plpgsql as $$
declare v_told text; v_more text;
begin
  begin
    execute p_sql;
    execute p_more into v_more;
    v_told := pg_temp.told();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return v_told || ' | ' || v_more;
    when others then
      return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end;
$$;

-- ---------------------------------------------------------------------------
-- The reproductions of the final review of 8v. Every one of them failed there.
select
  is (
    pg_temp.scene2 ('select pg_temp.new_entry(false)', 'select ''-'''),
    'A 10.00/140.00 B 9.00/90.00 cogs=0.00 waste=120.00 count=0.00 audit=0 work=0 walks=same | -',
    '[N] A taken out in full and entered again is a new entry (the earlier waste entered first)'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.new_entry(true)', 'select ''-'''),
    'A 10.00/140.00 B 9.00/90.00 cogs=0.00 waste=120.00 count=0.00 audit=0 work=0 walks=same | -',
    '[N] the same books when the earlier waste is entered late'
  );

-- 100.10 / 10: demand 12 leaves 2 open at 10.01; a purchase of 1 pays one of
-- them. The open 10.01 is split over the two halves as 5.01 and 5.00.
select
  is (
    pg_temp.scene2 (
      'select pg_temp.minimal()',
      'select pg_temp.pieces()'
    ),
    'A -1.00/-10.01 B 10.00/100.00 cogs=0.00 waste=122.11 count=0.00 audit=0 work=0 walks=same | 1:0.50/5.01 2:0.50/5.00',
    '[P] two open pieces hold the canonical share, whatever way the state was reached'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.chain(false)', 'select ''-'''),
    'A 7.20/72.07 B 9.00/90.00 cogs=0.00 waste=25.01 count=0.00 audit=0 work=0 walks=same | -',
    '[P] the late waste entered while everything is open'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.chain(true)', 'select ''-'''),
    'A 7.20/72.07 B 9.00/90.00 cogs=0.00 waste=25.01 count=0.00 audit=0 work=0 walks=same | -',
    '[P] the same waste entered after November 12 has closed'
  );

select
  is (
    pg_temp.scene2 (
      'select pg_temp.midnight()',
      'select pg_temp.before_window()'
    ),
    'A 10.00/100.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same | 0 0',
    '[W] a void read before Cairo midnight and posted after it writes no row on a closed day'
  );

select
  is (
    pg_temp.scene2 (
      'select pg_temp.back_clock(false)',
      'select ''-'''
    ),
    'A 12.00/120.00 B 11.00/110.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same | -',
    '[M] with the clock 8 minutes back the second return stands after the first'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.back_clock(true)', 'select ''-'''),
    'A 12.00/120.00 B 11.00/110.00 cogs=0.00 waste=20.00 count=-20.00 audit=0 work=0 walks=same | -',
    '[M] and a further closed waste is still accepted'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.prepared(true)', 'select ''-'''),
    'A 9.00/90.00 B 11.00/110.00 cogs=0.00 waste=10.00 count=0.00 audit=0 work=0 walks=same | -',
    '[M] a count completed after the clock went back still stands where it was prepared'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.prepared(false)', 'select ''-'''),
    'A 9.00/90.00 B 11.00/110.00 cogs=0.00 waste=10.00 count=0.00 audit=0 work=0 walks=same | -',
    '[M] the same story with a clock that runs forward'
  );

-- Found by the random part (seed 2213, the same on 8v). A walk gives a movement
-- that is not stored yet its id; it took the id of a movement of another item,
-- so the open units of an order were read as those of a waste document and the
-- order was parked. Books: A 8.5 - 4.5 - 3.1 - 9, B 10 - 4 - 1.1 - 3.
create function pg_temp.borrowed_id () returns void language plpgsql as $$
declare d text;
begin
  perform pg_temp.open(8.5, '10');
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.map_item('dish-B', pg_temp.id('B'));
  perform pg_temp.at('2026-10-02 08:52+00');
  d := pg_temp.waste('2026-10-01 10:00+00', 'A', 6.1);
  perform pg_temp.at('2026-11-07 10:52+00');
  perform app.advance_accounting_window_watermark(app.restatement_window_start());
  perform pg_temp.correct(null, '2026-11-06 07:52+00', '{"A": 3.1, "B": 1.1}');
  perform pg_temp.at('2026-11-07 14:10+00');
  perform pg_temp.correct(d, '2026-10-02 14:10+00', '{"A": 4.5, "B": 4}');
  perform pg_temp.at('2026-11-07 16:25+00');
  perform pg_temp.sell('o1', '2026-11-06 14:25+00', '{"A": 9, "B": 3}', 1, 'complete');
end;
$$;

select
  is (
    pg_temp.scene2 ('select pg_temp.borrowed_id()', 'select ''-'''),
    'A -8.10/-81.00 B 1.90/19.00 cogs=120.00 waste=127.00 count=0.00 audit=0 work=0 walks=same | -',
    '[ids] an order that drives an item below zero next to a closed correction is posted'
  );

-- Rule M, the plain statements. Under one pinned clock every posting has its own
-- instant, a repeated request moves nothing, and a count that is prepared and
-- never completed harms nothing.
savepoint instants;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-10-03 12:00+00');

select
  pg_temp.waste ('2026-10-03 12:00+00', 'A', 1);

select
  pg_temp.waste ('2026-10-03 12:00+00', 'B', 1);

select
  is (
    (
      select
        count(*) - count(distinct t_change)
      from
        app.accounting_runs
    ),
    0::bigint,
    '[M] no two postings share an instant'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements
      where
        movement_type = 'waste'
        and occurred_at > current_setting('app.test_clock')::timestamptz + interval '1 millisecond'
    ),
    0::bigint,
    '[M] a document dated now stands within a millisecond of the clock'
  );

select
  pg_temp.prepare ('2026-10-03 12:00+00', '{"A": 3}');

create temp table t_mark on
commit
drop as
select
  last_instant
from
  app.accounting_window_watermark;

select
  lives_ok (
    $$select app.record_count ((select payload from w_count))$$,
    '[M] a repeated preparation is answered'
  );

select
  is (
    (
      select
        last_instant
      from
        app.accounting_window_watermark
    ),
    (
      select
        last_instant
      from
        t_mark
    ),
    '[M] and it does not move the ledger clock'
  );

select
  pg_temp.at ('2026-10-03 13:00+00');

select
  lives_ok (
    $$select pg_temp.waste ('2026-10-03 13:00+00', 'A', 1)$$,
    '[M] a waste after a count that was never completed is posted'
  );

rollback to savepoint instants;

-- D (the LATER finding). A newer version of a canceled order, dated after the
-- clock, is what a decision is judged against; the queue shows it.
savepoint deferred;

select
  pg_temp.open ();

select
  pg_temp.map_item ('dish-A', pg_temp.id ('A'));

select
  pg_temp.at ('2026-10-03 12:00+00');

select
  pg_temp.sell ('w1', '2026-10-03 10:00+00', '{"A": 2}', 1);

select
  pg_temp.sell (
    'w1',
    '2026-10-03 10:00+00',
    '{"A": 2}',
    2,
    'canceled'
  );

create temp table t_token on
commit
drop as
select
  token
from
  app.order_decision_queue
where
  order_id = 'w1';

select
  pg_temp.sell (
    'w1',
    '2026-10-03 15:00+00',
    '{"A": 3}',
    3,
    'canceled'
  );

select
  throws_ok (
    $$select app.set_order_disposition (gen_random_uuid (), 'w1', 'not_made', (select token from t_token), 'x', null)$$,
    '40001',
    'the order changed since it was loaded',
    '[D] the token of the older version stays refused'
  );

select
  is (
    (
      select
        app.set_order_disposition (
          gen_random_uuid(),
          'w1',
          'not_made',
          (
            select
              token
            from
              app.order_decision_queue
            where
              order_id = 'w1'
          ),
          'x',
          null
        ) ->> 'reason'
    ),
    'not_due',
    '[D] the token the queue shows is accepted'
  );

rollback to savepoint deferred;

-- ---------------------------------------------------------------------------
-- The random part. Each seed is one story of 12 steps over waste documents (new,
-- corrected, dated to a closed day and back, an item taken out and put back,
-- voided), an order (changed, canceled, reopened, decided), purchases with odd
-- cents, counts (at once, or prepared and completed later), sorts, and a clock
-- that moves hours, days or past the window, goes back up to 10 minutes, or
-- crosses Cairo midnight in the middle of a call.
-- After every step: (a, b) a resumed walk and a full walk write nothing and leave
-- movements, balances, period revisions, open pieces with their value and
-- checkpoints as the live writers left them; (c) the audit is empty; (d) the
-- value in stock plus all cost lines is what was bought; (e) no returned row is
-- dated before the window of its posting; (f) no two postings share an instant.
create function pg_temp.r (p_seed int, p_step int, p_k text, p_n int) returns int language sql immutable as $$
  select (('x' || substr(md5(p_seed || ':' || p_step || ':' || p_k), 1, 7))::bit(28)::int) % p_n;
$$;

create function pg_temp.kg (p_seed int, p_step int, p_k text, p_max int) returns numeric language sql immutable as $$
  select 1 + pg_temp.r(p_seed, p_step, p_k, p_max) + (array[0, 0, 0.1, 0.35, 0.5, 0.7])[1 + pg_temp.r(p_seed, p_step, p_k || 'f', 6)];
$$;

create function pg_temp.wrong (p_bought numeric) returns text language plpgsql as $$
declare v_value numeric;
begin
  select sum(on_hand_value) into v_value from app.item_balances;
  return concat_ws('; ',
    (select string_agg(a.check_name || ' ' || a.expected || '/' || a.found, ', ') from app.audit_accounting_state() a),
    case when exists (select 1 from app.accounting_work_state w where w.failed_at is not null) then 'parked' end,
    case when v_value + pg_temp.line('cogs') + pg_temp.line('waste') + pg_temp.line('count') <> p_bought
      then format('money: stock %s cogs %s waste %s count %s bought %s', v_value, pg_temp.line('cogs'), pg_temp.line('waste'), pg_temp.line('count'), p_bought) end,
    case when pg_temp.before_window() <> '0 0' then 'closed day written ' || pg_temp.before_window() end,
    case when (select count(*) <> count(distinct t_change) from app.accounting_runs) then 'shared instant' end,
    case when not pg_temp.walks_change_nothing() then 'walks differ' end);
end;
$$;

-- Returns 'ok', or the first step after which something is wrong, with the story
-- so far. p_trace also lists the story of a good seed.
create function pg_temp.story (p_seed int, p_trace boolean default false) returns text language plpgsql as $$
declare
  v_wall timestamptz := '2026-10-02 09:00:00+00';
  v_high timestamptz := '2026-10-02 09:00:00+00';
  v_at timestamptz;
  v_open numeric := (array[10, 8.5, 6, 3.3])[1 + pg_temp.r(p_seed, 0, 'open', 4)];
  v_cost text := (array['10', '10.01', '10.009412', '7.333333'])[1 + pg_temp.r(p_seed, 0, 'cost', 4)];
  v_bought numeric;
  v_docs text[] := array[null, null]::text[];
  v_dates timestamptz[] := array[null, null]::timestamptz[];
  v_w int;
  v_op int;
  v_move int;
  v_lines jsonb;
  v_log text := '';
  v_step text;
  v_bad text := '';
  v_rev int := 0;
  v_st text := 'complete';
  v_order_at timestamptz;
  v_order_lines jsonb;
  v_pending boolean := false;
  v_qty numeric;
  v_amt numeric;
  v_token text;
  v_state text;
begin
  begin
    perform pg_temp.open(v_open, v_cost);
    select sum(on_hand_value) into v_bought from app.item_balances;
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.map_item('dish-B', pg_temp.id('B'));

    for i in 1..12 loop
      v_move := pg_temp.r(p_seed, i, 'move', 20);
      v_wall := case
        when v_move < 9 then v_high + make_interval(mins => 1 + pg_temp.r(p_seed, i, 'mins', 200))
        when v_move < 12 then v_high + make_interval(days => 1 + pg_temp.r(p_seed, i, 'days', 3))
        when v_move < 14 then v_high + make_interval(days => 33 + pg_temp.r(p_seed, i, 'far', 6))
        -- Back, but not over Cairo midnight: the window of the ledger never
        -- moves back, and a posting with such a clock is refused.
        when v_move < 17 then greatest(v_high - make_interval(mins => 1 + pg_temp.r(p_seed, i, 'back', 9)),
          date_trunc('day', v_high at time zone 'Africa/Cairo') at time zone 'Africa/Cairo')
        when v_move < 18 then v_high
        else ((date_trunc('day', v_high at time zone 'Africa/Cairo') + interval '1 day') at time zone 'Africa/Cairo') - interval '1 second'
      end;
      v_high := greatest(v_high, v_wall);
      perform pg_temp.at(v_wall);
      -- The worker of a running system moves the watermark of the window on.
      -- (A clock that went back over midnight does not take it back.)
      if not exists (select 1 from app.accounting_window_watermark w where w.window_start > app.restatement_window_start()) then
        perform app.advance_accounting_window_watermark(app.restatement_window_start());
      end if;
      if v_move >= 18 then
        v_high := v_wall + interval '2 seconds';
        perform set_config('app.w_jump', v_high::text, true);
      end if;

      -- A document date: now, a little before, or on a day that has closed.
      v_at := case pg_temp.r(p_seed, i, 'date', 5)
        when 0 then v_wall
        when 1 then greatest(v_wall - make_interval(days => 36 + pg_temp.r(p_seed, i, 'old', 9)), '2026-10-01 10:00+00'::timestamptz)
        else greatest(v_wall - make_interval(hours => pg_temp.r(p_seed, i, 'hours', 30)), '2026-10-01 10:00+00'::timestamptz)
      end;

      v_op := case when i = 1 then 0 else pg_temp.r(p_seed, i, 'op', 26) end;
      v_w := 1 + pg_temp.r(p_seed, i, 'doc', 2);
      v_lines := case pg_temp.r(p_seed, i, 'kind', 3)
        when 0 then jsonb_build_object('A', pg_temp.kg(p_seed, i, 'qa', 9))
        when 1 then jsonb_build_object('B', pg_temp.kg(p_seed, i, 'qb', 5))
        else jsonb_build_object('A', pg_temp.kg(p_seed, i, 'qa', 9), 'B', pg_temp.kg(p_seed, i, 'qb', 5))
      end;
      v_step := null;

      begin
        if v_op < 9 then
          -- New, or a correction; a third of the corrections keep the date.
          if v_docs[v_w] is not null and pg_temp.r(p_seed, i, 'keep', 3) = 0 then v_at := v_dates[v_w]; end if;
          v_step := format('waste w%s pred=%s at=%s %s', v_w, coalesce(v_docs[v_w], '-'), v_at, v_lines);
          v_docs[v_w] := pg_temp.correct(v_docs[v_w], v_at, v_lines);
          v_dates[v_w] := v_at;
        elsif v_op < 11 then
          if v_docs[v_w] is not null then
            v_step := format('void w%s %s', v_w, v_docs[v_w]);
            perform pg_temp.take_back(v_docs[v_w]);
            v_docs[v_w] := null;
          end if;
        elsif v_op < 15 then
          v_rev := v_rev + 1;
          if v_rev > 1 then
            v_st := (array['complete', 'complete', 'canceled', 'canceled', 'active'])[1 + pg_temp.r(p_seed, i, 'st', 5)];
          end if;
          if v_order_at is null or (v_st = 'complete' and pg_temp.r(p_seed, i, 'mv', 4) = 0) then v_order_at := v_at; end if;
          if v_order_lines is null or pg_temp.r(p_seed, i, 'same', 3) > 0 then v_order_lines := v_lines; end if;
          v_step := format('order rev=%s at=%s %s %s', v_rev, v_order_at, v_order_lines, v_st);
          perform pg_temp.sell('o1', v_order_at, v_order_lines, v_rev, v_st);
        elsif v_op < 19 then
          v_qty := pg_temp.kg(p_seed, i, 'buy', 7);
          v_amt := round(v_qty * (3 + pg_temp.r(p_seed, i, 'price', 60)) + 0.01 * pg_temp.r(p_seed, i, 'cents', 100), 2);
          v_step := format('buy %s at=%s %s for %s', case when v_w = 1 then 'A' else 'B' end, least(v_at, v_wall), v_qty, v_amt);
          perform pg_temp.buy(least(v_at, v_wall), jsonb_build_object(case when v_w = 1 then 'A' else 'B' end, jsonb_build_array(v_qty, v_amt)));
          v_bought := v_bought + v_amt;
        elsif v_op < 21 then
          v_step := format('count at=%s %s=%s', v_wall, case when v_w = 1 then 'A' else 'B' end, pg_temp.r(p_seed, i, 'found', 12));
          perform pg_temp.count(v_wall, jsonb_build_object(case when v_w = 1 then 'A' else 'B' end, pg_temp.r(p_seed, i, 'found', 12)::text));
        elsif v_op < 23 then
          if v_pending then
            v_step := 'count completed';
            v_pending := false;
            perform pg_temp.sync();
            perform pg_temp.complete();
          else
            v_step := format('count prepared at=%s %s=%s', v_wall, case when v_w = 1 then 'A' else 'B' end, pg_temp.r(p_seed, i, 'found', 12));
            perform pg_temp.prepare(v_wall, jsonb_build_object(case when v_w = 1 then 'A' else 'B' end, pg_temp.r(p_seed, i, 'found', 12)::text));
            v_pending := true;
          end if;
        elsif v_op < 24 then
          v_step := format('sort at=%s', v_at);
          perform set_config('app.t_change_chosen', '', true);
          perform app.record_sort(jsonb_build_object('request_id', gen_random_uuid(),
            'mixed_item_id', 'cf000000-0000-4000-8000-0000000000f6', 'occurred_at', v_at, 'qty_taken', '1',
            'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1'))));
        else
          select token into v_token from app.order_decision_queue where order_id = 'o1';
          if v_token is not null then
            v_step := 'decide ' || (array['made', 'not_made'])[1 + pg_temp.r(p_seed, i, 'dec', 2)];
            perform set_config('app.t_change_chosen', '', true);
            perform app.set_order_disposition(gen_random_uuid(), 'o1', (array['made', 'not_made'])[1 + pg_temp.r(p_seed, i, 'dec', 2)], v_token, 'x', null);
          end if;
        end if;
        perform pg_temp.drain();
      exception when others then
        get stacked diagnostics v_state = returned_sqlstate;
        -- A refusal of input is allowed; the queue's token is never stale. So is
        -- completing a count after a newer count of that item was posted.
        -- (And a closed count surplus of an item with no cost basis: no stock at a
        -- positive average, no seed, no opening price.)
        if v_state = '22023'
        or (v_step = 'count completed' and sqlerrm = 'missing_cost_basis')
        or (v_step = 'count completed' and sqlerrm = 'back-dated movement not supported yet'
          and exists (
            select 1 from w_count c, jsonb_array_elements(c.payload -> 'lines') l
            join app.stock_count_anchors a on a.item_id = (l.value ->> 'item_id')::uuid
            where a.counted_at >= (select r.counted_at_ledger from app.stock_count_requests r
              where r.request_id = (c.payload ->> 'request_id')::uuid)
          )) then
          v_log := v_log || format(' | %s: refused %s (%s)', i, v_step, sqlerrm);
          v_step := null;
        else
          v_bad := format('step %s %s: ERROR %s %s', i, v_step, v_state, sqlerrm);
        end if;
      end;
      perform set_config('app.w_jump', '', true);

      if v_step is not null then
        v_log := v_log || format(' | %s @%s: %s', i, v_wall, v_step);
      end if;
      if v_bad = '' then
        v_bad := pg_temp.wrong(v_bought);
        if v_bad <> '' then v_bad := format('step %s: %s', i, v_bad); end if;
      end if;
      exit when v_bad <> '';
    end loop;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      null;
    when others then
      v_bad := 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
  if p_trace then return coalesce(nullif(v_bad, ''), 'ok') || v_log; end if;
  return case when v_bad = '' then 'ok' else v_bad || v_log end;
end;
$$;

-- Late equals on time (tolerance 0): an earlier waste of A entered before or
-- after another document takes A in, returns it in full and takes it in again.
create function pg_temp.entry_story (p_seed int, p_late boolean) returns text language plpgsql as $$
declare
  d text;
  v_told text;
  v_a numeric := pg_temp.kg(p_seed, 0, 'a', 9);
  v_b numeric := pg_temp.kg(p_seed, 0, 'b', 12);
  v_c numeric := pg_temp.kg(p_seed, 0, 'c', 4);
  v_buy numeric := pg_temp.kg(p_seed, 0, 'd', 9);
  v_amt numeric;
begin
  begin
    v_amt := round(v_buy * (3 + pg_temp.r(p_seed, 0, 'price', 60)) + 0.01 * pg_temp.r(p_seed, 0, 'cents', 100), 2);
    perform pg_temp.open(10, (array['10', '10.01', '10.009412', '7.333333'])[1 + pg_temp.r(p_seed, 0, 'cost', 4)]);
    perform pg_temp.at('2026-11-12 10:00+00');
    d := pg_temp.waste('2026-11-12 10:00+00', 'B', 1);
    if not p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', v_a); end if;
    d := pg_temp.correct(d, '2026-11-12 10:00+00', jsonb_build_object('A', v_b, 'B', 1));
    if p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', v_a); end if;
    perform pg_temp.at('2026-11-13 12:00+00');
    d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"B": 1}');
    d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"B": 1}');
    d := pg_temp.correct(d, '2026-11-12 10:00+00', jsonb_build_object('A', v_c, 'B', 1));
    perform pg_temp.buy('2026-11-12 11:00+00', jsonb_build_object('A', jsonb_build_array(v_buy, v_amt)));
    v_told := pg_temp.told();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return v_told;
    when others then
      return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end;
$$;

create function pg_temp.late_rule (p_seed int) returns text language plpgsql as $$
declare
  v_on_time text := pg_temp.entry_story(p_seed, false);
  v_late text := pg_temp.entry_story(p_seed, true);
begin
  if v_on_time = v_late and v_on_time like '% audit=0 work=0 walks=same' then return 'ok'; end if;
  return format('on time: %s / late: %s', v_on_time, v_late);
end;
$$;

select
  is (
    pg_temp.story (k.seed),
    'ok',
    format('[story] %s', k.seed)
  )
from
  generate_series(1, 14) k (seed);

select
  is (
    pg_temp.late_rule (k.seed),
    'ok',
    format('[late entry] %s', k.seed)
  )
from
  generate_series(1, 6) k (seed);

select
  pass ('all scenes ran');

select
  *
from
  finish ();

rollback;
