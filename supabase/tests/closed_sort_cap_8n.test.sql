-- PR 63 round 8n, finding 2, invariant G0: the share of a closed sort that arrives later is a row
-- without a quantity. When a late waste takes its value away and the waste is then removed, the
-- value must come back from where it went.
begin;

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
    'b2000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'repro2@theshark.test',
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
  ('b2000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"b2000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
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
values
  (
    'b2000000-0000-4000-8000-000000000001',
    'r2-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'b2000000-0000-4000-8000-000000000002',
    'r2-large',
    'fish_size',
    'kg',
    'daily',
    0,
    'b2000000-0000-4000-8000-000000000001'
  );

select
  app.set_item_opening_price (
    gen_random_uuid(),
    'b2000000-0000-4000-8000-000000000002',
    10,
    null,
    null,
    'kg|fish_size|b2000000-0000-4000-8000-000000000001|'
  );

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'b2000000-0000-4000-8000-000000000001',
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
    ),
    gen_random_uuid()
  );

select
  app.activate_inventory (
    gen_random_uuid(),
    app.opening_manifest_token (),
    array['b2000000-0000-4000-8000-000000000002'::uuid]
  );

-- Step 1 (Nov 9 12:00): closed sort dated Oct 2: M 5 -> L 5 (-5/-50, +5/+50)
select
  set_config('app.test_clock', '2026-11-09 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      'b2000000-0000-4000-8000-000000000001',
      'occurred_at',
      '2026-10-02T10:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'b2000000-0000-4000-8000-000000000002',
          'quantity',
          '5'
        )
      )
    )
  );

-- Step 2 (Nov 9 21:00): backdated waste of M dated Nov 8 23:00: qty 7.5 (puts sort_out into 2.5/25 deficit)
select
  set_config('app.test_clock', '2026-11-09 21:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'occurred_at',
      '2026-11-08T23:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'b2000000-0000-4000-8000-000000000001',
          'quantity',
          '7.5',
          'unit',
          'kg'
        )
      )
    )
  );

-- Step 3 (Nov 10 06:00): purchase of M dated Nov 10 02:00: 7 for 210 (@30) -> covers 2.5/25 at 75 (A=-50), the difference of 50 is cost of goods on Nov 10, L keeps 5/50
select
  set_config('app.test_clock', '2026-11-10 06:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2026-11-10T02:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'b2000000-0000-4000-8000-000000000001',
          'quantity',
          '7',
          'unit',
          'kg',
          'amount_paid',
          '210',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

-- A late waste takes all of the child before the cover arrives, and is then removed.
create function pg_temp.lines () returns text language sql as $$
  with amounts as (
    select coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) as bucket, sm.total_cost, sm.movement_type
    from app.stock_movements sm left join app.stock_movements t on t.id = sm.adjusts_movement_id
  )
  select 'paid ' || (select sum(total_cost) from amounts where movement_type in ('opening', 'purchase'))
    || ' stock ' || (select sum(on_hand_value) from app.item_balances)
    || ' cogs ' || coalesce(-sum(total_cost) filter (where bucket = 'cogs'), 0.00)
    || ' waste ' || coalesce(-sum(total_cost) filter (where bucket = 'waste'), 0)
  from amounts;
$$;

select
  is (
    pg_temp.lines (),
    'paid 310.00 stock 185.00 cogs 50.00 waste 75.00',
    '[before] every pound paid is in the stock or in a line'
  );

create temp table t_doc (id text) on
commit
drop;

do $$
declare v_w text;
begin
  perform set_config('app.test_clock', '2026-11-10 08:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_w := app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T05:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b2000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg'))
  )) ->> 'document_id';

  insert into t_doc values (v_w);
end;
$$;

select
  is (
    (
      select
        substring(
          l
          from
            'paid [0-9.]+'
        ) || ' = ' || (
          split_part(l, ' ', 4)::numeric + split_part(l, ' ', 6)::numeric + split_part(l, ' ', 8)::numeric
        )
      from
        pg_temp.lines () l
    ),
    'paid 310.00 = 310.00',
    '[late waste] every pound paid is in the stock or in a line'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[late waste] the audit finds nothing'
  );

do $$
declare v_w text := (select id from t_doc);
begin
  perform set_config('app.test_clock', '2026-11-10 09:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_w, 'lines', '[]'::jsonb));
end;
$$;

select
  is (
    pg_temp.lines (),
    'paid 310.00 stock 185.00 cogs 50.00 waste 75.00',
    '[removed] the lines are as before the late waste'
  );

select
  is (
    (
      select
        string_agg(
          b.on_hand_qty::numeric(20, 2) || '/' || b.on_hand_value,
          ' '
          order by
            b.item_id
        )
      from
        app.item_balances b
    ),
    '4.50/135.00 5.00/50.00',
    '[removed] and so is the stock'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[removed] the audit finds nothing'
  );

-- The same again: a later adjustment finds the first one.
do $$
declare v_w text;
begin
  for i in 1..2 loop
    perform set_config('app.test_clock', ('2026-11-10 09:00:00+00'::timestamptz + make_interval(mins => 10 * i))::text, true);
    perform set_config('app.t_change_chosen', '', true);
    v_w := app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-10T05:00:00Z', 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', 'b2000000-0000-4000-8000-000000000002', 'quantity', (3 + i)::text, 'unit', 'kg')))) ->> 'document_id';
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_w, 'lines', '[]'::jsonb));
  end loop;
end;
$$;

select
  is (
    pg_temp.lines (),
    'paid 310.00 stock 185.00 cogs 50.00 waste 75.00',
    '[again] two more late wastes and removals change nothing'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[again] the audit finds nothing'
  );

select
  *
from
  finish ();

rollback;
