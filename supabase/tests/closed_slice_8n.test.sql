-- PR 63 round 8n: a changed recipe can touch many orders from before the window. One call of the
-- worker posts at most 10 of them and stops after its time budget; the next call goes on from there.
-- The change of the recipe closes one version and opens another: two spans, and each names all 25 orders.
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

do $$
declare v_run bigint; v_tok text; v_i int; v_head jsonb;
begin
  perform set_config('app.test_clock', '2026-10-02 12:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-02T08:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity', '1000', 'unit', 'kg', 'amount_paid', '12345.67', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-s', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T11:30:00Z', 'is_active', false, 'pos_update_time', '2026-10-02T11:30:00Z', 'transactions', '[]'::jsonb)),
    (select jsonb_agg(jsonb_build_object('id', 'ord-s' || n, 'shift_id', 'sh-s', 'status', 'complete', 'order_type', 'hall', 'ordered_at', '2026-10-02T09:00:00Z'::timestamptz + make_interval(secs => n), 'subtotal', '100', 'discount', '0', 'tax', '0', 'service_tax', '0', 'delivery_fee', '0', 'total', '100', 'pos_update_time', '2026-10-02T10:01:00Z', 'content_hash', md5(n::text) || md5('x' || n),
      'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-r3', 'item_name', 'fish', 'quantity', '1', 'unit_price', '100', 'options', '[]'::jsonb, 'line_total', '100')))) from generate_series(1, 25) n), null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  for v_i in 1..200 loop
    v_head := app.accounting_next_work () -> 'head'; exit when v_head is null;
    perform app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer);
  end loop;
  perform set_config('app.test_clock', '2026-11-09 12:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_tok := app.pos_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid (), 'pos-r3', '["none"]'::jsonb, '2026-10-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', 'b3000000-0000-4000-8000-000000000001', 'quantity_per_basis', '2', 'unit', 'kg'), v_tok, 's');
end;
$$;

create temp table t_calls (part text, n int, posted int, finished boolean);

-- Calls the worker until the span is done, and notes how many orders each call posted.
create function pg_temp.calls (p_part text) returns void language plpgsql as $$
declare v_i int; v_before int; v_after int; v_open int;
begin
  for v_i in 1..60 loop
    select count(*) into v_before from app.closed_span_orders where cause_id is not null;
    perform app.run_accounting_work (gen_random_uuid (), 10, null, null);
    select count(*) into v_after from app.closed_span_orders where cause_id is not null;
    select count(*) into v_open from app.accounting_rederive_spans where completed_at is null;
    insert into t_calls values (p_part, v_i, v_after - v_before, v_open = 0);
    exit when v_open = 0;
  end loop;
end;
$$;

select
  pg_temp.calls ('ten');

select
  is (
    (
      select
        array_agg(
          posted
          order by
            n
        )
      from
        t_calls
      where
        part = 'ten'
        and posted > 0
    ),
    array[10, 10, 5, 10, 10, 5],
    '[slice] a call posts at most ten orders from before the window, and none is left out'
  );

select
  ok (
    (
      select
        bool_or(finished)
      from
        t_calls
      where
        part = 'ten'
    ),
    '[slice] the span is finished'
  );

select
  is (
    (
      select
        on_hand_qty::numeric(20, 2)
      from
        app.item_balances
    ),
    952.00::numeric(20, 2),
    '[slice] every order holds its new quantity: 2 + 1000 - 25 * 2'
  );

-- The recipe changes again, and every call runs out of time after its first order.
select
  set_config('app.span_budget_ms', '0', true);

select
  app.set_pos_base_mapping (
    gen_random_uuid(),
    'pos-r3',
    '["none"]'::jsonb,
    '2026-10-01 00:00:00+00',
    null,
    jsonb_build_object(
      'stock_item_id',
      'b3000000-0000-4000-8000-000000000001',
      'quantity_per_basis',
      '3',
      'unit',
      'kg'
    ),
    app.pos_base_schedule ('pos-r3', '["none"]'::jsonb) ->> 'token',
    's2'
  );

select
  pg_temp.calls ('time');

select
  is (
    (
      select
        array[count(*), min(posted), max(posted)]::bigint[]
      from
        t_calls
      where
        part = 'time'
        and posted > 0
    ),
    array[50, 1, 1]::bigint[],
    '[time] a call that is out of time posts one order and the next call goes on with the next'
  );

select
  ok (
    (
      select
        bool_or(finished)
      from
        t_calls
      where
        part = 'time'
    ),
    '[time] the span is finished'
  );

select
  is (
    (
      select
        on_hand_qty::numeric(20, 2)
      from
        app.item_balances
    ),
    927.00::numeric(20, 2),
    '[time] every order holds its new quantity: 2 + 1000 - 25 * 3'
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
    '[time] the audit finds nothing'
  );

select
  *
from
  finish ();

rollback;
