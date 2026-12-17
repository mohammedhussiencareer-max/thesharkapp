-- PR 63 round 8h: the accounting audit after EVERY step of a long sequence that
-- only the real writers make. Every step must give zero rows.
-- Synthetic ids and values only.
--   in the window: purchases, orders, a changed order, a canceled order and its
--   flip, a partial and a full refund, a sort with a loss, waste with a
--   correction and a void, a count with a surplus and a shortage, backdated
--   documents, a covered deficit;
--   then the clock moves more than 35 days and the corrections come again as
--   closed-period work.
begin;

select
  no_plan ();

select
  set_config('app.test_clock', '2026-11-15 12:00:00+00', true);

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
    '00000000-0000-0000-8000-000000000000',
    'e8000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8h-seq@theshark.test',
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
  ('e8000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"e8000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

create function pg_temp.pin_time (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, true);
$$;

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
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8h seq'
  );

  v_tok := app.packaging_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8h seq'
  );

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_stock_item_id::text, 'quantity_per_basis', '2', 'unit', 'kg'),
    v_tok, '8h seq'
  );

  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (
      gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8h seq'
    );
  end if;
end;
$$;

-- The rows of the audit, as one value that a failing step prints.
create function pg_temp.audit_rows () returns jsonb language sql as $$
  select coalesce(
    jsonb_agg(a.check_name || ': ' || a.subject || ' expected ' || a.expected || ' found ' || a.found order by a.check_name, a.subject),
    '[]'::jsonb
  )
  from app.audit_accounting_state () a;
$$;

-- One order for the sync. Lines: [item, quantity].
create function pg_temp.order_doc (
  p_id text,
  p_no integer,
  p_status text,
  p_at text,
  p_qty integer,
  p_revision integer default 1
) returns jsonb language sql as $$
  select jsonb_build_object(
    'id', p_id, 'order_number', p_no, 'shift_id', 'shift-e8-1', 'status', p_status,
    'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', p_at,
    'subtotal', p_qty * 100, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', p_qty * 100,
    'financial_revision', p_revision, 'last_financial_operation_key', 'op-' || p_id || '-' || p_revision,
    'pos_update_time', p_at, 'content_hash', repeat(substr(md5(p_id || p_revision::text), 1, 2), 32),
    'lines', jsonb_build_array(jsonb_build_object(
      'line_id', 'l-' || p_id, 'item_id', 'pos-e8-shrimp', 'item_name', 'E8 Shrimp',
      'size_name', null, 'quantity', p_qty, 'unit_price', 100, 'line_total', p_qty * 100, 'options', '[]'::jsonb
    ))
  );
$$;

create function pg_temp.the_shift (p_transactions jsonb default '[]'::jsonb) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'id', 'shift-e8-1', 'opened_at', '2026-11-11T08:00:00Z', 'closed_at', '2026-11-11T22:00:00Z',
    'is_active', false, 'pos_update_time', '2026-11-11T22:00:00Z', 'transactions', p_transactions
  ));
$$;

create function pg_temp.refund_tx (p_id text, p_order text, p_amount numeric) returns jsonb language sql as $$
  select jsonb_build_object(
    'tx_id', p_id, 'order_id', p_order, 'tx_type', 3, 'amount', p_amount, 'occurred_at', '2026-11-11T17:00:00Z'
  );
$$;

create function pg_temp.buy (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_paid numeric
) returns void language sql as $$
  select app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'purchased_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg', 'amount_paid', p_paid::text,
      'expected_base_unit', 'kg', 'expected_factor', '1'
    ))
  ));
$$;

create function pg_temp.sort_doc (
  p_at text,
  p_taken numeric,
  p_a numeric,
  p_b numeric
) returns void language sql as $$
  select app.record_sort (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'mixed_item_id', 'e8000000-0000-4000-8000-000000000002',
    'occurred_at', p_at,
    'qty_taken', p_taken::text,
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', 'e8000000-0000-4000-8000-000000000003', 'quantity', p_a::text),
      jsonb_build_object('item_id', 'e8000000-0000-4000-8000-000000000004', 'quantity', p_b::text)
    )
  ));
$$;

-- A waste document of the waste item: a new one, a correction of p_pred, or a void.
create function pg_temp.waste_doc (
  p_at text,
  p_qty numeric,
  p_reason text default 'spoilage',
  p_pred bigint default null,
  p_expl text default null
) returns bigint language sql as $$
  select (app.record_waste (
    gen_random_uuid (),
    case
      when p_qty is null then jsonb_build_object('predecessor_id', p_pred::text, 'lines', '[]'::jsonb)
      else jsonb_build_object(
        'predecessor_id', p_pred::text,
        'occurred_at', p_at,
        'reason_code', p_reason,
        'explanation', p_expl,
        'lines', jsonb_build_array(jsonb_build_object(
          'item_id', 'e8000000-0000-4000-8000-000000000006', 'quantity', p_qty::text, 'unit', 'kg'
        ))
      )
    end
  ) ->> 'document_id')::bigint;
$$;

create function pg_temp.decide (
  p_order text,
  p_decision text,
  p_returned text default null
) returns void language plpgsql as $$
begin
  perform app.set_order_disposition (
    gen_random_uuid (),
    p_order,
    p_decision,
    (select token from app.order_decision_queue where order_id = p_order),
    '8h seq decision',
    case
      when p_returned is null then null
      else jsonb_build_array(jsonb_build_object(
        'stock_item_id', 'e8000000-0000-4000-8000-000000000001', 'returned', p_returned
      ))
    end
  );
end;
$$;

-- The shift and the six orders as the POS holds them after step 6: a later sync of
-- the window must carry them again, or it would take the refunds away.
create function pg_temp.all_refunds () returns jsonb language sql as $$
  select jsonb_build_array(
    pg_temp.refund_tx ('tx-e8-3', 'ord-e8-3', 100),
    pg_temp.refund_tx ('tx-e8-4', 'ord-e8-4', 200),
    pg_temp.refund_tx ('tx-e8-5', 'ord-e8-5', 100),
    pg_temp.refund_tx ('tx-e8-6', 'ord-e8-6', 300)
  );
$$;

create function pg_temp.all_orders () returns jsonb language sql as $$
  select jsonb_build_array(
    pg_temp.order_doc ('ord-e8-1', 4001, 'complete', '2026-11-11T10:00:00Z', 2, 2),
    pg_temp.order_doc ('ord-e8-2', 4002, 'canceled', '2026-11-11T10:30:00Z', 2, 2),
    pg_temp.order_doc ('ord-e8-3', 4003, 'complete', '2026-11-11T11:00:00Z', 2),
    pg_temp.order_doc ('ord-e8-4', 4004, 'complete', '2026-11-11T11:30:00Z', 2),
    pg_temp.order_doc ('ord-e8-5', 4005, 'complete', '2026-11-11T12:00:00Z', 2),
    pg_temp.order_doc ('ord-e8-6', 4006, 'complete', '2026-11-11T12:30:00Z', 3)
  );
$$;

create temp table seq_docs (name text primary key, id bigint);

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
    'e8000000-0000-4000-8000-000000000001',
    'e8-shrimp',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'e8000000-0000-4000-8000-000000000002',
    'e8-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'e8000000-0000-4000-8000-000000000003',
    'e8-size-a',
    'fish_size',
    'kg',
    'daily',
    0,
    'e8000000-0000-4000-8000-000000000002'
  ),
  (
    'e8000000-0000-4000-8000-000000000004',
    'e8-size-b',
    'fish_size',
    'kg',
    'daily',
    0,
    'e8000000-0000-4000-8000-000000000002'
  ),
  (
    'e8000000-0000-4000-8000-000000000005',
    'e8-salmon',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'e8000000-0000-4000-8000-000000000006',
    'e8-waste-item',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

select
  pg_temp.map_item (
    'pos-e8-shrimp',
    'e8000000-0000-4000-8000-000000000001'
  );

-- ---------------------------------------------------------------------------
-- Step 1: opening stock and the activation.
-- ---------------------------------------------------------------------------
select
  app.record_opening_stock (
    '2026-11-10T08:00:00Z',
    (
      select
        jsonb_agg(
          jsonb_build_object(
            'item_id',
            v.id,
            'quantity',
            v.qty,
            'unit',
            'kg',
            'unit_cost',
            v.cost,
            'expected_base_unit',
            'kg',
            'expected_factor',
            '1'
          )
        )
      from
        (
          values
            (
              'e8000000-0000-4000-8000-000000000001',
              '20',
              '100'
            ),
            (
              'e8000000-0000-4000-8000-000000000002',
              '40',
              '50'
            ),
            ('e8000000-0000-4000-8000-000000000003', '5', '60'),
            ('e8000000-0000-4000-8000-000000000004', '5', '60'),
            ('e8000000-0000-4000-8000-000000000005', '2', '10'),
            (
              'e8000000-0000-4000-8000-000000000006',
              '20',
              '10'
            )
        ) as v (id, qty, cost)
    ),
    'e8000000-0000-4000-8000-000000000101'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000000102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 01] after the opening stock and the activation'
  );

-- ---------------------------------------------------------------------------
-- Step 2: purchases.
-- ---------------------------------------------------------------------------
select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000001',
    '2026-11-11T09:00:00Z',
    10,
    1500
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 02] after a purchase of the sold item'
  );

select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000002',
    '2026-11-11T09:30:00Z',
    10,
    600
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 03] after a purchase of the mixed item'
  );

-- ---------------------------------------------------------------------------
-- Step 3: orders. Four are complete; o3 and o4 hold a refund that waits for a
-- decision, and o5 and o6 hold one that is decided only after the period closed.
-- ---------------------------------------------------------------------------
select
  pg_temp.sync_pos (
    pg_temp.the_shift (
      jsonb_build_array(
        pg_temp.refund_tx ('tx-e8-3', 'ord-e8-3', 100),
        pg_temp.refund_tx ('tx-e8-4', 'ord-e8-4', 200),
        pg_temp.refund_tx ('tx-e8-5', 'ord-e8-5', 100),
        pg_temp.refund_tx ('tx-e8-6', 'ord-e8-6', 300)
      )
    ),
    jsonb_build_array(
      pg_temp.order_doc (
        'ord-e8-1',
        4001,
        'complete',
        '2026-11-11T10:00:00Z',
        3
      ),
      pg_temp.order_doc (
        'ord-e8-2',
        4002,
        'complete',
        '2026-11-11T10:30:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-3',
        4003,
        'complete',
        '2026-11-11T11:00:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-4',
        4004,
        'complete',
        '2026-11-11T11:30:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-5',
        4005,
        'complete',
        '2026-11-11T12:00:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-6',
        4006,
        'complete',
        '2026-11-11T12:30:00Z',
        3
      )
    ),
    jsonb_build_object('from', '2026-11-01T00:00:00Z')
  );

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 04] after six orders are ingested and worked'
  );

-- A changed order: o1 loses one unit (a new revision).
select
  pg_temp.sync_pos (
    pg_temp.the_shift (
      jsonb_build_array(
        pg_temp.refund_tx ('tx-e8-3', 'ord-e8-3', 100),
        pg_temp.refund_tx ('tx-e8-4', 'ord-e8-4', 200),
        pg_temp.refund_tx ('tx-e8-5', 'ord-e8-5', 100),
        pg_temp.refund_tx ('tx-e8-6', 'ord-e8-6', 300)
      )
    ),
    jsonb_build_array(
      pg_temp.order_doc (
        'ord-e8-1',
        4001,
        'complete',
        '2026-11-11T10:00:00Z',
        2,
        2
      ),
      pg_temp.order_doc (
        'ord-e8-2',
        4002,
        'complete',
        '2026-11-11T10:30:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-3',
        4003,
        'complete',
        '2026-11-11T11:00:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-4',
        4004,
        'complete',
        '2026-11-11T11:30:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-5',
        4005,
        'complete',
        '2026-11-11T12:00:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-6',
        4006,
        'complete',
        '2026-11-11T12:30:00Z',
        3
      )
    ),
    jsonb_build_object('from', '2026-11-01T00:00:00Z')
  );

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 05] after a changed order'
  );

-- A canceled order, then the owner flips it.
select
  pg_temp.sync_pos (
    pg_temp.the_shift (
      jsonb_build_array(
        pg_temp.refund_tx ('tx-e8-3', 'ord-e8-3', 100),
        pg_temp.refund_tx ('tx-e8-4', 'ord-e8-4', 200),
        pg_temp.refund_tx ('tx-e8-5', 'ord-e8-5', 100),
        pg_temp.refund_tx ('tx-e8-6', 'ord-e8-6', 300)
      )
    ),
    jsonb_build_array(
      pg_temp.order_doc (
        'ord-e8-1',
        4001,
        'complete',
        '2026-11-11T10:00:00Z',
        2,
        2
      ),
      pg_temp.order_doc (
        'ord-e8-2',
        4002,
        'canceled',
        '2026-11-11T10:30:00Z',
        2,
        2
      ),
      pg_temp.order_doc (
        'ord-e8-3',
        4003,
        'complete',
        '2026-11-11T11:00:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-4',
        4004,
        'complete',
        '2026-11-11T11:30:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-5',
        4005,
        'complete',
        '2026-11-11T12:00:00Z',
        2
      ),
      pg_temp.order_doc (
        'ord-e8-6',
        4006,
        'complete',
        '2026-11-11T12:30:00Z',
        3
      )
    ),
    jsonb_build_object('from', '2026-11-01T00:00:00Z')
  );

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 06] after an order is canceled'
  );

select
  app.set_order_disposition (
    gen_random_uuid(),
    'ord-e8-2',
    'not_made',
    (
      select
        token
      from
        app.order_decision_queue
      where
        order_id = 'ord-e8-2'
    ),
    '8h seq flip',
    null
  );

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 07] after the canceled order is flipped to not made'
  );

-- A partial refund (2 of 4 kg back) and a full refund (4 of 4 kg back).
select
  pg_temp.decide ('ord-e8-3', 'not_made', '2');

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 08] after a partial refund'
  );

select
  pg_temp.decide ('ord-e8-4', 'not_made');

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 09] after a full refund'
  );

-- ---------------------------------------------------------------------------
-- Step 4: a sort with a loss (10 kg taken, 9 kg out), then waste.
-- ---------------------------------------------------------------------------
select
  pg_temp.sort_doc ('2026-11-11T13:00:00Z', 10, 6, 3);

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 10] after a sort with a loss'
  );

insert into
  seq_docs (name, id)
values
  (
    'waste_a',
    pg_temp.waste_doc ('2026-11-11T14:00:00Z', 4)
  );

insert into
  seq_docs (name, id)
values
  (
    'waste_b',
    pg_temp.waste_doc ('2026-11-11T14:30:00Z', 3)
  );

insert into
  seq_docs (name, id)
values
  (
    'waste_c',
    pg_temp.waste_doc ('2026-11-11T15:00:00Z', 1)
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 11] after three waste documents'
  );

-- A corrected waste (4 kg spoilage becomes 2 kg other) and a voided one.
insert into
  seq_docs (name, id)
values
  (
    'waste_a2',
    pg_temp.waste_doc (
      '2026-11-11T14:00:00Z',
      2,
      'other',
      (
        select
          id
        from
          seq_docs
        where
          name = 'waste_a'
      ),
      '8h seq correction'
    )
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 12] after a corrected waste (quantity and reason)'
  );

select
  pg_temp.waste_doc (
    null,
    null,
    null,
    (
      select
        id
      from
        seq_docs
      where
        name = 'waste_c'
    )
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 13] after a voided waste'
  );

-- ---------------------------------------------------------------------------
-- Step 5: a count with a surplus (size A) and a shortage (shrimp).
-- ---------------------------------------------------------------------------
select
  pg_temp.pin_time ('2026-11-15 13:00:00+00');

create function pg_temp.seq_count () returns jsonb language plpgsql as $$
begin
  return app.record_count (jsonb_build_object(
    'request_id', 'e8000000-0000-4000-8000-000000000208',
    'counted_at', '2026-11-15T13:00:00Z',
    'frequency', 'daily',
    'lines', jsonb_build_array(
      jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000001',
        'counted_qty', ((select on_hand_qty from app.item_balances where item_id = 'e8000000-0000-4000-8000-000000000001') - 1)::text,
        'expected_base_unit', 'kg'
      ),
      jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000003',
        'counted_qty', ((select on_hand_qty from app.item_balances where item_id = 'e8000000-0000-4000-8000-000000000003') + 2)::text,
        'expected_base_unit', 'kg'
      ),
      jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000004',
        'counted_qty', (select on_hand_qty::text from app.item_balances where item_id = 'e8000000-0000-4000-8000-000000000004'),
        'expected_base_unit', 'kg'
      )
    )
  ));
end;
$$;

do $$
declare
  v_res jsonb := pg_temp.seq_count ();
begin
  if v_res ->> 'status' = 'waiting_for_sync' then
    perform pg_temp.sync_pos (
      pg_temp.the_shift (pg_temp.all_refunds ()),
      pg_temp.all_orders (),
      jsonb_build_object('from', '2026-11-01T00:00:00Z')
    );
    v_res := pg_temp.seq_count ();
  end if;
  if v_res ->> 'status' <> 'posted' then
    raise exception 'the count was not posted: %', v_res;
  end if;
end;
$$;

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 14] after a count with a surplus and a shortage'
  );

-- ---------------------------------------------------------------------------
-- Step 6: backdated documents before the count.
-- ---------------------------------------------------------------------------
select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000001',
    '2026-11-14T08:00:00Z',
    3,
    330
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 15] after a backdated purchase'
  );

select
  pg_temp.sort_doc ('2026-11-12T10:00:00Z', 4, 2, 2);

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 16] after a backdated sort'
  );

select
  pg_temp.waste_doc ('2026-11-12T11:00:00Z', 2);

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 17] after a backdated waste'
  );

-- ---------------------------------------------------------------------------
-- Step 7: a deficit covered in the same batch, a backdated one, and a deficit
-- that a later purchase covers.
-- ---------------------------------------------------------------------------
select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000005',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-13T10:00:00Z',
        'quantity',
        7,
        'shift_id',
        'shift-e8-1'
      ),
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000005',
        'movement_type',
        'purchase',
        'occurred_at',
        '2026-11-13T10:05:00Z',
        'quantity',
        6,
        'unit_cost',
        20,
        'shift_id',
        'shift-e8-1'
      )
    )
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 18] after a covered deficit'
  );

select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000005',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-14T09:00:00Z',
        'quantity',
        4,
        'shift_id',
        'shift-e8-1'
      )
    )
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 19] after an open deficit'
  );

select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000005',
    '2026-11-14T10:00:00Z',
    5,
    125
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 20] after a backdated purchase that covers the deficit'
  );

-- ---------------------------------------------------------------------------
-- Step 8: the clock moves past 35 days. The same corrections come again, now as
-- closed-period work.
-- ---------------------------------------------------------------------------
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000001',
    '2026-11-13T14:00:00Z',
    4,
    160
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 21] closed period: a purchase'
  );

select
  pg_temp.waste_doc (
    '2026-11-11T14:30:00Z',
    1,
    'other',
    (
      select
        id
      from
        seq_docs
      where
        name = 'waste_b'
    ),
    '8h seq closed correction'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 22] closed period: a waste corrected in quantity and reason'
  );

select
  pg_temp.waste_doc (
    null,
    null,
    null,
    (
      select
        id
      from
        seq_docs
      where
        name = 'waste_a2'
    )
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 23] closed period: a corrected waste voided'
  );

select
  pg_temp.sort_doc ('2026-11-12T12:00:00Z', 2, 1, 1);

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 24] closed period: a backdated sort'
  );

select
  pg_temp.decide ('ord-e8-5', 'not_made', '2');

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 25] closed period: a partial refund'
  );

select
  pg_temp.decide ('ord-e8-6', 'made', '6');

select
  pg_temp.drain_accounting ();

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 26] closed period: a full refund'
  );

-- A purchase before everything else changes every later cost: the replay rewrites
-- sales, the sort and the waste in closed periods.
select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000001',
    '2026-11-10T09:00:00Z',
    5,
    2000
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 27] closed period: a backdated purchase that reprices the sales'
  );

select
  pg_temp.buy (
    'e8000000-0000-4000-8000-000000000002',
    '2026-11-10T09:00:00Z',
    5,
    1000
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[seq 28] closed period: a backdated purchase that reprices the sort'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements
      where
        movement_type = 'closed_period'
    ) > 0,
    true,
    '[seq] the sequence made closed-period rows'
  );

select
  *
from
  finish ();

rollback;
