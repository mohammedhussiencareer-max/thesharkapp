-- PR 63 round 8n, finding 3, invariant E0: every order of a configuration span posts alone, so its
-- decision holds all of its effect, and a cost that it moves elsewhere names it.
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
    'b3000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'repro3@theshark.test',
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
  ('b3000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"b3000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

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
    'b3000000-0000-4000-8000-000000000001',
    'r3-fish',
    'seafood',
    'kg',
    'daily',
    0
  );

do $$
declare v_cid bigint; v_tok text;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb) returning id into v_cid;
  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  values ('2000-01-01 00:00:00+00', v_cid, 'b3000000-0000-4000-8000-000000000001', 0);

  v_tok := app.pos_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid (), 'pos-r3', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, 'r3');
  v_tok := app.packaging_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), 'pos-r3', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'r3');
  v_tok := app.pos_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-r3', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity_per_basis', '4', 'unit', 'kg'),
    v_tok, 'r3-4kg'
  );
  v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
  perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'r3');
end;
$$;

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'b3000000-0000-4000-8000-000000000001',
        'quantity',
        '2',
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
    '{}'::uuid[]
  );

create function pg_temp.drain () returns void language plpgsql as $$
declare v_head jsonb; v_res jsonb; v_i int := 0;
begin
  loop
    v_i := v_i + 1; exit when v_i > 30;
    v_head := app.accounting_next_work () -> 'head';
    if v_head is not null then
      v_res := app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
    elsif exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
      v_res := app.run_accounting_work (gen_random_uuid (), 10, null, null);
    else exit;
    end if;
    exit when v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated');
  end loop;
end;
$$;

-- An order that returns onto its own open deficit.
savepoint part_a;

select
  set_config('app.test_clock', '2026-10-02 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2026-10-02T08:30:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'b3000000-0000-4000-8000-000000000001',
          'quantity',
          '6',
          'unit',
          'kg',
          'amount_paid',
          '300',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'occurred_at',
      '2026-10-02T08:45:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'b3000000-0000-4000-8000-000000000001',
          'quantity',
          '8',
          'unit',
          'kg'
        )
      )
    )
  );

do $$
declare v_run bigint; v_tok text;
begin
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-r3-1', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T11:30:00Z', 'is_active', false, 'pos_update_time', '2026-10-02T11:30:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', 'ord-r3-1', 'shift_id', 'sh-r3-1', 'status', 'canceled', 'order_type', 'hall', 'ordered_at', '2026-10-02T10:00:00Z', 'subtotal', '0', 'discount', '0', 'tax', '0', 'service_tax', '0', 'delivery_fee', '0', 'total', '0', 'pos_update_time', '2026-10-02T10:01:00Z', 'content_hash', repeat('3', 64),
      'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-r3', 'item_name', 'fish', 'quantity', '1', 'unit_price', '0', 'options', '[]'::jsonb, 'line_total', '0')))),
    null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  perform pg_temp.drain ();

  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-02T10:15:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity', '3', 'unit', 'kg', 'amount_paid', '3', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  perform set_config('app.test_clock', '2026-11-09 12:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-r3-2', 'opened_at', '2026-11-09T08:00:00Z', 'closed_at', null, 'is_active', true, 'pos_update_time', '2026-11-09T08:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');

  v_tok := app.pos_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-r3', '["none"]'::jsonb, '2026-10-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity_per_basis', '2', 'unit', 'kg'),
    v_tok, 'r3-2kg'
  );
  perform pg_temp.drain ();
end;
$$;

-- The order gives 2 kg back: 1 kg cancels its own open deficit for the 40.00 it stands at, the other
-- is one of its 3 kg that were bought for 1.00 each. The stock goes from -1/-40.00 to 1/1.00.
select
  is (
    (
      select
        string_agg(
          concat_ws(
            ' ',
            a.stock_qty_delta::numeric(20, 2),
            a.stock_value_delta,
            a.cogs_cost_delta,
            a.waste_cost_delta,
            a.profit_delta
          ),
          ' | '
          order by
            a.application_id
        )
      from
        app.order_disposition_applications a
    ),
    '-4.00 -160.00 0.00 160.00 -160.00 | 2.00 41.00 0.00 -41.00 41.00',
    '[own deficit] the decision holds the whole effect of the changed recipe'
  );

select
  is (
    (
      select
        q.differences ->> 'stock_value' || ' ' || (q.differences ->> 'profit')
      from
        app.order_decision_queue q
      where
        q.order_id = 'ord-r3-1'
    ),
    '-119.00 -119.00',
    '[own deficit] and the owner sees it'
  );

select
  is_empty (
    $$select sm.id from app.stock_movements sm where sm.dependent_operation_id is not null
    and not exists (select 1 from app.order_cost_movement_links l where l.movement_id = sm.id)$$,
    '[own deficit] every row of the return is linked to its order'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[own deficit] the audit finds nothing'
  );

rollback to savepoint part_a;

-- Two orders of one span that cover the deficit of a waste on another day.
savepoint part_b;

select
  set_config('app.test_clock', '2026-10-02 12:00:00+00', true);

do $$
declare v_run bigint; v_tok text;
begin
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-02T08:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity', '18', 'unit', 'kg', 'amount_paid', '180', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-r3b-1', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T11:30:00Z', 'is_active', false, 'pos_update_time', '2026-10-02T11:30:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(
      jsonb_build_object('id', 'ord-r3b-a', 'shift_id', 'sh-r3b-1', 'status', 'canceled', 'order_type', 'hall', 'ordered_at', '2026-10-02T10:00:00Z', 'subtotal', '0', 'discount', '0', 'tax', '0', 'service_tax', '0', 'delivery_fee', '0', 'total', '0', 'pos_update_time', '2026-10-02T10:01:00Z', 'content_hash', repeat('a', 64),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-r3', 'item_name', 'fish', 'quantity', '1', 'unit_price', '0', 'options', '[]'::jsonb, 'line_total', '0'))),
      jsonb_build_object('id', 'ord-r3b-b', 'shift_id', 'sh-r3b-1', 'status', 'canceled', 'order_type', 'hall', 'ordered_at', '2026-10-02T10:05:00Z', 'subtotal', '0', 'discount', '0', 'tax', '0', 'service_tax', '0', 'delivery_fee', '0', 'total', '0', 'pos_update_time', '2026-10-02T10:06:00Z', 'content_hash', repeat('b', 64),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-r3', 'item_name', 'fish', 'quantity', '2', 'unit_price', '0', 'options', '[]'::jsonb, 'line_total', '0')))
    ), null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  perform pg_temp.drain ();

  -- Nov 8: stock is 8/80. Buy 8@50 (400) -> 16/480 (avg 30). Waste 24 -> 8 deficit@30!
  perform set_config('app.test_clock', '2026-11-08 12:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-r3b-w', 'opened_at', '2026-11-08T08:00:00Z', 'closed_at', '2026-11-08T20:00:00Z', 'is_active', false, 'pos_update_time', '2026-11-08T20:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-11-08T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity', '8', 'unit', 'kg', 'amount_paid', '400', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-08T10:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity', '24', 'unit', 'kg'))));

  -- Nov 9: mapping 4kg -> 2kg! A returns +2/+20 (covers 2@30 -> -40 waste CA on sh-r3b-w), B returns +4/+40 (covers 4@30 -> -80 waste CA on sh-r3b-w)!
  perform set_config('app.test_clock', '2026-11-09 12:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-r3b-2', 'opened_at', '2026-11-09T08:00:00Z', 'closed_at', null, 'is_active', true, 'pos_update_time', '2026-11-09T08:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  v_tok := app.pos_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-r3', '["none"]'::jsonb, '2026-10-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity_per_basis', '2', 'unit', 'kg'),
    v_tok, 'r3b-2kg'
  );
  perform pg_temp.drain ();
end;
$$;

select
  is (
    (
      select
        string_agg(
          a.order_id || ' ' || d.waste_difference,
          ' | '
          order by
            a.order_id
        )
      from
        app.accounting_revision_differences d
        join app.order_cost_applications a on a.id::text = d.cause_id
      where
        d.cause_kind = 'application'
        and d.shift_id = 'sh-r3b-w'
    ),
    'ord-r3b-a -40.00 | ord-r3b-b -80.00',
    '[two orders] each order changes the waste of the other day by what it covers'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[two orders] the audit finds nothing'
  );

select
  *
from
  finish ();

rollback;
