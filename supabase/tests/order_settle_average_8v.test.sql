-- PR 63 round 8v.
-- O: at one instant the walk takes the operations of an item in the order in
-- which they were written.
-- F: what a receipt pays for the shortages of one event does not depend on the
-- number of its pieces.
-- A: a certified event leaves the average that an ordinary walk leaves.
-- The expected numbers are worked out by hand. A is 10 kg at 10, B 10 kg at 10,
-- M (mixed fish) 10 kg at 50.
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
    'ce000000-0000-4000-8000-0000000000e1',
    'authenticated',
    'authenticated',
    'round8v@theshark.test',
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
  ('ce000000-0000-4000-8000-0000000000e1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"ce000000-0000-4000-8000-0000000000e1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('ce000000-0000-4000-8000-0000000000e4', 'A'),
  ('ce000000-0000-4000-8000-0000000000e5', 'B');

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
    'ce000000-0000-4000-8000-0000000000e6',
    '8v M',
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
  '8v ' || k.name,
  case
    when k.name = 'A' then 'fish_size'
    else 'seafood'
  end,
  'kg',
  'daily',
  0,
  case
    when k.name = 'A' then 'ce000000-0000-4000-8000-0000000000e6'::uuid
  end
from
  t_item k;

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    (
      select
        jsonb_agg(
          jsonb_build_object(
            'item_id',
            k.id,
            'quantity',
            '10',
            'unit',
            'kg',
            'unit_cost',
            case
              when k.id = 'ce000000-0000-4000-8000-0000000000e6' then '50'
              else '10'
            end,
            'expected_base_unit',
            'kg',
            'expected_factor',
            '1'
          )
        )
      from
        (
          select
            id
          from
            t_item
          union all
          select
            'ce000000-0000-4000-8000-0000000000e6'::uuid
        ) k
    ),
    gen_random_uuid()
  );

select
  app.activate_inventory (
    gen_random_uuid(),
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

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
create function pg_temp.snap () returns text language sql as $$
  select (select md5(string_agg(concat_ws('|', sm.id, sm.item_id, sm.occurred_at, sm.quantity, sm.total_cost, sm.posting_bucket), ',' order by sm.id)) from app.stock_movements sm)
    || (select string_agg(concat_ws('|', k.name, b.on_hand_qty::numeric(20, 6), b.on_hand_value), ' ' order by k.name) from app.item_balances b join t_item k on k.id = b.item_id);
$$;

create function pg_temp.walks_change_nothing () returns boolean language plpgsql as $$
declare v_s0 text; v_s1 text; v_s2 text; v_items uuid[];
begin
  select array_agg(id) || 'ce000000-0000-4000-8000-0000000000e6'::uuid into v_items from t_item;
  v_s0 := pg_temp.snap();
  begin
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s1 := pg_temp.snap();
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, 'entry_8u_full' from app.replay_checkpoints cp
    where not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s2 := pg_temp.snap();
    raise exception using errcode = 'ZZ002';
  exception when sqlstate 'ZZ002' then null;
  end;
  return v_s1 = v_s0 and v_s2 = v_s0;
end;
$$;

-- Stock of A and B, the three cost lines, open audit rows, work left or parked,
-- and whether both kinds of replay leave the books as they are.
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

-- Every scene runs alone and leaves nothing behind.
create function pg_temp.scene (p_sql text) returns text language plpgsql as $$
declare v_told text;
begin
  begin
    execute p_sql;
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

create function pg_temp.remap (p_pos text, p_qty text, p_item text default 'A') returns void language plpgsql as $$
declare v_tok text;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-10-01T00:00:00Z', null,
    jsonb_build_object('stock_item_id', coalesce(pg_temp.id(p_item), 'ce000000-0000-4000-8000-0000000000e7')::text, 'quantity_per_basis', p_qty, 'unit', 'kg'), v_tok, '8v');
end;
$$;

-- Worker calls until every configuration span is done, then the queue.
create function pg_temp.spans () returns void language plpgsql as $$
begin
  for i in 1..30 loop
    exit when not exists (select 1 from app.accounting_rederive_spans where completed_at is null);
    perform set_config('app.t_change_chosen', '', true);
    perform app.run_accounting_work (gen_random_uuid(), 10, null, null);
  end loop;
end;
$$;

-- O. Orders X (6 A) and Y (1 A), 7 A bought for 170, then in one worker call
-- X becomes 1 A and Y 11 A. X returns 5 at 10 first (15/250), Y adds 10 at
-- 16.666667 = 166.67 (5/83.33). Cost of goods 70 - 50 + 166.67.
create function pg_temp.two_orders (p_apart boolean) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-X', pg_temp.id('A'));
  perform pg_temp.map_item('dish-Y', pg_temp.id('A'));
  perform pg_temp.remap('dish-X', '6');
  perform pg_temp.at('2026-10-02 12:00+00');
  perform pg_temp.sell('ox', '2026-10-02 10:00+00', '{"X": 1}', 1);
  perform pg_temp.sell('oy', '2026-10-02 10:05+00', '{"Y": 1}', 1);
  perform pg_temp.at('2026-10-03 12:00+00');
  perform pg_temp.buy('2026-10-03 11:00+00', '{"A": [7, 170]}');
  perform pg_temp.at('2026-11-13 12:00+00');
  perform pg_temp.remap('dish-X', '1');
  if p_apart then
    perform pg_temp.spans(); perform pg_temp.drain();
    perform pg_temp.at('2026-11-13 12:01+00');
  end if;
  perform pg_temp.remap('dish-Y', '11');
  perform pg_temp.spans();
  perform pg_temp.drain();
end;
$$;

-- O. Three orders in one slice: X 4, Y 1, Z 1 (6 A, cogs 60), 6 bought for 140
-- (10/180). Then X 1, Y 9, Z 5: X returns 3 (13/210), Y adds 8 at 16.153846 =
-- 129.23, Z adds 4 at 16.154 = 64.62, leaving 1/16.15.
create function pg_temp.three_orders (p_apart boolean) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-X', pg_temp.id('A'));
  perform pg_temp.map_item('dish-Y', pg_temp.id('A'));
  perform pg_temp.map_item('dish-Z', pg_temp.id('A'));
  perform pg_temp.remap('dish-X', '4');
  perform pg_temp.at('2026-10-02 12:00+00');
  perform pg_temp.sell('ox', '2026-10-02 10:00+00', '{"X": 1}', 1);
  perform pg_temp.sell('oy', '2026-10-02 10:05+00', '{"Y": 1}', 1);
  perform pg_temp.sell('oz', '2026-10-02 10:10+00', '{"Z": 1}', 1);
  perform pg_temp.at('2026-10-03 12:00+00');
  perform pg_temp.buy('2026-10-03 11:00+00', '{"A": [6, 140]}');
  perform pg_temp.at('2026-11-13 12:00+00');
  perform pg_temp.remap('dish-X', '1');
  if p_apart then perform pg_temp.spans(); perform pg_temp.at('2026-11-13 12:01+00'); end if;
  perform pg_temp.remap('dish-Y', '9');
  if p_apart then perform pg_temp.spans(); perform pg_temp.at('2026-11-13 12:02+00'); end if;
  perform pg_temp.remap('dish-Z', '5');
  perform pg_temp.spans();
  perform pg_temp.drain();
end;
$$;

-- O. The return and the addition of one order, in two worker calls of one
-- instant: X 6 A (4/40), 7 bought for 170 (11/210), then X 1 A returns 5 at 10
-- (16/260) and X 13 A adds 12 at 16.25 = 195 (4/65). Before the return there
-- would be only 11 to take.
create function pg_temp.back_and_more (p_apart boolean) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-X', pg_temp.id('A'));
  perform pg_temp.remap('dish-X', '6');
  perform pg_temp.at('2026-10-02 12:00+00');
  perform pg_temp.sell('ox', '2026-10-02 10:00+00', '{"X": 1}', 1);
  perform pg_temp.at('2026-10-03 12:00+00');
  perform pg_temp.buy('2026-10-03 11:00+00', '{"A": [7, 170]}');
  perform pg_temp.at('2026-11-13 12:00+00');
  perform pg_temp.remap('dish-X', '1');
  perform pg_temp.spans();
  perform pg_temp.drain();
  if p_apart then perform pg_temp.at('2026-11-13 12:01+00'); end if;
  perform pg_temp.remap('dish-X', '13');
  perform pg_temp.spans();
  perform pg_temp.drain();
end;
$$;

-- F. Waste 9.9 then 10.1 (in order, or the earlier one entered late), 10.1
-- bought for 101.51, waste 10.1. The second event is short of 10 whether it is
-- one piece or two: the purchase pays 100.50 for it and 1.01 stays.
create function pg_temp.late_waste (p_late boolean) returns void language plpgsql as $$
begin
  perform pg_temp.at('2026-10-03 15:00+00');
  if p_late then
    perform pg_temp.waste('2026-10-03 12:00+00', 'A', 10.1);
    perform pg_temp.waste('2026-10-03 11:00+00', 'A', 9.9);
  else
    perform pg_temp.waste('2026-10-03 11:00+00', 'A', 9.9);
    perform pg_temp.waste('2026-10-03 12:00+00', 'A', 10.1);
  end if;
  perform pg_temp.buy('2026-10-03 13:00+00', '{"A": [10.1, 101.51]}');
  perform pg_temp.waste('2026-10-03 14:00+00', 'A', 10.1);
end;
$$;

-- F. The same, with the window border before the purchase.
create function pg_temp.late_waste_closed (p_late boolean) returns void language plpgsql as $$
begin
  perform pg_temp.at('2026-10-03 15:00+00');
  if p_late then
    perform pg_temp.waste('2026-10-03 12:00+00', 'A', 10.1);
    perform pg_temp.waste('2026-10-03 11:00+00', 'A', 9.9);
  else
    perform pg_temp.waste('2026-10-03 11:00+00', 'A', 9.9);
    perform pg_temp.waste('2026-10-03 12:00+00', 'A', 10.1);
  end if;
  perform pg_temp.at('2026-11-13 12:00+00');
  perform pg_temp.buy('2026-11-13 10:00+00', '{"A": [10.1, 101.51]}');
  perform pg_temp.waste('2026-11-13 11:00+00', 'A', 10.1);
end;
$$;

-- One event of several pieces of one item, posted by the engine writer. A
-- document lists an item once; its pieces come from reposts of split rows.
create function pg_temp.waste_pieces (p_at timestamptz, p_qtys numeric[]) returns void language plpgsql as $$
declare v_event bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  perform pg_advisory_xact_lock(7342750000000000001::bigint);
  v_event := nextval(pg_get_serial_sequence('app.stock_movements', 'id'));
  perform app.post_engine_outflows ((select jsonb_agg(jsonb_build_object('item_id', pg_temp.id('A'), 'movement_type', 'waste',
      'occurred_at', p_at, 'quantity', q.v, 'source_id', 'pieces-8v', 'event_position', v_event) order by q.n)
    from unnest(p_qtys) with ordinality q (v, n)));
end;
$$;

-- F. The stock is wasted, then one event is short of 10, in one piece or in
-- three (3, 3, 4), and something covers it.
create function pg_temp.cover (p_split boolean, p_how text) returns void language plpgsql as $$
begin
  perform pg_temp.at('2026-10-03 15:00+00');
  perform pg_temp.waste('2026-10-03 11:00+00', 'A', 10);
  perform pg_temp.waste_pieces('2026-10-03 12:00+00', case when p_split then array[3, 3, 4]::numeric[] else array[10]::numeric[] end);
  if p_how = 'one receipt' then
    perform pg_temp.buy('2026-10-03 13:00+00', '{"A": [11, 100.05]}');
  elsif p_how = 'two receipts' then
    perform pg_temp.buy('2026-10-03 13:00+00', '{"A": [4, 41]}');
    perform pg_temp.buy('2026-10-03 14:00+00', '{"A": [7, 70.01]}');
  elsif p_how = 'partial' then
    perform pg_temp.buy('2026-10-03 13:00+00', '{"A": [5, 51.25]}');
    perform pg_temp.buy('2026-10-03 14:00+00', '{"A": [6, 66]}');
  else
    perform pg_temp.count('2026-10-03 13:00+00', '{"A": 1}');
  end if;
end;
$$;

-- A. A purchase of 0.1 for 2.60 splits a waste of 20 (102.60 / 10.1), and after
-- the window border has passed a waste, a sale, a purchase and a count follow.
create function pg_temp.certified (p_more boolean, p_first boolean) returns void language plpgsql as $$
begin
  if p_first is null then
    perform pg_temp.at('2026-10-03 15:00+00'); perform pg_temp.waste('2026-10-03 13:00+00', 'B', 20);
    perform pg_temp.at('2026-10-04 12:00+00'); perform pg_temp.buy('2026-10-03 12:00+00', '{"B": [0.1, 2.60]}');
    perform pg_temp.at('2026-11-13 12:00+00'); perform pg_temp.waste('2026-11-13 11:00+00', 'B', 10);
  else
    perform pg_temp.at('2026-10-16 12:00+00');
    if not p_first then perform pg_temp.waste('2026-10-15 12:00+00', 'B', 10); end if;
    perform pg_temp.waste('2026-10-03 13:00+00', 'B', 20);
    perform pg_temp.buy('2026-10-03 12:00+00', '{"B": [0.1, 2.60]}');
    if p_first then perform pg_temp.waste('2026-10-15 12:00+00', 'B', 10); end if;
    perform pg_temp.at('2026-11-13 12:00+00'); perform pg_temp.waste('2026-10-14 12:00+00', 'B', 10);
  end if;
  if p_more then
    perform pg_temp.map_item('dish-B', pg_temp.id('B'));
    perform pg_temp.sell('ob', '2026-11-13 11:10+00', '{"B": 2}', 1);
    perform pg_temp.buy('2026-11-13 11:20+00', '{"B": [30, 330]}');
    perform pg_temp.count('2026-11-13 11:30+00', '{"B": 5}');
  end if;
end;
$$;

select
  is (
    pg_temp.scene (format('select pg_temp.%s', k.call)),
    k.expected,
    k.label
  )
from
  (
    values
      (
        1,
        '[O two orders] one worker call',
        'two_orders(false)',
        'A 5.00/83.33 B 10.00/100.00 cogs=186.67 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        '[O two orders] two instants',
        'two_orders(true)',
        'A 5.00/83.33 B 10.00/100.00 cogs=186.67 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        '[O three orders] one slice',
        'three_orders(false)',
        'A 1.00/16.15 B 10.00/100.00 cogs=223.85 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        '[O three orders] three instants',
        'three_orders(true)',
        'A 1.00/16.15 B 10.00/100.00 cogs=223.85 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        5,
        '[O back and more] one instant',
        'back_and_more(false)',
        'A 4.00/65.00 B 10.00/100.00 cogs=205.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        6,
        '[O back and more] two instants',
        'back_and_more(true)',
        'A 4.00/65.00 B 10.00/100.00 cogs=205.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        7,
        '[F late waste] in order',
        'late_waste(false)',
        'A -10.00/-101.00 B 10.00/100.00 cogs=0.00 waste=302.51 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        8,
        '[F late waste] late',
        'late_waste(true)',
        'A -10.00/-101.00 B 10.00/100.00 cogs=0.00 waste=302.51 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        9,
        '[F late waste, border] in order',
        'late_waste_closed(false)',
        'A -10.00/-101.00 B 10.00/100.00 cogs=0.00 waste=302.51 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        10,
        '[F late waste, border] late',
        'late_waste_closed(true)',
        'A -10.00/-101.00 B 10.00/100.00 cogs=0.00 waste=302.51 count=0.00 audit=0 work=0 walks=same'
      ),
      -- The receipt of 11 for 100.05 pays round(100.05 * 10 / 11) = 90.95.
      (
        11,
        '[F one receipt] one piece',
        $c$cover(false, 'one receipt')$c$,
        'A 1.00/9.10 B 10.00/100.00 cogs=0.00 waste=190.95 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        12,
        '[F one receipt] three pieces',
        $c$cover(true, 'one receipt')$c$,
        'A 1.00/9.10 B 10.00/100.00 cogs=0.00 waste=190.95 count=0.00 audit=0 work=0 walks=same'
      ),
      -- 41 for 4, then 60.01 of 70.01 for the other 6.
      (
        13,
        '[F two receipts] one piece',
        $c$cover(false, 'two receipts')$c$,
        'A 1.00/10.00 B 10.00/100.00 cogs=0.00 waste=201.01 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        14,
        '[F two receipts] three pieces',
        $c$cover(true, 'two receipts')$c$,
        'A 1.00/10.00 B 10.00/100.00 cogs=0.00 waste=201.01 count=0.00 audit=0 work=0 walks=same'
      ),
      -- 51.25 for 5, then 55 of 66 for the other 5.
      (
        15,
        '[F partial] one piece',
        $c$cover(false, 'partial')$c$,
        'A 1.00/11.00 B 10.00/100.00 cogs=0.00 waste=206.25 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        16,
        '[F partial] three pieces',
        $c$cover(true, 'partial')$c$,
        'A 1.00/11.00 B 10.00/100.00 cogs=0.00 waste=206.25 count=0.00 audit=0 work=0 walks=same'
      ),
      -- A count of 1 finds 11 at 10.
      (
        17,
        '[F count] one piece',
        $c$cover(false, 'count')$c$,
        'A 1.00/10.00 B 10.00/100.00 cogs=0.00 waste=200.00 count=-110.00 audit=0 work=0 walks=same'
      ),
      (
        18,
        '[F count] three pieces',
        $c$cover(true, 'count')$c$,
        'A 1.00/10.00 B 10.00/100.00 cogs=0.00 waste=200.00 count=-110.00 audit=0 work=0 walks=same'
      ),
      -- 101.58 + 101.59 and, at the kept average 10.158416, 101.58.
      (
        19,
        '[A certified] later waste',
        'certified(false, null)',
        'A 10.00/100.00 B -19.90/-202.15 cogs=0.00 waste=304.75 count=0.00 audit=0 work=0 walks=same'
      ),
      -- The sale opens 20.32; 30 for 330 pay 108.90, 110.00 and 22.00 for the
      -- three shortages (8.1/89.10 left); the count of 5 loses 3.1 at 11.
      (
        20,
        '[A certified] sale, purchase and count',
        'certified(true, null)',
        'A 10.00/100.00 B 5.00/55.00 cogs=22.00 waste=321.50 count=34.10 audit=0 work=0 walks=same'
      ),
      (
        21,
        '[A certified, checkpoint] saved before',
        'certified(false, true)',
        'A 10.00/100.00 B -29.90/-303.73 cogs=0.00 waste=406.33 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        22,
        '[A certified, checkpoint] saved after',
        'certified(false, false)',
        'A 10.00/100.00 B -29.90/-303.73 cogs=0.00 waste=406.33 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (
    n,
    label,
    call,
    expected
  )
order by
  k.n;

-- O. A count stands after every ordinary event of its instant (8t rule 11),
-- whenever that event is written. A sale of 2 and a count of 9, both at 10:00:
-- the count expects 8 and finds 1 more. The order made 3 afterwards: 7 expected,
-- 2 more. The order reopened afterwards: 10 expected, 1 short. The sale written
-- after the count stands before it too. A sale of the next minute does not.
create function pg_temp.at_the_count (p_how text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-03 12:00+00');
  if p_how <> 'sale after' then
    perform pg_temp.sell('w1', '2026-10-03 10:00+00', '{"A": 2}', 1);
  end if;
  perform pg_temp.count('2026-10-03 10:00+00', '{"A": 9}');
  if p_how = 'sale after' then
    perform pg_temp.sell('w1', '2026-10-03 10:00+00', '{"A": 2}', 1);
  elsif p_how = 'more' then
    perform pg_temp.sell('w1', '2026-10-03 10:00+00', '{"A": 3}', 2);
  elsif p_how in ('reopened', 'reopened, then sold') then
    perform pg_temp.sell('w1', '2026-10-03 10:00+00', '{"A": 2}', 2, 'active');
  end if;
  if p_how = 'reopened, then sold' then
    perform pg_temp.sell('w2', '2026-10-03 10:01+00', '{"A": 2}', 1);
  end if;
end;
$$;

-- F. One event short of 44 kg at 11.09625 (A: 10 kg at 10 and 6 for 77.54, all
-- wasted), in one piece or in four. A purchase of 37 releases 410.57 of the
-- 488.24, then 1 kg 11.10 and 1 kg 11.10: 55.47 stays on 5 kg, however the
-- event is stored. 5 kg more release all of it.
create function pg_temp.borders (p_split boolean, p_step int) returns void language plpgsql as $$
begin
  perform pg_temp.at('2026-10-03 18:00+00');
  perform pg_temp.buy('2026-10-03 10:00+00', '{"A": [6, 77.54]}');
  perform pg_temp.waste('2026-10-03 11:00+00', 'A', 16);
  perform pg_temp.waste_pieces('2026-10-03 12:00+00', case when p_split then array[6, 18, 15, 5]::numeric[] else array[44]::numeric[] end);
  perform pg_temp.buy('2026-10-03 13:00+00', '{"A": [37, 370]}');
  if p_step > 1 then perform pg_temp.buy('2026-10-03 14:00+00', '{"A": [1, 10]}'); end if;
  if p_step > 2 then perform pg_temp.buy('2026-10-03 15:00+00', '{"A": [1, 10]}'); end if;
  if p_step > 3 then perform pg_temp.buy('2026-10-03 16:00+00', '{"A": [5, 50]}'); end if;
  -- Past the window: the walks use the stored pairs.
  if p_step = 5 then perform pg_temp.at('2026-11-13 12:00+00'); end if;
end;
$$;

select
  is (
    pg_temp.scene (format('select pg_temp.%s', k.call)),
    k.expected,
    k.label
  )
from
  (
    values
      (
        1,
        '[O at the count] sale before',
        $c$at_the_count('plain')$c$,
        'A 9.00/90.00 B 10.00/100.00 cogs=20.00 waste=0.00 count=-10.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        '[O at the count] sale written after',
        $c$at_the_count('sale after')$c$,
        'A 9.00/90.00 B 10.00/100.00 cogs=20.00 waste=0.00 count=-10.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        '[O at the count] sale made bigger',
        $c$at_the_count('more')$c$,
        'A 9.00/90.00 B 10.00/100.00 cogs=30.00 waste=0.00 count=-20.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        '[O at the count] sale returned',
        $c$at_the_count('reopened')$c$,
        'A 9.00/90.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=10.00 audit=0 work=0 walks=same'
      ),
      (
        5,
        '[O at the count] returned, then a later sale',
        $c$at_the_count('reopened, then sold')$c$,
        'A 7.00/70.00 B 10.00/100.00 cogs=20.00 waste=0.00 count=10.00 audit=0 work=0 walks=same'
      ),
      (
        6,
        '[F borders] one piece, one cover',
        'borders(false, 1)',
        'A -7.00/-77.67 B 10.00/100.00 cogs=0.00 waste=625.21 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        7,
        '[F borders] four pieces, one cover',
        'borders(true, 1)',
        'A -7.00/-77.67 B 10.00/100.00 cogs=0.00 waste=625.21 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        8,
        '[F borders] one piece, two covers',
        'borders(false, 2)',
        'A -6.00/-66.57 B 10.00/100.00 cogs=0.00 waste=624.11 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        9,
        '[F borders] four pieces, two covers',
        'borders(true, 2)',
        'A -6.00/-66.57 B 10.00/100.00 cogs=0.00 waste=624.11 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        10,
        '[F borders] one piece, three covers',
        'borders(false, 3)',
        'A -5.00/-55.47 B 10.00/100.00 cogs=0.00 waste=623.01 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        11,
        '[F borders] four pieces, three covers',
        'borders(true, 3)',
        'A -5.00/-55.47 B 10.00/100.00 cogs=0.00 waste=623.01 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        12,
        '[F borders] one piece, all covered',
        'borders(false, 4)',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=617.54 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        13,
        '[F borders] four pieces, all covered',
        'borders(true, 4)',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=617.54 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        14,
        '[F borders] four pieces, window passed',
        'borders(true, 5)',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=617.54 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (
    n,
    label,
    call,
    expected
  )
order by
  k.n;

create function pg_temp.r8v (p_seed int, p_k text, p_n int) returns int language sql immutable as $$
  select (('x' || substr(md5('8v:' || p_seed || ':' || p_k), 1, 7))::bit(28)::int) % p_n;
$$;

-- F. A random shortage of one event, in pieces or in one, then random covers:
-- purchases, some of them entered late, and counts. Some stories pass the window.
create function pg_temp.pieces_story (p_seed int, p_split boolean) returns void language plpgsql as $$
declare
  v_n int := 2 + pg_temp.r8v(p_seed, 'n', 4);
  v_q numeric[] := '{}';
  v_all numeric := 0;
  v_at timestamptz;
  v_qty numeric;
  v_late boolean;
begin
  for i in 1..v_n loop
    v_q := v_q || (1 + pg_temp.r8v(p_seed, 'q' || i, 20))::numeric;
    v_all := v_all + v_q[i];
  end loop;
  perform pg_temp.at('2026-10-03 20:00+00');
  v_qty := 1 + pg_temp.r8v(p_seed, 'b', 9);
  perform pg_temp.buy('2026-10-03 08:00+00', jsonb_build_object('A', jsonb_build_array(v_qty, (1 + pg_temp.r8v(p_seed, 'c', 9000)) / 100.0)));
  perform pg_temp.waste('2026-10-03 09:00+00', 'A', 10 + v_qty);
  perform pg_temp.waste_pieces('2026-10-03 10:00+00', case when p_split then v_q else array[v_all] end);
  for i in 1..(2 + pg_temp.r8v(p_seed, 'm', 5)) loop
    v_at := '2026-10-03 11:00+00'::timestamptz + make_interval(mins => 30 * i);
    v_late := pg_temp.r8v(p_seed, 'late' || i, 4) = 0;
    if v_late then v_at := v_at - interval '45 minutes'; end if;
    v_qty := 1 + pg_temp.r8v(p_seed, 'k' || i, 14) + (array[0, 0, 0.1, 0.35])[1 + pg_temp.r8v(p_seed, 'f' || i, 4)];
    if pg_temp.r8v(p_seed, 'how' || i, 7) = 0 then
      perform pg_temp.count(v_at, jsonb_build_object('A', (pg_temp.r8v(p_seed, 'found' || i, 4))::text));
    else
      perform pg_temp.buy(v_at, jsonb_build_object('A', jsonb_build_array(v_qty, round(v_qty * (3 + pg_temp.r8v(p_seed, 'p' || i, 30)) + 0.01 * pg_temp.r8v(p_seed, 'd' || i, 100), 2))));
    end if;
  end loop;
  if pg_temp.r8v(p_seed, 'border', 3) = 0 then perform pg_temp.at('2026-11-13 12:00+00'); end if;
end;
$$;

-- 'ok' when the pieces leave the books of one piece and nothing is wrong.
create function pg_temp.split_or_not (p_seed int) returns text language plpgsql as $$
declare
  v_one text := pg_temp.scene(format('select pg_temp.pieces_story(%s, false)', p_seed));
  v_many text := pg_temp.scene(format('select pg_temp.pieces_story(%s, true)', p_seed));
begin
  if v_one = v_many and v_one ~ 'audit=0 work=0 walks=same$' then
    return 'ok';
  end if;
  return format('one: %s / pieces: %s', v_one, v_many);
end;
$$;

select
  is (
    pg_temp.split_or_not (k.seed),
    'ok',
    format('[F pieces] %s', k.seed)
  )
from
  generate_series(1, 50) k (seed);

-- The later findings ---------------------------------------------------------
-- LATER 1. A canceled order of 2 (waste 20) receives a newer canceled snapshot
-- dated 15:00. The owner decides at 12:00 that it was not made.
savepoint later_one;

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

select
  pg_temp.sell ('w1', '2026-10-03 15:00+00', '{}', 3, 'canceled');

create temp table t_reply (r jsonb) on
commit
drop;

select
  lives_ok (
    $$insert into t_reply select app.set_order_disposition(gen_random_uuid(), 'w1', 'not_made',
      (select token from app.order_decision_queue where order_id = 'w1'), 'x', null)$$,
    '[LATER 1] the decision about an order that is not due is saved'
  );

select
  is (
    (
      select
        (r ->> 'status') || ' ' || (r ->> 'outcome') || ' ' || (r ->> 'reason') || ' ' || (
          (r ->> 'due_at')::timestamptz = '2026-10-03 15:00+00'
        )::text
      from
        t_reply
    ),
    'ok none not_due true',
    '[LATER 1] the reply says that it waits, and until when'
  );

select
  is (
    format(
      '%s %s',
      pg_temp.line ('waste'),
      (
        select
          count(*)
        from
          app.accounting_work_queue
        where
          order_id = 'w1'
          and eligible
      )
    ),
    '20.00 1',
    '[LATER 1] nothing is posted yet and the order stays queued'
  );

select
  pg_temp.at ('2026-10-03 15:30+00');

select
  pg_temp.drain ();

select
  is (
    pg_temp.told (),
    'A 10.00/100.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same',
    '[LATER 1] the decision is posted when the order is due'
  );

rollback to savepoint later_one;

-- LATER 2. An order of an item without a cost basis, and its mapping corrected
-- after the window border has passed, and the other way round.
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
    'ce000000-0000-4000-8000-0000000000e7',
    '8v C',
    'seafood',
    'kg',
    'daily',
    0
  );

create function pg_temp.shift_causes () returns text language sql as $$
  select format('blocked=%s pending=%s', s -> 'causes' ? 'blocked_applications', s -> 'causes' ? 'pending_applications')
  from app.list_shift_accounting_status (null, null, 100) s
  where s ->> 'shift_id' = 'sh-8u';
$$;

create function pg_temp.work (p_order text) returns text language sql as $$
  select format('%s %s %s', last_outcome, coalesce(last_reason, '-'), cardinality(blocked_item_ids))
  from app.accounting_work_state where order_id = p_order;
$$;

savepoint later_two;

select
  pg_temp.map_item ('dish-A', pg_temp.id ('A'));

select
  pg_temp.map_item ('dish-Z', 'ce000000-0000-4000-8000-0000000000e7');

select
  pg_temp.at ('2026-10-02 12:00+00');

select
  pg_temp.sell ('oz', '2026-10-02 10:00+00', '{"Z": 1}', 1);

select
  is (
    pg_temp.work ('oz'),
    'blocked missing_cost_basis 1',
    '[LATER 2] the order is blocked without a cost basis'
  );

select
  is (
    pg_temp.shift_causes (),
    'blocked=t pending=f',
    '[LATER 2] the shift list says blocked'
  );

select
  pg_temp.at ('2026-11-13 12:00+00');

select
  pg_temp.remap ('dish-Z', '1');

select
  pg_temp.spans ();

select
  is (
    pg_temp.work ('oz') ~ '^(applied|unchanged) - 0$'
    and pg_temp.line ('cogs') = 10,
    true,
    '[LATER 2] the span that posts the order records it as posted'
  );

select
  is (
    pg_temp.shift_causes (),
    'blocked=f pending=f',
    '[LATER 2] the shift list drops the block the span solved'
  );

rollback to savepoint later_two;

select
  pg_temp.map_item ('dish-Z', pg_temp.id ('A'));

select
  pg_temp.at ('2026-10-02 12:00+00');

select
  pg_temp.sell ('oz', '2026-10-02 10:00+00', '{"Z": 1}', 1);

select
  pg_temp.at ('2026-11-13 12:00+00');

select
  pg_temp.map_item ('dish-W', 'ce000000-0000-4000-8000-0000000000e7');

select
  pg_temp.remap ('dish-Z', '1', 'C');

select
  pg_temp.spans ();

select
  is (
    pg_temp.work ('oz'),
    'blocked missing_cost_basis 1',
    '[LATER 2] a blocked outcome in a span is recorded'
  );

select
  is (
    pg_temp.shift_causes (),
    'blocked=t pending=t',
    '[LATER 2] the shift list shows the block the span made; the order stays queued'
  );

rollback to savepoint later_two;

-- LATER 3. The ledger clock never runs back.
savepoint later_three;

select
  pg_temp.at ('2026-10-03 12:05+00');

select
  pg_temp.buy ('2026-10-03 12:03+00', '{"A": [1, 50]}');

select
  pg_temp.at ('2026-10-03 11:56+00');

select
  pg_temp.waste ('2026-10-03 11:55+00', 'A', 1);

select
  is (
    (
      select
        t_change
      from
        app.accounting_runs
      order by
        id desc
      limit
        1
    ),
    '2026-10-03 12:05:00.000001+00'::timestamptz,
    '[LATER 3] a clock 9 minutes behind posts just after the last instant'
  );

select
  pg_temp.at ('2026-10-03 11:50+00');

select
  throws_like (
    $$select pg_temp.buy('2026-10-03 11:00+00', '{"A": [1, 10]}')$$,
    'server clock is behind the last posting%',
    '[LATER 3] a clock 15 minutes behind is refused'
  );

select
  throws_like (
    $$select app.run_accounting_work(gen_random_uuid(), 1, null, null)$$,
    'server clock is behind the last posting%',
    '[LATER 3] and so is the worker'
  );

rollback to savepoint later_three;

select
  pass ('all scenes ran');

select
  *
from
  finish ();

rollback;
