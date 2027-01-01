-- PR 63 round 8n, finding 1: a run may book a dependent operation and walk it again. The worker
-- of a configuration span and the void of a mixed waste document both stopped at a unique key.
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
    'b1000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'repro1@theshark.test',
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
  ('b1000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"b1000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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
    'b1000000-0000-4000-8000-000000000001',
    'r1-fish',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'b1000000-0000-4000-8000-000000000002',
    'r1-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'b1000000-0000-4000-8000-000000000003',
    'r1-large',
    'fish_size',
    'kg',
    'daily',
    0,
    'b1000000-0000-4000-8000-000000000002'
  );

select
  app.set_item_opening_price (
    gen_random_uuid(),
    'b1000000-0000-4000-8000-000000000003',
    10,
    null,
    null,
    'kg|fish_size|b1000000-0000-4000-8000-000000000002|'
  );

do $$
declare v_cid bigint; v_tok text;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb) returning id into v_cid;
  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  values ('2000-01-01 00:00:00+00', v_cid, 'b1000000-0000-4000-8000-000000000001', 0),
         ('2000-01-01 00:00:00+00', v_cid, 'b1000000-0000-4000-8000-000000000002', 0),
         ('2000-01-01 00:00:00+00', v_cid, 'b1000000-0000-4000-8000-000000000003', 0);

  v_tok := app.pos_base_schedule ('pos-r1', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid (), 'pos-r1', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, 'r1');
  v_tok := app.packaging_base_schedule ('pos-r1', '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), 'pos-r1', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'r1');
  v_tok := app.pos_base_schedule ('pos-r1', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-r1', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'b1000000-0000-4000-8000-000000000001', 'quantity_per_basis', '2', 'unit', 'kg'),
    v_tok, 'r1-2kg'
  );
  v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
  perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, 'r1');
end;
$$;

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'b1000000-0000-4000-8000-000000000001',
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
        'b1000000-0000-4000-8000-000000000002',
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
    array['b1000000-0000-4000-8000-000000000003'::uuid]
  );

-- Two sales on a deficit, a purchase that covers a part of it, and after 35 days the recipe
-- goes from 2 kg to 1 kg: the return of the first sale covers the deficit of the second.
savepoint path_a;

select
  set_config('app.test_clock', '2026-10-02 12:00:00+00', true);

do $$
declare v_run bigint; v_head jsonb; v_res jsonb; v_tok text; v_i int;
begin
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-r1', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T20:00:00Z', 'is_active', false, 'pos_update_time', '2026-10-02T20:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(
      jsonb_build_object('id', 'ord-r1-1', 'shift_id', 'sh-r1', 'status', 'complete', 'order_type', 'hall', 'ordered_at', '2026-10-02T10:00:00Z', 'subtotal', '600', 'discount', '0', 'tax', '0', 'service_tax', '0', 'delivery_fee', '0', 'total', '600', 'pos_update_time', '2026-10-02T10:01:00Z', 'content_hash', repeat('1', 64),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-r1', 'item_name', 'fish', 'quantity', '6', 'unit_price', '100', 'options', '[]'::jsonb, 'line_total', '600'))),
      jsonb_build_object('id', 'ord-r1-2', 'shift_id', 'sh-r1', 'status', 'complete', 'order_type', 'hall', 'ordered_at', '2026-10-02T10:05:00Z', 'subtotal', '200', 'discount', '0', 'tax', '0', 'service_tax', '0', 'delivery_fee', '0', 'total', '200', 'pos_update_time', '2026-10-02T10:06:00Z', 'content_hash', repeat('2', 64),
        'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-r1', 'item_name', 'fish', 'quantity', '2', 'unit_price', '100', 'options', '[]'::jsonb, 'line_total', '200')))
    ), null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');

  for v_i in 1..10 loop
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    perform app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
  end loop;

  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-02T11:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000001', 'quantity', '1', 'unit', 'kg', 'amount_paid', '30', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  perform set_config('app.test_clock', '2026-11-09 12:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_tok := app.pos_base_schedule ('pos-r1', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), 'pos-r1', '["none"]'::jsonb, '2026-10-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'b1000000-0000-4000-8000-000000000001', 'quantity_per_basis', '1', 'unit', 'kg'),
    v_tok, 'r1-fix-1kg'
  );

  for v_i in 1..20 loop
    exit when app.accounting_next_work () -> 'head' is null
      and not exists (select 1 from app.accounting_rederive_spans where completed_at is null);
    v_head := app.accounting_next_work () -> 'head';
    perform app.run_accounting_work (gen_random_uuid (), 10, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
  end loop;
end;
$$;

select
  is (
    (
      select
        count(*)
      from
        app.accounting_rederive_spans
      where
        completed_at is null
    ),
    0::bigint,
    '[span] the worker finishes the span of a changed recipe'
  );

-- Bought 11 kg for 130. The two sales now need 6 and 2 kg, so 3 kg are left; the cost line and
-- what is left add up to 130.
select
  is (
    (
      select
        string_agg(
          c.source_id || ' ' || c.quantity::numeric(20, 2),
          ' '
          order by
            c.source_id
        )
      from
        app.recognized_contribution c
      where
        c.source_kind = 'order'
        and c.quantity <> 0
    ),
    'ord-r1-1 6.00 ord-r1-2 2.00',
    '[span] each sale holds its new quantity'
  );

select
  is (
    (
      select
        b.on_hand_qty::numeric(20, 2) || ' ' || (
          b.on_hand_value - (
            select
              sum(sm.total_cost)
            from
              app.stock_movements sm
              left join app.stock_movements t on t.id = sm.adjusts_movement_id
            where
              sm.item_id = b.item_id
              and coalesce(
                sm.posting_bucket,
                sm.closed_bucket,
                app.profit_bucket (coalesce(t.movement_type, sm.movement_type))
              ) = 'cogs'
          )
        )
      from
        app.item_balances b
      where
        b.item_id = 'b1000000-0000-4000-8000-000000000001'
    ),
    '3.00 130.00',
    '[span] the cost of the sales and the stock add up to what was paid'
  );

select
  is (
    (
      select
        count(distinct sm.accounting_run_id) || ' ' || count(distinct sm.closed_cause_id)
      from
        app.stock_movements sm
      where
        sm.dependent_role = 'effective_receipt'
        and sm.quantity > 0
    ),
    '2 2',
    '[span] each order has its own run and its own cause'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[span] the audit finds nothing'
  );

rollback to savepoint path_a;

-- A waste of the mixed fish and of a size child that is only a closed difference, then its void:
-- taking the mixed fish back changes the price of the sort, and with it the credit just booked.
savepoint path_b;

select
  set_config('app.test_clock', '2026-11-09 12:00:00+00', true);

do $$
declare v_d text;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_d := app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-08T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg')))) ->> 'document_id';
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-11-08T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg', 'amount_paid', '250', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_sort (jsonb_build_object('request_id', gen_random_uuid (), 'mixed_item_id', 'b1000000-0000-4000-8000-000000000002',
    'occurred_at', '2026-11-08T10:00:00Z', 'qty_taken', '10',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000003', 'quantity', '10'))));
  perform set_config('app.t_change_chosen', '', true);
  v_d := app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d, 'occurred_at', '2026-10-02T10:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg')))) ->> 'document_id';
  perform set_config('app.t_change_chosen', '', true);
  v_d := app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d, 'occurred_at', '2026-11-08T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg'),
      jsonb_build_object('item_id', 'b1000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg')
    ))) ->> 'document_id';

  perform set_config('app.test_clock', '2026-11-09 13:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d, 'lines', '[]'::jsonb));
end;
$$;

-- 15 kg of the mixed fish cost 350, 10 of them became the size child: 233.33. Nothing is wasted.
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
      where
        b.item_id <> 'b1000000-0000-4000-8000-000000000001'
    ),
    '5.00/116.67 10.00/233.33',
    '[void] the stock is as if the waste was never written'
  );

select
  is (
    (
      select
        coalesce(sum(c.quantity), 0)::numeric(20, 2) || ' ' || coalesce(sum(c.amount), 0)::numeric(20, 2)
      from
        app.recognized_contribution c
      where
        c.source_kind = 'waste'
    ),
    '0.00 0.00',
    '[void] the document holds no waste'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[void] the audit finds nothing'
  );

select
  *
from
  finish ();

rollback;
