-- PR 63 Round 8f F3: read-only accounting audit function and per-check corruption tests.
-- Synthetic ids and values only. Drives real writers, then corrupts one invariant at a time
-- inside savepoints and expects exactly that check_name and no other.
begin;

select
  no_plan ();

select
  set_config('app.test_clock', '2026-11-15 12:00:00+00', true);

-- 1. Metadata & privilege checks on app.audit_accounting_state()
select
  is (
    (
      select
        p.provolatile::text || '|' || p.prosecdef::text
      from
        pg_catalog.pg_proc p
        join pg_catalog.pg_namespace n on n.oid = p.pronamespace
      where
        n.nspname = 'app'
        and p.proname = 'audit_accounting_state'
        and p.pronargs = 0
    ),
    's|true',
    '[F3] app.audit_accounting_state() exists, is STABLE (read-only), and SECURITY DEFINER'
  );

select
  is (
    (
      select
        jsonb_build_object(
          'anon',
          has_function_privilege('anon', 'app.audit_accounting_state()', 'execute'),
          'authenticated',
          has_function_privilege(
            'authenticated',
            'app.audit_accounting_state()',
            'execute'
          ),
          'service_role',
          has_function_privilege(
            'service_role',
            'app.audit_accounting_state()',
            'execute'
          )
        )
    ),
    '{"anon": false, "authenticated": false, "service_role": false}'::jsonb,
    '[F3] app.audit_accounting_state() is revoked from API roles'
  );

-- Empty database must audit clean
select
  is (
    (
      select
        count(*)
      from
        app.audit_accounting_state ()
    ),
    0::bigint,
    '[F3] empty database audits with zero problems'
  );

-- Build a rich sound ledger through real writers:
-- opening, purchase, sort, waste + correction (dependent return + reclass),
-- POS orders + cancel + disposition flip (reversal + splits), deficit + FIFO cover,
-- count anchor, closed-period purchase, closed span accrual version, usable checkpoint.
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
    'f3000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8f-f3@theshark.test',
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
  ('f3000000-0000-4000-8000-0000000000a1');

create function pg_temp.as_owner () returns void language sql as $$
  select
    set_config(
      'request.jwt.claims',
      '{"sub":"f3000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
      true
    );
$$;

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
  v_shifts jsonb;
  v_orders jsonb;
begin
  select
    coalesce(
      jsonb_agg(
        case
          when elem.value ? 'transactions' then elem.value
          else elem.value || '{"transactions": []}'::jsonb
        end
      ),
      '[]'::jsonb
    )
  into v_shifts
  from jsonb_array_elements(coalesce(p_shifts, '[]'::jsonb)) as elem (value);

  select
    coalesce(
      jsonb_agg(
        elem.value || jsonb_build_object(
          'lines',
          coalesce(
            (
              select jsonb_agg(
                case
                  when l.value ? 'unit_price' then l.value
                  else l.value || jsonb_build_object('unit_price', coalesce((l.value ->> 'line_total')::numeric, 0))
                end
              )
              from jsonb_array_elements(coalesce(elem.value -> 'lines', '[]'::jsonb)) as l (value)
            ),
            '[]'::jsonb
          )
        )
      ),
      '[]'::jsonb
    )
  into v_orders
  from jsonb_array_elements(coalesce(p_orders, '[]'::jsonb)) as elem (value);

  v_run_id := app.start_pos_sync_run (case when p_scope is not null then 'window35' else 'recent' end);
  perform app.ingest_pos_batch (v_run_id, v_shifts, v_orders, p_scope);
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
    exit when v_i > 50;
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

create function pg_temp.map_item (
  p_pos_item_id text,
  p_stock_item_id uuid,
  p_qty text default '2',
  p_effective_from timestamptz default '2026-01-01 00:00:00+00'
) returns void language plpgsql as $$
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
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, p_effective_from, null, 'none_expected', v_tok, '8f f3'
  );

  v_tok := app.packaging_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, p_effective_from, null, '{"none": true}'::jsonb, v_tok, '8f f3'
  );

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, p_effective_from, null,
    jsonb_build_object('stock_item_id', p_stock_item_id::text, 'quantity_per_basis', p_qty, 'unit', 'kg'),
    v_tok, '8f f3'
  );

  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (
      gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8f f3'
    );
  end if;
end;
$$;

create function pg_temp.audit_checks () returns jsonb language sql as $$
  select coalesce(
    jsonb_agg(distinct check_name order by check_name),
    '[]'::jsonb
  )
  from app.audit_accounting_state ();
$$;

select
  pg_temp.as_owner ();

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
    'f3000000-0000-4000-8000-000000000001',
    'f3-shrimp',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f3000000-0000-4000-8000-000000000002',
    'f3-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f3000000-0000-4000-8000-000000000003',
    'f3-size-a',
    'fish_size',
    'kg',
    'daily',
    0,
    'f3000000-0000-4000-8000-000000000002'
  ),
  (
    'f3000000-0000-4000-8000-000000000004',
    'f3-salmon',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f3000000-0000-4000-8000-000000000005',
    'f3-cap-item',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

select
  pg_temp.map_item (
    'pos-f3-shrimp',
    'f3000000-0000-4000-8000-000000000001',
    '2'
  );

-- Opening + activate
select
  app.record_opening_stock (
    '2026-11-10T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000001',
        'quantity',
        '4',
        'unit',
        'kg',
        'unit_cost',
        '100',
        'expected_base_unit',
        'kg',
        'expected_factor',
        '1'
      ),
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000002',
        'quantity',
        '20',
        'unit',
        'kg',
        'unit_cost',
        '50',
        'expected_base_unit',
        'kg',
        'expected_factor',
        '1'
      ),
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000003',
        'quantity',
        '5',
        'unit',
        'kg',
        'unit_cost',
        '60',
        'expected_base_unit',
        'kg',
        'expected_factor',
        '1'
      ),
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000004',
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
      ),
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000005',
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
    'f3000000-0000-4000-8000-000000000101'
  );

select
  app.activate_inventory (
    'f3000000-0000-4000-8000-000000000102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

-- Sort
select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      'f3000000-0000-4000-8000-000000000103',
      'mixed_item_id',
      'f3000000-0000-4000-8000-000000000002',
      'occurred_at',
      '2026-11-11T09:00:00Z',
      'qty_taken',
      '10',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f3000000-0000-4000-8000-000000000003',
          'quantity',
          '9'
        )
      )
    )
  );

-- Orders: one opens a deficit (6 kg against 4 kg), covered by a purchase, then canceled + flipped
-- (creates settlement pairs, events, effects, reversal + reversal_settlement_splits, checkpoints).
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-f3-1',
        'opened_at',
        '2026-11-11T08:00:00Z',
        'closed_at',
        '2026-11-11T22:00:00Z',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-11T22:00:00Z'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-f3-1',
        'order_number',
        3001,
        'shift_id',
        'shift-f3-1',
        'status',
        'complete',
        'order_type',
        'hall',
        'payment_type',
        'cash',
        'ordered_at',
        '2026-11-11T10:00:00Z',
        'subtotal',
        600,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        600,
        'financial_revision',
        1,
        'last_financial_operation_key',
        'op-f3-1',
        'pos_update_time',
        '2026-11-11T10:00:00Z',
        'content_hash',
        repeat('a1', 32),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l-f3-1',
            'item_id',
            'pos-f3-shrimp',
            'item_name',
            'F3 Shrimp',
            'size_name',
            null,
            'quantity',
            3,
            'line_total',
            600,
            'options',
            '[]'::jsonb
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-f3-2',
        'order_number',
        3002,
        'shift_id',
        'shift-f3-1',
        'status',
        'canceled',
        'order_type',
        'hall',
        'payment_type',
        'cash',
        'ordered_at',
        '2026-11-11T11:00:00Z',
        'subtotal',
        400,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        400,
        'financial_revision',
        1,
        'last_financial_operation_key',
        'op-f3-2',
        'pos_update_time',
        '2026-11-11T11:00:00Z',
        'content_hash',
        repeat('a2', 32),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l-f3-2',
            'item_id',
            'pos-f3-shrimp',
            'item_name',
            'F3 Shrimp',
            'size_name',
            null,
            'quantity',
            2,
            'line_total',
            400,
            'options',
            '[]'::jsonb
          )
        )
      )
    ),
    jsonb_build_object('from', '2026-11-01T00:00:00Z')
  );

select
  pg_temp.drain_accounting ();

-- Purchase covers both ord-f3-1 (2 kg deficit) and ord-f3-2 (4 kg deficit) at 150/kg
select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'f3000000-0000-4000-8000-000000000104',
      'purchased_at',
      '2026-11-11T12:00:00Z',
      'supplier',
      'f3-sup',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f3000000-0000-4000-8000-000000000001',
          'quantity',
          '10',
          'unit',
          'kg',
          'amount_paid',
          '1500.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

-- Flip ord-f3-2 to not_made -> reversal with settlement_b split!
select
  app.set_order_disposition (
    'f3000000-0000-4000-8000-000000000105',
    'ord-f3-2',
    'not_made',
    (
      select
        token
      from
        app.order_decision_queue
      where
        order_id = 'ord-f3-2'
    ),
    'f3 flip reversal',
    null
  );

-- Keep an active open deficit on salmon (2 kg on hand, 5 kg sale -> 3 kg open deficit)
select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000004',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-11T13:00:00Z',
        'quantity',
        5,
        'shift_id',
        'shift-f3-1'
      )
    )
  );

-- Build a real dependent return WITH negative signed source credit AND cap_allocation > 0 on f3-cap-item:
-- 10 kg @ 10 = 100. Waste 5 kg (-50), purchase 1 @ 100, backdate/correct waste to 10 kg then partial return 4 kg, full void, then cheap purchase.
-- Simpler exact cap scenario:
-- Waste 5 @ 10 = 50 -> remaining 5/50.
-- Actually let's use the exact approved negative-credit + cap fixture on f3-cap-item:
-- Start: 10 kg @ 10 (100). Sell 10 kg -> 0/0.
-- Waste 5 kg (deficit 5/50). Purchase 1 @ 100 (covers 1 -> 4/40 deficit, stock -4/-40).
-- Waste correction: increase by 5 kg -> total waste 10.
-- Even cleaner: waste 6 kg on f3-cap-item, then waste correction reducing 6 -> 2 (dependent return), then reclass spoilage -> other!
select
  app.record_waste (
    'f3000000-0000-4000-8000-000000000106',
    jsonb_build_object(
      'occurred_at',
      '2026-11-11T14:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f3000000-0000-4000-8000-000000000005',
          'quantity',
          '6',
          'unit',
          'kg'
        )
      )
    )
  );

-- The audit needs a return head, a reclassification head and a non-span accrual version. One correction
-- that changes reason and quantity replaces the lines and makes none of them, so: first the reason
-- alone (the paired reclassification), then the quantity 6 -> 2, so that the item ends as before.
-- (The fixture's return head comes from the scenes above.)
select
  app.record_waste (
    'f3000000-0000-4000-8000-000000000107',
    jsonb_build_object(
      'predecessor_id',
      (
        select
          id::text
        from
          app.waste_documents
        where
          request_id = 'f3000000-0000-4000-8000-000000000106'
      ),
      'occurred_at',
      '2026-11-11T14:00:00Z',
      'reason_code',
      'other',
      'explanation',
      'f3 return and reclass',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f3000000-0000-4000-8000-000000000005',
          'quantity',
          '6',
          'unit',
          'kg'
        )
      )
    )
  );

select
  app.record_waste (
    'f3000000-0000-4000-8000-000000000110',
    jsonb_build_object(
      'predecessor_id',
      (
        select
          id::text
        from
          app.waste_documents
        where
          request_id = 'f3000000-0000-4000-8000-000000000107'
      ),
      'occurred_at',
      '2026-11-11T14:00:00Z',
      'reason_code',
      'other',
      'explanation',
      'f3 return',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f3000000-0000-4000-8000-000000000005',
          'quantity',
          '2',
          'unit',
          'kg'
        )
      )
    )
  );

-- Count on shrimp (creates count_anchor + count_adjustment)
do $$
declare
  v_res jsonb;
  v_qty numeric;
begin
  select on_hand_qty into v_qty from app.item_balances where item_id = 'f3000000-0000-4000-8000-000000000001';
  v_res := app.record_count (
    jsonb_build_object(
      'request_id', 'f3000000-0000-4000-8000-000000000108',
      'counted_at', '2026-11-15T12:00:00Z',
      'frequency', 'daily',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'f3000000-0000-4000-8000-000000000001', 'counted_qty', (v_qty + 1)::text, 'expected_base_unit', 'kg')
      )
    )
  );
  if v_res ->> 'status' = 'waiting_for_sync' then
    perform pg_temp.sync_pos (
      jsonb_build_array(
        jsonb_build_object('id', 'shift-f3-1', 'opened_at', '2026-11-11T08:00:00Z', 'closed_at', '2026-11-11T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-11-11T22:00:00Z')
      ),
      '[]'::jsonb,
      jsonb_build_object('from', '2026-11-01T00:00:00Z')
    );
    v_res := app.record_count (
      jsonb_build_object(
        'request_id', 'f3000000-0000-4000-8000-000000000108',
        'counted_at', '2026-11-15T12:00:00Z',
        'frequency', 'daily',
        'lines', jsonb_build_array(
          jsonb_build_object('item_id', 'f3000000-0000-4000-8000-000000000001', 'counted_qty', (v_qty + 1)::text, 'expected_base_unit', 'kg')
        )
      )
    );
  end if;
  if v_res ->> 'status' <> 'posted' then
    raise exception 'f3 count expected posted, got %', v_res;
  end if;
end;
$$;

-- Advance clock past 35 days and edit a closed order to produce a committed closed span + accrual version
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-f3-1',
        'opened_at',
        '2026-11-11T08:00:00Z',
        'closed_at',
        '2026-11-11T22:00:00Z',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-25T11:00:00Z'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-f3-1',
        'order_number',
        3001,
        'shift_id',
        'shift-f3-1',
        'status',
        'complete',
        'order_type',
        'hall',
        'payment_type',
        'cash',
        'ordered_at',
        '2026-11-11T10:00:00Z',
        'subtotal',
        400,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        400,
        'financial_revision',
        2,
        'last_financial_operation_key',
        'op-f3-1-v2',
        'pos_update_time',
        '2026-12-25T11:00:00Z',
        'content_hash',
        repeat('b1', 32),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l-f3-1',
            'item_id',
            'pos-f3-shrimp',
            'item_name',
            'F3 Shrimp',
            'size_name',
            null,
            'quantity',
            2,
            'line_total',
            400,
            'options',
            '[]'::jsonb
          )
        )
      )
    ),
    null
  );

select
  pg_temp.drain_accounting ();

-- Verify populated sound state has zero audit problems (including non-span accrual versions from apply_dependent_source_change!)
select
  is (
    (
      select
        jsonb_agg(to_jsonb(r))
      from
        app.audit_accounting_state () r
    ),
    null,
    '[F3] sound populated ledger audits with zero problems'
  );

-- Verify our fixture actually populated every audited subsystem
select
  ok (
    (
      select
        count(*)
      from
        app.deficit_settlements
      where
        settled_qty > 0
    ) > 0
    and (
      select
        count(*)
      from
        app.deficit_settlement_effects
    ) > 0
    and (
      select
        count(*)
      from
        app.dependent_operation_heads
      where
        operation_kind = 'return'
    ) > 0
    and (
      select
        count(*)
      from
        app.dependent_operation_heads
      where
        operation_kind = 'reclassification'
    ) > 0
    and (
      select
        count(*)
      from
        app.recognized_class_amounts
    ) > 0
    and (
      select
        count(*)
      from
        app.reversal_settlement_splits
      where
        split_kind = 'settlement_b'
    ) > 0
    and (
      select
        count(*)
      from
        app.open_deficit_queue
    ) > 0
    and (
      select
        count(*)
      from
        app.movement_value_heads
    ) > 0
    and (
      select
        count(*)
      from
        app.replay_checkpoints cp
      where
        not exists (
          select
            1
          from
            app.replay_checkpoint_invalidations i
          where
            i.checkpoint_id = cp.id
        )
    ) > 0
    and (
      select
        count(*)
      from
        app.accounting_accrual_versions
      where
        span_id is null
        and committed_at is null
        and voided_at is null
    ) > 0,
    '[F3] populated fixture covers every audited table and non-span accrual version'
  );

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

-- ============================================================================
-- Per-check corruption tests: each corrupts inside a rolled-back subtransaction
-- and asserts EXACTLY that check_name and NO OTHER.
-- ============================================================================
-- Check 1: balance_vs_movements
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.item_balances
      set on_hand_value = on_hand_value + 1.00
      where item_id = 'f3000000-0000-4000-8000-000000000001';
    $$
    ),
    '["balance_vs_movements"]'::jsonb,
    '[F3-check1] corrupt item_balances triggers ONLY balance_vs_movements'
  );

-- Check 2: settlement_pairs_vs_events
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      update app.deficit_settlement_events
      set delta_b_total = delta_b_total + 1.00
      where id = (select min(id) from app.deficit_settlement_events);
      set local session_replication_role = origin;
    $$
    ),
    '["settlement_pairs_vs_events"]'::jsonb,
    '[F3-check2] corrupt deficit_settlement_events triggers ONLY settlement_pairs_vs_events'
  );

-- Check 1b (round 8h): last_occurred_at behind the latest movement of the item
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.item_balances
      set last_occurred_at = last_occurred_at - interval '400 days'
      where item_id = 'f3000000-0000-4000-8000-000000000001';
    $$
    ),
    '["balance_vs_movements"]'::jsonb,
    '[8h-check1b] last_occurred_at behind the latest movement triggers ONLY balance_vs_movements'
  );

-- Check 2c (round 8h): a pair that no event touched must be the empty inactive row
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      alter table app.deficit_settlements drop constraint deficit_settlements_state_chk;
      insert into app.deficit_settlements (
        item_id, deficit_piece_id, inflow_piece_id, settlement_kind,
        settled_qty, provisional_value, inflow_value, event_no
      )
      select p.item_id, p.deficit_piece_id, k.id, 'inactive', 0, 1.00, 0, 0
      from app.deficit_settlements p
      join app.accounting_piece_keys k
        on k.item_id = p.item_id and k.id not in (p.deficit_piece_id, p.inflow_piece_id)
      where not exists (
        select 1 from app.deficit_settlements q
        where q.deficit_piece_id = p.deficit_piece_id and q.inflow_piece_id = k.id
      )
      order by p.id, k.id
      limit 1;
      set local session_replication_role = origin;
    $$
    ),
    '["settlement_pairs_vs_events"]'::jsonb,
    '[8h-check2c] event_no 0 pair with a value triggers ONLY settlement_pairs_vs_events'
  );

-- Check 3: settlement_effects_conservation (A = B + C)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      do $inner$
      declare
        v_sid bigint;
        v_ev integer;
      begin
        select id, event_no into strict v_sid, v_ev
        from app.deficit_settlements
        where settlement_kind = 'fifo' and settled_qty > 0
        order by id
        limit 1;

        update app.deficit_settlements
        set inflow_value = inflow_value + 1.00
        where id = v_sid;

        update app.deficit_settlement_events
        set new_inflow_value = new_inflow_value + 1.00
        where settlement_id = v_sid and event_no = v_ev;
      end;
      $inner$;
      set local session_replication_role = origin;
    $$
    ),
    '["settlement_effects_conservation"]'::jsonb,
    '[F3-check3] broken A = B + C triggers ONLY settlement_effects_conservation'
  );

-- Check 4a: dependent_heads_vs_classes (cap_allocation mismatch)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.dependent_operation_heads
      set
        cap_allocation = cap_allocation + 1.00,
        certified_held_effect = certified_held_effect + 1.00
      where id = (select min(id) from app.dependent_operation_heads where operation_kind = 'return');
    $$
    ),
    '["dependent_heads_vs_classes"]'::jsonb,
    '[F3-check4a] cap_allocation mismatch triggers ONLY dependent_heads_vs_classes'
  );

-- Check 4b: dependent_heads_vs_classes (H != F + K)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      alter table app.dependent_operation_heads drop constraint dependent_operation_heads_kind_chk;
      update app.dependent_operation_heads
      set certified_held_effect = certified_held_effect + 1.00
      where id = (select min(id) from app.dependent_operation_heads where operation_kind = 'return');
    $$
    ),
    '["dependent_heads_vs_classes"]'::jsonb,
    '[F3-check4b] certified_held_effect != F + K triggers ONLY dependent_heads_vs_classes'
  );

-- Check 5: recognized_class_amounts_vs_postings
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      do $inner$
      declare
        v_row app.recognized_class_amounts;
      begin
        select * into strict v_row
        from app.recognized_class_amounts
        where source_kind in ('order', 'waste')
        order by id
        limit 1;

        update app.recognized_class_amounts
        set amount = amount + 1.00
        where id = v_row.id;

        update app.recognized_contribution
        set amount = amount + 1.00
        where source_kind = v_row.source_kind
          and source_id = v_row.source_id
          and item_id = v_row.item_id
          and bucket = v_row.bucket;
      end;
      $inner$;
    $$
    ),
    '["recognized_class_amounts_vs_postings"]'::jsonb,
    '[F3-check5] corrupt recognized_class_amounts triggers ONLY recognized_class_amounts_vs_postings'
  );

-- Check 6: reversal_splits_vs_reversals
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      update app.reversal_settlement_splits
      set quantity = quantity + 1
      where reversal_movement_id = (select min(reversal_movement_id) from app.reversal_settlement_splits)
        and split_kind = 'base';
      set local session_replication_role = origin;
    $$
    ),
    '["reversal_splits_vs_reversals"]'::jsonb,
    '[F3-check6] corrupt reversal split triggers ONLY reversal_splits_vs_reversals'
  );

-- Check 7a: open_deficit_queue_vs_provisional (queue missing row)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      delete from app.open_deficit_queue
      where piece_id = (select min(piece_id) from app.open_deficit_queue);
    $$
    ),
    '["open_deficit_queue_vs_provisional"]'::jsonb,
    '[F3-check7a] missing open_deficit_queue row triggers ONLY open_deficit_queue_vs_provisional'
  );

-- Check 7b: open_deficit_queue_vs_provisional (both diverge from uncovered qty)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      do $inner$
      declare
        v_q app.open_deficit_queue;
        v_mid bigint;
      begin
        select * into strict v_q from app.open_deficit_queue order by piece_id limit 1;
        select movement_id into strict v_mid from app.accounting_piece_keys where id = v_q.piece_id;
        update app.open_deficit_queue set qty_uncovered = qty_uncovered + 1 where piece_id = v_q.piece_id;
        update app.provisional_deficits set qty_uncovered = qty_uncovered + 1 where movement_id = v_mid;
      end;
      $inner$;
    $$
    ),
    '["open_deficit_queue_vs_provisional"]'::jsonb,
    '[F3-check7b] uncovered qty mismatch triggers ONLY open_deficit_queue_vs_provisional'
  );

-- Check 8a: movement_and_source_heads_vs_postings (movement_value_heads)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.movement_value_heads
      set base_total = base_total + 1.00
      where piece_id = (select min(piece_id) from app.movement_value_heads);
    $$
    ),
    '["movement_and_source_heads_vs_postings"]'::jsonb,
    '[F3-check8a] corrupt movement_value_heads triggers ONLY movement_and_source_heads_vs_postings'
  );

-- Check 8b: movement_and_source_heads_vs_postings (source head / recognized_contribution)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.recognized_contribution
      set amount = amount + 1.00
      where ctid = (
        select ctid from app.recognized_contribution
        where source_kind in ('order', 'waste')
        order by source_kind, source_id, item_id, bucket
        limit 1
      );
    $$
    ),
    '["movement_and_source_heads_vs_postings"]'::jsonb,
    '[F3-check8b] corrupt recognized_contribution triggers ONLY movement_and_source_heads_vs_postings'
  );

-- Check 8c (round 8h): recognized_contribution.quantity of a source. The amount stays right.
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.recognized_contribution
      set quantity = quantity * 2
      where ctid = (
        select ctid from app.recognized_contribution
        where source_kind = 'order' and quantity > 0
        order by source_kind, source_id, item_id, bucket
        limit 1
      );
    $$
    ),
    '["movement_and_source_heads_vs_postings"]'::jsonb,
    '[8h-check8c] doubled recognized_contribution.quantity of an order triggers ONLY movement_and_source_heads_vs_postings'
  );

select
  is (
    pg_temp.corrupt_and_audit (
      $$
      update app.recognized_contribution
      set quantity = quantity / 2
      where ctid = (
        select ctid from app.recognized_contribution
        where source_kind = 'waste' and quantity > 0
        order by source_kind, source_id, item_id, bucket
        limit 1
      );
    $$
    ),
    '["movement_and_source_heads_vs_postings"]'::jsonb,
    '[8h-check8c] halved recognized_contribution.quantity of a waste document triggers ONLY movement_and_source_heads_vs_postings'
  );

-- A negative bucket that keeps the sum: one bucket gives a unit to a second, empty bucket.
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      do $inner$
      declare
        v_rc app.recognized_contribution;
      begin
        select * into strict v_rc
        from app.recognized_contribution
        where source_kind = 'order' and quantity > 0
        order by source_kind, source_id, item_id, bucket
        limit 1;

        update app.recognized_contribution
        set quantity = quantity + 1
        where source_kind = v_rc.source_kind and source_id = v_rc.source_id
          and item_id = v_rc.item_id and bucket = v_rc.bucket;

        insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
        values (v_rc.source_kind, v_rc.source_id, v_rc.item_id,
          case when v_rc.bucket = 'count' then 'waste' else 'count' end, -1, 0);
      end;
      $inner$;
    $$
    ),
    '["movement_and_source_heads_vs_postings"]'::jsonb,
    '[8h-check8c] a negative quantity bucket with a right sum triggers ONLY movement_and_source_heads_vs_postings'
  );

-- Check 9a: pieces_and_legacy_rows (missing piece on quantity movement)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      insert into app.stock_movements (
        batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
      ) values (
        gen_random_uuid (), 'f3000000-0000-4000-8000-000000000003', 'purchase',
        '2026-12-26 12:00:00+00', 1, 0, 0, false
      );
      update app.item_balances
      set on_hand_qty = on_hand_qty + 1,
        avg_cost = case
          when on_hand_qty + 1 > 0 and on_hand_value >= 0
            then round(on_hand_value / (on_hand_qty + 1), 6)
          else avg_cost
        end,
        last_occurred_at = greatest(last_occurred_at, '2026-12-26 12:00:00+00')
      where item_id = 'f3000000-0000-4000-8000-000000000003';
      set local session_replication_role = origin;
    $$
    ),
    '["pieces_and_legacy_rows"]'::jsonb,
    '[F3-check9a] movement without piece triggers ONLY pieces_and_legacy_rows'
  );

-- Check 9b: pieces_and_legacy_rows (legacy certification row present)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      insert into app.legacy_certification_groups (
        item_id, group_kind, certified_qty, certified_value
      ) values (
        'f3000000-0000-4000-8000-000000000003', 'live', 0, 0
      );
    $$
    ),
    '["pieces_and_legacy_rows"]'::jsonb,
    '[F3-check9b] legacy_certification_groups row triggers ONLY pieces_and_legacy_rows'
  );

-- Check 10a: usable_checkpoints (digest mismatch)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      update app.replay_checkpoints
      set digest = repeat('0', 32)
      where id = (
        select min(cp.id)
        from app.replay_checkpoints cp
        where not exists (select 1 from app.replay_checkpoint_invalidations i where i.checkpoint_id = cp.id)
      );
      set local session_replication_role = origin;
    $$
    ),
    '["usable_checkpoints"]'::jsonb,
    '[F3-check10a] bad checkpoint digest triggers ONLY usable_checkpoints'
  );

-- Check 10b: usable_checkpoints (later movement at or before cut with recomputed matching digest)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      do $inner$
      declare
        v_cp app.replay_checkpoints;
        v_earlier_id bigint;
        v_digest text;
      begin
        select cp.* into strict v_cp
        from app.replay_checkpoints cp
        where not exists (select 1 from app.replay_checkpoint_invalidations i where i.checkpoint_id = cp.id)
          and exists (
            select 1
            from app.stock_movements sm
            where sm.item_id = cp.item_id
              and sm.movement_type <> 'cost_adjustment'
              and sm.id < cp.max_movement_id
              and sm.occurred_at <= cp.cut_occurred_at
          )
        order by cp.id
        limit 1;

        select min(sm.id) into strict v_earlier_id
        from app.stock_movements sm
        where sm.item_id = v_cp.item_id
          and sm.movement_type <> 'cost_adjustment'
          and sm.id < v_cp.max_movement_id
          and sm.occurred_at <= v_cp.cut_occurred_at;

        v_digest := pg_catalog.md5(
          v_cp.item_id::text
          || '|' || pg_catalog.to_char(v_cp.cut_occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
          || '|' || v_earlier_id::text
          || '|' || coalesce(v_cp.anchor_count, 0)::text
          || '|' || v_cp.on_hand_qty::text
          || '|' || v_cp.on_hand_value::text
          || '|' || v_cp.avg_cost::text
          || '|' || coalesce(v_cp.cost_known, false)::text
          || '|' || coalesce(v_cp.has_uncovered_deficit, false)::text
          || '|' || coalesce(
            (
              select pg_catalog.string_agg(
                d.movement_id::text || ':' || d.qty_uncovered::text || ':' || d.value_uncovered::text
                  || ':' || d.provisional_unit_cost::text
                  || ':' || pg_catalog.to_char(d.occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
                  || ':' || d.ord_class::text || ':' || d.event_position::text || ':' || d.piece_position::text,
                ','
                order by d.occurred_at, d.ord_class, d.event_position, d.piece_position, d.movement_id
              )
              from app.replay_checkpoint_deficits d
              where d.checkpoint_id = v_cp.id and (d.qty_uncovered > 0 or d.value_uncovered <> 0)
            ),
            ''
          )
        );

        update app.replay_checkpoints
        set max_movement_id = v_earlier_id, digest = v_digest
        where id = v_cp.id;
      end;
      $inner$;
      set local session_replication_role = origin;
    $$
    ),
    '["usable_checkpoints"]'::jsonb,
    '[F3-check10b] later movement at or before cut triggers ONLY usable_checkpoints'
  );

-- Check 10c: usable_checkpoints (anchor count mismatch with recomputed matching digest)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      set local session_replication_role = replica;
      do $inner$
      declare
        v_cp app.replay_checkpoints;
        v_new_anchors bigint;
        v_digest text;
      begin
        select cp.* into strict v_cp
        from app.replay_checkpoints cp
        where not exists (select 1 from app.replay_checkpoint_invalidations i where i.checkpoint_id = cp.id)
        order by cp.id
        limit 1;

        v_new_anchors := v_cp.anchor_count + 1;
        v_digest := pg_catalog.md5(
          v_cp.item_id::text
          || '|' || pg_catalog.to_char(v_cp.cut_occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
          || '|' || v_cp.max_movement_id::text
          || '|' || v_new_anchors::text
          || '|' || v_cp.on_hand_qty::text
          || '|' || v_cp.on_hand_value::text
          || '|' || v_cp.avg_cost::text
          || '|' || coalesce(v_cp.cost_known, false)::text
          || '|' || coalesce(v_cp.has_uncovered_deficit, false)::text
          || '|' || coalesce(
            (
              select pg_catalog.string_agg(
                d.movement_id::text || ':' || d.qty_uncovered::text || ':' || d.value_uncovered::text
                  || ':' || d.provisional_unit_cost::text
                  || ':' || pg_catalog.to_char(d.occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
                  || ':' || d.ord_class::text || ':' || d.event_position::text || ':' || d.piece_position::text,
                ','
                order by d.occurred_at, d.ord_class, d.event_position, d.piece_position, d.movement_id
              )
              from app.replay_checkpoint_deficits d
              where d.checkpoint_id = v_cp.id and (d.qty_uncovered > 0 or d.value_uncovered <> 0)
            ),
            ''
          )
        );

        update app.replay_checkpoints
        set anchor_count = v_new_anchors, digest = v_digest
        where id = v_cp.id;
      end;
      $inner$;
      set local session_replication_role = origin;
    $$
    ),
    '["usable_checkpoints"]'::jsonb,
    '[F3-check10c] anchor count mismatch at or before cut triggers ONLY usable_checkpoints'
  );

-- Check 11: sequences_ahead_of_tables (restore sequence explicitly because setval is non-transactional)
create function pg_temp.corrupt_seq_and_audit () returns jsonb language plpgsql as $$
declare
  v_seq text := pg_get_serial_sequence('app.accounting_runs', 'id');
  v_orig bigint;
  v_max bigint;
  v_res jsonb;
begin
  select last_value into v_orig from app.accounting_runs_id_seq;
  select max(id) into v_max from app.accounting_runs;
  perform setval(v_seq, v_max - 1, true);
  v_res := pg_temp.audit_checks ();
  perform setval(v_seq, greatest(v_orig, v_max), true);
  return v_res;
end;
$$;

select
  is (
    pg_temp.corrupt_seq_and_audit (),
    '["sequences_ahead_of_tables"]'::jsonb,
    '[F3-check11] sequence behind table triggers ONLY sequences_ahead_of_tables'
  );

-- Check 12a: accrual_versions_state (span-owned row left uncommitted & unvoided)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      insert into app.accounting_accrual_versions (
        span_id, window_start, source_kind, source_id, item_id, recognized_qty, recognized_value
      ) values (
        999001, app.restatement_window_start (), 'order', 'ord-f3-1',
        'f3000000-0000-4000-8000-000000000001', 0, 0
      );
    $$
    ),
    '["accrual_versions_state"]'::jsonb,
    '[F3-check12a] dangling span accrual version triggers ONLY accrual_versions_state'
  );

-- Check 12b: accrual_versions_state (row both committed and voided)
select
  is (
    pg_temp.corrupt_and_audit (
      $$
      insert into app.accounting_accrual_versions (
        span_id, window_start, source_kind, source_id, item_id, recognized_qty, recognized_value,
        committed_at, voided_at
      ) values (
        null, app.restatement_window_start (), 'order', 'ord-f3-1',
        'f3000000-0000-4000-8000-000000000001', 0, 0,
        clock_timestamp (), clock_timestamp ()
      );
    $$
    ),
    '["accrual_versions_state"]'::jsonb,
    '[F3-check12b] both committed and voided accrual version triggers ONLY accrual_versions_state'
  );

select
  *
from
  finish ();

rollback;
