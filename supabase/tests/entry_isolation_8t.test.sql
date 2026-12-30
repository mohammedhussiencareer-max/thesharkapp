-- PR 63 round 8t. Four findings of the final review:
-- 1. a frozen return of an item that the living entry does not hold says nothing
--    about the path of a correction;
-- 2. with no living movement and nothing recognized, a new quantity of an item is a
--    new entry at the time of the document;
-- 3. an effect never stands before a receipt that already settled open units of it;
-- 4. a count stands after every ordinary event of its instant, also for classes.
-- The expected numbers are worked out by hand from purchases, sales and waste.
begin;

create extension if not exists pgtap
with
  schema extensions;

set
  local search_path = public,
  extensions;

select
  plan (26);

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
    'entry8t@theshark.test',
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
    '8t M',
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
  '8t ' || k.name,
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
  perform app.set_pos_option_policy (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8t');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8t');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8t');
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid(), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8t');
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
    jsonb_build_array(jsonb_build_object('id', 'sh-8t', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', p_oid, 'order_number', 9101, 'shift_id', 'sh-8t', 'status', p_status, 'order_type', 'hall', 'payment_type', 'cash',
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
    jsonb_build_array(jsonb_build_object('id', 'sh-8t', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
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
    select cp.id, 'entry_8t_full' from app.replay_checkpoints cp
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
-- 1. An order of 2 B on 2 October is opened again 38 days later (2 B come back at
-- 10). The same order is then 2 A on 20 November, 2 A are bought for 100 and the
-- order becomes 4 A: the units left the shelf before the purchase, so 4 cost 40
-- and 8 are left for 100 - 40 + 100 = 160. B is not part of it. The twin ("never")
-- has no order of B at all.
-- 2. The same return, then 2 A on 10 November, 2 B bought for 100 (B 12/200) and
-- the order becomes 2 A and 3 B: B was not part of the order, so its 3 units are a
-- new entry at the time of the document (10 November 11:00, before the purchase):
-- 30. cogs 20 + 30, B 9/170.
-- ---------------------------------------------------------------------------
create function pg_temp.other_item (p_how text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.map_item('dish-B', pg_temp.id('B'));
  perform pg_temp.at('2026-10-02 12:00:00+00');
  if p_how like '%returned' then
    perform pg_temp.sell('o1', '2026-10-02 12:00:00+00', '{"B": 2}', 1);
    perform pg_temp.at('2026-11-09 12:00:00+00');
    perform pg_temp.sell('o1', '2026-10-02 12:00:00+00', '{"B": 2}', 2, 'active');
  end if;
  if p_how like 'absent%' then
    perform pg_temp.at('2026-11-20 12:00:00+00');
    perform pg_temp.sell('o1', '2026-11-20 11:00:00+00', '{"A": 2}', 3);
    perform pg_temp.at('2026-11-21 12:00:00+00');
    perform pg_temp.buy('2026-11-21 11:00:00+00', '{"A": [2, 100]}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-12-15 12:00:00+00');
    perform pg_temp.sell('o1', '2026-11-20 11:00:00+00', '{"A": 4}', 4);
  else
    perform pg_temp.at('2026-11-10 12:00:00+00');
    perform pg_temp.sell('o1', '2026-11-10 11:00:00+00', '{"A": 2}', 3);
    perform pg_temp.at('2026-11-11 12:00:00+00');
    perform pg_temp.buy('2026-11-11 11:00:00+00', '{"B": [2, 100]}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-11-12 12:00:00+00');
    perform pg_temp.sell('o1', '2026-11-10 11:00:00+00', '{"A": 2, "B": 3}', 4);
  end if;
end;
$$;

select
  is (
    pg_temp.scene (format('select pg_temp.other_item(%L)', k.how)),
    k.expected,
    format('[other item] %s', k.how)
  )
from
  (
    values
      (
        1,
        'absent, returned',
        'A 8.00/160.00 B 10.00/100.00 cogs=40.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'absent, never',
        'A 8.00/160.00 B 10.00/100.00 cogs=40.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'back, returned',
        'A 8.00/80.00 B 9.00/170.00 cogs=50.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        'back, never',
        'A 8.00/80.00 B 9.00/170.00 cogs=50.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, how, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- 2 for a waste document: 2 A and 2 B, dated 9 November. Its date is moved to 2
-- October without B (a closed correction: 2 B come back at 10) and moved back.
-- Then 2 B are bought for 100 and the document becomes 2 A and 3 B: B is a new
-- entry at the time of the document, before the purchase: 3 x 10. waste 20 + 30,
-- B 10 - 3 + 2 = 9 for 170. The twin ("never") has only A until the last change.
-- ---------------------------------------------------------------------------
create function pg_temp.other_item_waste (p_how text) returns void language plpgsql as $$
declare
  v_doc text;
begin
  perform pg_temp.at('2026-11-09 12:00:00+00');
  v_doc := pg_temp.waste('2026-11-09 11:00:00+00', 'A', 2);
  if p_how = 'returned' then
    v_doc := pg_temp.correct(v_doc, '2026-11-09 11:00:00+00', '{"A": 2, "B": 2}');
    v_doc := pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', '{"A": 2}');
    perform pg_temp.at('2026-11-10 12:00:00+00');
    v_doc := pg_temp.correct(v_doc, '2026-11-09 11:00:00+00', '{"A": 2}');
  end if;
  perform pg_temp.at('2026-11-11 12:00:00+00');
  perform pg_temp.buy('2026-11-11 11:00:00+00', '{"B": [2, 100]}');
  perform pg_temp.drain();
  perform pg_temp.at('2026-11-12 12:00:00+00');
  v_doc := pg_temp.correct(v_doc, '2026-11-09 11:00:00+00', '{"A": 2, "B": 3}');
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.other_item_waste(%L)', k.how)
    ),
    k.expected,
    format('[other item of a waste document] %s', k.how)
  )
from
  (
    values
      (
        1,
        'returned',
        'A 8.00/80.00 B 9.00/170.00 cogs=0.00 waste=50.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'never',
        'A 8.00/80.00 B 9.00/170.00 cogs=0.00 waste=50.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, how, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- 3. A waste of 12 A of 2 October takes 10 at 10 and 2 open units at 10. On 13
-- November a receipt of 1 A for 50 dated 12:05 is entered at 12:00, and it pays
-- one open unit: waste 120 + 40 = 160. At 12:01 the document is voided ("ahead",
-- "in time" voids at 12:06): all 12 come back with what they were charged. The
-- shelf holds the 10 opening units and the bought one: 11 for 150, waste 0.
-- The receipt can be a sort: 1 kg of M (opening 10 at 50) into 1 A.
-- The same for an order of 12 A that is canceled as prepared, after a purchase of
-- 2 A for 100: both open units are paid, the sale cost 200, and all of it moves.
-- ---------------------------------------------------------------------------
create function pg_temp.receipt_ahead (p_what text, p_receipt text, p_when text) returns void language plpgsql as $$
declare
  v_doc text;
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-02 12:00:00+00');
  if p_what = 'order' then
    perform pg_temp.sell('o1', '2026-10-02 12:00:00+00', '{"A": 12}', 1);
  else
    v_doc := pg_temp.waste('2026-10-02 11:00:00+00', 'A', 12);
  end if;
  perform pg_temp.at('2026-11-13 12:00:00+00');
  if p_receipt = 'sort' then
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_sort (jsonb_build_object('request_id', gen_random_uuid (),
      'mixed_item_id', 'ce000000-0000-4000-8000-0000000000e6', 'occurred_at', '2026-11-13 12:05:00+00', 'qty_taken', '1',
      'lines', jsonb_build_array (jsonb_build_object('item_id', pg_temp.id ('A'), 'quantity', '1'))));
  else
    perform pg_temp.buy('2026-11-13 12:05:00+00', case when p_what = 'order' then '{"A": [2, 100]}'::jsonb else '{"A": [1, 50]}'::jsonb end);
  end if;
  perform pg_temp.drain();
  perform pg_temp.at(case when p_when = 'in time' then '2026-11-13 12:06:00+00'::timestamptz else '2026-11-13 12:01:00+00' end);
  if p_what = 'order' then
    perform pg_temp.sell('o1', '2026-10-02 12:00:00+00', '{"A": 12}', 2, 'canceled');
  else
    perform pg_temp.take_back(v_doc);
  end if;
  perform pg_temp.drain();
end;
$$;

select
  is (
    pg_temp.scene (
      format(
        'select pg_temp.receipt_ahead(%L, %L, %L)',
        k.what,
        k.receipt,
        k.how
      )
    ),
    k.expected,
    format(
      '[receipt ahead] %s, %s, %s',
      k.what,
      k.receipt,
      k.how
    )
  )
from
  (
    values
      (
        1,
        'waste',
        'purchase',
        'ahead',
        'A 11.00/150.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'waste',
        'purchase',
        'in time',
        'A 11.00/150.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'waste',
        'sort',
        'ahead',
        'A 11.00/150.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        'waste',
        'sort',
        'in time',
        'A 11.00/150.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        5,
        'order',
        'purchase',
        'ahead',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=200.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        6,
        'order',
        'purchase',
        'in time',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=200.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, what, receipt, how, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- 4. The clock of the POS runs ahead: 12 A are sold at 22:01 and canceled as
-- prepared at 21:59:30, so the 120 become waste at 22:01. A purchase of 1 for 30
-- dated 22:01 pays one of the 2 open units (waste +20), a count of 0 at 22:01
-- finds the other one at 30 (waste +20, count -30). Waste 160 in both orders.
-- ---------------------------------------------------------------------------
create function pg_temp.count_at_sale (p_first text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-09 21:58:00+00');
  perform pg_temp.sell('o1', '2026-11-09 22:01:00+00', '{"A": 12}', 1);
  perform pg_temp.at('2026-11-09 21:59:30+00');
  perform pg_temp.sell('o1', '2026-11-09 22:01:00+00', '{"A": 12}', 2, 'canceled');
  -- The order is due at 22:01 by the ledger clock; until then it waits (8u T4).
  perform pg_temp.at('2026-11-09 22:01:00+00');
  perform pg_temp.drain();
  perform pg_temp.at('2026-11-09 23:00:00+00');
  if p_first = 'count' then
    perform pg_temp.count('2026-11-09 22:01:00+00', '{"A": 0}');
    perform pg_temp.drain();
  end if;
  perform pg_temp.buy('2026-11-09 22:01:00+00', '{"A": [1, 30]}');
  perform pg_temp.drain();
  if p_first = 'purchase' then
    perform pg_temp.count('2026-11-09 22:01:00+00', '{"A": 0}');
    perform pg_temp.drain();
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.count_at_sale(%L)', k.first_)
    ),
    k.expected,
    format(
      '[count at the instant of the sale] %s first',
      k.first_
    )
  )
from
  (
    values
      (
        1,
        'purchase',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=160.00 count=-30.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'count',
        'A 0.00/0.00 B 10.00/100.00 cogs=0.00 waste=160.00 count=-30.00 audit=0 work=0 walks=same'
      )
  ) k (n, first_, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- 5. Only the last word counts inside the window, also when the class (sale or
-- prepared waste, the reason of a waste document) and a quantity change in one
-- save. Each scene is played twice: with its corrections ("edited") and as the
-- ledger that only ever held the final version ("final"). Opening A 10 at 10.
-- order:  3 A are sold on 3 October, then canceled as prepared with 6 A; a count
--         of 13:10 that day finds 9: waste 60, stock 9/90, the count gains 5 (-50).
-- waste:  1 A for another reason, a purchase of 4 A for 92, then 8 A spoiled, at
--         the time of the document, before the purchase: waste 80, 6/112.
-- fewer order, fewer waste: 6 A, a purchase of 10 A for 200, then 4 A in the
--         other class: 40 of waste, 6 x 10 + 200 = 16/260.
-- counted: 3 A spoiled, a count finds 5, then the document becomes 6 A for another
--         reason: waste 60, and the count now gains 1 (-10) on 4 A: 5/50.
-- voided: the same and then voided: only the count is left, it loses 5 (50).
-- ---------------------------------------------------------------------------
create function pg_temp.last_word (p_what text, p_how text) returns void language plpgsql as $$
declare
  v_doc text;
  v_edit boolean := p_how = 'edited';
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-03 13:10:00+00');
  if p_what = 'order' then
    if v_edit then
      perform pg_temp.sell('o1', '2026-10-03 13:00:00+00', '{"A": 3}', 1);
    else
      perform pg_temp.sell('o1', '2026-10-03 13:00:00+00', '{"A": 6}', 1);
    end if;
    perform pg_temp.at('2026-10-09 08:00:00+00');
    perform pg_temp.sell('o1', '2026-10-03 13:00:00+00', '{"A": 6}', 2, 'canceled');
    perform pg_temp.at('2026-10-10 09:00:00+00');
    perform pg_temp.count('2026-10-03 13:10:00+00', '{"A": 9}');
    perform pg_temp.drain();
  elsif p_what = 'waste' then
    v_doc := pg_temp.waste('2026-10-03 04:00:00+00', 'A', case when v_edit then 1 else 8 end,
      case when v_edit then 'other' else 'spoilage' end);
    perform pg_temp.at('2026-10-09 05:00:00+00');
    perform pg_temp.buy('2026-10-09 05:00:00+00', '{"A": [4, 92]}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-10-10 07:00:00+00');
    if v_edit then
      v_doc := pg_temp.correct(v_doc, '2026-10-03 04:00:00+00', '{"A": 8}');
    end if;
  elsif p_what like 'fewer%' then
    if p_what = 'fewer order' then
      perform pg_temp.sell('o1', '2026-10-03 13:00:00+00', case when v_edit then '{"A": 6}'::jsonb else '{"A": 4}'::jsonb end, 1);
      if not v_edit then
        perform pg_temp.sell('o1', '2026-10-03 13:00:00+00', '{"A": 4}', 2, 'canceled');
      end if;
    else
      v_doc := pg_temp.waste('2026-10-03 13:00:00+00', 'A', case when v_edit then 6 else 4 end,
        case when v_edit then 'spoilage' else 'other' end);
    end if;
    perform pg_temp.at('2026-10-04 12:00:00+00');
    perform pg_temp.buy('2026-10-04 11:00:00+00', '{"A": [10, 200]}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-10-05 12:00:00+00');
    if v_edit and p_what = 'fewer order' then
      perform pg_temp.sell('o1', '2026-10-03 13:00:00+00', '{"A": 4}', 2, 'canceled');
    elsif v_edit then
      v_doc := pg_temp.correct(v_doc, '2026-10-03 13:00:00+00', '{"A": 4}', 'other');
    end if;
  else
    if v_edit then
      v_doc := pg_temp.waste('2026-10-03 13:00:00+00', 'A', 3);
    elsif p_what = 'counted' then
      v_doc := pg_temp.waste('2026-10-03 13:00:00+00', 'A', 6, 'other');
    end if;
    perform pg_temp.at('2026-10-05 12:00:00+00');
    perform pg_temp.count('2026-10-05 11:00:00+00', '{"A": 5}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-10-06 12:00:00+00');
    if v_edit then
      v_doc := pg_temp.correct(v_doc, '2026-10-03 13:00:00+00', '{"A": 6}', 'other');
      if p_what = 'voided' then
        perform pg_temp.at('2026-10-07 12:00:00+00');
        perform pg_temp.take_back(v_doc);
      end if;
    end if;
  end if;
  perform pg_temp.drain();
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.last_word(%L, %L)', k.what, h.how)
    ),
    k.expected,
    format('[last word] %s, %s', k.what, h.how)
  )
from
  (
    values
      (
        1,
        'order',
        'A 9.00/90.00 B 10.00/100.00 cogs=0.00 waste=60.00 count=-50.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'waste',
        'A 6.00/112.00 B 10.00/100.00 cogs=0.00 waste=80.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'fewer order',
        'A 16.00/260.00 B 10.00/100.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        'fewer waste',
        'A 16.00/260.00 B 10.00/100.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        5,
        'counted',
        'A 5.00/50.00 B 10.00/100.00 cogs=0.00 waste=60.00 count=-10.00 audit=0 work=0 walks=same'
      ),
      (
        6,
        'voided',
        'A 5.00/50.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=50.00 audit=0 work=0 walks=same'
      )
  ) k (n, what, expected)
  cross join (
    values
      (1, 'edited'),
      (2, 'final')
  ) h (m, how)
order by
  k.n,
  h.m;

select
  *
from
  finish ();

rollback;
