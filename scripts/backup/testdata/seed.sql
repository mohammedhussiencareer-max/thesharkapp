-- Synthetic data for the backup round trip. Run once on a fresh local stack as
-- the postgres role in a single transaction (psql -1) with -v owner=<uuid>.
-- The owner auth user must exist (create-user.sql). Items are inserted with the
-- default loss_pct 0 so their ids stay fixed; every other write goes through
-- the real writers, as in supabase/tests. No customer data, no real POS
-- documents.
--
-- The ledger is populated the way a real week looks: an opening stock and its
-- activation, forward and backdated purchases, sorts and waste, POS orders
-- (one canceled and flipped, one refunded and returned), a count, a deficit
-- with its cover in one batch, and a movement posted after its period closed.
-- Every writer ends with the replay, so the settlement pairs, the dependent
-- cap totals, the checkpoints and the window watermark are written by the real
-- code, and app.audit_accounting_state() must return no row at the end.
-- The session clock is pinned (app.test_clock works for the database owner
-- only), so the script gives the same rows on any day.
insert into
  app.owner (user_id)
values
  (:'owner');

select
  set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', :'owner', 'role', 'authenticated')::text,
    false
  );

select
  set_config('app.test_clock', '2026-11-15 12:00:00+00', false);

create function pg_temp.pin_time (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, false);
$$;

-- One POS sync run through the real RPCs. A scope makes it a window run.
create function pg_temp.sync_pos (
  p_shifts jsonb,
  p_orders jsonb,
  p_scope jsonb default null
) returns bigint language plpgsql as $$
declare
  v_run_id bigint;
begin
  v_run_id := app.start_pos_sync_run (case when p_scope is not null then 'window35' else 'recent' end);
  perform app.ingest_pos_batch (v_run_id, p_shifts, p_orders, p_scope);
  perform app.finish_pos_sync_run (v_run_id, 'ok', '{}'::jsonb, '');
  -- The run is stamped with the transaction clock; a count or a closed shift
  -- written later in this same transaction is newer than it. Move the run past
  -- them, as the tests do.
  update app.pos_sync_runs r
  set
    started_at = greatest(
      r.started_at,
      clock_timestamp(),
      coalesce((select max(cr.prepared_at) from app.stock_count_requests cr), r.started_at) + interval '1 second',
      coalesce((select max(s.close_recorded_at) from app.pos_shifts s), r.started_at) + interval '1 second'
    ),
    finished_at = greatest(
      r.finished_at,
      clock_timestamp(),
      coalesce((select max(cr.prepared_at) from app.stock_count_requests cr), r.finished_at) + interval '1 second',
      coalesce((select max(s.close_recorded_at) from app.pos_shifts s), r.finished_at) + interval '1 second'
    )
  where r.id = v_run_id;
  return v_run_id;
end;
$$;

-- Runs the worker until nothing is pending. A call that names no order only
-- expands the rederive spans and returns the head, so each order is processed
-- by a call bound to the head just named.
create function pg_temp.drain_accounting () returns void language plpgsql as $$
declare
  v_res jsonb;
  v_head jsonb;
  v_i integer := 0;
begin
  loop
    v_i := v_i + 1;
    exit when v_i > 60;
    if exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
      v_res := app.run_accounting_work (gen_random_uuid (), 1, null, null);
      continue;
    end if;
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    v_res := app.run_accounting_work (
      gen_random_uuid (),
      1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    if v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated') then
      exit;
    end if;
  end loop;
end;
$$;

-- Maps one POS item to a stock item: 2 kg per sold unit, no packaging, no
-- option expected.
create function pg_temp.map_item (p_pos_item_id text, p_stock_item_id uuid) returns void language plpgsql as $$
declare
  v_tok text;
  v_change_id bigint;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb)
  returning id into v_change_id;

  if not exists (
    select 1 from app.item_loss_versions where item_id = p_stock_item_id and superseded_change_id is null
  ) then
    insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
    values ('2000-01-01 00:00:00+00', v_change_id, p_stock_item_id, 0);
  end if;

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    'none_expected', v_tok, 'seed mapping'
  );

  v_tok := app.packaging_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    '{"none": true}'::jsonb, v_tok, 'seed mapping'
  );

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_stock_item_id::text, 'quantity_per_basis', '2', 'unit', 'kg'),
    v_tok, 'seed mapping'
  );

  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (
      gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'seed mapping'
    );
  end if;
end;
$$;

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
  ('b4c00000-0000-4000-8000-000000000001', 'seed-shrimp', 'seafood', 'kg', 'daily', 0, null),
  ('b4c00000-0000-4000-8000-000000000002', 'seed-mixed-fish', 'fish_mixed', 'kg', 'daily', 0, null),
  ('b4c00000-0000-4000-8000-000000000003', 'seed-fish-size', 'fish_size', 'kg', 'daily', 0, 'b4c00000-0000-4000-8000-000000000002'),
  ('b4c00000-0000-4000-8000-000000000004', 'seed-lossy', 'seafood', 'kg', 'daily', 0, null),
  ('b4c00000-0000-4000-8000-000000000005', 'seed-priced', 'seafood', 'kg', 'daily', 0, null),
  ('b4c00000-0000-4000-8000-000000000006', 'seed-fish-size-b', 'fish_size', 'kg', 'daily', 0, 'b4c00000-0000-4000-8000-000000000002'),
  ('b4c00000-0000-4000-8000-000000000007', 'seed-salmon', 'seafood', 'kg', 'daily', 0, null);

-- Costing configuration first, on items that have no movements yet. Loss and
-- conversions are dated versions guarded by a schedule token, and a custom
-- unit must exist before a conversion can name it.
select
  app.add_custom_unit ('b4c00000-0000-4000-8000-000000000103', 'box', 'seed box');

select
  app.set_item_conversion (
    'b4c00000-0000-4000-8000-000000000104',
    'b4c00000-0000-4000-8000-000000000001',
    'box',
    10,
    '2026-01-01 00:00:00+00',
    null,
    app.schedule_token ('conversion', 'b4c00000-0000-4000-8000-000000000001', 'box'),
    'seed conversion'
  );

select
  app.set_item_loss (
    'b4c00000-0000-4000-8000-000000000101',
    'b4c00000-0000-4000-8000-000000000004',
    0.10,
    '2026-01-01 00:00:00+00',
    null,
    app.schedule_token ('loss', 'b4c00000-0000-4000-8000-000000000004', null),
    'seed loss'
  );

select
  app.set_item_opening_price (
    'b4c00000-0000-4000-8000-000000000102',
    'b4c00000-0000-4000-8000-000000000005',
    55.5,
    null,
    null,
    'kg|seafood||'
  );

select pg_temp.map_item ('pos-seed-1', 'b4c00000-0000-4000-8000-000000000001');

-- Opening stock, then the activation of the ledger.
select
  app.record_opening_stock (
    '2026-11-10T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'unit_cost', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000002', 'quantity', '40', 'unit', 'kg', 'unit_cost', '60', 'expected_base_unit', 'kg', 'expected_factor', '1'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000003', 'quantity', '5', 'unit', 'kg', 'unit_cost', '60', 'expected_base_unit', 'kg', 'expected_factor', '1'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000006', 'quantity', '5', 'unit', 'kg', 'unit_cost', '60', 'expected_base_unit', 'kg', 'expected_factor', '1'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'quantity', '2', 'unit', 'kg', 'unit_cost', '10', 'expected_base_unit', 'kg', 'expected_factor', '1')
    ),
    'b4c00000-0000-4000-8000-000000000201'
  );

select
  app.activate_inventory (
    'b4c00000-0000-4000-8000-000000000401',
    app.opening_manifest_token (),
    array['b4c00000-0000-4000-8000-000000000004', 'b4c00000-0000-4000-8000-000000000005']::uuid[]
  );

-- A forward purchase in a custom unit, and a backdated one.
select
  app.record_purchase (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000202',
      'purchased_at', '2026-11-11T09:00:00Z',
      'supplier', 'seed supplier',
      'invoice_no', 'SEED-1',
      'note', 'seed purchase',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '1', 'unit', 'box', 'amount_paid', '1200.00', 'expected_base_unit', 'kg', 'expected_factor', '10'),
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000002', 'quantity', '10', 'unit', 'kg', 'amount_paid', '650.00', 'expected_base_unit', 'kg', 'expected_factor', '1')
      )
    )
  );

select
  app.record_purchase (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000203',
      'purchased_at', '2026-11-10T12:00:00Z',
      'supplier', 'seed supplier',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '5', 'unit', 'kg', 'amount_paid', '450.00', 'expected_base_unit', 'kg', 'expected_factor', '1')
      )
    )
  );

-- A forward sort and a backdated one.
select
  app.record_sort (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000204',
      'mixed_item_id', 'b4c00000-0000-4000-8000-000000000002',
      'occurred_at', '2026-11-12T09:00:00Z',
      'qty_taken', '10',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000003', 'quantity', '5'),
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000006', 'quantity', '4')
      )
    )
  );

select
  app.record_sort (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000205',
      'mixed_item_id', 'b4c00000-0000-4000-8000-000000000002',
      'occurred_at', '2026-11-11T10:00:00Z',
      'qty_taken', '8',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000003', 'quantity', '4'),
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000006', 'quantity', '4')
      )
    )
  );

-- Reasoned waste: a record in a custom unit, its correction, and a backdated
-- one. The documents carry an owner foreign key (actor), a saved conversion
-- version and a chain.
select
  app.record_waste (
    'b4c00000-0000-4000-8000-000000000411',
    jsonb_build_object(
      'occurred_at', '2026-11-12T10:00:00Z',
      'reason_code', 'spoilage',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '0.2', 'unit', 'box')
      )
    )
  );

select
  app.record_waste (
    'b4c00000-0000-4000-8000-000000000412',
    jsonb_build_object(
      'predecessor_id', (select id::text from app.waste_documents where request_id = 'b4c00000-0000-4000-8000-000000000411'),
      'occurred_at', '2026-11-12T10:00:00Z',
      'reason_code', 'other',
      'explanation', 'seed correction',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '0.3', 'unit', 'box')
      )
    )
  );

select
  app.record_waste (
    'b4c00000-0000-4000-8000-000000000413',
    jsonb_build_object(
      'occurred_at', '2026-11-11T11:00:00Z',
      'reason_code', 'spoilage',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '1', 'unit', 'kg')
      )
    )
  );

-- Two sales posted straight on the ledger (the public post_movements refuses a
-- sale; the order engine uses this internal writer).
select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id', 'b4c00000-0000-4000-8000-000000000003',
        'movement_type', 'sale',
        'occurred_at', '2026-11-12T11:00:00Z',
        'quantity', 1,
        'shift_id', 'shift-seed-1'
      ),
      jsonb_build_object(
        'item_id', 'b4c00000-0000-4000-8000-000000000001',
        'movement_type', 'sale',
        'occurred_at', '2026-11-12T11:05:00Z',
        'quantity', 1,
        'shift_id', 'shift-seed-1'
      )
    )
  );

-- Expenses: two entries, one voided, then the month marked complete.
select
  app.add_expense_entry (
    p_category_id => (
      select id from app.expense_categories where kind = 'fixed_monthly' order by name limit 1
    ),
    p_amount => 1000.00,
    p_period_month => date '2026-09-01',
    p_is_estimate => false,
    p_note => 'seed-rent',
    p_request_id => 'b4c00000-0000-4000-8000-000000000301'
  );

select
  app.add_expense_entry (
    p_category_id => (
      select id from app.expense_categories where kind = 'fixed_monthly' order by name limit 1
    ),
    p_amount => 250.00,
    p_period_month => date '2026-09-01',
    p_is_estimate => false,
    p_note => 'seed-extra',
    p_request_id => 'b4c00000-0000-4000-8000-000000000302'
  );

select
  app.void_expense_entry (
    (select id from app.expense_entries where note = 'seed-extra'),
    'seed void',
    'b4c00000-0000-4000-8000-000000000303'
  );

select app.set_month_expense_complete (date '2026-09-01', true);

-- POS ingest: two closed shifts, and orders with accounting fields only: a
-- forward order, a backdated one, a canceled one, and one that is refunded.
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object('id', 'shift-seed-1', 'opened_at', '2026-11-10T09:00:00Z', 'closed_at', '2026-11-10T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-11-10T22:00:00Z', 'transactions', '[]'::jsonb),
      jsonb_build_object(
        'id', 'shift-seed-2', 'opened_at', '2026-11-12T08:00:00Z', 'closed_at', '2026-11-12T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-11-12T22:00:00Z',
        'transactions', jsonb_build_array(
          jsonb_build_object('tx_id', 'tx-seed-refund', 'order_id', 'order-seed-4', 'tx_type', 3, 'amount', 30, 'occurred_at', '2026-11-12T17:00:00Z')
        )
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id', 'order-seed-1', 'order_number', 1001, 'shift_id', 'shift-seed-2', 'status', 'complete',
        'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-11-12T14:00:00Z',
        'subtotal', 200, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 200,
        'financial_revision', 1, 'last_financial_operation_key', 'op-seed-1',
        'pos_update_time', '2026-11-12T14:00:00Z', 'content_hash', repeat('ab', 32),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'line-seed-1', 'item_id', 'pos-seed-1', 'item_name', 'Seed item', 'size_name', null, 'quantity', 2, 'unit_price', 100, 'line_total', 200, 'options', '[]'::jsonb))
      ),
      jsonb_build_object(
        'id', 'order-seed-2', 'order_number', 1002, 'shift_id', 'shift-seed-1', 'status', 'complete',
        'order_type', 'takeaway', 'payment_type', 'cash', 'ordered_at', '2026-11-10T15:00:00Z',
        'subtotal', 90, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 90,
        'financial_revision', 1, 'last_financial_operation_key', 'op-seed-2',
        'pos_update_time', '2026-11-10T15:00:00Z', 'content_hash', repeat('cd', 32),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'line-seed-2', 'item_id', 'pos-seed-1', 'item_name', 'Seed item', 'size_name', 'Large', 'quantity', 1, 'weighted_qty', 1.5, 'weighted_unit', 'kg', 'unit_price', 90, 'price_per_kg', 60, 'line_total', 90, 'options', '[]'::jsonb))
      ),
      jsonb_build_object(
        'id', 'order-seed-3', 'order_number', 1003, 'shift_id', 'shift-seed-2', 'status', 'canceled',
        'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-11-12T15:00:00Z',
        'subtotal', 60, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 60,
        'financial_revision', 1, 'last_financial_operation_key', 'op-seed-3',
        'pos_update_time', '2026-11-12T15:00:00Z', 'content_hash', repeat('ef', 32),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'line-seed-3', 'item_id', 'pos-seed-1', 'item_name', 'Seed item', 'size_name', null, 'quantity', 1, 'unit_price', 60, 'line_total', 60, 'options', '[]'::jsonb))
      ),
      jsonb_build_object(
        'id', 'order-seed-4', 'order_number', 1004, 'shift_id', 'shift-seed-2', 'status', 'complete',
        'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-11-12T16:00:00Z',
        'subtotal', 90, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 90,
        'financial_revision', 1, 'last_financial_operation_key', 'op-seed-4',
        'pos_update_time', '2026-11-12T16:00:00Z', 'content_hash', repeat('12', 32),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'line-seed-4', 'item_id', 'pos-seed-1', 'item_name', 'Seed item', 'size_name', null, 'quantity', 1, 'unit_price', 90, 'line_total', 90, 'options', '[]'::jsonb))
      )
    ),
    jsonb_build_object('from', '2026-11-01T00:00:00Z')
  );

select pg_temp.drain_accounting ();

-- Order dispositions: the canceled order has a system default; the owner flips
-- it, which writes an owner event (actor is an owner foreign key), a stored
-- request and an application effect. The refunded order is a return: the
-- owner says it was not made and names what came back.
select
  app.set_order_disposition (
    'b4c00000-0000-4000-8000-000000000406',
    'order-seed-3',
    'not_made',
    (select token from app.order_decision_queue where order_id = 'order-seed-3'),
    'seed flip',
    null
  );

select
  app.set_order_disposition (
    'b4c00000-0000-4000-8000-000000000407',
    'order-seed-4',
    'not_made',
    (select token from app.order_decision_queue where order_id = 'order-seed-4'),
    'seed return',
    jsonb_build_array(jsonb_build_object('stock_item_id', 'b4c00000-0000-4000-8000-000000000001', 'returned', '1'))
  );

select pg_temp.drain_accounting ();

-- A count of three items. The count waits until a sync covers its shifts.
select pg_temp.pin_time ('2026-11-15 13:00:00+00');

create function pg_temp.seed_count () returns jsonb language plpgsql as $$
declare
  v_shrimp_qty numeric;
  v_doc jsonb;
begin
  select on_hand_qty into v_shrimp_qty from app.item_balances where item_id = 'b4c00000-0000-4000-8000-000000000001';
  v_doc := jsonb_build_object(
    'request_id', 'b4c00000-0000-4000-8000-000000000208',
    'counted_at', '2026-11-15T13:00:00Z',
    'frequency', 'daily',
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'counted_qty', (v_shrimp_qty - 1)::text, 'expected_base_unit', 'kg'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000003', 'counted_qty', '15', 'expected_base_unit', 'kg'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000006', 'counted_qty', (select on_hand_qty::text from app.item_balances where item_id = 'b4c00000-0000-4000-8000-000000000006'), 'expected_base_unit', 'kg')
    )
  );
  return app.record_count (v_doc);
end;
$$;

do $$
declare
  v_res jsonb := pg_temp.seed_count ();
begin
  if v_res ->> 'status' = 'waiting_for_sync' then
    perform pg_temp.sync_pos (
      (select jsonb_agg(jsonb_build_object('id', s.id, 'opened_at', s.opened_at, 'closed_at', s.closed_at, 'is_active', false, 'pos_update_time', s.pos_update_time, 'transactions', '[]'::jsonb)) from app.pos_shifts s),
      '[]'::jsonb,
      jsonb_build_object('from', '2026-11-01T00:00:00Z')
    );
    v_res := pg_temp.seed_count ();
  end if;
  if v_res ->> 'status' <> 'posted' then
    raise exception 'seed count expected posted, got %', v_res;
  end if;
end;
$$;

-- A backdated purchase before the count: the count anchor is derived again.
select
  app.record_purchase (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000209',
      'purchased_at', '2026-11-14T08:00:00Z',
      'supplier', 'seed supplier',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '3', 'unit', 'kg', 'amount_paid', '330.00', 'expected_base_unit', 'kg', 'expected_factor', '1')
      )
    )
  );

-- A deficit and its cover in ONE forward batch: salmon holds 2 kg, a sale of
-- 7 kg opens a 5 kg deficit and a purchase of 6 kg covers it.
select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'movement_type', 'sale', 'occurred_at', '2026-11-13T10:00:00Z', 'quantity', 7, 'shift_id', 'shift-seed-2'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'movement_type', 'purchase', 'occurred_at', '2026-11-13T10:05:00Z', 'quantity', 6, 'unit_cost', 20, 'shift_id', 'shift-seed-2')
    )
  );

-- The same shape in a backdated batch, after a later purchase.
select
  app.record_purchase (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000210',
      'purchased_at', '2026-11-14T10:00:00Z',
      'supplier', 'seed supplier',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'quantity', '2', 'unit', 'kg', 'amount_paid', '50.00', 'expected_base_unit', 'kg', 'expected_factor', '1')
      )
    )
  );

select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'movement_type', 'sale', 'occurred_at', '2026-11-13T12:00:00Z', 'quantity', 5, 'shift_id', 'shift-seed-2'),
      jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'movement_type', 'purchase', 'occurred_at', '2026-11-13T12:05:00Z', 'quantity', 6, 'unit_cost', 30, 'shift_id', 'shift-seed-2')
    )
  );

-- A waste record that the owner voids later, after its period has closed.
select
  app.record_waste (
    'b4c00000-0000-4000-8000-000000000414',
    jsonb_build_object(
      'occurred_at', '2026-11-12T12:00:00Z',
      'reason_code', 'spoilage',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000001', 'quantity', '0.5', 'unit', 'kg')
      )
    )
  );

-- A movement posted after its period closed: the clock moves more than 35
-- days past the day it belongs to, so it posts as a closed-period effect.
select pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id', 'b4c00000-0000-4000-8000-000000000211',
      'purchased_at', '2026-11-13T14:00:00Z',
      'supplier', 'seed supplier',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'b4c00000-0000-4000-8000-000000000007', 'quantity', '4', 'unit', 'kg', 'amount_paid', '160.00', 'expected_base_unit', 'kg', 'expected_factor', '1')
      )
    )
  );

-- A closed-period return: the void takes back a waste record whose period has
-- closed. It writes a dependent return head, its class amounts and the
-- closed-period rows (the real writer, with its cap total).
select
  app.record_waste (
    'b4c00000-0000-4000-8000-000000000415',
    jsonb_build_object(
      'predecessor_id', (select id::text from app.waste_documents where request_id = 'b4c00000-0000-4000-8000-000000000414'),
      'lines', '[]'::jsonb
    )
  );

-- Worker bookkeeping the restore must keep: one caught failed attempt, and an
-- order parked after five failed attempts. The rows are written the way the
-- failure recorder writes them, for the order's current generation.
insert into
  app.accounting_work_attempts (order_id, work_generation, attempt_id, kind, sqlstate, reason)
select
  ws.order_id, ws.work_generation, 'b4c00000-0000-4000-8000-000000000403', 'caught', 'XX000', 'error'
from
  app.accounting_work_state ws
where
  ws.order_id = 'order-seed-2'
  and ws.work_generation >= 1;

update app.accounting_work_state
set
  attempts = 5,
  failed_at = '2026-12-24T00:00:00Z',
  last_reason = 'error',
  last_error_code = 'XX000'
where
  order_id = 'order-seed-2';

-- An open shift (is_active, no close time), through the same sync as the rest.
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object('id', 'shift-seed-3', 'opened_at', '2026-12-25T08:00:00Z', 'closed_at', null, 'is_active', true, 'pos_update_time', '2026-12-25T08:00:00Z', 'transactions', '[]'::jsonb)
    ),
    '[]'::jsonb
  );

-- The seed must hold what the restore test depends on, and the audit must
-- find nothing in it.
do $$
declare
  v_missing text;
begin
  select
    string_agg(t.name, ', ' order by t.name)
  into v_missing
  from
    (
      values
        ('purchases', (select count(*) from app.purchases)),
        ('sort_batches', (select count(*) from app.sort_batches)),
        ('waste_documents', (select count(*) from app.waste_documents)),
        ('stock_counts', (select count(*) from app.stock_counts)),
        ('order_cost_applications', (select count(*) from app.order_cost_applications)),
        ('order_disposition_events', (select count(*) from app.order_disposition_events)),
        ('deficit_settlements', (select count(*) from app.deficit_settlements where settled_qty > 0)),
        ('closed_period movements', (select count(*) from app.stock_movements where movement_type = 'closed_period' and quantity <> 0)),
        ('dependent_operation_heads', (select count(*) from app.dependent_operation_heads)),
        ('dependent_operation_heads (return)', (select count(*) from app.dependent_operation_heads where operation_kind = 'return')),
        ('dependent_operation_class_amounts', (select count(*) from app.dependent_operation_class_amounts)),
        ('accounting_work_attempts', (select count(*) from app.accounting_work_attempts)),
        ('parked accounting_work_state', (select count(*) from app.accounting_work_state where attempts = 5 and failed_at is not null)),
        ('open pos_shifts', (select count(*) from app.pos_shifts where is_active and closed_at is null)),
        ('takeaway orders', (select count(*) from app.pos_orders where order_type = 'takeaway')),
        ('sized and weighted lines', (select count(*) from app.pos_order_lines where size_name is not null and weighted_unit is not null)),
        ('replay_checkpoints', (select count(*) from app.replay_checkpoints)),
        ('accounting_window_watermark', (select count(*) from app.accounting_window_watermark)),
        ('accounting_piece_keys', (select count(*) from app.accounting_piece_keys))
    ) as t (name, n)
  where
    t.n = 0;

  if v_missing is not null then
    raise exception 'the seed left these tables empty: %', v_missing;
  end if;

  if exists (select 1 from app.audit_accounting_state ()) then
    raise exception 'the seed fails the accounting audit: %',
      (select string_agg(distinct check_name, ', ') from app.audit_accounting_state ());
  end if;
end;
$$;

-- The session clock goes back to the real one for the rest of the run.
select set_config('app.test_clock', '', false);
