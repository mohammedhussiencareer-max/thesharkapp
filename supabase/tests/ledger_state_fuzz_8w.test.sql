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
    (select string_agg(concat_ws('|', k.name, b.on_hand_qty::numeric(20, 6), b.on_hand_value), ' ' order by k.name) from app.item_balances b join t_item k on k.id = b.item_id
      -- A walk gives an item without movements a balance row of nothing.
      where b.on_hand_qty <> 0 or b.on_hand_value <> 0),
    (select md5(string_agg(concat_ws('|', r.source_movement_id, r.shift_id, r.bucket, r.amount, r.item_id), ',' order by r.source_movement_id, r.bucket, r.amount, r.id)) from app.period_revisions r),
    (select 'q ' || string_agg(concat_ws('|', q.piece_id, q.qty_uncovered, q.value_uncovered), ',' order by q.piece_id) from app.open_deficit_queue q),
    (select 'd ' || string_agg(concat_ws('|', d.movement_id, d.qty_uncovered, d.value_uncovered), ',' order by d.movement_id) from app.provisional_deficits d where d.qty_uncovered > 0));
$$;

create function pg_temp.walks_change_nothing () returns boolean language plpgsql as $$
declare v_s0 text; v_s1 text; v_s2 text; v_items uuid[]; v_digests int;
begin
  -- The walks are read at a time that is not behind the last posting.
  perform set_config('app.test_clock', greatest(current_setting('app.test_clock')::timestamptz,
    (select w.last_instant + interval '1 second' from app.accounting_window_watermark w where w.id = 1))::text, true);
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
-- written before it. The writer is called after the time of the document, so both
-- entries stand at exactly that time and their positions decide: a real tie.
create function pg_temp.new_entry (p_late boolean) returns void language plpgsql as $$
declare d text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-12 10:01+00');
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
    'A 10.00/136.36 B 9.00/90.00 cogs=0.00 waste=123.64 count=0.00 audit=0 work=0 walks=same | -',
    '[N] A taken out in full and entered again is a new entry (the earlier waste entered first)'
  );

select
  is (
    pg_temp.scene2 ('select pg_temp.new_entry(true)', 'select ''-'''),
    'A 10.00/136.36 B 9.00/90.00 cogs=0.00 waste=123.64 count=0.00 audit=0 work=0 walks=same | -',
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

-- Round 8z. The sorting page and the count history, computed again from the
-- ledger rows. A sort's sizes hold the value that left the mixed fish; its loss
-- is what the ledger holds as waste on the loss rows. A count shows the rows that
-- it posted, open or closed.
create function pg_temp.pages_wrong () returns text language sql as $$
  with leg as (
    select m.id, m.batch_id, m.quantity, m.total_cost,
      case when m.movement_type = 'closed_period' then m.closed_economic_kind else m.movement_type::text end as kind
    from app.sort_batches b join app.stock_movements m on m.batch_id = b.id
    where m.quantity <> 0
  ), valued as (
    select l.*, l.total_cost + coalesce((
        select sum(r.total_cost) from (
          select a.total_cost, coalesce(a.posting_bucket, a.closed_bucket) as bucket from app.stock_movements a
          where a.adjusts_movement_id = l.id and a.movement_type = 'cost_adjustment'
          union all
          select c.total_cost, coalesce(c.posting_bucket, c.closed_bucket) from app.stock_movements c
          where c.cover_deficit_movement_id = l.id and c.cover_inflow_movement_id is not null) r
        where r.bucket = case when l.kind = 'sort_loss' then 'waste' else 'sort_transfer' end), 0) as value
    from leg l
    where l.kind in ('sort_out', 'sort_in', 'sort_loss')
  ), sorted as (
    select batch_id as id,
      coalesce(-sum(quantity) filter (where kind <> 'sort_in'), 0) as taken,
      coalesce(sum(quantity) filter (where kind = 'sort_in'), 0) as sizes,
      coalesce(-sum(quantity) filter (where kind = 'sort_loss'), 0) as loss,
      coalesce(-sum(value) filter (where kind = 'sort_loss'), 0) as loss_value,
      round(sum(value) filter (where kind = 'sort_in') / nullif(-sum(quantity) filter (where kind = 'sort_out'), 0), 6) as per_kg
    from valued group by batch_id
  ), counted as (
    select c.id,
      -coalesce(sum(m.total_cost) filter (where own.original), 0) as net_shortage,
      coalesce(sum(m.total_cost) filter (where not own.original), 0) as compensated
    from app.stock_counts c
    left join (
      select p.count_id, p.movement_id, p.posting_role = 'original' as original from app.stock_count_postings p
      union all
      select s.source_id::uuid, s.movement_id, true from app.closed_period_sources s
        join app.stock_movements x on x.id = s.movement_id where s.source_kind = 'count' and x.quantity <> 0
    ) own on own.count_id = c.id
    left join app.stock_movements m on m.id = own.movement_id
    group by c.id
  )
  select concat_ws('; ',
    (select string_agg(format('sort shown %s ledger %s', coalesce(concat_ws('/', h.qty_taken, h.sizes_qty, h.loss_qty, h.loss_value, coalesce(h.cost_per_kg::text, 'null')), 'none'),
        concat_ws('/', s.taken, s.sizes, s.loss, s.loss_value, s.per_kg)), ', ')
      from sorted s full join app.sort_history h on h.id = s.id
      where s.id is null or h.id is null or h.qty_taken <> s.taken or h.sizes_qty <> s.sizes or h.loss_qty <> s.loss
        or h.loss_value <> s.loss_value or h.cost_per_kg is null or abs(h.cost_per_kg - s.per_kg) > 0.000001),
    (select string_agg(format('count shown %s-%s+%s ledger %s+%s', h.shortage_value, h.surplus_value, h.compensator_sum, k.net_shortage, k.compensated), ', ')
      from counted k full join app.stock_count_history h on h.id = k.id
      where k.id is null or h.id is null or h.shortage_value - h.surplus_value <> k.net_shortage
        or h.compensator_sum <> k.compensated));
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
    case when not pg_temp.walks_change_nothing() then 'walks differ' end,
    nullif(pg_temp.pages_wrong(), ''));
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
      perform set_config('app.w_seed', 's' || p_seed, true);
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
        -- The last second of a Cairo day: here the clock jumps inside the call.
        perform set_config('app.w_seed', '', true);
        v_high := v_wall + interval '2 seconds';
        perform set_config('app.w_jump', v_high::text, true);
      end if;

      -- A document date: now, a little before, or on a day that has closed.
      v_at := case pg_temp.r(p_seed, i, 'date', 5)
        when 0 then v_wall
        when 1 then greatest(v_wall - make_interval(days => 36 + pg_temp.r(p_seed, i, 'old', 9)), '2026-10-01 10:00+00'::timestamptz)
        else greatest(v_wall - make_interval(hours => pg_temp.r(p_seed, i, 'hours', 30)), '2026-10-01 10:00+00'::timestamptz)
      end;

      -- Every third story sorts early, so that later steps move under a sort.
      v_op := case when i = 1 then 0 when i = 2 and p_seed % 3 = 0 then 23 else pg_temp.r(p_seed, i, 'op', 26) end;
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
          -- Up to 4 kg of the mixed fish, part of it lost.
          v_qty := 1 + pg_temp.r(p_seed, i, 'st', 4);
          v_step := format('sort %s at=%s', v_qty, v_at);
          perform pg_temp.sort(jsonb_build_object('request_id', gen_random_uuid(),
            'mixed_item_id', 'cf000000-0000-4000-8000-0000000000f6', 'occurred_at', v_at, 'qty_taken', v_qty::text,
            'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'),
              'quantity', greatest(v_qty - pg_temp.r(p_seed, i, 'sl', 2), 1)::text))));
        else
          select token into v_token from app.order_decision_queue where order_id = 'o1';
          if v_token is not null then
            v_step := 'decide ' || (array['made', 'not_made'])[1 + pg_temp.r(p_seed, i, 'dec', 2)];
            perform pg_temp.decide((array['made', 'not_made'])[1 + pg_temp.r(p_seed, i, 'dec', 2)], v_token);
          end if;
        end if;
        perform pg_temp.tock();
        perform pg_temp.drain();
      exception when others then
        get stacked diagnostics v_state = returned_sqlstate;
        -- A refusal of input is allowed; the queue's token is never stale. So is
        -- completing a count after a newer count of that item was posted.
        -- (And a closed count surplus of an item with no cost basis: no stock at a
        -- positive average, no seed, no opening price.)
        if v_state = '22023'
        or (v_step like 'count at=%' and sqlerrm = 'back-dated movement not supported yet'
          -- A count booked up to the jitter later than this one's time.
          and (exists (select 1 from app.stock_count_anchors a where a.counted_at >= v_wall - interval '10 minutes')
            or exists (select 1 from app.closed_period_sources s join app.stock_movements b on b.id = s.movement_id
              where s.source_kind = 'count' and b.occurred_at >= v_wall - interval '10 minutes')))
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
    perform set_config('app.w_seed', 'l' || p_seed, true);
    perform pg_temp.at('2026-11-12 10:21+00');
    d := pg_temp.waste('2026-11-12 10:00+00', 'B', 1);
    if not p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', v_a); end if;
    d := pg_temp.correct(d, '2026-11-12 10:00+00', jsonb_build_object('A', v_b, 'B', 1));
    if p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', v_a); end if;
    perform pg_temp.at('2026-11-13 12:00+00');
    d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"B": 1}');
    d := pg_temp.correct(d, '2026-11-12 10:00+00', '{"B": 1}');
    d := pg_temp.correct(d, '2026-11-12 10:00+00', jsonb_build_object('A', v_c, 'B', 1));
    perform pg_temp.buy('2026-11-12 11:00+00', jsonb_build_object('A', jsonb_build_array(v_buy, v_amt)));
    perform pg_temp.settle();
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

-- Round 8x. Four more families of stories. In them every read of the server
-- clock jitters: it is the pinned time plus or minus up to 10 minutes, a new
-- value for each read, also between two reads of one call. An action that is
-- refused is tried once more with the true time: what a retry cannot cure is a
-- failure (v).
create or replace function app.accounting_clock_now () returns timestamptz language plpgsql volatile security definer
set
  search_path = '' as $$
declare v_list text := nullif(pg_catalog.current_setting('app.w_list', true), '');
begin
  -- A clock that answers from a list, one value per read; the last one stays.
  if v_list is not null then
    if pg_catalog.strpos(v_list, ',') > 0 then
      perform pg_catalog.set_config('app.w_list', pg_catalog.substr(v_list, pg_catalog.strpos(v_list, ',') + 1), true);
    end if;
    return pg_catalog.split_part(v_list, ',', 1)::timestamptz;
  end if;

  -- A list of readings named by the call: two stories that make the same call
  -- at the same time read the same values, one for each read.
  if nullif(pg_catalog.current_setting('app.w_key', true), '') is not null then
    perform pg_catalog.set_config('app.w_n',
      (coalesce(nullif(pg_catalog.current_setting('app.w_n', true), ''), '0')::int + 1)::text, true);
    return app.test_clock_pin () + pg_catalog.make_interval(secs => (
      ('x' || pg_catalog.substr(pg_catalog.md5(pg_catalog.current_setting('app.w_key') || ':' || pg_catalog.current_setting('app.w_n')), 1, 7))::bit(28)::int % 1201) - 600);
  end if;

  if pg_catalog.current_setting('app.w_jitter', true) = 'on' then
    return coalesce(app.test_clock_pin (), pg_catalog.clock_timestamp ())
      + pg_catalog.make_interval(secs => pg_catalog.floor(pg_catalog.random() * 1201) - 600);
  end if;

  return coalesce(app.test_clock_pin (), pg_catalog.clock_timestamp ());
end;
$$;

-- M as a line of a waste document.
create or replace function pg_temp.id (p_name text) returns uuid language sql as $$
  select coalesce((select id from t_item where name = p_name),
    case when p_name = 'M' then 'cf000000-0000-4000-8000-0000000000f6'::uuid end);
$$;

-- One client call: its own reading of the clock.
create function pg_temp.fresh () returns void language plpgsql as $$
begin
  perform set_config('app.t_change_chosen', '', true);
  if to_regclass('ledger_scratch.ledger_clock_reading') is not null then
    execute 'delete from ledger_scratch.ledger_clock_reading';
  end if;
end;
$$;

create function pg_temp.act (p_sql text) returns text language plpgsql as $$
begin
  for i in 1..2 loop
    begin
      perform pg_temp.fresh();
      perform set_config('app.w_jitter', case when i = 1 then 'on' else '' end, true);
      execute p_sql;
      perform set_config('app.w_jitter', '', true);
      return null;
    exception when others then
      perform set_config('app.w_jitter', '', true);
      if i = 2 then return sqlstate || ' ' || sqlerrm; end if;
    end;
  end loop;
end;
$$;

-- Every call of the older helpers reads the clock with the same jitter when a
-- story names its seed (app.w_seed).
create function pg_temp.tick (p_label text) returns void language plpgsql as $$
begin
  perform pg_temp.fresh();
  perform set_config('app.w_key',
    case when coalesce(current_setting('app.w_seed', true), '') = '' then ''
      else current_setting('app.w_seed') || '|' || p_label || '|' || current_setting('app.test_clock') end, true);
  perform set_config('app.w_n', '0', true);
end;
$$;

create function pg_temp.tock () returns void language plpgsql as $$
begin
  perform pg_temp.fresh();
  perform set_config('app.w_key', '', true);
end;
$$;

alter function pg_temp.waste (timestamptz, text, numeric, text)
rename to waste_q;

create function pg_temp.waste (
  p_at timestamptz,
  p_item text,
  p_qty numeric,
  p_reason text default 'spoilage'
) returns text language plpgsql as $$
declare v text;
begin
  begin
    perform pg_temp.tick('waste ' || concat_ws(' ', p_at, p_item, p_qty, p_reason));
    v := pg_temp.waste_q(p_at, p_item, p_qty, p_reason);
  exception when others then
    perform pg_temp.again();
    v := pg_temp.waste_q(p_at, p_item, p_qty, p_reason);
  end;
  perform pg_temp.tock();
  return v;
end;
$$;

alter function pg_temp.correct (text, timestamptz, jsonb, text)
rename to correct_q;

create function pg_temp.correct (
  p_doc text,
  p_at timestamptz,
  p_lines jsonb,
  p_reason text default 'spoilage'
) returns text language plpgsql as $$
declare v text;
begin
  begin
    perform pg_temp.tick('correct ' || concat_ws(' ', p_at, p_lines - 'M', p_reason));
    v := pg_temp.correct_q(p_doc, p_at, p_lines, p_reason);
  exception when others then
    perform pg_temp.again();
    v := pg_temp.correct_q(p_doc, p_at, p_lines, p_reason);
  end;
  perform pg_temp.tock();
  return v;
end;
$$;

alter function pg_temp.buy (timestamptz, jsonb)
rename to buy_q;

create function pg_temp.buy (p_at timestamptz, p_lines jsonb) returns void language plpgsql as $$
begin
  begin
    perform pg_temp.tick('buy ' || concat_ws(' ', p_at, p_lines - 'B'));
    perform pg_temp.buy_q(p_at, p_lines);
  exception when others then
    perform pg_temp.again();
    perform pg_temp.buy_q(p_at, p_lines);
  end;
  perform pg_temp.tock();
end;
$$;

alter function pg_temp.take_back (text)
rename to take_back_q;

create function pg_temp.take_back (p_doc text) returns void language plpgsql as $$
begin
  begin
    perform pg_temp.tick('take_back ' || '');
    perform pg_temp.take_back_q(p_doc);
  exception when others then
    perform pg_temp.again();
    perform pg_temp.take_back_q(p_doc);
  end;
  perform pg_temp.tock();
end;
$$;

alter function pg_temp.sell (text, timestamptz, jsonb, int, text)
rename to sell_q;

create function pg_temp.sell (
  p_oid text,
  p_at timestamptz,
  p_lines jsonb,
  p_rev int,
  p_status text default 'complete'
) returns void language plpgsql as $$
begin
  begin
    perform pg_temp.tick('sell ' || concat_ws(' ', p_oid, p_at, p_lines, p_rev, p_status));
    perform pg_temp.sell_q(p_oid, p_at, p_lines, p_rev, p_status);
  exception when others then
    perform pg_temp.again();
    perform pg_temp.sell_q(p_oid, p_at, p_lines, p_rev, p_status);
  end;
  perform pg_temp.tock();
end;
$$;

alter function pg_temp.count (timestamptz, jsonb)
rename to count_q;

create function pg_temp.count (p_at timestamptz, p_lines jsonb) returns text language plpgsql as $$
declare v text;
begin
  begin
    perform pg_temp.tick('count ' || concat_ws(' ', p_at, p_lines - 'B'));
    v := pg_temp.count_q(p_at, p_lines);
  exception when others then
    perform pg_temp.again();
    v := pg_temp.count_q(p_at, p_lines);
  end;
  perform pg_temp.tock();
  return v;
end;
$$;

alter function pg_temp.prepare (timestamptz, jsonb)
rename to prepare_q;

create function pg_temp.prepare (p_at timestamptz, p_lines jsonb) returns text language plpgsql as $$
declare v text;
begin
  begin
    perform pg_temp.tick('prepare ' || concat_ws(' ', p_at, p_lines));
    v := pg_temp.prepare_q(p_at, p_lines);
  exception when others then
    perform pg_temp.again();
    v := pg_temp.prepare_q(p_at, p_lines);
  end;
  perform pg_temp.tock();
  return v;
end;
$$;

alter function pg_temp.complete ()
rename to complete_q;

create function pg_temp.complete () returns text language plpgsql as $$
declare v text;
begin
  begin
    perform pg_temp.tick('complete ' || '');
    v := pg_temp.complete_q();
  exception when others then
    perform pg_temp.again();
    v := pg_temp.complete_q();
  end;
  perform pg_temp.tock();
  return v;
end;
$$;

alter function pg_temp.sync ()
rename to sync_q;

create function pg_temp.sync () returns void language plpgsql as $$
begin
  begin
    perform pg_temp.tick('sync ' || '');
    perform pg_temp.sync_q();
  exception when others then
    perform pg_temp.again();
    perform pg_temp.sync_q();
  end;
  perform pg_temp.tock();
end;
$$;

-- A refused call is sent again with the true time; if the pinned time itself is
-- behind the last posting (more than the ledger allows), it is sent a little
-- later, as an owner would.
create function pg_temp.again () returns void language plpgsql as $$
begin
  perform pg_temp.tock();
  perform set_config('app.test_clock', greatest(current_setting('app.test_clock')::timestamptz,
    (select w.last_instant + interval '1 second' from app.accounting_window_watermark w where w.id = 1))::text, true);
end;
$$;

create function pg_temp.sort (p_sort jsonb) returns void language plpgsql as $$
begin
  begin
    perform pg_temp.tick('sort ' || (p_sort ->> 'occurred_at'));
    perform app.record_sort(p_sort);
  exception when others then
    perform pg_temp.again();
    perform app.record_sort(p_sort);
  end;
  perform pg_temp.tock();
end;
$$;

create function pg_temp.decide (p_decision text, p_token text) returns void language plpgsql as $$
begin
  begin
    perform pg_temp.tick('decide ' || p_decision);
    perform app.set_order_disposition(gen_random_uuid(), 'o1', p_decision, p_token, 'x', null);
  exception when others then
    perform pg_temp.again();
    perform app.set_order_disposition(gen_random_uuid(), 'o1', p_decision, p_token, 'x', null);
  end;
  perform pg_temp.tock();
end;
$$;

-- The worker: each of its calls reads for itself.
create function pg_temp.work_once () returns boolean language plpgsql as $$
declare v_res jsonb; v_head jsonb;
begin
  if exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
    perform app.run_accounting_work (gen_random_uuid(), 1, null, null); return true;
  end if;
  v_head := app.accounting_next_work () -> 'head';
  if v_head is null then return false; end if;
  v_res := app.run_accounting_work (gen_random_uuid(), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::int);
  return v_res ->> 'status' not in ('empty', 'busy', 'sync_running', 'not_activated');
end;
$$;

create or replace function pg_temp.drain () returns void language plpgsql as $$
declare v_more boolean; v_i int := 0;
begin
  loop
    v_i := v_i + 1; exit when v_i > 60;
    begin
      perform pg_temp.tick('drain ' || v_i);
      v_more := pg_temp.work_once();
    exception when others then
      perform pg_temp.again();
      v_more := pg_temp.work_once();
    end;
    exit when not v_more;
  end loop;
  perform pg_temp.tock();
end;
$$;

-- What waits for a later clock is done before the books are read.
create function pg_temp.settle () returns void language plpgsql as $$
begin
  perform set_config('app.w_seed', '', true);
  perform set_config('app.test_clock', (current_setting('app.test_clock')::timestamptz + interval '1 hour')::text, true);
  perform pg_temp.drain();
end;
$$;

-- (iv) A header stands at the time of its movements.
create function pg_temp.headers () returns text language sql as $$
  select case
    when exists (select 1 from app.stock_movements m where m.movement_type = 'opening'
        and not exists (select 1 from app.opening_stocks o where o.occurred_at = m.occurred_at))
      then 'opening header and movement differ'
    when exists (select 1 from app.waste_line_movements wm
        join app.waste_documents d on d.id = wm.document_id
        join app.stock_movements m on m.id = wm.movement_id
        where m.movement_type = 'waste' and m.occurred_at <> d.occurred_at
          and not exists (select 1 from app.stock_movements r where r.reverses_movement_id = m.id))
      then 'waste header and movement differ'
  end;
$$;

create function pg_temp.sound () returns text language sql as $$
  select concat_ws('; ',
    pg_temp.headers(),
    (select string_agg(a.check_name || ' ' || a.expected || '/' || a.found, ', ') from app.audit_accounting_state() a),
    case when exists (select 1 from app.accounting_work_state w where w.failed_at is not null) then 'parked' end,
    case when pg_temp.before_window() <> '0 0' then 'closed day written ' || pg_temp.before_window() end,
    case when not pg_temp.walks_change_nothing() then 'walks differ' end,
    nullif(pg_temp.pages_wrong(), ''));
$$;

-- The start of a ledger: empty; maybe a count prepared before the opening, or one
-- prepared by a server whose date is months ahead and never completed; then the
-- opening, the activation, the count, and normal work. A count of what the
-- opening holds costs nothing.
create function pg_temp.start_story (p_seed int) returns text language plpgsql as $$
declare
  v_base timestamptz := '2026-11-03 12:00:00+00';
  v_count int := pg_temp.r(p_seed, 0, 'count', 3);
  v_dated timestamptz;
  v_after timestamptz;
  v_bad text := '';
  v_err text;
  v_req uuid := md5('start-' || p_seed)::uuid;
  v_payload jsonb;
begin
  begin
    perform setseed((p_seed % 100000) / 100000.0);
    perform pg_temp.at(v_base);
    v_payload := jsonb_build_object('request_id', v_req, 'frequency', 'daily',
      'counted_at', v_base + make_interval(mins => pg_temp.r(p_seed, 0, 'cat', 9)),
      'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'counted_qty', '10', 'expected_base_unit', 'kg')));
    if v_count = 1 then
      v_err := pg_temp.act(format('select app.record_count(%L::jsonb)', v_payload));
      if v_err is not null then v_bad := 'count prepare ' || v_err; end if;
    end if;

    perform pg_temp.at(v_base + interval '1 minute');
    v_dated := v_base + case
      when v_count = 1 then make_interval(mins => -10 - pg_temp.r(p_seed, 0, 'od', 50))
      else make_interval(mins => pg_temp.r(p_seed, 0, 'od', 19) - 9)
    end;
    if v_bad = '' then
      v_err := pg_temp.act(format($q$select app.record_opening_stock(%L::timestamptz,
        (select jsonb_agg(jsonb_build_object('item_id', k.id, 'quantity', '10', 'unit', 'kg', 'unit_cost', '10',
           'expected_base_unit', 'kg', 'expected_factor', '1'))
         from (select id from t_item union all select 'cf000000-0000-4000-8000-0000000000f6'::uuid) k), gen_random_uuid())$q$, v_dated));
      if v_err is not null then v_bad := 'opening ' || v_err; end if;
    end if;
    if v_bad = '' then
      v_err := pg_temp.act('select app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(), ''{}''::uuid[])');
      if v_err is not null then v_bad := 'activation ' || v_err; end if;
    end if;
    if v_bad = '' and v_count = 2 then
      perform pg_temp.at(v_base + interval '61 days');
      v_err := pg_temp.act(format('select app.record_count(%L::jsonb)',
        v_payload || jsonb_build_object('counted_at', v_base + interval '61 days', 'request_id', md5('gone' || p_seed)::uuid)));
    end if;
    if v_bad = '' and v_count = 1 then
      perform pg_temp.at(v_base + make_interval(mins => 1 + pg_temp.r(p_seed, 0, 'done', 6)));
      perform pg_temp.fresh();
      perform pg_temp.sync();
      v_err := pg_temp.act(format('select app.record_count(%L::jsonb)', v_payload));
      if v_err is not null then v_bad := 'count completion ' || v_err; end if;
    end if;
    if v_bad = '' then
      -- Normal work, after the opening and after the time of the count.
      perform pg_temp.at(case when v_count = 1 then v_base + make_interval(mins => 7 + pg_temp.r(p_seed, 0, 'work', 3)) else v_base + interval '45 minutes' end);
      v_after := greatest(
        (select max(o.occurred_at) from app.opening_stocks o),
        (select max(r.counted_at_ledger) from app.stock_count_requests r where r.request_id = v_req),
        v_base) + interval '1 minute';
      v_err := pg_temp.act(format($q$select pg_temp.buy(%L::timestamptz, '{"A": [1, 10]}')$q$,
        v_after + make_interval(mins => pg_temp.r(p_seed, 0, 'bat', 10))));
      if v_err is not null then v_bad := 'purchase ' || v_err; end if;
    end if;
    if v_bad = '' then
      v_err := pg_temp.act(format($q$select pg_temp.waste(%L::timestamptz, 'A', 1)$q$,
        v_after + make_interval(mins => pg_temp.r(p_seed, 0, 'wat', 8))));
      if v_err is not null then v_bad := 'waste ' || v_err; end if;
    end if;
    if v_bad = '' then
      v_bad := concat_ws('; ',
        nullif(pg_temp.sound(), ''),
        case when pg_temp.line('count') <> 0 then 'count expense ' || pg_temp.line('count') end,
        (select 'A ' || b.on_hand_qty || '/' || b.on_hand_value from app.item_balances b
          where b.item_id = pg_temp.id('A') and (b.on_hand_qty <> 10 or b.on_hand_value <> 100)));
    end if;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then null;
    when others then v_bad := 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
  return case when v_bad = '' then 'ok' else format('count=%s: %s', v_count, v_bad) end;
end;
$$;

-- An order is posted, reopened or canceled (dated on a closed day or not), and
-- completed again; purchases follow. An independent waste is saved before the
-- order or after it.
create function pg_temp.pair_story (p_seed int, p_late boolean) returns text language plpgsql as $$
declare
  v_t timestamptz := '2026-11-12 10:00:00+00';
  v_told text;
  v_n1 int := 2 + pg_temp.r(p_seed, 0, 'n1', 11);
  v_n2 int := 1 + pg_temp.r(p_seed, 0, 'n2', 6);
  v_waste numeric := 4 + pg_temp.kg(p_seed, 0, 'w', 6);
  v_mid text := (array['active', 'canceled', 'complete'])[1 + pg_temp.r(p_seed, 0, 'mid', 3)];
  v_mid_at timestamptz;
  v_price numeric := 50 + pg_temp.r(p_seed, 0, 'p', 40);
begin
  begin
    v_mid_at := case when pg_temp.r(p_seed, 0, 'midat', 3) = 0 then v_t else '2026-10-02 10:00:00+00'::timestamptz end;
    perform pg_temp.open(10, (array['10', '10.01', '7.333333'])[1 + pg_temp.r(p_seed, 0, 'cost', 3)]);
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform set_config('app.w_seed', 'p' || p_seed, true);
    -- Documents stand well before every reading, so both orders keep their times.
    perform pg_temp.at(v_t + interval '21 minutes');
    if not p_late then perform pg_temp.waste(v_t - interval '1 day', 'A', v_waste); end if;
    perform pg_temp.fresh();
    perform pg_temp.sell('o1', v_t, jsonb_build_object('A', v_n1), 1);
    if p_late then perform pg_temp.waste(v_t - interval '1 day', 'A', v_waste); end if;
    perform pg_temp.at(v_t + interval '26 hours');
    perform pg_temp.fresh();
    perform pg_temp.sell('o1', v_mid_at, jsonb_build_object('A', v_n1), 2, v_mid);
    perform pg_temp.at(v_t + interval '26 hours 1 minute');
    perform pg_temp.fresh();
    perform pg_temp.sell('o1', v_t, jsonb_build_object('A', v_n2), 3);
    perform pg_temp.buy(v_t + interval '1 hour', jsonb_build_object('A', jsonb_build_array(10, 100)));
    perform pg_temp.buy(v_t + interval '2 hours', jsonb_build_object('A', jsonb_build_array(1, v_price)));
    perform pg_temp.settle();
    v_told := pg_temp.told();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then return v_told;
    when others then return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end;
$$;

create function pg_temp.pair_rule (p_seed int) returns text language plpgsql as $$
declare
  v_on_time text := pg_temp.pair_story(p_seed, false);
  v_late text := pg_temp.pair_story(p_seed, true);
begin
  if v_on_time = v_late and v_on_time like '% audit=0 work=0 walks=same' then return 'ok'; end if;
  return format('on time: %s / late: %s', v_on_time, v_late);
end;
$$;

-- (i) One document, corrected several times: its lines of A and B, its date in
-- the window or on a closed day, and a purchase of A in between. The same story
-- with a line of M added from some step on gives A and B the same amounts.
create function pg_temp.items_story (p_seed int, p_extra boolean) returns text language plpgsql as $$
declare
  v_doc_at timestamptz := '2026-11-09 11:00:00+00';
  v_doc text;
  v_lines jsonb;
  v_at timestamptz;
  v_from int := 1 + pg_temp.r(p_seed, 0, 'from', 4);
  v_buy int := 1 + pg_temp.r(p_seed, 0, 'buystep', 5);
  v_told text;
  v_bad text;
begin
  begin
    perform pg_temp.open(10, (array['10', '10.01'])[1 + pg_temp.r(p_seed, 0, 'cost', 2)]);
    perform set_config('app.w_seed', 'i' || p_seed, true);
    for i in 1..5 loop
      perform pg_temp.at('2026-11-09 12:00:00+00'::timestamptz + make_interval(hours => 20 * (i - 1)));
      if i = v_buy then
        perform pg_temp.buy('2026-11-09 11:30:00+00', jsonb_build_object('A', jsonb_build_array(2 + pg_temp.r(p_seed, 0, 'bq', 5), 100)));
      end if;
      v_lines := case pg_temp.r(p_seed, i, 'lines', 3)
        when 0 then jsonb_build_object('A', pg_temp.kg(p_seed, i, 'a', 3))
        when 1 then jsonb_build_object('B', pg_temp.kg(p_seed, i, 'b', 2))
        else jsonb_build_object('A', pg_temp.kg(p_seed, i, 'a', 3), 'B', pg_temp.kg(p_seed, i, 'b', 2))
      end;
      v_at := case when i > 1 and pg_temp.r(p_seed, i, 'closed', 3) = 0 then '2026-10-02 10:00:00+00'::timestamptz else v_doc_at end;
      if p_extra and i >= v_from then v_lines := v_lines || '{"M": 0.5}'::jsonb; end if;
      v_doc := pg_temp.correct(v_doc, v_at, v_lines);
    end loop;
    v_bad := pg_temp.sound();
    select concat_ws(' | ',
      (select string_agg(format('%s %s/%s', k.name, b.on_hand_qty, b.on_hand_value), ' ' order by k.name)
        from app.item_balances b join t_item k on k.id = b.item_id),
      (select string_agg(format('%s %s %s %s', k.name, c.bucket, c.quantity, c.amount), ',' order by k.name, c.bucket)
        from app.recognized_contribution c join t_item k on k.id = c.item_id where c.source_kind = 'waste'),
      (select string_agg(format('%s %s %s %s %s', k.name, m.movement_type, m.occurred_at::date, m.quantity, m.total_cost), ','
          order by k.name, m.movement_type, m.occurred_at::date, m.quantity, m.total_cost)
        from app.stock_movements m join t_item k on k.id = m.item_id))
    into v_told;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then return coalesce(nullif(v_bad, '') || ' # ', '') || v_told;
    when others then return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end;
$$;

create function pg_temp.items_rule (p_seed int) returns text language plpgsql as $$
declare
  v_alone text := pg_temp.items_story(p_seed, false);
  v_with text := pg_temp.items_story(p_seed, true);
begin
  if v_alone = v_with and v_alone not like 'ERROR%' and v_alone not like '% # %' then return 'ok'; end if;
  return format('without M: %s / with M: %s', v_alone, v_with);
end;
$$;

-- An order canceled, then sent again with a time a little ahead (not due), maybe
-- with a changed mapping while it waits, and a decision before or after it is
-- due. (iii) When all is done, evaluating the order again changes nothing: no
-- work was thrown away. (v) The queue's token is accepted.
create function pg_temp.decide_story (p_seed int) returns text language plpgsql as $$
declare
  v_base timestamptz := '2026-11-03 12:00:00+00';
  v_due timestamptz;
  v_map boolean := pg_temp.r(p_seed, 0, 'map', 3) = 0;
  v_bad text := '';
  v_err text;
  v_before text;
  v_dec text := (array['made', 'not_made', 'not_made'])[1 + pg_temp.r(p_seed, 0, 'dec', 3)];
begin
  begin
    perform setseed((p_seed % 100000) / 100000.0);
    perform pg_temp.open();
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.at(v_base);
    perform pg_temp.fresh();
    perform pg_temp.sell('o1', v_base - interval '2 hours', '{"A": 2}', 1);
    perform pg_temp.fresh();
    perform pg_temp.sell('o1', v_base - interval '2 hours', '{"A": 2}', 2, 'canceled');
    v_due := v_base + make_interval(mins => 2 + pg_temp.r(p_seed, 0, 'due', 30));
    perform pg_temp.fresh();
    perform pg_temp.sell('o1', v_due, '{"A": 3}', 3, 'canceled');
    if v_map then
      perform pg_temp.fresh();
      perform app.set_pos_base_mapping(gen_random_uuid(), 'dish-A', '["none"]'::jsonb, v_base + interval '1 minute', null,
        jsonb_build_object('stock_item_id', pg_temp.id('A')::text, 'quantity_per_basis', '2', 'unit', 'kg'),
        app.pos_base_schedule('dish-A', '["none"]'::jsonb) ->> 'token', '8x');
    end if;
    perform pg_temp.at(v_due + make_interval(mins => pg_temp.r(p_seed, 0, 'when', 14) - 3));
    v_err := pg_temp.act(format($q$select app.set_order_disposition(gen_random_uuid(), 'o1', %L,
      (select token from app.order_decision_queue where order_id = 'o1'), 'x', null)$q$, v_dec));
    if v_err is not null then v_bad := 'decision ' || v_err; end if;
    if v_bad = '' then
      perform pg_temp.at(v_due + interval '1 hour');
      perform pg_temp.fresh();
      perform pg_temp.drain();
      v_bad := pg_temp.sound();
      v_before := pg_temp.snap();
      perform app.enqueue_accounting_event('o1', 'cost_basis', 'again:' || p_seed, null, null);
      perform pg_temp.fresh();
      perform pg_temp.drain();
      if pg_temp.snap() is distinct from v_before then
        v_bad := concat_ws('; ', nullif(v_bad, ''), 'work was lost: evaluating again changes the ledger');
      end if;
    end if;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then null;
    when others then v_bad := 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
  return case when v_bad = '' then 'ok' else format('%s map=%s: %s', v_dec, v_map, v_bad) end;
end;
$$;

-- The five findings of the review of round 8w, and its two LATER, through the
-- real writers.
-- Runs one statement; the first p_k reads of its clock say p_before, every
-- later one p_after.
create function pg_temp.moving (
  p_sql text,
  p_k int,
  p_before timestamptz,
  p_after timestamptz
) returns text language plpgsql as $$
declare v_res text; v_err text;
begin
  perform pg_temp.at(p_before);
  perform pg_temp.fresh();
  perform set_config('app.w_list', repeat(p_before::text || ',', p_k) || p_after::text, true);
  begin
    execute p_sql into v_res;
  exception when others then v_err := 'refused ' || sqlstate || ' ' || sqlerrm;
  end;
  perform set_config('app.w_list', '', true);
  perform pg_temp.at(p_after);
  return coalesce(v_err, v_res, 'ok');
end;
$$;

create function pg_temp.undo (p_sql text) returns text language plpgsql as $$
declare v text;
begin
  begin
    execute p_sql into v;
    raise exception using errcode = 'P0R01';
  exception
    when sqlstate 'P0R01' then null;
    when others then v := 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
  return v;
end;
$$;

-- 1: reopened order.
create function pg_temp.f1 (p_late boolean) returns text language plpgsql as $$
begin
  perform pg_temp.open(); perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-12 10:01+00');
  if not p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', 10); end if;
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-12 10:00+00', '{"A": 12}', 1);
  if p_late then perform pg_temp.waste('2026-11-11 10:00+00', 'A', 10); end if;
  perform pg_temp.at('2026-11-13 12:00+00');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-10-02 10:00+00', '{"A": 12}', 2, 'active');
  perform pg_temp.at('2026-11-13 12:01+00');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-12 10:00+00', '{"A": 1}', 3);
  perform pg_temp.buy('2026-11-12 11:00+00', '{"A": [10, 100]}');
  perform pg_temp.buy('2026-11-12 12:00+00', '{"A": [1, 50]}');
  return pg_temp.told();
end;
$$;

-- 2: an unrelated line decides the route of another item.
create function pg_temp.f2 (p_late boolean) returns text language plpgsql as $$
declare d text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-09 12:00+00');
  d := pg_temp.waste('2026-11-09 11:00+00', 'A', 2);
  perform pg_temp.at('2026-11-09 15:00+00');
  d := pg_temp.correct(d, '2026-10-02 10:00+00', '{"B": 1}');
  perform pg_temp.at('2026-11-10 12:00+00');
  d := pg_temp.correct(d, '2026-11-09 11:00+00', '{"B": 1}');
  perform pg_temp.at('2026-11-12 12:00+00');
  if not p_late then perform pg_temp.buy('2026-11-11 10:00+00', '{"A": [2, 100]}'); end if;
  d := pg_temp.correct(d, '2026-11-09 11:00+00', '{"A": 3, "B": 1}');
  if p_late then perform pg_temp.buy('2026-11-11 10:00+00', '{"A": [2, 100]}'); end if;
  return pg_temp.told() || ' wasteA=' || (select coalesce(-sum(c.amount), 0)::text from app.recognized_contribution c
    where c.source_kind = 'waste' and c.item_id = pg_temp.id('A'));
end;
$$;

create function pg_temp.open_sql (p_dated timestamptz) returns text language sql as $$
  select format($q$select app.record_opening_stock(%L::timestamptz,
    (select jsonb_agg(jsonb_build_object('item_id', k.id, 'quantity', '10', 'unit', 'kg', 'unit_cost', '10',
       'expected_base_unit', 'kg', 'expected_factor', '1'))
     from (select id from t_item union all select 'cf000000-0000-4000-8000-0000000000f6'::uuid) k), gen_random_uuid())::text$q$, p_dated);
$$;

create function pg_temp.activate () returns text language sql as $$
  select 'select app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(), ''{}''::uuid[])::text';
$$;

-- 3: the clock goes back between the normalized time and the posting.
create function pg_temp.f3 (p_k int) returns text language plpgsql as $$
declare v_o text; v_a text;
begin
  v_o := pg_temp.moving(pg_temp.open_sql('2026-11-03 12:06+00'), p_k, '2026-11-03 12:05+00', '2026-11-03 12:01+00');
  perform pg_temp.at('2026-11-03 12:10+00'); perform pg_temp.fresh();
  v_a := pg_temp.moving(pg_temp.activate(), 1, '2026-11-03 12:10+00', '2026-11-03 12:10+00');
  return format('header %s movement %s activation %s',
    (select string_agg(distinct to_char(o.occurred_at at time zone 'UTC', 'HH24:MI:SS'), ',') from app.opening_stocks o),
    (select string_agg(distinct to_char(m.occurred_at at time zone 'UTC', 'HH24:MI:SS'), ',') from app.stock_movements m),
    case when v_a like 'refused%' then v_a else 'ok' end);
end;
$$;

-- 4: not_due under a clock that goes back inside the decision call.
create function pg_temp.f4 (p_k int) returns text language plpgsql as $$
declare v_d text; v_before text;
begin
  perform pg_temp.open(); perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-03 12:00+00');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 10:00+00', '{"A": 2}', 1);
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 10:00+00', '{"A": 2}', 2, 'canceled');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 12:03+00', '{"A": 3}', 3, 'canceled');
  v_d := pg_temp.moving($q$select app.set_order_disposition(gen_random_uuid(), 'o1', 'not_made',
    (select token from app.order_decision_queue where order_id = 'o1'), 'x', null)::text$q$,
    p_k, '2026-11-03 12:04+00', '2026-11-03 12:01+00');
  v_before := pg_temp.told();
  perform pg_temp.at('2026-11-03 13:00+00'); perform pg_temp.fresh(); perform pg_temp.drain();
  return format('answer %s | then %s | later %s', left(v_d, 120), v_before, pg_temp.told());
end;
$$;

-- 5: a count prepared before the opening, completed after the clock went back.
create function pg_temp.f5 () returns text language plpgsql as $$
declare v_s text; v_c text;
begin
  perform pg_temp.at('2026-11-03 12:05+00'); perform pg_temp.fresh();
  v_s := pg_temp.prepare('2026-11-03 12:05+00', '{"A": 10}');
  perform pg_temp.at('2026-11-03 12:06+00'); perform pg_temp.fresh(); perform pg_temp.sync();
  perform pg_temp.at('2026-11-03 12:01+00'); perform pg_temp.fresh();
  execute pg_temp.open_sql('2026-11-03 11:00+00');
  perform pg_temp.fresh(); execute pg_temp.activate();
  perform pg_temp.at('2026-11-03 12:02+00'); perform pg_temp.fresh();
  v_c := pg_temp.complete();
  perform pg_temp.at('2026-11-03 12:03+00'); perform pg_temp.fresh();
  perform pg_temp.buy('2026-11-03 12:07+00', '{"A": [1, 10]}');
  return format('prepare=%s complete=%s %s', v_s, v_c, pg_temp.told());
end;
$$;

create function pg_temp.l1 () returns text language plpgsql as $$
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-03 12:00+00'); perform pg_temp.fresh();
  perform pg_temp.buy('2026-11-03 11:00+00', '{"A": [1, 10]}');
  perform pg_temp.at('2027-01-03 12:00+00'); perform pg_temp.fresh();
  begin
    perform pg_temp.prepare('2027-01-03 12:00+00', '{"A": 10}');
  exception when others then null;
  end;
  perform pg_temp.at('2026-11-03 12:05+00'); perform pg_temp.fresh();
  begin
    perform pg_temp.buy('2026-11-03 12:04+00', '{"A": [1, 10]}');
  exception when others then return 'purchase refused ' || sqlerrm;
  end;
  return 'purchase ok';
end;
$$;

create function pg_temp.l2 () returns text language plpgsql as $$
begin
  perform pg_temp.open(); perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-03 12:00+00');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 10:00+00', '{"A": 1}', 1);
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 10:00+00', '{"A": 1}', 2, 'canceled');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 15:00+00', '{"A": 3}', 3, 'canceled');
  perform pg_temp.fresh();
  perform app.set_pos_base_mapping(gen_random_uuid(), 'dish-A', '["none"]'::jsonb, '2026-11-03 12:01+00', null,
    jsonb_build_object('stock_item_id', pg_temp.id('A')::text, 'quantity_per_basis', '2', 'unit', 'kg'),
    app.pos_base_schedule('dish-A', '["none"]'::jsonb) ->> 'token', '8x');
  perform pg_temp.at('2026-11-03 12:30+00'); perform pg_temp.fresh();
  perform app.set_order_disposition(gen_random_uuid(), 'o1', 'not_made',
    (select token from app.order_decision_queue where order_id = 'o1'), 'x', null);
  return 'fresh token accepted';
exception when others then return 'fresh token: ' || sqlstate || ' ' || sqlerrm;
end;
$$;

-- The other writers that post lines: a purchase, a sort and a count. Late
-- arrival equals arrival on time, and an unrelated line changes nothing of A.
create function pg_temp.amounts (p_item uuid) returns text language sql as $$
  select concat_ws(' ',
    (select format('%s/%s', b.on_hand_qty, b.on_hand_value) from app.item_balances b where b.item_id = p_item),
    (select string_agg(x.bucket || '=' || x.amount, ' ' order by x.bucket)
      from (select coalesce(s.bucket, sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) as bucket,
          -sum(coalesce(s.amount, sm.total_cost)) as amount
        from app.stock_movements sm
        left join app.stock_movements t on t.id = sm.adjusts_movement_id
        left join app.reversal_settlement_splits s on s.reversal_movement_id = sm.id
        where sm.item_id = p_item
        group by 1) x
      where x.bucket in ('cogs', 'waste', 'count') and x.amount <> 0));
$$;

create function pg_temp.writers_story (p_seed int, p_extra boolean, p_late boolean) returns text language plpgsql as $$
declare
  -- 0 purchase, 1 sort, 2 count, 3 purchase dated on a closed day, 4 sort on a closed day.
  v_kind int := pg_temp.r(p_seed, 0, 'wkind', 5);
  v_t1 timestamptz := '2026-11-09 10:00:00+00';
  v_t2 timestamptz := '2026-11-09 11:00:00+00';
  v_pin timestamptz := '2026-11-09 11:25:00+00';
  v_q numeric := pg_temp.kg(p_seed, 0, 'wq', 8);
  v_w numeric := pg_temp.kg(p_seed, 0, 'ww', 14);
  v_found int := pg_temp.r(p_seed, 0, 'wf', 14);
  v_amt numeric;
  v_doc text;
  v_told text;
  v_bad text;
  c_item uuid := 'cf000000-0000-4000-8000-0000000000f7';
  c_mixed uuid := 'cf000000-0000-4000-8000-0000000000f6';
begin
  begin
    v_amt := round(v_q * (3 + pg_temp.r(p_seed, 0, 'wp', 60)) + 0.01 * pg_temp.r(p_seed, 0, 'wc', 100), 2);
    if v_kind >= 3 then
      v_t1 := '2026-10-02 10:00:00+00';
    end if;
    insert into app.stock_items (id, name, kind, base_unit, count_frequency, loss_pct, parent_item_id)
    values (c_item, '8x C', 'fish_size', 'kg', 'daily', 0, c_mixed);
    insert into t_item values (c_item, 'C');
    perform pg_temp.open(10, (array['10', '10.01', '7.333333'])[1 + pg_temp.r(p_seed, 0, 'cost', 3)]);
    perform set_config('app.w_seed', 'w' || p_seed, true);
    perform pg_temp.at(v_pin);
    -- B is short, so a document with a line of B takes the replay.
    if pg_temp.r(p_seed, 0, 'short', 2) = 0 then
      perform pg_temp.waste('2026-11-08 10:00:00+00', 'B', 12);
    end if;
    for i in 1..2 loop
      if (i = 1) <> p_late then
        -- The document with the lines.
        if v_kind in (0, 3) or v_kind = 2 then
          perform pg_temp.buy(v_t1, jsonb_build_object('A', jsonb_build_array(v_q, v_amt))
            || case when p_extra then '{"B": [2, 30]}'::jsonb else '{}'::jsonb end);
        else
          perform pg_temp.sort(jsonb_build_object('request_id', gen_random_uuid(),
            'mixed_item_id', c_mixed, 'occurred_at', v_t1, 'qty_taken', case when p_extra then '2' else '1' end,
            'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1'))
              || case when p_extra then jsonb_build_array(jsonb_build_object('item_id', c_item, 'quantity', '1')) else '[]'::jsonb end));
        end if;
      else
        -- What happens after its time.
        if v_kind = 2 then
          perform pg_temp.count(v_t2, jsonb_build_object('A', v_found)
            || case when p_extra then '{"B": 3}'::jsonb else '{}'::jsonb end);
        else
          perform pg_temp.waste(v_t2, 'A', v_w);
        end if;
      end if;
    end loop;
    perform pg_temp.settle();
    v_bad := pg_temp.sound();
    v_told := pg_temp.amounts(pg_temp.id('A'))
      || case when v_kind in (0, 2, 3) then ' | M ' || pg_temp.amounts(c_mixed) else '' end;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then return coalesce(nullif(v_bad, '') || ' # ', '') || v_told;
    when others then return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end;
$$;

create function pg_temp.writers_rule (p_seed int) returns text language plpgsql as $$
declare
  v_kind int := pg_temp.r(p_seed, 0, 'wkind', 5);
  v_alone text := pg_temp.writers_story(p_seed, false, false);
  v_with text := pg_temp.writers_story(p_seed, true, false);
  v_late text := pg_temp.writers_story(p_seed, false, true);
  v_late_with text := pg_temp.writers_story(p_seed, true, true);
begin
  -- A document of a closed day is a receipt at the change, late by design.
  if v_alone = v_with and v_late = v_late_with and (v_kind >= 3 or v_alone = v_late)
  and concat(v_alone, v_late) not like '%ERROR%' and concat(v_alone, v_late) not like '% # %' then
    return 'ok';
  end if;
  return format('kind=%s on time %s | with line %s | late %s | late with line %s', v_kind, v_alone, v_with, v_late, v_late_with);
end;
$$;

-- 8x point 4: a queue row that says due while the worker's input is dated ahead.
create function pg_temp.stale_head () returns text language plpgsql as $$
declare v_calls text := ''; v_res jsonb; v_head jsonb;
begin
  perform pg_temp.open();
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-03 09:00:00+00');
  alter function pg_temp.drain () rename to drain_off;
  create function pg_temp.drain () returns void language sql as $f$ select $f$;
  perform pg_temp.fresh();
  perform pg_temp.sell('w1', '2026-11-03 12:00:00+00', '{"A": 1}', 1);
  perform pg_temp.fresh();
  perform pg_temp.sell('w1', '2026-11-03 08:00:00+00', '{"A": 1}', 2);
  perform pg_temp.fresh();
  perform pg_temp.sell('b1', '2026-11-03 08:45:00+00', '{"A": 2}', 1);
  drop function pg_temp.drain ();
  alter function pg_temp.drain_off () rename to drain;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select 'w1', now(), i.id, s.ordered_at from app.pos_cost_inputs i join app.pos_order_snapshots s on s.id = i.snapshot_id
  where i.order_id = 'w1' and i.input_revision = 1;
  delete from app.activation_history_loaded;
  for i in 1..6 loop
    perform pg_temp.at('2026-11-03 09:02:00+00'::timestamptz + make_interval(mins => (array[1, -4, 3, -6, 2, -1])[i]));
    perform pg_temp.fresh();
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null or v_head = 'null'::jsonb;
    perform pg_temp.fresh();
    v_res := app.run_accounting_work (gen_random_uuid(), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::int);
    v_calls := v_calls || format('%s:%s ', v_head ->> 'order_id', v_res ->> 'status');
  end loop;
  return format('calls %s| posted %s', v_calls,
    (select coalesce(string_agg(s.order_id, ',' order by s.order_id), '-') from app.order_cost_state s where s.owner_application_id is not null));
end;
$$;

-- An order that was posted and is then dated ahead stands first in the queue
-- and waits; the due one behind it is processed, under a jumping clock.
create function pg_temp.head_waits () returns text language plpgsql as $$
declare v_head jsonb; v_calls text := '';
begin
  perform pg_temp.open();
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-03 09:00:00+00');
  perform pg_temp.sell('w1', '2026-11-03 08:00:00+00', '{"A": 1}', 1);
  alter function pg_temp.drain () rename to drain_off;
  create function pg_temp.drain () returns void language sql as $f$ select $f$;
  perform pg_temp.sell('w1', '2026-11-03 12:00:00+00', '{"A": 1}', 2);
  perform pg_temp.sell('b1', '2026-11-03 08:45:00+00', '{"A": 2}', 1);
  drop function pg_temp.drain ();
  alter function pg_temp.drain_off () rename to drain;
  for i in 1..3 loop
    perform pg_temp.at('2026-11-03 09:02:00+00'::timestamptz + make_interval(mins => (array[1, -9, 3])[i]));
    perform pg_temp.fresh();
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null or v_head = 'null'::jsonb;
    perform pg_temp.fresh();
    perform app.run_accounting_work (gen_random_uuid(), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::int);
    v_calls := v_calls || (v_head ->> 'order_id') || ' ';
  end loop;
  return format('calls %s| posted %s', v_calls,
    (select string_agg(s.order_id, ',' order by s.order_id) from app.order_cost_state s where s.owner_application_id is not null));
end;
$$;

-- 8x points 3 and 5.
-- Point 3: two open decisions; one order's quantity goes out of range.
create function pg_temp.bad_queue () returns text language plpgsql as $$
declare v_before text; v_after text;
begin
  perform pg_temp.open(); perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-03 12:00+00');
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 10:00+00', '{"A": 1}', 1);
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 10:00+00', '{"A": 1}', 2, 'canceled');
  perform pg_temp.fresh(); perform pg_temp.sell('o2', '2026-11-03 10:30+00', '{"A": 2}', 1);
  perform pg_temp.fresh(); perform pg_temp.sell('o2', '2026-11-03 10:30+00', '{"A": 2}', 2, 'canceled');
  select string_agg(order_id || ':' || current_class || ':' || left(token, 6), ' ' order by order_id) into v_before from app.order_decision_queue;
  perform pg_temp.fresh(); perform pg_temp.sell('o1', '2026-11-03 15:00+00', '{"A": 90000000000000}', 3, 'canceled');
  perform pg_temp.fresh();
  perform app.set_pos_base_mapping(gen_random_uuid(), 'dish-A', '["none"]'::jsonb, '2026-11-03 12:01+00', null,
    jsonb_build_object('stock_item_id', pg_temp.id('A')::text, 'quantity_per_basis', '1000', 'unit', 'kg'),
    app.pos_base_schedule('dish-A', '["none"]'::jsonb) ->> 'token', '8x');
  begin
    select string_agg(order_id || ':' || current_class || ':' || left(token, 6), ' ' order by order_id) into v_after from app.order_decision_queue;
  exception when others then v_after := 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
  return format('before [%s] after [%s]', v_before, v_after);
end;
$$;

-- Point 5: the first instant of an empty ledger comes from a clock months ahead.
create function pg_temp.first_instant (p_days int) returns text language plpgsql as $$
declare v_log text := ''; v_payload jsonb; v_late jsonb;
begin
  v_payload := jsonb_build_object('request_id', md5('first')::uuid, 'frequency', 'daily',
    'counted_at', '2026-11-03 12:00+00'::timestamptz + make_interval(days => p_days),
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'counted_qty', '10', 'expected_base_unit', 'kg')));
  perform pg_temp.at('2026-11-03 12:00+00'::timestamptz + make_interval(days => p_days)); perform pg_temp.fresh();
  perform app.record_count(v_payload);
  perform pg_temp.at('2026-11-03 12:05+00'); perform pg_temp.fresh();
  begin
    perform app.record_opening_stock('2026-11-03 12:00+00', (select jsonb_agg(jsonb_build_object('item_id', k.id, 'quantity', '10', 'unit', 'kg', 'unit_cost', '10',
        'expected_base_unit', 'kg', 'expected_factor', '1'))
      from (select id from t_item union all select 'cf000000-0000-4000-8000-0000000000f6'::uuid) k), gen_random_uuid());
    perform pg_temp.fresh();
    perform app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(), '{}'::uuid[]);
    v_log := 'opening ok';
  exception when others then return 'opening refused ' || sqlerrm;
  end;
  perform pg_temp.at('2026-11-03 12:06+00'); perform pg_temp.fresh(); perform pg_temp.sync();
  perform pg_temp.fresh();
  begin
    v_log := v_log || ', old count: ' || (app.record_count(v_payload) ->> 'status');
  exception when others then v_log := v_log || ', old count refused: ' || sqlerrm;
  end;
  v_late := v_payload || jsonb_build_object('request_id', md5('again')::uuid, 'counted_at', '2026-11-03 12:06+00');
  perform pg_temp.at('2026-11-03 12:07+00'); perform pg_temp.fresh();
  begin
    perform app.record_count(v_late);
    perform pg_temp.at('2026-11-03 12:08+00'); perform pg_temp.fresh(); perform pg_temp.sync(); perform pg_temp.fresh();
    v_log := v_log || ', new count: ' || (app.record_count(v_late) ->> 'status');
  exception when others then v_log := v_log || ', new count refused: ' || sqlerrm;
  end;
  return v_log || ', ' || pg_temp.told();
end;
$$;

select
  is (
    pg_temp.story (k.seed),
    'ok',
    format('[story] %s', k.seed)
  )
from
  -- 54, 55 and 70 hold old-dated sorts (70 with a loss).
  (
    select
      generate_series(1, 14)
    union all
    select
      unnest(array[54, 55, 70])
  ) k (seed);

select
  is (
    pg_temp.late_rule (k.seed),
    'ok',
    format('[late entry] %s', k.seed)
  )
from
  generate_series(1, 6) k (seed);

-- 8x: the findings of the review, each through the real writers.
select
  is (
    pg_temp.undo (format('select pg_temp.f1(%L)', late)),
    'A 10.00/136.36 B 10.00/100.00 cogs=13.64 waste=100.00 count=0.00 audit=0 work=0 walks=same',
    format('[reopened order, late=%s]', late)
  )
from
  unnest(array[false, true]) late;

select
  is (
    pg_temp.undo (format('select pg_temp.f2(%L)', late)),
    'A 9.00/170.00 B 9.00/90.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same wasteA=-30.00',
    format('[unrelated line, late=%s]', late)
  )
from
  unnest(array[false, true]) late;

select
  is (
    pg_temp.undo (format('select pg_temp.f3(%s)', k)),
    'header 12:05:00 movement 12:05:00 activation ok',
    format(
      '[clock back before the posting opens, after read %s]',
      k
    )
  )
from
  generate_series(1, 4) k;

select
  is (
    split_part(
      pg_temp.undo (format('select pg_temp.f4(%s)', k)),
      '| later ',
      2
    ),
    'A 10.00/100.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same',
    format(
      '[decision under a clock that goes back after read %s]',
      k
    )
  )
from
  generate_series(1, 4) k;

select
  is (
    pg_temp.undo ('select pg_temp.f5()'),
    'prepare=waiting_for_sync complete=posted ' || 'A 11.00/110.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same',
    '[a count prepared before the opening]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.l1()'),
    'purchase ok',
    '[an abandoned count of a clock months ahead]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.l2()'),
    'fresh token accepted',
    '[a mapping changes while a decision waits]'
  );

select
  is (
    pg_temp.start_story (k.seed),
    'ok',
    format('[ledger start] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 4, 5, 6, 7, 8, 9, 52, 53]) k (seed);

select
  is (
    pg_temp.pair_rule (k.seed),
    'ok',
    format('[order and waste] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 4, 44]) k (seed);

select
  is (
    pg_temp.items_rule (k.seed),
    'ok',
    format('[independent items] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 4, 5, 6, 22]) k (seed);

select
  is (
    pg_temp.decide_story (k.seed),
    'ok',
    format('[waiting order] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 4, 5, 6, 52, 63]) k (seed);

select
  is (
    pg_temp.writers_rule (k.seed),
    'ok',
    format('[other writers] %s', k.seed)
  )
from
  generate_series(1, 8) k (seed);

select
  is (
    split_part(
      pg_temp.undo ('select pg_temp.stale_head()'),
      '| posted ',
      2
    ),
    'b1',
    '[a stale head that waits lets the next order pass]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.head_waits()'),
    'calls b1 | posted b1,w1',
    '[a waiting order at the head does not hold the due one]'
  );

select
  matches (
    pg_temp.undo ('select pg_temp.bad_queue()'),
    '^before \[(o1:canceled:\w+ o2:canceled:\w+)\] after \[\1\]$',
    '[one order that cannot be resolved leaves the queue readable]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.first_instant(61)'),
    'opening ok, old count refused: the server clock was wrong when this count was prepared: prepare the count again, new count: posted, A 10.00/100.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same',
    '[the first instant of an empty ledger came from a wrong clock]'
  );

-- ---------------------------------------------------------------------------
-- Round 8y. What the owner reads, checked against the ledger rows. The rows of
-- all these findings balance; the amounts shown did not.
-- Per item: the value of the current waste documents is the waste cost of the
-- item in the ledger. Only for stories where waste documents are the one source
-- of the waste line.
create function pg_temp.shown_waste () returns text language sql as $$
  with shown as (
    select (l.value ->> 'item_id')::uuid as item_id, sum((l.value ->> 'value')::numeric) as v
    from app.waste_history h cross join lateral jsonb_array_elements(h.lines) l
    where h.is_current and not h.is_void
    group by 1
  ), led as (
    select sm.item_id, -sum(coalesce(s.amount, sm.total_cost)) as v
    from app.stock_movements sm
    left join app.stock_movements t on t.id = sm.adjusts_movement_id
    left join app.reversal_settlement_splits s on s.reversal_movement_id = sm.id
    where coalesce(s.bucket, sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) = 'waste'
    group by 1
  )
  select concat_ws('; ',
    (select string_agg(format('%s shown %s ledger %s', k.name, coalesce(shown.v, 0), coalesce(led.v, 0)), ', ' order by k.name)
      from t_item k left join shown on shown.item_id = k.id left join led on led.item_id = k.id
      where coalesce(shown.v, 0) <> coalesce(led.v, 0)),
    (select 'total of ' || string_agg(h.id::text, ',') from app.waste_history h
      where h.value::numeric <> coalesce((select sum((l.value ->> 'value')::numeric) from jsonb_array_elements(h.lines) l), 0)));
$$;

-- The figures a receipt speaks about.
create function pg_temp.books () returns numeric[] language sql as $$
  select array[
    (select coalesce(sum(quantity), 0) from app.stock_movements),
    (select coalesce(sum(total_cost), 0) from app.stock_movements),
    pg_temp.line('cogs'), pg_temp.line('waste'), pg_temp.line('count')];
$$;

create function pg_temp.receipt (p_before numeric[], p_diff jsonb) returns text language plpgsql as $$
declare a numeric[] := pg_temp.books(); d numeric[]; r numeric[];
begin
  d := array[a[1] - p_before[1], a[2] - p_before[2], a[3] - p_before[3], a[4] - p_before[4],
    -(a[3] - p_before[3] + a[4] - p_before[4] + a[5] - p_before[5])];
  r := array[(p_diff ->> 'stock_quantity')::numeric, (p_diff ->> 'stock_value')::numeric,
    (p_diff ->> 'cogs')::numeric, (p_diff ->> 'waste')::numeric, (p_diff ->> 'profit')::numeric];
  if d = r then return null; end if;
  return format('receipt %s books %s (quantity, value, cogs, waste, profit)', r, d);
end;
$$;

create function pg_temp.doc_places () returns text language sql as $$
  select concat_ws(' ', d.occurred_at, d.event_position) from app.waste_documents d order by d.id desc limit 1;
$$;

create function pg_temp.stocked () returns text language sql as $$
  select concat_ws(' # ',
    (select string_agg(concat_ws('|', b.item_id, b.on_hand_qty, b.on_hand_value), ' ' order by b.item_id) from app.item_balances b),
    (select string_agg(concat_ws('|', x.item_id, x.bucket, x.v), ' ' order by x.item_id, x.bucket) from (
      select sm.item_id, coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(sm.movement_type)) as bucket, sum(sm.total_cost) as v
      from app.stock_movements sm group by 1, 2) x),
    (select string_agg(concat_ws('|', sm.id, sm.event_position), ',' order by sm.id) from app.stock_movements sm where sm.quantity <> 0));
$$;

-- Waste documents: written, corrected (a quantity, a line, the reason alone,
-- nothing at all, with a clock up to 10 minutes back), voided, corrected after
-- their day closed, and purchases dated back.
create function pg_temp.owner_story (p_seed int, p_trace boolean default false) returns text language plpgsql as $$
declare
  v_now timestamptz := '2026-11-12 12:00:00+00';
  v_doc text; v_at timestamptz; v_lines jsonb; v_reason text := 'spoilage';
  v_kind int; v_res jsonb; v_before numeric[]; v_snap text; v_place text; v_log text := '';
  v_bad text; v_old text; v_stock text; v_new jsonb; v_newat timestamptz; v_same boolean;
  v_item text; v_void boolean;
begin
  begin
    perform pg_temp.open(20, (array['10', '10.01', '7.333333'])[1 + pg_temp.r(p_seed, 0, 'ocost', 3)]);
    for i in 1..7 loop
      v_now := v_now + interval '3 minutes';
      perform pg_temp.at(v_now);
      v_kind := case when v_doc is null then 0 else pg_temp.r(p_seed, i, 'okind', 10) end;
      select string_agg(h.id || '=' || h.value, ',' order by h.id) into v_old
        from app.waste_history h where h.successor_id is not null;
      v_snap := null; v_void := false; v_same := false;
      v_item := (array['A', 'B'])[1 + pg_temp.r(p_seed, i, 'oitem', 2)];
      if v_kind in (6, 7) then
        v_log := v_log || format(' | %s buy %s', i, v_item);
        perform pg_temp.buy(
          case when v_at is not null and pg_temp.r(p_seed, i, 'tie', 2) = 0 then v_at else v_now - interval '10 minutes' end,
          jsonb_build_object(v_item, jsonb_build_array(pg_temp.kg(p_seed, i, 'oq', 6), 30 + pg_temp.r(p_seed, i, 'op', 90))));
      else
        v_new := v_lines; v_newat := v_at;
        if v_kind = 0 or v_new is null then
          v_new := jsonb_build_object('A', pg_temp.kg(p_seed, i, 'oa', 3))
            || case when pg_temp.r(p_seed, i, 'two', 2) = 0 then jsonb_build_object('B', pg_temp.kg(p_seed, i, 'ob', 2)) else '{}' end;
          v_newat := v_now - interval '2 minutes';
          if v_kind = 0 then v_doc := null; v_reason := 'spoilage'; end if;
        elsif v_kind = 1 then
          v_new := v_new || jsonb_build_object(v_item, pg_temp.kg(p_seed, i, 'oc', 3));
        elsif v_kind = 2 then
          v_new := case when v_new ? v_item and v_new - v_item <> '{}' then v_new - v_item
            else v_new || jsonb_build_object(v_item, pg_temp.kg(p_seed, i, 'od', 2)) end;
        elsif v_kind in (3, 4) then
          -- Only the reason, or nothing at all, sent by a clock that is behind.
          v_same := v_kind = 4;
          if v_kind = 3 then
            v_reason := case v_reason when 'spoilage' then 'staff_meal' else 'spoilage' end;
          end if;
          perform pg_temp.at(v_now - make_interval(mins => pg_temp.r(p_seed, i, 'back', 11)));
          v_stock := pg_temp.stocked();
          v_snap := pg_temp.snap(); v_place := pg_temp.doc_places();
        elsif v_kind = 5 then
          v_void := true;
        elsif v_kind = 8 then
          v_newat := v_now - make_interval(days => 1 + pg_temp.r(p_seed, i, 'day', 3));
        else
          -- The day of the document closes.
          v_now := v_now + interval '40 days';
          perform pg_temp.at(v_now);
          v_new := v_new || jsonb_build_object(v_item, pg_temp.kg(p_seed, i, 'oe', 3));
        end if;
        v_log := v_log || format(' | %s kind %s %s at %s', i, v_kind, v_new, v_newat);
        v_before := pg_temp.books();
        v_res := app.record_waste(gen_random_uuid(), case when v_void
          then jsonb_build_object('predecessor_id', v_doc, 'lines', '[]'::jsonb)
          else jsonb_strip_nulls(jsonb_build_object('predecessor_id', v_doc, 'occurred_at', v_newat, 'reason_code', v_reason,
            'explanation', case when v_kind = 4 and pg_temp.r(p_seed, i, 'note', 2) = 0 then 'note ' || i end,
            'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id(e.key), 'quantity', e.value #>> '{}', 'unit', 'kg') order by e.key) from jsonb_each(v_new) e)))
          end);
        v_bad := pg_temp.receipt(v_before, v_res -> 'differences');
        if v_kind in (3, 4) then
          -- A new reason is written as two rows of nothing that cancel; stock,
          -- every line per item and every position stay.
          if pg_temp.stocked() <> v_stock then v_bad := concat_ws('; ', v_bad, 'a reason moved amounts'); end if;
          if pg_temp.doc_places() <> v_place then v_bad := concat_ws('; ', v_bad, 'a reason moved the document from ' || v_place || ' to ' || pg_temp.doc_places()); end if;
        end if;
        if v_same then
          if pg_temp.snap() <> v_snap then v_bad := concat_ws('; ', v_bad, 'a repeat moved the ledger'); end if;
        end if;
        if v_void then
          v_doc := null; v_lines := null; v_at := null; v_reason := 'spoilage';
        else
          v_doc := v_res ->> 'document_id';
          v_lines := v_new;
          select d.occurred_at into v_at from app.waste_documents d where d.id = v_doc::bigint;
        end if;
      end if;
      perform pg_temp.at(v_now);
      v_bad := concat_ws('; ', nullif(v_bad, ''), nullif(pg_temp.shown_waste(), ''));
      if v_old is distinct from (select string_agg(h.id || '=' || h.value, ',' order by h.id) from app.waste_history h
          where h.successor_id is not null and h.id::text || '=' || h.value = any (string_to_array(v_old, ','))) then
        v_bad := concat_ws('; ', nullif(v_bad, ''), 'the value of a replaced document changed');
      end if;
      exit when v_bad <> '';
    end loop;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return case when v_bad <> '' then v_bad || v_log when p_trace then 'ok' || v_log else 'ok' end;
    when others then return 'ERROR ' || sqlstate || ' ' || sqlerrm || v_log;
  end;
end;
$$;

-- An order that is canceled and decided with returns: part of one item, all of
-- it, corrected back, nothing made; with a purchase, a waste or a count at its
-- instant between. Every receipt is the books' difference, and A is the same
-- with and without a second item in the order.
create function pg_temp.returns_story (p_seed int, p_b boolean) returns text language plpgsql as $$
declare
  v_t timestamptz := '2026-11-12 10:00:00+00';
  v_now timestamptz := '2026-11-12 11:00:00+00';
  v_thin boolean := pg_temp.r(p_seed, 0, 'thin', 2) = 0;
  v_q int := 2 + pg_temp.r(p_seed, 0, 'rq', 4);
  v_lines jsonb;
  v_kind int; v_res jsonb; v_before numeric[]; v_log text := ''; v_bad text := ''; v_trace text := '';
begin
  v_lines := jsonb_build_object('A', v_q) || case when p_b then '{"B": 1}'::jsonb else '{}' end;
  begin
    perform pg_temp.open(case when v_thin then v_q else 10 end, '10');
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.map_item('dish-B', pg_temp.id('B'));
    if v_thin then
      perform pg_temp.at('2026-11-12 09:00+00'); perform pg_temp.waste('2026-11-12 09:00+00', 'A', v_q);
    end if;
    perform pg_temp.at('2026-11-12 10:01+00'); perform pg_temp.sell('o1', v_t, v_lines, 1);
    perform pg_temp.at('2026-11-12 10:02+00'); perform pg_temp.sell('o1', v_t, v_lines, 2, 'canceled');
    for i in 1..5 loop
      v_now := v_now + interval '5 minutes';
      perform pg_temp.at(v_now);
      -- A short stock that was emptied, then bought, then decided.
      v_kind := case
        when i = 1 then case when v_thin then 4 else pg_temp.r(p_seed, i, 'rk1', 2) end
        when i = 2 and v_thin then (array[0, 1, 3])[1 + pg_temp.r(p_seed, i, 'rk2', 3)]
        else pg_temp.r(p_seed, i, 'rk', 7) end;
      v_log := v_log || format(' | %s kind %s', i, v_kind);
      if v_kind = 4 then
        perform pg_temp.buy(case when pg_temp.r(p_seed, i, 'late', 2) = 0 then v_t else v_now - interval '1 minute' end, jsonb_build_object('A', jsonb_build_array(5, 90 + pg_temp.r(p_seed, i, 'rp', 90))));
        perform pg_temp.drain();
      elsif v_kind = 5 then
        if (select on_hand_qty from app.item_balances where item_id = pg_temp.id('A')) >= 1 then
          perform pg_temp.waste(v_t, 'A', 1);
        end if;
      elsif v_kind = 6 then
        -- A count dated before later movements may be refused.
        begin
          perform pg_temp.count(v_t, jsonb_build_object('A', pg_temp.r(p_seed, i, 'rc', 9)));
        exception when others then v_log := v_log || ' refused';
        end;
        perform pg_temp.drain();
      else
        v_before := pg_temp.books();
        v_res := app.set_order_disposition(gen_random_uuid(), 'o1', case when v_kind = 3 then 'not_made' else 'made' end,
          (select token from app.order_decision_queue where order_id = 'o1'), 'x',
          case v_kind
            when 0 then jsonb_build_array(jsonb_build_object('stock_item_id', pg_temp.id('A'), 'returned', (1 + pg_temp.r(p_seed, i, 'rr', v_q - 1))::text))
            when 1 then jsonb_build_array(jsonb_build_object('stock_item_id', pg_temp.id('A'), 'returned', v_q::text))
            when 2 then '[]'::jsonb
          end);
        if not exists (select 1 from app.accounting_work_queue q where q.eligible) then
          v_bad := coalesce(pg_temp.receipt(v_before, v_res -> 'differences'), '');
        end if;
        perform pg_temp.drain();
      end if;
      v_trace := v_trace || format(' | %s %s %s/%s', i,
        (select format('%s/%s', on_hand_qty::numeric(12, 2), on_hand_value) from app.item_balances where item_id = pg_temp.id('A')),
        (select coalesce(sum(total_cost), 0) from app.stock_movements where item_id = pg_temp.id('A') and movement_type in ('sale', 'sale_reversal')),
        (select coalesce(sum(total_cost), 0) from app.stock_movements where item_id = pg_temp.id('A') and movement_type in ('waste', 'waste_reversal')));
      exit when v_bad <> '';
    end loop;
    if v_bad = '' then v_bad := coalesce(pg_temp.sound(), ''); end if;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then return case when v_bad <> '' then 'BAD ' || v_bad || v_log else v_trace end;
    when others then return 'BAD ERROR ' || sqlstate || ' ' || sqlerrm || v_log;
  end;
end;
$$;

create function pg_temp.returns_rule (p_seed int) returns text language plpgsql as $$
declare v1 text := pg_temp.returns_story(p_seed, false); v2 text;
begin
  if v1 like 'BAD%' then return 'alone: ' || v1; end if;
  v2 := pg_temp.returns_story(p_seed, true);
  if v2 like 'BAD%' then return 'with B: ' || v2; end if;
  if v1 = v2 then return 'ok'; end if;
  return 'alone ' || v1 || ' # with B ' || v2;
end;
$$;

-- What the activation page offers: every item without an opening line is
-- confirmed as zero at the start.
create function pg_temp.page_activates () returns void language sql as $$
  select app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(),
    array(select si.id from app.stock_items si
      where not exists (select 1 from app.opening_stock_lines l where l.item_id = si.id)));
$$;

-- Before the activation: purchases, sorts, counts prepared or completed, new
-- items and an opening of some of the others, in any order. Then the page can
-- activate, and normal work goes on.
create function pg_temp.before_story (p_seed int, p_trace boolean default false) returns text language plpgsql as $$
declare
  v_now timestamptz := '2026-11-10 12:00:00+00';
  c_m uuid := 'cf000000-0000-4000-8000-0000000000f6';
  v_kind int; v_item text; v_at timestamptz; v_log text := ''; v_bad text; v_opened boolean := false;
  v_new uuid; v_names jsonb;
begin
  begin
    for i in 1..5 loop
      v_now := v_now + interval '3 minutes';
      perform pg_temp.at(v_now);
      v_kind := pg_temp.r(p_seed, i, 'bk', 7);
      v_item := (array['A', 'B'])[1 + pg_temp.r(p_seed, i, 'bi', 2)];
      v_at := v_now - make_interval(days => pg_temp.r(p_seed, i, 'bd', 4), mins => 1);
      v_log := v_log || format(' | %s kind %s %s at %s', i, v_kind, v_item, v_at);
      begin
        if v_kind in (0, 1) then
          perform pg_temp.buy(v_at, jsonb_build_object(v_item, jsonb_build_array(pg_temp.kg(p_seed, i, 'bq', 6), 40)));
        elsif v_kind = 2 then
          perform app.record_purchase(jsonb_build_object('request_id', gen_random_uuid(), 'purchased_at', v_at,
            'lines', jsonb_build_array(jsonb_build_object('item_id', c_m, 'quantity', '4', 'unit', 'kg', 'amount_paid', '80',
              'expected_base_unit', 'kg', 'expected_factor', '1'))));
          perform pg_temp.sort(jsonb_build_object('request_id', gen_random_uuid(), 'mixed_item_id', c_m, 'occurred_at', v_at,
            'qty_taken', '2', 'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1.5'))));
        elsif v_kind = 3 then
          perform pg_temp.prepare(v_at, jsonb_build_object(v_item, 3));
        elsif v_kind = 4 then
          perform pg_temp.count(v_at, jsonb_build_object(v_item, 1 + pg_temp.r(p_seed, i, 'bc', 8)));
        elsif v_kind = 5 then
          v_new := gen_random_uuid();
          insert into app.stock_items (id, name, kind, base_unit, count_frequency, loss_pct)
          values (v_new, '8y N' || i, 'seafood', 'kg', 'daily', 0);
          insert into t_item values (v_new, 'N' || i);
          if pg_temp.r(p_seed, i, 'bn', 2) = 0 then
            perform pg_temp.buy(v_at, jsonb_build_object('N' || i, jsonb_build_array(2, 20)));
          end if;
        elsif not v_opened then
          select jsonb_agg(jsonb_build_object('item_id', k.id, 'quantity', '10', 'unit', 'kg', 'unit_cost', '10',
              'expected_base_unit', 'kg', 'expected_factor', '1'))
            into v_names
            from (select id from t_item union all select c_m) k
            where not exists (select 1 from app.stock_movements m where m.item_id = k.id)
              and pg_temp.r(p_seed, i, 'bo' || k.id::text, 3) > 0;
          if v_names is not null then
            perform pg_temp.fresh();
            perform app.record_opening_stock(v_at, v_names, gen_random_uuid());
            v_opened := true;
          end if;
        end if;
      exception when others then
        -- What the writers refuse before the opening may be refused.
        v_log := v_log || ' refused ' || sqlerrm;
      end;
    end loop;
    v_now := v_now + interval '3 minutes';
    perform pg_temp.at(v_now);
    -- A ledger where nothing was entered needs an opening first.
    if not exists (select 1 from app.stock_movements) then
      perform app.record_opening_stock(v_now, jsonb_build_array(jsonb_build_object('item_id', c_m, 'quantity', '10', 'unit', 'kg',
        'unit_cost', '10', 'expected_base_unit', 'kg', 'expected_factor', '1')), gen_random_uuid());
    end if;
    perform pg_temp.fresh();
    perform pg_temp.page_activates();
    -- Then normal work.
    perform pg_temp.at(v_now + interval '3 minutes');
    perform pg_temp.buy(v_now + interval '2 minutes', '{"A": [5, 50], "B": [5, 50]}');
    perform pg_temp.at(v_now + interval '6 minutes');
    perform pg_temp.waste(v_now + interval '5 minutes', 'A', 2);
    perform pg_temp.at(v_now + interval '9 minutes');
    perform pg_temp.count(v_now + interval '8 minutes', '{"A": 3, "B": 2}');
    perform pg_temp.settle();
    v_bad := coalesce(pg_temp.sound(), '');
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return case when v_bad <> '' then v_bad || v_log when p_trace then 'ok' || v_log else 'ok' end;
    when others then return 'ERROR ' || sqlstate || ' ' || sqlerrm || v_log;
  end;
end;
$$;

-- The first instant of an empty ledger and the border of its window.
create function pg_temp.old_count () returns text language plpgsql as $$
declare v_payload jsonb;
begin
  v_payload := jsonb_build_object('request_id', gen_random_uuid(), 'frequency', 'daily', 'counted_at', '2026-10-01T12:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'counted_qty', '10', 'expected_base_unit', 'kg')));
  perform pg_temp.at('2026-12-01 12:00+00'); perform app.record_count(v_payload);
  perform pg_temp.at('2026-10-01 12:05+00');
  perform app.record_opening_stock('2026-10-01T12:00:00Z',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '10', 'unit', 'kg', 'unit_cost', '10',
      'expected_base_unit', 'kg', 'expected_factor', '1')), gen_random_uuid());
  return 'opening ok';
end;
$$;

-- The scenes of the findings of the review of round 8x.
create function pg_temp.ledger_now () returns text language sql as $$
  select (select string_agg(format('%s %s/%s', k.name, b.on_hand_qty::numeric(12, 2), b.on_hand_value), ' ' order by k.name)
      from app.item_balances b join t_item k on k.id = b.item_id)
    || format(' cogs=%s waste=%s audit=%s', pg_temp.line('cogs'), pg_temp.line('waste'), (select count(*) from app.audit_accounting_state()));
$$;

create function pg_temp.decide_returned (p_dec text, p_returned jsonb) returns jsonb language plpgsql as $$
begin
  perform set_config('app.t_change_chosen', '', true);
  return app.set_order_disposition(gen_random_uuid(), 'o1', p_dec,
    (select token from app.order_decision_queue where order_id = 'o1'), 'x', p_returned);
end;
$$;

create function pg_temp.v1 (p_b boolean) returns text language plpgsql as $$
declare v_l jsonb := case when p_b then '{"A": 1, "B": 1}' else '{"A": 1}' end;
begin
  perform pg_temp.open();
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.map_item('dish-B', pg_temp.id('B'));
  perform pg_temp.at('2026-11-12 10:01+00'); perform pg_temp.sell('o1', '2026-11-12 10:00+00', v_l, 1);
  perform pg_temp.at('2026-11-12 10:02+00'); perform pg_temp.sell('o1', '2026-11-12 10:00+00', v_l, 2, 'canceled');
  perform pg_temp.at('2026-11-12 10:03+00');
  perform pg_temp.decide_returned('made', jsonb_build_array(jsonb_build_object('stock_item_id', pg_temp.id('A'), 'returned', '1')));
  perform pg_temp.drain();
  perform pg_temp.at('2026-11-12 10:04+00'); perform pg_temp.buy('2026-11-12 10:00+00', '{"A": [10, 300]}');
  perform pg_temp.at('2026-11-12 10:05+00'); perform pg_temp.decide_returned('made', '[]');
  perform pg_temp.drain();
  return pg_temp.ledger_now();
end;
$$;

create function pg_temp.v2 () returns text language plpgsql as $$
declare d text; v text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-12 12:05+00'); d := pg_temp.waste('2026-11-12 12:03+00', 'A', 2);
  perform pg_temp.at('2026-11-12 12:06+00'); perform pg_temp.buy('2026-11-12 12:04+00', '{"A": [10, 300]}');
  v := 'before ' || pg_temp.ledger_now();
  perform pg_temp.at('2026-11-12 12:01+00');
  perform pg_temp.correct(d, '2026-11-12 12:03+00', '{"A": 2}', 'staff_meal');
  return v || ' | after ' || pg_temp.ledger_now() || ' at ' || (select string_agg(occurred_at::text, ',' order by id) from app.waste_documents);
end;
$$;

create function pg_temp.open_some (p_names text[]) returns void language plpgsql as $$
begin
  perform pg_temp.at('2026-11-12 09:00+00');
  perform app.record_opening_stock('2026-11-12T09:00:00Z',
    (select jsonb_agg(jsonb_build_object('item_id', k.id, 'quantity', '10', 'unit', 'kg', 'unit_cost', '10',
        'expected_base_unit', 'kg', 'expected_factor', '1'))
      from (select id, name from t_item union all select 'cf000000-0000-4000-8000-0000000000f6'::uuid, 'M') k
      where k.name = any (p_names)),
    gen_random_uuid());
end;
$$;

create function pg_temp.v3 (p_zero boolean) returns text language plpgsql as $$
begin
  perform pg_temp.open_some(array['A', 'M']);
  perform pg_temp.at('2026-11-12 10:00+00'); perform pg_temp.buy('2026-11-12 10:00+00', '{"B": [2, 20]}');
  perform app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(),
    case when p_zero then array[pg_temp.id('B')] else '{}'::uuid[] end);
  return 'activated ' || pg_temp.ledger_now();
end;
$$;

create function pg_temp.v4 () returns text language plpgsql as $$
declare v jsonb; v_s text;
begin
  perform pg_temp.open(5, '10');
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-12 09:00+00'); perform pg_temp.waste('2026-11-12 09:00+00', 'A', 5);
  perform pg_temp.at('2026-11-12 10:00+00'); perform pg_temp.sell('o1', '2026-11-12 10:00+00', '{"A": 5}', 1);
  perform pg_temp.at('2026-11-12 10:30+00'); perform pg_temp.sell('o1', '2026-11-12 10:00+00', '{"A": 5}', 2, 'canceled');
  perform pg_temp.at('2026-11-12 11:00+00'); perform pg_temp.buy('2026-11-12 11:00+00', '{"A": [5, 85]}');
  v_s := pg_temp.ledger_now();
  perform pg_temp.at('2026-11-12 12:00+00'); v := pg_temp.decide_returned('not_made', null);
  perform pg_temp.drain();
  return 'before ' || v_s || ' | after ' || pg_temp.ledger_now() || ' | receipt ' || (v -> 'differences')::text;
end;
$$;

create function pg_temp.history () returns text language sql as $$
  select string_agg(format('doc N cur=%s value=%s [%s]', h.is_current, h.value,
      (select string_agg(format('%s:%s', l ->> 'name', l ->> 'value'), ' ') from jsonb_array_elements(h.lines) l)), '; ' order by h.id)
    from app.waste_history h;
$$;

create function pg_temp.v5 () returns text language plpgsql as $$
declare d text; v text;
begin
  perform pg_temp.open();
  perform pg_temp.at('2026-11-12 12:00+00');
  d := pg_temp.correct(null, '2026-11-12 11:00+00', '{"A": 2, "B": 1}');
  perform pg_temp.at('2026-11-12 12:05+00');
  d := pg_temp.correct(d, '2026-11-12 11:00+00', '{"A": 3, "B": 1}');
  v := pg_temp.history();
  perform pg_temp.take_back(d);
  return v || ' || voided: ' || pg_temp.history() || ' | ' || pg_temp.ledger_now();
end;
$$;

select
  is (
    pg_temp.owner_story (k.seed),
    'ok',
    format('[owner amounts] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 5, 7, 10, 21, 29]) k (seed);

select
  is (
    pg_temp.returns_rule (k.seed),
    'ok',
    format('[orders with returns] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 6, 8, 20, 24]) k (seed);

select
  is (
    pg_temp.before_story (k.seed),
    'ok',
    format('[before the activation] %s', k.seed)
  )
from
  unnest(array[1, 2, 3, 4, 5, 6]) k (seed);

select
  is (
    pg_temp.undo ('select pg_temp.old_count()'),
    'opening ok',
    '[the window border of an empty ledger came from a wrong clock]'
  );

-- The five findings of the review of round 8x, with its numbers.
select
  is (
    pg_temp.undo (format('select pg_temp.v1(%L)', b)),
    case
      when b then 'A 19.00/390.00 B 9.00/90.00 cogs=0.00 waste=20.00 audit=0'
      else 'A 19.00/390.00 B 10.00/100.00 cogs=0.00 waste=10.00 audit=0'
    end,
    format(
      '[a return of everything keeps its position, second item=%s]',
      b
    )
  )
from
  unnest(array[false, true]) b;

select
  is (
    pg_temp.undo ('select pg_temp.v2()'),
    'before A 18.00/380.00 B 10.00/100.00 cogs=0.00 waste=20.00 audit=0 | after A 18.00/380.00 B 10.00/100.00 cogs=0.00 waste=20.00 audit=0 at 2026-11-12 12:03:00+00,2026-11-12 12:03:00+00',
    '[a new reason does not move the time]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.v3(true)'),
    'activated A 10.00/100.00 B 2.00/20.00 cogs=0.00 waste=0.00 audit=0',
    '[an item bought before the opening is zero at the start]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.v4()'),
    'before A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=135.00 audit=0 | after A 5.00/85.00 B 10.00/100.00 cogs=0.00 waste=50.00 audit=0 | receipt {"cogs": "0.00", "waste": "-85.00", "profit": "85.00", "stock_value": "85.00", "stock_quantity": "5"}',
    '[the receipt of a decision is the difference of the lines]'
  );

select
  is (
    pg_temp.undo ('select pg_temp.v5()'),
    'doc N cur=f value=30.00 [8w A:20.00 8w B:10.00]; doc N cur=t value=40.00 [8w A:30.00 8w B:10.00] || voided: doc N cur=f value=30.00 [8w A:20.00 8w B:10.00]; doc N cur=f value=40.00 [8w A:30.00 8w B:10.00]; doc N cur=f value=0.00 [] | A 10.00/100.00 B 10.00/100.00 cogs=0.00 waste=0.00 audit=0',
    '[the value of a document is what the ledger holds for it]'
  );

select
  pass ('all scenes ran');

select
  *
from
  finish ();

rollback;
