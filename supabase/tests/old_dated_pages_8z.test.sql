-- PR 63 round 8z. What the owner reads for a document dated in a closed period.
-- Its rows are closed_period rows with a kind, and later differences are cover
-- rows that point at them. Each scene writes through the real writer, opens its
-- own stock and leaves nothing behind. Every number is worked out by hand:
-- stock is 10 kg of A at 10 and of M at 50.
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

create function pg_temp.hist () returns text language sql as $$
  select string_agg(format('%s/%s/%s/%s/%s', h.qty_taken::numeric(12,2), h.sizes_qty::numeric(12,2), h.loss_qty::numeric(12,2), h.loss_value, h.cost_per_kg::numeric(12,2)), ' | ' order by h.qty_taken)
  from app.sort_history h
$$;

create function pg_temp.dosort (p_at timestamptz, p_take numeric, p_a numeric) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_sort(jsonb_build_object('request_id', gen_random_uuid(), 'mixed_item_id', 'cf000000-0000-4000-8000-0000000000f6', 'occurred_at', p_at, 'qty_taken', p_take::text,
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', p_a::text))))::text
$$;

create function pg_temp.buym (p_at timestamptz, p_q numeric, p_amt numeric) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_purchase(jsonb_build_object('request_id', gen_random_uuid(), 'purchased_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'cf000000-0000-4000-8000-0000000000f6', 'quantity', p_q::text, 'unit', 'kg', 'amount_paid', p_amt::text, 'expected_base_unit', 'kg', 'expected_factor', '1'))))
$$;

create function pg_temp.wastem (p_at timestamptz, p_q numeric) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste(gen_random_uuid(), jsonb_build_object('occurred_at', p_at, 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'cf000000-0000-4000-8000-0000000000f6', 'quantity', p_q::text, 'unit', 'kg')))) ->> 'document_id'
$$;

create function pg_temp.balances_hold () returns boolean language sql as $$
  select not exists (
    select 1 from app.item_balances b
    where b.on_hand_qty is distinct from (select coalesce(sum(m.quantity), 0) from app.stock_movements m where m.item_id = b.item_id)
      or b.on_hand_value is distinct from (select coalesce(sum(m.total_cost), 0) from app.stock_movements m where m.item_id = b.item_id))
$$;

-- Sorting page (sort_history).
savepoint s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-09 12:00+00');

select
  pg_temp.dosort ('2026-10-02 10:00+00', 4, 3);

select
  is (
    pg_temp.hist (),
    '4.00/3.00/1.00/50.00/50.00',
    'an old-dated sort shows what it took, gave and lost'
  );

select
  pg_temp.at ('2026-11-09 13:00+00');

select
  pg_temp.buym ('2026-10-01 12:00+00', 10, 900);

select
  is (
    pg_temp.hist (),
    '4.00/3.00/1.00/50.00/50.00',
    'a later receipt does not reprice a closed sort'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-10-02 12:00+00');

select
  pg_temp.dosort ('2026-10-02 10:00+00', 4, 3);

select
  pg_temp.at ('2026-11-20 13:00+00');

select
  pg_temp.buym ('2026-10-01 12:00+00', 10, 900);

select
  is (
    pg_temp.hist (),
    '4.00/3.00/1.00/50.00/50.00',
    'an open sort that crossed the border reads the same'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-09 12:00+00');

select
  pg_temp.dosort ('2026-10-02 10:00+00', 4, 3);

select
  pg_temp.dosort ('2026-10-02 10:00+00', 2, 2);

select
  is (
    pg_temp.hist (),
    '2.00/2.00/0.00/0.00/50.00 | 4.00/3.00/1.00/50.00/50.00',
    'two sorts at one instant keep their own rows'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-10-05 12:00+00');

select
  pg_temp.dosort ('2026-10-05 10:00+00', 6, 5);

select
  pg_temp.at ('2026-10-05 13:00+00');

select
  pg_temp.buym ('2026-10-02 12:00+00', 10, 900);

select
  is (
    pg_temp.hist (),
    '6.00/5.00/1.00/70.00/70.00',
    'an open sort is revalued as before'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-09 12:00+00');

select
  pg_temp.dosort ('2026-10-02 10:00+00', 6, 5);

select
  pg_temp.at ('2026-11-09 13:00+00');

select
  pg_temp.wastem ('2026-11-08 23:00+00', 8);

select
  pg_temp.at ('2026-11-10 06:00+00');

select
  pg_temp.buym ('2026-11-10 06:00+00', 5, 450);

select
  is (
    pg_temp.hist (),
    '6.00/5.00/1.00/90.00/50.00',
    'a short closed sort covered in the window: the loss carries its share'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-09 12:00+00');

select
  pg_temp.dosort ('2026-10-02 10:00+00', 6, 5);

select
  pg_temp.at ('2026-11-09 13:00+00');

select
  pg_temp.wastem ('2026-11-08 23:00+00', 8);

select
  pg_temp.at ('2026-12-20 06:00+00');

select
  pg_temp.buym ('2026-12-20 06:00+00', 5, 450);

select
  is (
    pg_temp.hist (),
    '6.00/5.00/1.00/90.00/50.00',
    'the same when the cover is a row of a closed day'
  );

select
  pg_temp.at ('2026-12-20 07:00+00');

select
  pg_temp.buym ('2026-11-30 06:00+00', 3, 600);

select
  is (
    pg_temp.hist (),
    '6.00/5.00/1.00/90.00/50.00',
    'a difference that became cost of goods is not the sort''s'
  );

select
  ok (
    pg_temp.balances_hold (),
    'item balances are the ledger'
  );

rollback to s;

-- Counts page: history and derivation detail.
select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  pg_temp.count ('2026-10-05 10:00+00', '{"A": 3, "B": 12}');

select
  results_eq (
    $q$select shortage_value, surplus_value, compensator_sum from app.stock_count_history$q$,
    $q$values (70.00::numeric, 20.00::numeric, 0::numeric)$q$,
    'an old-dated count shows its shortage and surplus'
  );

select
  is (
    (
      select
        string_agg(
          concat_ws(
            '/',
            p ->> 'role',
            p ->> 'movement_type',
            p ->> 'quantity',
            p ->> 'total_cost'
          ),
          ' | '
          order by
            (p ->> 'total_cost')::numeric
        )
      from
        jsonb_array_elements(
          app.stock_count_derivation_detail (
            (
              select
                id
              from
                app.stock_counts
            )
          ) -> 'lines'
        ) l,
        jsonb_array_elements(l -> 'postings') p
    ),
    'original/closed_period/-7/-70 | original/closed_period/2/20',
    'and its detail lists the rows of the closed day'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  pg_temp.count ('2026-10-05 10:00+00', '{"A": 3}');

select
  pg_temp.at ('2026-11-20 13:00+00');

select
  pg_temp.waste ('2026-11-20 11:00+00', 'A', 8);

select
  pg_temp.at ('2026-11-21 13:00+00');

select
  pg_temp.buy ('2026-11-21 13:00+00', '{"A": [10, 500]}');

select
  is (
    (
      select
        string_agg(
          concat_ws('/', p ->> 'role', p ->> 'total_cost'),
          ' | '
          order by
            (p ->> 'movement_id')::bigint
        )
      from
        jsonb_array_elements(
          app.stock_count_derivation_detail (
            (
              select
                id
              from
                app.stock_counts
            )
          ) -> 'lines'
        ) l,
        jsonb_array_elements(l -> 'postings') p
    ),
    'original/-70 | adjustment/-200',
    'a revaluation of a closed count row is listed with it'
  );

rollback to s;

-- Order cost page.
select
  pg_temp.open (2, '10');

select
  pg_temp.map_item ('dish-A', pg_temp.id ('A'));

select
  pg_temp.at ('2026-10-05 12:00+00');

select
  pg_temp.sell ('o1', '2026-10-05 10:00+00', '{"A": 5}', 1);

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  pg_temp.buy ('2026-11-20 12:00+00', '{"A": [10, 300]}');

select
  is (
    (
      select
        string_agg(
          concat_ws(
            '/',
            x ->> 'total_cost',
            (
              select
                m.total_cost::text
              from
                app.stock_movements m
              where
                m.id = (x ->> 'adjusts_movement_id')::bigint
            )
          ),
          ' '
        )
      from
        jsonb_array_elements(app.order_cost_detail ('o1') -> 'applications') a,
        jsonb_array_elements(a -> 'adjustments') x
    ),
    '-60/-30.00',
    'a cover written on a closed day is shown with the row that it revalues'
  );

rollback to s;

select
  pg_temp.open ();

select
  pg_temp.map_item ('dish-A', pg_temp.id ('A'));

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  pg_temp.sell ('o1', '2026-10-05 10:00+00', '{"A": 3}', 1);

select
  is (
    (
      select
        string_agg(
          concat_ws(
            '/',
            x ->> 'movement_type',
            x ->> 'quantity',
            x ->> 'total_cost'
          ),
          ' '
        )
      from
        jsonb_array_elements(app.order_cost_detail ('o1') -> 'applications') a,
        jsonb_array_elements(a -> 'posted') x
    ),
    'closed_period/-3/-30',
    'an old-dated order shows its posted row'
  );

-- Shift list and detail.
select
  is (
    (
      select
        concat_ws(
          '/',
          r ->> 'completed_orders_covered',
          r ->> 'completed_orders_denominator',
          r ->> 'provisional_deficit_count',
          r -> 'latest_difference' ->> 'cogs_difference'
        )
      from
        (
          select
            app.list_shift_accounting_status ()
        ) q (v),
        jsonb_path_query(
          to_jsonb(q.v),
          'strict $.** ? (@.shift_id == "sh-8u")'
        ) r
      limit
        1
    ),
    '1/1/0/0.00',
    'and its shift counts it as covered'
  );

-- Order decisions page.
select
  pg_temp.at ('2026-11-20 13:00+00');

select
  pg_temp.sell (
    'o1',
    '2026-10-05 10:00+00',
    '{"A": 3}',
    2,
    'canceled'
  );

select
  app.set_order_disposition (
    gen_random_uuid(),
    'o1',
    'made',
    (
      select
        token
      from
        app.order_decision_queue
      where
        order_id = 'o1'
    ),
    'x',
    jsonb_build_array(
      jsonb_build_object(
        'stock_item_id',
        pg_temp.id ('A'),
        'returned',
        '1'
      )
    )
  );

select
  pg_temp.drain ();

select
  results_eq (
    $q$select differences ->> 'waste', differences ->> 'stock_quantity', differences ->> 'stock_value' from app.order_decision_queue$q$,
    $q$values ('-10.00', '1', '10.00')$q$,
    'the decision queue reads the closed rows'
  );

rollback to s;

-- Purchases page.
select
  pg_temp.open ();

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  pg_temp.buym ('2026-10-05 10:00+00', 5, 500);

select
  results_eq (
    $q$select p.total_paid, (select sum(l.amount_paid) from app.purchase_lines l where l.purchase_id = p.id) from app.purchases p$q$,
    $q$select sum(total_cost)::numeric(14,2), sum(total_cost) from app.stock_movements where closed_economic_kind = 'purchase'$q$,
    'an old-dated purchase shows what the ledger received'
  );

rollback to s;

-- Opening page: the writer refuses a date before the window.
select
  pg_temp.at ('2026-11-20 12:00+00');

select
  throws_ok (
    $q$select app.record_opening_stock('2026-10-05T10:00:00Z', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1', 'unit', 'kg', 'unit_cost', '1', 'expected_base_unit', 'kg', 'expected_factor', '1')), gen_random_uuid())$q$,
    '22023',
    null,
    'an opening cannot be dated in a closed period'
  );

rollback to s;

-- Activation page: an old-dated manual waste is still without a receipt.
select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    (
      select
        jsonb_agg(
          jsonb_build_object(
            'item_id',
            id,
            'quantity',
            '10',
            'unit',
            'kg',
            'unit_cost',
            '10',
            'expected_base_unit',
            'kg',
            'expected_factor',
            '1'
          )
        )
      from
        t_item
      where
        name <> 'A'
    ),
    gen_random_uuid()
  );

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  app.post_movements (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        pg_temp.id ('A'),
        'movement_type',
        'purchase',
        'quantity',
        '5',
        'unit',
        'kg',
        'unit_cost',
        '10',
        'occurred_at',
        '2026-10-02T10:00:00Z'
      )
    )
  );

select
  app.post_movements (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        pg_temp.id ('A'),
        'movement_type',
        'waste',
        'quantity',
        '2',
        'unit',
        'kg',
        'occurred_at',
        '2026-10-05T10:00:00Z'
      )
    )
  );

select
  is (
    (
      select
        c ->> 'count'
      from
        jsonb_array_elements(app.opening_activation_review () -> 'checklist') c
      where
        c ->> 'code' = 'unreceipted_outflows'
    ),
    '1',
    'the review counts the closed waste row'
  );

select
  throws_ok (
    $q$select app.activate_inventory(gen_random_uuid(), app.opening_manifest_token(), array[pg_temp.id('A'), 'cf000000-0000-4000-8000-0000000000f6'::uuid])$q$,
    '22023',
    'unreceipted outflows',
    'and activation refuses it'
  );

rollback to s;

-- Waste page: the unit factor changes between a document and its correction,
-- and an item leaves the document and returns, across the border.
create function pg_temp.crate (p_factor numeric, p_from timestamptz) returns void language sql as $$
  select app.set_item_conversion(gen_random_uuid(), pg_temp.id('A'), 'crate8z', p_factor, p_from, null, app.schedule_token('conversion', pg_temp.id('A'), 'crate8z'), 'x');
$$;

create temp table w_doc (id text);

create function pg_temp.w (p_pred text, p_a text) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  insert into w_doc
  select app.record_waste(gen_random_uuid(), jsonb_strip_nulls(jsonb_build_object('predecessor_id', p_pred, 'occurred_at', '2026-10-05T10:00:00Z', 'reason_code', 'spoilage',
    'lines', (select jsonb_agg(x order by x ->> 'item_id') from (values
      (case when p_a is not null then jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', p_a, 'unit', 'crate8z') end),
      (jsonb_build_object('item_id', pg_temp.id('B'), 'quantity', '1', 'unit', 'kg'))) v(x) where x is not null)))) ->> 'document_id';
$$;

create function pg_temp.last () returns text language sql as $$
  select id from w_doc order by id::bigint desc limit 1
$$;

-- history value / recognized waste / on hand of A, and the ledger agrees
create function pg_temp.wrep () returns text language sql as $$
  select concat_ws('/',
    (select value from app.waste_history where is_current),
    (select sum(amount)::numeric(14,2) from app.recognized_contribution where bucket = 'waste'),
    (select on_hand_qty::numeric(12,2) from app.item_balances where item_id = pg_temp.id('A')),
    pg_temp.balances_hold())
$$;

select
  pg_temp.open (20, '10');

select
  app.add_custom_unit (gen_random_uuid(), 'crate8z', 'crate 8z');

select
  pg_temp.crate (2, '2026-09-01 00:00+00');

savepoint u;

select
  pg_temp.at ('2026-10-05 12:00+00');

select
  pg_temp.w (null, '2');

select
  pg_temp.crate (3, '2026-10-05 00:00+00');

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  is (
    pg_temp.wrep (),
    '50.00/50.00/16.00/t',
    'a factor change alone moves nothing'
  );

select
  pg_temp.w (pg_temp.last (), '2');

select
  is (
    pg_temp.wrep (),
    '70.00/70.00/14.00/t',
    'a closed correction takes the factor of its date'
  );

select
  pg_temp.w (pg_temp.last (), null);

select
  is (
    pg_temp.wrep (),
    '10.00/10.00/20.00/t',
    'the item leaves the document'
  );

select
  pg_temp.crate (5, '2026-10-05 00:00+00');

select
  pg_temp.w (pg_temp.last (), '2');

select
  is (
    pg_temp.wrep (),
    '110.00/110.00/10.00/t',
    'and returns'
  );

rollback to u;

select
  pg_temp.at ('2026-11-20 12:00+00');

select
  pg_temp.w (null, '2');

select
  is (
    pg_temp.wrep (),
    '50.00/50.00/16.00/t',
    'an old-dated document in crates'
  );

select
  pg_temp.crate (3, '2026-10-05 00:00+00');

select
  pg_temp.w (pg_temp.last (), null);

select
  pg_temp.w (pg_temp.last (), '2');

select
  is (
    pg_temp.wrep (),
    '70.00/70.00/14.00/t',
    'leaves and returns with the new factor'
  );

select
  *
from
  finish ();

rollback;
