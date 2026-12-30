-- PR 63 round 8u.
-- Rule T: no event of the ledger is later than the moment it is written.
-- Rule V: the pieces of one item in one event share the price of the balance
-- before the first of them.
-- The expected numbers are worked out by hand from openings, purchases, sales
-- and waste. A is 10 kg at 10, B 10 kg at 10, M (mixed fish) 10 kg at 50.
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
    'round8u@theshark.test',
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
    '8u M',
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
  '8u ' || k.name,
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
      'lines', (select jsonb_agg(jsonb_build_object('line_id', 'l-' || e.key, 'item_id', 'dish-' || e.key, 'item_name', 'dish-' || e.key, 'size_name', null,
        'quantity', e.value, 'unit_price', 0, 'line_total', 0, 'options', '[]'::jsonb) order by e.key) from jsonb_each(p_lines) e))),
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

-- ---------------------------------------------------------------------------
-- 1. A void can no longer precede the addition it reverses. A receipt written
-- at 12:00 and dated 12:05 stands at 12:00.
-- Open 10/100. Waste 12: 10 at 10 and 2 short at 10, stock -2/-20, waste 120.
-- 12:00, 1 bought for 50: it covers 1 short unit at 50 (waste 160), -1/-10.
-- 12:01, the waste becomes 14. 12:02, 3 bought for 30 dated 11:00. 12:03, void.
-- With everything taken back stock is 10 + 3 + 1 = 14 for 100 + 30 + 50 = 180
-- and waste is 0. The control voids after 12:05.
-- ---------------------------------------------------------------------------
create function pg_temp.void_after_addition (p_void timestamptz) returns void language plpgsql as $$
declare v text;
begin
  perform pg_temp.at('2026-10-02 12:00+00'); v := pg_temp.waste('2026-10-02 12:00+00', 'A', 12);
  perform pg_temp.at('2026-11-13 12:00+00'); perform pg_temp.buy('2026-11-13 12:05+00', '{"A": [1, 50]}');
  perform pg_temp.at('2026-11-13 12:01+00'); v := pg_temp.correct(v, '2026-10-02 12:00+00', '{"A": 14}');
  perform pg_temp.at('2026-11-13 12:02+00'); perform pg_temp.buy('2026-11-13 11:00+00', '{"A": [3, 30]}');
  perform pg_temp.at(p_void); perform pg_temp.take_back(v);
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.void_after_addition(%L)', k.at)
    ),
    'A 14.00/180.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same',
    format('[void after addition] void at %s', k.at)
  )
from
  (
    values
      ('2026-11-13 12:03+00'),
      ('2026-11-13 12:06+00')
  ) k (at);

-- ---------------------------------------------------------------------------
-- 2. A decision can no longer precede an earlier return.
-- Open 10/100. 12 Nov waste 12 (-2/-20). 2 bought for 20, written 12:00 dated
-- 12:05: stands 12:00, 0/0. The waste moves to 2 October with 1 (11/110 come
-- back). 2 more for 20 dated 11:00 (13/130). Void (14/140). A waste of 2
-- dated 11 November then takes 20: stock 12/120, waste 20.
-- ---------------------------------------------------------------------------
create function pg_temp.void_after_return (p_void timestamptz) returns void language plpgsql as $$
declare v text;
begin
  perform pg_temp.at('2026-11-12 12:00+00'); v := pg_temp.waste('2026-11-12 11:00+00', 'A', 12);
  perform pg_temp.at('2026-11-13 12:00+00'); perform pg_temp.buy('2026-11-13 12:05+00', '{"A": [2, 20]}');
  perform pg_temp.at('2026-11-13 12:01+00'); v := pg_temp.correct(v, '2026-10-02 12:00+00', '{"A": 1}');
  perform pg_temp.at('2026-11-13 12:02+00'); perform pg_temp.buy('2026-11-13 11:00+00', '{"A": [2, 20]}');
  perform pg_temp.at(p_void); perform pg_temp.take_back(v);
  perform pg_temp.at('2026-11-13 12:07+00'); perform pg_temp.waste('2026-11-11 11:00+00', 'A', 2);
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.void_after_return(%L)', k.at)
    ),
    'A 12.00/120.00 B 10.00/100.00 cogs=0.00 waste=20.00 count=0.00 audit=0 work=0 walks=same',
    format('[void after return] void at %s', k.at)
  )
from
  (
    values
      ('2026-11-13 12:03+00'),
      ('2026-11-13 12:06+00')
  ) k (at);

-- ---------------------------------------------------------------------------
-- 2, classes only. Open 10/100, sell 12. 2 bought for 100 (stands 12:00).
-- Cancel after preparation, 2 more for 20 dated 11:00, complete again, then 2
-- for 100 dated 10:00. Stock 10 - 12 + 2 + 2 + 2 = 4. The 12 sold are 10 at 10
-- and, after all receipts, 2 at 50 from the 10:00 one: cogs 200, stock value
-- 100 + 100 + 20 + 100 - 200 = 120, nothing left in waste. The control never
-- cancels.
-- ---------------------------------------------------------------------------
create function pg_temp.class_and_back (p_cancel boolean) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-02 12:00+00'); perform pg_temp.sell('o1', '2026-10-02 12:00+00', '{"A": 12}', 1);
  perform pg_temp.at('2026-11-13 12:00+00'); perform pg_temp.buy('2026-11-13 12:05+00', '{"A": [2, 100]}'); perform pg_temp.drain();
  if p_cancel then
    perform pg_temp.at('2026-11-13 12:01+00'); perform pg_temp.sell('o1', '2026-10-02 12:00+00', '{"A": 12}', 2, 'canceled');
  end if;
  perform pg_temp.at('2026-11-13 12:02+00'); perform pg_temp.buy('2026-11-13 11:00+00', '{"A": [2, 20]}'); perform pg_temp.drain();
  if p_cancel then
    perform pg_temp.at('2026-11-13 12:03+00'); perform pg_temp.sell('o1', '2026-10-02 12:00+00', '{"A": 12}', 3);
  end if;
  perform pg_temp.at('2026-11-13 12:04+00'); perform pg_temp.buy('2026-11-13 10:00+00', '{"A": [2, 100]}'); perform pg_temp.drain();
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.class_and_back(%L)', k.cancel)
    ),
    'A 4.00/120.00 B 10.00/100.00 cogs=200.00 waste=0.00 count=0.00 audit=0 work=0 walks=same',
    format('[class and back] canceled %s', k.cancel)
  )
from
  (
    values
      (true),
      (false)
  ) k (cancel);

-- ---------------------------------------------------------------------------
-- 3. A finished entry cannot push a new one. Open 10/100, sell 12. 2 bought
-- for 20 (stands 12:00, 0/0). Reopen at 12:01: 12/120 come back. 12:02, sell
-- 1: the same order again or another one (the control). A count of 0 dated
-- 12:04 is after all of it: 11 short, expense 110. A count of 0 dated 12:01:30
-- is between the return and the new sale: 12 short, expense 120, and the sale
-- then leaves -1/-10.
-- ---------------------------------------------------------------------------
create function pg_temp.new_entry (p_order text, p_count timestamptz) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-02 12:00+00'); perform pg_temp.sell('o1', '2026-10-02 12:00+00', '{"A": 12}', 1);
  perform pg_temp.at('2026-11-13 12:00+00'); perform pg_temp.buy('2026-11-13 12:05+00', '{"A": [2, 20]}'); perform pg_temp.drain();
  perform pg_temp.at('2026-11-13 12:01+00'); perform pg_temp.sell('o1', '2026-10-02 12:00+00', '{"A": 12}', 2, 'active');
  perform pg_temp.at('2026-11-13 12:02+00'); perform pg_temp.sell(p_order, '2026-10-02 12:00+00', '{"A": 1}', case when p_order = 'o1' then 3 else 1 end);
  perform pg_temp.at('2026-11-13 12:06+00'); perform pg_temp.count(p_count, '{"A": 0}');
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.new_entry(%L, %L)', k.o, k.at)
    ),
    k.expected,
    format('[new entry] order %s, count %s', k.o, k.at)
  )
from
  (
    values
      (
        1,
        'o1',
        '2026-11-13 12:04+00',
        'A 0.00/0.00 B 10.00/100.00 cogs=10.00 waste=0.00 count=110.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'o2',
        '2026-11-13 12:04+00',
        'A 0.00/0.00 B 10.00/100.00 cogs=10.00 waste=0.00 count=110.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'o1',
        '2026-11-13 12:01:30+00',
        'A -1.00/-10.00 B 10.00/100.00 cogs=10.00 waste=0.00 count=120.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        'o2',
        '2026-11-13 12:01:30+00',
        'A -1.00/-10.00 B 10.00/100.00 cogs=10.00 waste=0.00 count=120.00 audit=0 work=0 walks=same'
      )
  ) k (n, o, at, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- 4. One outflow, one price. Open 10/100 and 0.1 bought for 2.60: 10.1/102.60,
-- average 10.158416. 20 go out: 10.1 take 102.60 and 9.9 short cost
-- round(9.9 x 10.158416) = 100.57: 203.17, whether the purchase is written
-- before or after the outflow. A count of 10 then supplies 19.9 for 202.15
-- (stock 10/101.58). "then": 1 more wasted at 13:30 costs the average from
-- before the event, 10.16.
-- ---------------------------------------------------------------------------
create function pg_temp.one_price (
  p_how text,
  p_late boolean,
  p_then boolean default false
) returns void language plpgsql as $$
begin
  if p_how = 'sale' then
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  end if;
  perform pg_temp.at('2026-10-03 15:00+00');
  if not p_late then
    perform pg_temp.buy('2026-10-03 12:00+00', '{"A": [0.1, 2.60]}');
  end if;
  if p_how = 'sale' then
    perform pg_temp.sell('o1', '2026-10-03 13:00+00', '{"A": 20}', 1);
  elsif p_how = 'pieces' then
    -- Three lines of one event, written through the engine: 6 + 6 + 8.
    perform app.assert_ledger_write_allowed();
    perform app.post_engine_outflows((
      select jsonb_agg(jsonb_build_object('item_id', pg_temp.id('A'), 'movement_type', 'waste', 'occurred_at', '2026-10-03T13:00:00Z',
        'quantity', q.qty, 'event_position', 900000) order by q.n)
      from (values (1, '6'), (2, '6'), (3, '8')) q (n, qty)));
  else
    perform pg_temp.waste('2026-10-03 13:00+00', 'A', 20);
  end if;
  if p_then then
    perform pg_temp.waste('2026-10-03 13:30+00', 'A', 1);
  end if;
  perform pg_temp.at('2026-10-04 12:00+00');
  if p_late then
    perform pg_temp.buy('2026-10-03 12:00+00', '{"A": [0.1, 2.60]}');
    perform pg_temp.drain();
  end if;
  if not p_then then
    perform pg_temp.count('2026-10-03 14:00+00', '{"A": 10}');
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format(
        'select pg_temp.one_price(%L, %L, %L)',
        k.how,
        l.late,
        k.more
      )
    ),
    k.expected,
    format(
      '[one price] %s, late %s, then %s',
      k.how,
      l.late,
      k.more
    )
  )
from
  (
    values
      (
        1,
        'waste',
        false,
        'A 10.00/101.58 B 10.00/100.00 cogs=0.00 waste=203.17 count=-202.15 audit=0 work=0 walks=same'
      ),
      (
        2,
        'sale',
        false,
        'A 10.00/101.58 B 10.00/100.00 cogs=203.17 waste=0.00 count=-202.15 audit=0 work=0 walks=same'
      ),
      (
        3,
        'pieces',
        false,
        'A 10.00/101.58 B 10.00/100.00 cogs=0.00 waste=203.17 count=-202.15 audit=0 work=0 walks=same'
      ),
      (
        4,
        'waste',
        true,
        'A -10.90/-110.73 B 10.00/100.00 cogs=0.00 waste=213.33 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, how, more, expected),
  (
    values
      (false),
      (true)
  ) l (late)
order by
  k.n,
  l.late;

-- Other fractions on both sides of the stock limit: 10 + 0.7 bought for 9.31 is
-- 10.7/109.31, average 10.215888. 13.45 go out: 109.31 and
-- round(2.75 x 10.215888) = 28.09, together 137.40.
create function pg_temp.other_fractions (p_late boolean) returns void language plpgsql as $$
begin
  perform pg_temp.at('2026-10-03 15:00+00');
  if not p_late then
    perform pg_temp.buy('2026-10-03 12:00+00', '{"A": [0.7, 9.31]}');
  end if;
  perform pg_temp.waste('2026-10-03 13:00+00', 'A', 13.45);
  if p_late then
    perform pg_temp.buy('2026-10-03 12:00+00', '{"A": [0.7, 9.31]}');
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.other_fractions(%L)', k.late)
    ),
    'A -2.75/-28.09 B 10.00/100.00 cogs=0.00 waste=137.40 count=0.00 audit=0 work=0 walks=same',
    format('[other fractions] late %s', k.late)
  )
from
  (
    values
      (false),
      (true)
  ) k (late);

-- A sort's outflow. M 10/500 and 0.1 for 2.60 is 10.1/502.60. 10 are sorted
-- into 9 of A with 1 lost: round(502.60 x 10 / 10.1) = 497.62 leave M (0.1/4.98),
-- round(497.62 / 10) = 49.76 are lost, A gets 447.86: 19/547.86.
create function pg_temp.sorted (p_late boolean) returns void language plpgsql as $$
declare
  v_buy jsonb := jsonb_build_object('request_id', gen_random_uuid(), 'purchased_at', '2026-10-03 12:00+00',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'ce000000-0000-4000-8000-0000000000e6', 'quantity', '0.1', 'unit', 'kg', 'amount_paid', '2.60',
      'expected_base_unit', 'kg', 'expected_factor', '1')));
begin
  perform pg_temp.at('2026-10-03 15:00+00');
  if not p_late then
    perform app.record_purchase(v_buy);
  end if;
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_sort(jsonb_build_object('request_id', gen_random_uuid(), 'mixed_item_id', 'ce000000-0000-4000-8000-0000000000e6',
    'occurred_at', '2026-10-03 13:00+00', 'qty_taken', '10',
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '9'))));
  if p_late then
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_purchase(v_buy);
  end if;
end;
$$;

-- As pg_temp.scene, with the mixed fish beside what is told of A and B.
create function pg_temp.sorted_told (p_late boolean) returns text language plpgsql as $$
declare v_told text;
begin
  begin
    perform pg_temp.sorted(p_late);
    select pg_temp.told() || ' M ' || b.on_hand_qty::numeric(12, 2) || '/' || b.on_hand_value into v_told
    from app.item_balances b where b.item_id = 'ce000000-0000-4000-8000-0000000000e6';
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return v_told;
  end;
end;
$$;

select
  is (
    pg_temp.sorted_told (true),
    pg_temp.sorted_told (false),
    '[sort] the purchase written after the sort gives the books of the one written before'
  );

select
  is (
    pg_temp.sorted_told (true),
    'A 19.00/547.86 B 10.00/100.00 cogs=0.00 waste=49.76 count=0.00 audit=0 work=0 walks=same M 0.10/4.98',
    '[sort] by hand'
  );

-- While an order of 2 kg dated 15:00 waits at 12:00: a count of 9 (1 short, 10)
-- goes through and the sale follows; a cancelled order is prepared waste when its
-- time has come; an order already posted at 11:00 is moved to 15:00 and then
-- cancelled (3 kg wasted) or reopened (nothing left); an order dated a year ahead
-- keeps nobody waiting: the next order (1 kg) and a count of 9 are booked.
create function pg_temp.while_waiting (p_how text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-03 12:00+00');
  if p_how in ('count', 'cancel') then
    perform pg_temp.sell('w1', '2026-10-03 15:00+00', '{"A": 2}', 1);
  elsif p_how = 'far' then
    perform pg_temp.sell('w1', '2027-10-03 12:00+00', '{"A": 2}', 1);
    perform pg_temp.sell('w2', '2026-10-03 11:00+00', '{"A": 1}', 1);
  else
    perform pg_temp.sell('w1', '2026-10-03 11:00+00', '{"A": 2}', 1);
    perform pg_temp.sell('w1', '2026-10-03 15:00+00', '{"A": 3}', 2);
  end if;
  if p_how in ('count', 'far') then
    perform pg_temp.count('2026-10-03 12:00+00', '{"A": 9}');
  elsif p_how = 'cancel' then
    perform pg_temp.sell('w1', '2026-10-03 15:00+00', '{"A": 2}', 2, 'canceled');
  elsif p_how = 'moved, canceled' then
    perform pg_temp.sell('w1', '2026-10-03 15:00+00', '{"A": 3}', 3, 'canceled');
  else
    perform pg_temp.sell('w1', '2026-10-03 11:00+00', '{"A": 2}', 3, 'active');
  end if;
  perform pg_temp.at('2026-10-03 16:00+00');
  perform pg_temp.drain();
end;
$$;

select
  is (
    pg_temp.scene (format('select pg_temp.while_waiting(%L)', k.how)),
    k.expected,
    '[T4 waiting] ' || k.how
  )
from
  (
    values
      (
        'count',
        'A 7.00/70.00 B 10.00/100.00 cogs=20.00 waste=0.00 count=10.00 audit=0 work=0 walks=same'
      ),
      (
        'cancel',
        'A 8.00/80.00 B 10.00/100.00 cogs=0.00 waste=20.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        'moved, canceled',
        'A 7.00/70.00 B 10.00/100.00 cogs=0.00 waste=30.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        'moved, reopened',
        'A 10.00/100.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        'far',
        'A 9.00/90.00 B 10.00/100.00 cogs=10.00 waste=0.00 count=0.00 audit=0 work=1 walks=same'
      )
  ) k (how, expected);

-- ---------------------------------------------------------------------------
-- T1. Every writer refuses more than 10 minutes ahead and writes nothing.
-- The clock is 3 October 12:00; 12:10:00.000001 is refused.
-- ---------------------------------------------------------------------------
create function pg_temp.written () returns text language sql as $$
  select concat_ws(' ',
    (select count(*) from app.stock_movements), (select count(*) from app.purchases), (select count(*) from app.waste_documents),
    (select count(*) from app.sort_batches), (select count(*) from app.stock_counts), (select count(*) from app.stock_count_requests),
    (select count(*) from app.opening_stocks), (select count(*) from app.accounting_runs), (select count(*) from app.waste_requests));
$$;

select
  pg_temp.at ('2026-10-03 12:00:00+00');

create temp table t_u (name text primary key, told text) on
commit
drop;

select
  pg_temp.waste ('2026-10-03 11:00+00', 'B', 1);

insert into
  t_u
values
  ('before', pg_temp.written ()),
  (
    'doc',
    (
      select
        max(id)::text
      from
        app.waste_documents
    )
  );

create function pg_temp.purchase_of (p_request uuid, p_at timestamptz) returns jsonb language sql as $$
  select jsonb_build_object('request_id', p_request, 'purchased_at', p_at, 'lines', jsonb_build_array(jsonb_build_object(
    'item_id', pg_temp.id('A'), 'quantity', '1', 'unit', 'kg', 'amount_paid', '10', 'expected_base_unit', 'kg', 'expected_factor', '1')));
$$;

create function pg_temp.waste_of (p_at timestamptz, p_pred text default null) returns jsonb language sql as $$
  select jsonb_strip_nulls(jsonb_build_object('predecessor_id', p_pred, 'occurred_at', to_char(p_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'reason_code', 'spoilage', 'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1', 'unit', 'kg'))));
$$;

create function pg_temp.sort_of (p_request uuid, p_at timestamptz) returns jsonb language sql as $$
  select jsonb_build_object('request_id', p_request, 'mixed_item_id', 'ce000000-0000-4000-8000-0000000000e6', 'occurred_at', p_at, 'qty_taken', '1',
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1')));
$$;

create function pg_temp.count_of (p_request uuid, p_at timestamptz) returns jsonb language sql as $$
  select jsonb_build_object('request_id', p_request, 'frequency', 'daily', 'counted_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('B'), 'counted_qty', '9', 'expected_base_unit', 'kg')));
$$;

select
  throws_ok (
    k.sql,
    '22023',
    'document time is in the future',
    '[T1] ' || k.name
  )
from
  (
    values
      (
        'purchase',
        $q$select app.record_purchase(pg_temp.purchase_of(gen_random_uuid(), '2026-10-03 12:10:00.000001+00'))$q$
      ),
      (
        'new waste',
        $q$select app.record_waste(gen_random_uuid(), pg_temp.waste_of('2026-10-04 12:00+00'))$q$
      ),
      (
        'corrected waste',
        $q$select app.record_waste(gen_random_uuid(), pg_temp.waste_of('2026-10-04 12:00+00', (select told from t_u where name = 'doc')))$q$
      ),
      (
        'sort',
        $q$select app.record_sort(pg_temp.sort_of(gen_random_uuid(), '2026-10-03 12:11+00'))$q$
      ),
      (
        'sort, engine',
        $q$select app.post_sort('ce000000-0000-4000-8000-0000000000e6', '2026-10-03 12:11+00', 1, jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1')))$q$
      ),
      (
        'count',
        $q$select app.record_count(pg_temp.count_of(gen_random_uuid(), '2026-10-03 12:11+00'))$q$
      ),
      (
        'opening',
        $q$select app.record_opening_stock('2026-10-03 12:11+00', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1', 'unit', 'kg', 'unit_cost', '1', 'expected_base_unit', 'kg', 'expected_factor', '1')), gen_random_uuid())$q$
      ),
      (
        'movements',
        $q$select app.post_movements(jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'movement_type', 'purchase', 'occurred_at', '2026-10-03 12:11+00', 'quantity', 1, 'unit_cost', 1)))$q$
      )
  ) k (name, sql);

select
  is (
    pg_temp.written (),
    (
      select
        told
      from
        t_u
      where
        name = 'before'
    ),
    '[T1] nothing was written'
  );

-- ---------------------------------------------------------------------------
-- T2 and T3. 10 minutes ahead is accepted and stored at the clock. The same
-- request at once or hours later gets the same answer and no second document.
-- ---------------------------------------------------------------------------
insert into
  t_u
values
  (
    'p',
    app.record_purchase (
      pg_temp.purchase_of (
        'ce000000-0000-4000-8000-00000000a001',
        '2026-10-03 12:10+00'
      )
    )::text
  );

insert into
  t_u
values
  (
    'w',
    app.record_waste (
      'ce000000-0000-4000-8000-00000000a002',
      pg_temp.waste_of ('2026-10-03 12:05+00')
    )::text
  );

insert into
  t_u
values
  (
    's',
    app.record_sort (
      pg_temp.sort_of (
        'ce000000-0000-4000-8000-00000000a003',
        '2026-10-03 12:05+00'
      )
    )::text
  );

select
  is (
    (
      select
        string_agg(
          distinct to_char(sm.occurred_at at time zone 'UTC', 'HH24:MI:SS'),
          ','
        )
      from
        app.stock_movements sm
      where
        sm.occurred_at > '2026-10-03 11:30+00'
    ),
    '12:00:00',
    '[T2] the movements stand at the clock of their writing'
  );

select
  is (
    (
      select
        concat_ws(
          ' ',
          to_char(p.purchased_at at time zone 'UTC', 'HH24:MI'),
          to_char(p.requested_at at time zone 'UTC', 'HH24:MI')
        )
      from
        app.purchases p
      where
        p.id = (
          select
            told::uuid
          from
            t_u
          where
            name = 'p'
        )
    ),
    '12:00 12:10',
    '[T2] the purchase keeps the stored and the sent time'
  );

select
  is (
    app.record_purchase (
      pg_temp.purchase_of (
        'ce000000-0000-4000-8000-00000000a001',
        '2026-10-03 12:10+00'
      )
    )::text,
    (
      select
        told
      from
        t_u
      where
        name = 'p'
    ),
    '[T3] purchase again at once'
  );

select
  pg_temp.at ('2026-10-03 17:00:00+00');

select
  is (
    app.record_purchase (
      pg_temp.purchase_of (
        'ce000000-0000-4000-8000-00000000a001',
        '2026-10-03 12:10+00'
      )
    )::text,
    (
      select
        told
      from
        t_u
      where
        name = 'p'
    ),
    '[T3] purchase again hours later'
  );

select
  is (
    app.record_waste (
      'ce000000-0000-4000-8000-00000000a002',
      pg_temp.waste_of ('2026-10-03 12:05+00')
    )::text,
    (
      select
        told
      from
        t_u
      where
        name = 'w'
    ),
    '[T3] waste again hours later'
  );

select
  is (
    app.record_sort (
      pg_temp.sort_of (
        'ce000000-0000-4000-8000-00000000a003',
        '2026-10-03 12:05+00'
      )
    )::text,
    (
      select
        told
      from
        t_u
      where
        name = 's'
    ),
    '[T3] sort again hours later'
  );

select
  throws_ok (
    $q$select app.record_purchase(pg_temp.purchase_of('ce000000-0000-4000-8000-00000000a001', '2026-10-03 12:00+00'))$q$,
    '22023',
    'request_id already used for a different purchase',
    '[T3] the request is bound to what was sent, not to what was stored'
  );

select
  is (
    (
      select
        count(*)::int
      from
        app.purchases
    ) || ' ' || (
      select
        count(*)::int
      from
        app.sort_batches
    ),
    '1 1',
    '[T3] no second document'
  );

-- A count: prepared at 12:00 dated 12:05, posted at 18:00 after a sync.
select
  pg_temp.at ('2026-10-03 12:00:00+00');

select
  is (
    app.record_count (
      pg_temp.count_of (
        'ce000000-0000-4000-8000-00000000a004',
        '2026-10-03 12:05+00'
      )
    ) ->> 'status',
    'waiting_for_sync',
    '[T3] the count is prepared'
  );

create function pg_temp.sync () returns void language plpgsql as $$
declare v_run bigint;
begin
  v_run := app.start_pos_sync_run('window35');
  perform app.ingest_pos_batch(v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-8u', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
  perform app.finish_pos_sync_run(v_run, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set started_at = greatest(r.started_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '2 seconds')
  where r.id = v_run;
end;
$$;

select
  pg_temp.at ('2026-10-03 18:00:00+00');

select
  pg_temp.sync ();

insert into
  t_u
values
  (
    'c',
    app.record_count (
      pg_temp.count_of (
        'ce000000-0000-4000-8000-00000000a004',
        '2026-10-03 12:05+00'
      )
    )::text
  );

select
  is (
    (
      select
        concat_ws(
          ' ',
          to_char(c.counted_at at time zone 'UTC', 'HH24:MI'),
          to_char(c.requested_at at time zone 'UTC', 'HH24:MI')
        )
      from
        app.stock_counts c
    ),
    '12:00 12:05',
    '[T3] the count stands at its first preparation'
  );

select
  pg_temp.at ('2026-10-04 09:00:00+00');

select
  is (
    app.record_count (
      pg_temp.count_of (
        'ce000000-0000-4000-8000-00000000a004',
        '2026-10-03 12:05+00'
      )
    )::text,
    (
      select
        told
      from
        t_u
      where
        name = 'c'
    ),
    '[T3] count again a day later'
  );

-- ---------------------------------------------------------------------------
-- T4. An order dated after the clock waits: not offered, not posted, not failed.
-- A is at 11 here (10, 1 bought, 1 wasted, 1 sorted in).
-- 'waits': an order of 2 dated 15:00 and one of 2 dated 11:00, seen at 12:00.
-- 'moves': an order of 2 is posted, then moved to 15:00 with 3; the order
-- behind it (2 more) is still posted. 'back': it is moved back before 15:00.
-- ---------------------------------------------------------------------------
-- 8v: the ledger clock does not run back. The scenes below pin 3 October again
-- after the postings of 4 October above, so the last posting is forgotten.
update app.accounting_window_watermark
set
  last_instant = null;

create function pg_temp.waiting () returns text language sql as $$
  select format('A %s due=%s queued=%s head=%s failed=%s',
    (select b.on_hand_qty::numeric(12, 2) from app.item_balances b where b.item_id = pg_temp.id('A')),
    (select count(*) from app.accounting_pending_orders(10)),
    (select count(*) from app.accounting_work_queue q where q.eligible),
    coalesce(app.accounting_next_work() -> 'head' ->> 'order_id', '-'),
    (select count(*) from app.accounting_work_state w where w.failed_at is not null));
$$;

create function pg_temp.future_order (p_how text) returns text language plpgsql as $$
declare v_told text;
begin
  begin
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.at('2026-10-03 12:00+00');
    if p_how = 'waits' then
      perform pg_temp.sell('o1', '2026-10-03 15:00+00', '{"A": 2}', 1);
      perform pg_temp.sell('o2', '2026-10-03 11:00+00', '{"A": 2}', 1);
    else
      perform pg_temp.sell('o1', '2026-10-03 11:00+00', '{"A": 2}', 1);
      perform pg_temp.sell('o1', '2026-10-03 15:00+00', '{"A": 3}', 2);
      perform pg_temp.sell('o2', '2026-10-03 11:30+00', '{"A": 2}', 1);
    end if;
    v_told := pg_temp.waiting();
    if p_how = 'back' then
      perform pg_temp.sell('o1', '2026-10-03 11:00+00', '{"A": 3}', 3);
    else
      perform pg_temp.at('2026-10-03 15:00+00');
      perform pg_temp.drain();
    end if;
    v_told := v_told || ' | ' || pg_temp.waiting();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return v_told;
  end;
end;
$$;

select
  is (
    pg_temp.future_order (k.how),
    k.expected,
    '[T4] ' || k.how
  )
from
  (
    values
      (
        'waits',
        'A 9.00 due=0 queued=1 head=- failed=0 | A 7.00 due=0 queued=0 head=- failed=0'
      ),
      (
        'moves',
        'A 7.00 due=0 queued=1 head=- failed=0 | A 6.00 due=0 queued=0 head=- failed=0'
      ),
      (
        'back',
        'A 7.00 due=0 queued=1 head=- failed=0 | A 6.00 due=0 queued=0 head=- failed=0'
      )
  ) k (how, expected);

-- T2 for an opening: an item added later, opened 5 minutes ahead.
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
    '8u late item',
    'seafood',
    'kg',
    'daily',
    0
  );

select
  pg_temp.at ('2026-10-04 10:00:00+00');

create function pg_temp.open_late () returns uuid language sql as $$
  select app.record_opening_stock('2026-10-04 10:05+00', jsonb_build_array(jsonb_build_object('item_id', 'ce000000-0000-4000-8000-0000000000e7',
    'quantity', '1', 'unit', 'kg', 'unit_cost', '1', 'expected_base_unit', 'kg', 'expected_factor', '1')), 'ce000000-0000-4000-8000-00000000a005');
$$;

insert into
  t_u
values
  ('o', pg_temp.open_late ()::text);

select
  pg_temp.at ('2026-10-04 19:00:00+00');

select
  is (
    (
      select
        concat_ws(
          ' ',
          to_char(o.occurred_at at time zone 'UTC', 'HH24:MI'),
          to_char(o.requested_at at time zone 'UTC', 'HH24:MI'),
          pg_temp.open_late () = o.id
        )
      from
        app.opening_stocks o
      where
        o.id = (
          select
            told::uuid
          from
            t_u
          where
            name = 'o'
        )
    ),
    '10:00 10:05 t',
    '[T2][T3] opening: stored at the clock, repeated hours later'
  );

select
  *
from
  finish ();

rollback;
