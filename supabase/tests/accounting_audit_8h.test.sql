-- PR 63 round 8h: audit corrections after the review of round 8f.
-- Synthetic ids and values only. Every state below is made by the real writers.
--   [8h-1]  a replayed closed-period return that a sort consumed audits clean
--   [8h-3]  recognized_contribution.quantity is audited
begin;

select
  no_plan ();

select
  set_config('app.test_clock', '2026-10-01 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

insert into
  auth.users (id, aud, role, email)
values
  (
    '8b000000-0000-4000-8000-000000000001',
    'authenticated',
    'authenticated',
    'audit-8h@theshark.test'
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
    '8b000000-0000-4000-8000-0000000000ff',
    '8h activation anchor',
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
        '8b000000-0000-4000-8000-0000000000ff',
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
    '8b000000-0000-4000-8000-00000000f001'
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
    'initial 8h hall packaging'
  );

create function pg_temp.pin_time (p_at timestamptz) returns void language plpgsql as $$
begin
  perform set_config('app.test_clock', p_at::text, true);
  perform set_config('app.t_change_chosen', '', true);
  delete from app.accounting_window_watermark
  where window_start > app.restatement_window_start (p_at);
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

create function pg_temp.audit_checks () returns jsonb language sql as $$
  select coalesce(
    jsonb_agg(distinct check_name order by check_name),
    '[]'::jsonb
  )
  from app.audit_accounting_state ();
$$;

create function pg_temp.corrupt_and_audit (p_sql text) returns jsonb language plpgsql as $$
declare
  v_res jsonb;
begin
  begin
    execute p_sql;
    v_res := pg_temp.audit_checks ();
    raise exception using errcode = 'P9999', message = v_res::text;
  exception
    when sqlstate 'P9999' then
      return sqlerrm::jsonb;
  end;
end;
$$;

create function pg_temp.map_pos_item (p_pos text, p_item uuid) returns void language plpgsql as $$
begin
  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  select '2000-01-01 00:00:00+00', c.id, p_item, 0
  from app.costing_changes c
  where c.request_id = '8b000000-0000-4000-8000-0000000000c0';

  perform app.set_pos_option_policy (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-09-01T00:00:00Z', null,
    'none_expected',
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8h mapping'
  );

  perform app.set_base_packaging (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-09-01T00:00:00Z', null,
    '{"none": true}'::jsonb,
    (select app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8h mapping'
  );

  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-09-01T00:00:00Z', null,
    jsonb_build_object('stock_item_id', p_item, 'quantity_per_basis', '1', 'unit', 'kg'),
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8h mapping'
  );
end;
$$;

-- One parked order before the activation keeps the activation history unsealed,
-- the same way the round 8c fixture does, so that the backdated waste below is
-- still accepted after the return and the sort are frozen.
select
  pg_temp.map_pos_item (
    'pos-8h-seal',
    '8b000000-0000-4000-8000-0000000000ff'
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
    'shift-8h-seal',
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
    'ord-8h-seal',
    'shift-8h-seal',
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
    rpad(md5('ord-8h-seal'), 64, 'a'),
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
    'ord-8h-seal',
    'l1-ord-8h-seal',
    'pos-8h-seal',
    'pos-8h-seal',
    5,
    null,
    null,
    '[]'::jsonb,
    0
  );

select
  app.capture_pos_order_snapshot ('ord-8h-seal', null, 'sync');

select
  app.append_pos_cost_input ('ord-8h-seal', null, 'sync');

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
    '8b000000-0000-4000-8000-000000000001',
    gen_random_uuid(),
    repeat('c', 32)
  );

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
      ci.order_id = 'ord-8h-seal'
    order by
      ci.order_id,
      ci.input_revision desc
  ) latest
on conflict (order_id) do nothing;

-- ============================================================================
-- [8h-1] A closed-period return, then a replay that changes the source cost of
-- the return while 100 percent of it was sorted onward.
-- Day 1: open 10@10; day 2: buy 5@34 (avg 18); day 3: waste 5 twice (-90 each).
-- Day 40: void the first document (closed-period return). Day 41: sort 5 into
-- the output. Day 85: a backdated waste on the mixed item reprices the return,
-- and the whole difference is a sort share.
-- ============================================================================
select
  -- 8u rule T1: the documents below are dated up to 3 October 10:00.
  pg_temp.pin_time ('2026-10-03 12:00:00+00');

select
  pg_temp.mk_item (
    '8b000000-0000-4000-8000-000000014000',
    '8h mixed',
    10,
    'fish_mixed',
    null
  );

select
  pg_temp.mk_item (
    '8b000000-0000-4000-8000-000000014001',
    '8h output',
    null,
    'fish_size',
    '8b000000-0000-4000-8000-000000014000'
  );

select
  pg_temp.open_item (
    '8b000000-0000-4000-8000-000000014000',
    '2026-10-01 08:00:00+00',
    10,
    10
  );

select
  pg_temp.buy (
    '8b000000-0000-4000-8000-000000014000',
    '2026-10-02 08:00:00+00',
    5,
    170
  );

create temp table t_8h1 as
select
  pg_temp.waste_doc (
    '8b000000-0000-4000-8000-000000014000',
    '2026-10-03T08:00:00Z',
    5
  ) as doc1;

select
  pg_temp.waste_doc (
    '8b000000-0000-4000-8000-000000014000',
    '2026-10-03T10:00:00Z',
    5
  );

select
  pg_temp.pin_time ('2026-11-10 12:00:00+00');

select
  pg_temp.waste_doc (
    '8b000000-0000-4000-8000-000000014000',
    null,
    null,
    null,
    (
      select
        doc1
      from
        t_8h1
    )
  );

select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'mixed_item_id',
      '8b000000-0000-4000-8000-000000014000',
      'occurred_at',
      '2026-11-11T10:00:00Z',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-000000014001',
          'quantity',
          '5'
        )
      )
    )
  );

select
  is (
    pg_temp.audit_checks (),
    '[]'::jsonb,
    '[8h-1] before the replay: the ledger with a closed-period return and a sort audits clean'
  );

select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000014000',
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
          count(*) filter (
            where
              sm.closed_bucket = 'sort_transfer'
              and sm.quantity = 0
          ),
          count(*) filter (
            where
              sm.dependent_operation_id is null
              and sm.settlement_event_id is null
              and sm.quantity = 0
              and cps.source_kind in ('order', 'waste')
          )
        )
      from
        app.stock_movements sm
        join app.closed_period_sources cps on cps.movement_id = sm.id
      where
        sm.movement_type = 'closed_period'
    ),
    '[0,0]'::jsonb,
    '[8h-1] the replay passed nothing on to the outputs of the sort'
  );

select
  is (
    (
      select
        coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb)
      from
        app.audit_accounting_state () r
    ),
    '[]'::jsonb,
    '[8h-1] after the replay: no row for a replayed return that a sort consumed'
  );

-- LATER 1: a manual waste older than the window (no waste document) is posted
-- as closed-period work. Its source kind is manual_waste: the kind 'waste' is the
-- waste document, and a row of the same kind with another id would read as one.
select
  pg_temp.pin_time ('2026-12-25 13:00:00+00');

create temp table t_8h_later1 as
select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000014000',
        'movement_type',
        'waste',
        'occurred_at',
        '2026-10-02T16:00:00Z',
        'quantity',
        1
      )
    )
  ) as batch_id;

select
  is (
    (
      select
        jsonb_agg(
          cps.source_kind
          order by
            cps.source_kind
        )
      from
        app.closed_period_sources cps
        join t_8h_later1 t on t.batch_id = cps.closed_cause_id
    ),
    '["manual_waste"]'::jsonb,
    '[8h-later1] the closed-period manual waste is a manual_waste source, not a waste document source'
  );

select
  is (
    (
      select
        coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb)
      from
        app.audit_accounting_state () r
    ),
    '[]'::jsonb,
    '[8h-later1] the ledger with the closed-period manual waste audits clean'
  );

select
  *
from
  finish ();

rollback;
