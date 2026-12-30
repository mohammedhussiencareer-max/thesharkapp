-- PR 63 round 8q. Each entry of a source has its own classes.
-- An order (or a waste document) that is taken back completely and posted again is
-- a new entry. The class that the old entry got from a decision stays with the
-- movements of the old entry, whatever the date of the new entry is.
--
-- Item B: 10 kg for 100 in stock, all of it wasted. So whatever the order takes of B
-- costs exactly what is bought for it later: the expected amounts need no engine.
begin;

create extension if not exists pgtap
with
  schema extensions;

set
  local search_path = public,
  extensions;

select
  plan (24);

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
    'c9000000-0000-4000-8000-0000000000b1',
    'authenticated',
    'authenticated',
    'entry8q@theshark.test',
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
  ('c9000000-0000-4000-8000-0000000000b1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"c9000000-0000-4000-8000-0000000000b1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('c9000000-0000-4000-8000-0000000000b4', 'A'),
  ('c9000000-0000-4000-8000-0000000000b5', 'B');

insert into
  app.stock_items (
    id,
    name,
    kind,
    base_unit,
    count_frequency,
    loss_pct
  )
select
  k.id,
  '8q ' || k.name,
  'seafood',
  'kg',
  'daily',
  0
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
            '10',
            'expected_base_unit',
            'kg',
            'expected_factor',
            '1'
          )
        )
      from
        t_item k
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
  perform app.set_pos_option_policy (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8q');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8q');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8q');
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid(), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8q');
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
    jsonb_build_array(jsonb_build_object('id', 'sh-8q', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', p_oid, 'order_number', 9101, 'shift_id', 'sh-8q', 'status', p_status, 'order_type', 'hall', 'payment_type', 'cash',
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
  select coalesce(-sum(sm.total_cost), 0)::numeric(14, 2)
  from app.stock_movements sm left join app.stock_movements t on t.id = sm.adjusts_movement_id
  where coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) = p_bucket;
$$;

create function pg_temp.told () returns text language sql as $$
  select format('cogs=%s waste=%s audit=%s', pg_temp.line('cogs'), pg_temp.line('waste'), (select count(*) from app.audit_accounting_state ()));
$$;

-- The order is completed on a closed day, canceled as prepared (a class decision on
-- 10 November 13:00), loses B, gets B again, and moves to p_at with p_status. Then B
-- is bought for 100, and in the end the order is opened again.
create function pg_temp.order_scene (p_at timestamptz, p_status text) returns text language plpgsql as $$
declare
  v_told text;
begin
  begin
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.map_item('dish-B', pg_temp.id('B'));
    perform pg_temp.at('2026-11-09 12:00:00+00');
    perform pg_temp.waste('2026-11-08 08:00:00+00', 'B', 10);
    perform pg_temp.sell('ord-8q', '2026-11-08 12:00:00+00', '{"A": 2}', 1);
    perform pg_temp.sell('ord-8q', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 2);
    perform pg_temp.at('2026-11-10 13:00:00+00');
    perform pg_temp.sell('ord-8q', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 3, 'canceled');
    perform pg_temp.at('2026-11-10 14:00:00+00');
    perform pg_temp.sell('ord-8q', '2026-11-10 11:00:00+00', '{"A": 2}', 4, 'canceled');
    perform pg_temp.at('2026-11-11 12:00:00+00');
    perform pg_temp.sell('ord-8q', '2026-11-11 11:00:00+00', '{"A": 2, "B": 1}', 5);
    perform pg_temp.at('2026-12-14 12:00:00+00');
    perform pg_temp.sell('ord-8q', p_at, '{"A": 2, "B": 1}', 6, p_status);
    perform pg_temp.at('2026-12-14 13:00:00+00');
    perform pg_temp.buy('2026-12-14 13:00:00+00', '{"B": [1, 100]}');
    v_told := pg_temp.told ();
    perform pg_temp.at('2026-12-14 14:00:00+00');
    perform pg_temp.sell('ord-8q', p_at, '{"A": 2, "B": 1}', 7, 'active');
    v_told := v_told || ' | opened again ' || pg_temp.told ();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception when sqlstate 'P0R01' then
    return v_told;
  end;
end;
$$;

-- A sale: 20 for A and 100 for B are cost of goods, the waste of 100 stays waste.
-- A canceled prepared order: all of it is waste.
select
  is (
    pg_temp.order_scene (k.at, k.status),
    k.expected,
    format(
      '[order] %s, dated %s: B keeps the class of the new entry',
      k.status,
      to_char(k.at at time zone 'UTC', 'MM-DD HH24:MI')
    )
  )
from
  (
    select
      a.at,
      s.status,
      s.expected
    from
      unnest(
        array[
          '2026-11-10 10:00:00+00',
          '2026-11-10 13:00:00+00',
          '2026-11-10 15:00:00+00',
          '2026-11-12 10:00:00+00',
          '2026-12-13 10:00:00+00'
        ]::timestamptz[]
      ) as a (at)
      cross join (
        values
          (
            'complete',
            'cogs=120.00 waste=100.00 audit=0 | opened again cogs=0.00 waste=100.00 audit=0'
          ),
          (
            'canceled',
            'cogs=0.00 waste=220.00 audit=0 | opened again cogs=0.00 waste=100.00 audit=0'
          )
      ) as s (status, expected)
    order by
      a.at,
      s.status
  ) k;

-- The same with a waste document that changes its reason instead of an order.
create function pg_temp.waste_scene (p_at timestamptz) returns text language plpgsql as $$
declare
  v_doc text;
  v_root text;
  v_told text;
begin
  begin
    perform pg_temp.at('2026-11-09 12:00:00+00');
    perform pg_temp.waste('2026-11-08 08:00:00+00', 'B', 10);
    v_doc := pg_temp.waste('2026-11-08 12:00:00+00', 'A', 2);
    v_root := v_doc;
    v_doc := pg_temp.correct(v_doc, '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}');
    perform pg_temp.at('2026-11-10 13:00:00+00');
    v_doc := pg_temp.correct(v_doc, '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 'other');
    perform pg_temp.at('2026-11-10 14:00:00+00');
    v_doc := pg_temp.correct(v_doc, '2026-11-10 11:00:00+00', '{"A": 2}', 'other');
    perform pg_temp.at('2026-11-11 12:00:00+00');
    v_doc := pg_temp.correct(v_doc, '2026-11-11 11:00:00+00', '{"A": 2, "B": 1}');
    perform pg_temp.at('2026-12-14 12:00:00+00');
    v_doc := pg_temp.correct(v_doc, p_at, '{"A": 2, "B": 1}');
    perform pg_temp.at('2026-12-14 13:00:00+00');
    perform pg_temp.buy('2026-12-14 13:00:00+00', '{"B": [1, 100]}');
    select string_agg(format('%s=%s', r.waste_reason, r.amount), ' ' order by r.waste_reason)
    into v_told
    from app.recognized_class_amounts r
    where r.source_kind = 'waste' and r.source_id = v_root and r.item_id = pg_temp.id('B') and r.amount <> 0;
    v_told := v_told || ' ' || pg_temp.told ();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception when sqlstate 'P0R01' then
    return v_told;
  end;
end;
$$;

select
  is (
    pg_temp.waste_scene (k.at),
    'spoilage=100.00 cogs=0.00 waste=220.00 audit=0',
    format(
      '[waste] dated %s: B keeps the reason of the new entry',
      to_char(k.at at time zone 'UTC', 'MM-DD HH24:MI')
    )
  )
from
  unnest(
    array[
      '2026-11-10 10:00:00+00',
      '2026-11-10 15:00:00+00',
      '2026-12-13 10:00:00+00'
    ]::timestamptz[]
  ) as k (at);

savepoint s;

-- The old entry was covered while it was prepared waste. The new entry is a sale
-- dated before that decision: the cover of the old entry stays waste, and its return
-- takes back waste.
do $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.map_item('dish-B', pg_temp.id('B'));
  perform pg_temp.at('2026-11-09 12:00:00+00');
  perform pg_temp.waste('2026-11-08 08:00:00+00', 'B', 10);
  perform pg_temp.sell('ord-8q', '2026-11-08 12:00:00+00', '{"A": 2}', 1);
  perform pg_temp.sell('ord-8q', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 2);
  perform pg_temp.at('2026-11-10 13:00:00+00');
  perform pg_temp.sell('ord-8q', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 3, 'canceled');
  perform pg_temp.at('2026-11-10 13:30:00+00');
  perform pg_temp.buy('2026-11-10 13:30:00+00', '{"B": [1, 50]}');
  perform pg_temp.at('2026-11-10 14:00:00+00');
  perform pg_temp.sell('ord-8q', '2026-11-10 11:00:00+00', '{"A": 2}', 4, 'canceled');
  perform pg_temp.at('2026-11-11 12:00:00+00');
  perform pg_temp.sell('ord-8q', '2026-11-10 10:00:00+00', '{"A": 2, "B": 1}', 5);
end;
$$;

select
  is (
    (
      select
        string_agg(
          format(
            '%s/%s',
            sm.posting_bucket,
            sm.posting_report_class
          ),
          ', '
          order by
            sm.id
        )
      from
        app.stock_movements sm
      where
        sm.item_id = pg_temp.id ('B')
        and sm.movement_type = 'cost_adjustment'
    ) || ' ' || pg_temp.told (),
    'waste/prepared_waste, cogs/ cogs=70.00 waste=100.00 audit=0',
    '[old cover] the cover of the old entry keeps its class; its return covers the new entry in the class of that one'
  );

do $$
begin
  perform pg_temp.at('2026-11-11 13:00:00+00');
  perform pg_temp.sell('ord-8q', '2026-11-10 10:00:00+00', '{"A": 2, "B": 1}', 6, 'active');
end;
$$;

select
  is (
    pg_temp.told (),
    'cogs=0.00 waste=100.00 audit=0',
    '[old cover] opened again, the order costs nothing'
  );

rollback to savepoint s;

-- The clock of the POS runs two minutes ahead over midnight: the order is dated
-- 10 November 00:01 in Cairo, and it is canceled as prepared on 9 November 23:59.
-- 35 days later the day of the decision is closed and the day of the order is not.
create function pg_temp.ahead_scene (
  p_change timestamptz,
  p_status text,
  p_lines jsonb
) returns text language plpgsql as $$
declare
  v_told text;
begin
  begin
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.at('2026-11-09 21:58:00+00');
    perform pg_temp.sell('ord-ahead', '2026-11-09 22:01:00+00', '{"A": 2}', 1);
    perform pg_temp.at('2026-11-09 21:59:30+00');
    perform pg_temp.sell('ord-ahead', '2026-11-09 22:01:00+00', '{"A": 2}', 2, 'canceled');
    -- The order is due at 22:01 by the ledger clock; until then it waits (8u T4).
    perform pg_temp.at('2026-11-09 22:01:00+00');
    perform pg_temp.drain();
    perform pg_temp.at(p_change);
    perform pg_temp.sell('ord-ahead', '2026-11-09 22:01:00+00', p_lines, 3, p_status);
    perform pg_temp.sell('ord-next', p_change - interval '1 hour', '{"A": 1}', 1);
    v_told := format(
      '%s left=%s old day=%s',
      pg_temp.told (),
      (select count(*) from app.accounting_work_queue q where q.eligible),
      (
        select coalesce(-sum(sm.total_cost), 0)::numeric(14, 2)
        from app.stock_movements sm
        where sm.closed_bucket is not null
          and sm.occurred_at < '2026-11-09 22:00:00+00'
      )
    );
    raise exception using errcode = 'P0R01', message = 'undo';
  exception when sqlstate 'P0R01' then
    return v_told;
  end;
end;
$$;

select
  is (
    pg_temp.ahead_scene (k.at, k.status, k.lines),
    k.expected,
    format(
      '[clock ahead] %s on %s: posted, and the next order too',
      k.what,
      to_char(k.at at time zone 'UTC', 'MM-DD')
    )
  )
from
  (
    select
      a.at,
      s.*
    from
      unnest(
        array[
          '2026-12-13 12:00:00+00',
          '2026-12-14 12:00:00+00',
          '2026-12-15 12:00:00+00'
        ]::timestamptz[]
      ) as a (at)
      cross join (
        values
          (
            'opened again',
            'active',
            '{"A": 2}'::jsonb,
            'cogs=10.00 waste=0.00 audit=0 left=0 old day=0.00'
          ),
          (
            'a sale after all',
            'complete',
            '{"A": 2}'::jsonb,
            'cogs=30.00 waste=0.00 audit=0 left=0 old day=0.00'
          ),
          (
            'one more',
            'canceled',
            '{"A": 3}'::jsonb,
            'cogs=10.00 waste=30.00 audit=0 left=0 old day=0.00'
          )
      ) as s (what, status, lines, expected)
    order by
      a.at,
      s.what
  ) k;

select
  *
from
  finish ();

rollback;
