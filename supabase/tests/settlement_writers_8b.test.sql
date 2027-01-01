begin;

select
  plan (85);

select
  set_config('app.test_clock', '2026-11-26 12:00:00+00', true);

insert into
  auth.users (id, aud, role, email)
values
  (
    '8b000000-0000-4000-8000-000000000001',
    'authenticated',
    'authenticated',
    'settlement-writers@theshark.test'
  );

insert into
  app.owner (user_id)
values
  ('8b000000-0000-4000-8000-000000000001');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"8b000000-0000-4000-8000-000000000001","role":"authenticated"}',
    true
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000002',
    'Settlement FIFO fixture',
    'seafood',
    'kg',
    'daily'
  );

select
  app.post_movements (
    '[
      {"item_id":"8b000000-0000-4000-8000-000000000002","movement_type":"purchase","occurred_at":"2026-11-20T08:00:00Z","quantity":1,"unit_cost":10}
    ]'
  );

select
  app.post_movements (
    '[
      {"item_id":"8b000000-0000-4000-8000-000000000002","movement_type":"sale","occurred_at":"2026-11-21T08:00:00Z","quantity":6}
    ]'
  );

select
  app.post_movements (
    '[
      {"item_id":"8b000000-0000-4000-8000-000000000002","movement_type":"purchase","occurred_at":"2026-11-22T08:00:00Z","quantity":5,"unit_cost":10}
    ]'
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          b.has_uncovered_deficit
        )
      from
        app.item_balances b
      where
        b.item_id = '8b000000-0000-4000-8000-000000000002'
    ),
    '[0,0,false]'::jsonb,
    'F05b FIFO control: covering 5/50 leaves zero stock and no open shortage'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            p.settlement_kind,
            p.settled_qty,
            p.provisional_value,
            p.inflow_value
          )
        )
      from
        app.deficit_settlements p
        join app.accounting_piece_keys d on d.id = p.deficit_piece_id
        join app.stock_movements sale on sale.id = d.movement_id
        and sale.is_provisional
        join app.accounting_piece_keys i on i.id = p.inflow_piece_id
        join app.stock_movements receipt on receipt.id = i.movement_id
        and receipt.movement_type = 'purchase'
      where
        p.item_id = '8b000000-0000-4000-8000-000000000002'
    ),
    '[["fifo",5,50,50]]'::jsonb,
    'F05b FIFO: zero-money cover preserves the exact deficit and receipt pair'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(e.operation, e.delta_b_total, e.delta_c_total)
        )
      from
        app.deficit_settlement_events e
        join app.deficit_settlements p on p.id = e.settlement_id
      where
        p.item_id = '8b000000-0000-4000-8000-000000000002'
    ),
    '[["create",0,0]]'::jsonb,
    'F05b FIFO: a zero-money cover emits one event with no financial delta'
  );

select
  is (
    (
      select
        jsonb_build_array(
          p.required_bucket,
          (
            select
              count(*)
            from
              app.deficit_settlement_event_deltas d
              join app.deficit_settlement_events e on e.id = d.event_id
            where
              e.settlement_id = p.id
          )
        )
      from
        app.deficit_settlements p
      where
        p.item_id = '8b000000-0000-4000-8000-000000000002'
    ),
    '["cogs",0]'::jsonb,
    'F05b FIFO: zero-money cover records cogs bucket and zero monetary event deltas'
  );

create function pg_temp.pin_time (p_instant timestamptz) returns void language plpgsql as $$
begin
  perform set_config('app.test_clock', p_instant::text, true);
  perform set_config('app.t_change_chosen', '', true);
  delete from app.accounting_window_watermark
  where window_start > app.restatement_window_start (p_instant);
end;
$$;

create function pg_temp.buy (
  p_item uuid,
  p_at timestamptz,
  p_qty numeric,
  p_price numeric
) returns uuid language sql as $$
  select app.record_purchase(jsonb_build_object(
    'request_id', gen_random_uuid(),
    'purchased_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg',
      'amount_paid', (p_qty * p_price)::text,
      'expected_base_unit', 'kg', 'expected_factor', '1'
    ))
  ));
$$;

create function pg_temp.sell (p_item uuid, p_at timestamptz, p_qty numeric) returns uuid language sql as $$
  select app.post_engine_outflows(jsonb_build_array(jsonb_build_object(
    'item_id', p_item, 'movement_type', 'sale', 'occurred_at', p_at, 'quantity', p_qty
  )));
$$;

create function pg_temp.pairs_for (p_item uuid) returns jsonb language sql as $$
  select jsonb_agg(jsonb_build_array(
    to_char(i.occurred_at at time zone 'UTC', 'YYYY-MM-DD'),
    p.settlement_kind, p.settled_qty, p.provisional_value, p.inflow_value,
    coalesce(b.posted_b, 0), coalesce(b.posted_c, 0)
  ) order by i.occurred_at, p.id)
  from app.deficit_settlements p
  join app.accounting_piece_keys i on i.id = p.inflow_piece_id
  left join app.deficit_settlement_effects b on b.settlement_id = p.id
  where p.item_id = p_item;
$$;

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000003',
    'Earlier cover',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-000000000004',
    'Reassigned cover',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-000000000005',
    'Mixed deficits',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-000000000006',
    'Opposing covers',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-000000000007',
    'Same-sign covers',
    'seafood',
    'kg',
    'daily'
  );

-- D and P1 are both mutable at the first posting. D ages and P1 stays mutable.
select
  pg_temp.pin_time ('2026-10-23 12:00:00+00');

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000003',
    '2026-09-30 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000003',
    '2026-10-01 08:00:00+00',
    6
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000003',
    '2026-10-22 08:00:00+00',
    5,
    20
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000004',
    '2026-09-30 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000004',
    '2026-10-01 08:00:00+00',
    6
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000004',
    '2026-10-22 08:00:00+00',
    5,
    20
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000005',
    '2026-09-30 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000005',
    '2026-10-01 08:00:00+00',
    6
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000006',
    '2026-09-30 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000006',
    '2026-10-01 08:00:00+00',
    11
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000006',
    '2026-10-22 08:00:00+00',
    5,
    20
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000006',
    '2026-10-15 08:00:00+00',
    5,
    5
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000007',
    '2026-09-30 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000007',
    '2026-10-01 08:00:00+00',
    11
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000007',
    '2026-10-22 08:00:00+00',
    5,
    20
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000007',
    '2026-10-15 08:00:00+00',
    5,
    15
  );

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

select
  app.replay_probe_arm (true, 'forced_full');

select
  lives_ok (
    $$select app.finish_closed_cause(gen_random_uuid(), array['8b000000-0000-4000-8000-000000000003'::uuid])$$,
    'F04b: aging the covered deficit still permits full confirmation'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000003'),
    '[["2026-10-22","fifo",5,50,100,-50,0]]'::jsonb,
    'F04b: aging D preserves B=-50 and does not create C'
  );

select
  is (
    (
      select
        count(*)
      from
        app.deficit_settlement_events e
        join app.deficit_settlements p on p.id = e.settlement_id
      where
        p.item_id = '8b000000-0000-4000-8000-000000000003'
    ),
    1::bigint,
    'F04b: confirming an unchanged covered deficit emits no event'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements m
      where
        m.item_id = '8b000000-0000-4000-8000-000000000003'
        and m.movement_type = 'closed_period'
    ),
    0::bigint,
    'F04b control: aging D while P1 remains mutable appends zero carrier rows'
  );

select
  lives_ok (
    $$select pg_temp.buy('8b000000-0000-4000-8000-000000000003', '2026-10-15 08:00:00+00', 2, 10)$$,
    'F02: earlier purchase posts and confirms when P1 has a frozen adjustment'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000003'),
    '[["2026-10-15","fifo",2,20,20,0,0],["2026-10-22","fifo",3,30,60,-50,20]]'::jsonb,
    'F02: earlier zero-money cover reduces P1 and preserves its frozen B'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            m.total_cost,
            m.settlement_locus,
            a.shift_id,
            p.carrier_shift_resolved
          )
        )
      from
        app.stock_movements m
        join app.movement_attributions a on a.movement_id = m.id
        join app.deficit_settlement_events e on e.id = m.settlement_event_id
        join app.deficit_settlements p on p.id = e.settlement_id
      where
        m.item_id = '8b000000-0000-4000-8000-000000000003'
        and m.movement_type = 'closed_period'
    ),
    '[[20,"inflow",null,true]]'::jsonb,
    'F02: +20 carrier links to the event and pins even a null containing shift'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            m.movement_type::text,
            m.quantity,
            m.total_cost,
            to_char(m.occurred_at at time zone 'UTC', 'YYYY-MM-DD'),
            m.closed_bucket,
            m.posting_bucket,
            m.cover_inflow_movement_id = p1.id,
            m.cover_deficit_movement_id = def.id
          )
        )
      from
        app.stock_movements m
        join app.stock_movements p1 on p1.item_id = m.item_id
        and p1.movement_type = 'purchase'
        and p1.occurred_at = '2026-10-22 08:00:00+00'
        join app.stock_movements def on def.item_id = m.item_id
        and def.movement_type = 'sale'
        and def.is_provisional
      where
        m.item_id = '8b000000-0000-4000-8000-000000000003'
        and m.movement_type = 'closed_period'
    ),
    '[["closed_period",0,20,"2026-10-22","cogs","cogs",true,true]]'::jsonb,
    'F02: +20 carrier preserves physical closed_period fields and exact (P1,D) endpoints'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(d.locus, d.bucket, d.delta_amount)
          order by
            e.event_no
        )
      from
        app.deficit_settlement_event_deltas d
        join app.deficit_settlement_events e on e.id = d.event_id
        join app.deficit_settlements p on p.id = e.settlement_id
      where
        p.item_id = '8b000000-0000-4000-8000-000000000003'
        and e.operation = 'update'
    ),
    '[["inflow","cogs",20]]'::jsonb,
    'F02: update event records +20 inflow cogs delta while zero-money P0 emits zero deltas'
  );

select
  is (
    (
      select
        jsonb_build_array(on_hand_qty, on_hand_value)
      from
        app.item_balances
      where
        item_id = '8b000000-0000-4000-8000-000000000003'
    ),
    '[2,40]'::jsonb,
    'F02 control: reassignment closes at 2/40'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000004',
    '2026-10-15 08:00:00+00',
    5,
    20
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000004'),
    '[["2026-10-15","fifo",5,50,100,0,-50],["2026-10-22","inactive",0,0,0,-50,50]]'::jsonb,
    'F04a: the removed cover retains frozen B and gets offsetting C at its own inflow'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            to_char(m.occurred_at at time zone 'UTC', 'YYYY-MM-DD'),
            m.quantity,
            m.total_cost,
            m.closed_bucket,
            m.settlement_locus,
            m.cover_inflow_movement_id = inf.id,
            m.cover_deficit_movement_id = def.id
          )
          order by
            m.occurred_at,
            m.id
        )
      from
        app.stock_movements m
        join app.stock_movements inf on inf.id = m.cover_inflow_movement_id
        and inf.item_id = m.item_id
        and inf.occurred_at = m.occurred_at
        join app.stock_movements def on def.id = m.cover_deficit_movement_id
        and def.item_id = m.item_id
        and def.is_provisional
      where
        m.item_id = '8b000000-0000-4000-8000-000000000004'
        and m.movement_type = 'closed_period'
    ),
    '[["2026-10-15",0,-50,"cogs","inflow",true,true],["2026-10-22",0,50,"cogs","inflow",true,true]]'::jsonb,
    'F04a: carriers post -50 at P0 and +50 at P1 with exact endpoints and inflow locus'
  );

select
  is (
    (
      select
        jsonb_build_array(on_hand_qty, on_hand_value)
      from
        app.item_balances
      where
        item_id = '8b000000-0000-4000-8000-000000000004'
    ),
    '[5,100]'::jsonb,
    'F04a control: frozen-B reassignment closes at 5/100'
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000005',
    '2026-11-11 08:00:00+00',
    2
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000005',
    '2026-11-12 08:00:00+00',
    5,
    20
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000005'),
    '[["2026-11-12","fifo",5,50,100,0,-50]]'::jsonb,
    'F05a: FIFO covers only the earlier frozen deficit, with C=-50'
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          d.qty_uncovered,
          d.value_uncovered
        )
      from
        app.item_balances b
        join app.provisional_deficits d on d.item_id = b.item_id
        and d.qty_uncovered > 0
      where
        b.item_id = '8b000000-0000-4000-8000-000000000005'
    ),
    '[-2,-20,2,20]'::jsonb,
    'F05a control: the newer deficit remains open at 2/20'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                jsonb_build_array(
                  m.total_cost,
                  to_char(m.occurred_at at time zone 'UTC', 'YYYY-MM-DD'),
                  m.closed_bucket,
                  m.cover_inflow_movement_id is not null,
                  m.cover_deficit_movement_id = d1.id
                )
              )
            from
              app.stock_movements m
              join app.stock_movements d1 on d1.item_id = m.item_id
              and d1.occurred_at = '2026-10-01 08:00:00+00'
              and d1.is_provisional
            where
              m.item_id = '8b000000-0000-4000-8000-000000000005'
              and m.movement_type = 'closed_period'
          ),
          (
            select
              count(*)
            from
              app.stock_movements d2
              join app.accounting_piece_keys k2 on k2.movement_id = d2.id
              join app.deficit_settlements p2 on p2.deficit_piece_id = k2.id
            where
              d2.item_id = '8b000000-0000-4000-8000-000000000005'
              and d2.occurred_at = '2026-11-11 08:00:00+00'
          ),
          (
            select
              count(*)
            from
              app.stock_movements d2
              join app.stock_movements adj on adj.adjusts_movement_id = d2.id
            where
              d2.item_id = '8b000000-0000-4000-8000-000000000005'
              and d2.occurred_at = '2026-11-11 08:00:00+00'
          )
        )
    ),
    '[[[-50,"2026-11-12","cogs",true,true]],0,0]'::jsonb,
    'F05a: carrier targets old D1 at P while new D2 has zero pairs and zero postings'
  );

select
  pg_temp.pin_time ('2026-12-02 12:00:00+00');

select
  lives_ok (
    $$select app.finish_closed_cause(gen_random_uuid(), array['8b000000-0000-4000-8000-000000000006'::uuid])$$,
    'F01a: opposing-sign covers permit full confirmation after both receipts age'
  );

select
  lives_ok (
    $$select app.finish_closed_cause(gen_random_uuid(), array['8b000000-0000-4000-8000-000000000007'::uuid])$$,
    'F01b: same-sign covers permit full confirmation after both receipts age'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000006'),
    '[["2026-10-15","fifo",5,50,25,25,0],["2026-10-22","fifo",5,50,100,-50,0]]'::jsonb,
    'F01a: opposing covers survive a frozen full walk with separate signed B'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000007'),
    '[["2026-10-15","fifo",5,50,75,-25,0],["2026-10-22","fifo",5,50,100,-50,0]]'::jsonb,
    'F01b: same-sign covers survive a frozen full walk with separate signed B'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(on_hand_qty, on_hand_value)
          order by
            item_id
        )
      from
        app.item_balances
      where
        item_id in (
          '8b000000-0000-4000-8000-000000000006',
          '8b000000-0000-4000-8000-000000000007'
        )
    ),
    '[[0,0],[0,0]]'::jsonb,
    'F01a/F01b control: both frozen walks end at zero'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements m
      where
        m.item_id in (
          '8b000000-0000-4000-8000-000000000006',
          '8b000000-0000-4000-8000-000000000007'
        )
        and m.movement_type = 'closed_period'
    ),
    0::bigint,
    'F01a/F01b control: neither frozen walk appends a carrier'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            m.movement_type::text,
            m.quantity,
            m.total_cost,
            to_char(m.occurred_at at time zone 'UTC', 'YYYY-MM-DD'),
            m.adjusts_movement_id = d.id,
            m.settlement_locus,
            m.posting_bucket
          )
          order by
            m.id
        )
      from
        app.stock_movements m
        join app.stock_movements d on d.id = m.adjusts_movement_id
        and d.is_provisional
      where
        m.item_id = '8b000000-0000-4000-8000-000000000006'
        and m.movement_type = 'cost_adjustment'
    ),
    '[["cost_adjustment",0,-50,"2026-10-01",true,"deficit","cogs"],["cost_adjustment",0,25,"2026-10-01",true,"deficit","cogs"]]'::jsonb,
    'F01a: physical cost adjustments preserve -50 and +25 on D with deficit locus and cogs class'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            m.movement_type::text,
            m.quantity,
            m.total_cost,
            to_char(m.occurred_at at time zone 'UTC', 'YYYY-MM-DD'),
            m.adjusts_movement_id = d.id,
            m.settlement_locus,
            m.posting_bucket
          )
          order by
            m.id
        )
      from
        app.stock_movements m
        join app.stock_movements d on d.id = m.adjusts_movement_id
        and d.is_provisional
      where
        m.item_id = '8b000000-0000-4000-8000-000000000007'
        and m.movement_type = 'cost_adjustment'
    ),
    '[["cost_adjustment",0,-50,"2026-10-01",true,"deficit","cogs"],["cost_adjustment",0,-25,"2026-10-01",true,"deficit","cogs"]]'::jsonb,
    'F01b: physical cost adjustments preserve -50 and -25 on D with deficit locus and cogs class'
  );

-- A count at zero covers a provisional sale and is later replaced as the
-- covering inflow. The original count identity remains after compensation.
select
  pg_temp.pin_time ('2027-01-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000008',
    'Removed count inflow',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-000000000009',
    'Zero-delta count',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000008',
    '2027-01-10 08:00:00+00',
    10,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000008',
    '2027-01-11 08:00:00+00',
    15
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000010',
    'Compensation member valuation',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000010',
    '2027-01-10 08:00:00+00',
    2,
    10
  );

create temporary table observed_count (id uuid);

create temporary table count_fixture_input as
select
  jsonb_build_object(
    'request_id',
    gen_random_uuid(),
    'frequency',
    'daily',
    'counted_at',
    '2027-01-13T08:00:00Z',
    'lines',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000008',
        'counted_qty',
        '0',
        'expected_base_unit',
        'kg'
      ),
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000009',
        'counted_qty',
        '0',
        'expected_base_unit',
        'kg'
      ),
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000010',
        'counted_qty',
        '2',
        'expected_base_unit',
        'kg'
      )
    )
  ) as payload;

select
  is (
    (
      select
        app.record_count (f.payload) ->> 'status'
      from
        count_fixture_input f
    ),
    'waiting_for_sync',
    'F06c setup control: count waits for consistent POS coverage'
  );

insert into
  app.pos_sync_runs (mode, status, started_at, finished_at)
select
  'recent',
  'ok',
  r.prepared_at + interval '1 second',
  r.prepared_at + interval '2 seconds'
from
  app.stock_count_requests r
  join count_fixture_input f on r.request_id = (f.payload ->> 'request_id')::uuid;

insert into
  observed_count
select
  (app.record_count (f.payload) ->> 'count_id')::uuid
from
  count_fixture_input f;

select
  isnt (
    (
      select
        c.id
      from
        observed_count c
    ),
    null::uuid,
    'F06c setup control: the same request posts after sync coverage'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(k.count_line_no, k.origin_kind, k.movement_id)
          order by
            k.count_line_no
        )
      from
        app.accounting_piece_keys k
        join observed_count c on c.id = k.count_id
    ),
    '[[1,"count_anchor",null],[2,"count_anchor",null],[3,"count_anchor",null]]'::jsonb,
    'F06c full walk: materialized and zero-delta observations both have anchor identities'
  );

select
  is (
    (
      select
        jsonb_build_array(
          p.settlement_kind,
          p.settled_qty,
          p.provisional_value,
          p.inflow_value
        )
      from
        app.deficit_settlements p
        join app.accounting_piece_keys i on i.id = p.inflow_piece_id
        join observed_count c on c.id = i.count_id
    ),
    '["fifo",5,50,50]'::jsonb,
    'F08d: the covering count owns a zero-money 5/50 pair'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000008',
    '2027-01-12 08:00:00+00',
    5,
    20
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(m.movement_type, m.quantity, m.total_cost)
        )
      from
        app.stock_count_postings s
        join app.stock_movements m on m.id = s.movement_id
        join observed_count c on c.id = s.count_id
      where
        s.posting_role = 'compensation'
    ),
    '[["count_compensation",-5,-50]]'::jsonb,
    'F06c/F08d control: a backdated purchase compensates the original count at its anchor'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000008'),
    '[["2027-01-12","fifo",5,50,100,-50,0],["2027-01-13","inactive",0,0,0,0,0]]'::jsonb,
    'F08d: the removed count pair becomes inactive and the replacement purchase owns B=-50'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            e.operation,
            e.event_no,
            e.delta_b_total,
            e.delta_c_total
          )
          order by
            e.event_no
        )
      from
        observed_count c
        join app.accounting_piece_keys i on i.count_id = c.id
        join app.deficit_settlements p on p.inflow_piece_id = i.id
        join app.deficit_settlement_events e on e.settlement_id = p.id
    ),
    '[["create",1,0,0],["remove",2,0,0]]'::jsonb,
    'F08d: removed inflow preserves historical E1 and appends E2'
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          b.has_uncovered_deficit
        )
      from
        app.item_balances b
      where
        b.item_id = '8b000000-0000-4000-8000-000000000008'
    ),
    '[0,0,false]'::jsonb,
    'F08d control: zero stock and zero open shortage after compensation'
  );

-- An initially zero-delta count receives compensation, then a value-only
-- change attaches to that compensation rather than to a settlement event.
select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000010',
    '2027-01-11 08:00:00+00',
    1,
    10
  );

select
  app.post_movements (
    '[
  {"item_id":"8b000000-0000-4000-8000-000000000010","movement_type":"purchase","occurred_at":"2027-01-11T09:00:00Z","quantity":1,"unit_cost":30},
  {"item_id":"8b000000-0000-4000-8000-000000000010","movement_type":"sale","occurred_at":"2027-01-12T08:00:00Z","quantity":1}
]'::jsonb
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            m.quantity,
            m.total_cost,
            ca.total_cost,
            ca.settlement_event_id
          )
        )
      from
        observed_count c
        join app.stock_count_postings member on member.count_id = c.id
        join app.stock_movements m on m.id = member.movement_id
        join app.stock_movements ca on ca.adjusts_movement_id = m.id
      where
        member.line_no = 3
        and member.posting_role = 'compensation'
    ),
    '[[-1,-10,-5,null]]'::jsonb,
    'F06c: the value-only base change targets the first compensation member'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.base_qty,
          h.base_total,
          h.base_adjustment_total,
          h.settlement_adjustment_total
        )
      from
        observed_count c
        join app.accounting_piece_keys k on k.count_id = c.id
        and k.count_line_no = 3
        join app.movement_value_heads h on h.piece_id = k.id
    ),
    '[-1,-15,-5,0]'::jsonb,
    'F06c: the anchor valuation head resolves compensation membership and separates base from settlement'
  );

-- F06c partial change: a backdated purchase reduces (without removing) a
-- covering count anchor, posting partial compensation and updating the pair.
insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000011',
    'Partial count anchor change',
    'seafood',
    'kg',
    'daily'
  );

select
  app.record_opening_stock (
    '2027-01-10T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000011',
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
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000011',
    '2027-01-11 08:00:00+00',
    15
  );

create temporary table partial_count_input as
select
  jsonb_build_object(
    'request_id',
    gen_random_uuid(),
    'frequency',
    'daily',
    'counted_at',
    '2027-01-13T08:00:00Z',
    'lines',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000008',
        'counted_qty',
        '0',
        'expected_base_unit',
        'kg'
      ),
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000009',
        'counted_qty',
        '0',
        'expected_base_unit',
        'kg'
      ),
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000010',
        'counted_qty',
        '2',
        'expected_base_unit',
        'kg'
      ),
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000011',
        'counted_qty',
        '0',
        'expected_base_unit',
        'kg'
      )
    )
  ) as payload;

-- Use a slightly later counted_at so the earlier count does not block forward posting.
update partial_count_input
set
  payload = jsonb_set(
    payload,
    '{counted_at}',
    '"2027-01-13T09:00:00Z"'::jsonb
  );

select
  app.record_count (f.payload)
from
  partial_count_input f;

insert into
  app.pos_sync_runs (mode, status, started_at, finished_at)
select
  'recent',
  'ok',
  r.prepared_at + interval '1 second',
  r.prepared_at + interval '2 seconds'
from
  app.stock_count_requests r
  join partial_count_input f on r.request_id = (f.payload ->> 'request_id')::uuid;

create temporary table partial_count as
select
  (app.record_count (f.payload) ->> 'count_id')::uuid as id
from
  partial_count_input f;

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000011',
    '2027-01-12 08:00:00+00',
    2,
    20
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(m.movement_type, m.quantity, m.total_cost)
        )
      from
        app.stock_count_postings s
        join app.stock_movements m on m.id = s.movement_id
        join partial_count c on c.id = s.count_id
      where
        s.line_no = 4
        and s.posting_role = 'compensation'
    ),
    '[["count_compensation",-2,10]]'::jsonb,
    'F06c partial change control: backdated 2@20 purchase raises avg to 20 and posts -2/+10 count compensation'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-000000000011'),
    '[["2027-01-12","fifo",2,20,40,-20,0],["2027-01-13","fifo",3,30,60,-30,0]]'::jsonb,
    'F06c partial change: anchor pair shrinks from 5/50 to 3/30@60 (B=-30) while purchase owns B=-20'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            e.operation,
            e.event_no,
            e.new_qty,
            e.delta_b_total,
            e.delta_c_total
          )
          order by
            e.event_no
        )
      from
        partial_count c
        join app.accounting_piece_keys i on i.count_id = c.id
        and i.count_line_no = 4
        join app.deficit_settlements p on p.inflow_piece_id = i.id
        join app.deficit_settlement_events e on e.settlement_id = p.id
    ),
    '[["create",1,5,0,0],["update",2,3,-30,0]]'::jsonb,
    'F06c partial change: anchor pair emits E1 create then E2 update with B=-30'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.base_qty,
          h.base_total,
          b.on_hand_qty,
          b.on_hand_value
        )
      from
        partial_count c
        join app.accounting_piece_keys k on k.count_id = c.id
        and k.count_line_no = 4
        join app.movement_value_heads h on h.piece_id = k.id
        join app.item_balances b on b.item_id = k.item_id
    ),
    '[3,60,0,0]'::jsonb,
    'F06c partial change: anchor head reflects net 3/60 base and closing stock is 0/0'
  );

select
  pg_temp.pin_time ('2027-02-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-00000000000a',
    'Reversed covered waste',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000a',
    '2027-02-10 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000a',
    '2027-02-10 09:00:00+00',
    1
  );

create temporary table observed_waste (id bigint);

insert into
  app.inventory_activation (
    stock_started_at,
    approved_by,
    request_id,
    opening_manifest_hash
  )
values
  (
    '2026-09-29T00:00:00Z',
    '8b000000-0000-4000-8000-000000000001',
    gen_random_uuid(),
    repeat('a', 32)
  );

insert into
  observed_waste
select
  (
    app.record_waste (
      gen_random_uuid(),
      jsonb_build_object(
        'occurred_at',
        '2027-02-11T08:00:00Z',
        'reason_code',
        'spoilage',
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'item_id',
            '8b000000-0000-4000-8000-00000000000a',
            'quantity',
            '5',
            'unit',
            'kg'
          )
        )
      )
    ) ->> 'document_id'
  )::bigint;

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000a',
    '2027-02-12 08:00:00+00',
    5,
    20
  );

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          id::text
        from
          observed_waste
      ),
      'lines',
      '[]'::jsonb
    )
  );

select
  is (
    (
      select
        jsonb_agg(jsonb_build_array(rev.quantity, rev.total_cost))
      from
        app.stock_movements rev
      where
        rev.item_id = '8b000000-0000-4000-8000-00000000000a'
        and rev.movement_type = 'waste_reversal'
    ),
    '[[5,100]]'::jsonb,
    'F08b control: the waste void appends the full physical inverse'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            s.line_no,
            s.split_kind,
            s.quantity,
            s.amount,
            e.operation,
            e.event_no,
            e.run_id = rev.accounting_run_id
          )
          order by
            s.line_no
        )
      from
        app.reversal_settlement_splits s
        join app.stock_movements rev on rev.id = s.reversal_movement_id
        left join app.deficit_settlement_events e on e.id = s.settlement_event_id
      where
        rev.item_id = '8b000000-0000-4000-8000-00000000000a'
    ),
    '[[1,"base",5,50,null,null,null],[2,"settlement_b",0,50,"remove",2,true]]'::jsonb,
    'F08b: the reversal carries the base and the E2 cancellation in its own run'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(m.total_cost, e.operation, m.settlement_locus)
        )
      from
        app.stock_movements m
        left join app.deficit_settlement_events e on e.id = m.settlement_event_id
      where
        m.item_id = '8b000000-0000-4000-8000-00000000000a'
        and m.movement_type = 'cost_adjustment'
    ),
    '[[-50,"create","deficit"]]'::jsonb,
    'F08b: E1 keeps the original adjustment with no second cost adjustment'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            d.bucket,
            d.waste_reason,
            d.report_class,
            d.locus,
            d.delta_amount
          )
        )
      from
        app.deficit_settlement_event_deltas d
        join app.deficit_settlement_events e on e.id = d.event_id
        join app.deficit_settlements p on p.id = e.settlement_id
      where
        p.item_id = '8b000000-0000-4000-8000-00000000000a'
        and e.operation = 'remove'
    ),
    '[["waste","spoilage","manual","deficit",50]]'::jsonb,
    'F08b: E2 records +50 deficit-locus delta under manual spoilage waste class'
  );

select
  throws_ok (
    $probe$
  insert into app.reversal_settlement_splits (
    reversal_movement_id, line_no, split_kind,
    settlement_id, settlement_event_id, quantity, amount, bucket
  )
  select rev.id, 3, 'settlement_b', e.settlement_id, e.id, 0, 50, 'waste'
  from app.stock_movements rev
  left join lateral (
    select e.id, e.settlement_id from app.deficit_settlement_events e
    join app.deficit_settlements p on p.id = e.settlement_id
    where p.item_id = rev.item_id and e.operation = 'create'
  ) e on true
  where rev.item_id = '8b000000-0000-4000-8000-00000000000a'
    and rev.movement_type = 'waste_reversal'
$probe$,
    '23514',
    null,
    'F08c control: an equal-value cancellation cannot reference the original E1'
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-00000000000b',
    'Own source before FIFO',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-00000000000c',
    'Frozen effective base',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000b',
    '2027-02-10 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000b',
    '2027-02-10 09:00:00+00',
    1
  );

create function pg_temp.waste_five (p_item uuid, p_at text) returns bigint language sql as $$
  select (app.record_waste(gen_random_uuid(), jsonb_build_object(
    'occurred_at',p_at, 'reason_code','spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id',p_item, 'quantity','5', 'unit','kg'))
  ))->>'document_id')::bigint;
$$;

select
  pg_temp.waste_five (
    '8b000000-0000-4000-8000-00000000000b',
    '2027-02-11T08:00:00Z'
  );

create temporary table own_return as
select
  pg_temp.waste_five (
    '8b000000-0000-4000-8000-00000000000b',
    '2027-02-12T08:00:00Z'
  ) as id;

select
  pg_temp.pin_time ('2027-04-01 12:00:00+00');

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          id::text
        from
          own_return
      ),
      'lines',
      '[]'::jsonb
    )
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            d.occurred_at::date::text,
            p.settlement_kind,
            p.settled_qty,
            p.provisional_value,
            p.inflow_value,
            e.delta_b_total,
            e.delta_c_total
          )
        )
      from
        app.deficit_settlements p
        join app.accounting_piece_keys d on d.id = p.deficit_piece_id
        join app.deficit_settlement_events e on e.settlement_id = p.id
      where
        p.item_id = '8b000000-0000-4000-8000-00000000000b'
    ),
    '[["2027-02-12","own_source",5,50,50,0,0]]'::jsonb,
    'F05b Q6: a closed return settles its own later 5/50 before the earlier FIFO deficit'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            m.occurred_at::date::text,
            d.qty_uncovered,
            d.value_uncovered
          )
        )
      from
        app.provisional_deficits d
        join app.stock_movements m on m.id = d.movement_id
      where
        d.qty_uncovered > 0
        and d.item_id = '8b000000-0000-4000-8000-00000000000b'
    ),
    '[["2027-02-11",5,50]]'::jsonb,
    'F05b Q6 control: the earlier deficit stays open at 5/50'
  );

-- The historical extra purchase and depletion leave the sale quantity
-- unchanged while repricing its existing base from 40 to 50.
select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000c',
    '2027-03-15 08:00:00+00',
    1,
    8
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000c',
    '2027-03-17 08:00:00+00',
    1
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000c',
    '2027-03-19 08:00:00+00',
    5
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000c',
    '2027-03-16 08:00:00+00',
    1,
    12
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000c',
    '2027-03-18 08:00:00+00',
    1
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000c',
    '2027-03-20 08:00:00+00',
    5,
    20
  );

select
  pg_temp.pin_time ('2027-05-01 12:00:00+00');

select
  lives_ok (
    $$select app.finish_closed_cause(gen_random_uuid(), array['8b000000-0000-4000-8000-00000000000c'::uuid])$$,
    'F06a: a frozen full walk preserves the base and settlement without counting the same adjustment twice'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(m.total_cost, ca.total_cost, ca.settlement_locus)
          order by
            ca.id
        )
      from
        app.stock_movements m
        join app.stock_movements ca on ca.adjusts_movement_id = m.id
      where
        m.item_id = '8b000000-0000-4000-8000-00000000000c'
        and m.movement_type = 'sale'
        and m.occurred_at = '2027-03-19T08:00:00Z'
    ),
    '[[-40,-10,null],[-40,-50,"deficit"]]'::jsonb,
    'F06a: physical base -40, base CA -10 and settlement CA -50 remain separate'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-00000000000c'),
    '[["2027-03-20","fifo",5,50,100,-50,0]]'::jsonb,
    'F06a: the receipt settles the full 5/50 effective deficit exactly once'
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          b.has_uncovered_deficit,
          (
            select
              count(*)
            from
              app.stock_movements m
            where
              m.item_id = b.item_id
              and m.movement_type = 'closed_period'
          )
        )
      from
        app.item_balances b
      where
        b.item_id = '8b000000-0000-4000-8000-00000000000c'
    ),
    '[0,0,false,0]'::jsonb,
    'F06a control: frozen full walk closes at 0/0 with zero carriers'
  );

select
  is (
    (
      select
        jsonb_build_array(
          probe.selected_cuts,
          (
            select
              bool_and(
                exists (
                  select
                    1
                  from
                    jsonb_array_elements(probe.processed_pieces) piece (value)
                  where
                    (piece.value ->> 'movement_id')::bigint = expected.id
                )
              )
            from
              app.stock_movements expected
            where
              expected.item_id = '8b000000-0000-4000-8000-00000000000c'
              and expected.occurred_at in (
                '2027-03-19 08:00:00+00'::timestamptz,
                '2027-03-20 08:00:00+00'::timestamptz
              )
              and expected.movement_type in ('sale', 'purchase')
          )
        )
      from
        app.replay_read_probe probe
      where
        probe.is_confirming
        and probe.override_mode = 'forced_full'
        and probe.selected_cuts @> jsonb_build_array(
          jsonb_build_object(
            'item_id',
            '8b000000-0000-4000-8000-00000000000c'::uuid
          )
        )
      order by
        probe.id desc
      limit
        1
    ),
    jsonb_build_array(
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-00000000000c'::uuid,
          'checkpoint_id',
          null,
          'cut_occurred_at',
          null,
          'max_movement_id',
          null
        )
      ),
      true
    ),
    'F06a: forced-full probe records no selected cut and visits frozen D and I'
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-00000000000d',
    'Replaced covered waste',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000d',
    '2027-04-25 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000d',
    '2027-04-25 09:00:00+00',
    1
  );

create temporary table replace_waste as
select
  pg_temp.waste_five (
    '8b000000-0000-4000-8000-00000000000d',
    '2027-04-26T08:00:00Z'
  ) as id;

select
  pg_temp.waste_five (
    '8b000000-0000-4000-8000-00000000000d',
    '2027-04-27T08:00:00Z'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000d',
    '2027-04-28 08:00:00+00',
    5,
    20
  );

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'occurred_at',
      '2027-04-26T08:00:00Z',
      'reason_code',
      'staff_meal',
      'predecessor_id',
      (
        select
          id::text
        from
          replace_waste
      ),
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-00000000000d',
          'quantity',
          '5',
          'unit',
          'kg'
        )
      )
    )
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            e.operation,
            e.delta_b_total,
            d.occurred_at::date::text
          )
          order by
            e.id
        )
      from
        app.deficit_settlement_events e
        join app.deficit_settlements pair on pair.id = e.settlement_id
        join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
      where
        pair.item_id = '8b000000-0000-4000-8000-00000000000d'
    ),
    '[["create",-50,"2027-04-26"]]'::jsonb,
    'F08a: a same-quantity reason change retains the first deficit pair (paired reclassification) and emits no pair on the later deficit'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              count(*)
            from
              app.stock_movements rev
            where
              rev.item_id = '8b000000-0000-4000-8000-00000000000d'
              and rev.movement_type = 'waste_reversal'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements pair on pair.id = e.settlement_id
            where
              pair.item_id = '8b000000-0000-4000-8000-00000000000d'
          )
        )
    ),
    '[0,1]'::jsonb,
    'F08a: a same-quantity reason change posts no waste_reversal and no second cover event (the retained deficit keeps its single cover)'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements ca
      where
        ca.item_id = '8b000000-0000-4000-8000-00000000000d'
        and ca.movement_type = 'cost_adjustment'
        and ca.adjusts_movement_id in (
          select
            m.id
          from
            app.stock_movements m
          where
            m.item_id = ca.item_id
            and m.occurred_at = '2027-04-27T08:00:00Z'
        )
    ),
    0::bigint,
    'F08a: no financial posting targets the later deficit during replacement'
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-00000000000e',
    'Raw reprices a cover',
    'fish_mixed',
    'kg',
    'daily'
  );

insert into
  app.stock_items (
    id,
    name,
    kind,
    base_unit,
    count_frequency,
    parent_item_id
  )
values
  (
    '8b000000-0000-4000-8000-00000000000f',
    'Sorted cover',
    'fish_size',
    'kg',
    'daily',
    '8b000000-0000-4000-8000-00000000000e'
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000f',
    '2027-04-04 08:00:00+00',
    1,
    10
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000000f',
    '2027-04-05 08:00:00+00',
    6
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000000e',
    '2027-04-20 08:00:00+00',
    5,
    16
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8b000000-0000-4000-8000-00000000000e',
      'occurred_at',
      '2027-04-25T08:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-00000000000f',
          'quantity',
          '5'
        )
      )
    )
  );

select
  pg_temp.pin_time ('2027-05-15 12:00:00+00');

select
  lives_ok (
    $$select pg_temp.buy('8b000000-0000-4000-8000-00000000000e', '2027-04-21 08:00:00+00',5,24)$$,
    'F04a existing-C: backdated raw purchase reprices the sorted cover after D ages'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-00000000000f'),
    '[["2027-04-25","fifo",5,50,100,-30,-20]]'::jsonb,
    'F04a existing-C: the repriced sort output has B=-30 and C=-20'
  );

select
  lives_ok (
    $$select pg_temp.buy('8b000000-0000-4000-8000-00000000000f', '2027-04-23 08:00:00+00',2,10)$$,
    'F04a existing-C: earlier purchase confirms against both previously posted loci'
  );

select
  is (
    pg_temp.pairs_for ('8b000000-0000-4000-8000-00000000000f'),
    '[["2027-04-23","fifo",2,20,20,0,0],["2027-04-25","fifo",3,30,60,-30,0]]'::jsonb,
    'F04a existing-C: the later cover removes exactly the previously posted -20 carrier'
  );

-- Check the named economic pieces, in order, in each forced-full confirmation.
select
  is (
    (
      select
        jsonb_build_array(
          probe.selected_cuts,
          (
            select
              jsonb_agg(
                (piece.value ->> 'movement_id')::bigint
                order by
                  piece.ordinal
              )
            from
              jsonb_array_elements(probe.processed_pieces) with ordinality piece (value, ordinal)
          )
        )
      from
        app.replay_read_probe probe
      where
        probe.is_confirming
        and probe.override_mode = 'forced_full'
        and probe.selected_cuts @> jsonb_build_array(jsonb_build_object('item_id', fixture.item_id))
      order by
        probe.id desc
      limit
        1
    ),
    jsonb_build_array(
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          fixture.item_id,
          'checkpoint_id',
          null,
          'cut_occurred_at',
          null,
          'max_movement_id',
          null
        )
      ),
      (
        select
          jsonb_agg(
            sm.id
            order by
              expected.ordinal
          )
        from
          (
            values
              (
                1,
                '2026-09-30 08:00:00+00'::timestamptz,
                'purchase',
                false
              ),
              (
                2,
                '2026-10-01 08:00:00+00'::timestamptz,
                'sale',
                false
              ),
              (
                3,
                '2026-10-01 08:00:00+00'::timestamptz,
                'sale',
                true
              ),
              (
                4,
                '2026-10-15 08:00:00+00'::timestamptz,
                'purchase',
                false
              ),
              (
                5,
                '2026-10-22 08:00:00+00'::timestamptz,
                'purchase',
                false
              )
          ) expected (ordinal, at, kind, provisional)
          left join app.stock_movements sm on sm.item_id = fixture.item_id
          and sm.occurred_at = expected.at
          and sm.movement_type::text = expected.kind
          and sm.is_provisional = expected.provisional
      )
    ),
    fixture.name || ': forced full visits named pieces in economic order with no selected cut'
  )
from
  (
    values
      (
        'F01a',
        '8b000000-0000-4000-8000-000000000006'::uuid
      ),
      (
        'F01b',
        '8b000000-0000-4000-8000-000000000007'::uuid
      )
  ) fixture (name, item_id);

select
  throws_ok (
    $probe$
  insert into app.reversal_settlement_splits (
    reversal_movement_id, line_no, split_kind, settlement_id,
    settlement_event_id, quantity, amount, bucket
  )
  select rev.id, 3, 'settlement_b', e.settlement_id, e.id, 0, 50, 'cogs'
  from app.stock_movements rev
  left join app.deficit_settlement_events e on e.run_id = rev.accounting_run_id and e.operation = 'remove'
  where rev.item_id = '8b000000-0000-4000-8000-00000000000a'
    and rev.movement_type = 'waste_reversal'
$probe$,
    '23514',
    null,
    'F08c: the correct E2 rejects an equal-value split in the wrong class'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.base_qty,
          h.base_total,
          h.opened_deficit_qty,
          h.opened_deficit_value,
          h.base_adjustment_total,
          h.settlement_adjustment_total
        )
      from
        app.movement_value_heads h
        join app.accounting_piece_keys k on k.id = h.piece_id
      where
        k.item_id = '8b000000-0000-4000-8000-00000000000c'
        and k.occurred_at = '2027-03-19T08:00:00Z'
    ),
    '[-5,-50,5,50,-10,-50]'::jsonb,
    'F06a: the effective base and opened deficit remain 5/50 in the valuation head'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(q.qty_uncovered, q.value_uncovered)
        )
      from
        app.open_deficit_queue q
      where
        q.item_id = '8b000000-0000-4000-8000-000000000005'
    ),
    '[[2,20]]'::jsonb,
    'F05a: the durable FIFO queue contains only the newer 2/20 deficit'
  );

-- F08c balanced +50/+50 wrong-link controls on a fresh unsplit +5/+100 reversal.
create temporary table f08c_fixture (
  rev_id bigint,
  pair_id bigint,
  e1_id bigint,
  e2_id bigint
);

do $setup_f08c$
declare
  v_item constant uuid := '8b000000-0000-4000-8000-000000000012';
  v_batch constant uuid := '8b000000-0000-4000-8000-0000000008c0';
  v_at constant timestamptz := '2027-05-10 08:00:00+00';
  v_sale bigint;
  v_buy bigint;
  v_pk_d bigint;
  v_pk_i bigint;
  v_pair bigint;
  v_run1 bigint;
  v_run2 bigint;
  v_e1 bigint;
  v_e2 bigint;
  v_rev bigint;
begin
  insert into app.stock_items (id, name, kind, base_unit, count_frequency)
  values (v_item, 'F08c balanced reversal', 'seafood', 'kg', 'daily');

  insert into app.accounting_runs (cause_id, entry_point, t_change, window_start)
  values (v_batch, 'f08c_cover', '2027-05-15 12:00:00+00', '2027-04-11 22:00:00+00')
  returning id into v_run1;

  insert into app.accounting_runs (cause_id, entry_point, t_change, window_start)
  values (v_batch, 'f08c_reverse', '2027-05-15 12:00:00+00', '2027-04-11 22:00:00+00')
  returning id into v_run2;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
  ) values (v_batch, v_item, 'sale', v_at, -5, 10, -50, true)
  returning id into v_sale;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
  ) values (v_batch, v_item, 'purchase', v_at + interval '1 hour', 5, 20, 100, false)
  returning id into v_buy;

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker, source_kind, source_id, initial_bucket
  ) values (v_item, 'movement', v_sale, v_at, 0, v_sale, 0, v_sale, 'order', 'f08c-o', 'cogs')
  returning id into v_pk_d;

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker, source_kind, source_id, initial_bucket
  ) values (v_item, 'movement', v_buy, v_at + interval '1 hour', 0, v_buy, 0, v_buy, 'purchase', 'f08c-p', 'inventory')
  returning id into v_pk_i;

  insert into app.deficit_settlements (
    item_id, deficit_piece_id, inflow_piece_id, settlement_kind, settled_qty,
    provisional_value, inflow_value, required_bucket, event_no
  ) values (v_item, v_pk_d, v_pk_i, 'inactive', 0, 0, 0, null, 2)
  returning id into v_pair;

  insert into app.deficit_settlement_events (
    settlement_id, event_no, run_id, cause_id, economic_at, posting_at, operation,
    old_kind, old_qty, old_provisional_value, old_inflow_value, old_bucket,
    new_kind, new_qty, new_provisional_value, new_inflow_value, new_bucket, delta_b_total
  ) values (
    v_pair, 1, v_run1, v_batch, v_at + interval '1 hour', v_at, 'create',
    'inactive', 0, 0, 0, null, 'fifo', 5, 50, 100, 'cogs', -50
  ) returning id into v_e1;

  insert into app.deficit_settlement_event_deltas (event_id, bucket, locus, delta_amount)
  values (v_e1, 'cogs', 'deficit', -50);

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    adjusts_movement_id, accounting_run_id, settlement_event_id, settlement_locus, posting_bucket
  ) values (
    v_batch, v_item, 'cost_adjustment', v_at, 0, 10, -50,
    v_sale, v_run1, v_e1, 'deficit', 'cogs'
  );

  insert into app.deficit_settlement_events (
    settlement_id, event_no, run_id, cause_id, economic_at, posting_at, operation,
    old_kind, old_qty, old_provisional_value, old_inflow_value, old_bucket,
    new_kind, new_qty, new_provisional_value, new_inflow_value, new_bucket, delta_b_total
  ) values (
    v_pair, 2, v_run2, v_batch, v_at + interval '1 hour', v_at, 'remove',
    'fifo', 5, 50, 100, 'cogs', 'inactive', 0, 0, 0, null, 50
  ) returning id into v_e2;

  insert into app.deficit_settlement_event_deltas (event_id, bucket, locus, delta_amount)
  values (v_e2, 'cogs', 'deficit', 50);

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    reverses_movement_id, accounting_run_id
  ) values (v_batch, v_item, 'sale_reversal', v_at, 5, 20, 100, v_sale, v_run2)
  returning id into v_rev;

  insert into f08c_fixture values (v_rev, v_pair, v_e1, v_e2);
end;
$setup_f08c$;

create function pg_temp.probe_sqlstate (p_sql text) returns text language plpgsql as $$
declare
  v_code text;
begin
  begin
    execute p_sql;
    v_code := 'OK';
    raise exception '__probe_rollback__' using errcode = 'P9999';
  exception
    when sqlstate 'P9999' then
      return v_code;
    when others then
      return sqlstate;
  end;
end;
$$;

select
  is (
    pg_temp.probe_sqlstate (
      $$insert into app.reversal_settlement_splits (
          reversal_movement_id, line_no, split_kind, settlement_id, settlement_event_id,
          quantity, amount, bucket
        )
        select f.rev_id, 1, 'base', null, null, 5, 50, 'cogs' from f08c_fixture f
        union all
        select f.rev_id, 2, 'settlement_b', f.pair_id, f.e1_id, 0, 50, 'cogs' from f08c_fixture f$$
    ),
    '23514',
    'F08c control: balanced +50/+50 split pointing at E1 instead of E2 is rejected'
  );

select
  is (
    pg_temp.probe_sqlstate (
      $$insert into app.reversal_settlement_splits (
          reversal_movement_id, line_no, split_kind, settlement_id, settlement_event_id,
          quantity, amount, bucket
        )
        select f.rev_id, 1, 'base', null, null, 5, 50, 'cogs' from f08c_fixture f
        union all
        select f.rev_id, 2, 'settlement_b', f.pair_id, f.e2_id, 0, 50, 'waste' from f08c_fixture f$$
    ),
    '23514',
    'F08c: balanced +50/+50 split pointing at valid E2 with wrong class is rejected'
  );

select
  is (
    pg_temp.probe_sqlstate (
      $$insert into app.reversal_settlement_splits (
          reversal_movement_id, line_no, split_kind, settlement_id, settlement_event_id,
          quantity, amount, bucket
        )
        select f.rev_id, 1, 'base', null, null, 5, 40, 'cogs' from f08c_fixture f
        union all
        select f.rev_id, 2, 'settlement_b', f.pair_id, f.e2_id, 0, 60, 'cogs' from f08c_fixture f$$
    ),
    '23514',
    'F08c: balanced +40/+60 split whose settlement amount disagrees with E2 delta is rejected'
  );

-- F08a via run_accounting_work and set_order_disposition: coupled retire and
-- replace of a covered order deficit in one accounting run without touching
-- the second open deficit.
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
    '8b000000-0000-4000-8000-000000000013',
    'Order retire-replace item',
    'seafood',
    'kg',
    'daily',
    0
  );

insert into
  app.costing_changes (request_id, kind, payload, result)
values
  (
    '8b000000-0000-4000-8000-0000000000c0',
    'legacy',
    '{}'::jsonb,
    '{}'::jsonb
  );

insert into
  app.item_loss_versions (
    effective_from,
    created_change_id,
    item_id,
    loss_pct
  )
select
  '2000-01-01 00:00:00+00',
  c.id,
  '8b000000-0000-4000-8000-000000000013',
  0
from
  app.costing_changes c
where
  c.request_id = '8b000000-0000-4000-8000-0000000000c0';

select
  app.record_opening_stock (
    '2027-05-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000013',
        'quantity',
        '1',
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
  app.set_pos_option_policy (
    gen_random_uuid(),
    'pos-8b',
    '["none"]'::jsonb,
    '2027-01-01T00:00:00Z',
    null,
    'none_expected',
    (
      select
        app.pos_base_schedule ('pos-8b', '["none"]'::jsonb) ->> 'token'
    ),
    'fixture: in force before the test'
  );

select
  app.set_base_packaging (
    gen_random_uuid(),
    'pos-8b',
    '["none"]'::jsonb,
    '2027-01-01T00:00:00Z',
    null,
    '{"none": true}'::jsonb,
    (
      select
        app.packaging_base_schedule ('pos-8b', '["none"]'::jsonb) ->> 'token'
    ),
    'fixture: in force before the test'
  );

select
  app.set_order_type_packaging (
    gen_random_uuid(),
    'hall',
    '2027-01-01T00:00:00Z',
    null,
    '{"none": true}'::jsonb,
    (
      select
        app.packaging_order_type_schedule ('hall') ->> 'token'
    ),
    'fixture: in force before the test'
  );

select
  app.set_pos_base_mapping (
    gen_random_uuid(),
    'pos-8b',
    '["none"]'::jsonb,
    '2027-01-01T00:00:00Z',
    null,
    jsonb_build_object(
      'stock_item_id',
      '8b000000-0000-4000-8000-000000000013',
      'quantity_per_basis',
      '1',
      'unit',
      'kg'
    ),
    (
      select
        app.pos_base_schedule ('pos-8b', '["none"]'::jsonb) ->> 'token'
    ),
    'fixture: in force before the test'
  );

insert into
  app.pos_shifts (id, opened_at, is_active, pos_update_time)
values
  (
    'shift-8b-1',
    '2027-05-02T07:00:00Z',
    false,
    '2027-05-02T07:00:00Z'
  );

insert into
  app.pos_orders (
    id,
    shift_id,
    status,
    order_type,
    ordered_at,
    subtotal,
    discount,
    tax,
    service_tax,
    delivery_fee,
    total,
    pos_update_time,
    content_hash,
    missing_from_pos
  )
values
  (
    'ord-8b-1',
    'shift-8b-1',
    'complete',
    'hall',
    '2027-05-02T08:00:00Z',
    100,
    0,
    0,
    0,
    0,
    100,
    '2027-05-02T08:00:00Z',
    rpad(md5('ord-8b-1'), 64, 'a'),
    false
  ),
  (
    'ord-8b-2',
    'shift-8b-1',
    'complete',
    'hall',
    '2027-05-03T08:00:00Z',
    100,
    0,
    0,
    0,
    0,
    100,
    '2027-05-03T08:00:00Z',
    rpad(md5('ord-8b-2'), 64, 'a'),
    false
  );

insert into
  app.pos_order_lines (
    order_id,
    line_id,
    item_id,
    item_name,
    quantity,
    weighted_qty,
    weighted_unit,
    options,
    line_total
  )
values
  (
    'ord-8b-1',
    'l1-ord-8b-1',
    'pos-8b',
    'x',
    6,
    null,
    null,
    '[]'::jsonb,
    100
  ),
  (
    'ord-8b-2',
    'l1-ord-8b-2',
    'pos-8b',
    'x',
    5,
    null,
    null,
    '[]'::jsonb,
    100
  );

select
  app.append_pos_cost_input ('ord-8b-1', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-2', null, 'sync');

do $drain_8b$
declare
  v_head jsonb;
  v_res jsonb;
  v_i integer := 0;
begin
  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 20 loop
    v_res := app.run_accounting_work (
      gen_random_uuid (),
      1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    exit when v_res ->> 'status' <> 'processed';
    v_head := v_res -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$drain_8b$;

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000013',
    '2027-05-04 08:00:00+00',
    5,
    20
  );

-- Cancel ord-8b-1 so the owner decides made (prepared_waste) via set_order_disposition.
update app.pos_orders
set
  status = 'canceled',
  version = version + 1,
  pos_update_time = pos_update_time + interval '1 minute',
  content_hash = rpad(md5('ord-8b-1-v2'), 64, 'b')
where
  id = 'ord-8b-1';

select
  app.capture_pos_order_snapshot ('ord-8b-1', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-1', null, 'sync');

do $drain_8b_cancel$
declare
  v_head jsonb := app.accounting_next_work () -> 'head';
begin
  perform app.run_accounting_work (
    gen_random_uuid (),
    1,
    v_head ->> 'order_id',
    (v_head ->> 'work_generation')::integer
  );
end;
$drain_8b_cancel$;

select
  app.set_order_disposition (
    gen_random_uuid(),
    'ord-8b-1',
    'made',
    (
      select
        ds.token
      from
        app.order_disposition_state ds
      where
        ds.order_id = 'ord-8b-1'
    ),
    'prepared before cancel',
    null
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            e.operation,
            e.delta_b_total,
            to_char(d.occurred_at at time zone 'UTC', 'YYYY-MM-DD')
          )
          order by
            e.id
        )
      from
        app.deficit_settlement_events e
        join app.deficit_settlements pair on pair.id = e.settlement_id
        join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
      where
        pair.item_id = '8b000000-0000-4000-8000-000000000013'
    ),
    '[["create",-50,"2027-05-02"]]'::jsonb,
    'F08a order re-decision: a same-quantity sale to prepared-waste reclassification retains the covered order deficit pair and emits no pair on ord-8b-2'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              count(*)
            from
              app.stock_movements rev
            where
              rev.item_id = '8b000000-0000-4000-8000-000000000013'
              and rev.movement_type = 'sale_reversal'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements pair on pair.id = e.settlement_id
            where
              pair.item_id = '8b000000-0000-4000-8000-000000000013'
          )
        )
    ),
    '[0,1]'::jsonb,
    'F08a order re-decision: a same-quantity sale to prepared-waste reclassification posts no sale_reversal and no second cover event'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements ca
      where
        ca.item_id = '8b000000-0000-4000-8000-000000000013'
        and ca.movement_type = 'cost_adjustment'
        and ca.adjusts_movement_id in (
          select
            m.id
          from
            app.stock_movements m
          where
            m.item_id = ca.item_id
            and m.occurred_at = '2027-05-03T08:00:00Z'
        )
    ),
    0::bigint,
    'F08a order re-decision: zero cost adjustments target the second open order deficit'
  );

select
  is (
    (
      select
        count(*)
      from
        app.reversal_settlement_splits s
        join app.stock_movements rev on rev.id = s.reversal_movement_id
      where
        rev.item_id = '8b000000-0000-4000-8000-000000000013'
    ),
    0::bigint,
    'F08a/F08b order re-decision: no reversal splits exist because no reversal is posted (order reversal splits stay covered by real quantity changes in 8c F16b-5b and P1-2c)'
  );

-- P3-1: forced-full replay probe assertions for F02, F04a, and F04a existing-C.
select
  is (
    (
      select
        jsonb_build_array(
          probe.is_confirming,
          probe.override_mode,
          probe.selected_cuts,
          (
            select
              jsonb_agg(
                (piece.value ->> 'movement_id')::bigint
                order by
                  piece.ordinal
              )
            from
              jsonb_array_elements(probe.processed_pieces) with ordinality piece (value, ordinal)
          )
        )
      from
        app.replay_read_probe probe
      where
        probe.is_confirming
        and probe.override_mode = 'forced_full'
        and probe.selected_cuts @> jsonb_build_array(jsonb_build_object('item_id', fixture.item_id))
      order by
        probe.id desc
      limit
        1
    ),
    jsonb_build_array(
      true,
      'forced_full',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          fixture.item_id,
          'checkpoint_id',
          null,
          'cut_occurred_at',
          null,
          'max_movement_id',
          null
        )
      ),
      (
        select
          jsonb_agg(
            sm.id
            order by
              expected.ordinal
          )
        from
          (
            values
              (
                1,
                '2026-09-30 08:00:00+00'::timestamptz,
                'purchase',
                false
              ),
              (
                2,
                '2026-10-01 08:00:00+00'::timestamptz,
                'sale',
                false
              ),
              (
                3,
                '2026-10-01 08:00:00+00'::timestamptz,
                'sale',
                true
              ),
              (
                4,
                '2026-10-15 08:00:00+00'::timestamptz,
                'purchase',
                false
              ),
              (
                5,
                '2026-10-22 08:00:00+00'::timestamptz,
                'purchase',
                false
              )
          ) expected (ordinal, at, kind, provisional)
          left join app.stock_movements sm on sm.item_id = fixture.item_id
          and sm.occurred_at = expected.at
          and sm.movement_type::text = expected.kind
          and sm.is_provisional = expected.provisional
      )
    ),
    fixture.name || ': forced full probe confirms null cut and walks named pieces including P0 and P1'
  )
from
  (
    values
      (
        'F02',
        '8b000000-0000-4000-8000-000000000003'::uuid
      ),
      (
        'F04a',
        '8b000000-0000-4000-8000-000000000004'::uuid
      )
  ) fixture (name, item_id);

select
  is (
    (
      select
        jsonb_build_array(
          probe.is_confirming,
          probe.override_mode,
          probe.selected_cuts,
          (
            select
              jsonb_agg(
                (piece.value ->> 'movement_id')::bigint
                order by
                  piece.ordinal
              )
            from
              jsonb_array_elements(probe.processed_pieces) with ordinality piece (value, ordinal)
          )
        )
      from
        app.replay_read_probe probe
      where
        probe.is_confirming
        and probe.override_mode = 'forced_full'
        and probe.selected_cuts @> '[{"item_id":"8b000000-0000-4000-8000-00000000000f"}]'::jsonb
      order by
        probe.id desc
      limit
        1
    ),
    jsonb_build_array(
      true,
      'forced_full',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-00000000000e'::uuid,
          'checkpoint_id',
          null,
          'cut_occurred_at',
          null,
          'max_movement_id',
          null
        ),
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-00000000000f'::uuid,
          'checkpoint_id',
          null,
          'cut_occurred_at',
          null,
          'max_movement_id',
          null
        )
      ),
      (
        select
          jsonb_agg(
            sm.id
            order by
              expected.ordinal
          )
        from
          (
            values
              (
                1,
                '8b000000-0000-4000-8000-00000000000f'::uuid,
                '2027-04-04 08:00:00+00'::timestamptz,
                'purchase',
                false,
                null::numeric
              ),
              (
                2,
                '8b000000-0000-4000-8000-00000000000f'::uuid,
                '2027-04-05 08:00:00+00'::timestamptz,
                'sale',
                false,
                null::numeric
              ),
              (
                3,
                '8b000000-0000-4000-8000-00000000000f'::uuid,
                '2027-04-05 08:00:00+00'::timestamptz,
                'sale',
                true,
                null::numeric
              ),
              (
                4,
                '8b000000-0000-4000-8000-00000000000e'::uuid,
                '2027-04-20 08:00:00+00'::timestamptz,
                'purchase',
                false,
                null::numeric
              ),
              (
                5,
                '8b000000-0000-4000-8000-00000000000e'::uuid,
                '2027-04-21 08:00:00+00'::timestamptz,
                'purchase',
                false,
                null::numeric
              ),
              (
                6,
                '8b000000-0000-4000-8000-00000000000f'::uuid,
                '2027-04-23 08:00:00+00'::timestamptz,
                'purchase',
                false,
                null::numeric
              ),
              (
                7,
                '8b000000-0000-4000-8000-00000000000e'::uuid,
                '2027-04-25 08:00:00+00'::timestamptz,
                'sort_out',
                false,
                null::numeric
              ),
              (
                8,
                '8b000000-0000-4000-8000-00000000000f'::uuid,
                '2027-04-25 08:00:00+00'::timestamptz,
                'sort_in',
                false,
                null::numeric
              ),
              (
                9,
                '8b000000-0000-4000-8000-00000000000f'::uuid,
                '2027-04-25 08:00:00+00'::timestamptz,
                'closed_period',
                false,
                -20::numeric
              )
          ) expected (ordinal, item_id, at, kind, provisional, cost)
          left join app.stock_movements sm on sm.item_id = expected.item_id
          and sm.occurred_at = expected.at
          and sm.movement_type::text = expected.kind
          and sm.is_provisional = expected.provisional
          and (
            expected.cost is null
            or sm.total_cost = expected.cost
          )
      )
    ),
    'F04a existing-C: forced full probe confirms null cuts for sort family and walks exact ordered pieces'
  );

-- P1-1: single trusted clock per transaction after locks; caller GUCs ignored.
insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000014',
    'P1-1 forged GUC clock fixture',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-000000000015',
    'P1-1 Cairo midnight lock wait fixture',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000014',
    '2026-10-01 08:00:00+00',
    1,
    10
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000015',
    '2026-10-01 08:00:00+00',
    1,
    10
  );

-- Pin after Cairo midnight (2026-11-16 00:00:01+02 => window_start 2026-10-13 00:00+03 = 2026-10-12 21:00:00+00),
-- while forging app.t_change / app.t_change_chosen / app.restatement_window_start to before midnight.
select
  set_config('app.test_clock', '2026-11-15 22:00:01+00', true);

select
  set_config('app.t_change_chosen', '1', true);

select
  set_config('app.t_change', '2026-11-15 21:59:59+00', true);

select
  set_config(
    'app.restatement_window_start',
    '2026-10-11 21:00:00+00',
    true
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000014',
    '2026-10-12 08:00:00+00',
    2,
    20
  );

select
  is (
    (
      select
        jsonb_build_array(
          m.movement_type::text,
          m.occurred_at,
          r.t_change,
          r.window_start
        )
      from
        app.stock_movements m
        join app.accounting_runs r on r.id = m.accounting_run_id
      where
        m.item_id = '8b000000-0000-4000-8000-000000000014'
        and m.quantity = 2
    ),
    jsonb_build_array(
      'closed_period',
      '2026-11-15 22:00:01+00'::timestamptz,
      '2026-11-15 22:00:01+00'::timestamptz,
      '2026-10-12 21:00:00+00'::timestamptz
    ),
    'P1-1: pre-set app.t_change and app.t_change_chosen GUCs are ignored by writer routing and accounting_runs'
  );

-- Clear GUCs, pin just before Cairo midnight, call assert_ledger_write_allowed()
-- (simulating acquiring the ledger lock before waiting on sync shares across Cairo midnight),
-- then advance the clock past Cairo midnight and post.
select
  set_config('app.t_change_chosen', '', true);

select
  set_config('app.t_change', '', true);

select
  set_config('app.restatement_window_start', '', true);

select
  set_config('app.test_clock', '2026-11-15 21:59:59+00', true);

select
  app.assert_ledger_write_allowed ();

select
  set_config('app.test_clock', '2026-11-15 22:00:01+00', true);

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000015',
    '2026-10-12 08:00:00+00',
    2,
    20
  );

select
  is (
    (
      select
        jsonb_build_array(
          m.movement_type::text,
          m.occurred_at,
          r.t_change,
          r.window_start
        )
      from
        app.stock_movements m
        join app.accounting_runs r on r.id = m.accounting_run_id
      where
        m.item_id = '8b000000-0000-4000-8000-000000000015'
        and m.quantity = 2
    ),
    jsonb_build_array(
      'closed_period',
      '2026-11-15 22:00:01.000001+00'::timestamptz,
      '2026-11-15 22:00:01.000001+00'::timestamptz,
      '2026-10-12 21:00:00+00'::timestamptz
    ),
    'P1-1: Cairo midnight crossing after assert_ledger_write_allowed uses one post-lock instant for writer routing and accounting_runs'
  );

-- P2-1: all 17 new 8b posting helpers revoke EXECUTE from PUBLIC, anon, authenticated, service_role, and backup_reader.
do $$
begin
  if not exists (select 1 from pg_catalog.pg_roles where rolname = 'backup_reader') then
    create role backup_reader nologin;
  end if;
end;
$$;

select
  is (
    (
      select
        count(distinct p.proname)::text || '/' || count(*) filter (
          where
            has_function_privilege(r.rol, p.oid, 'EXECUTE')
        )::text
      from
        pg_catalog.pg_proc p
        join pg_catalog.pg_namespace n on n.oid = p.pronamespace
        and n.nspname = 'app'
        cross join unnest(
          array[
            'public',
            'anon',
            'authenticated',
            'service_role',
            'backup_reader'
          ]
        ) as r (rol)
      where
        p.proname in (
          'current_accounting_posting',
          'open_accounting_posting',
          'confirm_accounting_posting',
          'capture_accounting_posting',
          'finish_accounting_posting',
          'validate_accounting_posting',
          'refresh_accounting_posting_heads',
          'settlement_slice',
          'settlement_movement_piece',
          'publish_settlement_target',
          'publish_replayed_settlements',
          'settlement_replay_has_exact_identity',
          'replay_keeps_certified_piece',
          'post_movements_with_batch',
          'retire_movement_bases',
          'post_engine_outflow_bases',
          'reconcile_cover_transfers'
        )
    ),
    '17/0',
    'P2-1: all 17 new 8b posting helpers exist and revoke EXECUTE from PUBLIC, anon, authenticated, service_role, and backup_reader'
  );

-- P1-A (case 1): same-price backdate turning an outflow provisional refreshes movement_value_heads.
select
  pg_temp.pin_time ('2027-06-05 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000016',
    'P1-A newly provisional',
    'seafood',
    'kg',
    'daily'
  );

-- The scenario jumps ahead by more than 60 days: the documented step after a
-- long break (docs/BACKUP.md).
update app.accounting_window_watermark
set
  window_start = app.restatement_window_start (app.accounting_clock_now ())
where
  app.restatement_window_start (app.accounting_clock_now ()) > window_start + interval '60 days';

select
  app.record_opening_stock (
    '2027-06-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000016',
        'quantity',
        '5',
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
    '8b000000-0000-4000-8000-000000009001'
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000016',
    '2027-06-02 08:00:00+00',
    5
  );

select
  app.record_waste (
    '8b000000-0000-4000-8000-000000009002',
    jsonb_build_object(
      'occurred_at',
      '2027-06-01T20:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-000000000016',
          'quantity',
          '5',
          'unit',
          'kg'
        )
      )
    )
  );

select
  pg_temp.pin_time ('2027-07-15 12:00:00+00');

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000016',
    '2027-07-15 08:00:00+00',
    5,
    20
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          b.has_uncovered_deficit,
          h.opened_deficit_qty,
          h.opened_deficit_value,
          (
            select
              coalesce(sum(c.total_cost), 0)
            from
              app.stock_movements c
            where
              c.item_id = '8b000000-0000-4000-8000-000000000016'
              and c.movement_type = 'closed_period'
          )
        )
      from
        app.item_balances b
        join app.stock_movements s2 on s2.item_id = b.item_id
        and s2.movement_type = 'sale'
        join app.accounting_piece_keys pk on pk.movement_id = s2.id
        join app.movement_value_heads h on h.piece_id = pk.id
      where
        b.item_id = '8b000000-0000-4000-8000-000000000016'
    ),
    '[0,0,false,5,50,-50]'::jsonb,
    'P1-A case 1: same-price backdate refreshes opened_deficit head so aged deficit settles cleanly'
  );

-- P1-A (case 2): same-price backdate eliminating a deficit clears movement_value_heads.
select
  pg_temp.pin_time ('2027-07-20 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000017',
    'P1-A eliminated deficit',
    'seafood',
    'kg',
    'daily'
  );

select
  app.record_opening_stock (
    '2027-07-16T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000017',
        'quantity',
        '1',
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
    '8b000000-0000-4000-8000-000000009003'
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000017',
    '2027-07-16 09:00:00+00',
    1
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000017',
    '2027-07-17 08:00:00+00',
    5
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000017',
    '2027-07-16 20:00:00+00',
    5,
    10
  );

select
  pg_temp.pin_time ('2027-08-30 12:00:00+00');

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000017',
    '2027-08-30 08:00:00+00',
    5,
    20
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000017',
    '2027-08-29 08:00:00+00',
    1,
    20
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          h.opened_deficit_qty,
          h.opened_deficit_value,
          (
            select
              count(*)
            from
              app.deficit_settlements ds
            where
              ds.deficit_piece_id = pk.id
          )
        )
      from
        app.item_balances b
        join app.stock_movements d on d.item_id = b.item_id
        and d.movement_type = 'sale'
        and d.occurred_at = '2027-07-17 08:00:00+00'::timestamptz
        join app.accounting_piece_keys pk on pk.movement_id = d.id
        join app.movement_value_heads h on h.piece_id = pk.id
      where
        b.item_id = '8b000000-0000-4000-8000-000000000017'
    ),
    '[6,120,0,0,0]'::jsonb,
    'P1-A case 2: same-price backdate clearing deficit refreshes head and prevents phantom carrier after aging'
  );

-- P1-B (case 1): count_anchor carrier on aged waste deficit is included by apply_closed_waste_delta.
select
  pg_temp.pin_time ('2027-09-05 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000018',
    'P1-B waste count cover',
    'seafood',
    'kg',
    'daily'
  );

create function pg_temp.post_count (p_payload jsonb) returns uuid language plpgsql as $$
declare
  v_res jsonb;
begin
  update app.pos_shifts set closed_at = opened_at + interval '1 hour' where closed_at is null;
  v_res := app.record_count (p_payload);
  if v_res ->> 'status' = 'waiting_for_sync' then
    insert into app.pos_sync_runs (mode, status, started_at, finished_at)
    select 'recent', 'ok', r.prepared_at + interval '1 second', r.prepared_at + interval '2 seconds'
    from app.stock_count_requests r
    where r.request_id = (p_payload ->> 'request_id')::uuid;
    v_res := app.record_count (p_payload);
  end if;
  return (v_res ->> 'count_id')::uuid;
end;
$$;

select
  app.record_opening_stock (
    '2027-09-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000018',
        'quantity',
        '1',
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
    '8b000000-0000-4000-8000-000000009004'
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000018',
    '2027-09-01 09:00:00+00',
    1
  );

create temp table p1b_waste_doc as
select
  (
    app.record_waste (
      '8b000000-0000-4000-8000-000000009005',
      jsonb_build_object(
        'occurred_at',
        '2027-09-02T08:00:00Z',
        'reason_code',
        'spoilage',
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'item_id',
            '8b000000-0000-4000-8000-000000000018',
            'quantity',
            '5',
            'unit',
            'kg'
          )
        )
      )
    ) ->> 'document_id'
  )::bigint as id;

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000018',
    '2027-09-03 08:00:00+00',
    3,
    20
  );

select
  pg_temp.pin_time ('2027-10-10 12:00:00+00');

select
  pg_temp.post_count (
    jsonb_build_object(
      'counted_at',
      '2027-10-10T08:00:00Z',
      'frequency',
      'daily',
      'request_id',
      '8b000000-0000-4000-8000-000000009006',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-000000000018',
          'counted_qty',
          '0',
          'expected_base_unit',
          'kg'
        )
      )
    )
  );

select
  pg_temp.pin_time ('2027-10-11 12:00:00+00');

select
  app.record_waste (
    '8b000000-0000-4000-8000-000000009007',
    jsonb_build_object(
      'predecessor_id',
      (
        select
          id::text
        from
          p1b_waste_doc
      ),
      'lines',
      '[]'::jsonb
    )
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          (
            select
              coalesce(sum(rc.amount), 0)
            from
              app.recognized_contribution rc
            where
              rc.item_id = '8b000000-0000-4000-8000-000000000018'
              and rc.source_kind = 'waste'
          )
        )
      from
        app.item_balances b
      where
        b.item_id = '8b000000-0000-4000-8000-000000000018'
    ),
    '[5,100,0]'::jsonb,
    'P1-B waste void: apply_closed_waste_delta includes count_anchor closed_period carrier linked by settlement_event_id'
  );

-- P1-B (case 2 & 3): count_anchor carrier on aged order deficits is included by seed_order_recognized and cover_transfer_value.
select
  pg_temp.pin_time ('2027-10-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-000000000019',
    'P1-B order cancel count cover',
    'seafood',
    'kg',
    'daily'
  ),
  (
    '8b000000-0000-4000-8000-00000000001a',
    'P1-B order reclass count cover',
    'seafood',
    'kg',
    'daily'
  );

create function pg_temp.map_pos_item (p_pos text, p_item uuid) returns void language plpgsql as $$
begin
  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  select '2000-01-01 00:00:00+00', c.id, p_item, 0
  from app.costing_changes c
  where c.request_id = '8b000000-0000-4000-8000-0000000000c0';

  perform app.set_pos_option_policy (
    gen_random_uuid (),
    p_pos,
    '["none"]'::jsonb,
    '2027-01-01T00:00:00Z',
    null,
    'none_expected',
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'),
    'fixture: in force before the test'
  );

  perform app.set_base_packaging (
    gen_random_uuid (),
    p_pos,
    '["none"]'::jsonb,
    '2027-01-01T00:00:00Z',
    null,
    '{"none": true}'::jsonb,
    (select app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'),
    'fixture: in force before the test'
  );

  perform app.set_pos_base_mapping (
    gen_random_uuid (),
    p_pos,
    '["none"]'::jsonb,
    '2027-01-01T00:00:00Z',
    null,
    jsonb_build_object(
      'stock_item_id', p_item,
      'quantity_per_basis', '1',
      'unit', 'kg'
    ),
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'),
    'fixture: in force before the test'
  );
end;
$$;

select
  pg_temp.map_pos_item (
    'pos-8b-p1b-cancel',
    '8b000000-0000-4000-8000-000000000019'
  );

select
  pg_temp.map_pos_item (
    'pos-8b-p1b-reclass',
    '8b000000-0000-4000-8000-00000000001a'
  );

select
  app.record_opening_stock (
    '2027-10-12T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000019',
        'quantity',
        '1',
        'unit',
        'kg',
        'unit_cost',
        '10',
        'expected_base_unit',
        'kg',
        'expected_factor',
        '1'
      ),
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-00000000001a',
        'quantity',
        '1',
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
    '8b000000-0000-4000-8000-000000009008'
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-000000000019',
    '2027-10-12 09:00:00+00',
    1
  );

select
  pg_temp.sell (
    '8b000000-0000-4000-8000-00000000001a',
    '2027-10-12 09:00:00+00',
    1
  );

insert into
  app.pos_shifts (id, opened_at, is_active, pos_update_time)
values
  (
    'shift-8b-p1b',
    '2027-10-13T07:00:00Z',
    false,
    '2027-10-13T07:00:00Z'
  );

insert into
  app.pos_orders (
    id,
    shift_id,
    status,
    order_type,
    ordered_at,
    subtotal,
    discount,
    tax,
    service_tax,
    delivery_fee,
    total,
    pos_update_time,
    content_hash,
    missing_from_pos
  )
values
  (
    'ord-8b-p1b-cancel',
    'shift-8b-p1b',
    'complete',
    'hall',
    '2027-10-13T08:00:00Z',
    100,
    0,
    0,
    0,
    0,
    100,
    '2027-10-13T08:00:00Z',
    rpad(md5('ord-8b-p1b-cancel'), 64, 'a'),
    false
  ),
  (
    'ord-8b-p1b-reclass',
    'shift-8b-p1b',
    'complete',
    'hall',
    '2027-10-13T08:05:00Z',
    100,
    0,
    0,
    0,
    0,
    100,
    '2027-10-13T08:05:00Z',
    rpad(md5('ord-8b-p1b-reclass'), 64, 'a'),
    false
  );

insert into
  app.pos_order_lines (
    order_id,
    line_id,
    item_id,
    item_name,
    quantity,
    weighted_qty,
    weighted_unit,
    options,
    line_total
  )
values
  (
    'ord-8b-p1b-cancel',
    'l1-p1b-c',
    'pos-8b-p1b-cancel',
    'x',
    5,
    null,
    null,
    '[]'::jsonb,
    100
  ),
  (
    'ord-8b-p1b-reclass',
    'l1-p1b-r',
    'pos-8b-p1b-reclass',
    'x',
    5,
    null,
    null,
    '[]'::jsonb,
    100
  );

select
  app.capture_pos_order_snapshot ('ord-8b-p1b-cancel', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-p1b-cancel', null, 'sync');

select
  app.capture_pos_order_snapshot ('ord-8b-p1b-reclass', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-p1b-reclass', null, 'sync');

do $drain_p1b_1$
declare
  v_head jsonb;
  v_i integer := 0;
begin
  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 20 loop
    perform app.run_accounting_work (
      gen_random_uuid (),
      1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$drain_p1b_1$;

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000000019',
    '2027-10-14 08:00:00+00',
    3,
    20
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000001a',
    '2027-10-14 08:00:00+00',
    3,
    20
  );

select
  pg_temp.pin_time ('2027-11-20 12:00:00+00');

select
  pg_temp.post_count (
    jsonb_build_object(
      'counted_at',
      '2027-11-20T08:00:00Z',
      'frequency',
      'daily',
      'request_id',
      '8b000000-0000-4000-8000-000000009009',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-000000000019',
          'counted_qty',
          '0',
          'expected_base_unit',
          'kg'
        ),
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-00000000001a',
          'counted_qty',
          '0',
          'expected_base_unit',
          'kg'
        )
      )
    )
  );

select
  pg_temp.pin_time ('2027-11-21 12:00:00+00');

update app.pos_orders
set
  status = 'canceled',
  version = version + 1,
  pos_update_time = '2027-11-21T08:00:00Z',
  content_hash = rpad(md5('ord-8b-p1b-cancel-2'), 64, 'b')
where
  id = 'ord-8b-p1b-cancel';

select
  app.capture_pos_order_snapshot ('ord-8b-p1b-cancel', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-p1b-cancel', null, 'sync');

update app.pos_orders
set
  status = 'canceled',
  version = version + 1,
  pos_update_time = '2027-11-21T08:05:00Z',
  content_hash = rpad(md5('ord-8b-p1b-reclass-2'), 64, 'b')
where
  id = 'ord-8b-p1b-reclass';

select
  app.capture_pos_order_snapshot ('ord-8b-p1b-reclass', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-p1b-reclass', null, 'sync');

do $drain_p1b_2$
declare
  v_head jsonb;
  v_i integer := 0;
begin
  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 20 loop
    perform app.run_accounting_work (
      gen_random_uuid (),
      1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$drain_p1b_2$;

select
  app.set_order_disposition (
    '8b000000-0000-4000-8000-00000000900a',
    'ord-8b-p1b-cancel',
    'not_made',
    (
      select
        ds.token
      from
        app.order_disposition_state ds
      where
        ds.order_id = 'ord-8b-p1b-cancel'
    ),
    'canceled before prep',
    null
  );

select
  app.set_order_disposition (
    '8b000000-0000-4000-8000-00000000900b',
    'ord-8b-p1b-reclass',
    'made',
    (
      select
        ds.token
      from
        app.order_disposition_state ds
      where
        ds.order_id = 'ord-8b-p1b-reclass'
    ),
    'prepared before cancel',
    null
  );

select
  is (
    (
      select
        jsonb_build_array(
          b.on_hand_qty,
          b.on_hand_value,
          (
            select
              coalesce(sum(rc.amount), 0)
            from
              app.recognized_contribution rc
            where
              rc.source_kind = 'order'
              and rc.source_id = 'ord-8b-p1b-cancel'
              and rc.item_id = '8b000000-0000-4000-8000-000000000019'
          )
        )
      from
        app.item_balances b
      where
        b.item_id = '8b000000-0000-4000-8000-000000000019'
    ),
    '[5,100,0]'::jsonb,
    'P1-B order cancel: seed_order_recognized includes count_anchor closed_period carrier linked by settlement_event_id'
  );

select
  pg_temp.pin_time ('2027-11-22 12:00:00+00');

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-00000000001a',
    '2027-11-22 08:00:00+00',
    1,
    30
  );

select
  is (
    (
      select
        app.cover_transfer_value (
          'ord-8b-p1b-reclass',
          '8b000000-0000-4000-8000-00000000001a',
          'cogs',
          xfer.occurred_at,
          xfer.id
        )
      from
        app.closed_period_sources src
        join app.stock_movements xfer on xfer.id = src.movement_id
      where
        src.source_kind = 'order'
        and src.source_id = 'ord-8b-p1b-reclass'
        and xfer.closed_bucket = 'cogs'
        and xfer.event_position is null
      order by
        xfer.id
      limit
        1
    ),
    100.00::numeric,
    'P1-B cover_transfer_value: includes count_anchor closed_period carrier linked by settlement_event_id'
  );

-- P2-A: run_accounting_work captures one post-lock instant across span slice and queued order even across Cairo midnight.
select
  pg_temp.pin_time ('2028-01-04 21:59:59+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    '8b000000-0000-4000-8000-00000000001b',
    'P2-A single work clock',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.map_pos_item (
    'pos-8b-p2a',
    '8b000000-0000-4000-8000-00000000001b'
  );

select
  app.record_opening_stock (
    '2027-12-01T07:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-00000000001b',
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
    '8b000000-0000-4000-8000-00000000900c'
  );

insert into
  app.pos_shifts (id, opened_at, is_active, pos_update_time)
values
  (
    'shift-8b-p2a',
    '2027-12-01T07:00:00Z',
    false,
    '2027-12-01T07:00:00Z'
  );

insert into
  app.pos_orders (
    id,
    shift_id,
    status,
    order_type,
    ordered_at,
    subtotal,
    discount,
    tax,
    service_tax,
    delivery_fee,
    total,
    pos_update_time,
    content_hash,
    missing_from_pos
  )
values
  (
    'ord-8b-p2a-inwin',
    'shift-8b-p2a',
    'complete',
    'hall',
    '2027-12-01T08:00:00Z',
    50,
    0,
    0,
    0,
    0,
    50,
    '2027-12-01T08:00:00Z',
    rpad(md5('ord-8b-p2a-inwin'), 64, 'a'),
    false
  );

insert into
  app.pos_order_lines (
    order_id,
    line_id,
    item_id,
    item_name,
    quantity,
    weighted_qty,
    weighted_unit,
    options,
    line_total
  )
values
  (
    'ord-8b-p2a-inwin',
    'l1-p2a',
    'pos-8b-p2a',
    'x',
    2,
    null,
    null,
    '[]'::jsonb,
    50
  );

select
  app.capture_pos_order_snapshot ('ord-8b-p2a-inwin', null, 'sync');

select
  app.append_pos_cost_input ('ord-8b-p2a-inwin', null, 'sync');

update app.accounting_rederive_spans
set
  completed_at = pg_catalog.clock_timestamp ()
where
  completed_at is null;

insert into
  app.costing_changes (request_id, kind, payload, result)
values
  (
    '8b000000-0000-4000-8000-00000000900d',
    'owner',
    '{}'::jsonb,
    '{}'::jsonb
  );

insert into
  app.accounting_rederive_spans (
    family,
    version_id,
    cause,
    change_id,
    effective_from,
    effective_to
  )
select
  'pos_map',
  '8b000000-0000-4000-8000-00000000900e',
  'insert',
  c.id,
  '2027-12-01T00:00:00Z',
  '2027-12-02T00:00:00Z'
from
  app.costing_changes c
where
  c.request_id = '8b000000-0000-4000-8000-00000000900d';

create function pg_temp.p2a_cross_midnight () returns trigger language plpgsql as $$
begin
  if new.order_id = 'ord-8b-p2a-inwin' and new.cause = 'config_span' then
    perform set_config('app.test_clock', '2028-01-04 22:00:01+00', true);
  end if;
  return new;
end;
$$;

create trigger trg_p2a_cross_midnight
after insert on app.accounting_work_events for each row
execute function pg_temp.p2a_cross_midnight ();

do $run_p2a$
declare
  v_head jsonb;
begin
  v_head := app.accounting_next_work () -> 'head';
  perform app.run_accounting_work (
    gen_random_uuid (),
    1,
    v_head ->> 'order_id',
    (v_head ->> 'work_generation')::integer
  );
end;
$run_p2a$;

drop trigger trg_p2a_cross_midnight on app.accounting_work_events;

select
  is (
    (
      select
        jsonb_build_array(
          sm.movement_type::text,
          r.t_change,
          r.window_start,
          (
            select
              count(*)
            from
              app.accounting_runs sp
            where
              sp.entry_point = 'post_accumulated_closed_span'
              and sp.t_change >= '2028-01-04 21:59:59+00'::timestamptz
          )
        )
      from
        app.stock_movements sm
        join app.accounting_runs r on r.id = sm.accounting_run_id
      where
        sm.item_id = '8b000000-0000-4000-8000-00000000001b'
        and sm.quantity < 0
    ),
    jsonb_build_array(
      'sale',
      '2028-01-04 21:59:59.000001+00'::timestamptz,
      '2027-11-30 22:00:00+00'::timestamptz,
      0
    ),
    'P2-A: run_accounting_work uses one post-lock instant across span slice and queued order even across Cairo midnight and emits no empty span run'
  );

select
  *
from
  finish ();

rollback;
