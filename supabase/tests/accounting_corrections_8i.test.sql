-- PR 63 round 8i: regression tests for findings 1, 2, 3 and 5.
-- Synthetic ids and values only. Ordered chronologically so clock/watermark
-- moves forward monotonically without rolling back pgTAP assertions.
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
    'e9000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8i@theshark.test',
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
  ('e9000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"e9000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

create function pg_temp.pin_time (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, true);
$$;

create function pg_temp.audit_rows () returns jsonb language sql as $$
  select coalesce(
    jsonb_agg(
      a.check_name || ': ' || a.subject || ' expected ' || a.expected || ' found ' || a.found
      order by a.check_name, a.subject
    ),
    '[]'::jsonb
  )
  from app.audit_accounting_state () a;
$$;

create function pg_temp.audit_checks () returns jsonb language sql as $$
  select coalesce(
    jsonb_agg(distinct a.check_name order by a.check_name),
    '[]'::jsonb
  )
  from app.audit_accounting_state () a;
$$;

create function pg_temp.sync_pos (
  p_shifts jsonb,
  p_orders jsonb,
  p_scope jsonb default null
) returns bigint language plpgsql as $$
declare
  v_run_id bigint;
begin
  v_run_id := app.start_pos_sync_run (
    case
      when p_scope is not null then 'window35'
      else 'recent'
    end
  );
  perform app.ingest_pos_batch (v_run_id, p_shifts, p_orders, p_scope);
  perform app.finish_pos_sync_run (v_run_id, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set
    started_at = greatest(
      r.started_at,
      clock_timestamp(),
      coalesce(
        (select max(cr.prepared_at) from app.stock_count_requests cr),
        r.started_at
      ) + interval '1 second',
      coalesce(
        (select max(s.close_recorded_at) from app.pos_shifts s),
        r.started_at
      ) + interval '1 second'
    ),
    finished_at = greatest(
      r.finished_at,
      clock_timestamp(),
      coalesce(
        (select max(cr.prepared_at) from app.stock_count_requests cr),
        r.finished_at
      ) + interval '1 second',
      coalesce(
        (select max(s.close_recorded_at) from app.pos_shifts s),
        r.finished_at
      ) + interval '1 second'
    )
  where
    r.id = v_run_id;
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
    if exists (
      select 1 from app.accounting_rederive_spans where completed_at is null
    ) then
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
  p_qty_per_basis text default '2'
) returns void language plpgsql as $$
declare
  v_tok text;
  v_change_id bigint;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb)
  returning id into v_change_id;

  if not exists (
    select 1
    from app.item_loss_versions
    where item_id = p_stock_item_id
      and superseded_change_id is null
  ) then
    insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
    values ('2000-01-01 00:00:00+00', v_change_id, p_stock_item_id, 0);
  end if;

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (
    gen_random_uuid (),
    p_pos_item_id,
    '["none"]'::jsonb,
    '2026-01-01 00:00:00+00',
    null,
    'none_expected',
    v_tok,
    '8i'
  );

  v_tok := app.packaging_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (
    gen_random_uuid (),
    p_pos_item_id,
    '["none"]'::jsonb,
    '2026-01-01 00:00:00+00',
    null,
    '{"none": true}'::jsonb,
    v_tok,
    '8i'
  );

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (),
    p_pos_item_id,
    '["none"]'::jsonb,
    '2026-01-01 00:00:00+00',
    null,
    jsonb_build_object(
      'stock_item_id', p_stock_item_id::text,
      'quantity_per_basis', p_qty_per_basis,
      'unit', 'kg'
    ),
    v_tok,
    '8i'
  );

  if jsonb_array_length(
    coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)
  ) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (
      gen_random_uuid (),
      'hall',
      '2026-01-01 00:00:00+00',
      null,
      '{"none": true}'::jsonb,
      v_tok,
      '8i'
    );
  end if;
end;
$$;

create function pg_temp.buy (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_paid numeric
) returns void language sql as $$
  select app.record_purchase (
    jsonb_build_object(
      'request_id', gen_random_uuid (),
      'purchased_at', p_at,
      'lines', jsonb_build_array(
        jsonb_build_object(
          'item_id', p_item,
          'quantity', p_qty::text,
          'unit', 'kg',
          'amount_paid', p_paid::text,
          'expected_base_unit', 'kg',
          'expected_factor', '1'
        )
      )
    )
  );
$$;

create function pg_temp.waste_one (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_reason text default 'spoilage',
  p_pred bigint default null,
  p_expl text default null
) returns bigint language sql as $$
  select (
    app.record_waste (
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
          'lines', jsonb_build_array(
            jsonb_build_object(
              'item_id', p_item,
              'quantity', p_qty::text,
              'unit', 'kg'
            )
          )
        )
      end
    ) ->> 'document_id'
  )::bigint;
$$;

create function pg_temp.bal (p_item uuid) returns jsonb language sql as $$
  select jsonb_build_array(
    ib.on_hand_qty,
    ib.on_hand_value,
    ib.avg_cost,
    ib.has_uncovered_deficit
  )
  from app.item_balances ib
  where ib.item_id = p_item;
$$;

create function pg_temp.forced_replay_noop (p_item uuid) returns boolean language plpgsql as $$
declare
  v_before_mov bigint;
  v_before_ev bigint;
  v_before_bal jsonb;
  v_after_mov bigint;
  v_after_ev bigint;
  v_after_bal jsonb;
begin
  select count(*) into v_before_mov from app.stock_movements where item_id = p_item;
  select count(*) into v_before_ev from app.deficit_settlement_events e
    join app.deficit_settlements s on s.id = e.settlement_id
    where s.item_id = p_item;
  v_before_bal := pg_temp.bal (p_item);

  insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
  select cp.id, '8i_forced_full'
  from app.replay_checkpoints cp
  where cp.item_id = p_item
    and not exists (
      select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id
    );

  perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);

  select count(*) into v_after_mov from app.stock_movements where item_id = p_item;
  select count(*) into v_after_ev from app.deficit_settlement_events e
    join app.deficit_settlements s on s.id = e.settlement_id
    where s.item_id = p_item;
  v_after_bal := pg_temp.bal (p_item);

  return v_before_mov = v_after_mov
    and v_before_ev = v_after_ev
    and v_before_bal = v_after_bal;
end;
$$;

create function pg_temp.order_doc (
  p_id text,
  p_no integer,
  p_shift text,
  p_pos_item text,
  p_status text,
  p_at text,
  p_qty integer,
  p_revision integer,
  p_upd text
) returns jsonb language sql as $$
  select jsonb_build_object(
    'id', p_id,
    'order_number', p_no,
    'shift_id', p_shift,
    'status', p_status,
    'order_type', 'hall',
    'payment_type', 'cash',
    'ordered_at', p_at,
    'subtotal', p_qty * 100,
    'discount', 0,
    'tax', 0,
    'service_tax', 0,
    'delivery_fee', 0,
    'total', p_qty * 100,
    'financial_revision', p_revision,
    'last_financial_operation_key', 'op-' || p_id || '-' || p_revision,
    'pos_update_time', p_upd,
    'content_hash', repeat(substr(md5(p_id || p_revision::text || p_at || p_status), 1, 2), 32),
    'lines', jsonb_build_array(
      jsonb_build_object(
        'line_id', 'l-' || p_id,
        'item_id', p_pos_item,
        'item_name', p_pos_item,
        'size_name', null,
        'quantity', p_qty,
        'unit_price', 100,
        'line_total', p_qty * 100,
        'options', '[]'::jsonb
      )
    )
  );
$$;

-- Dedicated items for each scenario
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
    'e9000000-0000-4000-8000-000000000001',
    '8i-f1-buy',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000011',
    '8i-f1-void',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000002',
    '8i-f1-posres',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000003',
    '8i-f1-round',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000004',
    '8i-f2-order',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000005',
    '8i-f2-zero-ord',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000006',
    '8i-f2-zero-wst',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000007',
    '8i-f3-a',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000008',
    '8i-f3-b',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000017',
    '8i-f3-ca',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000018',
    '8i-f3-cb',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-000000000009',
    '8i-f5-cnt',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    'e9000000-0000-4000-8000-00000000000a',
    '8i-f1-auth',
    'seafood',
    'kg',
    'daily',
    0
  );

select
  pg_temp.map_item (
    'pos-8i-f2',
    'e9000000-0000-4000-8000-000000000004',
    '2'
  );

select
  pg_temp.map_item (
    'pos-8i-f2z',
    'e9000000-0000-4000-8000-000000000005',
    '2'
  );

select
  pg_temp.map_item (
    'pos-8i-auth',
    'e9000000-0000-4000-8000-00000000000a',
    '1'
  );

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
              'e9000000-0000-4000-8000-000000000001',
              '0',
              '100'
            ),
            (
              'e9000000-0000-4000-8000-000000000011',
              '0',
              '100'
            ),
            ('e9000000-0000-4000-8000-000000000002', '0', '10'),
            ('e9000000-0000-4000-8000-000000000003', '0', '10'),
            (
              'e9000000-0000-4000-8000-000000000004',
              '20',
              '100'
            ),
            ('e9000000-0000-4000-8000-000000000005', '20', '0'),
            ('e9000000-0000-4000-8000-000000000006', '20', '0'),
            (
              'e9000000-0000-4000-8000-000000000007',
              '50',
              '10'
            ),
            (
              'e9000000-0000-4000-8000-000000000008',
              '50',
              '20'
            ),
            (
              'e9000000-0000-4000-8000-000000000017',
              '50',
              '10'
            ),
            (
              'e9000000-0000-4000-8000-000000000018',
              '50',
              '20'
            ),
            ('e9000000-0000-4000-8000-000000000009', '0', '10'),
            (
              'e9000000-0000-4000-8000-00000000000a',
              '0',
              '100'
            )
        ) as v (id, qty, cost)
    ),
    'e9000000-0000-4000-8000-000000000101'
  );

select
  app.activate_inventory (
    'e9000000-0000-4000-8000-000000000102',
    app.opening_manifest_token (),
    array[
      'e9000000-0000-4000-8000-000000000001',
      'e9000000-0000-4000-8000-000000000011',
      'e9000000-0000-4000-8000-000000000002',
      'e9000000-0000-4000-8000-000000000003',
      'e9000000-0000-4000-8000-000000000009',
      'e9000000-0000-4000-8000-00000000000a'
    ]::uuid[]
  );

create temp table t_docs (label text primary key, id bigint) on
commit
drop;

create temp table t_checks (label text primary key, val jsonb) on
commit
drop;

-- ============================================================================
-- PHASE 1 (Day 5: 2026-11-15) — in-window scenarios & Day-1 setup for closed tests
-- ============================================================================
-- [8i-1c] Outflow piaster rounding keeps avg = round(val / qty, 6)
select
  pg_temp.buy (
    'e9000000-0000-4000-8000-000000000003',
    '2026-11-11T09:00:00Z',
    3,
    10
  );

select
  pg_temp.waste_one (
    'e9000000-0000-4000-8000-000000000003',
    '2026-11-11T10:00:00Z',
    1
  );

select
  is (
    pg_temp.bal ('e9000000-0000-4000-8000-000000000003'),
    '[2,6.67,3.335,false]'::jsonb,
    '[8i-1c] V2: after 3/10.00 minus 1/3.33, balance is 2/6.67 with avg 3.335000'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[8i-1c] audit empty after outflow rounding'
  );

select
  ok (
    pg_temp.forced_replay_noop ('e9000000-0000-4000-8000-000000000003'),
    '[8i-1c] forced full replay preserves 2/6.67/3.335'
  );

-- [8i-1d] Audit checks for V1 & V2 (corrupt inside subtransactions that roll back)
do $$
declare
  v_chk jsonb;
begin
  begin
    update app.item_balances
    set avg_cost = 3.000000
    where item_id = 'e9000000-0000-4000-8000-000000000003';
    v_chk := pg_temp.audit_checks ();
    raise exception 'rb' using detail = v_chk::text;
  exception when others then
    if sqlerrm = 'rb' then
      insert into t_checks values ('v2_avg', v_chk);
    else
      raise;
    end if;
  end;

  begin
    perform pg_temp.waste_one ('e9000000-0000-4000-8000-000000000003', '2026-11-11T11:00:00Z', 2);
    alter table app.stock_movements disable trigger user;
    update app.stock_movements
    set total_cost = total_cost - 5
    where item_id = 'e9000000-0000-4000-8000-000000000003'
      and movement_type = 'purchase';
    alter table app.stock_movements enable trigger user;
    update app.item_balances
    set on_hand_value = -5
    where item_id = 'e9000000-0000-4000-8000-000000000003';
    v_chk := pg_temp.audit_checks ();
    raise exception 'rb' using detail = v_chk::text;
  exception when others then
    if sqlerrm = 'rb' then
      insert into t_checks values ('v1_neg', v_chk);
    else
      raise;
    end if;
  end;
end;
$$;

select
  is (
    (
      select
        val
      from
        t_checks
      where
        label = 'v2_avg'
    ),
    '["balance_vs_movements"]'::jsonb,
    '[8i-1d] V2 avg_cost mismatch triggers ONLY balance_vs_movements'
  );

select
  ok (
    (
      select
        val
      from
        t_checks
      where
        label = 'v1_neg'
    ) ? 'balance_vs_movements',
    '[8i-1d] V1 catches 0/-5 with no open deficit even when movement sum == balance'
  );

-- [8i-2a] Finding 2: repeated preparation changes + time correction
do $$
declare
  v_shift jsonb := jsonb_build_array(
    jsonb_build_object(
      'id', 'shift-8i-f2',
      'opened_at', '2026-11-11T08:00:00Z',
      'closed_at', '2026-11-11T22:00:00Z',
      'is_active', false,
      'pos_update_time', '2026-11-11T22:00:00Z',
      'transactions', '[]'::jsonb
    )
  );
begin
  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2', 5001, 'shift-8i-f2', 'pos-8i-f2', 'complete', '2026-11-11T08:30:00Z', 5, 1, '2026-11-11T11:00:00Z')), null);
  perform pg_temp.drain_accounting ();

  -- The cancellation is stored first with the quantity unchanged: that is the paired
  -- reclassification. A change of class together with a quantity replaces the lines
  -- and would make no head at all.
  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2', 5001, 'shift-8i-f2', 'pos-8i-f2', 'canceled', '2026-11-11T08:30:00Z', 5, 2, '2026-11-11T11:30:00Z')), null);
  perform pg_temp.drain_accounting ();

  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2', 5001, 'shift-8i-f2', 'pos-8i-f2', 'canceled', '2026-11-11T08:30:00Z', 4, 3, '2026-11-11T12:00:00Z')), null);
  perform pg_temp.drain_accounting ();

  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2', 5001, 'shift-8i-f2', 'pos-8i-f2', 'canceled', '2026-11-11T08:30:00Z', 3, 4, '2026-11-11T13:00:00Z')), null);
  perform pg_temp.drain_accounting ();

  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2', 5001, 'shift-8i-f2', 'pos-8i-f2', 'canceled', '2026-11-11T09:30:00Z', 2, 5, '2026-11-11T14:00:00Z')), null);
  perform pg_temp.drain_accounting ();
end;
$$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(c.bucket, c.quantity, c.amount)
          order by
            c.bucket
        )
      from
        app.recognized_contribution c
      where
        c.source_kind = 'order'
        and c.source_id = 'ord-8i-f2'
    ),
    '[["cogs",0,0],["waste",4,400]]'::jsonb,
    '[8i-2a] repeated canceled reductions + time correction end at cogs 0/0, waste 4/400'
  );

select
  is (
    (
      select
        count(*)::integer
      from
        app.dependent_operation_heads h
      where
        h.source_kind = 'order'
        and h.source_id = 'ord-8i-f2'
        and h.operation_kind = 'reclassification'
    ),
    1,
    '[8i-2a] only one reclassification head was created (no bogus second reclass)'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[8i-2a] audit empty after repeated preparation changes and time correction'
  );

-- [8i-2b] Finding 2: real reclassification of zero-price order units
do $$
declare
  v_shift jsonb := jsonb_build_array(
    jsonb_build_object(
      'id', 'shift-8i-f2z',
      'opened_at', '2026-11-11T08:00:00Z',
      'closed_at', '2026-11-11T22:00:00Z',
      'is_active', false,
      'pos_update_time', '2026-11-11T22:00:00Z',
      'transactions', '[]'::jsonb
    )
  );
begin
  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2z', 5002, 'shift-8i-f2z', 'pos-8i-f2z', 'complete', '2026-11-11T08:30:00Z', 5, 1, '2026-11-11T11:00:00Z')), null);
  perform pg_temp.drain_accounting ();

  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2z', 5002, 'shift-8i-f2z', 'pos-8i-f2z', 'canceled', '2026-11-11T08:30:00Z', 4, 2, '2026-11-11T12:00:00Z')), null);
  perform pg_temp.drain_accounting ();
end;
$$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(c.bucket, c.quantity, c.amount)
          order by
            c.bucket
        )
      from
        app.recognized_contribution c
      where
        c.source_kind = 'order'
        and c.source_id = 'ord-8i-f2z'
    ),
    '[["cogs",0,0],["waste",8,0]]'::jsonb,
    '[8i-2b] zero-price order genuinely reclassifies cogs -> waste (0 -> 8)'
  );

do $$
declare
  v_shift jsonb := jsonb_build_array(
    jsonb_build_object(
      'id', 'shift-8i-f2z',
      'opened_at', '2026-11-11T08:00:00Z',
      'closed_at', '2026-11-11T22:00:00Z',
      'is_active', false,
      'pos_update_time', '2026-11-11T22:00:00Z',
      'transactions', '[]'::jsonb
    )
  );
begin
  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2z', 5002, 'shift-8i-f2z', 'pos-8i-f2z', 'canceled', '2026-11-11T08:30:00Z', 3, 3, '2026-11-11T13:00:00Z')), null);
  perform pg_temp.drain_accounting ();

  perform pg_temp.sync_pos (v_shift, jsonb_build_array(pg_temp.order_doc ('ord-8i-f2z', 5002, 'shift-8i-f2z', 'pos-8i-f2z', 'canceled', '2026-11-11T09:30:00Z', 2, 4, '2026-11-11T14:00:00Z')), null);
  perform pg_temp.drain_accounting ();
end;
$$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(c.bucket, c.quantity, c.amount)
          order by
            c.bucket
        )
      from
        app.recognized_contribution c
      where
        c.source_kind = 'order'
        and c.source_id = 'ord-8i-f2z'
    ),
    '[["cogs",0,0],["waste",4,0]]'::jsonb,
    '[8i-2b] zero-price order repeated reductions + time change end at cogs 0, waste 4'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[8i-2b] audit empty for zero-price order reclassification'
  );

-- [8i-3a] Finding 3: in-window waste corrections (all 5 variants + follow-up void)
do $$
declare
  v_a uuid := 'e9000000-0000-4000-8000-000000000007';
  v_b uuid := 'e9000000-0000-4000-8000-000000000008';
  v_d1 bigint;
  v_d2 bigint;
  v_lines_ab jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_a, 'quantity', '2', 'unit', 'kg'),
    jsonb_build_object('item_id', v_b, 'quantity', '1', 'unit', 'kg')
  );
  v_lines_a jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_a, 'quantity', '2', 'unit', 'kg')
  );
  v_lines_a3 jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_a, 'quantity', '3', 'unit', 'kg')
  );
begin
  create temp table t_3a_results (
    label text primary key,
    is_void boolean,
    has_batch boolean,
    has_retire boolean,
    post_void_a numeric,
    post_void_b numeric
  ) on commit drop;

  -- Variant 1: remove a line (keep A=2, drop B)
  begin
    v_d1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:00:00Z', 'reason_code', 'spoilage', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    v_d2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d1::text, 'occurred_at', '2026-11-11T12:00:00Z', 'reason_code', 'spoilage', 'explanation', 'drop b', 'lines', v_lines_a)) ->> 'document_id')::bigint;
    perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d2::text, 'lines', '[]'::jsonb));
    insert into t_3a_results
    select 'remove_line', d.is_void, d.batch_id is not null, d.retire_batch_id is not null,
      (select on_hand_qty from app.item_balances where item_id = v_a),
      (select on_hand_qty from app.item_balances where item_id = v_b)
    from app.waste_documents d where d.id = v_d2;
  exception when others then
    insert into t_3a_results values ('remove_line', null, null, null, -1, -1);
  end;

  -- Variant 2: remove a line and change another (A=3, drop B)
  begin
    v_d1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:10:00Z', 'reason_code', 'spoilage', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    v_d2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d1::text, 'occurred_at', '2026-11-11T12:10:00Z', 'reason_code', 'spoilage', 'lines', v_lines_a3)) ->> 'document_id')::bigint;
    perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d2::text, 'lines', '[]'::jsonb));
    insert into t_3a_results
    select 'remove_and_change', d.is_void, d.batch_id is not null, d.retire_batch_id is not null,
      (select on_hand_qty from app.item_balances where item_id = v_a),
      (select on_hand_qty from app.item_balances where item_id = v_b)
    from app.waste_documents d where d.id = v_d2;
  exception when others then
    insert into t_3a_results values ('remove_and_change', null, null, null, -1, -1);
  end;

  -- Variant 3: explanation only
  begin
    v_d1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:20:00Z', 'reason_code', 'spoilage', 'explanation', 'old', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    v_d2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d1::text, 'occurred_at', '2026-11-11T12:20:00Z', 'reason_code', 'spoilage', 'explanation', 'new text', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d2::text, 'lines', '[]'::jsonb));
    insert into t_3a_results
    select 'explanation_only', d.is_void, d.batch_id is not null, d.retire_batch_id is not null,
      (select on_hand_qty from app.item_balances where item_id = v_a),
      (select on_hand_qty from app.item_balances where item_id = v_b)
    from app.waste_documents d where d.id = v_d2;
  exception when others then
    insert into t_3a_results values ('explanation_only', null, null, null, -1, -1);
  end;

  -- Variant 4: reason only
  begin
    v_d1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:30:00Z', 'reason_code', 'spoilage', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    v_d2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d1::text, 'occurred_at', '2026-11-11T12:30:00Z', 'reason_code', 'other', 'explanation', 'reason flip', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d2::text, 'lines', '[]'::jsonb));
    insert into t_3a_results
    select 'reason_only', d.is_void, d.batch_id is not null, d.retire_batch_id is not null,
      (select on_hand_qty from app.item_balances where item_id = v_a),
      (select on_hand_qty from app.item_balances where item_id = v_b)
    from app.waste_documents d where d.id = v_d2;
  exception when others then
    insert into t_3a_results values ('reason_only', null, null, null, -1, -1);
  end;

  -- Variant 5: change nothing
  begin
    v_d1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:40:00Z', 'reason_code', 'spoilage', 'explanation', 'same', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    v_d2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d1::text, 'occurred_at', '2026-11-11T12:40:00Z', 'reason_code', 'spoilage', 'explanation', 'same', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
    perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_d2::text, 'lines', '[]'::jsonb));
    insert into t_3a_results
    select 'no_change', d.is_void, d.batch_id is not null, d.retire_batch_id is not null,
      (select on_hand_qty from app.item_balances where item_id = v_a),
      (select on_hand_qty from app.item_balances where item_id = v_b)
    from app.waste_documents d where d.id = v_d2;
  exception when others then
    insert into t_3a_results values ('no_change', null, null, null, -1, -1);
  end;
end;
$$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            label,
            is_void,
            has_batch,
            has_retire,
            post_void_a,
            post_void_b
          )
          order by
            label
        )
      from
        t_3a_results
    ),
    '[
      ["explanation_only", false, false, false, 50, 50],
      ["no_change", false, false, false, 50, 50],
      ["reason_only", false, true, false, 50, 50],
      ["remove_and_change", false, true, true, 50, 50],
      ["remove_line", false, false, true, 50, 50]
    ]'::jsonb,
    '[8i-3a] all 5 in-window waste correction kinds succeed with exact batches and clean follow-up voids'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[8i-3a] audit empty after all 5 in-window waste correction variants'
  );

-- [8i-3c] Constraints refuse invalid batch claims
select
  throws_ok (
    $$
    insert into app.waste_documents (
      request_id, occurred_at, reason_code, predecessor_id, is_void, event_position, batch_id, retire_batch_id, actor
    ) values (
      gen_random_uuid(), '2026-11-11T12:00:00Z', 'spoilage', null, false, 1, null, null, 'e9000000-0000-4000-8000-0000000000a1'
    )
    $$,
    '23514',
    null,
    '[8i-3c] first document without batch_id is refused'
  );

select
  throws_ok (
    $$
    insert into app.waste_documents (
      request_id, occurred_at, reason_code, predecessor_id, is_void, event_position, batch_id, retire_batch_id, actor
    ) values (
      gen_random_uuid(), '2026-11-11T12:00:00Z', 'spoilage', null, false, 1, gen_random_uuid(), gen_random_uuid(), 'e9000000-0000-4000-8000-0000000000a1'
    )
    $$,
    '23514',
    null,
    '[8i-3c] first document claiming retire_batch_id is refused'
  );

insert into
  t_docs
values
  (
    '3c_root',
    pg_temp.waste_one (
      'e9000000-0000-4000-8000-000000000007',
      '2026-11-11T12:50:00Z',
      1
    )
  );

select
  throws_ok (
    $$
    insert into app.waste_documents (
      request_id, occurred_at, reason_code, predecessor_id, is_void, event_position, batch_id, retire_batch_id, actor
    ) values (
      gen_random_uuid(), '2026-11-11T12:50:00Z', 'spoilage', (select id from t_docs where label = '3c_root'), true, 1, gen_random_uuid(), gen_random_uuid(), 'e9000000-0000-4000-8000-0000000000a1'
    )
    $$,
    '23514',
    null,
    '[8i-3c] void claiming batch_id is refused'
  );

select
  throws_ok (
    $$
    insert into app.waste_documents (
      request_id, occurred_at, reason_code, predecessor_id, is_void, event_position, batch_id, retire_batch_id, actor
    ) values (
      gen_random_uuid(), '2026-11-11T12:50:00Z', 'spoilage', (select id from t_docs where label = '3c_root'), true, 1, null, null, 'e9000000-0000-4000-8000-0000000000a1'
    )
    $$,
    '23514',
    null,
    '[8i-3c] void without retire_batch_id is refused'
  );

-- [8i-5] Finding 5: audit of economic count anchor time on last_occurred_at
do $$
declare
  v_item uuid := 'e9000000-0000-4000-8000-000000000009';
  v_req uuid := gen_random_uuid ();
  v_payload jsonb;
  v_res jsonb;
  v_chk jsonb;
begin
  perform pg_temp.buy (v_item, '2026-11-11T22:30:00Z', 10, 100);
  v_payload := jsonb_build_object(
    'request_id', v_req,
    'frequency', 'daily',
    'counted_at', '2026-11-11T23:00:00Z',
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', v_item, 'counted_qty', '10', 'expected_base_unit', 'kg')
    )
  );
  v_res := app.record_count (v_payload);
  perform pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id', 'shift-8i-f2',
        'opened_at', '2026-11-11T08:00:00Z',
        'closed_at', '2026-11-11T22:00:00Z',
        'is_active', false,
        'pos_update_time', '2026-11-11T22:00:00Z',
        'transactions', '[]'::jsonb
      ),
      jsonb_build_object(
        'id', 'shift-8i-f2z',
        'opened_at', '2026-11-11T08:00:00Z',
        'closed_at', '2026-11-11T22:00:00Z',
        'is_active', false,
        'pos_update_time', '2026-11-11T22:00:00Z',
        'transactions', '[]'::jsonb
      )
    ),
    '[]'::jsonb,
    jsonb_build_object('from', '2026-11-01T00:00:00Z')
  );
  v_res := app.record_count (v_payload);
  if v_res ->> 'status' is distinct from 'posted' then
    raise exception 'expected posted count, got %', v_res;
  end if;

  begin
    update app.item_balances
    set last_occurred_at = '2026-11-11T22:30:00Z'
    where item_id = v_item;
    v_chk := pg_temp.audit_checks ();
    raise exception 'rb' using detail = v_chk::text;
  exception when others then
    if sqlerrm = 'rb' then
      insert into t_checks values ('f5_cnt', v_chk);
    else
      raise;
    end if;
  end;
end;
$$;

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[8i-5] audit empty after zero-delta in-window count advances last_occurred_at'
  );

select
  is (
    (
      select
        val
      from
        t_checks
      where
        label = 'f5_cnt'
    ),
    '["balance_vs_movements"]'::jsonb,
    '[8i-5] corrupting last_occurred_at behind economic count anchor + 1us triggers ONLY balance_vs_movements'
  );

-- Day-1 setup for closed-period tests (Phase 2 & 3)
do $$
declare
  v_ca uuid := 'e9000000-0000-4000-8000-000000000017';
  v_cb uuid := 'e9000000-0000-4000-8000-000000000018';
  v_lines_ab jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_ca, 'quantity', '2', 'unit', 'kg'),
    jsonb_build_object('item_id', v_cb, 'quantity', '1', 'unit', 'kg')
  );
  v_d bigint;
begin
  -- [8i-1a] item 1 (buy continuation) & item 11 (void continuation)
  perform pg_temp.buy ('e9000000-0000-4000-8000-000000000001', '2026-11-11T09:00:00Z', 1, 100);
  perform pg_temp.waste_one ('e9000000-0000-4000-8000-000000000001', '2026-11-11T09:30:00Z', 1);
  insert into t_docs values ('1a_buy_d1', pg_temp.waste_one ('e9000000-0000-4000-8000-000000000001', '2026-11-11T12:00:00Z', 10));
  perform pg_temp.buy ('e9000000-0000-4000-8000-000000000001', '2026-11-12T09:00:00Z', 5, 100);

  perform pg_temp.buy ('e9000000-0000-4000-8000-000000000011', '2026-11-11T09:00:00Z', 1, 100);
  perform pg_temp.waste_one ('e9000000-0000-4000-8000-000000000011', '2026-11-11T09:30:00Z', 1);
  insert into t_docs values ('1a_void_d1', pg_temp.waste_one ('e9000000-0000-4000-8000-000000000011', '2026-11-11T12:00:00Z', 10));
  perform pg_temp.buy ('e9000000-0000-4000-8000-000000000011', '2026-11-12T09:00:00Z', 5, 100);

  -- [8i-1b] positive residual at qty 0 (V > P)
  perform pg_temp.buy ('e9000000-0000-4000-8000-000000000002', '2026-11-11T09:00:00Z', 1, 10);
  perform pg_temp.waste_one ('e9000000-0000-4000-8000-000000000002', '2026-11-11T09:30:00Z', 1);
  insert into t_docs values ('1b_d1', pg_temp.waste_one ('e9000000-0000-4000-8000-000000000002', '2026-11-11T10:00:00Z', 10));
  perform pg_temp.buy ('e9000000-0000-4000-8000-000000000002', '2026-11-12T10:00:00Z', 5, 150);

  -- [8i-1e] authorized historical cap recalculation setup:
  -- buy 5@500 (5/500, avg 100), waste 10 (5@100 + 5@100 prov -> def 5/500),
  -- buy 5@100 (settles 5@20 -> 0/0, waste recognized 600). Return 5 -> 5/300, K=0.
  -- Under R, authorized order of 5 at 10:00 consumes 5/500, making waste 10 all
  -- provisional (-10/-1000), buy 5@100 leaves -5/-500, and frozen return 5 (P=300)
  -- hits 0/-200 -> V1 cap moves K from 0 to 200!
  perform pg_temp.buy ('e9000000-0000-4000-8000-00000000000a', '2026-11-11T08:00:00Z', 5, 500);
  insert into t_docs values ('1e_d1', pg_temp.waste_one ('e9000000-0000-4000-8000-00000000000a', '2026-11-11T12:00:00Z', 10));
  perform pg_temp.buy ('e9000000-0000-4000-8000-00000000000a', '2026-11-12T09:00:00Z', 5, 100);

  -- [8i-2c] zero-price waste reclassification: 5 spoilage -> 5 other (in-window)
  v_d := pg_temp.waste_one ('e9000000-0000-4000-8000-000000000006', '2026-11-11T10:00:00Z', 5, 'spoilage');
  insert into t_docs values ('2c_root', v_d);
  v_d := pg_temp.waste_one ('e9000000-0000-4000-8000-000000000006', '2026-11-11T10:00:00Z', 5, 'other', v_d, 'moved to other');
  insert into t_docs values ('2c_d2', v_d);

  -- [8i-3b] 5 two-item waste documents on Day 1 for closed-period corrections
  insert into t_docs values ('3b_d1', (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:00:00Z', 'reason_code', 'spoilage', 'lines', v_lines_ab)) ->> 'document_id')::bigint);
  insert into t_docs values ('3b_d2', (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:10:00Z', 'reason_code', 'spoilage', 'lines', v_lines_ab)) ->> 'document_id')::bigint);
  insert into t_docs values ('3b_d3', (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:20:00Z', 'reason_code', 'spoilage', 'explanation', 'old', 'lines', v_lines_ab)) ->> 'document_id')::bigint);
  insert into t_docs values ('3b_d4', (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:30:00Z', 'reason_code', 'spoilage', 'lines', v_lines_ab)) ->> 'document_id')::bigint);
  insert into t_docs values ('3b_d5', (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-11T12:40:00Z', 'reason_code', 'spoilage', 'explanation', 'same', 'lines', v_lines_ab)) ->> 'document_id')::bigint);
end;
$$;

-- ============================================================================
-- PHASE 2 (Day 45: 2026-12-25) — closed-period scenarios (>35 days later)
-- ============================================================================
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

-- [8i-1a] Correct waste 10 -> 5 on both items
insert into
  t_docs
values
  (
    '1a_buy_d2',
    pg_temp.waste_one (
      'e9000000-0000-4000-8000-000000000001',
      '2026-11-11T12:00:00Z',
      5,
      'spoilage',
      (
        select
          id
        from
          t_docs
        where
          label = '1a_buy_d1'
      ),
      'typo'
    )
  ),
  (
    '1a_void_d2',
    pg_temp.waste_one (
      'e9000000-0000-4000-8000-000000000011',
      '2026-11-11T12:00:00Z',
      5,
      'spoilage',
      (
        select
          id
        from
          t_docs
        where
          label = '1a_void_d1'
      ),
      'typo'
    )
  );

select
  is (
    pg_temp.bal ('e9000000-0000-4000-8000-000000000001'),
    '[0,0,20,false]'::jsonb,
    '[8i-1a] the 5 returned units are the 5 open ones: 0/0.00 (avg 20)'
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
        h.item_id = 'e9000000-0000-4000-8000-000000000001'
        and h.operation_kind = 'return'
    ),
    '[500,0,0,0]'::jsonb,
    '[8i-1a] return head records receipt=500 (5 open units at 100) and no held effect or cap'
  );

select
  ok (
    pg_temp.forced_replay_noop ('e9000000-0000-4000-8000-000000000001'),
    '[8i-1a] forced full replay after V1 cap posts nothing and preserves balance'
  );

-- Continuation A: purchase 1@20, then waste 1
select
  -- 8u rule T1: the purchase below is dated 15:00.
  pg_temp.pin_time ('2026-12-25 15:00:00+00');

select
  pg_temp.buy (
    'e9000000-0000-4000-8000-000000000001',
    '2026-12-25T13:00:00Z',
    1,
    20
  );

select
  is (
    pg_temp.bal ('e9000000-0000-4000-8000-000000000001'),
    '[1,20,20,false]'::jsonb,
    '[8i-1a] next purchase 1@20 leaves 1/20.00 with avg 20 (not 1/-180)'
  );

select
  pg_temp.waste_one (
    'e9000000-0000-4000-8000-000000000001',
    '2026-12-25T13:30:00Z',
    1
  );

select
  is (
    (
      select
        sm.total_cost
      from
        app.stock_movements sm
      where
        sm.item_id = 'e9000000-0000-4000-8000-000000000001'
        and sm.occurred_at = '2026-12-25T13:30:00Z'
    ),
    -20.00::numeric(14, 2),
    '[8i-1a] subsequent waste of 1 books cost -20.00 (not +180)'
  );

select
  ok (
    pg_temp.forced_replay_noop ('e9000000-0000-4000-8000-000000000001'),
    '[8i-1a] forced full replay after continuation A is a no-op'
  );

-- Continuation B: void remaining 5 instead of purchasing
select
  pg_temp.waste_one (
    'e9000000-0000-4000-8000-000000000011',
    null,
    null,
    null,
    (
      select
        id
      from
        t_docs
      where
        label = '1a_void_d2'
    )
  );

select
  is (
    pg_temp.bal ('e9000000-0000-4000-8000-000000000011'),
    '[5,100,20,false]'::jsonb,
    '[8i-1a] voiding remaining 5 leaves the 5 units that were bought for 100.00 (avg 20)'
  );

select
  ok (
    pg_temp.forced_replay_noop ('e9000000-0000-4000-8000-000000000011'),
    '[8i-1a] forced full replay after continuation B is a no-op'
  );

-- [8i-1b] Under V0, Q6 return 5/100 cancelling D1 5/50 reconciles P-V = 50-100 = -50
-- at the return key (H=K=-50, COGS +50), leaving stock at 0/0.00 (no +50 residual);
-- next buy 1@20 lands cleanly at 1/20.00 (avg 20). Conservation: purchases 180 =
-- stock 20 + waste 110 + COGS 50.
select
  pg_temp.waste_one (
    'e9000000-0000-4000-8000-000000000002',
    '2026-11-11T10:00:00Z',
    5,
    'spoilage',
    (
      select
        id
      from
        t_docs
      where
        label = '1b_d1'
    ),
    'less'
  );

select
  is (
    pg_temp.bal ('e9000000-0000-4000-8000-000000000002'),
    '[0,0,30,false]'::jsonb,
    '[8i-1b] V0: Q6 return 5/100 against D1 5/50 reconciles -50 to COGS and leaves 0/0.00'
  );

select
  pg_temp.buy (
    'e9000000-0000-4000-8000-000000000002',
    '2026-12-25T15:00:00Z',
    1,
    20
  );

select
  is (
    pg_temp.bal ('e9000000-0000-4000-8000-000000000002'),
    '[1,20,20,false]'::jsonb,
    '[8i-1b] V0+V2: next purchase 1@20 onto 0/0.00 produces 1/20.00 with avg 20'
  );

select
  ok (
    pg_temp.forced_replay_noop ('e9000000-0000-4000-8000-000000000002'),
    '[8i-1b] forced full replay preserves 1/20/20'
  );

-- [8i-2c] Zero-price waste closed reduction (other -> other, skip bogus reclass) then other -> staff_meal
do $$
declare
  v_d bigint;
begin
  v_d := pg_temp.waste_one ('e9000000-0000-4000-8000-000000000006', '2026-11-11T10:00:00Z', 3, 'other', (select id from t_docs where label = '2c_d2'), 'less other');
  perform pg_temp.waste_one ('e9000000-0000-4000-8000-000000000006', '2026-11-11T10:00:00Z', 3, 'staff_meal', v_d);
end;
$$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            h.old_waste_reason,
            h.new_waste_reason,
            h.retained_qty
          )
          order by
            h.id
        )
      from
        app.dependent_operation_heads h
      where
        h.source_kind = 'waste'
        and h.source_id = (
          select
            id::text
          from
            t_docs
          where
            label = '2c_root'
        )
        and h.operation_kind = 'reclassification'
    ),
    '[["spoilage","other",5],["other","staff_meal",3]]'::jsonb,
    '[8i-2c] zero-price waste reclassifies spoilage->other, skips other->other on closed reduction, then reclassifies other->staff_meal'
  );

-- [8i-3b] Closed-period (after 35 days) waste corrections (all 5 variants + follow-up void)
do $$
declare
  v_a uuid := 'e9000000-0000-4000-8000-000000000017';
  v_b uuid := 'e9000000-0000-4000-8000-000000000018';
  v_s1 bigint;
  v_s2 bigint;
  v_s3 bigint;
  v_s4 bigint;
  v_s5 bigint;
  v_lines_ab jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_a, 'quantity', '2', 'unit', 'kg'),
    jsonb_build_object('item_id', v_b, 'quantity', '1', 'unit', 'kg')
  );
  v_lines_a jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_a, 'quantity', '2', 'unit', 'kg')
  );
  v_lines_a3 jsonb := jsonb_build_array(
    jsonb_build_object('item_id', v_a, 'quantity', '3', 'unit', 'kg')
  );
begin
  v_s1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', (select id::text from t_docs where label = '3b_d1'), 'occurred_at', '2026-11-11T12:00:00Z', 'reason_code', 'spoilage', 'lines', v_lines_a)) ->> 'document_id')::bigint;
  v_s2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', (select id::text from t_docs where label = '3b_d2'), 'occurred_at', '2026-11-11T12:10:00Z', 'reason_code', 'spoilage', 'lines', v_lines_a3)) ->> 'document_id')::bigint;
  v_s3 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', (select id::text from t_docs where label = '3b_d3'), 'occurred_at', '2026-11-11T12:20:00Z', 'reason_code', 'spoilage', 'explanation', 'new text', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
  v_s4 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', (select id::text from t_docs where label = '3b_d4'), 'occurred_at', '2026-11-11T12:30:00Z', 'reason_code', 'other', 'explanation', 'reason flip', 'lines', v_lines_ab)) ->> 'document_id')::bigint;
  v_s5 := (app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', (select id::text from t_docs where label = '3b_d5'), 'occurred_at', '2026-11-11T12:40:00Z', 'reason_code', 'spoilage', 'explanation', 'same', 'lines', v_lines_ab)) ->> 'document_id')::bigint;

  create temp table t_3b_results (
    label text primary key,
    is_void boolean,
    has_batch boolean,
    has_retire boolean
  ) on commit drop;

  insert into t_3b_results
  select v.label, d.is_void, d.batch_id is not null, d.retire_batch_id is not null
  from (
    values
      ('remove_line', v_s1),
      ('remove_and_change', v_s2),
      ('explanation_only', v_s3),
      ('reason_only', v_s4),
      ('no_change', v_s5)
  ) as v (label, doc_id)
  join app.waste_documents d on d.id = v.doc_id;

  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_s1::text, 'lines', '[]'::jsonb));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_s2::text, 'lines', '[]'::jsonb));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_s3::text, 'lines', '[]'::jsonb));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_s4::text, 'lines', '[]'::jsonb));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_s5::text, 'lines', '[]'::jsonb));
end;
$$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(label, is_void, has_batch, has_retire)
          order by
            label
        )
      from
        t_3b_results
    ),
    '[
      ["explanation_only", false, false, false],
      ["no_change", false, false, false],
      ["reason_only", false, true, false],
      ["remove_and_change", false, true, false],
      ["remove_line", false, true, false]
    ]'::jsonb,
    '[8i-3b] all 5 closed-period waste corrections succeed with exact batches (no phantom batch on no-op/explanation-only)'
  );

select
  is (
    jsonb_build_array(
      (
        select
          on_hand_qty
        from
          app.item_balances
        where
          item_id = 'e9000000-0000-4000-8000-000000000017'
      ),
      (
        select
          on_hand_qty
        from
          app.item_balances
        where
          item_id = 'e9000000-0000-4000-8000-000000000018'
      )
    ),
    '[50,50]'::jsonb,
    '[8i-3b] follow-up voids of all 5 closed successors restore full stock 50/50'
  );

-- [8i-1e] Step 1 at Day 45: reduce waste 10 -> 5 (V1 cap K=200 -> stock 0/0)
select
  pg_temp.waste_one (
    'e9000000-0000-4000-8000-00000000000a',
    '2026-11-11T12:00:00Z',
    5,
    'spoilage',
    (
      select
        id
      from
        t_docs
      where
        label = '1e_d1'
    ),
    'typo'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[phase 2] audit empty across all items after closed-period scenarios'
  );

-- ============================================================================
-- PHASE 3 (Day 85: 2027-02-05) — authorized historical cap recalculation (R)
-- ============================================================================
select
  pg_temp.pin_time ('2027-02-05 12:00:00+00');

do $$
begin
  perform pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id', 'shift-8i-auth',
        'opened_at', '2026-11-11T07:00:00Z',
        'closed_at', '2026-11-11T22:00:00Z',
        'is_active', false,
        'pos_update_time', '2026-11-11T22:00:00Z',
        'transactions', '[]'::jsonb
      )
    ),
    jsonb_build_array(
      pg_temp.order_doc (
        'ord-8i-auth',
        8101,
        'shift-8i-auth',
        'pos-8i-auth',
        'complete',
        '2026-11-11T10:00:00Z',
        5,
        1,
        '2026-11-11T10:05:00Z'
      )
    ),
    null
  );

  delete from app.activation_history_loaded;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select ci.order_id, b.bound_at, ci.id, o.ordered_at
  from app.pos_cost_inputs ci
  join app.pos_orders o on o.id = ci.order_id
  cross join app.activation_history_bound b
  where ci.order_id = 'ord-8i-auth'
  order by ci.input_revision desc
  limit 1;

  perform pg_temp.drain_accounting ();
end;
$$;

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
        h.item_id = 'e9000000-0000-4000-8000-00000000000a'
        and h.operation_kind = 'return'
    ),
    '[300,0,200,200]'::jsonb,
    '[8i-1e] authorized historical order moves frozen return cap K from 0 to 200 to preserve V1 at 0/0'
  );

select
  ok (
    pg_temp.forced_replay_noop ('e9000000-0000-4000-8000-00000000000a'),
    '[8i-1e] forced full replay after authorized cap recalculation is a no-op'
  );

select
  is (
    pg_temp.audit_rows (),
    '[]'::jsonb,
    '[8i-1e] audit empty after authorized historical cap recalculation'
  );

select
  *
from
  finish ();

rollback;
