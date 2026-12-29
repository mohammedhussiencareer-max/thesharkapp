-- PR 63 round 8m, finding 4, invariant E0: orders of one configuration span post in
-- one call, and each keeps only its own effect and its own receipt.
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
    'f4000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-f4@theshark.test',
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
  ('f4000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"f4000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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
    'f4000000-0000-4000-8000-000000000001',
    'f4-fish',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

-- Costing config: 1 kg per unit effective 2026-01-01
do $$
declare
  v_cid bigint;
  v_tok text;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb)
  returning id into v_cid;

  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  values ('2000-01-01 00:00:00+00', v_cid, 'f4000000-0000-4000-8000-000000000001', 0);

  v_tok := app.pos_base_schedule ('pos-f4', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid (), 'pos-f4', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, 'f4');
  v_tok := app.packaging_base_schedule ('pos-f4', '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), 'pos-f4', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'f4');
  v_tok := app.pos_base_schedule ('pos-f4', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-f4', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'f4000000-0000-4000-8000-000000000001', 'quantity_per_basis', '1', 'unit', 'kg'),
    v_tok, 'f4'
  );
  v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
  perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'f4');
end;
$$;

-- Day 1: opening 10/100 + activate
select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f4000000-0000-4000-8000-000000000001',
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

-- Day 2: two canceled orders A and B with nonempty preparation lines
select
  set_config('app.test_clock', '2026-10-02 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

do $$
declare
  v_run bigint;
begin
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (
    v_run,
    jsonb_build_array(jsonb_build_object(
      'id', 'shift-f4-1',
      'opened_at', '2026-10-02T08:00:00Z',
      'closed_at', '2026-10-02T11:00:00Z',
      'is_active', false,
      'pos_update_time', '2026-10-02T11:00:00Z',
      'transactions', '[]'::jsonb
    )),
    jsonb_build_array(
      jsonb_build_object(
        'id', 'ord-f4-a', 'shift_id', 'shift-f4-1', 'status', 'canceled', 'order_type', 'hall',
        'ordered_at', '2026-10-02T10:00:00Z', 'subtotal', '0', 'discount', '0', 'tax', '0',
        'service_tax', '0', 'delivery_fee', '0', 'total', '0', 'pos_update_time', '2026-10-02T10:01:00Z',
        'content_hash', repeat('a', 64),
        'lines', jsonb_build_array(jsonb_build_object(
          'line_id', 'l1', 'item_id', 'pos-f4', 'item_name', 'fish', 'quantity', '1',
          'unit_price', '0', 'options', '[]'::jsonb, 'line_total', '0'
        ))
      ),
      jsonb_build_object(
        'id', 'ord-f4-b', 'shift_id', 'shift-f4-1', 'status', 'canceled', 'order_type', 'hall',
        'ordered_at', '2026-10-02T10:05:00Z', 'subtotal', '0', 'discount', '0', 'tax', '0',
        'service_tax', '0', 'delivery_fee', '0', 'total', '0', 'pos_update_time', '2026-10-02T10:06:00Z',
        'content_hash', repeat('b', 64),
        'lines', jsonb_build_array(jsonb_build_object(
          'line_id', 'l1', 'item_id', 'pos-f4', 'item_name', 'fish', 'quantity', '2',
          'unit_price', '0', 'options', '[]'::jsonb, 'line_total', '0'
        ))
      )
    ),
    null
  );
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
end;
$$;

-- Drain worker for A and B
do $$
declare
  v_head jsonb;
  v_res jsonb;
  v_i integer := 0;
begin
  loop
    v_i := v_i + 1;
    exit when v_i > 20;
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    v_res := app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
    exit when v_res ->> 'status' <> 'processed';
  end loop;
end;
$$;

-- Day 40 (2026-11-09): change mapping from 1 kg to 2 kg effective before both orders
select
  set_config('app.test_clock', '2026-11-09 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

-- The shift that is open on the day of the change carries the closed difference.
do $$
declare
  v_run bigint;
begin
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (
    v_run,
    jsonb_build_array(jsonb_build_object(
      'id', 'shift-f4-2', 'opened_at', '2026-11-09T08:00:00Z', 'closed_at', null, 'is_active', true,
      'pos_update_time', '2026-11-09T08:00:00Z', 'transactions', '[]'::jsonb
    )),
    '[]'::jsonb,
    null
  );
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
end;
$$;

do $$
declare
  v_tok text;
  v_res jsonb;
  v_i integer := 0;
begin
  v_tok := app.pos_base_schedule ('pos-f4', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-f4', '["none"]'::jsonb, '2026-10-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'f4000000-0000-4000-8000-000000000001', 'quantity_per_basis', '2', 'unit', 'kg'),
    v_tok, 'f4-change-to-2kg'
  );

  -- Let worker process the span slice
  loop
    v_i := v_i + 1;
    exit when v_i > 20;
    exit when not exists (select 1 from app.accounting_rederive_spans where completed_at is null)
          and (app.accounting_next_work () -> 'head') is null;
    v_res := app.run_accounting_work (gen_random_uuid (), 10, null, null);
    exit when v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated');
  end loop;
end;
$$;

select
  is (
    (
      select
        concat(on_hand_qty, '/', on_hand_value)
      from
        app.item_balances
      where
        item_id = 'f4000000-0000-4000-8000-000000000001'
    ),
    '4.000000/40.00',
    '[E0] the span consumes 1 kg more for A and 2 kg more for B'
  );

select
  is (
    (
      select
        count(*)
      from
        app.audit_accounting_state ()
    ),
    0::bigint,
    '[E0] the audit is clean'
  );

select
  is (
    (
      select
        count(distinct posting_batch)
      from
        app.order_cost_applications
      where
        order_id in ('ord-f4-a', 'ord-f4-b')
        and occurred_at is not null
        and id > (
          select
            min(id) + 1
          from
            app.order_cost_applications
        )
    ),
    2::bigint,
    '[E0] each order of the span has its own cause batch'
  );

select
  results_eq (
    $q$
    select order_id, stock_qty_delta, stock_value_delta, cogs_cost_delta, waste_cost_delta, profit_delta
    from app.order_disposition_applications
    order by order_id, application_id
  $q$,
    $q$values
    ('ord-f4-a', -1.000000, -10.00, 0.00, 10.00, -10.00),
    ('ord-f4-a', -1.000000, -10.00, 0.00, 10.00, -10.00),
    ('ord-f4-b', -2.000000, -20.00, 0.00, 20.00, -20.00),
    ('ord-f4-b', -2.000000, -20.00, 0.00, 20.00, -20.00)$q$,
    '[E0] every application holds its own effect'
  );

select
  results_eq (
    $q$select sum(stock_qty_delta), sum(stock_value_delta) from app.order_disposition_applications$q$,
    $q$select sum(quantity), sum(total_cost) from app.stock_movements where movement_type <> 'opening'$q$,
    '[E0] the effects of all orders add up to the ledger'
  );

select
  results_eq (
    $q$select order_id, (differences ->> 'stock_quantity')::numeric, (differences ->> 'waste')::numeric from app.order_decision_queue order by order_id$q$,
    $q$values ('ord-f4-a', -2::numeric, 20.00::numeric), ('ord-f4-b', -4::numeric, 40.00::numeric)$q$,
    '[E0] the owner sees 2 kg for A and 4 kg for B'
  );

select
  is (
    (
      select
        count(*)
      from
        app.period_revisions
      where
        shift_id = 'shift-f4-2'
    ),
    2::bigint,
    '[E0] both closed differences belong to the shift of the change'
  );

-- The receipt of a revision names the order that caused it.
select
  results_eq (
    $q$
    select difference.shift_id, application.order_id, difference.waste_difference::numeric
    from app.accounting_revision_differences difference
    join app.order_cost_applications application on difference.cause_kind = 'application' and application.id::text = difference.cause_id
    order by difference.shift_id, application.order_id
  $q$,
    $q$values
    ('shift-f4-1', 'ord-f4-a', 10.00::numeric), ('shift-f4-1', 'ord-f4-b', 20.00::numeric),
    ('shift-f4-2', 'ord-f4-a', 10.00::numeric), ('shift-f4-2', 'ord-f4-b', 20.00::numeric)$q$,
    '[E0] the revision list names the right order'
  );

-- The paged list of the owner says the same as the view.
select
  results_eq (
    $q$
    select shift ->> 'shift_id', application.order_id, (revision ->> 'waste_difference')::numeric
    from app.list_shift_accounting_status (null, null, 50) as listed (shift)
    cross join lateral jsonb_array_elements(shift -> 'revisions') revision
    join app.order_cost_applications application on application.id::text = revision ->> 'cause_id'
    order by 1, 2
  $q$,
    $q$values
    ('shift-f4-1', 'ord-f4-a', 10.00::numeric), ('shift-f4-1', 'ord-f4-b', 20.00::numeric),
    ('shift-f4-2', 'ord-f4-a', 10.00::numeric), ('shift-f4-2', 'ord-f4-b', 20.00::numeric)$q$,
    '[E0] the shift list names the right order'
  );

select
  *
from
  finish ();

rollback;
