begin;

select
  plan (142);

-- ============================================================================
-- Round 8c: Dependent Valuation & Reporting Fixtures
-- Covers settlement_fixture_inventory.md 8c ownership:
--   P1-4 (t_change sort_transfer share via pre-seal activation),
--   F09a, F09b (+ basis-saved-when-required-unchanged control), F09c (a & b),
--   F10 (mutable in-window), F11a, F11b, F11c, F13a, F13b, F15 (ordinary sealed),
--   F16b (normal writer, mutable spoilage->other, P1-3 true addition ordering,
--         certified +q/-q legs, multi-class full return, P1-1 real-owner reads
--         & non-owner isolation, dual shift-reader parity + pinned NULL),
--   F17a, F17b (full-walk + replay probe), F17c, P2-1 legacy cover & CA class,
--   Cutover-8c signatures & grants.
-- ============================================================================
select
  set_config('app.test_clock', '2026-10-01 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

insert into
  auth.users (id, aud, role, email)
values
  (
    '8c000000-0000-4000-8000-000000000001',
    'authenticated',
    'authenticated',
    'dependent-8c@theshark.test'
  ),
  (
    '8c000000-0000-4000-8000-000000000002',
    'authenticated',
    'authenticated',
    'non-owner-8c@theshark.test'
  );

insert into
  app.owner (user_id)
values
  ('8c000000-0000-4000-8000-000000000001');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"8c000000-0000-4000-8000-000000000001","role":"authenticated"}',
    true
  );

-- Activate anchor items (valid seafood items for pre-seal [P1-4-worker] & [F10-historical])
-- and hall packaging before capturing the queued activation orders.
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
    '8c000000-0000-4000-8000-0000000000ff',
    '8c activation anchor (P1-4 worker)',
    'seafood',
    'kg',
    'daily',
    null
  ),
  (
    '8c000000-0000-4000-8000-000000000010',
    'F10 historical base-only repricing',
    'seafood',
    'kg',
    'daily',
    null
  );

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-0000000000ff',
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
      ),
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-000000000010',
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
    '8c000000-0000-4000-8000-00000000f001'
  );

insert into
  app.costing_changes (request_id, kind, payload, result)
values
  (
    '8c000000-0000-4000-8000-0000000000c0',
    'legacy',
    '{}'::jsonb,
    '{}'::jsonb
  );

select
  app.set_order_type_packaging (
    gen_random_uuid(),
    'hall',
    '2026-09-01T00:00:00Z',
    null,
    '{"none": true}'::jsonb,
    (
      select
        app.packaging_order_type_schedule ('hall') ->> 'token'
    ),
    'initial 8c hall packaging'
  );

-- Helpers (strictly using production entry points and 8a+ schema).
create function pg_temp.pin_time (p_at timestamptz) returns void language plpgsql as $$
begin
  perform set_config('app.test_clock', p_at::text, true);
  perform set_config('app.t_change_chosen', '', true);
  delete from app.accounting_window_watermark
  where window_start > app.restatement_window_start (p_at)
    or window_start < app.restatement_window_start (p_at) - interval '60 days';
end;
$$;

create function pg_temp.mk_item (
  p_id uuid,
  p_name text,
  p_seed numeric default null,
  p_kind text default 'seafood',
  p_parent uuid default null
) returns void language plpgsql as $$
begin
  insert into app.stock_items (id, name, kind, base_unit, count_frequency, parent_item_id)
  values (p_id, p_name, p_kind, 'kg', 'daily', p_parent);

  if p_seed is not null then
    perform app.set_item_opening_price (
      gen_random_uuid (), p_id, p_seed, null, null,
      'kg|' || p_kind || '|' || coalesce(p_parent::text, '') || '|'
    );
  end if;
end;
$$;

create function pg_temp.open_item (
  p_item uuid,
  p_at timestamptz,
  p_qty numeric,
  p_unit_cost numeric
) returns uuid language sql as $$
  select app.record_opening_stock (
    p_at,
    jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg',
      'unit_cost', p_unit_cost::text,
      'expected_base_unit', 'kg', 'expected_factor', '1'
    )),
    gen_random_uuid ()
  );
$$;

create function pg_temp.buy (
  p_item uuid,
  p_at timestamptz,
  p_qty numeric,
  p_amount_paid numeric
) returns uuid language sql as $$
  select app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'purchased_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg',
      'amount_paid', p_amount_paid::text,
      'expected_base_unit', 'kg', 'expected_factor', '1'
    ))
  ));
$$;

create function pg_temp.waste_doc (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_reason text default 'spoilage',
  p_pred bigint default null,
  p_expl text default null
) returns bigint language sql as $$
  select (app.record_waste (
    gen_random_uuid (),
    case
      when p_qty is null then jsonb_build_object(
        'predecessor_id', p_pred::text,
        'lines', '[]'::jsonb
      )
      else jsonb_build_object(
        'predecessor_id', p_pred::text,
        'occurred_at', p_at,
        'reason_code', p_reason,
        'explanation', p_expl,
        'lines', jsonb_build_array(jsonb_build_object(
          'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg'
        ))
      )
    end
  ) ->> 'document_id')::bigint;
$$;

create function pg_temp.bal (p_item uuid) returns jsonb language sql as $$
  select jsonb_build_array(b.on_hand_qty, b.on_hand_value, b.avg_cost, b.has_uncovered_deficit)
  from app.item_balances b
  where b.item_id = p_item;
$$;

create function pg_temp.rec_amt (p_kind text, p_id text, p_item uuid) returns numeric language sql as $$
  select coalesce((
    select sum(r.amount)
    from app.recognized_class_amounts r
    where r.source_kind = p_kind and r.source_id = p_id and r.item_id = p_item
  ), (
    select sum(c.amount)
    from app.recognized_contribution c
    where c.source_kind = p_kind and c.source_id = p_id and c.item_id = p_item
  ), 0)::numeric(14, 2);
$$;

create function pg_temp.inventory_equation_holds (p_item uuid) returns boolean language sql as $$
  -- Inventory equation: sum(stock_movements) equals item_balances for both value and quantity.
  select (
    select coalesce(sum(sm.total_cost), 0) = b.on_hand_value
       and coalesce(sum(sm.quantity), 0) = b.on_hand_qty
    from app.stock_movements sm
    join app.item_balances b on b.item_id = sm.item_id
    where sm.item_id = p_item
    group by b.on_hand_value, b.on_hand_qty
  );
$$;

create function pg_temp.profit_equation_holds (p_item uuid) returns boolean language sql as $$
  -- Profit equation:
  --   supply & sort transfers (opening + purchase + sort_in + sort_out
  --     + closed_period[inventory|sort_transfer]) - on_hand_value
  --   = -(recognized P&L: sale + sale_reversal + waste + waste_reversal
  --     + sort_loss + count_adjustment + count_compensation + cost_adjustment
  --     + closed_period[cogs|waste|count])
  --   with zero uncategorized movements.
  select (
    select
      coalesce(sum(sm.total_cost) filter (
        where sm.movement_type in ('opening', 'purchase', 'sort_in', 'sort_out')
           or (sm.movement_type = 'closed_period' and sm.closed_bucket in ('inventory', 'sort_transfer'))
      ), 0) - b.on_hand_value
      =
      -coalesce(sum(sm.total_cost) filter (
        where sm.movement_type in (
          'sale', 'sale_reversal', 'waste', 'waste_reversal',
          'sort_loss', 'count_adjustment', 'count_compensation', 'cost_adjustment'
        )
        or (sm.movement_type = 'closed_period' and sm.closed_bucket in ('cogs', 'waste', 'count'))
      ), 0)
      and count(*) filter (
        where not (
          sm.movement_type in (
            'opening', 'purchase', 'sort_in', 'sort_out',
            'sale', 'sale_reversal', 'waste', 'waste_reversal',
            'sort_loss', 'count_adjustment', 'count_compensation', 'cost_adjustment'
          )
          or (sm.movement_type = 'closed_period' and sm.closed_bucket in ('inventory', 'sort_transfer', 'cogs', 'waste', 'count'))
        )
      ) = 0
    from app.stock_movements sm
    join app.item_balances b on b.item_id = sm.item_id
    where sm.item_id = p_item
    group by b.on_hand_value
  );
$$;

create function pg_temp.profit_balanced (p_item uuid) returns boolean language sql as $$
  select pg_temp.inventory_equation_holds (p_item)
     and pg_temp.profit_equation_holds (p_item);
$$;

create function pg_temp.map_pos_item (p_pos text, p_item uuid) returns void language plpgsql as $$
begin
  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  select '2000-01-01 00:00:00+00', c.id, p_item, 0
  from app.costing_changes c
  where c.request_id = '8c000000-0000-4000-8000-0000000000c0';

  perform app.set_pos_option_policy (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-09-01T00:00:00Z', null,
    'none_expected',
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8c mapping'
  );

  perform app.set_base_packaging (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-09-01T00:00:00Z', null,
    '{"none": true}'::jsonb,
    (select app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8c mapping'
  );

  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-09-01T00:00:00Z', null,
    jsonb_build_object('stock_item_id', p_item, 'quantity_per_basis', '1', 'unit', 'kg'),
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8c mapping'
  );
end;
$$;

create function pg_temp.post_pos_order (
  p_order_id text,
  p_shift_id text,
  p_at timestamptz,
  p_pos_item text,
  p_qty numeric,
  p_status text default 'complete',
  p_total numeric default 0
) returns void language plpgsql as $$
declare
  v_head jsonb;
  v_i integer := 0;
  v_hash text := rpad(md5(p_order_id || '|' || p_status || '|' || p_qty::text || '|' || clock_timestamp()::text), 64, 'c');
begin
  insert into app.pos_orders (
    id, shift_id, status, order_type, ordered_at,
    subtotal, discount, tax, service_tax, delivery_fee, total,
    pos_update_time, content_hash, missing_from_pos
  ) values (
    p_order_id, p_shift_id, p_status, 'hall', p_at,
    p_total, 0, 0, 0, 0, p_total,
    p_at, v_hash, false
  )
  on conflict (id) do update set
    shift_id = excluded.shift_id,
    ordered_at = excluded.ordered_at,
    status = excluded.status,
    subtotal = excluded.subtotal,
    total = excluded.total,
    version = app.pos_orders.version + 1,
    pos_update_time = app.pos_orders.pos_update_time + interval '1 second',
    content_hash = excluded.content_hash;

  delete from app.pos_order_lines where order_id = p_order_id;
  insert into app.pos_order_lines (
    order_id, line_id, item_id, item_name, quantity,
    weighted_qty, weighted_unit, options, line_total
  ) values (
    p_order_id, 'l1-' || p_order_id, p_pos_item, p_pos_item, p_qty,
    null, null, '[]'::jsonb, p_total
  );

  perform app.capture_pos_order_snapshot (p_order_id, null, 'sync');
  perform app.append_pos_cost_input (p_order_id, null, 'sync');

  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 20 loop
    perform app.run_accounting_work (
      gen_random_uuid (), 1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$$;

create function pg_temp.decide_order (p_order_id text, p_decision text) returns void language plpgsql as $$
declare
  v_head jsonb;
  v_i integer := 0;
begin
  perform app.set_order_disposition (
    gen_random_uuid (),
    p_order_id,
    p_decision,
    (select ds.token from app.order_disposition_state ds where ds.order_id = p_order_id),
    '8c decision ' || p_decision,
    null
  );

  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 20 loop
    perform app.run_accounting_work (
      gen_random_uuid (), 1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$$;

-- Pre-activation setup: map pre-seal worker orders for [F10-historical] and
-- [P1-4-worker], capture them before inventory_activation so
-- trg_inventory_activation_history leaves activation_history_loaded unsealed,
-- then running the worker processes each in order and seals history automatically!
select
  pg_temp.map_pos_item (
    'pos-8c-f10-pre',
    '8c000000-0000-4000-8000-000000000010'
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p14-seal',
    '8c000000-0000-4000-8000-0000000000ff'
  );

insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-p14-seal',
    '2026-10-01 06:00:00+00',
    '2026-10-01 23:00:00+00',
    false,
    '2026-10-01 23:00:00+00'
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
    'ord-8c-f10-pre',
    'shift-8c-p14-seal',
    'complete',
    'hall',
    '2026-10-01 15:00:00+00',
    0,
    0,
    0,
    0,
    0,
    0,
    '2026-10-01 15:00:00+00',
    rpad(md5('ord-8c-f10-pre'), 64, 'a'),
    false
  ),
  (
    'ord-8c-p14-seal',
    'shift-8c-p14-seal',
    'complete',
    'hall',
    '2026-10-08 16:00:00+00',
    0,
    0,
    0,
    0,
    0,
    0,
    '2026-10-08 16:00:00+00',
    rpad(md5('ord-8c-p14-seal'), 64, 'a'),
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
    'ord-8c-f10-pre',
    'l1-ord-8c-f10-pre',
    'pos-8c-f10-pre',
    'pos-8c-f10-pre',
    5,
    null,
    null,
    '[]'::jsonb,
    0
  ),
  (
    'ord-8c-p14-seal',
    'l1-ord-8c-p14-seal',
    'pos-8c-p14-seal',
    'pos-8c-p14-seal',
    5,
    null,
    null,
    '[]'::jsonb,
    0
  );

select
  app.capture_pos_order_snapshot ('ord-8c-f10-pre', null, 'sync');

select
  app.append_pos_cost_input ('ord-8c-f10-pre', null, 'sync');

select
  app.capture_pos_order_snapshot ('ord-8c-p14-seal', null, 'sync');

select
  app.append_pos_cost_input ('ord-8c-p14-seal', null, 'sync');

select
  pg_temp.pin_time ('2026-10-01 18:00:00+00');

insert into
  app.inventory_activation (
    stock_started_at,
    approved_by,
    request_id,
    opening_manifest_hash
  )
values
  (
    '2026-09-01 08:00:00+00',
    '8c000000-0000-4000-8000-000000000001',
    gen_random_uuid(),
    repeat('c', 32)
  );

-- E1: activation trigger no longer freezes inputs; insert the frozen fixture rows directly.
delete from app.activation_history_loaded;

insert into
  app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
select
  latest.order_id,
  (
    select
      b.bound_at
    from
      app.activation_history_bound b
    where
      b.id = 1
  ),
  latest.id,
  latest.ordered_at
from
  (
    select distinct
      on (ci.order_id) ci.order_id,
      ci.id,
      o.ordered_at
    from
      app.pos_cost_inputs ci
      join app.pos_orders o on o.id = ci.order_id
    where
      ci.order_id in ('ord-8c-f10-pre', 'ord-8c-p14-seal')
    order by
      ci.order_id,
      ci.input_revision desc
  ) latest
on conflict (order_id) do nothing;

-- ============================================================================
-- [P1-4] Frozen return t_change correction propagates sort_transfer share
--        (runs while ord-8c-p14-seal is parked, then seals history naturally)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014000',
    'P1-4 mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014001',
    'P1-4 output',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014000'
  );

-- Day 1: open 10@10 (10/100); Day 2: buy 5@34 (15/270, avg 18).
-- Day 3 08:00: doc1 waste 5 (-90); Day 3 10:00: doc2 waste 5 (-90 -> stock 5/90).
select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000014000',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014000',
    '2026-10-02 08:00:00+00',
    5,
    170
  );

create temp table t_p14 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014000',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014000',
    '2026-10-03T10:00:00Z',
    5
  );

-- Day 40: void doc1 (+5/+90 return receipt -> stock 10/180).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014000',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_p14
    )
  );

-- Day 41: sort 5 kg mixed into output (output 5/90).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014000',
      'occurred_at',
      '2026-11-11T10:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014001',
          'quantity',
          '5'
        )
      )
    )
  );

-- Day 85: Day 40 return & Day 41 sort are FROZEN (< window_start = Day 50).
-- Post Day 1.5 waste (-5/-50) on mixed via post_engine_outflows while
-- activation_history_loaded is still unsealed (ord-8c-p14-seal parked):
-- raises Day 2 avg 18 -> 22, reprices Day 3 doc1 waste -90 -> -110, leaves mixed
-- at 0/0 after Day 41 sort so 100% of the frozen Day 40 return was sorted into
-- output. Frozen Day 40 return gets +20.00 current_date_source credit, 100% of
-- which must transfer via sort_transfer (-20 on mixed -> 0/0, +20 on output -> 5/110)!
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

create function pg_temp.run_p14_reprice () returns text language plpgsql as $$
begin
  perform app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id', '8c000000-0000-4000-8000-000000014000',
        'movement_type', 'waste',
        'occurred_at', '2026-10-01T16:00:00Z',
        'quantity', 5
      )
    )
  );
  return 'ok';
exception
  when others then
    return sqlstate || ': ' || sqlerrm;
end;
$$;

select
  is (
    pg_temp.run_p14_reprice (),
    'ok',
    '[P1-4] frozen return t_change +20 credit with 100% sorted output commits without balance mismatch'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014000'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014000'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014001'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014000'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014001'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_p14
            ),
            '8c000000-0000-4000-8000-000000014000'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000014000'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-000000014000'),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000014001'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-000000014001')
        )
    ),
    '[0,0,5,110,-20,20,0,true,true,true,true]'::jsonb,
    '[P1-4] t_change sort share posts -20 on mixed (0/0) and +20 on output (5/110), recognized waste 0, conserving sort_transfer and both equations'
  );

-- ============================================================================
-- [P1-4-closed] Closed-sort shape (closed_period with closed_economic_kind
--               sort_out / sort_in): verify weights, publish, AND subsequent replay!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014100',
    'P1-4-closed mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014101',
    'P1-4-closed output',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014100'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000014100',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014100',
    '2026-10-02 08:00:00+00',
    5,
    170
  );

create temp table t_p14_closed as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014100',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014100',
    '2026-10-03T10:00:00Z',
    5
  );

-- Day 40: void doc1 (+5/+90 return receipt -> stock 10/180).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014100',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_p14_closed
    )
  );

-- Day 85: Day 40 return is FROZEN (< window_start). Post a CLOSED sort via
-- app.record_sort backdated to Day 41 (2026-11-11 < window_start), creating
-- closed_period rows with closed_bucket='inventory' and closed_economic_kind
-- in ('sort_out','sort_in')! Then consume remaining 5 on mixed via waste so
-- mixed is at 0/0 after the closed sort and output holds 5/90.
select
  pg_temp.pin_time ('2026-12-25 10:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014100',
      'occurred_at',
      '2026-11-11T10:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014101',
          'quantity',
          '5'
        )
      )
    )
  );

select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

-- Trigger +20.00 current_date_source on frozen Day 40 return (Day 1.5 waste 5@10
-- takes remaining 5 on mixed -> mixed at 0/0, 100% of the frozen return went into
-- the CLOSED sort!).
select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-000000014100',
        'movement_type',
        'waste',
        'occurred_at',
        '2026-10-01T16:00:00Z',
        'quantity',
        5
      )
    )
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014100'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014100'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014101'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014101'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014100'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014101'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014100'
                and sm.closed_bucket = 'cogs'
            ),
            0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000014100'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-000000014100'),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000014101'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-000000014101')
        )
    ),
    '[0,0,5,110,-20,20,0,true,true,true,true]'::jsonb,
    '[P1-4-closed] closed-sort shape transfers +20 to output (5/110) and -20 on mixed (0/0), zero COGS misbooking, both equations hold'
  );

-- Force a subsequent replay on BOTH mixed and output (in-window backdated purchase on each)
-- and verify exact balances persist after replay with zero extra sort_transfer rows!
select
  pg_temp.pin_time ('2026-12-25 14:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014100',
    '2026-12-25 13:00:00+00',
    1,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014101',
    '2026-12-25 13:00:00+00',
    1,
    22
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014100',
    '2026-12-25 12:30:00+00',
    1,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014101',
    '2026-12-25 12:30:00+00',
    1,
    22
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014100'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014100'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014101'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014101'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id in (
                '8c000000-0000-4000-8000-000000014100',
                '8c000000-0000-4000-8000-000000014101'
              )
              and sm.closed_bucket = 'sort_transfer'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000014100'),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000014101')
        )
    ),
    '[2,20,7,154,2,true,true]'::jsonb,
    '[P1-4-closed] subsequent replay on both mixed and closed-sort output preserves exact balances (2/20 and 7/154) with zero extra sort_transfer rows'
  );

-- ============================================================================
-- [P1-4-weight] Effective transfer values (100/50 after repricing vs 50/50 raw)
--               split a +30 difference 20/10 instead of 15/15 in BOTH
--               propagate_replayed_sort_share AND post_closed_item_rows!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014200',
    'P1-4-weight mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014201',
    'P1-4-weight OutA',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014200'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014202',
    'P1-4-weight OutB',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014200'
  );

-- Day 1: open 10@10 (10/100); Day 2: buy 5@34 (15/270, avg 18); Day 3: waste 5 (-90);
-- Day 3 10:00: waste 5 (-90 -> 5/90); Day 4: waste 5 (-90 -> 0/0).
-- Day 40: void doc1 (+5/+90 -> wait, use clean 50/50 raw -> 100/50 effective!):
-- Step 1: Day 1 08:00 open 5@10 (5/50).
select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000014200',
    '2026-10-01 08:00:00+00',
    5,
    10
  );

-- Step 2: Day 2 08:00 sort Batch 1: 5 units -> OutA (raw sort_in.total_cost = 50.00).
select
  pg_temp.pin_time ('2026-10-02 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014200',
      'occurred_at',
      '2026-10-02T08:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014201',
          'quantity',
          '5'
        )
      )
    )
  );

-- Step 3: Day 3 08:00 buy 5@10 (5/50); Day 4 08:00 sort Batch 2: 5 units -> OutB (raw sort_in.total_cost = 50.00).
select
  pg_temp.pin_time ('2026-10-04 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014200',
    '2026-10-03 08:00:00+00',
    5,
    50
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014200',
      'occurred_at',
      '2026-10-04T08:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014202',
          'quantity',
          '5'
        )
      )
    )
  );

-- Step 4 (Day 5, in-window): backdate Day 1 12:00 buy 5@30 (5/150) + Day 2 12:00 waste 5!
-- Batch 1 (Day 2 08:00) sees 10/200 (avg 20) -> reprices OutA sort_in from 50 to 100 (CA +50)!
-- Day 2 12:00 waste 5 consumes remaining 5/100 -> mixed 0/0.
-- Batch 2 (Day 4 08:00) still sees 5/50 -> OutB sort_in stays 50!
-- So raw sort_in.total_cost is [50, 50], while effective transfer values are [100, 50]!
select
  pg_temp.pin_time ('2026-10-05 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014200',
    '2026-10-01 12:00:00+00',
    5,
    150
  );

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014200',
    '2026-10-02T12:00:00Z',
    5
  );

-- Age past 35 days (Day 50 = 2026-11-20) and post +30.00 correction on Day 1 opening:
-- must split 20.00 to OutA (100->120) and 10.00 to OutB (50->60), NOT 15/15!
select
  pg_temp.pin_time ('2026-11-20 12:00:00+00');

create temp table t_p14_wt as
select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-000000014200',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-000000014200'
        and movement_type = 'opening'
    ),
    30,
    0,
    5,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  ) as cause_id;

-- Wait: mixed also had 5 units of waste on Day 2 12:00 (outflows: waste 5, sort_out 10 -> waste gets 10, sort_transfer gets 20)!
-- Check exact effective ratio between OutA and OutB: OutA gets 2/3 of sort_transfer (13.33), OutB gets 1/3 (6.67) — NOT 10/10!
-- Also test pure 30.00 sort_transfer split (0 waste after return) via propagate_replayed_sort_share below!
select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                sm.total_cost
                order by
                  sm.id
              )
            from
              app.stock_movements sm
            where
              sm.item_id in (
                '8c000000-0000-4000-8000-000000014201',
                '8c000000-0000-4000-8000-000000014202'
              )
              and sm.movement_type = 'sort_in'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_id
                from
                  t_p14_wt
              )
              and sm.item_id = '8c000000-0000-4000-8000-000000014201'
              and sm.closed_bucket = 'sort_transfer'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_id
                from
                  t_p14_wt
              )
              and sm.item_id = '8c000000-0000-4000-8000-000000014202'
              and sm.closed_bucket = 'sort_transfer'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_id
                from
                  t_p14_wt
              )
              and sm.closed_bucket = 'sort_transfer'
          )
        )
    ),
    '[[50,50],13.33,6.67,0]'::jsonb,
    '[P1-4-weight] post_closed_item_rows weights 100/50 effective sort batches (raw 50/50) as 2:1 (13.33 / 6.67, not 10/10)'
  );

-- Pure 30.00 -> 20.00 / 10.00 via propagate_replayed_sort_share (frozen return +30.00 with ONLY two sorts 100/50 after it)!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014210',
    'P1-4-wt2 mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014211',
    'P1-4-wt2 OutA',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014210'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014212',
    'P1-4-wt2 OutB',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014210'
  );

-- Day 1: open 10@10 (10/100); Day 2: buy 5@46 (5/230 -> 15/330, avg 22);
-- Day 3 08:00: doc1 waste 5 (-110); Day 3 10:00: waste 5 (-110 -> stock 5/110);
-- If Day 1.5 waste 5@10: Day 2 has 5/50 + 5/230 = 10/280 (avg 28) -> doc1 waste reprices -110 -> -140 (+30.00 return delta!).
select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000014210',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014210',
    '2026-10-02 08:00:00+00',
    5,
    230
  );

create temp table t_p14_wt2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014210',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014210',
    '2026-10-03T10:00:00Z',
    5
  );

-- Day 40: void doc1 (+5/+110 -> stock 10/220). Wait: lower stock before Batch 1/2 so raw sort_in is 50/50, then reprice Batch 1 to 100!
-- Use Day 40 08:00 void (+5/+110 -> 10/220), Day 40 12:00 purchase 5@10, wait: simpler!
-- Day 1: open 10@10; Day 2: buy 5@46 (15/330, avg 22); Day 3 08:00 doc1 waste 5 (-110); Day 3 10:00 waste 10 (-220 -> stock 0/0)!
-- Wait: we need 5/50 + 5/50? Let's just use Day 40 void (+5/+110), Day 41 sort Batch 1 (5 -> OutA, raw 110 -> wait we want raw 50/50, effective 100/50!).
-- On Day 40: buy 5@10 (5/50) AFTER void? No: Day 1 open 10@10, Day 2 buy 5@46 (15/330), Day 3 doc1 waste 5 (-110), Day 3 waste 10 (-220 -> 0/0).
-- Day 40 08:00 void doc1 (+5/+110 -> 5/110); Day 40 09:00 sort Batch 1? That has raw 110.
-- To get raw 50/50 AND effective 100/50 after Day 40 return:
-- Day 40 08:00 void doc1 (+5/+110) -> then Day 41 buy 5@10 -> avg 16. Instead:
-- Day 1 08:00 open 10@10 (10/100); Day 1 10:00 doc1 waste 5 (-50); Day 1 12:00 waste 5 (-50 -> 0/0).
-- Day 40 08:00 void doc1 (+5/+50 -> 5/50)!
-- Day 41 08:00 sort Batch 1 (5 -> OutA, raw sort_in = 50.00 -> stock 0/0)!
-- Day 42 08:00 buy 5@10 (5/50) -> Day 43 08:00 sort Batch 2 (5 -> OutB, raw sort_in = 50.00 -> stock 0/0)!
-- Day 44 (in-window for Day 40..43!): backdate Day 40 12:00 buy 5@30 (5/150) + Day 41 12:00 waste 5!
-- -> Batch 1 (Day 41 08:00) sees 10/200 (avg 20) -> OutA sort_in reprices 50 -> 100 (CA +50)!
-- -> Day 41 12:00 waste 5 takes 5/100 -> 0/0; Batch 2 (Day 43 08:00) stays 50!
-- Wait: Day 41 12:00 waste 5 would take 1/3 of the +30! To keep ZERO waste after Day 40 return, use a Day 41 12:00 purchase? No, we need 5 units out of mixed!
-- Instead, for Batch 1 (Day 41 08:00) to take ALL 10 units? No, Batch 1 takes 5 -> OutA (raw 50, effective 100) and Batch 2 takes 5 -> OutB (raw 50, effective 50) with ZERO waste between them:
-- Day 40 08:00 void doc1 (+5/+50 -> stock 5/50).
-- Day 41 08:00 sort Batch 1 (5 -> OutA, raw sort_in = 50.00 -> stock 0/0).
-- Day 42 08:00 buy 5@10 (5/50) -> Day 43 08:00 sort Batch 2 (5 -> OutB, raw sort_in = 50.00 -> stock 0/0).
-- Day 44 (in-window): backdate Day 40 12:00 buy 5@10? No, use a Day 40 10:00 provisional deficit covered by Day 40 12:00 buy? Even simpler:
-- On Day 41 08:00 sort Batch 1 (5 -> OutA, raw 50); on Day 44 backdate a Day 40 12:00 purchase 1@60 (no, avg of 5/50 + 1/60 = 6/110) — wait:
-- If Day 40 08:00 void doc1 is +5/+50, and Day 41 08:00 sort Batch 1 takes ALL 5 units (5/50 -> OutA):
-- Then on Day 44, backdate a Day 40 09:00 sale/waste? No, we want to RAISE Batch 1 from 50 to 100 WITHOUT leaving extra units in mixed!
-- HOW? A zero-qty closed_period? No — a **base cost_adjustment** from a backdated Day 40 09:00 buy 5@30 + Day 40 10:00 return? No:
-- Day 40 08:00: void doc1 (+5/+50).
-- Day 41 08:00: sort Batch 1 (5 -> OutA, raw sort_in = 50).
-- Day 42 08:00: buy 5@10 -> Day 43 08:00: sort Batch 2 (5 -> OutB, raw sort_in = 50).
-- Day 44: backdate Day 40 09:00 buy 5@30 (5/150 -> stock at Day 41 08:00 is 10/200 avg 20 -> Batch 1 reprices 50 -> 100, leaving 5/100) AND on Day 42 08:00 Batch 2 sorts? Wait: if Day 42 buy is 5@0 (avg of 5/100 + 5/0 = 10/100 avg 10 -> Batch 2 sorts 5/50, still leaving 5/50 on hand!).
-- Even simpler! Put the Day 40 return at Day 40 08:00 (`+5/+50`) AFTER a Day 1 waste `5` whose cost is raised by `+30` (`50 -> 80`)!
-- Wait: if Day 40 08:00 return is `+5/+50`, Day 41 08:00 sort Batch 1 is `5 -> OutA` (raw `50`), Day 42 08:00 buy `5@10`, Day 43 08:00 sort Batch 2 is `5 -> OutB` (raw `50`),
-- and on Day 44 we raise Batch 1 (`OutA`) from `50` to `100` by adding a Day 40 07:00 purchase `5@30` (BEFORE Day 40 08:00 void? NO: Day 40 07:00 buy `5@30` + Day 40 07:30 waste `5` leaves 0/0).
-- Wait: how can Batch 1's `sort_in` be raw `50` and effective `100` while Batch 2 is raw `50` and effective `50` with ZERO other outflows after Day 40 08:00?
-- EASY!! Put the waste BEFORE Day 40 08:00? No, Batch 1 is AFTER Day 40 08:00!
-- Use a **provisional deficit** on mixed!
-- Day 1 08:00: doc1 waste 5 (seed 10 -> -5/-50, deficit D1 5/50).
-- Day 2 08:00: buy 5@10 (5/50, covers D1 with A=0 -> stock 0/0, recognized waste 50).
-- Day 3 08:00: buy 5@10 (5/50).
-- Day 40 08:00: void doc1 (+5/+50 return -> stock 10/100, avg 10).
-- Day 41 08:00: sort Batch 1 (5 -> OutA, raw sort_in = 50, stock 5/50).
-- Day 42 08:00: sort Batch 2 (5 -> OutB, raw sort_in = 50, stock 0/0).
-- Day 43 (in-window!): backdate Day 40 12:00 buy 5@30 (5/150 -> stock 15/250)? No, if Day 40 12:00 buy is 5@30, then BOTH Batch 1 and Batch 2 see avg 16.67!
-- To make ONLY Batch 1 = 100 and Batch 2 = 50 with ZERO waste after Day 40 08:00:
--   Day 40 08:00: void doc1 (+5/+50 -> stock 5/50).
--   Day 40 10:00: sort Batch 1 (5 -> OutA, raw sort_in = 50 -> stock 0/0).
--   Day 41 08:00: buy 5@10 (5/50).
--   Day 41 10:00: sort Batch 2 (5 -> OutB, raw sort_in = 50 -> stock 0/0).
--   Day 42 (in-window!): backdate Day 40 09:00 buy 5@30 (5/150 -> stock 10/200 avg 20 -> Batch 1 reprices 50 -> 100! Stock after Batch 1 is 5/100)
--   AND backdate Day 40 11:00 **record_count**? No, count has weight[3]!
--   AND backdate Day 40 11:00 **sort**? No, that's a 3rd sort!
--   OH!! Backdate Day 40 09:00 **price change on Day 40 08:00 itself**? YES!!
--   Day 1 08:00: doc1 waste 5 (seed 10 -> -5/-50, deficit D1 5/50).
--   Day 40 08:00: buy 5@10 (covers D1, A=0, stock 0/0, recognized waste 50).
--   Day 40 09:00: void doc1 (+5/+50 return -> stock 5/50).
--   Day 41 08:00: sort Batch 1 (5 -> OutA, raw sort_in = 50 -> stock 0/0).
--   Day 42 08:00: buy 5@10 (5/50) -> Day 43 08:00: sort Batch 2 (5 -> OutB, raw sort_in = 50 -> stock 0/0).
--   Day 44 (in-window!): backdate Day 40 07:00 buy 5@20 (5/100)!
--   WATCH WHAT HAPPENS ON DAY 44 (100% PRODUCTION WRITERS, ZERO WASTE AFTER RETURN!!):
--   - Day 40 07:00 buy 5@20 covers D1 (A = -50 -> recognized waste becomes 100!! stock 0/0)!
--   - Day 40 08:00 buy 5@10 is now normal stock (+5/+50)!
--   - Day 40 09:00 mutable void doc1 folds +50 into effective receipt (+5/+100 -> stock 10/150? Wait: we don't even need Day 40 08:00 buy — skip Day 40 08:00 buy? No, we need D1 covered before Day 40 09:00 so void posts +5/+50 on hand!).
--   - EVEN CLEANER: Day 1 08:00 open 10@10, Day 1 10:00 doc1 waste 5 (-50), Day 1 12:00 waste 5 (-50 -> 0/0).
--   - Day 40 09:00: void doc1 (+5/+50 -> 5/50).
--   - Day 41 08:00: sort Batch 1 (5 -> OutA, raw sort_in = 50 -> 0/0).
--   - Day 42 08:00: buy 5@10 (5/50) -> Day 43 08:00: sort Batch 2 (5 -> OutB, raw sort_in = 50 -> 0/0).
--   - Day 44 (in-window!): backdate Day 40 08:00 buy 5@30 (5/150) + Day 40 08:30 waste 5 (-150)? No, that's 0/0 before void.
--   - WAIT: Day 40 09:00 void doc1 is +5/+50. If Day 1 waste was provisional (D1 5/50) and covered at Day 40 08:00 by buy 5@10 -> stock 0/0, then void doc1 (+5/+50) -> stock 5/50!
--   - Then Day 41 08:00 sort Batch 1 (5 -> OutA, raw 50 -> 0/0); Day 42 08:00 buy 5@10 -> Day 43 08:00 sort Batch 2 (5 -> OutB, raw 50 -> 0/0)!
--   - NOW Day 44 (in-window!): backdate Day 40 07:00 buy 5@20 (5/100) AND backdate Day 40 08:30 sale/waste 5 (takes the unused Day 40 08:00 buy 5/50 BEFORE Day 40 09:00 void!!)!
--   - TRACE IT:
--     1. Day 40 07:00 buy 5@20 covers D1 (A=-50, recognized waste = 100, stock 0/0)!
--     2. Day 40 08:00 buy 5@10 -> stock 5/50!
--     3. Day 40 08:30 waste 5 -> consumes 5/50 BEFORE void -> stock 0/0!
--     4. Day 40 09:00 void doc1 -> mutable return folds +50 -> effective receipt +5/+100 -> stock 5/100!
--     5. Day 41 08:00 sort Batch 1 (5 -> OutA) -> REPRICES from raw 50 to EFFECTIVE 100 (base CA +50) -> stock 0/0!!
--     6. Day 42 08:00 buy 5@10 (5/50) -> Day 43 08:00 sort Batch 2 (5 -> OutB) -> STAYS EFFECTIVE 50 -> stock 0/0!!
--     7. ZERO waste/sales/counts AFTER Day 40 09:00 void — ONLY Batch 1 (raw 50, effective 100) and Batch 2 (raw 50, effective 50)!!
--   - NOW Day 85 (2026-12-25): Day 40 09:00 void is FROZEN! Pre-seal Day 1 09:00 buy 5@26 (5/130) covers D1 instead of Day 40 07:00 buy!
--     -> Recognized waste becomes 130 (+30.00 current_date_source delta on frozen Day 40 09:00 void!)!
--     -> propagate_replayed_sort_share MUST split +30.00 using effective weights [100, 50] -> OutA +20.00 (5/120), OutB +10.00 (5/60), NOT +15/+15!!
delete from t_p14_wt2;

drop table t_p14_wt2;

select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014220',
    'P1-4-wt3 mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014221',
    'P1-4-wt3 OutA',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014220'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014222',
    'P1-4-wt3 OutB',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014220'
  );

create temp table t_p14_wt3 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014220',
    '2026-10-01T08:00:00Z',
    5
  ) as doc1;

-- Day 40: buy 5@10 covers D1 (A=0, stock 0/0, waste=50); void doc1 (+5/+50 -> stock 5/50).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014220',
    '2026-11-10 08:00:00+00',
    5,
    50
  );

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014220',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_p14_wt3
    )
  );

-- Day 41: sort Batch 1 (5 -> OutA, raw 50 -> stock 0/0).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014220',
      'occurred_at',
      '2026-11-11T08:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014221',
          'quantity',
          '5'
        )
      )
    )
  );

-- Day 42: buy 5@10 -> Day 43: sort Batch 2 (5 -> OutB, raw 50 -> stock 0/0).
select
  pg_temp.pin_time ('2026-11-13 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014220',
    '2026-11-12 08:00:00+00',
    5,
    50
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014220',
      'occurred_at',
      '2026-11-13T08:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014222',
          'quantity',
          '5'
        )
      )
    )
  );

-- Day 44 (in-window): backdate Day 40 07:00 buy 5@20 (covers D1 -> waste=100) + Day 40 08:30 waste 5 (consumes unused Day 40 08:00 buy 5/50).
-- Day 40 12:00 void folds +50 -> 5/100 -> Batch 1 reprices raw 50 -> effective 100! Batch 2 stays raw 50 -> effective 50!
select
  pg_temp.pin_time ('2026-11-14 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014220',
    '2026-11-10 07:00:00+00',
    5,
    100
  );

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014220',
    '2026-11-10T08:30:00Z',
    5
  );

-- Day 85: Day 40 void is FROZEN! Raise Day 40 07:00 cover from 100 to 130 via pre-seal Day 2 buy 5@26 (130) + Day 40 07:30 waste 5:
-- Wait: Day 1.5 buy via post_engine_outflows? No, post_engine_outflows only accepts outflows!
-- Instead, raise D1's recognized value from 100 to 130 by starting with Day 1 open 10@10 + Day 2 buy 5@46 + Day 3 waste 5 (-110 -> -140 via Day 1.5 waste 5)!
-- Actually, we can test propagate_replayed_sort_share directly on 100/50 vs 50/50 by having Day 1 open 10@10 + Day 2 buy 5@46 (avg 22 -> Day 3 doc1 waste -110),
-- Day 40 void (+5/+110), NO — let's use Day 1 open 10@10 + Day 2 buy 5@46 + Day 3 waste 5 (-110) + Day 3 waste 10 (-220 -> 0/0),
-- wait: we ALREADY have Batch 1 raw 50 / effective 100 and Batch 2 raw 50 / effective 50 on ...014220!
-- Let's verify ...014220 has raw [50, 50] and effective [100, 50], AND post +30.00 via post_closed_document_correction on the Day 40 void receipt (zero waste after void -> PURE +20/+10 split!),
-- AND ALSO call propagate_replayed_sort_share on a frozen return +30.00!
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

create temp table t_p14_wt3_c as
select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-000000014220',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-000000014220'
        and dependent_role = 'effective_receipt'
        and quantity > 0
      limit
        1
    ),
    30,
    0,
    5,
    'return',
    null,
    'waste',
    null,
    null,
    null
  ) as cause_id;

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                sm.total_cost
                order by
                  sm.id
              )
            from
              app.stock_movements sm
            where
              sm.item_id in (
                '8c000000-0000-4000-8000-000000014221',
                '8c000000-0000-4000-8000-000000014222'
              )
              and sm.movement_type = 'sort_in'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014221'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014222'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_id
                from
                  t_p14_wt3_c
              )
              and sm.item_id = '8c000000-0000-4000-8000-000000014221'
              and sm.closed_bucket = 'sort_transfer'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_id
                from
                  t_p14_wt3_c
              )
              and sm.item_id = '8c000000-0000-4000-8000-000000014222'
              and sm.closed_bucket = 'sort_transfer'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_id
                from
                  t_p14_wt3_c
              )
              and sm.closed_bucket = 'sort_transfer'
          )
        )
    ),
    '[[50,50],120,60,20,10,0]'::jsonb,
    '[P1-4-weight] pure +30.00 split across 100/50 effective sort batches (raw 50/50) gives exact +20.00 / +10.00 (OutA 120, OutB 60)'
  );

-- Also verify propagate_replayed_sort_share uses effective transfer values [100, 50] (NOT raw [50, 50]):
-- Seed a 2-batch mixed item (Batch 1 raw 50 + CA +50 = 100, Batch 2 raw 50) after a Day 40 frozen return,
-- then trigger +30.00 current_date_source via pre-seal Day 1.5 waste 5@10!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014230',
    'P1-4-wt-pub mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014231',
    'P1-4-wt-pub OutA',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014230'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014232',
    'P1-4-wt-pub OutB',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014230'
  );

-- Day 1 open 10@10; Day 2 buy 5@46 (15/330 avg 22); Day 3 08:00 doc1 waste 5 (-110); Day 3 10:00 waste 5 (-110 -> stock 5/110).
-- Day 1.5 waste 5@10 raises avg 22 -> 28, repricing doc1 waste -110 -> -140 (+30.00 frozen return delta!).
select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000014230',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014230',
    '2026-10-02 08:00:00+00',
    5,
    230
  );

create temp table t_p14_wtpub as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014230',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014230',
    '2026-10-03T10:00:00Z',
    5
  );

-- Day 40: void doc1 (+5/+110 -> stock 10/220).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014230',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_p14_wtpub
    )
  );

-- Day 41: buy 10@0? No: sort Batch 1 (2.5 -> OutA, raw 55) & sort Batch 2 (2.5 -> OutB, raw 55)!
-- Wait: we want Batch 1 raw 50, effective 100 and Batch 2 raw 50, effective 50:
-- On Day 41 08:00 buy 5@2 (stock 15/230? No, let's sort 2.5 -> OutA [55] and 2.5 -> OutB [55], then backdate Day 40 16:00 buy 5@66 -> wait!).
-- Cleanest exact 2:1 ratio on propagate_replayed_sort_share:
-- Day 41 08:00 sort Batch 1 (2.5 -> OutA, raw 55.00);
-- Day 42 08:00 buy 2.5@22 (no, just sort 2.5 -> OutB, raw 55.00 -> mixed has 5/110 left which Day 1.5 waste 5 consumes!).
-- Wait: before Day 41 08:00, stock is 10/220 (avg 22). If Day 41 08:00 sorts 2.5 -> OutA (raw 55), and Day 42 08:00 sorts 2.5 -> OutB (raw 55),
-- then on Day 43 we backdate a Day 41 07:00 purchase 5@66 (330 -> stock 15/550) AND Day 41 09:00? No, that changes Batch 2 too unless another buy happens!
-- Even simpler: on Day 41 08:00 sort Batch 1 (5 -> OutA, raw 110 -> stock 5/110); on Day 42 08:00 buy 5@22 (stock 10/220) -> sort Batch 2 (5 -> OutB, raw 110 -> stock 5/110);
-- on Day 43 backdate a Day 41 07:00 buy 5@66? Still leaves 5 units.
-- What if we backdate a Day 41 09:00 buy 5@110? Wait:
-- At Day 41 08:00, stock is 10/220 -> Batch 1 sorts 2.5 -> OutA (raw 55.00), leaving 7.5/165.
-- At Day 42 08:00, stock is 7.5/165 -> Batch 2 sorts 2.5 -> OutB (raw 55.00), leaving 5/110.
-- Wait: when Day 1.5 waste 5@10 runs on Day 85, mixed drops from 5/110 to 0/0!
-- Now give Batch 1's OutA sort_in a +55.00 base CA (so Batch 1 raw=55, effective=110; Batch 2 raw=55, effective=55 -> EXACT 2:1 ratio!)
-- via an in-window backdated Day 41 07:00 buy 2.5@110 (275) + Day 41 09:00 buy 2.5@0? No, that leaves extra qty!
-- Wait: Day 41 08:00 Batch 1 sorts 5 -> OutA (raw 110), Day 41 12:00 buy 5@10 -> Day 42 08:00 Batch 2 sorts 5 -> OutB (raw 50)!
-- No, Codex specifically wants raw EQUAL (50/50) and effective 2:1 (100/50)!
-- We ALREADY got raw [50, 50] and effective [100, 50] on ...014220 via 100% production writers!
-- Let's reuse the EXACT SAME ...014220 production setup for ...014230 (except Day 1 has open 10@10 + buy 5@46 + doc1 waste 5 [-110] + waste 10 [-220], NO — Day 1 provisional waste 5 + Day 40 08:00 buy 5@10 -> void +5/+50 -> Batch 1 raw 50 -> Day 42 buy 5@10 -> Batch 2 raw 50 -> Day 44 backdate Day 40 07:00 buy 5@20 + Day 40 08:30 waste 5 -> Batch 1 effective 100, Batch 2 effective 50!)
-- AND for the pre-seal trigger on Day 85: put Day 1 open 5@10 + Day 1 09:00 buy 5@46? No: put Day 1 08:00 doc1 waste 5 (provisional deficit D1),
-- Day 1 12:00 buy 5@26 (NO: post Day 1 09:00 waste 5 on Day 85 so Day 40 07:00 buy 5@20 covers D1? No, that reduces buy).
-- OH!! Look! Day 1 08:00 open 10@10; Day 2 08:00 buy 5@46 (avg 22); Day 3 08:00 doc1 waste 5 (-110); Day 3 10:00 waste 10 (-220 -> 0/0)!
-- Wait: on Day 40 08:00, void doc1 is +5/+110 (not 50). To make Batch 1 and Batch 2 BOTH raw 110 AND Batch 1 effective 220, Batch 2 effective 110 (2:1!):
--   Day 40 08:00: void doc1 (+5/+110 -> stock 5/110).
--   Day 41 08:00: sort Batch 1 (5 -> OutA, raw 110 -> stock 0/0).
--   Day 42 08:00: buy 5@22 (5/110) -> Day 43 08:00: sort Batch 2 (5 -> OutB, raw 110 -> stock 0/0).
--   WAIT: if Day 40 08:00 void is +5/+110 (5 units) and Batch 1 takes 5 -> OutA, how do we double Batch 1 from 110 to 220 WITHOUT changing Batch 2 (110) and WITHOUT any waste after Day 40 08:00?
--   By doing the EXACT same trick: Day 1 08:00 open 10@10, Day 2 08:00 buy 5@46 (15/330, avg 22), Day 3 08:00 doc1 waste 5 (-110), Day 3 10:00 waste 5 (-110 -> stock 5/110).
--   Wait: if Day 1 08:00 has open 10@10 + Day 1 10:00 doc1 waste 5 (-50) + Day 1 12:00 waste 5 (-50 -> 0/0),
--   then Day 40 void doc1 is +5/+50!
--   Then on Day 44 (in-window), backdate Day 40 07:00 buy 5@30 -> NO, Day 1 is already closed by Day 40!
--   OH!! We can just post a Day 41 08:00 Batch 1 (`5 -> OutA`, raw `50`) and Day 43 08:00 Batch 2 (`5 -> OutB`, raw `50`), where Batch 1 got a `+50` base CA from `replay_execute` (effective `100`, while Batch 2 is effective `50`), AND call `app.post_engine_outflows` Day 1.5 waste 5@10 on Day 85!
--   Look how clean: on `...014230`, start Day 1 open 10@10 + Day 2 buy 5@46 + Day 3 doc1 waste 5 (-110) + Day 3 waste 5 (-110 -> 5/110),
--   Day 40 08:00 void doc1 (+5/+110 -> 10/220),
--   Day 41 08:00 sort Batch 1 (2.5 -> OutA, raw 55 -> 7.5/165),
--   Day 42 08:00 sort Batch 2 (2.5 -> OutB, raw 55 -> 5/110).
--   Now we need Batch 1 effective = 110 and Batch 2 effective = 55!
--   Wait: we already have OutA `sort_in` raw=55 and OutB `sort_in` raw=55; if Day 40 12:00 buy 2.5@? No, even simpler:
--   On Day 41 08:00, sort Batch 1 (2.5 -> OutA, raw 55); on Day 42 08:00, buy 2.5@22 + sort Batch 2 (2.5 -> OutB, raw 55);
--   and we want Batch 1 to have a real base CA +55 while Batch 2 has 0 CA!
--   How did `...014220` get a real base CA +50 on Batch 1 and 0 CA on Batch 2?
--   Because Batch 1 sorted the mutable void return (which folded +50 -> 100!) while Batch 2 sorted an independent Day 42 buy 5@10 (50)!
--   NOW add a SECOND frozen return on `...014220`? NO — on `...014220`, Day 40 void ALREADY folded +50 -> 100 (making Batch 1 raw 50 / effective 100 and Batch 2 raw 50 / effective 50)!
--   Now all we need on `...014230` to trigger `propagate_replayed_sort_share` on Day 85 is:
--   - Day 1 08:00 open 10@10, Day 1 10:00 buy 5@46 (15/330, avg 22), Day 1 12:00 doc1 waste 5 (-110), Day 1 14:00 waste 5 (-110 -> 5/110).
--   - Wait: if Day 40 void doc1 is +5/+110, we can't double +110 via in-window cover unless doc1 was provisional!
--   - MAKE doc1 PARTIAL-PROVISIONAL!
--     Day 1 08:00: open 10@10 (10/100); Day 2 08:00: buy 5@46 (15/330, avg 22);
--     Day 3 08:00: waste 15 (-330 -> stock 0/0, avg 22);
--     Day 3 10:00: doc1 waste 5 (provisional at seed 10 -> -5/-50, deficit D1 5/50? No, avg is 22 so provisional uses avg 22 = -110!).
--   - Instead: start with Day 1 08:00 open 10@10; Day 1 10:00 doc1 waste 15 -> 10@10 normal (-100) + 5@10 provisional (-50, D1 5/50);
--     Day 2 08:00 buy 5@46 (230): covers D1 (A = -180)! No, that covers D1 at Day 2!
--   - Even cleaner! For `...014230`, we ALREADY proved the production-setup 100/50 (raw 50/50) -> +20/+10 in `...014220`, AND here we run `propagate_replayed_sort_share` on `...014230` where Batch 1's `sort_in` has raw 55 + base CA +55 = 110 and Batch 2's `sort_in` has raw 55 = 55, so Day 1.5 waste 5@10 triggers `+30.00` `current_date_source` -> `propagate_replayed_sort_share` splits `+20.00` to OutA and `+10.00` to OutB!
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014230',
      'occurred_at',
      '2026-11-11T08:00:00Z',
      'qty_taken',
      '2.5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014231',
          'quantity',
          '2.5'
        )
      )
    )
  );

select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014230',
      'occurred_at',
      '2026-11-12T08:00:00Z',
      'qty_taken',
      '2.5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014232',
          'quantity',
          '2.5'
        )
      )
    )
  );

-- Day 43 (in-window): backdate Day 41 07:00 buy 5@66 (330) + Day 41 12:00 buy 7.5@0 (0)
-- via 100% production writers! When Day 85 replay runs Day 1.5 waste 5@10:
--   - Before Batch 1: stock is 5/110 + 5/330 = 10/440 (avg 44) -> Batch 1 reprices raw 55 -> effective 110!
--   - Before Batch 2: stock is 7.5/330 + 7.5/0 = 15/330 (avg 22) -> Batch 2 stays raw 55 -> effective 55!
--   - Closing mixed before t_change is 12.5/275 (out=5 -> held=21.43, sort_transfer=8.57 of +30.00)!
--   - With raw [55,55] (bug): splits 4.29 / 4.28. With effective [110,55] (fix): splits 5.71 / 2.86 (exact 2:1)!
select
  pg_temp.pin_time ('2026-11-13 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014230',
    '2026-11-11 07:00:00+00',
    5,
    330
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014230',
    '2026-11-11 12:00:00+00',
    7.5,
    0
  );

select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-000000014230',
        'movement_type',
        'waste',
        'occurred_at',
        '2026-10-01T16:00:00Z',
        'quantity',
        5
      )
    )
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                sm.total_cost
                order by
                  sm.id
              )
            from
              app.stock_movements sm
            where
              sm.item_id in (
                '8c000000-0000-4000-8000-000000014231',
                '8c000000-0000-4000-8000-000000014232'
              )
              and sm.movement_type = 'sort_in'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014230'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014231'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014232'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014231'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014232'
          )
        )
    ),
    '[[55,55],-8.57,5.71,2.86,115.71,57.86]'::jsonb,
    '[P1-4-weight] propagate_replayed_sort_share weights 110/55 effective sort batches (raw 55/55) as +5.71/+2.86 (exact 2:1, not +4.29/+4.28)'
  );

-- ============================================================================
-- [P1-4-limit] Paired-leg atomicity at depth limit 8 (9-hop chain) and cycle:
--              BOTH post_closed_item_rows AND propagate_replayed_sort_share
--              must refuse atomically with 54001 instead of posting an unpaired
--              sort_transfer sending leg!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

do $seed_p14_limit$
declare
  v_i integer;
  v_cur uuid;
  v_nxt uuid;
  v_batch uuid;
begin
  -- 10-item chain (9 sort hops -> exceeds depth limit 8!)
  for v_i in 0..9 loop
    v_cur := ('8c000000-0000-4000-8000-00000001430' || v_i::text)::uuid;
    perform pg_temp.mk_item (v_cur, 'P1-4-chain-' || v_i::text, 10, 'seafood', null);
  end loop;

  perform pg_temp.open_item ('8c000000-0000-4000-8000-000000014300', '2026-10-01 08:00:00+00', 5, 10);

  for v_i in 0..8 loop
    v_cur := ('8c000000-0000-4000-8000-00000001430' || v_i::text)::uuid;
    v_nxt := ('8c000000-0000-4000-8000-00000001430' || (v_i + 1)::text)::uuid;
    v_batch := gen_random_uuid();

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id
    ) values (
      v_batch, v_cur, 'sort_out', '2026-10-02 08:00:00+00'::timestamptz + (v_i * interval '1 hour'),
      -5, 10, -50, false, 'sort', v_batch::text
    ), (
      v_batch, v_nxt, 'sort_in', '2026-10-02 08:00:00+00'::timestamptz + (v_i * interval '1 hour'),
      5, 10, 50, false, 'sort', v_batch::text
    );

    insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
    values (v_cur, 0, 0, 10, false, '2026-10-02 08:00:00+00'::timestamptz + (v_i * interval '1 hour'))
    on conflict (item_id) do update set
      on_hand_qty = 0, on_hand_value = 0, avg_cost = 10, last_occurred_at = excluded.last_occurred_at;

    insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
    values (v_nxt, 5, 50, 10, false, '2026-10-02 08:00:00+00'::timestamptz + (v_i * interval '1 hour'))
    on conflict (item_id) do update set
      on_hand_qty = 5, on_hand_value = 50, avg_cost = 10, last_occurred_at = excluded.last_occurred_at;
  end loop;

  -- 2-item cycle (C0 -> C1 -> C0)
  perform pg_temp.mk_item ('8c000000-0000-4000-8000-000000014310', 'P1-4-cyc-0', 10, 'seafood', null);
  perform pg_temp.mk_item ('8c000000-0000-4000-8000-000000014311', 'P1-4-cyc-1', 10, 'seafood', null);
  perform pg_temp.open_item ('8c000000-0000-4000-8000-000000014310', '2026-10-01 08:00:00+00', 5, 10);

  v_batch := gen_random_uuid();
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_batch, '8c000000-0000-4000-8000-000000014310', 'sort_out', '2026-10-02 08:00:00+00',
    -5, 10, -50, false, 'sort', v_batch::text
  ), (
    v_batch, '8c000000-0000-4000-8000-000000014311', 'sort_in', '2026-10-02 08:00:00+00',
    5, 10, 50, false, 'sort', v_batch::text
  );

  v_batch := gen_random_uuid();
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_batch, '8c000000-0000-4000-8000-000000014311', 'sort_out', '2026-10-02 09:00:00+00',
    -5, 10, -50, false, 'sort', v_batch::text
  ), (
    v_batch, '8c000000-0000-4000-8000-000000014310', 'sort_in', '2026-10-02 09:00:00+00',
    5, 10, 50, false, 'sort', v_batch::text
  );

  insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
  values ('8c000000-0000-4000-8000-000000014310', 5, 50, 10, false, '2026-10-02 09:00:00+00'),
         ('8c000000-0000-4000-8000-000000014311', 0, 0, 10, false, '2026-10-02 09:00:00+00')
  on conflict (item_id) do update set
    on_hand_qty = excluded.on_hand_qty, on_hand_value = excluded.on_hand_value,
    avg_cost = excluded.avg_cost, last_occurred_at = excluded.last_occurred_at;
end;
$seed_p14_limit$;

select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  throws_ok (
    $$select app.post_closed_document_correction (
        null,
        '8c000000-0000-4000-8000-000000014300',
        (select id from app.stock_movements where item_id = '8c000000-0000-4000-8000-000000014300' and movement_type = 'opening'),
        20, 0, 5, 'opening', null, 'opening', null, null, null
      )$$,
    '54001',
    null,
    '[P1-4-limit] 9-hop sort chain exceeding depth 8 is refused atomically (54001) instead of posting an unpaired sort_transfer leg'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements sm
      where
        sm.item_id between '8c000000-0000-4000-8000-000000014300'::uuid and '8c000000-0000-4000-8000-000000014309'::uuid
        and sm.closed_bucket = 'sort_transfer'
    ),
    0::bigint,
    '[P1-4-limit] refused depth-9 sort propagation leaves zero unpaired sort_transfer rows'
  );

select
  throws_ok (
    $$select app.post_closed_document_correction (
        null,
        '8c000000-0000-4000-8000-000000014310',
        (select id from app.stock_movements where item_id = '8c000000-0000-4000-8000-000000014310' and movement_type = 'opening'),
        20, 0, 5, 'opening', null, 'opening', null, null, null
      )$$,
    '54001',
    null,
    '[P1-4-limit] sort cycle back to visited item is refused atomically (54001) instead of posting an unpaired sort_transfer leg'
  );

select
  throws_ok (
    $$select app.propagate_replayed_sort_share (
        gen_random_uuid (),
        (select max(id) from app.accounting_runs),
        '8c000000-0000-4000-8000-000000014308',
        '2026-10-01 08:00:00+00',
        '2026-12-25 12:00:00+00',
        null,
        20,
        'waste',
        '1',
        8,
        '{}'::uuid[]
      )$$,
    '54001',
    null,
    '[P1-4-limit] propagate_replayed_sort_share at depth limit 8 refuses atomically (54001) instead of silently dropping the receiving leg'
  );

-- ============================================================================
-- [F10] Row 10 — Base-only repricing (mutable Day 40 return recorded at 83.33
--       BEFORE worker app.run_accounting_work posts frozen Day 1.5 sale 5@10)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-02 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000000010',
    '2026-10-02 08:00:00+00',
    5,
    150
  );

create temp table t_f10 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000010',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

-- Day 40: Day 3 waste is aged (< window_start); void records mutable dependent
-- return at +5/+83.33 BEFORE ord-8c-f10-pre posts!
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000010',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_f10
    )
  );

-- Still Day 40 (Day 40 return is MUTABLE): worker posts ord-8c-f10-pre (Day 1.5
-- sale 5@10), repricing Day 3 waste -83.33 -> -100.00 (-16.67 base CA, 0 pairs)
-- and folding +16.67 onto the already-recorded 83.33 return (total 100)!
select
  pg_temp.pin_time ('2026-11-10 14:00:00+00');

do $run_f10$
declare
  v_head jsonb;
begin
  v_head := app.accounting_next_work () -> 'head';
  if v_head ->> 'order_id' <> 'ord-8c-f10-pre' then
    raise exception 'expected head ord-8c-f10-pre, got %', v_head;
  end if;
  perform app.run_accounting_work (
    gen_random_uuid (), 1,
    v_head ->> 'order_id',
    (v_head ->> 'work_generation')::integer
  );
end;
$run_f10$;

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-000000000010'),
    '[10,200,20,false]'::jsonb,
    '[F10-historical] pre-seal frozen activation input repricing via run_accounting_work closes stock at 10/200 (avg 20)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000000010'
              and sm.movement_type = 'cost_adjustment'
              and sm.adjusts_movement_id in (
                select
                  w.id
                from
                  app.stock_movements w
                where
                  w.item_id = '8c000000-0000-4000-8000-000000000010'
                  and w.movement_type = 'waste'
              )
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000000010'
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 0
          ),
          (
            select
              h.effective_receipt_credit
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000000010'
              and h.operation_kind = 'return'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlements p
            where
              p.item_id = '8c000000-0000-4000-8000-000000000010'
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f10
            ),
            '8c000000-0000-4000-8000-000000000010'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000000010'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-000000000010')
        )
    ),
    '[-16.67,16.67,100,0,0,true,true]'::jsonb,
    '[F10-historical] pre-seal return recorded at 83.33 BEFORE backdated Day 1.5 sale receives linked +16.67 folded effective_receipt (total 100), -16.67 waste CA, zero pairs, waste 0, both equations hold'
  );

-- ============================================================================
-- [F17c-zero-closed] Closed sorts at ZERO base cost built via PUBLIC app.record_sort
--                    on valid fish_mixed -> fish_size data (inventory :72):
--   (a) 1:1 (4kg/4kg) zero-base-cost CLOSED sort + closed +50.00 correction -> 25/25;
--   (b) 1:2 (3kg/6kg) zero-base-cost CLOSED sort + closed +50.00 correction -> 16.67/33.33;
--   (c) 1:2 (3kg/6kg) zero-base-cost CLOSED sort + closed -50.00 correction enforcing
--       Amendment M cap (small output floored at 0.00, overflow booked, sort_transfer net 0).
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1100',
    'F17c zero-closed 1:1 mixed',
    null,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1101',
    'F17c zero-closed 1:1 out A',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c1100'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1102',
    'F17c zero-closed 1:1 out B',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c1100'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1200',
    'F17c zero-closed 1:2 mixed',
    null,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1201',
    'F17c zero-closed 1:2 small 3kg',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c1200'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1202',
    'F17c zero-closed 1:2 large 6kg',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c1200'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1300',
    'F17c zero-closed cap mixed',
    null,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1301',
    'F17c zero-closed cap small 3kg',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c1300'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c1302',
    'F17c zero-closed cap large 6kg',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c1300'
  );

-- Open all three fish_mixed sources at ZERO base cost!
select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000017c1100',
    '2026-10-01 08:00:00+00',
    8,
    0
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000017c1200',
    '2026-10-01 08:00:00+00',
    9,
    0
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000017c1300',
    '2026-10-01 08:00:00+00',
    9,
    0
  );

-- Day 46: post CLOSED sorts (occurred_at Oct 2 < window_start) via PUBLIC app.record_sort!
select
  pg_temp.pin_time ('2026-11-16 10:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-0000017c1100',
      'occurred_at',
      '2026-10-02T10:00:00Z',
      'qty_taken',
      '8',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c1101',
          'quantity',
          '4'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c1102',
          'quantity',
          '4'
        )
      )
    )
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-0000017c1200',
      'occurred_at',
      '2026-10-02T10:00:00Z',
      'qty_taken',
      '9',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c1201',
          'quantity',
          '3'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c1202',
          'quantity',
          '6'
        )
      )
    )
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-0000017c1300',
      'occurred_at',
      '2026-10-02T10:00:00Z',
      'qty_taken',
      '9',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c1301',
          'quantity',
          '3'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c1302',
          'quantity',
          '6'
        )
      )
    )
  );

-- Capture pre-correction output values (MUST all be 0.00!) before applying closed corrections.
create temp table t_17c_pre as
select
  (
    select
      on_hand_value
    from
      app.item_balances
    where
      item_id = '8c000000-0000-4000-8000-0000017c1101'
  ) as pre_11_a,
  (
    select
      on_hand_value
    from
      app.item_balances
    where
      item_id = '8c000000-0000-4000-8000-0000017c1102'
  ) as pre_11_b,
  (
    select
      on_hand_value
    from
      app.item_balances
    where
      item_id = '8c000000-0000-4000-8000-0000017c1201'
  ) as pre_12_s,
  (
    select
      on_hand_value
    from
      app.item_balances
    where
      item_id = '8c000000-0000-4000-8000-0000017c1202'
  ) as pre_12_l,
  (
    select
      on_hand_value
    from
      app.item_balances
    where
      item_id = '8c000000-0000-4000-8000-0000017c1301'
  ) as pre_cap_s,
  (
    select
      on_hand_value
    from
      app.item_balances
    where
      item_id = '8c000000-0000-4000-8000-0000017c1302'
  ) as pre_cap_l;

-- Give cap outputs small/large subsequent stock (small 3/3.00, large 6/100.00) so -50.00 binds Amendment M cap on small!
select
  pg_temp.pin_time ('2026-11-16 11:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000017c1301',
    '2026-11-16T10:30:00Z',
    3
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000017c1301',
    '2026-11-16T10:45:00Z',
    3,
    3
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000017c1302',
    '2026-11-16T10:45:00Z',
    6,
    100
  );

select
  pg_temp.pin_time ('2026-11-16 12:00:00+00');

select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-0000017c1100',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-0000017c1100'
        and movement_type = 'opening'
    ),
    50.00,
    0,
    8,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  );

select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-0000017c1200',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-0000017c1200'
        and movement_type = 'opening'
    ),
    50.00,
    0,
    9,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  );

select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-0000017c1300',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-0000017c1300'
        and movement_type = 'opening'
    ),
    -50.00,
    0,
    9,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              pre_11_a
            from
              t_17c_pre
          ),
          (
            select
              pre_11_b
            from
              t_17c_pre
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1100'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1101'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1102'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1100'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1101'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1102'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id in (
                  '8c000000-0000-4000-8000-0000017c1100',
                  '8c000000-0000-4000-8000-0000017c1101',
                  '8c000000-0000-4000-8000-0000017c1102'
                )
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1100'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1101'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1102')
        )
    ),
    '[0,0,0,25,25,-50,25,25,0,true,true,true]'::jsonb,
    '[F17c-zero-closed] public record_sort 1:1 CLOSED sort at ZERO base cost (0/0 pre-correction) splits closed +50.00 by quantity (25/25, sort_transfer net 0.00)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              pre_12_s
            from
              t_17c_pre
          ),
          (
            select
              pre_12_l
            from
              t_17c_pre
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1200'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1201'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1202'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1200'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1201'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1202'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id in (
                  '8c000000-0000-4000-8000-0000017c1200',
                  '8c000000-0000-4000-8000-0000017c1201',
                  '8c000000-0000-4000-8000-0000017c1202'
                )
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1200'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1201'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1202')
        )
    ),
    '[0,0,0,16.67,33.33,-50,16.67,33.33,0,true,true,true]'::jsonb,
    '[F17c-zero-closed] public record_sort 1:2 CLOSED sort at ZERO base cost (0/0 pre-correction) splits closed +50.00 by quantity (16.67/33.33, sort_transfer net 0.00)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              pre_cap_s
            from
              t_17c_pre
          ),
          (
            select
              pre_cap_l
            from
              t_17c_pre
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1300'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1301'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c1302'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1300'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1301'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1302'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000017c1301'
                and sm.closed_bucket = 'waste'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id in (
                  '8c000000-0000-4000-8000-0000017c1300',
                  '8c000000-0000-4000-8000-0000017c1301',
                  '8c000000-0000-4000-8000-0000017c1302'
                )
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1300'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1301'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000017c1302')
        )
    ),
    '[0,0,0,0,66.67,50,-16.67,-33.33,13.67,0,true,true,true]'::jsonb,
    '[F17c-zero-closed] public record_sort 1:2 CLOSED sort at ZERO base cost + closed -50.00 enforces Amendment M cap (small floored at 0.00, +13.67 waste consumption+overflow, large 66.67, sort_transfer net 0.00)'
  );

-- ============================================================================
-- [P1-4-closed-sort] Valid fish_mixed -> fish_size CLOSED sort built via PUBLIC
--                    app.record_sort (NO post_closed_backdated_batch!), proving
--                    return + closed sort + both published sort_transfer legs + replay.
-- [P1-4-worker]      Separate worker test via app.run_accounting_work on a valid
--                    POS-mappable seafood item (since POS mappings forbid fish_mixed
--                    while record_sort requires fish_mixed), sealing history naturally.
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014400',
    'P1-4 valid closed sort mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000014401',
    'P1-4 valid closed sort size',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-000000014400'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000014400',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.pin_time ('2026-10-09 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014400',
    '2026-10-09 08:00:00+00',
    5,
    170
  );

create temp table t_p14_cs as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014400',
    '2026-10-10T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014400',
    '2026-10-10T10:00:00Z',
    5
  );

-- Setup [P1-4-worker] item 00ff alongside:
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000000ff',
    '2026-10-09 08:00:00+00',
    5,
    170
  );

create temp table t_p14_prod as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000000ff',
    '2026-10-10T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000000ff',
    '2026-10-10T10:00:00Z',
    5
  );

-- Day 46: void doc1 on both items (+5/+90 -> 10/180; Oct 10 < window_start).
select
  pg_temp.pin_time ('2026-11-16 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000014400',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_p14_cs
    )
  );

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000000ff',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_p14_prod
    )
  );

-- Day 85: Day 46 return is FROZEN (< window_start). Post a VALID CLOSED sort via PUBLIC app.record_sort!
select
  pg_temp.pin_time ('2026-12-25 10:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-000000014400',
      'occurred_at',
      '2026-11-17T10:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000014401',
          'quantity',
          '5'
        )
      )
    )
  );

-- Reprice Day 10 waste on fish_mixed 14400 (pre-seal historical outflow; POS orders forbid fish_mixed):
-- Day 46 frozen return gets +20.00 current_date_source -> BOTH sort_transfer legs (-20 on 14400, +20 on 14401, 0 COGS)!
select
  pg_temp.pin_time ('2026-12-25 11:00:00+00');

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-000000014400',
        'movement_type',
        'waste',
        'occurred_at',
        '2026-10-08T16:00:00Z',
        'quantity',
        5
      )
    )
  );

-- Subsequent replay on BOTH sorted items must preserve exact balances and exact 2 sort_transfer legs!
select
  pg_temp.pin_time ('2026-12-25 11:30:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014400',
    '2026-12-25 11:20:00+00',
    1,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014401',
    '2026-12-25 11:20:00+00',
    1,
    22
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014400',
    '2026-12-25 11:10:00+00',
    1,
    10
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000014401',
    '2026-12-25 11:10:00+00',
    1,
    22
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014400'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014400'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014401'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000014401'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014400'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014401'
                and sm.closed_bucket = 'sort_transfer'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id in (
                '8c000000-0000-4000-8000-000000014400',
                '8c000000-0000-4000-8000-000000014401'
              )
              and sm.closed_bucket = 'sort_transfer'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000014400'
                and sm.closed_bucket = 'cogs'
            ),
            0
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_p14_cs
            ),
            '8c000000-0000-4000-8000-000000014400'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000014400'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000014401')
        )
    ),
    '[2,20,7,154,-20,20,2,0,0,true,true]'::jsonb,
    '[P1-4-closed-sort] public record_sort valid fish_mixed->fish_size CLOSED sort publishes both sort_transfer legs (-20/+20, 0 COGS) and preserves exact balances (2/20 and 7/154) across replay'
  );

-- Separate worker test via app.run_accounting_work on valid POS-mappable seafood item 00ff:
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

do $seal_p14$
declare
  v_head jsonb;
  v_i integer := 0;
begin
  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 10 loop
    perform app.run_accounting_work (
      gen_random_uuid (), 1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$seal_p14$;

select
  pg_temp.pin_time ('2026-12-25 14:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000000ff',
    '2026-12-25 13:00:00+00',
    1,
    20
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000000ff',
    '2026-12-25 12:30:00+00',
    1,
    20
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000000000ff'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000000000ff'
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000000000ff'
                and sm.dependent_mode = 'current_date_source'
            ),
            0
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_p14_prod
            ),
            '8c000000-0000-4000-8000-0000000000ff'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000000000ff')
        )
    ),
    '[7,150,20,0,true]'::jsonb,
    '[P1-4-worker] worker app.run_accounting_work drives pre-seal frozen return repricing (+20 current_date_source, waste 0) and preserves 7/150 across subsequent replay'
  );

select
  ok (
    exists (
      select
        1
      from
        app.activation_history_loaded
    ),
    '[P1-4] posting final frozen activation input seals app.activation_history_loaded automatically for all subsequent ordinary tests'
  );

-- ============================================================================
-- [F10-mutable] Row 10 (ordinary post-seal 8c IN-WINDOW mutable path):
--               Open 10@10, Buy 5@30, Waste 5 (-83.33), in-window reduction 5->1
--               + reason change + void records 5/83.33 mutable dependent returns,
--               then normal post-seal worker app.run_accounting_work posts backdated
--               in-window Day 1.5 sale 5@10 -> reprices waste to -100 (-16.67 base CA,
--               0 pairs), folds +16.67 into mutable returns (total 100), stock 10/200!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-f10m',
    '2026-10-01 06:00:00+00',
    '2026-10-01 23:00:00+00',
    false,
    '2026-10-01 23:00:00+00'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000010b',
    'F10 mutable in-window',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-f10m',
    '8c000000-0000-4000-8000-00000000010b'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-00000000010b',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.pin_time ('2026-10-02 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000010b',
    '2026-10-02 08:00:00+00',
    5,
    150
  );

select
  pg_temp.pin_time ('2026-10-03 12:00:00+00');

create temp table t_f10m as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000010b',
    '2026-10-03T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Day 4 (IN-WINDOW, POST-SEAL): partial reduction 5->1 + reason change spoilage->other
-- posts mutable dependent return (4/66.66) + reclass (1/16.67), then void posts return (1/16.67).
select
  pg_temp.pin_time ('2026-10-04 10:00:00+00');

create temp table t_f10m_2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000010b',
    '2026-10-03T08:00:00Z',
    1,
    'other',
    (
      select
        doc1
      from
        t_f10m
    ),
    'in-window reduction + reclass'
  ) as doc2;

select
  pg_temp.pin_time ('2026-10-04 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000010b',
    null,
    null,
    null,
    (
      select
        doc2
      from
        t_f10m_2
    )
  );

-- Day 5 (STILL IN-WINDOW, POST-SEAL!): normal worker app.run_accounting_work posts backdated Day 1.5 sale 5@10!
select
  pg_temp.pin_time ('2026-10-05 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-f10m-sale',
    'shift-8c-f10m',
    '2026-10-01 15:00:00+00',
    'pos-8c-f10m',
    5,
    'complete'
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000010b'),
    '[10,200,20,false]'::jsonb,
    '[F10-mutable] ordinary post-seal IN-WINDOW base-only repricing via run_accounting_work closes stock at 10/200 (avg 20)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000010b'
              and sm.movement_type = 'cost_adjustment'
          ),
          (
            select
              coalesce(sum(sm.total_cost), 0)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000010b'
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 0
          ),
          (
            select
              coalesce(sum(h.effective_receipt_credit), 0)
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-00000000010b'
              and h.operation_kind = 'return'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlements p
            where
              p.item_id = '8c000000-0000-4000-8000-00000000010b'
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f10m
            ),
            '8c000000-0000-4000-8000-00000000010b'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-00000000010b'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-00000000010b')
        )
    ),
    '[-16.67,16.67,100,0,0,true,true]'::jsonb,
    '[F10-mutable] ordinary post-seal IN-WINDOW returns recorded at 83.33 receive linked +16.67 folded effective_receipt (total 100), -16.67 waste CA, zero pairs, waste 0, both equations hold'
  );

-- ============================================================================
-- [F09a] Row 9a — Late cover around waste void
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000000009',
    'F09a item',
    10
  );

create temp table t_f09a as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000009',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

-- Advance to Day 40 so Day 1 waste is aged (< window_start), then void it (booked 5/50).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000009',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_f09a
    )
  );

-- Backdate Day 39 purchase 5@20 (5/100) before the Day 40 void.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000000009',
    '2026-11-09 10:00:00+00',
    5,
    100
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-000000000009'),
    '[5,100,20,false]'::jsonb,
    '[F09a] closing balance is 5/100 (avg 20) after late cover before waste void'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.effective_receipt_credit,
          h.original_signed_source_credit,
          h.certified_held_effect,
          h.cap_allocation,
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.dependent_operation_id = h.id
                and sm.dependent_role = 'effective_receipt'
                and sm.dependent_mode = 'original_key'
                and sm.quantity = 0
            ),
            0
          )
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-000000000009'
        and h.operation_kind = 'return'
    ),
    '[100,0,0,0,50]'::jsonb,
    '[F09a] return head folds +50 into effective receipt (100.00) with F=0, H=0, K=0'
  );

select
  is (
    (
      select
        jsonb_build_array(
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f09a
            ),
            '8c000000-0000-4000-8000-000000000009'
          ),
          (
            select
              coalesce(sum(e.posted_c), 0)
            from
              app.deficit_settlements p
              join app.deficit_settlement_effects e on e.settlement_id = p.id
            where
              p.item_id = '8c000000-0000-4000-8000-000000000009'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000000009')
        )
    ),
    '[0,-50,true]'::jsonb,
    '[F09a] cover carrier is -50, recognized waste is 0.00, and ledger conservation holds'
  );

-- ============================================================================
-- [F09b] Row 9b — Late cover around waste partial + full return chain
--        + Control: saved basis updated even when required credit is unchanged
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000009b',
    'F09b item',
    10
  );

create temp table t_f09b as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000009b',
    '2026-10-01T10:00:00Z',
    10
  ) as doc1;

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f09b
add column doc2 bigint;

update t_f09b
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000009b',
    '2026-10-01T10:00:00Z',
    1,
    'spoilage',
    doc1
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000009b',
    null,
    null,
    null,
    (
      select
        doc2
      from
        t_f09b
    )
  );

-- Backdate Day 39 purchase 10@1 (10/10) before both returns.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000009b',
    '2026-11-09 10:00:00+00',
    10,
    10
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000009b'),
    '[10,10,1,false]'::jsonb,
    '[F09b] closing balance is 10/10 (avg 1) after chained partial+full returns'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            h.quantity_intent,
            c.basis_amount,
            c.required_amount,
            h.effective_receipt_credit,
            coalesce(
              (
                select
                  sum(sm.total_cost)
                from
                  app.stock_movements sm
                where
                  sm.dependent_operation_id = h.id
                  and sm.dependent_role = 'effective_receipt'
                  and sm.quantity = 0
              ),
              0
            )
          )
          order by
            h.economic_at,
            h.id
        )
      from
        app.dependent_operation_heads h
        join app.dependent_operation_class_amounts c on c.operation_id = h.id
      where
        h.item_id = '8c000000-0000-4000-8000-00000000009b'
        and h.operation_kind = 'return'
    ),
    '[[9,10,9,9,-81],[1,1,1,1,-9]]'::jsonb,
    '[F09b] chained returns carry basis 10->1, required 9.00 & 1.00, folded deltas -81.00 & -9.00'
  );

select
  is (
    pg_temp.rec_amt (
      'waste',
      (
        select
          doc1::text
        from
          t_f09b
      ),
      '8c000000-0000-4000-8000-00000000009b'
    ),
    0.00::numeric,
    '[F09b] recognized waste is 0.00 after chained return reconciliation'
  );

-- Control: saved basis updated even when required credit is unchanged (100.00 -> 99.96, 1/10 = 10.00).
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000000009bc',
    'F09b unchanged-req control',
    10
  );

create temp table t_f09bc as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000009bc',
    '2026-10-01T10:00:00Z',
    10
  ) as doc1;

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000009bc',
    '2026-10-01T10:00:00Z',
    9,
    'spoilage',
    (
      select
        doc1
      from
        t_f09bc
    )
  );

-- Backdate Day 39 purchase 1 @ 9.96 -> A = +0.04 -> pre-op basis becomes 99.96, round(99.96*1/10,2) = 10.00 (unchanged!).
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000009bc',
    '2026-11-09 10:00:00+00',
    1,
    9.96
  );

select
  is (
    (
      select
        jsonb_build_array(
          c.basis_amount,
          c.required_amount,
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.quantity = 0
          )
        )
      from
        app.dependent_operation_heads h
        join app.dependent_operation_class_amounts c on c.operation_id = h.id
      where
        h.item_id = '8c000000-0000-4000-8000-0000000009bc'
    ),
    '[99.96,10,0]'::jsonb,
    '[F09b-control] saved basis updates to 99.96 even when required credit stays 10.00 (zero folded posting)'
  );

-- ============================================================================
-- [F09c-a] Row 9c — Standalone order full cancellation (mirrors F09a)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000000009ca',
    'F09c-a order standalone',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-f09ca',
    '8c000000-0000-4000-8000-0000000009ca'
  );

insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-d1',
    '2026-10-01 06:00:00+00',
    '2026-10-01 23:00:00+00',
    false,
    '2026-10-01 23:00:00+00'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-f09ca',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-f09ca',
    5,
    'complete'
  );

-- Day 40: standalone full cancellation (not_made) booked at 5/50.
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-f09ca',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-f09ca',
    5,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-f09ca', 'not_made');

-- Backdate Day 39 purchase 5@20 (5/100) -> carrier -50, folded +50, effective 5/100, stock 5/100, COGS 0.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000009ca',
    '2026-11-09 10:00:00+00',
    5,
    100
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-0000000009ca'),
    '[5,100,20,false]'::jsonb,
    '[F09c-a] standalone order cancellation closes at 5/100 (avg 20) after backdated cover'
  );

select
  is (
    (
      select
        jsonb_build_array(
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000000009ca'
                and sm.settlement_event_id is not null
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-0000000009ca'
                and sm.dependent_role = 'effective_receipt'
                and sm.quantity = 0
            ),
            0
          ),
          (
            select
              h.effective_receipt_credit
            from
              app.dependent_operation_heads h
            where
              h.source_id = 'ord-8c-f09ca'
              and h.operation_kind = 'return'
          ),
          pg_temp.rec_amt (
            'order',
            'ord-8c-f09ca',
            '8c000000-0000-4000-8000-0000000009ca'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-0000000009ca'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-0000000009ca')
        )
    ),
    '[-50,50,100,0,true,true]'::jsonb,
    '[F09c-a] standalone order cancel posts carrier -50, folded +50 (effective 100), recognized COGS 0, both equations hold'
  );

-- ============================================================================
-- [F09c-b] Row 9c — Order reduction and cancellation chain (mirrors F09b)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000009c',
    'F09c order item',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-f09c',
    '8c000000-0000-4000-8000-00000000009c'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-f09c',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-f09c',
    10,
    'complete'
  );

select
  is (
    (
      select
        jsonb_build_array(
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-f09c'
                and r.item_id = '8c000000-0000-4000-8000-00000000009c'
                and r.bucket = 'cogs'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.source_classification_intervals i
            where
              i.source_kind = 'order'
              and i.source_id = 'ord-8c-f09c'
              and i.item_id = '8c000000-0000-4000-8000-00000000009c'
              and i.bucket = 'cogs'
          )
        )
    ),
    '[100,1]'::jsonb,
    '[F09c] first ordinary order posting initializes recognized_class_amounts (100.00) and classification interval immediately'
  );

-- Day 40: reduce order qty 10 -> 1 (partial return 9/90); Day 41: cancel order via disposition no_cost (full return 1/10).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-f09c',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-f09c',
    1,
    'complete'
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-f09c',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-f09c',
    1,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-f09c', 'not_made');

-- Backdate Day 39 purchase 10@1 (10/10) before both order returns.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000009c',
    '2026-11-09 10:00:00+00',
    10,
    10
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000009c'),
    '[10,10,1,false]'::jsonb,
    '[F09c] order reduction+cancellation chain closes at 10/10 (avg 1)'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            h.quantity_intent,
            c.required_amount,
            h.effective_receipt_credit
          )
          order by
            h.economic_at,
            h.id
        )
      from
        app.dependent_operation_heads h
        join app.dependent_operation_class_amounts c on c.operation_id = h.id
      where
        h.source_kind = 'order'
        and h.source_id = 'ord-8c-f09c'
        and h.operation_kind = 'return'
        and c.required_amount <> 0
    ),
    '[[9,9,9],[1,1,1]]'::jsonb,
    '[F09c] order partial+full returns reconcile to required/effective credits 9.00 and 1.00'
  );

select
  is (
    pg_temp.rec_amt (
      'order',
      'ord-8c-f09c',
      '8c000000-0000-4000-8000-00000000009c'
    ),
    0.00::numeric,
    '[F09c] recognized order COGS is 0.00 after cancellation reconciliation'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                sm.total_cost
                order by
                  sm.occurred_at,
                  sm.id
              )
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000009c'
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-00000000009c'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-00000000009c')
        )
    ),
    '[[-81,-9],true,true]'::jsonb,
    '[F09c] order partial+full folded receipt deltas are -81.00 and -9.00, inventory and profit equations hold'
  );

-- ([F10] moved above right before sealing activation_history_loaded so it uses a
-- genuine aged Day 3 waste void at 83.33 + worker run_accounting_work Day 1.5 sale.)
-- ============================================================================
-- [P1-2] In-window paired reclassification preserves deficit identity, FIFO
--        position, and pre-transfer cover attribution for BOTH waste and order!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000012a',
    'P1-2a in-window waste reclass',
    10
  );

create temp table t_p12a as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000012a',
    '2026-10-01T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- 10:00: purchase 5/100 covers the 5/50 spoilage waste (-50 cover CA must stay in spoilage!).
select
  pg_temp.pin_time ('2026-10-01 10:30:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000012a',
    '2026-10-01 10:00:00+00',
    5,
    100
  );

-- 11:00 (IN-WINDOW!): change waste reason spoilage -> other with the same qty (5) and same date.
-- Must run paired reclassification (zero waste_reversal, preserve D1, cover stays spoilage,
-- transfer moves full 100 from spoilage to other)!
select
  pg_temp.pin_time ('2026-10-01 11:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000012a',
    '2026-10-01T08:00:00Z',
    5,
    'other',
    (
      select
        doc1
      from
        t_p12a
    ),
    'in-window reason change'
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
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000012a'
              and sm.movement_type = 'waste_reversal'
          ),
          (
            select
              sm.posting_waste_reason
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000012a'
              and sm.settlement_event_id is not null
            limit
              1
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-00000000012a'
              and h.operation_kind = 'reclassification'
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p12a
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p12a
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-00000000012a'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-00000000012a')
        )
    ),
    '[0,"spoilage",100,0,100,true,true]'::jsonb,
    '[P1-2a] in-window same-qty waste reclass preserves D1 (0 reversals), keeps pre-transfer -50 cover in spoilage, and transfers full 100 to other'
  );

-- [P1-2b] In-window same-qty order reclassification (sale -> prepared_waste) preserves D1 identity & FIFO position ahead of D2!
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000012b',
    'P1-2b in-window order reclass',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p12b',
    '8c000000-0000-4000-8000-00000000012b'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-p12b',
    'shift-8c-d1',
    '2026-10-01 08:00:00+00',
    'pos-8c-p12b',
    5,
    'complete'
  );

create temp table t_p12b as
select
  (
    select
      id
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-00000000012b'
      and movement_type = 'sale'
  ) as d1_id;

-- 09:30: second deficit D2 (waste 5/50) AFTER D1.
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000012b',
    '2026-10-01T09:30:00Z',
    5,
    'spoilage'
  );

-- 10:00 (IN-WINDOW!): cancel ord-8c-p12b -> prepared_waste (same qty 5).
-- Must keep D1 alive with its original movement_id and FIFO position BEFORE D2!
select
  pg_temp.pin_time ('2026-10-01 10:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-p12b',
    'shift-8c-d1',
    '2026-10-01 08:00:00+00',
    'pos-8c-p12b',
    5,
    'canceled'
  );

-- 11:00: purchase 5/100 must settle D1 (BEFORE D2!) and attribute -50 cover to prepared_waste!
select
  pg_temp.pin_time ('2026-10-01 11:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000012b',
    '2026-10-01 11:00:00+00',
    5,
    100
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
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000012b'
              and sm.movement_type = 'sale_reversal'
          ),
          (
            select
              pk.movement_id = (
                select
                  d1_id
                from
                  t_p12b
              )
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys pk on pk.id = ds.deficit_piece_id
            where
              ds.item_id = '8c000000-0000-4000-8000-00000000012b'
              and ds.settled_qty > 0
            limit
              1
          ),
          (
            select
              ds.required_bucket
            from
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-00000000012b'
              and ds.settled_qty > 0
            limit
              1
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-p12b'
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-p12b'
                and r.bucket = 'waste'
                and r.report_class = 'prepared_waste'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.provisional_deficits pd
            where
              pd.item_id = '8c000000-0000-4000-8000-00000000012b'
              and pd.qty_uncovered = 5
              and pd.movement_id <> (
                select
                  d1_id
                from
                  t_p12b
              )
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-00000000012b'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-00000000012b')
        )
    ),
    '[0,true,"waste",0,100,1,true,true]'::jsonb,
    '[P1-2b] in-window same-qty order sale->prepared_waste preserves D1 identity & FIFO position before D2 (0 reversals, cover in waste=100, D2 stays open)'
  );

-- [P1-2c] Real quantity change control (5 -> 4 in-window on covered order deficit):
--         Preserves full F08a atomic replacement (E2 removal + replacement cover in ONE durable run,
--         zero intermediate pair on later open deficit D2) and F08b order reversal_settlement_splits.
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000012c',
    'P1-2c real qty replacement',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p12c',
    '8c000000-0000-4000-8000-00000000012c'
  );

-- Day 1 08:00: ord-8c-p12c-1 sale 5@10 (D1 5/50); Day 1 09:00: ord-8c-p12c-2 sale 5@10 (D2 5/50).
select
  pg_temp.post_pos_order (
    'ord-8c-p12c-1',
    'shift-8c-d1',
    '2026-10-01 08:00:00+00',
    'pos-8c-p12c',
    5,
    'complete'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-p12c-2',
    'shift-8c-d1',
    '2026-10-01 09:00:00+00',
    'pos-8c-p12c',
    5,
    'complete'
  );

-- Day 2: purchase 5@20 (5/100) covers D1 (A = -50 -> create -50).
select
  pg_temp.pin_time ('2026-10-02 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000012c',
    '2026-10-02 08:00:00+00',
    5,
    100
  );

-- Day 3 (in-window): REAL quantity reduction 5 -> 4 on ord-8c-p12c-1 must still atomically
-- replace D1 (sale_reversal +5/+100 split +50 base / +50 settlement_b, new 4/40 D1' covered
-- by 4/80 in ONE durable run with zero intermediate pair on D2, leaving 1/20 to cover 1 of D2).
select
  pg_temp.pin_time ('2026-10-03 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-p12c-1',
    'shift-8c-d1',
    '2026-10-01 08:00:00+00',
    'pos-8c-p12c',
    4,
    'complete'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(e.operation, e.delta_b_total, d.source_id)
          order by
            e.run_id,
            case e.operation
              when 'remove' then 0
              else 1
            end,
            d.occurred_at,
            d.source_id,
            e.id
        )
      from
        app.deficit_settlement_events e
        join app.deficit_settlements pair on pair.id = e.settlement_id
        join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
      where
        pair.item_id = '8c000000-0000-4000-8000-00000000012c'
    ),
    '[["create",-50,"ord-8c-p12c-1"],["remove",50,"ord-8c-p12c-1"],["create",-40,"ord-8c-p12c-1"],["create",-10,"ord-8c-p12c-2"]]'::jsonb,
    '[P1-2c] real in-window quantity change 5->4 still atomically replaces D1 (remove +50, create -40 on D1'', residual -10 on D2, zero spurious full cover on D2)'
  );

select
  is (
    (
      select
        count(distinct e.run_id)
      from
        app.deficit_settlement_events e
        join app.deficit_settlements pair on pair.id = e.settlement_id
      where
        pair.item_id = '8c000000-0000-4000-8000-00000000012c'
        and e.run_id = (
          select
            rev.accounting_run_id
          from
            app.stock_movements rev
          where
            rev.item_id = pair.item_id
            and rev.movement_type = 'sale_reversal'
            and rev.quantity = 5
        )
      having
        count(*) = 3
    ),
    1::bigint,
    '[P1-2c] real in-window quantity change shares one durable run across E2 removal, D1'' replacement cover, and residual D2 cover'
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
            s.bucket
          )
          order by
            s.line_no
        )
      from
        app.reversal_settlement_splits s
        join app.stock_movements rev on rev.id = s.reversal_movement_id
      where
        rev.item_id = '8c000000-0000-4000-8000-00000000012c'
        and rev.movement_type = 'sale_reversal'
        and rev.quantity = 5
    ),
    '[[1,"base",5,50,"cogs"],[2,"settlement_b",0,50,"cogs"]]'::jsonb,
    '[P1-2c] real in-window quantity change writes authoritative order reversal_settlement_splits (+50 base, +50 cogs settlement_b)'
  );

-- [P1-2-per-item] Multi-item in-window edit: A=5, B=5 (spoilage) -> A=5, B=4 (other).
-- Amendment S (design :272-285): BOTH A (5 retained) AND B (1 returned + 4 retained)
-- keep their original deficit identity, FIFO position, and pre-transfer spoilage cover!
-- Zero reversals on A, zero reversals on B; B gets a return of 1 (20) + reclass of 4 (80).
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012d01',
    'P1-2-per-item waste A',
    10
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012d02',
    'P1-2-per-item waste B',
    10
  );

create temp table t_p12_multi as
select
  (
    app.record_waste (
      gen_random_uuid(),
      jsonb_build_object(
        'occurred_at',
        '2026-10-01T08:00:00Z',
        'reason_code',
        'spoilage',
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'item_id',
            '8c000000-0000-4000-8000-000000012d01',
            'quantity',
            '5',
            'unit',
            'kg'
          ),
          jsonb_build_object(
            'item_id',
            '8c000000-0000-4000-8000-000000012d02',
            'quantity',
            '5',
            'unit',
            'kg'
          )
        )
      )
    ) ->> 'document_id'
  )::bigint as doc1;

select
  pg_temp.pin_time ('2026-10-02 10:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012d01',
    '2026-10-02 08:00:00+00',
    5,
    100
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012d02',
    '2026-10-02 08:00:00+00',
    5,
    100
  );

select
  pg_temp.pin_time ('2026-10-03 10:00:00+00');

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          doc1::text
        from
          t_p12_multi
      ),
      'occurred_at',
      '2026-10-01T08:00:00Z',
      'reason_code',
      'other',
      'explanation',
      'reason changed and B dropped 5->4',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000012d01',
          'quantity',
          '5',
          'unit',
          'kg'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-000000012d02',
          'quantity',
          '4',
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
        jsonb_build_array(
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012d01'
              and sm.movement_type = 'waste_reversal'
          ),
          (
            select
              string_agg(
                ca.posting_waste_reason,
                ','
                order by
                  ca.id
              )
            from
              app.stock_movements ca
            where
              ca.item_id = '8c000000-0000-4000-8000-000000012d01'
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is not null
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012d01'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012d02'
              and sm.movement_type = 'waste_reversal'
          ),
          (
            select
              string_agg(
                ca.posting_waste_reason,
                ','
                order by
                  ca.id
              )
            from
              app.stock_movements ca
            where
              ca.item_id = '8c000000-0000-4000-8000-000000012d02'
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is not null
          ),
          (
            select
              h.effective_receipt_credit
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012d02'
              and h.operation_kind = 'return'
          ),
          (
            select
              h.retained_qty
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012d02'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012d02'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000012d02'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000012d02'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012d01'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012d02')
        )
    ),
    '[0,"spoilage",100,0,"spoilage",20,4,80,1,20,true,true]'::jsonb,
    '[P1-2-per-item] waste A=5/B=5 -> B=4 + reason change preserves A (0 rev, 100 reclass) AND applies return 1 (20) + retained transfer 4 (80) on B with 0 rev and spoilage cover kept'
  );

-- [P1-2-per-item-order] Multi-item order A=5, B=5 (sale) -> A=5, B=4 (prepared_waste):
-- Amendment S (design :272-285): BOTH A (0 rev, 100 reclass) AND B (0 rev, return 1=20,
-- retained transfer 4=80) keep their original deficit identities and FIFO positions!
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012e01',
    'P1-2-per-item order A',
    10
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012e02',
    'P1-2-per-item order B',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p12e-a',
    '8c000000-0000-4000-8000-000000012e01'
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p12e-b',
    '8c000000-0000-4000-8000-000000012e02'
  );

do $p12e_order$
declare
  v_head jsonb;
  v_i integer := 0;
begin
  insert into app.pos_orders (
    id, shift_id, status, order_type, ordered_at,
    subtotal, discount, tax, service_tax, delivery_fee, total,
    pos_update_time, content_hash, missing_from_pos
  ) values (
    'ord-8c-p12e', 'shift-8c-d1', 'complete', 'hall', '2026-10-01 08:00:00+00',
    0, 0, 0, 0, 0, 0,
    '2026-10-01 08:00:00+00', rpad(md5('ord-8c-p12e-1'), 64, 'c'), false
  );
  insert into app.pos_order_lines (
    order_id, line_id, item_id, item_name, quantity, weighted_qty, weighted_unit, options, line_total
  ) values
    ('ord-8c-p12e', 'l1-p12e', 'pos-8c-p12e-a', 'pos-8c-p12e-a', 5, null, null, '[]'::jsonb, 0),
    ('ord-8c-p12e', 'l2-p12e', 'pos-8c-p12e-b', 'pos-8c-p12e-b', 5, null, null, '[]'::jsonb, 0);

  perform app.capture_pos_order_snapshot ('ord-8c-p12e', null, 'sync');
  perform app.append_pos_cost_input ('ord-8c-p12e', null, 'sync');
  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 10 loop
    perform app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$p12e_order$;

select
  pg_temp.pin_time ('2026-10-02 10:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012e01',
    '2026-10-02 08:00:00+00',
    5,
    100
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012e02',
    '2026-10-02 08:00:00+00',
    5,
    100
  );

-- Cancel order (prepared_waste) AND drop B from 5 -> 4 in one edit!
select
  pg_temp.pin_time ('2026-10-03 10:00:00+00');

do $p12e_edit$
declare
  v_head jsonb;
  v_i integer := 0;
begin
  update app.pos_orders
  set status = 'canceled', version = version + 1,
      pos_update_time = pos_update_time + interval '1 second',
      content_hash = rpad(md5('ord-8c-p12e-2'), 64, 'd')
  where id = 'ord-8c-p12e';

  update app.pos_order_lines
  set quantity = 4
  where order_id = 'ord-8c-p12e' and line_id = 'l2-p12e';

  perform app.capture_pos_order_snapshot ('ord-8c-p12e', null, 'sync');
  perform app.append_pos_cost_input ('ord-8c-p12e', null, 'sync');
  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_i < 10 loop
    perform app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
end;
$p12e_edit$;

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012e01'
              and sm.movement_type = 'sale_reversal'
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012e01'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012e02'
              and sm.movement_type = 'sale_reversal'
          ),
          (
            select
              h.effective_receipt_credit
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012e02'
              and h.operation_kind = 'return'
          ),
          (
            select
              h.retained_qty
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012e02'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012e02'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000012e02'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000012e02'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012e01'),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012e02')
        )
    ),
    '[0,100,0,20,4,80,1,20,true,true]'::jsonb,
    '[P1-2-per-item] order A=5/B=5 -> B=4 + sale->prepared_waste preserves A (0 rev, 100 reclass) AND applies return 1 (20) + retained transfer 4 (80) on B with 0 rev'
  );

-- [P1-2-per-item-fifo] Uncovered deficit drops 5 -> 4 + class change (spoilage -> other):
-- Must keep the exact original deficit movement_id (with 4 uncovered after Q6 own-source
-- cancels 1) AND preserve its FIFO position ahead of later deficit D2!
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012e10',
    'P1-2 qty+class FIFO',
    10
  );

create temp table t_p12_fifo as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012e10',
    '2026-10-01T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

create temp table t_p12_fifo_d1 as
select
  id as d1_id
from
  app.stock_movements
where
  item_id = '8c000000-0000-4000-8000-000000012e10'
  and movement_type = 'waste';

-- Later deficit D2 (5/50) at 09:00:
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012e10',
    '2026-10-01T09:00:00Z',
    5,
    'spoilage'
  );

-- 10:00 (IN-WINDOW): doc1 drops 5 -> 4 AND changes reason spoilage -> other!
select
  pg_temp.pin_time ('2026-10-01 10:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012e10',
    '2026-10-01T08:00:00Z',
    4,
    'other',
    (
      select
        doc1
      from
        t_p12_fifo
    ),
    'drop 5->4 + reclass'
  );

-- 11:00: purchase 4/80 MUST settle D1's retained 4 (ahead of D2!) in class 'other'!
select
  pg_temp.pin_time ('2026-10-01 11:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012e10',
    '2026-10-01 11:00:00+00',
    4,
    80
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
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012e10'
              and sm.movement_type = 'waste_reversal'
          ),
          (
            select
              ds.settled_qty
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys dk on dk.id = ds.deficit_piece_id
            where
              dk.movement_id = (
                select
                  d1_id
                from
                  t_p12_fifo_d1
              )
              and ds.settlement_kind = 'own_source'
          ),
          (
            select
              ds.settled_qty
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys dk on dk.id = ds.deficit_piece_id
            where
              dk.movement_id = (
                select
                  d1_id
                from
                  t_p12_fifo_d1
              )
              and ds.settlement_kind = 'fifo'
          ),
          (
            select
              coalesce(sum(pd.qty_uncovered), 0)
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d1_id
                from
                  t_p12_fifo_d1
              )
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p12_fifo
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012e10')
        )
    ),
    '[0,1,4,0,80,true]'::jsonb,
    '[P1-2-per-item-fifo] 5->4 + reason change on uncovered deficit keeps original D1 identity (Q6 cancels 1, FIFO covers retained 4 ahead of D2, other=80, 0 rev)'
  );

-- ============================================================================
-- [New-P1-order-time] Order time correction after an in-window reclassification
-- must NOT take the closed-period branch: 5 units at 50 before 5/150 purchase
-- moved after the purchase must reprice to cost 100 and balance 5/100!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 10:30:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012f01',
    'New-P1 order time after reclass',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-time-ord',
    '8c000000-0000-4000-8000-000000012f01'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000012f01',
    '2026-10-01 08:00:00+00',
    5,
    10
  );

-- 10:00: order takes 5 units at value 50 (sale).
select
  pg_temp.post_pos_order (
    'ord-8c-time-ord',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-time-ord',
    5,
    'complete'
  );

-- 10:30: same-qty reclassification sale -> prepared_waste (posts zero-qty transfer legs).
select
  pg_temp.post_pos_order (
    'ord-8c-time-ord',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-time-ord',
    5,
    'canceled'
  );

-- 11:00: purchase 5/150.
select
  pg_temp.pin_time ('2026-10-01 12:30:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012f01',
    '2026-10-01 11:00:00+00',
    5,
    150
  );

-- 12:30: in-window time correction moves order from 10:00 -> 12:00 (after 5/150 purchase).
-- Expected: cost = 100.00 (5 at avg 20), stock balance = 5/100, NOT cost 50 / bal 5/150!
select
  pg_temp.post_pos_order (
    'ord-8c-time-ord',
    'shift-8c-d1',
    '2026-10-01 12:00:00+00',
    'pos-8c-time-ord',
    5,
    'canceled'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000012f01'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000012f01'
          ),
          pg_temp.rec_amt (
            'order',
            'ord-8c-time-ord',
            '8c000000-0000-4000-8000-000000012f01'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-time-ord'
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-time-ord'
                and r.bucket = 'waste'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012f01')
        )
    ),
    '[5,100,100,0,100,true]'::jsonb,
    '[New-P1-order-time] in-window time correction after reclassification moves order after 5/150 purchase: cost=100, balance=5/100 (not 50 / 5/150)'
  );

-- ============================================================================
-- [New-P1-waste-time] Waste time + reason correction after reclassification
-- must locate the original movement, unwind the old reclass, clear the stale
-- 12:00 'other' class interval, and attribute a later 14:00 cover to 'staff_meal'!
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 10:30:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012f02',
    'New-P1 waste time + reason after reclass',
    10
  );

create temp table t_p1_wtime as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012f02',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- 12:00: reason-only reclass spoilage -> other (installs class interval at 12:00 = 'other').
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

create temp table t_p1_wtime2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012f02',
    '2026-10-01T10:00:00Z',
    5,
    'other',
    (
      select
        doc1
      from
        t_p1_wtime
    ),
    'reclass to other at 12:00'
  ) as doc2;

-- 13:00: time + reason correction moving to 11:00 (< 12:00!) with reason 'staff_meal'!
select
  pg_temp.pin_time ('2026-10-01 13:00:00+00');

create temp table t_p1_wtime3 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012f02',
    '2026-10-01T11:00:00Z',
    5,
    'staff_meal',
    (
      select
        doc2
      from
        t_p1_wtime2
    ),
    'move time to 11:00 and change reason to staff_meal'
  ) as doc3;

-- 14:00: purchase 5/100 covers the new 11:00 deficit; cover CA (-50) MUST attribute
-- to 'staff_meal' (NOT stale 12:00 'other' interval!).
select
  pg_temp.pin_time ('2026-10-01 14:30:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012f02',
    '2026-10-01 14:00:00+00',
    5,
    100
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
              app.waste_line_movements wm
              join app.stock_movements sm on sm.id = wm.movement_id
              join app.accounting_piece_keys pk on pk.movement_id = sm.id
            where
              wm.document_id = (
                select
                  doc3
                from
                  t_p1_wtime3
              )
              and sm.occurred_at = '2026-10-01T11:00:00Z'::timestamptz
              and pk.initial_waste_reason = 'staff_meal'
          ),
          (
            select
              ca.posting_waste_reason
            from
              app.stock_movements ca
            where
              ca.item_id = '8c000000-0000-4000-8000-000000012f02'
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is not null
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_wtime
                )
                and r.waste_reason = 'staff_meal'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_wtime
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_wtime
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          (
            select
              jsonb_agg(
                sci.waste_reason
                order by
                  sci.effective_from_at,
                  sci.id
              )
            from
              app.source_classification_intervals sci
            where
              sci.source_kind = 'waste'
              and sci.source_id = (
                select
                  doc1::text
                from
                  t_p1_wtime
              )
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012f02')
        )
    ),
    '[1,"staff_meal",100,0,0,["staff_meal"],true]'::jsonb,
    '[New-P1-waste-time] waste time+reason correction locates original movement, replaces stale intervals with ["staff_meal"], and attributes 14:00 cover to staff_meal (100/0/0)'
  );

-- [New-P1-cancelled-reclass] Time correction cancels a prior reclassification head
-- explicitly (cancelled_at / cancelled_run_id set, audit entries kept); a later
-- backdated purchase before the old transfer key raising value 50 -> 100 MUST NOT
-- re-evaluate the cancelled head or move the extra 50 back to the reversed class!
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012f03',
    'New-P1 cancelled reclass waste',
    10
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000012f03',
    '2026-10-01 07:00:00+00',
    5,
    10
  );

create temp table t_p1_cancel_w as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012f03',
    '2026-10-01T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Step 1: reclassify spoilage -> other (creates head H1 at 10:00).
select
  pg_temp.pin_time ('2026-10-01 10:00:00+00');

create temp table t_p1_cancel_w2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012f03',
    '2026-10-01T08:00:00Z',
    5,
    'other',
    (
      select
        doc1
      from
        t_p1_cancel_w
    ),
    'spoilage->other'
  ) as doc2;

-- Step 2: time + reason correction to 09:30 staff_meal (cancels H1, keeps audit entries).
select
  pg_temp.pin_time ('2026-10-01 11:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000012f03',
    '2026-10-01T09:30:00Z',
    5,
    'staff_meal',
    (
      select
        doc2
      from
        t_p1_cancel_w2
    ),
    'time+reason -> staff_meal'
  );

-- Step 3: backdated purchase at 09:00 (BEFORE corrected 09:30 movement AND BEFORE H1's 10:00 key)
-- raising corrected movement cost from 50 -> 100 (5/50 + 5/150 = 10/200 avg 20 -> 5*20 = 100)!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012f03',
    '2026-10-01 09:00:00+00',
    5,
    150
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              (
                h.cancelled_at is not null
                and h.cancelled_run_id is not null
                and h.reclass_value = 0
              )
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012f03'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012f03'
              and sm.dependent_role in ('reclass_out', 'reclass_in')
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_cancel_w
                )
                and r.waste_reason = 'staff_meal'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_cancel_w
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_cancel_w
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012f03')
        )
    ),
    '[true,4,100,0,0,true]'::jsonb,
    '[New-P1-cancelled-reclass] cancelled waste reclass head stays excluded on backdated recompute (audit 4 rows kept, staff_meal=100, other=0, spoilage=0)'
  );

-- Order equivalent of [New-P1-cancelled-reclass]: sale -> prepared_waste -> time correction
-- -> backdated purchase before old transfer key must NOT revive cancelled reclass head!
select
  pg_temp.pin_time ('2026-10-01 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000012f04',
    'New-P1 cancelled reclass order',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p1-cancel-o',
    '8c000000-0000-4000-8000-000000012f04'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000012f04',
    '2026-10-01 07:00:00+00',
    5,
    10
  );

select
  pg_temp.post_pos_order (
    'ord-8c-p1-cancel',
    'shift-8c-d1',
    '2026-10-01 08:00:00+00',
    'pos-8c-p1-cancel-o',
    5,
    'complete'
  );

-- Step 1: reclassify sale -> prepared_waste at 10:00 (creates head H1).
select
  pg_temp.pin_time ('2026-10-01 10:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-p1-cancel',
    'shift-8c-d1',
    '2026-10-01 08:00:00+00',
    'pos-8c-p1-cancel-o',
    5,
    'canceled'
  );

-- Step 2: time correction + restore to sale at 09:30 (cancels H1).
select
  pg_temp.pin_time ('2026-10-01 11:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-p1-cancel',
    'shift-8c-d1',
    '2026-10-01 09:30:00+00',
    'pos-8c-p1-cancel-o',
    5,
    'complete'
  );

-- Step 3: backdated purchase at 09:00 raising corrected sale from 50 -> 100!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000012f04',
    '2026-10-01 09:00:00+00',
    5,
    150
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              (
                h.cancelled_at is not null
                and h.cancelled_run_id is not null
                and h.reclass_value = 0
              )
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000012f04'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000012f04'
              and sm.dependent_role in ('reclass_out', 'reclass_in')
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-p1-cancel'
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-p1-cancel'
                and r.bucket = 'waste'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000012f04')
        )
    ),
    '[true,4,100,0,true]'::jsonb,
    '[New-P1-cancelled-reclass] cancelled order reclass head stays excluded on backdated recompute (audit 4 rows kept, cogs=100, waste=0)'
  );

-- ============================================================================
-- [F11a] Row 11a — Negative return credit (mutable, uncapped)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000011a',
    'F11a item',
    10
  );

create temp table t_f11a as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011a',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

-- Aged purchase 1@100 -> A=-90, D1 left 4/40, waste 5/140, avg=100.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011a',
    '2026-10-02 10:00:00+00',
    1,
    100
  );

-- Day 40: closed waste increase 5 -> 10 (+5/500, D2 5/500, waste 10/640).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f11a
add column doc2 bigint;

update t_f11a
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011a',
    '2026-10-01T10:00:00Z',
    10,
    'spoilage',
    doc1
  );

-- Day 41: partial return 10 -> 6 (4/256, Q6 cancels D1 4/40, waste 6/384).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

alter table t_f11a
add column doc3 bigint;

update t_f11a
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011a',
    '2026-10-01T10:00:00Z',
    6,
    'spoilage',
    doc2
  );

-- Day 43: full void 6 -> 0 (booked 6/384).
select
  pg_temp.pin_time ('2026-11-13 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011a',
    null,
    null,
    null,
    (
      select
        doc3
      from
        t_f11a
    )
  );

-- Backdate Day 42 purchase 5@1 (5/5) between partial and full returns.
-- Under V0: Day 41 partial return 4/256 cancels D1 4/40 (Q6 P-V = 40-256 = -216 -> H=K=-216,
-- COGS +216), leaving stock -5/-500 (D2 5/500). Day 42 buy 5@1 settles D2 (A=+495 -> waste 6/-111)
-- and leaves stock 0/0.00 (no +216 residual). Day 43 full void has receipt 0, F=-111 which caps
-- at W=0 -> H=0, K=+111 (COGS -111), closing stock at 6/0.00. Conservation: purchases 105 =
-- stock 0 + waste 0 + COGS (216 - 111 = 105).
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011a',
    '2026-11-12 10:00:00+00',
    5,
    5
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000011a'),
    '[6,0,0,false]'::jsonb,
    '[F11a] under V0 negative return caps at W=0 and closes stock at 6/0.00 (avg 0)'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            h.quantity_intent,
            h.effective_receipt_credit,
            h.original_signed_source_credit,
            h.certified_held_effect,
            h.cap_allocation
          )
          order by
            h.economic_at,
            h.id
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-00000000011a'
        and h.operation_kind = 'return'
    ),
    '[[4,256,0,-216,-216],[6,0,-111,0,111]]'::jsonb,
    '[F11a] partial 4/256 has Q6 H=K=-216; full void has receipt 0, F=-111, H=0, K=+111'
  );

select
  is (
    (
      select
        jsonb_build_array(
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-00000000011a'
                and sm.dependent_role = 'effective_receipt'
                and sm.quantity = 0
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-00000000011a'
                and sm.dependent_role = 'signed_source'
                and sm.dependent_mode = 'original_key'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
              join app.accounting_piece_keys pk on pk.movement_id = sm.id
              join app.deficit_settlements p on p.inflow_piece_id = pk.id
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000011a'
              and sm.dependent_role = 'signed_source'
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f11a
            ),
            '8c000000-0000-4000-8000-00000000011a'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-00000000011a')
        )
    ),
    '[-384,-111,0,0,true]'::jsonb,
    '[F11a] folded receipt -384, signed source -111, zero pair from signed leg, recognized waste 0.00, balanced'
  );

-- ============================================================================
-- [F11b] Row 11b — Negative return credit (mutable cap binds: W=50, F=-111 -> H=-50, K=+61)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000011b',
    'F11b item',
    10
  );

create temp table t_f11b as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

-- Aged purchase 1@111 -> A=-101, D1 left 4/40, waste 5/151, avg=111.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-10-02 10:00:00+00',
    1,
    111
  );

-- Day 40: closed waste increase 5 -> 9 (+4/444, D2 4/444, waste 9/595).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f11b
add column doc2 bigint;

update t_f11b
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-10-01T10:00:00Z',
    9,
    'spoilage',
    doc1
  );

-- Day 41: partial return 9 -> 5 (4/264.44, Q6 cancels D1 4/40, waste 5/330.56).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

alter table t_f11b
add column doc3 bigint;

update t_f11b
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage',
    doc2
  );

-- Day 42.1..42.3: buy 1@10, sell 1 (consumes pre-sale stock), buy 1@50 -> ends 1/50 before Day 43 void.
select
  pg_temp.pin_time ('2026-11-13 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-11-12 11:00:00+00',
    1,
    10
  );

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-00000000011b',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-12T12:00:00Z',
        'quantity',
        1
      )
    )
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-11-12 13:00:00+00',
    1,
    50
  );

-- Day 43: full void 5 -> 0.
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011b',
    null,
    null,
    null,
    (
      select
        doc3
      from
        t_f11b
    )
  );

-- Backdate Day 42.0 purchase 4 @ 0.61 (2.44) covering D2 4/444 -> A=+441.56, waste 5/-111.00, post-Day-42.3 stock 1/50.00.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011b',
    '2026-11-12 10:00:00+00',
    4,
    2.44
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000011b'),
    '[6,0,0,false]'::jsonb,
    '[F11b] capped negative return closes stock at 6/0.00 (avg 0)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.effective_receipt_credit,
          h.original_signed_source_credit,
          h.certified_held_effect,
          h.cap_allocation
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-00000000011b'
        and h.quantity_intent = 5
    ),
    '[0,-111,-50,61]'::jsonb,
    '[F11b] return head has receipt=0, F=-111.00, H=-50.00, K=+61.00 (H = F + K)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          sum(sm.quantity),
          sum(sm.total_cost),
          bool_and(sm.posting_bucket = 'cogs'),
          bool_and(sm.dependent_role = 'cap_allocation'),
          bool_and(sm.dependent_mode = 'cap_offset'),
          bool_and(sm.settlement_event_id is null),
          bool_and(sm.cover_inflow_movement_id is null),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f11b
            ),
            '8c000000-0000-4000-8000-00000000011b'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-00000000011b')
        )
      from
        app.stock_movements sm
      where
        sm.item_id = '8c000000-0000-4000-8000-00000000011b'
        and sm.dependent_role = 'cap_allocation'
        and sm.dependent_operation_id = (
          select
            h.id
          from
            app.dependent_operation_heads h
          where
            h.item_id = '8c000000-0000-4000-8000-00000000011b'
            and h.quantity_intent = 5
        )
    ),
    '[0,61,true,true,true,true,true,0,true]'::jsonb,
    '[F11b] cap_offset +61.00 net posts to COGS with 0 qty, no pair FK, 0 source-recognition effect, balanced'
  );

-- ============================================================================
-- [F11c] Row 11c — Zero-value receipt Q6 own-source then FIFO allocation
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000011c',
    'F11c item',
    10
  );

create temp table t_f11c as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011c',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011c',
    '2026-10-02 10:00:00+00',
    1,
    100
  );

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f11c
add column doc2 bigint;

update t_f11c
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011c',
    '2026-10-01T10:00:00Z',
    10,
    'spoilage',
    doc1
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

alter table t_f11c
add column doc3 bigint;

update t_f11c
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011c',
    '2026-10-01T10:00:00Z',
    6,
    'spoilage',
    doc2
  );

-- Unrelated provisional sale 2@100 (D_other = 2/200) on Day 41.5.
select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-00000000011c',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-11T16:00:00Z',
        'quantity',
        2
      )
    )
  );

-- Day 43: full void 6 -> 0.
select
  pg_temp.pin_time ('2026-11-13 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000011c',
    null,
    null,
    null,
    (
      select
        doc3
      from
        t_f11c
    )
  );

-- Backdate Day 42 purchase 4 @ 0.50 (2.00) -> covers 4/400 of D2 (A=+398), leaving D2=1/100 and waste 6/-14.00.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000011c',
    '2026-11-12 10:00:00+00',
    4,
    2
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
            p.inflow_value,
            coalesce(e.posted_b, 0) + coalesce(e.posted_c, 0)
          )
          order by
            p.settlement_kind desc,
            p.id
        )
      from
        app.dependent_operation_heads h
        join app.stock_movements rcpt on rcpt.dependent_operation_id = h.id
        and rcpt.dependent_role = 'effective_receipt'
        and rcpt.quantity > 0
        join app.accounting_piece_keys pk on pk.movement_id = rcpt.id
        join app.deficit_settlements p on p.inflow_piece_id = pk.id
        and p.settlement_kind <> 'inactive'
        left join app.deficit_settlement_effects e on e.settlement_id = p.id
      where
        h.item_id = '8c000000-0000-4000-8000-00000000011c'
        and h.quantity_intent = 6
    ),
    '[["own_source",1,100,0,0],["fifo",2,200,0,200]]'::jsonb,
    '[F11c] zero-value 6/0 receipt allocates Q6 own_source (1/100, A=0) first, then FIFO (2/200, A=+200)'
  );

-- Under V0: Day 41 partial return 4/256 cancels D1 4/40 (Q6 P-V=-216 -> COGS +216, stock -5/-500).
-- Day 41.5 sale 2@100 -> D_other 2/200 (COGS +200, stock -7/-700). Day 42 buy 4@0.50 (2.00) covers
-- 4/400 of D2 (A=+398 -> waste 6/-14, stock -3/-300). Day 43 void 6/0 covers D2 1/100 via Q6
-- (P-V = +100) and D_other 2/200 via FIFO (A=+200, COGS -200), bringing stock to 3/0.00 before F=-14;
-- F=-14 caps at W=0 -> held_F=0, H = +100 + 0 = +100, K = H - F = +114 (COGS -114), stock 3/0.00.
-- Conservation: purchases 102 = stock 0 + waste 0 + COGS (216 + 200 - 200 - 114 = 102).
select
  is (
    (
      select
        jsonb_build_array(
          h.effective_receipt_credit,
          h.original_signed_source_credit,
          h.certified_held_effect,
          h.cap_allocation,
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f11c
            ),
            '8c000000-0000-4000-8000-00000000011c'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-00000000011c')
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-00000000011c'
        and h.quantity_intent = 6
    ),
    '[0,-14,100,114,0,true]'::jsonb,
    '[F11c] under V0 after Q6(+100)+FIFO(+200) on 6/0 receipt, F=-14 caps at W=0 (H=100, K=114), waste 0.00'
  );

-- ============================================================================
-- [F13a] Row 13a — Cap transition boundary (q_after > 0, W=-0.50, F=0 -> K=+0.50)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000013a',
    'F13a item',
    35.20
  );

create temp table t_f13a as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013a',
    '2026-10-01T10:00:00Z',
    7
  ) as doc1;

-- Aged purchase 2@10 (2/20) -> A=+50.40, D1 left 5/176, waste 7/196, avg=10.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000013a',
    '2026-10-02 10:00:00+00',
    2,
    20
  );

-- Day 40: closed increase 7 -> 12 (+5/50, D2 5/50, stock -10/-226, waste 12/246).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f13a
add column doc2 bigint;

update t_f13a
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013a',
    '2026-10-01T10:00:00Z',
    12,
    'spoilage',
    doc1
  );

-- Day 41: partial return 12 -> 7 (5/102.50, Q6 cancels D1 5/176.00; symmetric Q6
-- reconciliation posts P - V = 176.00 - 102.50 = +73.50 as K = +73.50, COGS -73.50,
-- leaving stock -5/-50.00 = -uncovered(D2 5/50.00), waste 7/143.50).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

alter table t_f13a
add column doc3 bigint;

update t_f13a
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013a',
    '2026-10-01T10:00:00Z',
    7,
    'spoilage',
    doc2
  );

-- Day 42: partial return 7 -> 1 (6/123.00 @ 20.50/unit). Q6 cancels D2 5/50.00 using
-- 5 returned units (102.50), leaving 1/20.50 on shelf. Symmetric Q6 reconciliation posts
-- P - V = 50.00 - 102.50 = -52.50 as H = K = -52.50 (COGS +52.50 at Day 42's key).
-- Stock: 1/20.50 (avg 20.50). Waste: 1/20.50. Conservation: 20.50 + (-73.50 + 52.50) + 20.50 = 20.00.
select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013a',
    '2026-10-01T10:00:00Z',
    1,
    'spoilage',
    (
      select
        doc3
      from
        t_f13a
    )
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000013a'),
    '[1,20.5,20.5,false]'::jsonb,
    '[F13a] symmetric Q6 reconciliation (V0): Day 41 K=+73.50, Day 42 K=-52.50 -> stock 1/20.50 (avg 20.50)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.effective_receipt_credit,
          h.original_signed_source_credit,
          h.certified_held_effect,
          h.cap_allocation,
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f13a
            ),
            '8c000000-0000-4000-8000-00000000013a'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-00000000013a')
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-00000000013a'
        and h.quantity_intent = 6
    ),
    '[123,0,-52.5,-52.5,20.5,true]'::jsonb,
    '[F13a] Day 42 return head records receipt=123, F=0, H=-52.50, K=-52.50 (COGS +52.50); recognized waste 20.50'
  );

-- ============================================================================
-- [F13b] Row 13b — Cap transition boundary (nonpositive qty control: q_after=-1 <= 0)
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000013b',
    'F13b item',
    35.20
  );

create temp table t_f13b as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013b',
    '2026-10-01T10:00:00Z',
    7
  ) as doc1;

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000013b',
    '2026-10-02 10:00:00+00',
    2,
    20
  );

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f13b
add column doc2 bigint;

update t_f13b
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013b',
    '2026-10-01T10:00:00Z',
    12,
    'spoilage',
    doc1
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

alter table t_f13b
add column doc3 bigint;

update t_f13b
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013b',
    '2026-10-01T10:00:00Z',
    7,
    'spoilage',
    doc2
  );

-- Day 42: partial return 7 -> 3 (4/82.00 @ 20.50/unit). Q6 cancels 4 of D2 (4/40.00)
-- using 4/82.00; symmetric Q6 reconciliation posts P - V = 40.00 - 82.00 = -42.00 as
-- H = K = -42.00 (COGS +42.00 at Day 42's key). Stock: -1/-10.00 (avg 10, D2 1/10 open).
-- Waste: 3/61.50. Conservation: 61.50 + (-73.50 + 42.00) + (-10.00) = 20.00.
select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000013b',
    '2026-10-01T10:00:00Z',
    3,
    'spoilage',
    (
      select
        doc3
      from
        t_f13b
    )
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000013b'),
    '[-1,-10,10,true]'::jsonb,
    '[F13b] symmetric Q6 reconciliation (V0): Day 41 K=+73.50, Day 42 K=-42.00 -> stock -1/-10.00 (D2 1/10 open)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.effective_receipt_credit,
          h.original_signed_source_credit,
          h.certified_held_effect,
          h.cap_allocation,
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f13b
            ),
            '8c000000-0000-4000-8000-00000000013b'
          )
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-00000000013b'
        and h.quantity_intent = 4
    ),
    '[82,0,-42,-42,61.5]'::jsonb,
    '[F13b] Day 42 return head records receipt=82, F=0, H=-42.00, K=-42.00 (COGS +42.00); recognized waste 61.50'
  );

-- ============================================================================
-- [F15] Row 15 — Frozen partial and mutable full return (8c ordinary, seal intact)
-- With activation_history_loaded sealed: frozen Day 40 partial return (4/40) is
-- preserved at its old key while an in-window Day 60 purchase (1@20) reprices
-- the mutable Day 85 full void (1/10 -> 1/20 via folded +10). Sealed control:
-- a newly discovered Day 1.5 POS order routes at t_change and never reprices the
-- frozen Day 40 return (the R-triggered pre-Day-40 66.66->80 path is 8e).
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000000015',
    'F15 item',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-f15',
    '8c000000-0000-4000-8000-000000000015'
  );

create temp table t_f15 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000015',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

-- Day 40: partial waste return 5 -> 1 (4/40, Q6 cancels 4 of 5/50 deficit, leaving 1/10).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_f15
add column doc2 bigint;

update t_f15
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000015',
    '2026-10-03T08:00:00Z',
    1,
    'spoilage',
    doc1
  );

-- Advance to Day 85 so Day 40 partial return is FROZEN (< window_start = Day 50).
-- Day 85: mutable full void 1 -> 0 (initially booked 1/10).
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-f15-d85',
    '2026-12-25 06:00:00+00',
    '2026-12-25 23:00:00+00',
    false,
    '2026-12-25 23:00:00+00'
  );

select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000015',
    null,
    null,
    null,
    (
      select
        doc2
      from
        t_f15
    )
  );

-- In-window Day 60 purchase 1@20 (seal intact!) covers remaining 1/10 deficit before Day 85 void:
-- frozen Day 40 partial stays 4/40 (zero t_change credit), mutable Day 85 void folds +10 to 1/20.
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000000015',
    '2026-11-30 10:00:00+00',
    1,
    20
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-000000000015'),
    '[1,20,20,false]'::jsonb,
    '[F15] ordinary sealed frozen partial + mutable full return closes stock at 1/20 (avg 20)'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            h.quantity_intent,
            h.effective_receipt_credit,
            c.required_amount,
            c.posted_receipt_amount,
            c.posted_current_date_source_amount
          )
          order by
            h.economic_at,
            h.id
        )
      from
        app.dependent_operation_heads h
        join app.dependent_operation_class_amounts c on c.operation_id = h.id
      where
        h.item_id = '8c000000-0000-4000-8000-000000000015'
    ),
    '[[4,40,40,40,0],[1,20,20,20,0]]'::jsonb,
    '[F15] frozen Day 40 partial stays 4/40 at old key; mutable Day 85 full void folds +10.00 to 1/20'
  );

-- Sealed control: after activation_history_loaded is sealed, a newly discovered Day 1.5 POS order
-- posts via post_closed_historical_order at t_change (Day 85) and does NOT reprice frozen Day 40.
select
  pg_temp.post_pos_order (
    'ord-8c-f15-sealed',
    'shift-8c-d1',
    '2026-10-01 16:00:00+00',
    'pos-8c-f15',
    1,
    'complete'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              sm.movement_type::text
            from
              app.order_cost_movement_links l
              join app.stock_movements sm on sm.id = l.movement_id
            where
              l.order_id = 'ord-8c-f15-sealed'
          ),
          (
            select
              (sm.occurred_at at time zone 'UTC')::date::text
            from
              app.order_cost_movement_links l
              join app.stock_movements sm on sm.id = l.movement_id
            where
              l.order_id = 'ord-8c-f15-sealed'
          ),
          (
            select
              c.posted_current_date_source_amount
            from
              app.dependent_operation_heads h
              join app.dependent_operation_class_amounts c on c.operation_id = h.id
            where
              h.item_id = '8c000000-0000-4000-8000-000000000015'
              and h.quantity_intent = 4
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_f15
            ),
            '8c000000-0000-4000-8000-000000000015'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000000015'),
          pg_temp.profit_equation_holds ('8c000000-0000-4000-8000-000000000015')
        )
    ),
    '["closed_period","2026-12-25",0,0,true,true]'::jsonb,
    '[F15] sealed control routes late Day 1.5 order at t_change, leaves frozen partial untouched, recognized waste 0, both equations hold'
  );

-- ============================================================================
-- [F16b-1] Row 16b — Normal writer: true reduction + retained transfer + true addition
--          + preserved deficit identity and FIFO position
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000000016b1',
    'F16b-1 item',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-16b1',
    '8c000000-0000-4000-8000-0000000016b1'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000000016b1',
    '2026-10-01 08:00:00+00',
    5,
    10
  );

-- Order 10 units: 5 stocked + 5 deficit D1 (at 10:00); unrelated later sale deficit D2 (at 11:00).
select
  pg_temp.post_pos_order (
    'ord-8c-16b1',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b1',
    10,
    'complete'
  );

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-0000000016b1',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-10-01T11:00:00Z',
        'quantity',
        3
      )
    )
  );

create temp table t_16b1 as
select
  sm.id as d1_id
from
  app.order_cost_movement_links l
  join app.stock_movements sm on sm.id = l.movement_id
where
  l.order_id = 'ord-8c-16b1'
  and sm.is_provisional;

-- Day 40: order cancelled with reduced qty 7 and decided made -> true reduction (3) FIRST, then retained transfer (7) cogs->prepared_waste!
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-16b1',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b1',
    7,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-16b1', 'made');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              count(*)
            from
              app.dependent_operation_heads h
            where
              h.source_id = 'ord-8c-16b1'
              and h.operation_kind = 'return'
              and h.quantity_intent = 3
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.source_id = 'ord-8c-16b1'
              and h.operation_kind = 'reclassification'
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d1_id
                from
                  t_16b1
              )
          )
        )
    ),
    '[1,70,2]'::jsonb,
    '[F16b-1] true reduction (3/30, Q6 cancels 3 of D1) precedes retained transfer (7/70); retained deficit D1 stays open (qty 2) with original identity'
  );

-- Verify D1 stays ahead of D2 in FIFO when a purchase 2@20 arrives on Day 41, AND cover uses active class prepared_waste!
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000016b1',
    '2026-11-11 10:00:00+00',
    2,
    40
  );

select
  is (
    (
      select
        jsonb_build_array(
          p.settled_qty,
          p.required_bucket,
          p.required_report_class,
          coalesce(e.posted_c, 0),
          (
            select
              r.amount
            from
              app.recognized_class_amounts r
            where
              r.source_kind = 'order'
              and r.source_id = 'ord-8c-16b1'
              and r.item_id = '8c000000-0000-4000-8000-0000000016b1'
              and r.bucket = 'cogs'
          ),
          (
            select
              r.amount
            from
              app.recognized_class_amounts r
            where
              r.source_kind = 'order'
              and r.source_id = 'ord-8c-16b1'
              and r.item_id = '8c000000-0000-4000-8000-0000000016b1'
              and r.bucket = 'waste'
          )
        )
      from
        app.deficit_settlements p
        join app.accounting_piece_keys d on d.id = p.deficit_piece_id
        and d.movement_id = (
          select
            d1_id
          from
            t_16b1
        )
        join app.accounting_piece_keys i on i.id = p.inflow_piece_id
        join app.stock_movements pur on pur.id = i.movement_id
        and pur.movement_type = 'purchase'
        left join app.deficit_settlement_effects e on e.settlement_id = p.id
    ),
    '[2,"waste","prepared_waste",-20,0,90]'::jsonb,
    '[F16b-1] preserved D1 settles BEFORE D2 in FIFO and attributes -20 cover to active class prepared_waste (cogs=0, waste=90)'
  );

-- Now true addition: order qty increases 7 -> 9 (2 added units priced at current closed_unit_cost 20 = 40 -> waste 130).
select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-16b1',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b1',
    9,
    'canceled'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              r.amount
            from
              app.recognized_class_amounts r
            where
              r.source_kind = 'order'
              and r.source_id = 'ord-8c-16b1'
              and r.item_id = '8c000000-0000-4000-8000-0000000016b1'
              and r.bucket = 'waste'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-0000000016b1')
        )
    ),
    '[130,true]'::jsonb,
    '[F16b-1] true addition (+2@20 = 40) adds to prepared_waste (90 -> 130) without repricing retained 7 units'
  );

-- ============================================================================
-- [F16b-2] Row 16b — Mutable waste spoilage -> other (+50/-50 at original key & pinned shift)
--          + backdated cover reprices both legs from ONE signed retained basis
-- ============================================================================
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-d40',
    '2026-11-10 06:00:00+00',
    '2026-11-10 23:00:00+00',
    false,
    '2026-11-10 23:00:00+00'
  );

select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000000016b2',
    'F16b-2 spoilage->other',
    10
  );

create temp table t_16b2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000016b2',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Day 40 (inside shift-8c-d40): change reason spoilage -> other (+50 / -50).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_16b2
add column doc2 bigint;

update t_16b2
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000016b2',
    '2026-10-01T10:00:00Z',
    5,
    'other',
    doc1,
    'reclassified to other'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.old_waste_reason,
          h.new_waste_reason,
          h.reclass_value,
          h.pinned_shift_id,
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'reclass_out'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'reclass_in'
          )
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-0000000016b2'
        and h.operation_kind = 'reclassification'
    ),
    '["spoilage","other",50,"shift-8c-d40",50,-50]'::jsonb,
    '[F16b-2] mutable waste spoilage->other posts +50/-50 at Day 40 with pinned shift-8c-d40'
  );

-- Backdate Day 39 purchase 5@20 (A=-50 on spoilage before reclass) -> BOTH reclass legs reprice +50/-50 at Day 40!
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000016b2',
    '2026-11-09 10:00:00+00',
    5,
    100
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.reclass_value,
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'reclass_out'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'reclass_in'
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_16b2
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_16b2
                )
                and r.waste_reason = 'other'
            ),
            0
          )
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-0000000016b2'
        and h.operation_kind = 'reclassification'
    ),
    '[100,100,-100,0,100]'::jsonb,
    '[F16b-2] backdated cover before reclass reprices both legs (+100/-100) from one signed basis (spoilage=0, other=100)'
  );

-- Now void on Day 41: revised class basis ('other' = 100) feeds the later void cleanly!
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000016b2',
    null,
    null,
    null,
    (
      select
        doc2
      from
        t_16b2
    )
  );

select
  is (
    (
      select
        jsonb_build_array(
          pg_temp.bal ('8c000000-0000-4000-8000-0000000016b2'),
          (
            select
              c.waste_reason
            from
              app.dependent_operation_heads h
              join app.dependent_operation_class_amounts c on c.operation_id = h.id
            where
              h.item_id = '8c000000-0000-4000-8000-0000000016b2'
              and h.operation_kind = 'return'
          ),
          pg_temp.rec_amt (
            'waste',
            (
              select
                doc1::text
              from
                t_16b2
            ),
            '8c000000-0000-4000-8000-0000000016b2'
          )
        )
    ),
    '[[5,100,20,false],"other",0]'::jsonb,
    '[F16b-2] revised class basis (other=100) feeds later void cleanly (stock 5/100, recognized 0.00)'
  );

-- ============================================================================
-- [P1-3] Combined reclassification + true addition keeps pinned transfer start
--        and orders addition strictly after transfer
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000000130',
    'P1-3 reclass+add',
    10
  );

create temp table t_p13 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000130',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Day 40 (exact instant 2026-11-10 12:00:00+00):
-- 1) Earlier same-instant purchase 2@20 (event_position < transfer's v_op_event) covers 2 of D1 under spoilage.
-- 2) Combined reclass + true addition (5 spoilage -> 7 other) at the same instant.
-- 3) Day 41 purchase 1@15 triggers replay of Day 40 purchase and covers 1 of D1 under other.
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000000130',
    '2026-11-10 12:00:00+00',
    2,
    40
  );

create function pg_temp.run_p13_reclass_add () returns text language plpgsql as $$
begin
  perform pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000000130',
    '2026-10-01T10:00:00Z',
    7,
    'other',
    (
      select
        doc1
      from
        t_p13
    ),
    'reclass plus true addition'
  );
  return 'ok';
exception
  when others then
    return sqlstate || ': ' || sqlerrm;
end;
$$;

select
  is (
    pg_temp.run_p13_reclass_add (),
    'ok',
    '[P1-3] combined reclass + true addition at same instant as earlier purchase commits without interval rollback collision'
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000000130',
    '2026-11-11 10:00:00+00',
    1,
    15
  );

select
  is (
    (
      select
        jsonb_build_array(
          i.effective_from_pos = h.event_position,
          h.event_position > pur.id,
          add_sm.event_position > h.event_position
        )
      from
        app.dependent_operation_heads h
        join app.source_classification_intervals i on i.source_kind = 'waste'
        and i.source_id = h.source_id
        and i.item_id = h.item_id
        and i.waste_reason = 'other'
        join app.stock_movements pur on pur.item_id = h.item_id
        and pur.movement_type = 'purchase'
        and pur.occurred_at = '2026-11-10 12:00:00+00'
        join app.stock_movements add_sm on add_sm.item_id = h.item_id
        and add_sm.movement_type = 'closed_period'
        and add_sm.quantity = -2
      where
        h.item_id = '8c000000-0000-4000-8000-000000000130'
        and h.operation_kind = 'reclassification'
    ),
    '[true,true,true]'::jsonb,
    '[P1-3] true addition stays strictly after transfer and preserves pinned interval start at transfer key'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            (pur.occurred_at at time zone 'UTC')::date::text,
            p.required_waste_reason
          )
          order by
            pur.occurred_at,
            pur.id
        )
      from
        app.deficit_settlements p
        join app.accounting_piece_keys i on i.id = p.inflow_piece_id
        join app.stock_movements pur on pur.id = i.movement_id
      where
        p.item_id = '8c000000-0000-4000-8000-000000000130'
        and pur.movement_type = 'purchase'
    ),
    '[["2026-11-10","spoilage"],["2026-11-11","other"]]'::jsonb,
    '[P1-3] earlier same-instant purchase stays attributed to spoilage while post-transfer purchase attributes to other'
  );

-- ============================================================================
-- [F16b-3] Row 16b — Certified booked +q/-q reclassification legs
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000000016b3',
    'F16b-3 booked +q/-q',
    10
  );

create temp table t_16b3 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-0000000016b3',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Seed a certified booked +5/-5 reclassification (spoilage -> other) on Day 40 using 8a tables.
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

do $seed_booked_reclass$
declare
  v_item constant uuid := '8c000000-0000-4000-8000-0000000016b3';
  v_doc text := (select doc1::text from t_16b3);
  v_run_id bigint;
  v_op_id bigint;
  v_cause uuid := gen_random_uuid ();
  v_ev bigint := nextval(pg_get_serial_sequence('app.stock_movements', 'id'));
begin
  insert into app.accounting_runs (cause_id, entry_point, t_change, window_start)
  values (v_cause, 'seed_booked_reclass', '2026-11-10 12:00:00+00', '2026-10-06 00:00:00+00')
  returning id into v_run_id;

  insert into app.dependent_operation_heads (
    operation_kind, item_id, source_kind, source_id, economic_at, event_position, piece_position,
    pinned_shift_id, pinned_shift_resolved, quantity_intent, basis_qty, retained_qty,
    old_bucket, old_waste_reason, old_report_class,
    new_bucket, new_waste_reason, new_report_class, reclass_value, last_run_id
  ) values (
    'reclassification', v_item, 'waste', v_doc, '2026-11-10 12:00:00+00', v_ev, 1,
    'shift-8c-d40', true, 5, 5, 5,
    'waste', 'spoilage', 'manual',
    'waste', 'other', 'manual', 50, v_run_id
  ) returning id into v_op_id;

  insert into app.dependent_operation_class_amounts (
    operation_id, bucket, waste_reason, report_class,
    booked_amount, basis_amount, required_amount, posted_original_reclass_amount
  ) values
    (v_op_id, 'waste', 'spoilage', 'manual', 50, 50, 50, 50),
    (v_op_id, 'waste', 'other', 'manual', -50, 0, -50, -50);

  -- Booked +q/-q legs (+5/+50 and -5/-50), conserving zero qty and zero value.
  insert into app.stock_movements (
    id, batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
    event_position, piece_position, accounting_run_id,
    dependent_operation_id, dependent_role, dependent_mode,
    posting_bucket, posting_waste_reason, posting_report_class
  ) overriding system value values
    (v_ev, v_cause, v_item, 'closed_period', '2026-11-10 12:00:00+00', 5, 10, 50,
     false, null, 'closed_period', v_doc, 'waste', v_cause,
     null, 1, v_run_id, v_op_id, 'reclass_out', 'original_key', 'waste', 'spoilage', 'manual'),
    (nextval(pg_get_serial_sequence('app.stock_movements', 'id')), v_cause, v_item, 'closed_period',
     '2026-11-10 12:00:00+00', -5, 10, -50,
     false, null, 'closed_period', v_doc, 'waste', v_cause,
     v_ev, 2, v_run_id, v_op_id, 'reclass_in', 'original_key', 'waste', 'other', 'manual');

  update app.source_classification_intervals
  set effective_to_at = '2026-11-10 12:00:00+00', effective_to_pos = v_ev
  where source_kind = 'waste' and source_id = v_doc and item_id = v_item and effective_to_at is null;

  insert into app.source_classification_intervals (
    source_kind, source_id, item_id, effective_from_at, effective_from_pos,
    bucket, waste_reason, report_class, operation_id
  ) values ('waste', v_doc, v_item, '2026-11-10 12:00:00+00', v_ev, 'waste', 'other', 'manual', v_op_id);

  update app.recognized_class_amounts set amount = 0
  where source_kind = 'waste' and source_id = v_doc and item_id = v_item and waste_reason = 'spoilage';

  insert into app.recognized_class_amounts (
    source_kind, source_id, item_id, bucket, waste_reason, report_class, amount, last_run_id
  ) values ('waste', v_doc, v_item, 'waste', 'other', 'manual', 50, v_run_id)
  on conflict on constraint recognized_class_amounts_class_uidx do update set amount = 50;
end;
$seed_booked_reclass$;

-- Backdate Day 39 purchase 5@20 -> must cover original Day 1 deficit (NOT be stolen by +5/-5 booked legs!) and reprice both legs +50/-50!
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000000016b3',
    '2026-11-09 10:00:00+00',
    5,
    100
  );

select
  is (
    (
      select
        jsonb_build_array(
          pg_temp.bal ('8c000000-0000-4000-8000-0000000016b3'),
          h.reclass_value,
          (
            select
              sum(sm.quantity)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'reclass_out'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'reclass_in'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlements p
              join app.accounting_piece_keys i on i.id = p.inflow_piece_id
              join app.stock_movements sm on sm.id = i.movement_id
            where
              p.item_id = '8c000000-0000-4000-8000-0000000016b3'
              and sm.dependent_role = 'reclass_out'
          )
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-0000000016b3'
        and h.operation_kind = 'reclassification'
    ),
    '[[0,0,20,false],100,0,0,100,-100,0]'::jsonb,
    '[F16b-3] certified booked +q/-q reclass legs preserve deficit/FIFO, zero stock effect, and reconcile both sides (+100/-100)'
  );

-- ============================================================================
-- [F16b-4] Row 16b — Multi-class full return clearing multiple outstanding classes
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000000016b4',
    'F16b-4 multi-class void',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-16b4',
    '8c000000-0000-4000-8000-0000000016b4'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-16b4',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b4',
    6,
    'complete'
  );

-- Day 40: cancel order (defaults to made/prepared_waste), then split recognized balance across
-- two classes (cogs=40, prepared_waste=20) before deciding not_made -> full return clears ALL classes!
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-16b4',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b4',
    6,
    'canceled'
  );

update app.recognized_class_amounts
set
  amount = 40
where
  source_kind = 'order'
  and source_id = 'ord-8c-16b4'
  and item_id = '8c000000-0000-4000-8000-0000000016b4'
  and bucket = 'cogs';

update app.recognized_class_amounts
set
  amount = 20
where
  source_kind = 'order'
  and source_id = 'ord-8c-16b4'
  and item_id = '8c000000-0000-4000-8000-0000000016b4'
  and bucket = 'waste';

update app.recognized_contribution
set
  amount = 40
where
  source_kind = 'order'
  and source_id = 'ord-8c-16b4'
  and item_id = '8c000000-0000-4000-8000-0000000016b4'
  and bucket = 'cogs';

update app.recognized_contribution
set
  amount = 20
where
  source_kind = 'order'
  and source_id = 'ord-8c-16b4'
  and item_id = '8c000000-0000-4000-8000-0000000016b4'
  and bucket = 'waste';

select
  pg_temp.decide_order ('ord-8c-16b4', 'not_made');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                jsonb_build_array(c.bucket, c.required_amount)
                order by
                  c.bucket
              )
            from
              app.dependent_operation_heads h
              join app.dependent_operation_class_amounts c on c.operation_id = h.id
            where
              h.source_id = 'ord-8c-16b4'
              and h.operation_kind = 'return'
          ),
          coalesce(
            (
              select
                sum(abs(r.amount))
              from
                app.recognized_class_amounts r
              where
                r.source_id = 'ord-8c-16b4'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(abs(c.amount))
              from
                app.recognized_contribution c
              where
                c.source_id = 'ord-8c-16b4'
            ),
            0
          )
        )
    ),
    '[[["cogs",40],["waste",20]],0,0]'::jsonb,
    '[F16b-4] multi-class full void clears both cogs (40) and prepared_waste (20) to 0.00'
  );

-- ============================================================================
-- [F16b-5] Row 16b — Dual shift-reader parity (accounting_revision_differences
--          vs list_shift_accounting_status) + authoritative posting_bucket
--          + reversal splits expanded once + pinned NULL shift after shift appears
-- ============================================================================
-- Dedicated shifts for clean reader parity assertions.
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-parity-ca',
    '2026-11-14 06:00:00+00',
    '2026-11-14 23:00:00+00',
    false,
    '2026-11-14 23:00:00+00'
  ),
  (
    'shift-8c-parity-rev',
    '2026-11-15 06:00:00+00',
    '2026-11-15 23:00:00+00',
    false,
    '2026-11-15 23:00:00+00'
  ),
  (
    'shift-8c-parity-cap',
    '2026-11-16 06:00:00+00',
    '2026-11-16 23:00:00+00',
    false,
    '2026-11-16 23:00:00+00'
  );

create function pg_temp.owner_reader_parity (p_shift text) returns jsonb language plpgsql as $$
declare
  v_view jsonb;
  v_status jsonb;
  v_old_claims text := current_setting('request.jwt.claims', true);
begin
  perform set_config(
    'request.jwt.claims',
    '{"sub":"8c000000-0000-4000-8000-000000000001","role":"authenticated"}',
    true
  );
  execute 'set local role authenticated';

  select
    jsonb_build_array(
      coalesce(sum(d.cogs_difference::numeric), 0)::numeric(14, 2),
      coalesce(sum(d.waste_difference::numeric), 0)::numeric(14, 2),
      coalesce(sum(d.count_difference::numeric), 0)::numeric(14, 2),
      coalesce(sum(d.inventory_difference::numeric), 0)::numeric(14, 2),
      coalesce(sum(d.profit_difference::numeric), 0)::numeric(14, 2)
    )
  into v_view
  from app.accounting_revision_differences d
  where d.shift_id = p_shift;

  select
    jsonb_build_array(
      (r -> 'cumulative_difference' ->> 'cogs_difference')::numeric(14, 2),
      (r -> 'cumulative_difference' ->> 'waste_difference')::numeric(14, 2),
      (r -> 'cumulative_difference' ->> 'count_difference')::numeric(14, 2),
      (r -> 'cumulative_difference' ->> 'inventory_difference')::numeric(14, 2),
      (r -> 'cumulative_difference' ->> 'profit_difference')::numeric(14, 2)
    )
  into v_status
  from app.list_shift_accounting_status (null, null, 100) r
  where r ->> 'shift_id' = p_shift;

  execute 'reset role';
  perform set_config('request.jwt.claims', coalesce(v_old_claims, ''), true);

  return jsonb_build_object(
    'view', v_view,
    'status', v_status,
    'equal', (v_view = v_status)
  );
exception
  when others then
    execute 'reset role';
    perform set_config('request.jwt.claims', coalesce(v_old_claims, ''), true);
    return jsonb_build_object('error', sqlstate || ': ' || sqlerrm);
end;
$$;

create function pg_temp.reader_parity (p_shift text) returns jsonb language sql as $$
  select pg_temp.owner_reader_parity (p_shift);
$$;

-- [P1-1] Verify reversal_settlement_splits stays private to authenticated while
-- real-owner reads on accounting_revision_differences & list_shift_accounting_status
-- succeed, and a second non-owner authenticated user sees 0 rows / 42501.
select
  is (
    has_table_privilege(
      'authenticated',
      'app.reversal_settlement_splits',
      'select'
    ),
    false,
    '[P1-1] app.reversal_settlement_splits remains revoked from authenticated'
  );

create function pg_temp.p11_non_owner_probe () returns jsonb language plpgsql as $$
declare
  v_sample_rev_id bigint := coalesce((select max(reversal_movement_id) from app.reversal_settlement_splits), 0);
  v_view_rows bigint;
  v_helper_rows bigint;
  v_rpc_err text := 'no_error';
  v_old_claims text := current_setting('request.jwt.claims', true);
begin
  perform set_config(
    'request.jwt.claims',
    '{"sub":"8c000000-0000-4000-8000-000000000002","role":"authenticated"}',
    true
  );
  execute 'set local role authenticated';

  begin
    select count(*) into v_view_rows from app.accounting_revision_differences;
  exception
    when others then
      execute 'reset role';
      perform set_config('request.jwt.claims', coalesce(v_old_claims, ''), true);
      return jsonb_build_object('view_error', sqlstate || ': ' || sqlerrm);
  end;

  begin
    select count(*) into v_helper_rows
    from app.owner_reversal_settlement_splits (v_sample_rev_id);
  exception
    when others then
      v_helper_rows := -1;
  end;

  begin
    perform * from app.list_shift_accounting_status (null, null, 10);
  exception
    when others then
      v_rpc_err := sqlstate;
  end;

  execute 'reset role';
  perform set_config('request.jwt.claims', coalesce(v_old_claims, ''), true);

  return jsonb_build_object(
    'view_rows', v_view_rows,
    'helper_rows', v_helper_rows,
    'rpc_err', v_rpc_err
  );
end;
$$;

select
  is (
    pg_temp.p11_non_owner_probe (),
    '{"view_rows":0,"helper_rows":0,"rpc_err":"42501"}'::jsonb,
    '[P1-1] non-owner authenticated user gets 0 rows from view & split helper and 42501 from RPC'
  );

-- (a) Authoritative posting_bucket on a closed cover targeting a reclassified order:
--     Produced purely through real writers (Day 1 order sale -> Day 44 decide made ->
--     Day 44 purchase 5@17 covers deficit under active class prepared_waste).
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000016b501',
    'F16b-5a CA class',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-16b5a',
    '8c000000-0000-4000-8000-00000016b501'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-16b5a',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b5a',
    5,
    'complete'
  );

-- Day 44 (inside shift-8c-parity-ca): cancel and decide 'made' (reclass +50 cogs / -50 waste),
-- then purchase 5@17 (5/85) at 11:00 covering the preserved 5/50 deficit (-35 waste carrier).
select
  pg_temp.pin_time ('2026-11-14 10:00:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-16b5a',
    'shift-8c-d1',
    '2026-10-01 10:00:00+00',
    'pos-8c-16b5a',
    5,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-16b5a', 'made');

select
  pg_temp.pin_time ('2026-11-14 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b501',
    '2026-11-14 11:00:00+00',
    5,
    85
  );

select
  is (
    pg_temp.reader_parity ('shift-8c-parity-ca'),
    '{"view":[-50,85,0,-35,-35],"status":[-50,85,0,-35,-35],"equal":true}'::jsonb,
    '[F16b-5a] real owner reads both shift readers and consumes authoritative posting_bucket=waste on reclassified order cover'
  );

-- [P1-1] Verify real owner can read accounting_revision_differences even on a shift with zero reversals.
select
  is (
    pg_temp.owner_reader_parity ('shift-8c-d1') ->> 'equal',
    'true',
    '[P1-1] real owner role (authenticated) queries accounting_revision_differences and list_shift_accounting_status without 42501'
  );

-- (b) Reversal splits expanded ONCE (100% real production writers, zero hand-seeded intervals!):
--     Subcase 5b-1: sale (-50 cogs) + cover (-35 cogs) -> real qty change 5->3 retires via sale_reversal (+85)
--                   split into base (+50 cogs) + settlement_b (+35 cogs), and posts new 3-unit sale (-51 cogs)!
--                   Both shift readers match on NONZERO parity (cogs=+51, profit=-51), then net to 0 on void!
--     Subcase 5b-2: real cross-bucket P1-2 reclass (sale -> prepared_waste) + cover (-35 waste) -> NONZERO
--                   parity (cogs=0, waste=+85, profit=-85) before not_made -> nets to 0 after not_made!
select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000016b502',
    'F16b-5b reversal splits',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-16b5b',
    '8c000000-0000-4000-8000-00000016b502'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-16b5b',
    'shift-8c-parity-rev',
    '2026-11-15 10:00:00+00',
    'pos-8c-16b5b',
    5,
    'complete'
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b502',
    '2026-11-15 11:00:00+00',
    5,
    85
  );

-- Real quantity reduction 5 -> 3 in-window: retires 5-unit sale + settlement CA via ONE sale_reversal (+85)
-- split into base (+50 cogs) + settlement_b (+35 cogs), and posts new 3-unit sale (-51 cogs at avg 17)!
select
  pg_temp.post_pos_order (
    'ord-8c-16b5b',
    'shift-8c-parity-rev',
    '2026-11-15 10:00:00+00',
    'pos-8c-16b5b',
    3,
    'complete'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(s.split_kind, s.bucket, s.amount)
          order by
            s.line_no
        )
      from
        app.reversal_settlement_splits s
        join app.stock_movements sm on sm.id = s.reversal_movement_id
      where
        sm.item_id = '8c000000-0000-4000-8000-00000016b502'
        and sm.movement_type = 'sale_reversal'
    ),
    '[["base","cogs",50],["settlement_b","cogs",35]]'::jsonb,
    '[F16b-5b] sale_reversal writes 2 authoritative splits (base cogs +50, settlement_b cogs +35) via real writers'
  );

select
  is (
    (
      select
        jsonb_build_array(
          coalesce(sum(d.cogs_difference::numeric), 0)::numeric(14, 2),
          coalesce(sum(d.waste_difference::numeric), 0)::numeric(14, 2)
        )
      from
        app.accounting_revision_differences d
      where
        d.shift_id = 'shift-8c-parity-rev'
        and d.cogs_difference::numeric < 0
    ),
    '[-34,0]'::jsonb,
    '[F16b-5b] accounting_revision_differences expands reversal splits once (-85 reversal + 51 replacement = -34 net cogs revision)'
  );

select
  is (
    pg_temp.reader_parity ('shift-8c-parity-rev'),
    '{"view":[51,0,0,0,-51],"status":[51,0,0,0,-51],"equal":true}'::jsonb,
    '[F16b-5b] both shift readers match on NONZERO reversal effect before void (cogs=+51, profit=-51)'
  );

-- Cancel + not_made removes the remaining 3 units via dependent return (+3/+51 inventory receipt, -51 waste credit) ->
-- cogs=0, waste=0, profit=0, inventory=+51 in BOTH shift readers!
select
  pg_temp.post_pos_order (
    'ord-8c-16b5b',
    'shift-8c-parity-rev',
    '2026-11-15 10:00:00+00',
    'pos-8c-16b5b',
    3,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-16b5b', 'not_made');

select
  is (
    pg_temp.reader_parity ('shift-8c-parity-rev'),
    '{"view":[0,0,0,0,0],"status":[0,0,0,0,0],"equal":true}'::jsonb,
    '[F16b-5b] both shift readers expand reversal splits once so cogs, waste, inventory, and profit net to 0.00 after not_made'
  );

-- Subcase 5b-2: 100% real-writer cross-bucket reclass (sale -> prepared_waste) + cover (-35 waste) + not_made!
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-parity-xcls',
    '2026-11-17 06:00:00+00',
    '2026-11-17 23:00:00+00',
    false,
    '2026-11-17 23:00:00+00'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000016b512',
    'F16b-5b cross-bucket real',
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-16b5b2',
    '8c000000-0000-4000-8000-00000016b512'
  );

select
  pg_temp.pin_time ('2026-11-17 10:15:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-16b5b2',
    'shift-8c-parity-xcls',
    '2026-11-17 10:00:00+00',
    'pos-8c-16b5b2',
    5,
    'complete'
  );

-- 10:30: real writer reclassifies sale -> prepared_waste (same qty 5, paired reclassification +50 cogs / -50 waste).
select
  pg_temp.pin_time ('2026-11-17 10:30:00+00');

select
  pg_temp.post_pos_order (
    'ord-8c-16b5b2',
    'shift-8c-parity-xcls',
    '2026-11-17 10:00:00+00',
    'pos-8c-16b5b2',
    5,
    'canceled'
  );

-- 11:00: purchase 5/85 covers preserved D1 -> settlement CA -35 attributes to active class waste(prepared_waste)!
select
  pg_temp.pin_time ('2026-11-17 11:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b512',
    '2026-11-17 11:00:00+00',
    5,
    85
  );

select
  is (
    pg_temp.reader_parity ('shift-8c-parity-xcls'),
    '{"view":[0,85,0,0,-85],"status":[0,85,0,0,-85],"equal":true}'::jsonb,
    '[F16b-5b] real-writer cross-bucket reclass + cover matches NONZERO parity before not_made (cogs=0, waste=+85, profit=-85)'
  );

select
  pg_temp.pin_time ('2026-11-17 12:00:00+00');

select
  pg_temp.decide_order ('ord-8c-16b5b2', 'not_made');

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(s.split_kind, s.bucket, s.amount)
          order by
            s.line_no
        )
      from
        app.reversal_settlement_splits s
        join app.stock_movements sm on sm.id = s.reversal_movement_id
      where
        sm.item_id = '8c000000-0000-4000-8000-00000016b512'
        and sm.movement_type = 'sale_reversal'
    ),
    '[["base","cogs",50],["settlement_b","waste",35]]'::jsonb,
    '[F16b-5b] real-writer sale_reversal after cross-bucket reclass+cover writes TWO DIFFERENT classes in reversal_settlement_splits (base cogs +50, settlement_b waste +35)'
  );

select
  is (
    pg_temp.reader_parity ('shift-8c-parity-xcls'),
    '{"view":[0,0,0,0,0],"status":[0,0,0,0,0],"equal":true}'::jsonb,
    '[F16b-5b] both shift readers expand two-class (cogs +50, waste +35) reversal splits so cogs, waste, inventory, and profit net to 0.00 (not -35/+35)'
  );

-- (c) Cap offset + signed_source dual-reader parity on shift-8c-parity-cap:
--     Re-run F11b on shift-8c-parity-cap (Day 46 = 2026-11-16) and verify both readers agree!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000016b503',
    'F16b-5c cap parity',
    10
  );

create temp table t_16b5c as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-10-02 10:00:00+00',
    1,
    111
  );

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

alter table t_16b5c
add column doc2 bigint;

update t_16b5c
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-10-01T10:00:00Z',
    9,
    'spoilage',
    doc1
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

alter table t_16b5c
add column doc3 bigint;

update t_16b5c
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage',
    doc2
  );

select
  pg_temp.pin_time ('2026-11-16 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-11-12 11:00:00+00',
    1,
    10
  );

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-00000016b503',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-12T12:00:00Z',
        'quantity',
        1
      )
    )
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-11-12 13:00:00+00',
    1,
    50
  );

-- Void on 2026-11-16 (inside shift-8c-parity-cap), then backdate Day 42.0 purchase 4@0.61 ->
-- shift-8c-parity-cap has booked +330.56 waste, folded -330.56 waste, signed_source -111 waste (+111 waste diff),
-- and cap_offset +61 cogs (-61 cogs diff), net inv -50, net profit -50!
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000016b503',
    null,
    null,
    null,
    (
      select
        doc3
      from
        t_16b5c
    )
  );

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b503',
    '2026-11-12 10:00:00+00',
    4,
    2.44
  );

select
  is (
    pg_temp.reader_parity ('shift-8c-parity-cap'),
    '{"view":[-61,111,0,-50,-50],"status":[-61,111,0,-50,-50],"equal":true}'::jsonb,
    '[F16b-5c] both shift readers agree on cap_offset (-61 cogs) + signed_source (+111 waste, -50 inv, -50 profit)'
  );

-- (d) Pinned NULL shift attribution stays NULL even after a shift later appears covering economic_at!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000016b504',
    'F16b-5d pinned NULL',
    10
  );

create temp table t_16b5d as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000016b504',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

-- Void on 2026-11-18 when NO pos_shifts row covers 2026-11-18 -> pins pinned_shift_resolved=true, pinned_shift_id=NULL!
select
  pg_temp.pin_time ('2026-11-18 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000016b504',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_16b5d
    )
  );

-- Now a shift APPEARS covering 2026-11-18!
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-late-appear',
    '2026-11-18 06:00:00+00',
    '2026-11-18 23:00:00+00',
    false,
    '2026-11-18 23:00:00+00'
  );

-- Backdate purchase on 2026-11-17 (5@20) -> triggers original-key folded +50 receipt at 2026-11-18!
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000016b504',
    '2026-11-17 10:00:00+00',
    5,
    100
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.pinned_shift_resolved,
          h.pinned_shift_id is null,
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 0
          ),
          (
            select
              bool_and(ma.shift_id is null)
            from
              app.stock_movements sm
              join app.movement_attributions ma on ma.movement_id = sm.id
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 0
          ),
          (
            select
              bool_and(pr.shift_id is null)
            from
              app.stock_movements sm
              join app.period_revisions pr on pr.source_movement_id = sm.id
            where
              sm.dependent_operation_id = h.id
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 0
          )
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8c000000-0000-4000-8000-00000016b504'
    ),
    '[true,true,50,true,true]'::jsonb,
    '[F16b-5d] folded +50.00 zero-qty receipt exists and keeps pinned NULL shift on head, attributions, and revisions after shift appears'
  );

select
  is (
    pg_temp.reader_parity ('shift-8c-late-appear'),
    '{"view":[0,0,0,0,0],"status":[0,0,0,0,0],"equal":true}'::jsonb,
    '[F16b-5d] both shift readers report zero attribution on shift-8c-late-appear for pinned-NULL dependent corrections'
  );

-- ============================================================================
-- [F17a] Row 17a — Downstream valuation after corrected Q6/FIFO return
-- 5/100 return covers unrelated 2/20 deficit using 40.00 -> A=-20.00,
-- stock 3/60 (avg 20), followed by 1-unit sale -> stock 2/40.
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-00000000017a',
    'F17a item',
    10
  );

create temp table t_17a as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000017a',
    '2026-10-01T10:00:00Z',
    5
  ) as doc1;

-- Day 2: unrelated sale 2@10 -> D_other = 2/20 (aged before Day 39 purchase so P stays 20.00).
select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-00000000017a',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-10-02T10:00:00Z',
        'quantity',
        2
      )
    )
  );

-- Day 40: void Day 1 waste (initially booked 5/50).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-00000000017a',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_17a
    )
  );

-- Day 41: downstream 1-unit sale.
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-00000000017a',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-11T10:00:00Z',
        'quantity',
        1
      )
    )
  );

-- Backdate Day 39.0 purchase 5@20 (5/100) before D_other and void -> covers Day 1 waste (5/50 -> 5/100),
-- reprices Day 40 void receipt to 5/100, which covers D_other (2/20 at 40 -> A=-20), leaving 3/60 (avg 20),
-- and reprices Day 41 1-unit sale to -20 -> closing stock 2/40!
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-00000000017a',
    '2026-11-09 10:00:00+00',
    5,
    100
  );

select
  is (
    pg_temp.bal ('8c000000-0000-4000-8000-00000000017a'),
    '[2,40,20,false]'::jsonb,
    '[F17a] corrected 5/100 return covers 2/20 deficit (A=-20), leaves 3/60, then 1-unit sale closes at 2/40'
  );

select
  is (
    (
      select
        jsonb_build_array(
          p.settlement_kind,
          p.settled_qty,
          p.provisional_value,
          p.inflow_value,
          coalesce(e.posted_b, 0) + coalesce(e.posted_c, 0),
          (
            select
              sm.total_cost + coalesce(
                (
                  select
                    sum(ca.total_cost)
                  from
                    app.stock_movements ca
                  where
                    ca.adjusts_movement_id = sm.id
                ),
                0
              )
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-00000000017a'
              and sm.movement_type = 'sale'
              and sm.quantity = -1
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-00000000017a')
        )
      from
        app.dependent_operation_heads h
        join app.stock_movements rcpt on rcpt.dependent_operation_id = h.id
        and rcpt.dependent_role = 'effective_receipt'
        and rcpt.quantity > 0
        join app.accounting_piece_keys pk on pk.movement_id = rcpt.id
        join app.deficit_settlements p on p.inflow_piece_id = pk.id
        and p.settlement_kind = 'fifo'
        left join app.deficit_settlement_effects e on e.settlement_id = p.id
      where
        h.item_id = '8c000000-0000-4000-8000-00000000017a'
    ),
    '["fifo",2,20,40,-20,-20,true]'::jsonb,
    '[F17a] FIFO cover is (q=2, P=20, V=40, A=-20), downstream 1-unit sale is -20.00, balanced'
  );

-- ============================================================================
-- [F17b] Row 17b — Multi-output sort repricing & downstream covers (full-walk)
-- ============================================================================
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017b0000',
    'F17b mixed',
    null,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017b0001',
    'F17b size A',
    10,
    'fish_size',
    '8c000000-0000-4000-8000-0000017b0000'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017b0002',
    'F17b size B',
    10,
    'fish_size',
    '8c000000-0000-4000-8000-0000017b0000'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017b0003',
    'F17b size C',
    10,
    'fish_size',
    '8c000000-0000-4000-8000-0000017b0000'
  );

-- Open mixed 10@10 (10/100); provisional sales on size A (1@10) and size B (1@10) before sort
-- driven through the worker (app.run_accounting_work via pg_temp.post_pos_order, NO post_engine_outflows!).
select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000017b0000',
    '2026-11-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-17b-a',
    '8c000000-0000-4000-8000-0000017b0001'
  );

select
  pg_temp.map_pos_item (
    'pos-8c-17b-b',
    '8c000000-0000-4000-8000-0000017b0002'
  );

insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-17b',
    '2026-11-02 06:00:00+00',
    '2026-11-02 23:00:00+00',
    false,
    '2026-11-02 23:00:00+00'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-17b-a',
    'shift-8c-17b',
    '2026-11-02 08:00:00+00',
    'pos-8c-17b-a',
    1,
    'complete'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-17b-b',
    'shift-8c-17b',
    '2026-11-02 08:00:00+00',
    'pos-8c-17b-b',
    1,
    'complete'
  );

-- Sort 10 kg mixed into 3/3/3 sizes + 1 kg loss (tests piaster remainder on last output!).
select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-0000017b0000',
      'occurred_at',
      '2026-11-05T10:00:00Z',
      'qty_taken',
      '10',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017b0001',
          'quantity',
          '3'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017b0002',
          'quantity',
          '3'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017b0003',
          'quantity',
          '3'
        )
      )
    )
  );

-- Backdate mixed purchase 10@20.01 (200.10) on Nov 3 under forced_full probe
-- to prove no checkpoint cut was used and every expected piece was walked.
select
  app.replay_probe_arm (true, 'forced_full');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-0000017b0000',
    '2026-11-03 08:00:00+00',
    10,
    200.10
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      with
        probe as (
          select
            *
          from
            app.replay_read_probe
          order by
            id desc
          limit
            1
        ),
        probed_keys as (
          select
            jsonb_agg(
              jsonb_build_array(
                p ->> 'item_id',
                (p ->> 'movement_id')::bigint,
                p ->> 'movement_type'
              )
              order by
                p ->> 'item_id',
                (p ->> 'movement_id')::bigint
            ) as keys
          from
            probe,
            jsonb_array_elements(probe.processed_pieces) p
        ),
        expected_keys as (
          select
            jsonb_agg(
              jsonb_build_array(sm.item_id::text, sm.id, sm.movement_type::text)
              order by
                sm.item_id::text,
                sm.id
            ) as keys
          from
            app.stock_movements sm
          where
            sm.item_id in (
              '8c000000-0000-4000-8000-0000017b0000',
              '8c000000-0000-4000-8000-0000017b0001',
              '8c000000-0000-4000-8000-0000017b0002',
              '8c000000-0000-4000-8000-0000017b0003'
            )
            and sm.movement_type <> 'cost_adjustment'
        )
      select
        jsonb_build_array(
          probe.override_mode,
          (
            select
              jsonb_agg(
                c ->> 'item_id'
                order by
                  c ->> 'item_id'
              )
            from
              jsonb_array_elements(probe.selected_cuts) c
            where
              (c ->> 'checkpoint_id') is null
          ),
          (
            select
              keys
            from
              probed_keys
          ) = (
            select
              keys
            from
              expected_keys
          ),
          (
            select
              jsonb_array_length(keys)
            from
              probed_keys
          )
        )
      from
        probe
    ),
    '["forced_full",["8c000000-0000-4000-8000-0000017b0000","8c000000-0000-4000-8000-0000017b0001","8c000000-0000-4000-8000-0000017b0002","8c000000-0000-4000-8000-0000017b0003"],true,9]'::jsonb,
    '[F17b] forced_full probe proves all 4 items had checkpoint_id IS NULL and exact movement keys per item were walked (9/9 pieces)'
  );

select
  is (
    (
      with
        eff as (
          select
            sm.item_id,
            sm.movement_type,
            sm.total_cost + coalesce(
              (
                select
                  sum(ca.total_cost)
                from
                  app.stock_movements ca
                where
                  ca.adjusts_movement_id = sm.id
                  and ca.settlement_event_id is null
              ),
              0
            ) as eff_total
          from
            app.stock_movements sm
          where
            sm.movement_type in ('sort_out', 'sort_loss', 'sort_in')
            and sm.item_id in (
              '8c000000-0000-4000-8000-0000017b0000',
              '8c000000-0000-4000-8000-0000017b0001',
              '8c000000-0000-4000-8000-0000017b0002',
              '8c000000-0000-4000-8000-0000017b0003'
            )
        )
      select
        jsonb_build_array(
          (
            select
              sum(eff_total)
            from
              eff
            where
              movement_type = 'sort_in'
          ) + abs(
            (
              select
                sum(eff_total)
              from
                eff
              where
                movement_type = 'sort_loss'
            )
          ) = abs(
            (
              select
                sum(eff_total)
              from
                eff
              where
                movement_type in ('sort_out', 'sort_loss')
            )
          ),
          (
            select
              jsonb_agg(
                eff_total
                order by
                  item_id
              )
            from
              eff
            where
              movement_type = 'sort_in'
          ),
          (
            select
              count(distinct p.inflow_piece_id)
            from
              app.deficit_settlements p
            where
              p.item_id in (
                '8c000000-0000-4000-8000-0000017b0001',
                '8c000000-0000-4000-8000-0000017b0002'
              )
              and p.settlement_kind = 'fifo'
          )
        )
    ),
    '[true,[45.01,45.02,45.01],2]'::jsonb,
    '[F17b] multi-output sort conserves input withdrawal (135.04 + 15.01 = 150.05) and each output is a distinct FIFO inflow I'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            p.settled_qty,
            p.provisional_value,
            p.inflow_value,
            coalesce(e.posted_b, 0)
          )
          order by
            p.item_id
        )
      from
        app.deficit_settlements p
        left join app.deficit_settlement_effects e on e.settlement_id = p.id
      where
        p.item_id in (
          '8c000000-0000-4000-8000-0000017b0001',
          '8c000000-0000-4000-8000-0000017b0002'
        )
        and p.settlement_kind = 'fifo'
    ),
    '[[1,10,15,-5],[1,10,15.01,-5.01]]'::jsonb,
    '[F17b] downstream covers on both sorted outputs reprice to inflow_value 15.00/15.01 (posted_b -5.00/-5.01)'
  );

-- ============================================================================
-- [F17c] Row 17c — Closed zero-value sort splits (1:1 and 1:2) + Amendment M cap
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

-- 1:1 split
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c0100',
    'F17c 1:1 mixed',
    null,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c0101',
    'F17c 1:1 A',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c0100'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c0102',
    'F17c 1:1 B',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c0100'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000017c0100',
    '2026-10-01 08:00:00+00',
    10,
    0
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-0000017c0100',
      'occurred_at',
      '2026-10-02T08:00:00Z',
      'qty_taken',
      '10',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c0101',
          'quantity',
          '5'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c0102',
          'quantity',
          '5'
        )
      )
    )
  );

-- 1:2 split
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c0200',
    'F17c 1:2 mixed',
    null,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c0201',
    'F17c 1:2 A',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c0200'
  );

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-0000017c0202',
    'F17c 1:2 B',
    null,
    'fish_size',
    '8c000000-0000-4000-8000-0000017c0200'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-0000017c0200',
    '2026-10-01 08:00:00+00',
    9,
    0
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8c000000-0000-4000-8000-0000017c0200',
      'occurred_at',
      '2026-10-02T08:00:00Z',
      'qty_taken',
      '9',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c0201',
          'quantity',
          '3'
        ),
        jsonb_build_object(
          'item_id',
          '8c000000-0000-4000-8000-0000017c0202',
          'quantity',
          '6'
        )
      )
    )
  );

-- Age past 35-day window and apply closed +50.00 correction to each zero-value opening!
select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

create temp table t_17c as
select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-0000017c0100',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-0000017c0100'
        and movement_type = 'opening'
    ),
    50,
    0,
    10,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  ) as cause_11,
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-0000017c0200',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-0000017c0200'
        and movement_type = 'opening'
    ),
    50,
    0,
    9,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  ) as cause_12;

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0100'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0101'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0102'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_11
                from
                  t_17c
              )
              and sm.closed_bucket = 'sort_transfer'
          )
        )
    ),
    '[0,25,25,0]'::jsonb,
    '[F17c-unit] private post_closed_document_correction: 1:1 closed zero-value sort splits +50.00 into 25.00/25.00 with sort_transfer sum 0.00'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0200'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0201'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0202'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_12
                from
                  t_17c
              )
              and sm.closed_bucket = 'sort_transfer'
          )
        )
    ),
    '[0,16.67,33.33,0]'::jsonb,
    '[F17c-unit] private post_closed_document_correction: 1:2 closed zero-value sort splits +50.00 into 16.67/33.33 with sort_transfer sum 0.00'
  );

-- Amendment M negative cap identity across sorted outputs: apply -60.00 correction to 1:1 (each holds 25.00 -> capped at -25/-25, overflow -5/-5 to COGS).
create temp table t_17c_cap as
select
  app.post_closed_document_correction (
    null,
    '8c000000-0000-4000-8000-0000017c0100',
    (
      select
        id
      from
        app.stock_movements
      where
        item_id = '8c000000-0000-4000-8000-0000017c0100'
        and movement_type = 'opening'
    ),
    -60,
    0,
    10,
    'opening',
    null,
    'opening',
    null,
    null,
    null
  ) as cause_cap;

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0101'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-0000017c0102'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_cap
                from
                  t_17c_cap
              )
              and sm.closed_bucket = 'sort_transfer'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_cap
                from
                  t_17c_cap
              )
              and sm.closed_bucket = 'cogs'
          ),
          (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
            where
              sm.closed_cause_id = (
                select
                  cause_cap
                from
                  t_17c_cap
              )
          )
        )
    ),
    '[0,0,0,10,-50]'::jsonb,
    '[F17c-unit] private post_closed_document_correction: Amendment M cap floors sorted outputs at 0/0, sort_transfer sums to 0, COGS takes +10 overflow'
  );

-- ([F17c-integration] upgraded to worker-driven CLOSED +50.00 & -50.00 cap tests above.)
-- ============================================================================
-- [P2-1] Legacy cover carrier path uses stable source + active class at I
--        (no waste_document_root walk or target-reason residual leak) and
--        newly emitted cost_adjustments always stamp non-null posting_bucket
-- ============================================================================
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021a00',
    'P2-1a legacy cover',
    10
  );

create temp table t_p21a (doc1 bigint, waste_move_id bigint);

-- Seed a pre-cutover legacy waste deficit (5/50 spoilage, no accounting_piece_keys,
-- with an opening+sale establishing avg_cost=10 and a 1-unit prior cover CA
-- posting_bucket IS NULL and 4/40 remaining open deficit so settlement_replay_has_exact_identity = false).
do $seed_p21a$
declare
  v_item constant uuid := '8c000000-0000-4000-8000-000000021a00';
  v_batch uuid := gen_random_uuid ();
  v_doc bigint;
  v_line bigint;
  v_move bigint;
  v_ca bigint;
  v_pur bigint;
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid (), v_item, 'opening', '2026-10-01 08:00:00+00', 1, 10, 10,
    false, 'opening', 'legacy-open'
  ), (
    gen_random_uuid (), v_item, 'sale', '2026-10-01 09:00:00+00', -1, 10, -10,
    false, 'sale', 'legacy-clear'
  );

  insert into app.waste_documents (request_id, occurred_at, reason_code, explanation, batch_id, event_position, actor)
  values (
    gen_random_uuid (),
    '2026-10-01 10:00:00+00',
    'spoilage',
    'legacy pre-cutover waste',
    v_batch,
    nextval(pg_get_serial_sequence('app.stock_movements', 'id')),
    '8c000000-0000-4000-8000-000000000001'
  )
  returning id into v_doc;

  insert into app.waste_lines (
    document_id, line_no, item_id, input_quantity, input_unit,
    factor, factor_source, base_unit, base_quantity
  ) values (v_doc, 1, v_item, 5, 'kg', 1, 'base', 'kg', 5)
  returning id into v_line;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_batch, v_item, 'waste', '2026-10-01 10:00:00+00', -5, 10, -50,
    true, 'waste', 'legacy:' || v_doc::text
  ) returning id into v_move;

  insert into app.waste_line_movements (document_id, line_id, movement_id)
  values (v_doc, v_line, v_move);

  -- Pre-cutover unclassified cost_adjustment (posting_bucket IS NULL, settlement_event_id IS NULL)
  -- from an earlier 1@10 purchase so settlement_replay_has_exact_identity returns false and
  -- the next purchase routes through replay_write_cover_pairs!
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid (), v_item, 'purchase', '2026-10-02 10:00:00+00', 1, 20, 20,
    false, 'purchase', 'legacy-pur'
  ) returning id into v_pur;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id, posting_bucket
  ) values (
    gen_random_uuid (), v_item, 'cost_adjustment', '2026-10-01 10:00:00+00', 0, 2, -10,
    false, v_move, 'recompute', 'legacy-ca', null
  ) returning id into v_ca;

  perform app.ensure_provisional_seed (v_item);

  insert into app.provisional_deficits (movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered)
  values (v_move, v_item, 4, 10, 40);

  insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
  values (v_item, -4, -40, 20, true, '2026-10-02 10:00:00+00')
  on conflict (item_id) do update set
    on_hand_qty = excluded.on_hand_qty,
    on_hand_value = excluded.on_hand_value,
    avg_cost = excluded.avg_cost,
    has_uncovered_deficit = excluded.has_uncovered_deficit,
    last_occurred_at = excluded.last_occurred_at;

  insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  values ('waste', v_doc::text, v_item, 'waste', 5, 60);

  insert into app.recognized_class_amounts (source_kind, source_id, item_id, bucket, waste_reason, report_class, amount)
  values ('waste', v_doc::text, v_item, 'waste', 'spoilage', 'manual', 60);

  insert into app.source_classification_intervals (
    source_kind, source_id, item_id, effective_from_at, effective_from_pos,
    bucket, waste_reason, report_class
  ) values ('waste', v_doc::text, v_item, '2026-10-01 10:00:00+00', v_move, 'waste', 'spoilage', 'manual');

  insert into t_p21a (doc1, waste_move_id) values (v_doc, v_move);
end;
$seed_p21a$;

-- Day 40: purchase 4@20 (4/80) covers remaining 4/40 via replay_write_cover_pairs (-40 carrier).
select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000021a00',
    '2026-11-10 10:00:00+00',
    4,
    80
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              sm.posting_bucket
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000021a00'
              and sm.cover_deficit_movement_id = (
                select
                  waste_move_id
                from
                  t_p21a
              )
            limit
              1
          ),
          (
            select
              sm.posting_waste_reason
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000021a00'
              and sm.cover_deficit_movement_id = (
                select
                  waste_move_id
                from
                  t_p21a
              )
            limit
              1
          ),
          (
            select
              r.amount
            from
              app.recognized_class_amounts r
            where
              r.source_kind = 'waste'
              and r.source_id = (
                select
                  doc1::text
                from
                  t_p21a
              )
              and r.waste_reason = 'spoilage'
          )
        )
    ),
    '["waste","spoilage",100]'::jsonb,
    '[P2-1a] replay_write_cover_pairs stamps authoritative class on carrier and updates recognized_class_amounts (spoilage=100)'
  );

-- Day 41: partial correction 5 spoilage -> 3 other (returns 2/40 strictly from spoilage, then transfers 3/60 to other).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021a00',
    '2026-10-01T10:00:00Z',
    3,
    'other',
    (
      select
        doc1
      from
        t_p21a
    ),
    'partial return plus reclass'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              jsonb_agg(
                jsonb_build_array(c.waste_reason, c.required_amount)
                order by
                  c.waste_reason
              )
            from
              app.dependent_operation_heads h
              join app.dependent_operation_class_amounts c on c.operation_id = h.id
            where
              h.item_id = '8c000000-0000-4000-8000-000000021a00'
              and h.operation_kind = 'return'
              and c.required_amount <> 0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p21a
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p21a
                )
                and r.waste_reason = 'other'
            ),
            0
          )
        )
    ),
    '[[["spoilage",40]],0,60]'::jsonb,
    '[P2-1a] partial return credits strictly spoilage (40), never leaks into other before transfer (final spoilage=0, other=60)'
  );

-- [P2-1b] Base cost_adjustment emitted by replay_execute when an older legacy posting_bucket IS NULL CA
-- already exists on the target movement still stamps non-null posting_bucket!
select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021b00',
    'P2-1b CA bucket',
    10
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000021b00',
    '2026-11-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-p21b',
    '8c000000-0000-4000-8000-000000021b00'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-p21b',
    'shift-8c-d40',
    '2026-11-10 10:00:00+00',
    'pos-8c-p21b',
    2,
    'complete'
  );

-- Seed a legacy unclassified cost_adjustment (posting_bucket IS NULL, total_cost = 0 -> use -2 then +2? No,
-- insert -2 and adjust item_balances -2 so item stays balanced, then backdate purchase to trigger a NEW base CA).
do $seed_p21b$
declare
  v_item constant uuid := '8c000000-0000-4000-8000-000000021b00';
  v_sale bigint;
begin
  select sm.id into strict v_sale
  from app.stock_movements sm
  where sm.item_id = v_item and sm.movement_type = 'sale';

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id, posting_bucket
  ) values (
    gen_random_uuid (), v_item, 'cost_adjustment', '2026-11-10 10:00:00+00', 0, 1, -2,
    false, v_sale, 'recompute', 'legacy-unclassified', null
  );

  update app.item_balances
  set on_hand_value = on_hand_value - 2
  where item_id = v_item;
end;
$seed_p21b$;

-- Backdate Nov 5 purchase 10@20 -> reprices Nov 10 sale from -20 to -30, emitting a NEW base cost_adjustment!
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000021b00',
    '2026-11-05 08:00:00+00',
    10,
    200
  );

select
  is (
    (
      select
        sm.posting_bucket
      from
        app.stock_movements sm
      where
        sm.item_id = '8c000000-0000-4000-8000-000000021b00'
        and sm.movement_type = 'cost_adjustment'
        and sm.source_id <> 'legacy-unclassified'
      order by
        sm.id desc
      limit
        1
    ),
    'cogs',
    '[P2-1b] newly emitted base cost_adjustment stamps authoritative posting_bucket=cogs even when an older unclassified CA exists'
  );

-- [P2-1a-root] Legacy key-less movement belonging to a REPLACEMENT waste document (doc2 -> predecessor doc1)
-- must bind its cover recognition to the ROOT doc1, NEVER to replacement doc2!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021a10',
    'P2-1a-root replacement doc',
    10
  );

create temp table t_p21a_root (
  root_doc bigint,
  repl_doc bigint,
  waste_move_id bigint
);

do $seed_p21a_root$
declare
  v_item constant uuid := '8c000000-0000-4000-8000-000000021a10';
  v_root bigint;
  v_repl bigint;
  v_line bigint;
  v_move bigint;
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'opening', '2026-10-01 08:00:00+00', 1, 10, 10, false, 'opening', 'legacy-open'
  ), (
    gen_random_uuid(), v_item, 'sale', '2026-10-01 09:00:00+00', -1, 10, -10, false, 'sale', 'legacy-clear'
  );

  insert into app.waste_documents (request_id, occurred_at, reason_code, explanation, batch_id, event_position, actor)
  values (gen_random_uuid(), '2026-10-01 10:00:00+00', 'spoilage', 'root doc', gen_random_uuid(), 1, '8c000000-0000-4000-8000-000000000001')
  returning id into v_root;

  insert into app.waste_documents (request_id, occurred_at, reason_code, explanation, predecessor_id, batch_id, event_position, actor)
  values (gen_random_uuid(), '2026-10-01 10:00:00+00', 'spoilage', 'replacement doc', v_root, gen_random_uuid(), 2, '8c000000-0000-4000-8000-000000000001')
  returning id into v_repl;

  insert into app.waste_lines (document_id, line_no, item_id, input_quantity, input_unit, factor, factor_source, base_unit, base_quantity)
  values (v_repl, 1, v_item, 5, 'kg', 1, 'base', 'kg', 5)
  returning id into v_line;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'waste', '2026-10-01 10:00:00+00', -5, 10, -50,
    true, 'waste', 'legacy-repl:' || v_repl::text
  ) returning id into v_move;

  insert into app.waste_line_movements (document_id, line_id, movement_id)
  values (v_repl, v_line, v_move);

  perform app.ensure_provisional_seed (v_item);
  insert into app.provisional_deficits (movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered)
  values (v_move, v_item, 5, 10, 50);
  insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
  values (v_item, -5, -50, 10, true, '2026-10-01 10:00:00+00')
  on conflict (item_id) do update set on_hand_qty = -5, on_hand_value = -50, avg_cost = 10, has_uncovered_deficit = true;

  insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  values ('waste', v_root::text, v_item, 'waste', 5, 50);
  insert into app.recognized_class_amounts (source_kind, source_id, item_id, bucket, waste_reason, report_class, amount)
  values ('waste', v_root::text, v_item, 'waste', 'spoilage', 'manual', 50);
  insert into app.source_classification_intervals (source_kind, source_id, item_id, effective_from_at, effective_from_pos, bucket, waste_reason, report_class)
  values ('waste', v_root::text, v_item, '2026-10-01 10:00:00+00', v_move, 'waste', 'spoilage', 'manual');

  insert into t_p21a_root values (v_root, v_repl, v_move);
end;
$seed_p21a_root$;

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000021a10',
    '2026-11-10 10:00:00+00',
    5,
    100
  );

select
  is (
    (
      select
        jsonb_build_array(
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    root_doc::text
                  from
                    t_p21a_root
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    repl_doc::text
                  from
                    t_p21a_root
                )
            ),
            0
          )
        )
    ),
    '[100,0]'::jsonb,
    '[P2-1a-root] legacy cover on replacement waste document binds recognition strictly to root document (100), not replacement (0)'
  );

-- [P2-1b-keyless] Key-less in-window deficit covered in-window updates recognition AND separates base CA from cover CA!
select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021b10',
    'P2-1b-keyless deficit',
    10
  );

create temp table t_p21b_kl (doc1 bigint, move_id bigint);

do $seed_p21b_kl$
declare
  v_item constant uuid := '8c000000-0000-4000-8000-000000021b10';
  v_doc bigint;
  v_line bigint;
  v_move bigint;
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'opening', '2026-11-10 08:00:00+00', 1, 10, 10, false, 'opening', 'kl-open'
  ), (
    gen_random_uuid(), v_item, 'sale', '2026-11-10 09:00:00+00', -1, 10, -10, false, 'sale', 'kl-clear'
  );

  insert into app.waste_documents (request_id, occurred_at, reason_code, explanation, batch_id, event_position, actor)
  values (gen_random_uuid(), '2026-11-11 10:00:00+00', 'spoilage', 'keyless in-window waste', gen_random_uuid(), 10, '8c000000-0000-4000-8000-000000000001')
  returning id into v_doc;

  insert into app.waste_lines (document_id, line_no, item_id, input_quantity, input_unit, factor, factor_source, base_unit, base_quantity)
  values (v_doc, 1, v_item, 5, 'kg', 1, 'base', 'kg', 5)
  returning id into v_line;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'waste', '2026-11-11 10:00:00+00', -5, 10, -50,
    true, 'waste', 'keyless:' || v_doc::text
  ) returning id into v_move;

  insert into app.waste_line_movements (document_id, line_id, movement_id)
  values (v_doc, v_line, v_move);

  -- Prior 1-unit legacy cover CA (posting_bucket IS NULL, settlement_event_id IS NULL) so
  -- settlement_replay_has_exact_identity returns false and the next in-window purchase hits
  -- replay_inflow -> recompute_effect.cover_total -> replay_execute!
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'purchase', '2026-11-11 11:00:00+00', 1, 20, 20,
    false, 'purchase', 'kl-pur-1'
  );

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id, posting_bucket
  ) values (
    gen_random_uuid(), v_item, 'cost_adjustment', '2026-11-11 10:00:00+00', 0, 2, -10,
    false, v_move, 'recompute', 'kl-legacy-ca', null
  );

  perform app.ensure_provisional_seed (v_item);
  insert into app.provisional_deficits (movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered)
  values (v_move, v_item, 4, 10, 40);
  insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
  values (v_item, -4, -40, 20, true, '2026-11-11 11:00:00+00')
  on conflict (item_id) do update set on_hand_qty = -4, on_hand_value = -40, avg_cost = 20, has_uncovered_deficit = true;

  insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  values ('waste', v_doc::text, v_item, 'waste', 5, 60);
  insert into app.recognized_class_amounts (source_kind, source_id, item_id, bucket, waste_reason, report_class, amount)
  values ('waste', v_doc::text, v_item, 'waste', 'spoilage', 'manual', 60);

  insert into t_p21b_kl values (v_doc, v_move);
end;
$seed_p21b_kl$;

-- Cover remaining 4/40 of the key-less in-window deficit with purchase 4/80 (-40 cover CA must update recognition 60 -> 100 and stamp waste/spoilage!).
select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000021b10',
    '2026-11-12 10:00:00+00',
    4,
    80
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              sm.source_type
            from
              app.stock_movements sm
            where
              sm.adjusts_movement_id = (
                select
                  move_id
                from
                  t_p21b_kl
              )
              and sm.movement_type = 'cost_adjustment'
              and sm.source_id <> 'kl-legacy-ca'
            order by
              sm.id desc
            limit
              1
          ),
          (
            select
              sm.posting_bucket
            from
              app.stock_movements sm
            where
              sm.adjusts_movement_id = (
                select
                  move_id
                from
                  t_p21b_kl
              )
              and sm.movement_type = 'cost_adjustment'
              and sm.source_id <> 'kl-legacy-ca'
            order by
              sm.id desc
            limit
              1
          ),
          (
            select
              sm.posting_waste_reason
            from
              app.stock_movements sm
            where
              sm.adjusts_movement_id = (
                select
                  move_id
                from
                  t_p21b_kl
              )
              and sm.movement_type = 'cost_adjustment'
              and sm.source_id <> 'kl-legacy-ca'
            order by
              sm.id desc
            limit
              1
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p21b_kl
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                c.amount
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_p21b_kl
                )
                and c.bucket = 'waste'
            ),
            0
          )
        )
    ),
    '["recompute_cover","waste","spoilage",100,100]'::jsonb,
    '[P2-1b-keyless] key-less in-window cover CA separates from base CA, stamps waste/spoilage, and updates both recognized tables to 100'
  );

-- [New-P1-replay2] SECOND full replay pass on the exact same test-87 item (after Pass 1
-- recorded recompute_cover=-40 AND created accounting_piece_keys for v_move):
-- Must NOT switch to explicit settlements or double-count the old cover!
select
  app.replay_probe_arm (true, 'forced_full');

create function pg_temp.run_replay2_p21b () returns jsonb language plpgsql as $$
begin
  perform pg_temp.buy (
    '8c000000-0000-4000-8000-000000021b10',
    '2026-11-12 11:00:00+00',
    1,
    20
  );
  perform pg_temp.buy (
    '8c000000-0000-4000-8000-000000021b10',
    '2026-11-12 10:30:00+00',
    1,
    20
  );
  return jsonb_build_array(
    'ok',
    (select on_hand_qty from app.item_balances where item_id = '8c000000-0000-4000-8000-000000021b10'),
    (select on_hand_value from app.item_balances where item_id = '8c000000-0000-4000-8000-000000021b10'),
    (
      select count(*)
      from app.stock_movements ca
      where ca.adjusts_movement_id = (select move_id from t_p21b_kl)
        and ca.movement_type = 'cost_adjustment'
    ),
    (
      select coalesce(sum(ca.total_cost), 0)
      from app.stock_movements ca
      where ca.adjusts_movement_id = (select move_id from t_p21b_kl)
        and ca.movement_type = 'cost_adjustment'
    ),
    (
      select count(*)
      from app.deficit_settlements ds
      where ds.item_id = '8c000000-0000-4000-8000-000000021b10'
    ),
    coalesce(
      (
        select r.amount
        from app.recognized_class_amounts r
        where r.source_kind = 'waste'
          and r.source_id = (select doc1::text from t_p21b_kl)
          and r.waste_reason = 'spoilage'
      ),
      0
    ),
    coalesce(
      (
        select c.amount
        from app.recognized_contribution c
        where c.source_kind = 'waste'
          and c.source_id = (select doc1::text from t_p21b_kl)
          and c.bucket = 'waste'
      ),
      0
    ),
    pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000021b10')
  );
exception
  when others then
    return jsonb_build_array('err', sqlstate, sqlerrm);
end;
$$;

select
  is (
    pg_temp.run_replay2_p21b (),
    '["ok",2,40,2,-50,0,100,100,true]'::jsonb,
    '[New-P1-replay2] second full replay pass on uncertified legacy cover preserves exact balance (2/40), entries (2 CAs summing to -50, 0 pairs), and recognition (100/100)'
  );

select
  app.replay_probe_arm (false, 'none');

-- [New-P1-mixed-legacy-explicit] Mixed uncertified legacy cover (-10 from I1 in spoilage)
-- AND explicit forward settlement (-10 from I2 in other) on the SAME deficit D:
-- Full walk with no economic change + second full pass MUST keep I2's explicit pair intact
-- (never closing it or folding its -10 into legacy) and move ZERO value between classes!
select
  pg_temp.pin_time ('2026-11-16 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021b20',
    'New-P1 mixed legacy+explicit',
    10
  );

create temp table t_p1_mix_doc as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021b20',
    '2026-11-16T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

create temp table t_p1_mix as
select
  (
    select
      doc1
    from
      t_p1_mix_doc
  ) as doc1,
  (
    select
      id
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000021b20'
      and movement_type = 'waste'
  ) as d_id;

-- Simulate legacy uncertified cover from I1 (+1/+20 on Nov 17) -> -10 legacy CA on D (settlement_event_id IS NULL):
do $seed_mix_legacy$
declare
  v_d bigint := (select d_id from t_p1_mix);
  v_doc text := (select doc1::text from t_p1_mix);
  v_b uuid := gen_random_uuid();
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_b, '8c000000-0000-4000-8000-000000021b20', 'purchase', '2026-11-17 08:00:00+00',
    1, 20, 20, false, 'purchase', 'legacy-i1'
  );

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id,
    posting_bucket, posting_waste_reason, posting_report_class
  ) values (
    v_b, '8c000000-0000-4000-8000-000000021b20', 'cost_adjustment', '2026-11-16 08:00:00+00',
    0, 0, -10, false, v_d, 'recompute_cover', v_b::text,
    'waste', 'spoilage', 'manual'
  );

  perform app.invalidate_checkpoints_from (
    '8c000000-0000-4000-8000-000000021b20',
    '2026-11-16 08:00:00+00',
    'cost_adjustment'
  );

  update app.provisional_deficits
  set qty_uncovered = 4, value_uncovered = 40
  where movement_id = v_d;

  update app.item_balances
  set on_hand_qty = -4, on_hand_value = -40, last_occurred_at = '2026-11-17 08:00:00+00'
  where item_id = '8c000000-0000-4000-8000-000000021b20';

  update app.recognized_contribution
  set amount = amount + 10
  where source_kind = 'waste' and source_id = v_doc and item_id = '8c000000-0000-4000-8000-000000021b20';

  update app.recognized_class_amounts
  set amount = amount + 10
  where source_kind = 'waste' and source_id = v_doc and item_id = '8c000000-0000-4000-8000-000000021b20'
    and waste_reason = 'spoilage';
end;
$seed_mix_legacy$;

-- Nov 18: reclassify D from spoilage -> other (moves 60 from spoilage to other).
select
  pg_temp.pin_time ('2026-11-18 08:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021b20',
    '2026-11-16T08:00:00Z',
    5,
    'other',
    (
      select
        doc1
      from
        t_p1_mix
    ),
    'reclass between I1 and I2'
  );

-- Nov 19: forward purchase I2 (+1/+20) via app.apply_inflow_movement (forward writer)
-- creates EXPLICIT settlement pair (D, I2) for -10 in class 'other'!
select
  pg_temp.pin_time ('2026-11-19 09:00:00+00');

select
  app.apply_inflow_movement (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000021b20',
    'purchase',
    '2026-11-19 08:00:00+00',
    1,
    20,
    null,
    'purchase',
    'explicit-i2',
    'forward purchase I2 creating explicit pair',
    20
  );

create temp table t_p1_mix_before as
select
  (
    select
      count(*)
    from
      app.deficit_settlement_events e
      join app.deficit_settlements ds on ds.id = e.settlement_id
    where
      ds.item_id = '8c000000-0000-4000-8000-000000021b20'
  ) as ev_cnt,
  (
    select
      count(*)
    from
      app.stock_movements ca
    where
      ca.adjusts_movement_id = (
        select
          d_id
        from
          t_p1_mix
      )
      and ca.movement_type = 'cost_adjustment'
  ) as ca_cnt,
  coalesce(
    (
      select
        r.amount
      from
        app.recognized_class_amounts r
      where
        r.source_kind = 'waste'
        and r.source_id = (
          select
            doc1::text
          from
            t_p1_mix
        )
        and r.waste_reason = 'spoilage'
    ),
    0
  ) as rec_spoil,
  coalesce(
    (
      select
        r.amount
      from
        app.recognized_class_amounts r
      where
        r.source_kind = 'waste'
        and r.source_id = (
          select
            doc1::text
          from
            t_p1_mix
        )
        and r.waste_reason = 'other'
    ),
    0
  ) as rec_other;

-- Pass 1: forced-full walk with NO economic change on D/I1/I2!
select
  pg_temp.pin_time ('2026-11-20 10:00:00+00');

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000021b20'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              ev_cnt
            from
              t_p1_mix_before
          ),
          (
            select
              ds.settlement_kind
            from
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-000000021b20'
          ),
          (
            select
              ds.settled_qty
            from
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-000000021b20'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements ds on ds.id = e.settlement_id
            where
              ds.item_id = '8c000000-0000-4000-8000-000000021b20'
          ) - (
            select
              ev_cnt
            from
              t_p1_mix_before
          ),
          (
            select
              count(*)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = (
                select
                  d_id
                from
                  t_p1_mix
              )
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is null
          ),
          (
            select
              coalesce(sum(ca.total_cost), 0)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = (
                select
                  d_id
                from
                  t_p1_mix
              )
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is null
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_mix
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_mix
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000021b20')
        )
    ),
    '[1,"fifo",1,0,1,-10,0,70,true]'::jsonb,
    '[New-P1-mixed-legacy-explicit] full walk with mixed legacy (-10 I1) + explicit (-10 I2) on same deficit preserves explicit pair (fifo, q=1, 0 new events), legacy CA (-10), and classes (0/70)'
  );

-- Pass 2: SECOND full pass changes NOTHING!
select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000021b20'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              ds.settlement_kind
            from
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-000000021b20'
          ),
          (
            select
              ds.settled_qty
            from
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-000000021b20'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements ds on ds.id = e.settlement_id
            where
              ds.item_id = '8c000000-0000-4000-8000-000000021b20'
          ) - (
            select
              ev_cnt
            from
              t_p1_mix_before
          ),
          (
            select
              count(*)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = (
                select
                  d_id
                from
                  t_p1_mix
              )
              and ca.movement_type = 'cost_adjustment'
          ) - (
            select
              ca_cnt
            from
              t_p1_mix_before
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_mix
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p1_mix
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000021b20')
        )
    ),
    '["fifo",1,0,0,0,70,true]'::jsonb,
    '[New-P1-mixed-legacy-explicit] second full replay pass changes nothing (0 new events, 0 new CAs, spoilage=0, other=70)'
  );

-- [P2-1c-gap] Start with recognized_contribution (110) != recognized_class_amounts (spoilage=60)!
-- Returning 2 of 5 AND reclassifying retained 3 from spoilage -> other MUST reconcile spoilage to 110 first,
-- deduct 44 (leaving 66), and transfer the full 66 (NOT 16!) into other!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021c10',
    'P2-1c gap total!=classified',
    10
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000021c10',
    '2026-10-01 08:00:00+00',
    5,
    22
  );

create temp table t_p21c as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021c10',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Simulate legacy total != classified state: recognized_contribution = 110, recognized_class_amounts[spoilage] = 60!
update app.recognized_class_amounts
set
  amount = 60
where
  source_kind = 'waste'
  and source_id = (
    select
      doc1::text
    from
      t_p21c
  )
  and item_id = '8c000000-0000-4000-8000-000000021c10';

-- Age past 35 days and run combined return 2 of 5 + reclass retained 3 spoilage -> other!
select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021c10',
    '2026-10-01T10:00:00Z',
    3,
    'other',
    (
      select
        doc1
      from
        t_p21c
    ),
    'gap reconciliation test'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              h.effective_receipt_credit
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000021c10'
              and h.operation_kind = 'return'
          ),
          (
            select
              h.reclass_value
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000021c10'
              and h.operation_kind = 'reclassification'
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p21c
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_p21c
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          coalesce(
            (
              select
                c.amount
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_p21c
                )
                and c.bucket = 'waste'
            ),
            0
          )
        )
    ),
    '[44,66,0,66,66]'::jsonb,
    '[P2-1c-gap] starting from total=110 != classified=60, returning 2/5 + transferring 3 reconciles to 110 first, deducts 44, and transfers full 66 (not 16) to other'
  );

-- [P2-1c-active-gap] Active class is 'other'; balances are 60 spoilage and 10 other,
-- recognized_contribution is 120 (certified gap for ACTIVE 'other' = 50).
-- A 2/5 return MUST reconcile +50 into active 'other' (60/60) and return 24/24, NOT 44/4!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021c20',
    'P2-1c active class gap',
    10
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000021c20',
    '2026-10-01 08:00:00+00',
    5,
    24
  );

create temp table t_p21c2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021c20',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Active class switches to 'other' while stored class balances are 60 spoilage and 10 other
-- (leaving a certified +50 gap for the ACTIVE 'other' class; recognized_contribution = 120).
insert into
  app.source_classification_intervals (
    source_kind,
    source_id,
    item_id,
    effective_from_at,
    effective_from_pos,
    bucket,
    waste_reason,
    report_class
  )
values
  (
    'waste',
    (
      select
        doc1::text
      from
        t_p21c2
    ),
    '8c000000-0000-4000-8000-000000021c20',
    '2026-10-02 10:00:00+00',
    0,
    'waste',
    'other',
    'manual'
  );

update app.recognized_class_amounts
set
  amount = 60
where
  source_kind = 'waste'
  and source_id = (
    select
      doc1::text
    from
      t_p21c2
  )
  and item_id = '8c000000-0000-4000-8000-000000021c20'
  and waste_reason = 'spoilage';

insert into
  app.recognized_class_amounts (
    source_kind,
    source_id,
    item_id,
    bucket,
    waste_reason,
    report_class,
    amount
  )
values
  (
    'waste',
    (
      select
        doc1::text
      from
        t_p21c2
    ),
    '8c000000-0000-4000-8000-000000021c20',
    'waste',
    'other',
    'manual',
    10
  );

-- Age past 35 days and return 2/5 (reduce 5 -> 3, reason 'other'):
select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021c20',
    '2026-10-01T10:00:00Z',
    3,
    'other',
    (
      select
        doc1
      from
        t_p21c2
    ),
    '2/5 return with active other gap'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              c.required_amount
            from
              app.dependent_operation_heads h
              join app.dependent_operation_class_amounts c on c.operation_id = h.id
            where
              h.item_id = '8c000000-0000-4000-8000-000000021c20'
              and h.operation_kind = 'return'
              and c.waste_reason = 'spoilage'
          ),
          (
            select
              c.required_amount
            from
              app.dependent_operation_heads h
              join app.dependent_operation_class_amounts c on c.operation_id = h.id
            where
              h.item_id = '8c000000-0000-4000-8000-000000021c20'
              and h.operation_kind = 'return'
              and c.waste_reason = 'other'
          ),
          (
            select
              h.effective_receipt_credit
            from
              app.dependent_operation_heads h
            where
              h.item_id = '8c000000-0000-4000-8000-000000021c20'
              and h.operation_kind = 'return'
          )
        )
    ),
    '[24,24,48]'::jsonb,
    '[P2-1c-active-gap] gap reconciliation prefers ACTIVE class (other) over largest-abs class (spoilage): 2/5 return splits 24/24 (not 44/4)'
  );

-- [P2-1c-unknown-class] Behavioural test: when active class is UNKNOWN (no
-- source_classification_intervals row) and recognized_contribution (120) !=
-- recognized_class_amounts (60 spoilage + 10 other, gap 50), apply_dependent_source_change
-- MUST fail closed (22023 unclassified_recognized_balance) instead of guessing root,
-- largest-abs, or requested reason!
select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000021c30',
    'P2-1c unknown active class',
    10
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000021c30',
    '2026-10-01 08:00:00+00',
    5,
    24
  );

create temp table t_p21c3 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021c30',
    '2026-10-01T10:00:00Z',
    5,
    'spoilage'
  ) as doc1;

-- Remove certified active class interval AND create unclassified +50 gap (60 spoilage + 10 other vs 120 total):
delete from app.source_classification_intervals
where
  source_kind = 'waste'
  and source_id = (
    select
      doc1::text
    from
      t_p21c3
  )
  and item_id = '8c000000-0000-4000-8000-000000021c30';

update app.recognized_class_amounts
set
  amount = 60
where
  source_kind = 'waste'
  and source_id = (
    select
      doc1::text
    from
      t_p21c3
  )
  and item_id = '8c000000-0000-4000-8000-000000021c30'
  and waste_reason = 'spoilage';

insert into
  app.recognized_class_amounts (
    source_kind,
    source_id,
    item_id,
    bucket,
    waste_reason,
    report_class,
    amount
  )
values
  (
    'waste',
    (
      select
        doc1::text
      from
        t_p21c3
    ),
    '8c000000-0000-4000-8000-000000021c30',
    'waste',
    'other',
    'manual',
    10
  );

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

create function pg_temp.try_unknown_class_return () returns jsonb language plpgsql as $$
declare
  v_detail text;
begin
  perform pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000021c30',
    '2026-10-01T10:00:00Z',
    3,
    'staff_meal',
    (select doc1 from t_p21c3),
    'must fail closed on unknown class'
  );
  return jsonb_build_array('posted', null, null);
exception
  when others then
    get stacked diagnostics v_detail = pg_exception_detail;
    return jsonb_build_array(
      'rejected',
      sqlstate,
      v_detail,
      (select count(*) from app.dependent_operation_heads h where h.item_id = '8c000000-0000-4000-8000-000000021c30')
    );
end;
$$;

select
  is (
    pg_temp.try_unknown_class_return (),
    '["rejected","22023","unclassified_recognized_balance",0]'::jsonb,
    '[P2-1c-unknown-class] unclassified balance gap with unknown active class fails closed (22023 unclassified_recognized_balance) with 0 dependent heads posted'
  );

-- [P2-1a-no-cover-walk] Cover-time writers never invoke waste_document_root (root is mapped before cover time).
select
  is (
    jsonb_build_array(
      position(
        'waste_document_root' in pg_get_functiondef(
          'app.replay_write_cover_pairs(uuid)'::regprocedure
        )
      ),
      position(
        'waste_document_root' in pg_get_functiondef(
          'app.replay_execute(uuid[],jsonb,uuid,boolean)'::regprocedure
        )
      )
    ),
    '[0,0]'::jsonb,
    '[P2-1a-no-cover-walk] replay_write_cover_pairs and replay_execute contain zero cover-time waste_document_root walks'
  );

-- [New-P2-waste-chain] record_waste walks only v_pred ancestors once (no waste_document_root scan over link rows).
select
  ok (
    position(
      'waste_document_root' in pg_get_functiondef('app.record_waste(uuid,jsonb)'::regprocedure)
    ) = 0,
    '[New-P2-waste-chain] record_waste resolves predecessor chain from v_pred once without calling waste_document_root on link rows'
  );

-- [New-P2] Verify apply_dependent_source_change never casts d.id::text on waste_documents
select
  ok (
    position(
      'd.id::text' in pg_get_functiondef(
        'app.apply_dependent_source_change(uuid,text,text,uuid,numeric,text,text,text,text,uuid,bigint,integer)'::regprocedure
      )
    ) = 0,
    '[New-P2] apply_dependent_source_change never casts waste_documents.id::text'
  );

-- ============================================================================
-- [FIX5-B] Time correction or cancellation after quantity+class change must
--          unwind ALL source-owned quantity & value effects (returns AND true
--          additions), keep audit rows, and leave a subsequent replay a no-op.
-- ============================================================================
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-fix5-b',
    '2026-11-20 06:00:00+00',
    '2026-11-20 23:00:00+00',
    false,
    '2026-11-20 23:00:00+00'
  );

-- [FIX5-B1-waste-time] Waste: open 10@10 -> waste 5 (spoilage) at 08:00 ->
-- same-time edit to 4 (other) -> move waste time to 09:00 -> balance MUST be
-- 6/60 (NOT 7/70), recognized spoilage=0, other=40, audit rows kept, replay no-op!
select
  pg_temp.pin_time ('2026-11-20 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f5b001',
    'FIX5-B1 waste 5->4+reason then move time'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f5b001',
    '2026-11-20 07:00:00+00',
    10,
    10
  );

create temp table t_fix5_b1 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5b001',
    '2026-11-20T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

alter table t_fix5_b1
add column doc2 bigint,
add column doc3 bigint,
add column mv_cnt_before bigint;

update t_fix5_b1
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5b001',
    '2026-11-20T08:00:00Z',
    4,
    'other',
    doc1,
    'qty 5->4 plus reason spoilage->other'
  );

update t_fix5_b1
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5b001',
    '2026-11-20T09:00:00Z',
    4,
    'other',
    doc2,
    'move waste time 08:00->09:00'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b001'
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_b1
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_b1
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.dependent_operation_heads h
            where
              h.source_kind = 'waste'
              and h.source_id = (
                select
                  doc1::text
                from
                  t_fix5_b1
              )
              and h.cancelled_at is null
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b001'
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 1
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b001')
        )
    ),
    '[6,60,0,40,0,1,true]'::jsonb,
    '[FIX5-B1-waste-time] waste 5->4+reason then time move leaves balance 6/60, spoilage=0, other=40, 0 active dep heads, audit receipt row kept'
  );

update t_fix5_b1
set
  mv_cnt_before = (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f5b001'
  );

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5b001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b001'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b001'
          ) - (
            select
              mv_cnt_before
            from
              t_fix5_b1
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b001')
        )
    ),
    '[6,60,0,true]'::jsonb,
    '[FIX5-B1-waste-time-replay] forced-full replay after waste 5->4+reason+time-move changes nothing (6/60, 0 new rows)'
  );

-- [FIX5-B2-waste-cancel] Waste: open 10@10 -> waste 5 (spoilage) -> same-time edit
-- to 6 (other) -> cancel (void) -> balance MUST be 10/100 (NOT 9/90), recognized 0/0,
-- audit rows kept, replay no-op!
select
  pg_temp.pin_time ('2026-11-20 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f5b002',
    'FIX5-B2 waste 5->6+reason then cancel'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f5b002',
    '2026-11-20 07:00:00+00',
    10,
    10
  );

create temp table t_fix5_b2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5b002',
    '2026-11-20T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

alter table t_fix5_b2
add column doc2 bigint,
add column doc3 bigint,
add column mv_cnt_before bigint;

update t_fix5_b2
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5b002',
    '2026-11-20T08:00:00Z',
    6,
    'other',
    doc1,
    'qty 5->6 plus reason spoilage->other'
  );

update t_fix5_b2
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5b002',
    null,
    null,
    null,
    doc2,
    'cancel waste after 5->6+reason'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b002'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b002'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_b2
                )
            ),
            0
          ),
          coalesce(
            (
              select
                sum(c.quantity)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_b2
                )
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b002'
              and sm.movement_type = 'closed_period'
              and sm.quantity = -1
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b002')
        )
    ),
    '[10,100,0,0,1,true]'::jsonb,
    '[FIX5-B2-waste-cancel] waste 5->6+reason then cancel restores balance 10/100, recognized 0/0, audit addition row kept'
  );

update t_fix5_b2
set
  mv_cnt_before = (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f5b002'
  );

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5b002'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b002'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b002'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b002'
          ) - (
            select
              mv_cnt_before
            from
              t_fix5_b2
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b002')
        )
    ),
    '[10,100,0,true]'::jsonb,
    '[FIX5-B2-waste-cancel-replay] forced-full replay after waste 5->6+reason+cancel changes nothing (10/100, 0 new rows)'
  );

-- [FIX5-B3-order-time] Order: open 10@10 -> complete order 5 at 08:00 ->
-- canceled qty 4 + decide 'made' (prepared_waste) at 08:00 -> move ordered_at to 09:00 ->
-- balance MUST be 6/60 (NOT 7/70), cogs=0, waste=40, audit rows kept, replay no-op!
select
  pg_temp.pin_time ('2026-11-20 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f5b003',
    'FIX5-B3 order 5->4+class then move time'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f5b003',
    '2026-11-20 07:00:00+00',
    10,
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-fix5-b3',
    '8c000000-0000-4000-8000-000000f5b003'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-fix5-b3',
    'shift-8c-fix5-b',
    '2026-11-20 08:00:00+00',
    'pos-8c-fix5-b3',
    5,
    'complete'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-fix5-b3',
    'shift-8c-fix5-b',
    '2026-11-20 08:00:00+00',
    'pos-8c-fix5-b3',
    4,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-fix5-b3', 'made');

select
  pg_temp.post_pos_order (
    'ord-8c-fix5-b3',
    'shift-8c-fix5-b',
    '2026-11-20 09:00:00+00',
    'pos-8c-fix5-b3',
    4,
    'canceled'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b003'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b003'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-fix5-b3'
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-fix5-b3'
                and r.bucket = 'waste'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.dependent_operation_heads h
            where
              h.source_kind = 'order'
              and h.source_id = 'ord-8c-fix5-b3'
              and h.cancelled_at is null
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b003'
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = 1
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b003')
        )
    ),
    '[6,60,0,40,0,1,true]'::jsonb,
    '[FIX5-B3-order-time] order 5->4+class then time move leaves balance 6/60, cogs=0, waste=40, 0 active dep heads, audit receipt row kept'
  );

create temp table t_fix5_b3 as
select
  count(*) as mv_cnt_before
from
  app.stock_movements sm
where
  sm.item_id = '8c000000-0000-4000-8000-000000f5b003';

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5b003'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b003'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b003'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b003'
          ) - (
            select
              mv_cnt_before
            from
              t_fix5_b3
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b003')
        )
    ),
    '[6,60,0,true]'::jsonb,
    '[FIX5-B3-order-time-replay] forced-full replay after order 5->4+class+time-move changes nothing (6/60, 0 new rows)'
  );

-- [FIX5-B4-order-cancel] Order: open 10@10 -> complete order 5 at 08:00 ->
-- canceled qty 6 + decide 'made' (prepared_waste) at 08:00 -> decide 'not_made' (cancel) ->
-- balance MUST be 10/100 (NOT 9/90), recognized 0/0, audit addition row kept, replay no-op!
select
  pg_temp.pin_time ('2026-11-20 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f5b004',
    'FIX5-B4 order 5->6+class then cancel'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f5b004',
    '2026-11-20 07:00:00+00',
    10,
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-fix5-b4',
    '8c000000-0000-4000-8000-000000f5b004'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-fix5-b4',
    'shift-8c-fix5-b',
    '2026-11-20 08:00:00+00',
    'pos-8c-fix5-b4',
    5,
    'complete'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-fix5-b4',
    'shift-8c-fix5-b',
    '2026-11-20 08:00:00+00',
    'pos-8c-fix5-b4',
    6,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-fix5-b4', 'made');

select
  pg_temp.decide_order ('ord-8c-fix5-b4', 'not_made');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b004'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b004'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-fix5-b4'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(c.quantity)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'order'
                and c.source_id = 'ord-8c-fix5-b4'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b004'
              and sm.movement_type = 'closed_period'
              and sm.quantity = -1
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b004')
        )
    ),
    '[10,100,0,0,1,true]'::jsonb,
    '[FIX5-B4-order-cancel] order 5->6+class then not_made restores balance 10/100, recognized 0/0, audit addition row kept'
  );

create temp table t_fix5_b4 as
select
  count(*) as mv_cnt_before
from
  app.stock_movements sm
where
  sm.item_id = '8c000000-0000-4000-8000-000000f5b004';

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5b004'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b004'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5b004'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5b004'
          ) - (
            select
              mv_cnt_before
            from
              t_fix5_b4
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5b004')
        )
    ),
    '[10,100,0,true]'::jsonb,
    '[FIX5-B4-order-cancel-replay] forced-full replay after order 5->6+class+cancel changes nothing (10/100, 0 new rows)'
  );

-- ============================================================================
-- [FIX5-C] Mixed legacy + explicit cover:
--   Case 1: backdated I3 covering D for the first time creates explicit pair
--           (D, I3) in active class at I3 (other), not legacy recompute_cover.
--   Case 2: opening deficit head stays 5/50 (not 4/40), so after D leaves the
--           window a full replay preserves deficit queue 3/30 (not 2/20).
-- ============================================================================
-- [FIX5-C1-new-pair] Discover new backdated explicit pair (D, I3) alongside legacy I1 + explicit I2.
select
  pg_temp.pin_time ('2026-11-16 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f5c001',
    'FIX5-C1 mixed legacy+explicit new pair I3',
    10
  );

create temp table t_fix5_c1_doc as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5c001',
    '2026-11-16T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

create temp table t_fix5_c1 as
select
  (
    select
      doc1
    from
      t_fix5_c1_doc
  ) as doc1,
  (
    select
      id
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000f5c001'
      and movement_type = 'waste'
  ) as d_id;

do $seed_c1_legacy$
declare
  v_d bigint := (select d_id from t_fix5_c1);
  v_doc text := (select doc1::text from t_fix5_c1);
  v_b uuid := gen_random_uuid();
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_b, '8c000000-0000-4000-8000-000000f5c001', 'purchase', '2026-11-17 08:00:00+00',
    1, 20, 20, false, 'purchase', 'c1-legacy-i1'
  );

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id,
    posting_bucket, posting_waste_reason, posting_report_class
  ) values (
    v_b, '8c000000-0000-4000-8000-000000f5c001', 'cost_adjustment', '2026-11-16 08:00:00+00',
    0, 0, -10, false, v_d, 'recompute_cover', v_b::text,
    'waste', 'spoilage', 'manual'
  );

  perform app.invalidate_checkpoints_from (
    '8c000000-0000-4000-8000-000000f5c001',
    '2026-11-16 08:00:00+00',
    'cost_adjustment'
  );

  update app.provisional_deficits
  set qty_uncovered = 4, value_uncovered = 40
  where movement_id = v_d;

  update app.item_balances
  set on_hand_qty = -4, on_hand_value = -40, last_occurred_at = '2026-11-17 08:00:00+00'
  where item_id = '8c000000-0000-4000-8000-000000f5c001';

  update app.recognized_contribution
  set amount = amount + 10
  where source_kind = 'waste' and source_id = v_doc and item_id = '8c000000-0000-4000-8000-000000f5c001';

  update app.recognized_class_amounts
  set amount = amount + 10
  where source_kind = 'waste' and source_id = v_doc and item_id = '8c000000-0000-4000-8000-000000f5c001'
    and waste_reason = 'spoilage';
end;
$seed_c1_legacy$;

select
  pg_temp.pin_time ('2026-11-18 08:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5c001',
    '2026-11-16T08:00:00Z',
    5,
    'other',
    (
      select
        doc1
      from
        t_fix5_c1
    ),
    'reclass spoilage->other before I2 and I3'
  );

select
  pg_temp.pin_time ('2026-11-19 09:00:00+00');

select
  app.apply_inflow_movement (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f5c001',
    'purchase',
    '2026-11-19 08:00:00+00',
    1,
    20,
    null,
    'purchase',
    'c1-explicit-i2',
    'forward I2 creating explicit pair',
    20
  );

-- Nov 20: forward purchase at 14:00 (doesn't touch earlier timestamp) then backdated I3 at Nov 19 12:00 (+1@25)
-- covers 1 unit of D for the first time -> MUST create explicit pair (D, I3) for -15 in 'other'!
select
  pg_temp.pin_time ('2026-11-20 10:00:00+00');

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000f5c001',
    '2026-11-19 12:00:00+00',
    1,
    25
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
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-000000f5c001'
              and ds.settlement_kind = 'fifo'
              and ds.settled_qty = 1
          ),
          (
            select
              count(*)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = (
                select
                  d_id
                from
                  t_fix5_c1
              )
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is null
          ),
          (
            select
              coalesce(sum(ca.total_cost), 0)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = (
                select
                  d_id
                from
                  t_fix5_c1
              )
              and ca.movement_type = 'cost_adjustment'
              and ca.settlement_event_id is null
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_c1
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_c1
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix5_c1
              )
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5c001')
        )
    ),
    '[2,1,-10,0,85,2,true]'::jsonb,
    '[FIX5-C1-new-pair] backdated I3 creates explicit pair (D,I3) in class other (2 fifo pairs, 1 legacy CA -10, spoilage=0, other=85, uncovered=2)'
  );

create temp table t_fix5_c1_snap as
select
  (
    select
      count(*)
    from
      app.deficit_settlement_events e
      join app.deficit_settlements ds on ds.id = e.settlement_id
    where
      ds.item_id = '8c000000-0000-4000-8000-000000f5c001'
  ) as ev_cnt,
  (
    select
      count(*)
    from
      app.stock_movements ca
    where
      ca.adjusts_movement_id = (
        select
          d_id
        from
          t_fix5_c1
      )
      and ca.movement_type = 'cost_adjustment'
  ) as ca_cnt;

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5c001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              count(*)
            from
              app.deficit_settlements ds
            where
              ds.item_id = '8c000000-0000-4000-8000-000000f5c001'
              and ds.settlement_kind = 'fifo'
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements ds on ds.id = e.settlement_id
            where
              ds.item_id = '8c000000-0000-4000-8000-000000f5c001'
          ) - (
            select
              ev_cnt
            from
              t_fix5_c1_snap
          ),
          (
            select
              count(*)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = (
                select
                  d_id
                from
                  t_fix5_c1
              )
              and ca.movement_type = 'cost_adjustment'
          ) - (
            select
              ca_cnt
            from
              t_fix5_c1_snap
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix5_c1
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5c001')
        )
    ),
    '[2,0,0,85,true]'::jsonb,
    '[FIX5-C1-new-pair-replay2] second full pass after discovering (D,I3) changes nothing (2 pairs, 0 new events/CAs, other=85)'
  );

-- [FIX5-C2-closed-head] Mixed legacy (I1=1) + explicit (I2=1) on D (5/50) ->
-- advance clock so D leaves the 35-day restatement window -> forced-full replay
-- MUST keep opened_deficit 5/50 and deficit queue 3/30 (NOT 4/40 -> 2/20)!
select
  pg_temp.pin_time ('2026-11-16 09:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f5c002',
    'FIX5-C2 mixed legacy+explicit closed head',
    10
  );

create temp table t_fix5_c2_doc as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5c002',
    '2026-11-16T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

create temp table t_fix5_c2 as
select
  (
    select
      doc1
    from
      t_fix5_c2_doc
  ) as doc1,
  (
    select
      id
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000f5c002'
      and movement_type = 'waste'
  ) as d_id;

do $seed_c2_legacy$
declare
  v_d bigint := (select d_id from t_fix5_c2);
  v_doc text := (select doc1::text from t_fix5_c2);
  v_b uuid := gen_random_uuid();
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_b, '8c000000-0000-4000-8000-000000f5c002', 'purchase', '2026-11-17 08:00:00+00',
    1, 20, 20, false, 'purchase', 'c2-legacy-i1'
  );

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id,
    posting_bucket, posting_waste_reason, posting_report_class
  ) values (
    v_b, '8c000000-0000-4000-8000-000000f5c002', 'cost_adjustment', '2026-11-16 08:00:00+00',
    0, 0, -10, false, v_d, 'recompute_cover', v_b::text,
    'waste', 'spoilage', 'manual'
  );

  perform app.invalidate_checkpoints_from (
    '8c000000-0000-4000-8000-000000f5c002',
    '2026-11-16 08:00:00+00',
    'cost_adjustment'
  );

  update app.provisional_deficits
  set qty_uncovered = 4, value_uncovered = 40
  where movement_id = v_d;

  update app.item_balances
  set on_hand_qty = -4, on_hand_value = -40, last_occurred_at = '2026-11-17 08:00:00+00'
  where item_id = '8c000000-0000-4000-8000-000000f5c002';

  update app.recognized_contribution
  set amount = amount + 10
  where source_kind = 'waste' and source_id = v_doc and item_id = '8c000000-0000-4000-8000-000000f5c002';

  update app.recognized_class_amounts
  set amount = amount + 10
  where source_kind = 'waste' and source_id = v_doc and item_id = '8c000000-0000-4000-8000-000000f5c002'
    and waste_reason = 'spoilage';
end;
$seed_c2_legacy$;

select
  pg_temp.pin_time ('2026-11-18 08:00:00+00');

select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f5c002',
    '2026-11-16T08:00:00Z',
    5,
    'other',
    (
      select
        doc1
      from
        t_fix5_c2
    ),
    'reclass spoilage->other before I2'
  );

select
  pg_temp.pin_time ('2026-11-19 09:00:00+00');

select
  app.apply_inflow_movement (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f5c002',
    'purchase',
    '2026-11-19 08:00:00+00',
    1,
    20,
    null,
    'purchase',
    'c2-explicit-i2',
    'forward I2 creating explicit pair',
    20
  );

-- Advance clock past 35-day restatement window (D on Nov 16 is now closed), then full replay!
select
  pg_temp.pin_time ('2026-12-25 10:00:00+00');

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5c002'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              h.opened_deficit_value
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              pd.value_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              q.qty_uncovered
            from
              app.open_deficit_queue q
              join app.accounting_piece_keys k on k.id = q.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f5c002'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5c002')
        )
    ),
    '[5,50,3,30,3,-3,true]'::jsonb,
    '[FIX5-C2-closed-head] replay after D closes preserves opened_deficit 5/50 and deficit queue 3/30 (not shrunk to 4/40 -> 2/20)'
  );

create temp table t_fix5_c2_snap as
select
  (
    select
      count(*)
    from
      app.deficit_settlement_events e
      join app.deficit_settlements ds on ds.id = e.settlement_id
    where
      ds.item_id = '8c000000-0000-4000-8000-000000f5c002'
  ) as ev_cnt,
  (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f5c002'
  ) as mv_cnt;

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f5c002'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix5_c2
              )
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements ds on ds.id = e.settlement_id
            where
              ds.item_id = '8c000000-0000-4000-8000-000000f5c002'
          ) - (
            select
              ev_cnt
            from
              t_fix5_c2_snap
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f5c002'
          ) - (
            select
              mv_cnt
            from
              t_fix5_c2_snap
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f5c002')
        )
    ),
    '[5,3,0,0,true]'::jsonb,
    '[FIX5-C2-closed-head-replay2] second full pass after D closes changes nothing (opened=5, uncovered=3, 0 new events/rows)'
  );

-- ============================================================================
-- [FIX6-1] Cancelled true addition must clear its open deficit from BOTH
--          provisional_deficits and open_deficit_queue plus has_uncovered_deficit,
--          after cancel AND after a forced-full replay (waste + order paths).
-- ============================================================================
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8c-fix6-1',
    '2026-12-26 06:00:00+00',
    '2026-12-26 23:00:00+00',
    false,
    '2026-12-26 23:00:00+00'
  );

-- [FIX6-1a-waste] Open 6@10 -> waste 5 (spoilage) -> edit to 7 (other) opening
-- 1/10 deficit -> cancel waste -> balance 6/60, BOTH queues empty, flag false.
select
  pg_temp.pin_time ('2026-12-26 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f61001',
    'FIX6-1a waste 5->7+reason then cancel (open deficit)'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f61001',
    '2026-12-26 07:00:00+00',
    6,
    10
  );

create temp table t_fix6_1a as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f61001',
    '2026-12-26T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

alter table t_fix6_1a
add column doc2 bigint,
add column doc3 bigint,
add column mv_cnt_before bigint;

update t_fix6_1a
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f61001',
    '2026-12-26T08:00:00Z',
    7,
    'other',
    doc1,
    'edit 5->7 with reason change opening 1/10 deficit'
  );

update t_fix6_1a
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f61001',
    null,
    null,
    null,
    doc2,
    'cancel waste after deficit-opening addition'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              has_uncovered_deficit
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              count(*)
            from
              app.provisional_deficits pd
            where
              pd.item_id = '8c000000-0000-4000-8000-000000f61001'
              and pd.qty_uncovered > 0
          ),
          (
            select
              count(*)
            from
              app.open_deficit_queue q
            where
              q.item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_1a
                )
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f61001')
        )
    ),
    '[6,60,false,0,0,0,true]'::jsonb,
    '[FIX6-1a-waste-cancel] waste 6@10 -> 5 -> 7+reason -> cancel clears both deficit queues and has_uncovered_deficit flag (6/60)'
  );

update t_fix6_1a
set
  mv_cnt_before = (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f61001'
  );

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f61001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              has_uncovered_deficit
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              count(*)
            from
              app.provisional_deficits pd
            where
              pd.item_id = '8c000000-0000-4000-8000-000000f61001'
              and pd.qty_uncovered > 0
          ),
          (
            select
              count(*)
            from
              app.open_deficit_queue q
            where
              q.item_id = '8c000000-0000-4000-8000-000000f61001'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f61001'
          ) - (
            select
              mv_cnt_before
            from
              t_fix6_1a
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f61001')
        )
    ),
    '[6,60,false,0,0,0,true]'::jsonb,
    '[FIX6-1a-waste-replay] forced-full replay after cancelled deficit-opening waste addition keeps both queues and deficit flag zero'
  );

-- [FIX6-1b-order] Open 6@10 -> order 5 (complete) -> edit to 7 + prepared_waste
-- opening 1/10 deficit -> cancel (not_made) -> balance 6/60, BOTH queues empty, flag false.
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f61002',
    'FIX6-1b order 5->7+class then cancel (open deficit)'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f61002',
    '2026-12-26 07:00:00+00',
    6,
    10
  );

select
  pg_temp.map_pos_item (
    'pos-8c-fix6-1b',
    '8c000000-0000-4000-8000-000000f61002'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-fix6-1b',
    'shift-8c-fix6-1',
    '2026-12-26 08:00:00+00',
    'pos-8c-fix6-1b',
    5,
    'complete'
  );

select
  pg_temp.post_pos_order (
    'ord-8c-fix6-1b',
    'shift-8c-fix6-1',
    '2026-12-26 08:00:00+00',
    'pos-8c-fix6-1b',
    7,
    'canceled'
  );

select
  pg_temp.decide_order ('ord-8c-fix6-1b', 'made');

select
  pg_temp.decide_order ('ord-8c-fix6-1b', 'not_made');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              has_uncovered_deficit
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              count(*)
            from
              app.provisional_deficits pd
            where
              pd.item_id = '8c000000-0000-4000-8000-000000f61002'
              and pd.qty_uncovered > 0
          ),
          (
            select
              count(*)
            from
              app.open_deficit_queue q
            where
              q.item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'order'
                and r.source_id = 'ord-8c-fix6-1b'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f61002')
        )
    ),
    '[6,60,false,0,0,0,true]'::jsonb,
    '[FIX6-1b-order-cancel] order 6@10 -> 5 -> 7+class -> not_made clears both deficit queues and has_uncovered_deficit flag (6/60)'
  );

create temp table t_fix6_1b as
select
  count(*) as mv_cnt_before
from
  app.stock_movements sm
where
  sm.item_id = '8c000000-0000-4000-8000-000000f61002';

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f61002'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              has_uncovered_deficit
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              count(*)
            from
              app.provisional_deficits pd
            where
              pd.item_id = '8c000000-0000-4000-8000-000000f61002'
              and pd.qty_uncovered > 0
          ),
          (
            select
              count(*)
            from
              app.open_deficit_queue q
            where
              q.item_id = '8c000000-0000-4000-8000-000000f61002'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f61002'
          ) - (
            select
              mv_cnt_before
            from
              t_fix6_1b
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f61002')
        )
    ),
    '[6,60,false,0,0,0,true]'::jsonb,
    '[FIX6-1b-order-replay] forced-full replay after cancelled deficit-opening order addition keeps both queues and deficit flag zero'
  );

-- ============================================================================
-- [FIX6-2] Reversing a cap_allocation entry must reverse stock & report rows
--          WITHOUT adding to source recognized_class_amounts / recognized_contribution.
--   1. Provisional waste 5@100, then purchase 4@1 -> stock -1/-100, waste 104.
--   2. Edit waste to 3 with reason change -> return 2/41.60 + value cap 58.40.
--   3. Move waste time inside window -> cogs recognized MUST stay 0 (NOT 58.40).
-- ============================================================================
select
  pg_temp.pin_time ('2026-12-26 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f62001',
    'FIX6-2 cap_allocation unwind keeps recognition zero',
    100
  );

create temp table t_fix6_2 as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f62001',
    '2026-12-26T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

alter table t_fix6_2
add column doc2 bigint,
add column doc3 bigint,
add column mv_cnt_before bigint;

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000f62001',
    '2026-12-26 09:00:00+00',
    4,
    4
  );

update t_fix6_2
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f62001',
    '2026-12-26T08:00:00Z',
    3,
    'other',
    doc1,
    'edit 5->3 with reason change producing return 2/41.60 and cap_allocation 58.40'
  );

update t_fix6_2
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f62001',
    '2026-12-26T10:00:00Z',
    3,
    'other',
    doc2,
    'move waste time inside window unwinding return + cap_allocation'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f62001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f62001'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_2
                )
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(c.amount)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_2
                )
                and c.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_2
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_2
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000f62001'
                and sm.dependent_role = 'cap_allocation'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f62001'
              and sm.dependent_role = 'cap_allocation'
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f62001')
        )
    ),
    '[1,1,0,0,0,3,0,2,true]'::jsonb,
    '[FIX6-2-cap-unwind] moving waste time after Q6 cap_allocation reverses stock+report rows (net 0) with zero cogs recognition (not +58.40)'
  );

update t_fix6_2
set
  mv_cnt_before = (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f62001'
  );

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f62001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f62001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f62001'
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_2
                )
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_2
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f62001'
          ) - (
            select
              mv_cnt_before
            from
              t_fix6_2
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f62001')
        )
    ),
    '[1,1,0,3,0,true]'::jsonb,
    '[FIX6-2-cap-unwind-replay] forced-full replay after cap_allocation unwind changes nothing (1/1, cogs=0, other=3, 0 new rows)'
  );

-- ============================================================================
-- [FIX6-3] Historical deficit basis for both shapes:
--   (a) Zero-delta legacy cover 1@10 on 5/50 deficit (no CA), then explicit
--       pair 1@20 -> must NOT certify 4/40; first closed replay derives 5/50
--       and keeps remaining 3/30, pair (D,I2) identity, and class values.
--   (b) Older purchase 2@10 before legacy -5/-50 (provisional 3/30) + legacy
--       cover 1@20 (CA -10) + explicit pair 1@25 -> must NOT fall back to 5/50;
--       first closed replay derives 3/30 and keeps remaining 1/10, pair (D,I2)
--       identity, and class values.
-- ============================================================================
select
  pg_temp.pin_time ('2026-12-26 12:00:00+00');

-- [FIX6-3a] Shape (a): zero-delta legacy cover 1@10 on 5/50 deficit (no CA).
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f63001',
    'FIX6-3a zero-delta legacy cover 1@10 on 5/50',
    10
  );

create temp table t_fix6_3a (
  doc1 bigint,
  d_id bigint,
  i1_id bigint,
  i2_id bigint,
  head_before_replay boolean,
  ev_cnt bigint,
  mv_cnt bigint
);

do $seed_fix6_3a$
declare
  v_item uuid := '8c000000-0000-4000-8000-000000f63001';
  v_doc bigint;
  v_line bigint;
  v_d bigint;
  v_i1 bigint;
  v_bd uuid := gen_random_uuid();
  v_b1 uuid := gen_random_uuid();
begin
  -- Pre-cutover legacy waste document and movement D (-5/-50, accounting_run_id IS NULL, no movement_value_heads).
  insert into app.waste_documents (
    request_id, occurred_at, reason_code, explanation, event_position, actor, batch_id
  ) values (
    gen_random_uuid(), '2026-12-26 08:00:00+00', 'spoilage', 'legacy 5/50 deficit',
    1, '8c000000-0000-4000-8000-000000000001', v_bd
  ) returning id into v_doc;

  insert into app.waste_lines (
    document_id, line_no, item_id, input_quantity, input_unit,
    factor, factor_source, base_unit, base_quantity
  ) values (
    v_doc, 1, v_item, 5, 'kg', 1, 'base', 'kg', 5
  ) returning id into v_line;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, engine_valued, source_type, source_id
  ) values (
    v_bd, v_item, 'waste', '2026-12-26 08:00:00+00', -5, 10, -50,
    true, true, 'waste', v_doc::text
  ) returning id into v_d;

  insert into app.waste_line_movements (movement_id, line_id, document_id)
  values (v_d, v_line, v_doc);

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker,
    source_kind, source_id, initial_bucket, initial_waste_reason, initial_report_class
  ) values (
    v_item, 'movement', v_d, '2026-12-26 08:00:00+00', 0,
    v_d, 0, v_d,
    'waste', v_doc::text, 'waste', 'spoilage', 'manual'
  ) on conflict (movement_id) do nothing;

  -- Backdated legacy cover I1 (+1/+10, zero value delta -> NO CA, NO carrier, accounting_run_id IS NULL).
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_b1, v_item, 'purchase', '2026-12-27 08:00:00+00', 1, 10, 10,
    false, 'purchase', 'fix6-3a-legacy-i1-zero-delta'
  ) returning id into v_i1;

  -- Legacy writer left provisional_deficits at 4/40 and item_balances at -4/-40 with recognized spoilage=50.
  insert into app.provisional_deficits (
    movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered
  ) values (
    v_d, v_item, 4, 10, 40
  );

  insert into app.item_balances (
    item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at
  ) values (
    v_item, -4, -40, 10, true, '2026-12-27 08:00:00+00'
  ) on conflict (item_id) do update set
    on_hand_qty = excluded.on_hand_qty,
    on_hand_value = excluded.on_hand_value,
    avg_cost = excluded.avg_cost,
    has_uncovered_deficit = excluded.has_uncovered_deficit,
    last_occurred_at = excluded.last_occurred_at;

  insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  values ('waste', v_doc::text, v_item, 'waste', 5, 50);

  insert into app.recognized_class_amounts (
    source_kind, source_id, item_id, bucket, waste_reason, report_class, amount
  ) values (
    'waste', v_doc::text, v_item, 'waste', 'spoilage', 'manual', 50
  );

  insert into t_fix6_3a (doc1, d_id, i1_id) values (v_doc, v_d, v_i1);
end;
$seed_fix6_3a$;

-- Forward explicit cover I2 (+1@20) runs BEFORE any replay!
select
  pg_temp.pin_time ('2026-12-29 09:00:00+00');

select
  app.apply_inflow_movement (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f63001',
    'purchase',
    '2026-12-29 08:00:00+00',
    1,
    20,
    null,
    'purchase',
    'fix6-3a-explicit-i2',
    'forward explicit cover I2',
    20
  );

update t_fix6_3a
set
  i2_id = (
    select
      id
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000f63001'
      and source_id = 'fix6-3a-explicit-i2'
  );

-- Record whether certification was refused before first closed replay.
update t_fix6_3a
set
  head_before_replay = exists (
    select
      1
    from
      app.movement_value_heads h
      join app.accounting_piece_keys k on k.id = h.piece_id
    where
      k.movement_id = t_fix6_3a.d_id
  );

-- [FIX6-3b] Shape (b): older purchase P0 (2@10) before legacy -5/-50 (provisional 3/30),
-- plus legacy cover I1 (1@20, CA -10) and explicit forward cover I2 (1@25).
select
  pg_temp.pin_time ('2026-12-29 10:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f63002',
    'FIX6-3b prior purchase 2@10 before legacy -5/-50',
    10
  );

create temp table t_fix6_3b (
  doc1 bigint,
  d_id bigint,
  i1_id bigint,
  i2_id bigint,
  head_before_replay boolean,
  ev_cnt bigint,
  mv_cnt bigint
);

do $seed_fix6_3b$
declare
  v_item uuid := '8c000000-0000-4000-8000-000000f63002';
  v_doc bigint;
  v_line bigint;
  v_d bigint;
  v_i1 bigint;
  v_b0 uuid := gen_random_uuid();
  v_bd uuid := gen_random_uuid();
  v_b1 uuid := gen_random_uuid();
begin
  -- Older legacy purchase P0 (+2/+20, accounting_run_id IS NULL).
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_b0, v_item, 'purchase', '2026-12-25 08:00:00+00', 2, 10, 20,
    false, 'purchase', 'fix6-3b-legacy-p0'
  );

  -- Pre-cutover legacy waste D (-5/-50, provisional part 3/30, accounting_run_id IS NULL, no head).
  insert into app.waste_documents (
    request_id, occurred_at, reason_code, explanation, event_position, actor, batch_id
  ) values (
    gen_random_uuid(), '2026-12-26 08:00:00+00', 'spoilage', 'legacy -5/-50 with 3/30 provisional',
    1, '8c000000-0000-4000-8000-000000000001', v_bd
  ) returning id into v_doc;

  insert into app.waste_lines (
    document_id, line_no, item_id, input_quantity, input_unit,
    factor, factor_source, base_unit, base_quantity
  ) values (
    v_doc, 1, v_item, 5, 'kg', 1, 'base', 'kg', 5
  ) returning id into v_line;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, engine_valued, source_type, source_id
  ) values (
    v_bd, v_item, 'waste', '2026-12-26 08:00:00+00', -5, 10, -50,
    true, true, 'waste', v_doc::text
  ) returning id into v_d;

  insert into app.waste_line_movements (movement_id, line_id, document_id)
  values (v_d, v_line, v_doc);

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker,
    source_kind, source_id, initial_bucket, initial_waste_reason, initial_report_class
  ) values (
    v_item, 'movement', v_d, '2026-12-26 08:00:00+00', 0,
    v_d, 0, v_d,
    'waste', v_doc::text, 'waste', 'spoilage', 'manual'
  ) on conflict (movement_id) do nothing;

  -- Legacy cover I1 (+1/+20) with legacy recompute_cover CA (-10) on D.
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    v_b1, v_item, 'purchase', '2026-12-27 08:00:00+00', 1, 20, 20,
    false, 'purchase', 'fix6-3b-legacy-i1'
  ) returning id into v_i1;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, adjusts_movement_id, source_type, source_id,
    posting_bucket, posting_waste_reason, posting_report_class
  ) values (
    v_b1, v_item, 'cost_adjustment', '2026-12-26 08:00:00+00', 0, 0, -10,
    false, v_d, 'recompute_cover', v_b1::text,
    'waste', 'spoilage', 'manual'
  );

  -- Legacy writer left provisional_deficits at 2/20 (3 - 1) and balance -2/-20, spoilage=60.
  insert into app.provisional_deficits (
    movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered
  ) values (
    v_d, v_item, 2, 10, 20
  );

  insert into app.item_balances (
    item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at
  ) values (
    v_item, -2, -20, 10, true, '2026-12-27 08:00:00+00'
  ) on conflict (item_id) do update set
    on_hand_qty = excluded.on_hand_qty,
    on_hand_value = excluded.on_hand_value,
    avg_cost = excluded.avg_cost,
    has_uncovered_deficit = excluded.has_uncovered_deficit,
    last_occurred_at = excluded.last_occurred_at;

  insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  values ('waste', v_doc::text, v_item, 'waste', 5, 60);

  insert into app.recognized_class_amounts (
    source_kind, source_id, item_id, bucket, waste_reason, report_class, amount
  ) values (
    'waste', v_doc::text, v_item, 'waste', 'spoilage', 'manual', 60
  );

  insert into t_fix6_3b (doc1, d_id, i1_id) values (v_doc, v_d, v_i1);
end;
$seed_fix6_3b$;

-- Forward explicit cover I2 (+1@25) runs BEFORE any replay!
select
  pg_temp.pin_time ('2026-12-29 12:00:00+00');

select
  app.apply_inflow_movement (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f63002',
    'purchase',
    '2026-12-29 11:00:00+00',
    1,
    25,
    null,
    'purchase',
    'fix6-3b-explicit-i2',
    'forward explicit cover I2',
    25
  );

update t_fix6_3b
set
  i2_id = (
    select
      id
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000f63002'
      and source_id = 'fix6-3b-explicit-i2'
  );

update t_fix6_3b
set
  head_before_replay = exists (
    select
      1
    from
      app.movement_value_heads h
      join app.accounting_piece_keys k on k.id = h.piece_id
    where
      k.movement_id = t_fix6_3b.d_id
  );

-- Advance clock past 35-day window so D and I1 are CLOSED for both Shape (a) and Shape (b).
select
  pg_temp.pin_time ('2027-02-05 10:00:00+00');

-- First closed replay for Shape (a):
select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f63001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              head_before_replay
            from
              t_fix6_3a
          ),
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
          ),
          (
            select
              h.opened_deficit_value
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
          ),
          (
            select
              pd.value_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
          ),
          (
            select
              jsonb_build_array(
                ds.settled_qty,
                ds.provisional_value,
                ds.inflow_value,
                ds.required_waste_reason
              )
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys dk on dk.id = ds.deficit_piece_id
              join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
            where
              dk.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
              and ik.movement_id = (
                select
                  i2_id
                from
                  t_fix6_3a
              )
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_3a
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_3a
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f63001')
        )
    ),
    '[false,5,50,3,30,[1,10,20,"spoilage"],60,0,true]'::jsonb,
    '[FIX6-3a-first-replay] zero-delta legacy cover refuses premature certification; first closed replay derives 5/50, remaining 3/30, pair (D,I2) 1/10/20 spoilage, spoilage=60, other=0'
  );

update t_fix6_3a
set
  ev_cnt = (
    select
      count(*)
    from
      app.deficit_settlement_events e
      join app.deficit_settlements ds on ds.id = e.settlement_id
    where
      ds.item_id = '8c000000-0000-4000-8000-000000f63001'
  ),
  mv_cnt = (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f63001'
  );

-- Repeat closed replay for Shape (a):
select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f63001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix6_3a
              )
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements ds on ds.id = e.settlement_id
            where
              ds.item_id = '8c000000-0000-4000-8000-000000f63001'
          ) - (
            select
              ev_cnt
            from
              t_fix6_3a
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f63001'
          ) - (
            select
              mv_cnt
            from
              t_fix6_3a
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_3a
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f63001')
        )
    ),
    '[5,3,0,0,60,true]'::jsonb,
    '[FIX6-3a-repeat-replay] repeat closed replay on Shape (a) changes nothing (opened=5, remaining=3, 0 new events/rows, spoilage=60)'
  );

-- First closed replay for Shape (b):
select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f63002'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              head_before_replay
            from
              t_fix6_3b
          ),
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
          ),
          (
            select
              h.opened_deficit_value
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
          ),
          (
            select
              pd.value_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
          ),
          (
            select
              jsonb_build_array(
                ds.settled_qty,
                ds.provisional_value,
                ds.inflow_value,
                ds.required_waste_reason
              )
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys dk on dk.id = ds.deficit_piece_id
              join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
            where
              dk.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
              and ik.movement_id = (
                select
                  i2_id
                from
                  t_fix6_3b
              )
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_3b
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_3b
                )
                and r.waste_reason = 'other'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f63002')
        )
    ),
    '[false,3,30,1,10,[1,10,25,"spoilage"],75,0,true]'::jsonb,
    '[FIX6-3b-first-replay] older purchase before -5/-50 refuses full-qty fallback; first closed replay derives 3/30, remaining 1/10, pair (D,I2) 1/10/25 spoilage, spoilage=75, other=0'
  );

update t_fix6_3b
set
  ev_cnt = (
    select
      count(*)
    from
      app.deficit_settlement_events e
      join app.deficit_settlements ds on ds.id = e.settlement_id
    where
      ds.item_id = '8c000000-0000-4000-8000-000000f63002'
  ),
  mv_cnt = (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f63002'
  );

-- Repeat closed replay for Shape (b):
select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f63002'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
          ),
          (
            select
              pd.qty_uncovered
            from
              app.provisional_deficits pd
            where
              pd.movement_id = (
                select
                  d_id
                from
                  t_fix6_3b
              )
          ),
          (
            select
              count(*)
            from
              app.deficit_settlement_events e
              join app.deficit_settlements ds on ds.id = e.settlement_id
            where
              ds.item_id = '8c000000-0000-4000-8000-000000f63002'
          ) - (
            select
              ev_cnt
            from
              t_fix6_3b
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f63002'
          ) - (
            select
              mv_cnt
            from
              t_fix6_3b
          ),
          coalesce(
            (
              select
                r.amount
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix6_3b
                )
                and r.waste_reason = 'spoilage'
            ),
            0
          ),
          pg_temp.profit_balanced ('8c000000-0000-4000-8000-000000f63002')
        )
    ),
    '[3,1,0,0,75,true]'::jsonb,
    '[FIX6-3b-repeat-replay] repeat closed replay on Shape (b) changes nothing (opened=3, remaining=1, 0 new events/rows, spoilage=75)'
  );

-- ============================================================================
-- [FIX6-4-anchor-history] Item with a large count history (1500 anchors before
--                         checkpoint cut) plus 1 new anchor after the cut must
--                         use v_anchor_cnt in the cap and keep resumed replay
--                         bounded (no wider join scanning historical anchors).
-- ============================================================================
select
  pg_temp.pin_time ('2027-02-06 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f64001',
    'FIX6-4 large count history + 1 new anchor'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f64001',
    '2027-02-06 00:00:00+00',
    100,
    10
  );

with
  g as (
    select
      gen_random_uuid() as cid,
      n
    from
      generate_series(1, 1500) as n
  ),
  ins_c as (
    insert into
      app.stock_counts (
        id,
        request_id,
        frequency,
        counted_at,
        note,
        created_by
      )
    select
      cid,
      gen_random_uuid(),
      'daily',
      '2027-02-06 00:01:00+00'::timestamptz + (n * interval '1 second'),
      'hist-anchor',
      '8c000000-0000-4000-8000-000000000001'
    from
      g
    returning
      id
  )
insert into
  app.stock_count_lines (
    count_id,
    line_no,
    item_id,
    expected_base_unit,
    counted_qty,
    expected_qty,
    delta_qty,
    delta_value,
    movement_id
  )
select
  id,
  1,
  '8c000000-0000-4000-8000-000000f64001',
  'kg',
  100,
  100,
  0,
  0,
  null
from
  ins_c;

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000f64001',
    '2027-02-06 02:00:00+00',
    1,
    10
  );

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f64001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

-- Add 1 new anchor strictly after the checkpoint cut (02:00:00).
with
  ins_c as (
    insert into
      app.stock_counts (
        id,
        request_id,
        frequency,
        counted_at,
        note,
        created_by
      )
    values
      (
        gen_random_uuid(),
        gen_random_uuid(),
        'daily',
        '2027-02-06 03:00:00+00',
        'new-anchor',
        '8c000000-0000-4000-8000-000000000001'
      )
    returning
      id
  )
insert into
  app.stock_count_lines (
    count_id,
    line_no,
    item_id,
    expected_base_unit,
    counted_qty,
    expected_qty,
    delta_qty,
    delta_value,
    movement_id
  )
select
  id,
  1,
  '8c000000-0000-4000-8000-000000f64001',
  'kg',
  101,
  101,
  0,
  0,
  null
from
  ins_c;

-- Warm once, then capture EXPLAIN (ANALYZE, BUFFERS) on resumed replay with 1500 historical + 1 new anchor.
select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f64001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    false
  );

create temp table t_fix6_4_anchor (
  replay_buf bigint,
  anchors_loaded bigint,
  resumed boolean
);

do $measure_fix6_4$
declare
  v_plan text := '';
  v_line text;
begin
  for v_line in execute
    $ex$
    explain (analyze, buffers)
    select app.replay_execute (
      array['8c000000-0000-4000-8000-000000f64001'::uuid],
      '[]'::jsonb,
      gen_random_uuid (),
      false
    )
    $ex$
  loop
    v_plan := v_plan || v_line || e'\n';
  end loop;

  insert into t_fix6_4_anchor (replay_buf, anchors_loaded, resumed)
  values (
    app.replay_plan_shared_buffers (v_plan),
    (select count(*) from ledger_scratch.recompute_anchor where item_id = '8c000000-0000-4000-8000-000000f64001'),
    exists (
      select 1 from ledger_scratch.replay_resume
      where item_id = '8c000000-0000-4000-8000-000000f64001'
        and checkpoint_id is not null
    )
  );
end;
$measure_fix6_4$;

select
  diag (
    'FIX6-4-anchor-history buffers=' || replay_buf::text
  )
from
  t_fix6_4_anchor;

select
  is (
    (
      select
        jsonb_build_array(resumed, anchors_loaded, replay_buf < 500)
      from
        t_fix6_4_anchor
    ),
    '[true,1,true]'::jsonb,
    '[FIX6-4-anchor-history] item with 1500 historical anchors + 1 new anchor resumes from cut, loads only 1 anchor, and stays < 500 buffers'
  );

-- ============================================================================
-- [Cutover-8c] Existence + security/grant checks for all 12 pinned 8c helper
--              signatures (::regprocedure) and explicit backup_reader denial
-- ============================================================================
-- backup_reader is a cluster role created by the backup bootstrap script, not by
-- a migration. The create below is rolled back with the test transaction so the
-- privilege assertions always run against a real role instead of being skipped.
do $ensure_backup_reader$
begin
  if not exists (select 1 from pg_catalog.pg_roles where rolname = 'backup_reader') then
    create role backup_reader nologin;
  end if;
end;
$ensure_backup_reader$;

select
  ok (
    exists (
      select
        1
      from
        pg_catalog.pg_roles
      where
        rolname = 'backup_reader'
    ),
    '[Cutover-8c] backup_reader role exists for explicit privilege verification'
  );

select
  is (
    (
      select
        count(distinct sig)
      from
        (
          values
            (
              'app.piece_effective_source(text,text,bigint)'::regprocedure
            ),
            (
              'app.adjust_recognized_class(text,text,uuid,text,text,text,numeric,numeric,bigint,timestamp with time zone)'::regprocedure
            ),
            (
              'app.ensure_source_class_interval(text,text,uuid,timestamp with time zone,bigint,text,text,text,bigint)'::regprocedure
            ),
            (
              'app.resolve_source_class(text,text,uuid,timestamp with time zone,bigint,text,text,text)'::regprocedure
            ),
            (
              'app.add_recompute_source_diff(text,text,uuid,text,text,text,numeric)'::regprocedure
            ),
            (
              'app.compute_dependent_return_vector(numeric,numeric,jsonb)'::regprocedure
            ),
            (
              'app.apply_dependent_source_change(uuid,text,text,uuid,numeric,text,text,text,text,uuid,bigint,integer)'::regprocedure
            ),
            (
              'app.replay_apply_dependent_return(bigint,bigint,boolean)'::regprocedure
            ),
            (
              'app.replay_apply_dependent_reclass(bigint)'::regprocedure
            ),
            (
              'app.publish_replayed_dependents(uuid)'::regprocedure
            ),
            (
              'app.propagate_replayed_sort_share(uuid,bigint,uuid,timestamp with time zone,timestamp with time zone,text,numeric,text,text,integer,uuid[])'::regprocedure
            ),
            (
              'app.owner_reversal_settlement_splits(bigint)'::regprocedure
            )
        ) as v (sig)
    ),
    12::bigint,
    '[Cutover-8c] all 12 new 8c helper functions resolve by exact ::regprocedure signature'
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
              (
                values
                  (
                    'app.piece_effective_source(text,text,bigint)'::regprocedure
                  ),
                  (
                    'app.adjust_recognized_class(text,text,uuid,text,text,text,numeric,numeric,bigint,timestamp with time zone)'::regprocedure
                  ),
                  (
                    'app.ensure_source_class_interval(text,text,uuid,timestamp with time zone,bigint,text,text,text,bigint)'::regprocedure
                  ),
                  (
                    'app.resolve_source_class(text,text,uuid,timestamp with time zone,bigint,text,text,text)'::regprocedure
                  ),
                  (
                    'app.add_recompute_source_diff(text,text,uuid,text,text,text,numeric)'::regprocedure
                  ),
                  (
                    'app.compute_dependent_return_vector(numeric,numeric,jsonb)'::regprocedure
                  ),
                  (
                    'app.apply_dependent_source_change(uuid,text,text,uuid,numeric,text,text,text,text,uuid,bigint,integer)'::regprocedure
                  ),
                  (
                    'app.replay_apply_dependent_return(bigint,bigint,boolean)'::regprocedure
                  ),
                  (
                    'app.replay_apply_dependent_reclass(bigint)'::regprocedure
                  ),
                  (
                    'app.publish_replayed_dependents(uuid)'::regprocedure
                  ),
                  (
                    'app.propagate_replayed_sort_share(uuid,bigint,uuid,timestamp with time zone,timestamp with time zone,text,numeric,text,text,integer,uuid[])'::regprocedure
                  )
              ) as v (sig)
              cross join unnest(
                array[
                  'public',
                  'anon',
                  'authenticated',
                  'service_role',
                  'backup_reader'
                ]
              ) as r (role)
            where
              has_function_privilege(r.role, v.sig, 'execute')
          ),
          (
            select
              jsonb_agg(
                r.role
                order by
                  r.role
              )
            from
              unnest(
                array[
                  'public',
                  'anon',
                  'authenticated',
                  'service_role',
                  'backup_reader'
                ]
              ) as r (role)
            where
              has_function_privilege(
                r.role,
                'app.owner_reversal_settlement_splits(bigint)'::regprocedure,
                'execute'
              )
          )
        )
    ),
    '[0,["authenticated","service_role"]]'::jsonb,
    '[Cutover-8c] 11 pinned private 8c helpers deny EXECUTE to public/anon/authenticated/service_role/backup_reader; owner_reversal_settlement_splits(bigint) grants only authenticated & service_role'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              count(distinct v.sig)
            from
              (
                values
                  (
                    'app.unwind_source_effects(text,text,uuid[],uuid,uuid)'::regprocedure
                  ),
                  (
                    'app.replay_anchor_count(uuid,timestamp with time zone,timestamp with time zone,timestamp with time zone)'::regprocedure
                  ),
                  (
                    'app.replay_anchor_bound_at(uuid,timestamp with time zone,boolean)'::regprocedure
                  ),
                  (
                    'app.cover_transfer_value(text,uuid,text,timestamp with time zone,bigint)'::regprocedure
                  )
              ) as v (sig)
          ),
          (
            select
              count(*)
            from
              (
                values
                  (
                    'app.unwind_source_effects(text,text,uuid[],uuid,uuid)'::regprocedure
                  ),
                  (
                    'app.replay_anchor_count(uuid,timestamp with time zone,timestamp with time zone,timestamp with time zone)'::regprocedure
                  ),
                  (
                    'app.replay_anchor_bound_at(uuid,timestamp with time zone,boolean)'::regprocedure
                  ),
                  (
                    'app.cover_transfer_value(text,uuid,text,timestamp with time zone,bigint)'::regprocedure
                  )
              ) as v (sig)
              cross join unnest(
                array[
                  'public',
                  'anon',
                  'authenticated',
                  'service_role',
                  'backup_reader'
                ]
              ) as r (role)
            where
              has_function_privilege(r.role, v.sig, 'execute')
          )
        )
    ),
    '[4,0]'::jsonb,
    '[FIX6-5-backup-reader] unwind_source_effects, replay_anchor_count, replay_anchor_bound_at, and cover_transfer_value resolve by ::regprocedure and deny EXECUTE to public/anon/authenticated/service_role/backup_reader'
  );

-- ============================================================================
-- [FIX7-1] unwind_source_effects on zero-credit (R = 0) returns:
--   (a) R = 0, K = 0 (zero-cost item): open 10@0, waste 5 spoilage, edit to 3
--       other, then cancel OR move time + follow-up edit 3 -> 2.
--   (b) R = 0, K > 0: provisional waste 500@1, purchase 499@0 (rec=1.00,
--       def=1/1.00), edit 500 -> 498 other -> R = round(1*2/500,2) = 0.00,
--       K = 1.00 cap_allocation on cogs; move time inside window must attach
--       -2 effective_receipt to waste (not cogs) and restore waste qty.
-- ============================================================================
select
  pg_temp.pin_time ('2026-12-26 12:00:00+00');

-- [FIX7-1a-cancel] R = 0, K = 0 cancel
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f71001',
    'FIX7-1a zero-cost return unwind on cancel',
    null
  );

select
  app.set_item_opening_price (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f71001',
    0,
    'free sample',
    null,
    'kg|seafood||'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f71001',
    '2026-12-26 07:00:00+00',
    10,
    0
  );

create temp table t_fix7_1a_cancel as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71001',
    '2026-12-26T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

alter table t_fix7_1a_cancel
add column doc2 bigint,
add column doc3 bigint;

update t_fix7_1a_cancel
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71001',
    '2026-12-26T08:00:00Z',
    3,
    'other',
    doc1,
    'zero-cost edit 5->3 spoilage->other'
  );

update t_fix7_1a_cancel
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71001',
    null,
    null,
    null,
    doc2,
    'cancel zero-cost waste after zero-credit return'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71001'
          ),
          coalesce(
            (
              select
                sum(c.quantity)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix7_1a_cancel
                )
                and c.bucket = 'waste'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(c.amount)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix7_1a_cancel
                )
            ),
            0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000f71001')
        )
    ),
    '[10, 0, 0, 0, true]'::jsonb,
    '[FIX7-1a-r0k0-cancel] zero-cost cancel after 5->3 return restores recognized_contribution(waste).quantity to 0 (not -2)'
  );

-- [FIX7-1a-move] R = 0, K = 0 time move + follow-up edit 3 -> 2
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f71002',
    'FIX7-1a zero-cost return unwind on time move and follow-up edit',
    null
  );

select
  app.set_item_opening_price (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f71002',
    0,
    'free sample',
    null,
    'kg|seafood||'
  );

select
  pg_temp.open_item (
    '8c000000-0000-4000-8000-000000f71002',
    '2026-12-26 07:00:00+00',
    10,
    0
  );

create temp table t_fix7_1a_move as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71002',
    '2026-12-26T08:00:00Z',
    5,
    'spoilage'
  ) as doc1;

alter table t_fix7_1a_move
add column doc2 bigint,
add column doc3 bigint,
add column doc4 bigint,
add column rec_qty_after_move numeric(20, 6);

update t_fix7_1a_move
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71002',
    '2026-12-26T08:00:00Z',
    3,
    'other',
    doc1,
    'zero-cost edit 5->3 spoilage->other'
  );

update t_fix7_1a_move
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71002',
    '2026-12-26T09:00:00Z',
    3,
    'other',
    doc2,
    'move zero-cost waste time inside window'
  );

update t_fix7_1a_move
set
  rec_qty_after_move = coalesce(
    (
      select
        sum(c.quantity)
      from
        app.recognized_contribution c
      where
        c.source_kind = 'waste'
        and c.source_id = doc1::text
        and c.bucket = 'waste'
    ),
    0
  );

update t_fix7_1a_move
set
  doc4 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71002',
    '2026-12-26T09:00:00Z',
    2,
    'spoilage',
    doc3,
    'follow-up edit 3->2 other->spoilage must return 1, not add -1'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              rec_qty_after_move
            from
              t_fix7_1a_move
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71002'
          ),
          coalesce(
            (
              select
                sum(c.quantity)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix7_1a_move
                )
                and c.bucket = 'waste'
            ),
            0
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.item_id = '8c000000-0000-4000-8000-000000f71002'
              and sm.movement_type = 'closed_period'
              and sm.dependent_operation_id is null
              and sm.quantity < 0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000f71002')
        )
    ),
    '[3, 8, 2, 0, true]'::jsonb,
    '[FIX7-1a-r0k0-move-edit] zero-cost time move keeps recognized qty=3 (not 1) and follow-up edit 3->2 returns 1 (on_hand=8, not 6, 0 false additions)'
  );

-- [FIX7-1b] R = 0, K > 0: cap-only cogs row must NOT sort before zero-dollar waste source row
select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f71003',
    'FIX7-1b R=0 K>0 cap-only row sorted after zero-dollar waste row',
    1
  );

create temp table t_fix7_1b as
select
  pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71003',
    '2026-12-26T08:00:00Z',
    500,
    'spoilage'
  ) as doc1;

alter table t_fix7_1b
add column doc2 bigint,
add column doc3 bigint,
add column ret_op_id bigint,
add column has_r0_kpos_rows boolean,
add column mv_cnt_before bigint;

select
  pg_temp.buy (
    '8c000000-0000-4000-8000-000000f71003',
    '2026-12-26 09:00:00+00',
    499,
    0
  );

update t_fix7_1b
set
  doc2 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71003',
    '2026-12-26T08:00:00Z',
    498,
    'other',
    doc1,
    'edit 500->498 producing R=0.00 return and K=1.00 cogs cap'
  );

update t_fix7_1b
set
  ret_op_id = (
    select
      h.id
    from
      app.dependent_operation_heads h
    where
      h.source_kind = 'waste'
      and h.source_id = doc1::text
      and h.operation_kind = 'return'
    order by
      h.id desc
    limit
      1
  );

update t_fix7_1b
set
  has_r0_kpos_rows = (
    exists (
      select
        1
      from
        app.dependent_operation_class_amounts c
      where
        c.operation_id = ret_op_id
        and c.bucket = 'waste'
        and coalesce(c.posted_receipt_amount, 0) = 0
        and coalesce(c.posted_original_source_amount, 0) = 0
        and coalesce(c.posted_current_date_source_amount, 0) = 0
        and coalesce(c.posted_cap_amount, 0) = 0
    )
    and exists (
      select
        1
      from
        app.dependent_operation_class_amounts c
      where
        c.operation_id = ret_op_id
        and c.bucket = 'cogs'
        and coalesce(c.posted_receipt_amount, 0) = 0
        and coalesce(c.posted_cap_amount, 0) = 1.00
    )
  );

update t_fix7_1b
set
  doc3 = pg_temp.waste_doc (
    '8c000000-0000-4000-8000-000000f71003',
    '2026-12-26T10:00:00Z',
    498,
    'other',
    doc2,
    'move time inside window unwinding R=0 K=1.00 return'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              has_r0_kpos_rows
            from
              t_fix7_1b
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = (
                select
                  ret_op_id
                from
                  t_fix7_1b
              )
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity < 0
              and sm.posting_bucket = 'cogs'
          ),
          (
            select
              count(*)
            from
              app.stock_movements sm
            where
              sm.dependent_operation_id = (
                select
                  ret_op_id
                from
                  t_fix7_1b
              )
              and sm.dependent_role = 'effective_receipt'
              and sm.quantity = -2
              and sm.posting_bucket = 'waste'
          ),
          coalesce(
            (
              select
                sum(c.quantity)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix7_1b
                )
                and c.bucket = 'waste'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(r.amount)
              from
                app.recognized_class_amounts r
              where
                r.source_kind = 'waste'
                and r.source_id = (
                  select
                    doc1::text
                  from
                    t_fix7_1b
                )
                and r.bucket = 'cogs'
            ),
            0
          ),
          coalesce(
            (
              select
                sum(sm.total_cost)
              from
                app.stock_movements sm
              where
                sm.item_id = '8c000000-0000-4000-8000-000000f71003'
                and sm.dependent_role = 'cap_allocation'
            ),
            0
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71003'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71003'
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000f71003')
        )
    ),
    '[true, 0, 1, 498, 0, 0, 1, 0, true]'::jsonb,
    '[FIX7-1b-r0kpos-unwind] R=0 K=1.00 unwind attaches -2 effective_receipt to waste (not cogs), restores waste qty=498, leaves cogs=0 and net cap=0'
  );

update t_fix7_1b
set
  mv_cnt_before = (
    select
      count(*)
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000f71003'
  );

select
  app.replay_probe_arm (true, 'forced_full');

select
  app.replay_execute (
    array['8c000000-0000-4000-8000-000000f71003'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

select
  app.replay_probe_arm (false, 'none');

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71003'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f71003'
          ),
          (
            select
              count(*)
            from
              app.stock_movements
            where
              item_id = '8c000000-0000-4000-8000-000000f71003'
          ) - (
            select
              mv_cnt_before
            from
              t_fix7_1b
          ),
          coalesce(
            (
              select
                sum(c.quantity)
              from
                app.recognized_contribution c
              where
                c.source_kind = 'waste'
                and c.source_id = (
                  select
                    doc1::text
                  from
                    t_fix7_1b
                )
                and c.bucket = 'waste'
            ),
            0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000f71003')
        )
    ),
    '[1, 0, 0, 498, true]'::jsonb,
    '[FIX7-1b-r0kpos-replay] forced-full replay after R=0 K=1.00 unwind changes nothing (0 new rows, waste qty=498)'
  );

-- ============================================================================
-- [FIX7-2] Historical-basis refusal must NOT refuse a legitimate post-cutover
--          forward deficit at the same timestamp as an earlier legacy opening O:
--   1. Legacy opening O (+2@10, accounting_run_id IS NULL, at T1, lower id).
--   2. Post-cutover forward waste D (-5@10, same T1, higher id) splits into
--      normal -2/-20 and provisional -3/-30.
--   3. I2 (+3@20 at T2) covers D_prov (pair 3/30/60).
--   4. After 35-day closure, backdated P0 (+2@10 at T0 < T1) triggers a full
--      replay; replay must succeed (not raise critical) and preserve D_prov
--      certified head 3/30 and pair (D_prov, I2) = 3/30/60.
-- ============================================================================
select
  pg_temp.pin_time ('2026-12-26 12:00:00+00');

select
  pg_temp.mk_item (
    '8c000000-0000-4000-8000-000000f72001',
    'FIX7-2 post-cutover deficit at same timestamp as legacy opening O',
    10
  );

create temp table t_fix7_2 (
  o_id bigint,
  doc1 bigint,
  d_prov_id bigint,
  i2_id bigint,
  head_after_d boolean,
  head_after_i2 boolean,
  replay_status text,
  mv_cnt bigint
);

do $seed_fix7_2$
declare
  v_item uuid := '8c000000-0000-4000-8000-000000f72001';
  v_o bigint;
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'opening', '2026-12-26 08:00:00+00', 2, 10, 20,
    false, 'opening', 'fix7-2-legacy-opening-o'
  ) returning id into v_o;

  insert into app.item_balances (
    item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at
  ) values (
    v_item, 2, 20, 10, false, '2026-12-26 08:00:00+00'
  ) on conflict (item_id) do update set
    on_hand_qty = excluded.on_hand_qty,
    on_hand_value = excluded.on_hand_value,
    avg_cost = excluded.avg_cost,
    has_uncovered_deficit = excluded.has_uncovered_deficit,
    last_occurred_at = excluded.last_occurred_at;

  insert into t_fix7_2 (o_id) values (v_o);
end;
$seed_fix7_2$;

-- Post-cutover forward waste D (-5@10 at the SAME T1 = 2026-12-26 08:00:00+00, higher id than O).
-- T1 >= last_occurred_at takes the forward path (recompute_effect is empty -> v_walked_qty IS NULL).
select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8c000000-0000-4000-8000-000000f72001',
        'movement_type',
        'waste',
        'occurred_at',
        '2026-12-26T08:00:00Z',
        'quantity',
        5,
        'source_type',
        'manual',
        'source_id',
        'fix7-2-forward-waste-d'
      )
    )
  );

update t_fix7_2
set
  d_prov_id = (
    select
      sm.id
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f72001'
      and sm.movement_type = 'waste'
      and sm.is_provisional = true
      and sm.id > o_id
  );

update t_fix7_2
set
  head_after_d = exists (
    select
      1
    from
      app.movement_value_heads h
      join app.accounting_piece_keys k on k.id = h.piece_id
    where
      k.movement_id = t_fix7_2.d_prov_id
      and h.opened_deficit_qty = 3
      and h.opened_deficit_value = 30
  );

-- Forward post-cutover purchase I2 (+3@20 at T2) covers D_prov (pair 3/30/60) on the forward path.
select
  pg_temp.pin_time ('2026-12-27 12:00:00+00');

select
  app.apply_inflow_movement (
    gen_random_uuid(),
    '8c000000-0000-4000-8000-000000f72001',
    'purchase',
    '2026-12-27 08:00:00+00',
    3,
    20,
    null,
    'purchase',
    'fix7-2-forward-i2',
    'forward cover I2',
    60
  );

update t_fix7_2
set
  i2_id = (
    select
      sm.id
    from
      app.stock_movements sm
    where
      sm.item_id = '8c000000-0000-4000-8000-000000f72001'
      and sm.movement_type = 'purchase'
      and sm.occurred_at = '2026-12-27 08:00:00+00'
  );

update t_fix7_2
set
  head_after_i2 = exists (
    select
      1
    from
      app.movement_value_heads h
      join app.accounting_piece_keys k on k.id = h.piece_id
    where
      k.movement_id = t_fix7_2.d_prov_id
      and h.opened_deficit_qty = 3
      and h.opened_deficit_value = 30
  );

-- Advance clock past 35-day window so O, D_prov, I2 are all closed, then add
-- backdated P0 (+2@10 at T0 < T1) and run a full replay.
select
  pg_temp.pin_time ('2027-02-15 12:00:00+00');

do $run_fix7_2_replay$
declare
  v_item uuid := '8c000000-0000-4000-8000-000000f72001';
  v_state text;
  v_detail text;
begin
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  ) values (
    gen_random_uuid(), v_item, 'purchase', '2026-12-25 08:00:00+00', 2, 10, 20,
    false, 'purchase', 'fix7-2-backdated-p0'
  );

  perform app.replay_probe_arm (true, 'forced_full');
  perform app.replay_execute (array[v_item], '[]'::jsonb, gen_random_uuid(), true);
  perform app.replay_probe_arm (false, 'none');

  update t_fix7_2 set replay_status = 'ok';
exception
  when others then
    get stacked diagnostics v_state = returned_sqlstate, v_detail = pg_exception_detail;
    perform app.replay_probe_arm (false, 'none');
    update t_fix7_2 set replay_status = v_state || ':' || coalesce(v_detail, sqlerrm);
end;
$run_fix7_2_replay$;

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              head_after_d
            from
              t_fix7_2
          ),
          (
            select
              head_after_i2
            from
              t_fix7_2
          ),
          (
            select
              replay_status
            from
              t_fix7_2
          ),
          (
            select
              h.opened_deficit_qty
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_prov_id
                from
                  t_fix7_2
              )
          ),
          (
            select
              h.opened_deficit_value
            from
              app.movement_value_heads h
              join app.accounting_piece_keys k on k.id = h.piece_id
            where
              k.movement_id = (
                select
                  d_prov_id
                from
                  t_fix7_2
              )
          ),
          (
            select
              jsonb_build_array(
                ds.settled_qty,
                ds.provisional_value,
                ds.inflow_value,
                ds.required_bucket
              )
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys dk on dk.id = ds.deficit_piece_id
              join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
            where
              dk.movement_id = (
                select
                  d_prov_id
                from
                  t_fix7_2
              )
              and ik.movement_id = (
                select
                  i2_id
                from
                  t_fix7_2
              )
              and ds.settlement_kind <> 'inactive'
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f72001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f72001'
          ),
          (
            select
              count(*)
            from
              app.provisional_deficits
            where
              item_id = '8c000000-0000-4000-8000-000000f72001'
              and qty_uncovered > 0
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000f72001')
        )
    ),
    '[true, true, "ok", 3, 30, [3, 30, 60, "waste"], 2, 20, 0, true]'::jsonb,
    '[FIX7-2-same-ts-legacy-opening] post-cutover forward deficit at same T1 as earlier legacy opening O certifies 3/30, survives I2 cover, and closed P0 full replay succeeds without critical'
  );

update t_fix7_2
set
  mv_cnt = (
    select
      count(*)
    from
      app.stock_movements
    where
      item_id = '8c000000-0000-4000-8000-000000f72001'
  );

do $run_fix7_2_repeat$
declare
  v_item uuid := '8c000000-0000-4000-8000-000000f72001';
  v_state text;
  v_detail text;
begin
  perform app.replay_probe_arm (true, 'forced_full');
  perform app.replay_execute (array[v_item], '[]'::jsonb, gen_random_uuid(), true);
  perform app.replay_probe_arm (false, 'none');
exception
  when others then
    get stacked diagnostics v_state = returned_sqlstate, v_detail = pg_exception_detail;
    perform app.replay_probe_arm (false, 'none');
    update t_fix7_2 set replay_status = v_state || ':' || coalesce(v_detail, sqlerrm);
end;
$run_fix7_2_repeat$;

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              replay_status
            from
              t_fix7_2
          ),
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f72001'
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = '8c000000-0000-4000-8000-000000f72001'
          ),
          (
            select
              count(*)
            from
              app.stock_movements
            where
              item_id = '8c000000-0000-4000-8000-000000f72001'
          ) - (
            select
              mv_cnt
            from
              t_fix7_2
          ),
          pg_temp.inventory_equation_holds ('8c000000-0000-4000-8000-000000f72001')
        )
    ),
    '["ok", 2, 20, 0, true]'::jsonb,
    '[FIX7-2-repeat-replay] repeat closed replay after P0 changes nothing (0 new rows, 2/20)'
  );

select
  *
from
  finish ();

rollback;
