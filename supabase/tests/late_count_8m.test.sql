-- PR 63 round 8m, finding 5, invariant O0: observations that are valid on their
-- own give the same ledger whatever the order in which the owner saves them.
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
    'f5000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-late-count@theshark.test',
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
  ('f5000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"f5000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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
    'f5000000-0000-4000-8000-000000000001',
    'late-count-fish',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f5000000-0000-4000-8000-000000000001',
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
    array[]::uuid[]
  );

-- One observation of the owner, saved through its real writer.
create function pg_temp.save_event (
  p_kind text,
  p_at timestamptz,
  p_qty text,
  p_paid text default null
) returns void language plpgsql as $$
declare
  v_payload jsonb;
  v_result jsonb;
  v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);

  if p_kind = 'purchase' then
    perform app.record_purchase (jsonb_build_object(
      'request_id', gen_random_uuid (), 'purchased_at', p_at,
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'f5000000-0000-4000-8000-000000000001', 'quantity', p_qty, 'unit', 'kg',
        'amount_paid', p_paid, 'expected_base_unit', 'kg', 'expected_factor', '1'))
    ));
  elsif p_kind = 'waste' then
    perform app.record_waste (gen_random_uuid (), jsonb_build_object(
      'occurred_at', p_at, 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'f5000000-0000-4000-8000-000000000001', 'quantity', p_qty, 'unit', 'kg'))
    ));
  else
    v_payload := jsonb_build_object(
      'request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', p_at,
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'f5000000-0000-4000-8000-000000000001', 'counted_qty', p_qty,
        'expected_base_unit', 'kg'))
    );
    perform app.record_count (v_payload);
    v_run := app.start_pos_sync_run ('window35');
    perform app.ingest_pos_batch (v_run, '[]'::jsonb, '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
    perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
    update app.pos_sync_runs r
    set
      started_at = greatest(r.started_at, clock_timestamp(), (select max(prepared_at) from app.stock_count_requests) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(prepared_at) from app.stock_count_requests) + interval '2 seconds')
    where r.id = v_run;
    v_result := app.record_count (v_payload);
    if v_result ->> 'status' is distinct from 'posted' then
      raise exception 'count was not posted: %', v_result;
    end if;
  end if;
end;
$$;

-- Stock, value and every bucket of the ledger, and the rows of the audit.
create function pg_temp.ledger_state () returns text language sql as $$
  select
    format(
      'stock=%s/%s waste=%s count=%s audit=%s',
      (select on_hand_qty from app.item_balances where item_id = 'f5000000-0000-4000-8000-000000000001'),
      (select on_hand_value from app.item_balances where item_id = 'f5000000-0000-4000-8000-000000000001'),
      (select coalesce(sum(value), 0) from (
        select sm.total_cost + coalesce((select sum(ca.total_cost) from app.stock_movements ca where ca.adjusts_movement_id = sm.id and ca.movement_type = 'cost_adjustment'), 0) as value
        from app.stock_movements sm where sm.movement_type = 'waste') w),
      (select coalesce(sum(value), 0) from (
        select sm.total_cost + coalesce((select sum(ca.total_cost) from app.stock_movements ca where ca.adjusts_movement_id = sm.id and ca.movement_type = 'cost_adjustment'), 0) as value
        from app.stock_movements sm where sm.movement_type in ('count_adjustment', 'count_compensation')) c),
      (select count(*) from app.audit_accounting_state ())
    );
$$;

-- Runs one order of entry in a subtransaction, returns its result and undoes it.
create function pg_temp.run_order (
  p_events jsonb,
  p_order integer[],
  p_now timestamptz
) returns text language plpgsql as $$
declare
  v_state text;
  v_k integer;
  v_e jsonb;
begin
  begin
    perform set_config('app.test_clock', p_now::text, true);
    foreach v_k in array p_order loop
      v_e := p_events -> (v_k - 1);
      perform pg_temp.save_event (v_e ->> 'kind', (v_e ->> 'at')::timestamptz, v_e ->> 'qty', v_e ->> 'paid');
    end loop;
    v_state := pg_temp.ledger_state ();
    raise exception 'undo' using errcode = 'ZZ001';
  exception
    when sqlstate 'ZZ001' then
      null;
    when others then
      v_state := 'refused: ' || sqlerrm;
  end;
  return v_state;
end;
$$;

-- 1. The example of the review: the count of 10:00 after the delivery of 10:05.
select
  is (
    pg_temp.run_order (
      '[{"kind":"purchase","at":"2026-10-01T10:05:00Z","qty":"2","paid":"20"},
        {"kind":"count","at":"2026-10-01T10:00:00Z","qty":"8"}]',
      array[1, 2],
      '2026-10-01 10:06:00+00'
    ),
    'stock=10.000000/100.00 waste=0 count=-20.00 audit=0',
    '[O0] a count of 10:00 saved after a delivery of 10:05 is a count of 10:00'
  );

-- 2. A zero difference still installs its anchor: a waste entry of 09:50 that
--    comes even later is absorbed by the count and does not change the stock.
select
  is (
    pg_temp.run_order (
      '[{"kind":"purchase","at":"2026-10-01T10:05:00Z","qty":"2","paid":"20"},
        {"kind":"count","at":"2026-10-01T10:00:00Z","qty":"10"},
        {"kind":"waste","at":"2026-10-01T09:50:00Z","qty":"1"}]',
      array[1, 2, 3],
      '2026-10-01 10:06:00+00'
    ),
    'stock=12.000000/120.00 waste=-10.00 count=10.00 audit=0',
    '[O0] a late count without a difference still fixes the quantity of its instant'
  );

-- 3. A second count of the same instant has no order and stays refused.
select
  is (
    pg_temp.run_order (
      '[{"kind":"count","at":"2026-10-01T10:00:00Z","qty":"8"},
        {"kind":"count","at":"2026-10-01T10:00:00Z","qty":"9"}]',
      array[1, 2],
      '2026-10-01 10:06:00+00'
    ),
    'refused: back-dated movement not supported yet',
    '[O0] two counts of one item at one instant are refused'
  );

-- 4. A count before the opening stock stays refused.
select
  is (
    pg_temp.run_order (
      '[{"kind":"purchase","at":"2026-10-01T10:05:00Z","qty":"2","paid":"20"},
        {"kind":"count","at":"2026-10-01T07:00:00Z","qty":"8"}]',
      array[1, 2],
      '2026-10-01 10:06:00+00'
    ),
    'refused: movement is before opening stock',
    '[O0] a count before the opening stock is refused'
  );

-- 5. Any order of entry. Prices differ, counts find a shortage, a surplus and no
--    difference, and some orders open a deficit that a later entry covers.
create temp table order_result (seed integer, entry_order integer[], state text) on
commit
drop;

insert into
  order_result
select
  s,
  o.entry_order,
  pg_temp.run_order (
    '[{"kind":"waste","at":"2026-10-01T09:10:00Z","qty":"9"},
      {"kind":"purchase","at":"2026-10-01T09:30:00Z","qty":"4","paid":"61"},
      {"kind":"count","at":"2026-10-01T10:00:00Z","qty":"4.5"},
      {"kind":"purchase","at":"2026-10-01T10:05:00Z","qty":"3","paid":"50"},
      {"kind":"waste","at":"2026-10-01T10:10:00Z","qty":"6"},
      {"kind":"count","at":"2026-10-01T10:30:00Z","qty":"2.25"}]',
    o.entry_order,
    '2026-10-01 11:00:00+00'
  )
from
  generate_series(1, 60) s
  cross join lateral (
    select
      case
        when s = 1 then array[1, 2, 3, 4, 5, 6]
        else array_agg(
          k
          order by
            md5(s::text || ':' || k::text)
        )
      end as entry_order
    from
      generate_series(1, 6) k
  ) o;

select
  is (
    (
      select
        string_agg(format('%s -> %s', entry_order, state), E'\n')
      from
        order_result
      where
        state is distinct from (
          select
            state
          from
            order_result
          where
            seed = 1
        )
    ),
    null,
    '[O0] 60 orders of entry give one ledger'
  );

select
  ok (
    (
      select
        state like 'stock=2.250000/% audit=0'
      from
        order_result
      where
        seed = 1
    ),
    '[O0] the common result ends at the last count with a clean audit'
  );

select
  diag (
    (
      select
        state
      from
        order_result
      where
        seed = 1
    )
  );

select
  ok (
    (
      select
        count(distinct entry_order)
      from
        order_result
    ) > 50,
    '[O0] the orders of entry differ'
  );

-- 6. One count sheet with an item that is ahead and an item that never moved.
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
    'f5000000-0000-4000-8000-000000000002',
    'late-count-still',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

select
  set_config('app.test_clock', '2026-10-01 10:06:00+00', true);

select
  pg_temp.save_event ('purchase', '2026-10-01T10:05:00Z', '2', '20');

select
  lives_ok (
    $t$
    do $d$
    declare
      v_payload jsonb := jsonb_build_object(
        'request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', '2026-10-01T10:00:00Z',
        'lines', jsonb_build_array(
          jsonb_build_object('item_id', 'f5000000-0000-4000-8000-000000000001', 'counted_qty', '8', 'expected_base_unit', 'kg'),
          jsonb_build_object('item_id', 'f5000000-0000-4000-8000-000000000002', 'counted_qty', '0', 'expected_base_unit', 'kg')));
      v_run bigint;
    begin
      perform set_config('app.t_change_chosen', '', true);
      perform app.record_count (v_payload);
      v_run := app.start_pos_sync_run ('window35');
      perform app.ingest_pos_batch (v_run, '[]'::jsonb, '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
      perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
      update app.pos_sync_runs r
      set started_at = clock_timestamp() + interval '1 second', finished_at = clock_timestamp() + interval '2 seconds'
      where r.id = v_run;
      if app.record_count (v_payload) ->> 'status' <> 'posted' then
        raise exception 'not posted';
      end if;
    end;
    $d$
    $t$,
    '[O0] a late sheet with an item that never moved is saved'
  );

select
  results_eq (
    'select item_id, on_hand_qty, on_hand_value, last_occurred_at from app.item_balances order by item_id',
    $$values
      ('f5000000-0000-4000-8000-000000000001'::uuid, 10.000000, 100.00, '2026-10-01 10:05:00+00'::timestamptz),
      ('f5000000-0000-4000-8000-000000000002'::uuid, 0.000000, 0.00, '2026-10-01 10:00:00.000001+00'::timestamptz)$$,
    '[O0] both items end right, and the watermark of the count stays behind the delivery'
  );

select
  *
from
  finish ();

rollback;
