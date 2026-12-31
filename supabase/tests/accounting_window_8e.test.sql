-- PR 63 Round 8e acceptance tests (E1..E7).
-- Synthetic ids and values only. Drives real writers and run_accounting_work.
begin;

select
  no_plan ();

-- Pin an initial clock inside a clean 2026 timeline so no test relies on wall clock.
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
    'owner-8e@theshark.test',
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

create function pg_temp.as_owner () returns void language sql as $$
  select
    set_config(
      'request.jwt.claims',
      '{"sub":"e8000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
      true
    );
$$;

create function pg_temp.pin_time (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, true);
$$;

-- Real POS sync wrapper: start -> ingest_pos_batch -> finish_pos_sync_run.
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
      coalesce((select max(cr.prepared_at) from app.stock_count_requests cr), r.started_at) + interval '2 seconds',
      coalesce((select max(s.close_recorded_at) from app.pos_shifts s), r.started_at) + interval '2 seconds'
    )
  where r.id = v_run_id;
  return v_run_id;
end;
$$;

-- Real worker drainer: expands open spans and drains pending orders via run_accounting_work.
create function pg_temp.drain_worker (p_max integer default 40) returns integer language plpgsql as $$
declare
  v_res jsonb;
  v_head jsonb;
  v_steps integer := 0;
begin
  loop
    exit when v_steps >= p_max;
    v_steps := v_steps + 1;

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
  return v_steps;
end;
$$;

-- Helper: map one POS item directly to one stock item (1 base unit per POS unit).
create function pg_temp.map_item (
  p_pos_item_id text,
  p_stock_item_id uuid,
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
    gen_random_uuid (),
    p_pos_item_id,
    '["none"]'::jsonb,
    p_effective_from,
    null,
    'none_expected',
    v_tok,
    '8e test mapping'
  );

  v_tok := app.packaging_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (
    gen_random_uuid (),
    p_pos_item_id,
    '["none"]'::jsonb,
    p_effective_from,
    null,
    '{"none": true}'::jsonb,
    v_tok,
    '8e test mapping'
  );

  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (),
    p_pos_item_id,
    '["none"]'::jsonb,
    p_effective_from,
    null,
    jsonb_build_object(
      'stock_item_id', p_stock_item_id::text,
      'quantity_per_basis', '1',
      'unit', 'kg'
    ),
    v_tok,
    '8e test mapping'
  );

  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (
      gen_random_uuid (),
      'hall',
      '2026-01-01 00:00:00+00',
      null,
      '{"none": true}'::jsonb,
      v_tok,
      '8e test mapping'
    );
  end if;
end;
$$;

-- Full content snapshot of EVERY table in schema app, discovered from pg_tables.
create function pg_temp.app_schema_snapshot () returns jsonb language plpgsql as $$
declare
  v_tbl record;
  v_rows jsonb;
  v_out jsonb := '{}'::jsonb;
begin
  for v_tbl in
    select tablename
    from pg_catalog.pg_tables
    where schemaname = 'app'
    order by tablename
  loop
    execute pg_catalog.format(
      'select coalesce(jsonb_agg(r order by r::text), ''[]''::jsonb) from (select to_jsonb(t) as r from app.%I t) s',
      v_tbl.tablename
    ) into v_rows;
    v_out := v_out || pg_catalog.jsonb_build_object(v_tbl.tablename, v_rows);
  end loop;
  return v_out;
end;
$$;

-- Normalized accounting-state comparison (ignores volatile wall-clock timestamps and random batch/run UUIDs).
create function pg_temp.accounting_outcome_digest (p_items uuid[]) returns jsonb language sql as $$
  select jsonb_build_object(
    'balances',
    coalesce(
      (
        select jsonb_agg(
          jsonb_build_object(
            'item_id', b.item_id,
            'qty', b.on_hand_qty,
            'val', b.on_hand_value,
            'avg', b.avg_cost,
            'def', b.has_uncovered_deficit
          )
          order by b.item_id
        )
        from app.item_balances b
        where b.item_id = any (p_items)
      ),
      '[]'::jsonb
    ),
    'movements',
    coalesce(
      (
        select jsonb_agg(
          jsonb_build_object(
            'item_id', sm.item_id,
            'type', sm.movement_type::text,
            'at', sm.occurred_at,
            'qty', sm.quantity,
            'val', sm.total_cost,
            'unit', sm.unit_cost,
            'prov', sm.is_provisional,
            'bucket', sm.posting_bucket,
            'closed_bucket', sm.closed_bucket,
            'shift_id', sm.shift_id,
            'dep_role', sm.dependent_role,
            'dep_mode', sm.dependent_mode
          )
          order by sm.item_id, sm.occurred_at, sm.movement_type::text, sm.quantity, sm.total_cost, coalesce(sm.posting_bucket, ''), coalesce(sm.dependent_mode, '')
        )
        from app.stock_movements sm
        where sm.item_id = any (p_items)
      ),
      '[]'::jsonb
    ),
    'deficits',
    coalesce(
      (
        select jsonb_agg(
          jsonb_build_object(
            'item_id', d.item_id,
            'qty', d.qty_uncovered,
            'val', d.value_uncovered,
            'unit', d.provisional_unit_cost
          )
          order by d.item_id, d.qty_uncovered, d.value_uncovered
        )
        from app.provisional_deficits d
        where d.item_id = any (p_items)
      ),
      '[]'::jsonb
    ),
    'settlements',
    coalesce(
      (
        select jsonb_agg(
          jsonb_build_object(
            'item_id', s.item_id,
            'kind', s.settlement_kind,
            'q', s.settled_qty,
            'p', s.provisional_value,
            'v', s.inflow_value,
            'b', coalesce(e.posted_b, 0),
            'c', coalesce(e.posted_c, 0)
          )
          order by s.item_id, s.settlement_kind, s.settled_qty, s.provisional_value, s.inflow_value
        )
        from app.deficit_settlements s
        left join app.deficit_settlement_effects e on e.settlement_id = s.id
        where s.item_id = any (p_items)
      ),
      '[]'::jsonb
    ),
    'recognized',
    coalesce(
      (
        select jsonb_agg(
          jsonb_build_object(
            'sk', r.source_kind,
            'sid', r.source_id,
            'item_id', r.item_id,
            'bucket', r.bucket,
            'qty', r.quantity,
            'amt', r.amount
          )
          order by r.source_kind, r.source_id, r.item_id, r.bucket
        )
        from app.recognized_contribution r
        where r.item_id = any (p_items)
      ),
      '[]'::jsonb
    ),
    'count_derivations',
    coalesce(
      (
        select jsonb_agg(
          jsonb_build_object(
            'count_id', cd.count_id,
            'line_no', cd.line_no,
            'expected', cd.expected_qty,
            'required_qty', cd.required_qty,
            'required_val', cd.required_value
          )
          order by cd.count_id, cd.line_no, cd.expected_qty, cd.required_qty, cd.required_value
        )
        from app.stock_count_derivations cd
        join app.stock_count_lines cl on cl.count_id = cd.count_id and cl.line_no = cd.line_no
        where cl.item_id = any (p_items)
      ),
      '[]'::jsonb
    )
  );
$$;

select
  pg_temp.as_owner ();

-- ============================================================================
-- E1. Activation seals the historical route at once.
-- ============================================================================
-- E1-catalog: no function in app/public inserts into activation_history_input.
select
  is (
    (
      select
        count(*)
      from
        pg_catalog.pg_proc p
        join pg_catalog.pg_namespace n on n.oid = p.pronamespace
      where
        n.nspname in ('app', 'public')
        and p.prokind = 'f'
        and pg_catalog.pg_get_functiondef (p.oid) ~* 'insert\s+into\s+(app\.)?activation_history_input'
    ),
    0::bigint,
    '[E1] no production function inserts into app.activation_history_input'
  );

-- E1-grants: RLS enabled, no API policy, and no API role has any privilege on activation_history_input.
select
  ok (
    (
      select
        c.relrowsecurity
      from
        pg_catalog.pg_class c
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where
        n.nspname = 'app'
        and c.relname = 'activation_history_input'
    )
    and not exists (
      select
        1
      from
        pg_catalog.pg_policies pol
      where
        pol.schemaname = 'app'
        and pol.tablename = 'activation_history_input'
    )
    and not exists (
      select
        1
      from
        unnest(
          array['public', 'anon', 'authenticated', 'service_role']
        ) as r (role_name),
        unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) as p (priv)
      where
        has_table_privilege(
          r.role_name,
          'app.activation_history_input',
          p.priv
        )
    ),
    '[E1] activation_history_input has RLS, no API policy, and no API role privilege'
  );

-- E1-case1: activation with no orders synced writes bound + loaded and freezes nothing.
savepoint e1_no_orders;

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000101',
    'E1 fish 1',
    'seafood',
    'kg',
    'daily'
  );

select
  app.record_opening_stock (
    '2026-11-10 08:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000101',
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
    'e8000000-0000-4000-8000-000000001101'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000001102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  is (
    jsonb_build_array(
      (
        select
          count(*)
        from
          app.activation_history_bound
      ),
      (
        select
          count(*)
        from
          app.activation_history_loaded
      ),
      (
        select
          count(*)
        from
          app.activation_history_input
      )
    ),
    '[1, 1, 0]'::jsonb,
    '[E1-case1] no orders synced: bound=1, loaded=1 immediately, frozen=0'
  );

rollback to savepoint e1_no_orders;

-- E1-case2: only orders from before stock start synced before activation -> loaded=1 immediately, frozen=0.
savepoint e1_before_only;

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000102',
    'E1 fish 2',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.map_item (
    'pos-e1-item2',
    'e8000000-0000-4000-8000-000000000102'
  );

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e1-pre',
        'opened_at',
        '2026-11-09 06:00:00+00',
        'closed_at',
        '2026-11-09 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-09 22:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e1-pre-only',
        'shift_id',
        'shift-e1-pre',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-09 12:00:00+00',
        'subtotal',
        100,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        100,
        'pos_update_time',
        '2026-11-09 12:05:00+00',
        'content_hash',
        rpad(md5('ord-e1-pre-only'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e1-item2',
            'item_name',
            'E1 fish 2',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            100
          )
        )
      )
    )
  );

select
  app.record_opening_stock (
    '2026-11-10 08:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000102',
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
    'e8000000-0000-4000-8000-000000001201'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000001202',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  is (
    jsonb_build_array(
      (
        select
          count(*)
        from
          app.activation_history_bound
      ),
      (
        select
          count(*)
        from
          app.activation_history_loaded
      ),
      (
        select
          count(*)
        from
          app.activation_history_input
      )
    ),
    '[1, 1, 0]'::jsonb,
    '[E1-case2] only pre-start orders synced: bound=1, loaded=1 immediately, frozen=0'
  );

rollback to savepoint e1_before_only;

-- E1-case3: orders on both sides synced before activation -> loaded=1 immediately, frozen=0,
-- and v_closed_post depends only on the 35-day window.
savepoint e1_both_sides;

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000103',
    'E1 fish 3',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.map_item (
    'pos-e1-item3',
    'e8000000-0000-4000-8000-000000000103'
  );

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e1-both',
        'opened_at',
        '2026-11-10 06:00:00+00',
        'closed_at',
        '2026-11-10 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-10 22:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e1-before',
        'shift_id',
        'shift-e1-both',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-10 07:00:00+00',
        'subtotal',
        50,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        50,
        'pos_update_time',
        '2026-11-10 07:05:00+00',
        'content_hash',
        rpad(md5('ord-e1-before'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e1-item3',
            'item_name',
            'E1 fish 3',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            50
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e1-after-aged',
        'shift_id',
        'shift-e1-both',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-10 10:00:00+00',
        'subtotal',
        100,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        100,
        'pos_update_time',
        '2026-11-10 10:05:00+00',
        'content_hash',
        rpad(md5('ord-e1-after-aged'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e1-item3',
            'item_name',
            'E1 fish 3',
            'quantity',
            3,
            'options',
            '[]'::jsonb,
            'line_total',
            100
          )
        )
      )
    )
  );

select
  app.record_opening_stock (
    '2026-11-10 08:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000103',
        'quantity',
        '20',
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
    'e8000000-0000-4000-8000-000000001301'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000001302',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  is (
    jsonb_build_array(
      (
        select
          count(*)
        from
          app.activation_history_bound
      ),
      (
        select
          count(*)
        from
          app.activation_history_loaded
      ),
      (
        select
          count(*)
        from
          app.activation_history_input
      )
    ),
    '[1, 1, 0]'::jsonb,
    '[E1-case3] orders on both sides: bound=1, loaded=1 immediately, frozen=0'
  );

-- Advance clock past 35 days so ord-e1-after-aged (Nov 10) is before the window,
-- and sync a fresh in-window order (Dec 20). Both follow the window rule only.
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e1-inwin',
        'opened_at',
        '2026-12-20 06:00:00+00',
        'closed_at',
        '2026-12-20 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-20 22:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e1-inwin',
        'shift_id',
        'shift-e1-inwin',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-12-20 10:00:00+00',
        'subtotal',
        80,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        80,
        'pos_update_time',
        '2026-12-20 10:05:00+00',
        'content_hash',
        rpad(md5('ord-e1-inwin'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e1-item3',
            'item_name',
            'E1 fish 3',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            80
          )
        )
      )
    )
  );

select
  pg_temp.drain_worker ();

select
  is (
    jsonb_build_object(
      'before_moves',
      (
        select
          count(*)
        from
          app.order_cost_movement_links
        where
          order_id = 'ord-e1-before'
      ),
      'aged_type',
      (
        select
          sm.movement_type::text
        from
          app.order_cost_movement_links l
          join app.stock_movements sm on sm.id = l.movement_id
        where
          l.order_id = 'ord-e1-after-aged'
        limit
          1
      ),
      'aged_at',
      (
        select
          sm.occurred_at
        from
          app.order_cost_movement_links l
          join app.stock_movements sm on sm.id = l.movement_id
        where
          l.order_id = 'ord-e1-after-aged'
        limit
          1
      ),
      'inwin_type',
      (
        select
          sm.movement_type::text
        from
          app.order_cost_movement_links l
          join app.stock_movements sm on sm.id = l.movement_id
        where
          l.order_id = 'ord-e1-inwin'
        limit
          1
      ),
      'inwin_at',
      (
        select
          sm.occurred_at
        from
          app.order_cost_movement_links l
          join app.stock_movements sm on sm.id = l.movement_id
        where
          l.order_id = 'ord-e1-inwin'
        limit
          1
      )
    ),
    jsonb_build_object(
      'before_moves',
      0,
      'aged_type',
      'closed_period',
      'aged_at',
      '2026-12-25 12:00:00.000001+00'::timestamptz,
      'inwin_type',
      'sale',
      'inwin_at',
      '2026-12-20 10:00:00+00'::timestamptz
    ),
    '[E1-case3] after activation seals at once, v_closed_post depends only on the 35-day window'
  );

rollback to savepoint e1_both_sides;

-- ============================================================================
-- E2. Opening stock before the window refused twice (+ post_movements_with_batch).
-- ============================================================================
savepoint e2_suite;

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000201',
    'E2 open exact',
    'seafood',
    'kg',
    'daily'
  ),
  (
    'e8000000-0000-4000-8000-000000000202',
    'E2 open after',
    'seafood',
    'kg',
    'daily'
  ),
  (
    'e8000000-0000-4000-8000-000000000203',
    'E2 pm exact',
    'seafood',
    'kg',
    'daily'
  ),
  (
    'e8000000-0000-4000-8000-000000000204',
    'E2 pm after',
    'seafood',
    'kg',
    'daily'
  );

-- Window boundary for 2026-11-15 12:00:00+00 (Cairo 2026-11-15 14:00+02):
-- 34 Cairo days before 2026-11-15 is 2026-10-12 00:00 Africa/Cairo (+03 DST) = 2026-10-11 21:00:00+00.
select
  is (
    app.restatement_window_start (),
    '2026-10-11 21:00:00+00'::timestamptz,
    '[E2] window boundary matches Cairo midnight 34 days prior'
  );

-- record_opening_stock: 1s before boundary -> refused.
select
  throws_ok (
    $$select app.record_opening_stock(
      app.restatement_window_start() - interval '1 second',
      jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000201',
        'quantity', '5', 'unit', 'kg', 'unit_cost', '10',
        'expected_base_unit', 'kg', 'expected_factor', '1'
      )),
      'e8000000-0000-4000-8000-000000002101'
    )$$,
    '22023',
    'opening stock date is before the restatement window',
    '[E2] record_opening_stock refuses 1 second before window boundary'
  );

-- record_opening_stock: exact boundary -> accepted.
select
  lives_ok (
    $$select app.record_opening_stock(
      app.restatement_window_start(),
      jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000201',
        'quantity', '5', 'unit', 'kg', 'unit_cost', '10',
        'expected_base_unit', 'kg', 'expected_factor', '1'
      )),
      'e8000000-0000-4000-8000-000000002102'
    )$$,
    '[E2] record_opening_stock accepts exact window boundary'
  );

-- record_opening_stock: 1s after boundary -> accepted.
select
  lives_ok (
    $$select app.record_opening_stock(
      app.restatement_window_start() + interval '1 second',
      jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000202',
        'quantity', '5', 'unit', 'kg', 'unit_cost', '10',
        'expected_base_unit', 'kg', 'expected_factor', '1'
      )),
      'e8000000-0000-4000-8000-000000002103'
    )$$,
    '[E2] record_opening_stock accepts 1 second after window boundary'
  );

-- post_movements -> post_movements_with_batch for 'opening': 1s before boundary -> refused with same error.
select
  throws_ok (
    $$select app.post_movements(
      jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000203',
        'movement_type', 'opening',
        'occurred_at', app.restatement_window_start() - interval '1 second',
        'quantity', 5,
        'unit_cost', 10
      ))
    )$$,
    '22023',
    'opening stock date is before the restatement window',
    '[E2] post_movements_with_batch refuses opening 1 second before window boundary'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements
      where
        item_id = 'e8000000-0000-4000-8000-000000000203'
    ),
    0::bigint,
    '[E2] refused pre-window opening via post_movements writes no closed_period or opening row'
  );

-- post_movements_with_batch: exact boundary -> accepted.
select
  lives_ok (
    $$select app.post_movements(
      jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000203',
        'movement_type', 'opening',
        'occurred_at', app.restatement_window_start(),
        'quantity', 5,
        'unit_cost', 10
      ))
    )$$,
    '[E2] post_movements_with_batch accepts opening at exact window boundary'
  );

-- post_movements_with_batch: 1s after boundary -> accepted.
select
  lives_ok (
    $$select app.post_movements(
      jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000204',
        'movement_type', 'opening',
        'occurred_at', app.restatement_window_start() + interval '1 second',
        'quantity', 5,
        'unit_cost', 10
      ))
    )$$,
    '[E2] post_movements_with_batch accepts opening 1 second after window boundary'
  );

rollback to savepoint e2_suite;

-- E2 activate_inventory: 1s before, exact, 1s after, and idempotent replay after window moves past start.
savepoint e2_activate;

-- Helper items: opening at 2026-10-12 20:59:59+00 (= next day's window - 1s).
-- On 2026-11-15: window is 2026-10-11 21:00:00+00 -> 2026-10-12 20:59:59+00 is allowed by record_opening_stock.
-- On 2026-11-16: window is 2026-10-12 21:00:00+00 -> 2026-10-12 20:59:59+00 is 1s BEFORE window!
select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000211',
    'E2 act item',
    'seafood',
    'kg',
    'daily'
  );

-- Subcase A: stock_started_at = window(Nov 16) - 1 second -> refused on Nov 16.
savepoint e2_act_before;

select
  app.record_opening_stock (
    '2026-10-12 20:59:59+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000211',
        'quantity',
        '5',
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
    'e8000000-0000-4000-8000-000000002201'
  );

select
  pg_temp.pin_time ('2026-11-16 12:00:00+00');

select
  throws_ok (
    $$select app.activate_inventory(
      'e8000000-0000-4000-8000-000000002202',
      app.opening_manifest_token(),
      '{}'::uuid[]
    )$$,
    '22023',
    'stock start is before the restatement window',
    '[E2] activate_inventory refuses stock_started_at 1 second before window boundary'
  );

select
  is (
    (
      select
        count(*)
      from
        app.inventory_activation
    ),
    0::bigint,
    '[E2] refused activation leaves inventory_activation empty'
  );

rollback to savepoint e2_act_before;

-- Subcase B: stock_started_at = window(Nov 16) exact -> accepted on Nov 16,
-- and repeated activation request still returns stored result after window moves 40 days past start.
savepoint e2_act_exact;

select
  app.record_opening_stock (
    '2026-10-12 21:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000211',
        'quantity',
        '5',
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
    'e8000000-0000-4000-8000-000000002211'
  );

select
  pg_temp.pin_time ('2026-11-16 12:00:00+00');

create temp table t_e2_act (tok text, res jsonb) on
commit
drop;

insert into
  t_e2_act (tok)
values
  (app.opening_manifest_token ());

update t_e2_act
set
  res = app.activate_inventory (
    'e8000000-0000-4000-8000-000000002212',
    tok,
    '{}'::uuid[]
  );

select
  is (
    (
      select
        (res ->> 'activated')::boolean
      from
        t_e2_act
    ),
    true,
    '[E2] activate_inventory accepts stock_started_at exactly at window boundary'
  );

-- Move clock 40 days forward: stock_started_at is now far before the window.
select
  pg_temp.pin_time ('2026-12-26 12:00:00+00');

select
  is (
    app.activate_inventory (
      'e8000000-0000-4000-8000-000000002212',
      (
        select
          tok
        from
          t_e2_act
      ),
      '{}'::uuid[]
    ),
    (
      select
        res
      from
        t_e2_act
    ),
    '[E2] repeated activation request returns stored result after window moved past stock start'
  );

rollback to savepoint e2_act_exact;

-- Subcase C: stock_started_at = window(Nov 16) + 1 second -> accepted on Nov 16.
savepoint e2_act_after;

select
  app.record_opening_stock (
    '2026-10-12 21:00:01+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000211',
        'quantity',
        '5',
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
    'e8000000-0000-4000-8000-000000002221'
  );

select
  pg_temp.pin_time ('2026-11-16 12:00:00+00');

select
  is (
    (
      app.activate_inventory (
        'e8000000-0000-4000-8000-000000002222',
        app.opening_manifest_token (),
        '{}'::uuid[]
      ) ->> 'activated'
    )::boolean,
    true,
    '[E2] activate_inventory accepts stock_started_at 1 second after window boundary'
  );

rollback to savepoint e2_act_after;

rollback to savepoint e2_activate;

-- ============================================================================
-- E3. Orders before the opening stock never count.
-- ============================================================================
savepoint e3_suite;

select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000301',
    'E3 fish',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.map_item (
    'pos-e3-fish',
    'e8000000-0000-4000-8000-000000000301'
  );

-- Stock start will be 2026-11-14 12:00:00+00 inside shift-e3-start (08:00..22:00).
-- Pre-activation sync: pre-start complete order, pre-start order to edit/cancel/refund later,
-- pre-start open (active) order, and a post-start order that counts.
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e3-start',
        'opened_at',
        '2026-11-14 08:00:00+00',
        'closed_at',
        '2026-11-14 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-14 22:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e3-pre-before-act',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 09:00:00+00',
        'subtotal',
        60,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        60,
        'pos_update_time',
        '2026-11-14 09:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-before-act'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            60
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-pre-mutated',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 10:00:00+00',
        'subtotal',
        90,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        90,
        'pos_update_time',
        '2026-11-14 10:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-mutated-v1'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            3,
            'options',
            '[]'::jsonb,
            'line_total',
            90
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-pre-active',
        'shift_id',
        'shift-e3-start',
        'status',
        'active',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 10:30:00+00',
        'subtotal',
        30,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        30,
        'pos_update_time',
        '2026-11-14 10:35:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-active'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            1,
            'options',
            '[]'::jsonb,
            'line_total',
            30
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-count-1',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 13:00:00+00',
        'subtotal',
        100,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        100,
        'pos_update_time',
        '2026-11-14 13:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-count-1'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            4,
            'options',
            '[]'::jsonb,
            'line_total',
            100
          )
        )
      )
    )
  );

select
  app.record_opening_stock (
    '2026-11-14 12:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000301',
        'quantity',
        '50',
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
    'e8000000-0000-4000-8000-000000003101'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000003102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  pg_temp.drain_worker ();

-- Post-activation sync:
-- 1) ord-e3-pre-after-act (before start, synced after activation)
-- 2) ord-e3-at-start (EXACTLY at stock_started_at = 2026-11-14 12:00:00+00)
-- 3) ord-e3-pre-mutated edited (qty 3 -> 5) via real ingest_pos_batch
-- 4) ord-e3-count-2 (after start, counts)
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e3-start',
        'opened_at',
        '2026-11-14 08:00:00+00',
        'closed_at',
        '2026-11-14 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-14 22:01:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e3-pre-after-act',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 11:00:00+00',
        'subtotal',
        60,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        60,
        'pos_update_time',
        '2026-11-14 11:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-after-act'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            60
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-at-start',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 12:00:00+00',
        'subtotal',
        50,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        50,
        'pos_update_time',
        '2026-11-14 12:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-at-start'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            5,
            'options',
            '[]'::jsonb,
            'line_total',
            50
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-pre-mutated',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 10:00:00+00',
        'subtotal',
        150,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        150,
        'pos_update_time',
        '2026-11-14 14:00:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-mutated-v2-edit'), 64, 'b'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            5,
            'options',
            '[]'::jsonb,
            'line_total',
            150
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-count-2',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 15:00:00+00',
        'subtotal',
        120,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        120,
        'pos_update_time',
        '2026-11-14 15:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-count-2'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            6,
            'options',
            '[]'::jsonb,
            'line_total',
            120
          )
        )
      )
    )
  );

select
  pg_temp.drain_worker ();

-- Now cancel AND refund ord-e3-pre-mutated via real ingest_pos_batch (with scope so shift is covered).
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e3-start',
        'opened_at',
        '2026-11-14 08:00:00+00',
        'closed_at',
        '2026-11-14 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-14 22:05:00+00',
        'transactions',
        jsonb_build_array(
          jsonb_build_object(
            'tx_id',
            'tx-e3-ref-1',
            'tx_type',
            3,
            'amount',
            150,
            'occurred_at',
            '2026-11-14 16:00:00+00',
            'order_id',
            'ord-e3-pre-mutated'
          )
        )
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e3-pre-before-act',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 09:00:00+00',
        'subtotal',
        60,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        60,
        'pos_update_time',
        '2026-11-14 09:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-before-act'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            60
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-pre-mutated',
        'shift_id',
        'shift-e3-start',
        'status',
        'canceled',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 10:00:00+00',
        'subtotal',
        150,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        150,
        'pos_update_time',
        '2026-11-14 16:00:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-mutated-v3-cancel'), 64, 'c'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            5,
            'options',
            '[]'::jsonb,
            'line_total',
            150
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-pre-active',
        'shift_id',
        'shift-e3-start',
        'status',
        'active',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 10:30:00+00',
        'subtotal',
        30,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        30,
        'pos_update_time',
        '2026-11-14 10:35:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-active'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            1,
            'options',
            '[]'::jsonb,
            'line_total',
            30
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-pre-after-act',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 11:00:00+00',
        'subtotal',
        60,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        60,
        'pos_update_time',
        '2026-11-14 11:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-pre-after-act'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            2,
            'options',
            '[]'::jsonb,
            'line_total',
            60
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-at-start',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 12:00:00+00',
        'subtotal',
        50,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        50,
        'pos_update_time',
        '2026-11-14 12:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-at-start'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            5,
            'options',
            '[]'::jsonb,
            'line_total',
            50
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-count-1',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 13:00:00+00',
        'subtotal',
        100,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        100,
        'pos_update_time',
        '2026-11-14 13:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-count-1'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            4,
            'options',
            '[]'::jsonb,
            'line_total',
            100
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-e3-count-2',
        'shift_id',
        'shift-e3-start',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-14 15:00:00+00',
        'subtotal',
        120,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        120,
        'pos_update_time',
        '2026-11-14 15:05:00+00',
        'content_hash',
        rpad(md5('ord-e3-count-2'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e3-fish',
            'item_name',
            'E3 fish',
            'quantity',
            6,
            'options',
            '[]'::jsonb,
            'line_total',
            120
          )
        )
      )
    ),
    jsonb_build_object('from', '2026-11-14 00:00:00+00')
  );

select
  pg_temp.drain_worker ();

-- Assert pre-start orders produced ZERO movements, ZERO cost, ZERO open dispositions.
select
  is (
    jsonb_build_array(
      (
        select
          count(*)
        from
          app.order_cost_movement_links
        where
          order_id in (
            'ord-e3-pre-before-act',
            'ord-e3-pre-after-act',
            'ord-e3-pre-mutated',
            'ord-e3-pre-active'
          )
      ),
      (
        select
          coalesce(sum(amount), 0)
        from
          app.recognized_contribution
        where
          source_kind = 'order'
          and source_id in (
            'ord-e3-pre-before-act',
            'ord-e3-pre-after-act',
            'ord-e3-pre-mutated',
            'ord-e3-pre-active'
          )
      ),
      (
        select
          count(*)
        from
          app.order_disposition_state
        where
          order_id in (
            'ord-e3-pre-before-act',
            'ord-e3-pre-after-act',
            'ord-e3-pre-mutated',
            'ord-e3-pre-active'
          )
          and is_open
      )
    ),
    '[0, 0, 0]'::jsonb,
    '[E3] pre-start orders (before/after activation, edited/canceled/refunded, active) leave 0 movements, 0 cost, 0 dispositions'
  );

-- Assert order AT stock_started_at AND surrounding counting orders posted exact qty/cost (5 + 4 + 6 = 15 kg -> 35 kg / 350.00 left).
select
  is (
    jsonb_build_array(
      (
        select
          coalesce(sum(sm.quantity), 0)
        from
          app.order_cost_movement_links l
          join app.stock_movements sm on sm.id = l.movement_id
        where
          l.order_id = 'ord-e3-at-start'
      ),
      (
        select
          on_hand_qty::numeric
        from
          app.item_balances
        where
          item_id = 'e8000000-0000-4000-8000-000000000301'
      ),
      (
        select
          on_hand_value::numeric
        from
          app.item_balances
        where
          item_id = 'e8000000-0000-4000-8000-000000000301'
      )
    ),
    '[-5, 35, 350]'::jsonb,
    '[E3] order exactly at stock_started_at and surrounding orders count (50 - 5 - 4 - 6 = 35 kg / 350.00)'
  );

-- Assert shift-e3-start has NO blocking cause from any pre-start order in list_shift_accounting_status!
select
  is (
    (
      select
        row -> 'causes'
      from
        app.list_shift_accounting_status () as row
      where
        row ->> 'shift_id' = 'shift-e3-start'
    ),
    '[]'::jsonb,
    '[E3] pre-start orders (including active and refunded) add zero blocking causes to list_shift_accounting_status'
  );

rollback to savepoint e3_suite;

-- ============================================================================
-- E4. Window watermark.
-- ============================================================================
savepoint e4_suite;

-- E4 privileges & RLS.
select
  ok (
    (
      select
        c.relrowsecurity
      from
        pg_catalog.pg_class c
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where
        n.nspname = 'app'
        and c.relname = 'accounting_window_watermark'
    )
    and not exists (
      select
        1
      from
        pg_catalog.pg_policies pol
      where
        pol.schemaname = 'app'
        and pol.tablename = 'accounting_window_watermark'
    )
    and not exists (
      select
        1
      from
        unnest(
          array['public', 'anon', 'authenticated', 'service_role']
        ) as r (role_name),
        unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) as p (priv)
      where
        has_table_privilege(
          r.role_name,
          'app.accounting_window_watermark',
          p.priv
        )
    ),
    '[E4] accounting_window_watermark has RLS, no API policy, and no API role privilege'
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000401',
    'E4 fish',
    'seafood',
    'kg',
    'daily'
  );

-- Day 5 (2026-11-05): opening stock advances watermark to restatement_window_start(Day 5).
select
  pg_temp.pin_time ('2026-11-05 10:00:00+00');

select
  app.record_opening_stock (
    '2026-11-05 08:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000401',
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
    'e8000000-0000-4000-8000-000000004101'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000004102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  is (
    (
      select
        window_start
      from
        app.accounting_window_watermark
      where
        id = 1
    ),
    app.restatement_window_start ('2026-11-05 10:00:00+00'),
    '[E4] initial posting run sets watermark to Day 5 boundary'
  );

-- Same boundary (later same Cairo day): accepted, watermark unchanged.
select
  pg_temp.pin_time ('2026-11-05 18:00:00+00');

select
  lives_ok (
    $$select app.record_purchase(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000004103',
      'purchased_at', '2026-11-05 16:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000401',
        'quantity', '5', 'unit', 'kg', 'amount_paid', '50',
        'expected_base_unit', 'kg', 'expected_factor', '1'
      ))
    ))$$,
    '[E4] same boundary accepts posting run'
  );

select
  is (
    (
      select
        window_start
      from
        app.accounting_window_watermark
      where
        id = 1
    ),
    app.restatement_window_start ('2026-11-05 10:00:00+00'),
    '[E4] same boundary leaves watermark at Day 5 boundary'
  );

-- Higher boundary (Day 7): accepted and advances watermark in same transaction.
select
  pg_temp.pin_time ('2026-11-07 12:00:00+00');

select
  lives_ok (
    $$select app.record_purchase(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000004104',
      'purchased_at', '2026-11-07 10:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000401',
        'quantity', '5', 'unit', 'kg', 'amount_paid', '50',
        'expected_base_unit', 'kg', 'expected_factor', '1'
      ))
    ))$$,
    '[E4] higher boundary (Day 7) accepts posting run'
  );

select
  is (
    (
      select
        window_start
      from
        app.accounting_window_watermark
      where
        id = 1
    ),
    app.restatement_window_start ('2026-11-07 12:00:00+00'),
    '[E4] higher boundary advances watermark to Day 7 boundary'
  );

-- Lower boundary (Day 6 < Day 7 watermark): refused with nothing written!
create temp table t_e4_snap (snap jsonb) on
commit
drop;

insert into
  t_e4_snap
values
  (pg_temp.app_schema_snapshot ());

select
  pg_temp.pin_time ('2026-11-06 12:00:00+00');

select
  throws_ok (
    $$select app.record_purchase(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000004105',
      'purchased_at', '2026-11-06 10:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000401',
        'quantity', '2', 'unit', 'kg', 'amount_paid', '20',
        'expected_base_unit', 'kg', 'expected_factor', '1'
      ))
    ))$$,
    '55000',
    null::text,
    '[E4] lower boundary refused on record_purchase'
  );

select
  throws_ok (
    $$select app.run_accounting_work(gen_random_uuid(), 1, null, null)$$,
    '55000',
    null::text,
    '[E4] lower boundary refused on run_accounting_work'
  );

select
  is (
    pg_temp.app_schema_snapshot (),
    (
      select
        snap
      from
        t_e4_snap
    ),
    '[E4] lower boundary refusals wrote nothing to any table in app'
  );

-- Run that posts NO stock (Day 8): stockless POS order (empty lines -> disposition='none', reason='no_stock') advances watermark!
select
  pg_temp.pin_time ('2026-11-08 12:00:00+00');

select
  app.set_order_type_packaging (
    gen_random_uuid(),
    'hall',
    '2026-01-01 00:00:00+00',
    null,
    '{"none": true}'::jsonb,
    app.packaging_order_type_schedule ('hall') ->> 'token',
    '8e test mapping'
  );

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e4-d8',
        'opened_at',
        '2026-11-08 06:00:00+00',
        'closed_at',
        '2026-11-08 10:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-08 10:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e4-nostock',
        'shift_id',
        'shift-e4-d8',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-08 08:00:00+00',
        'subtotal',
        10,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        10,
        'pos_update_time',
        '2026-11-08 08:05:00+00',
        'content_hash',
        rpad(md5('ord-e4-nostock'), 64, 'a'),
        'lines',
        '[]'::jsonb
      )
    ),
    jsonb_build_object('from', '2026-11-01 00:00:00+00')
  );

create temp table t_e4_moves (n bigint) on
commit
drop;

insert into
  t_e4_moves
select
  count(*)
from
  app.stock_movements;

select
  pg_temp.drain_worker ();

select
  is (
    jsonb_build_array(
      (
        select
          count(*)
        from
          app.stock_movements
      ) - (
        select
          n
        from
          t_e4_moves
      ),
      (
        select
          window_start
        from
          app.accounting_window_watermark
        where
          id = 1
      ) = app.restatement_window_start ('2026-11-08 12:00:00+00')
    ),
    '[0, true]'::jsonb,
    '[E4] stockless posting run posts 0 movements and advances watermark to Day 8 boundary'
  );

-- Rollback leaves watermark unchanged (Day 9 inside savepoint rolled back -> still Day 8).
savepoint e4_rollback;

select
  pg_temp.pin_time ('2026-11-09 12:00:00+00');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000004109',
      'purchased_at',
      '2026-11-09 10:00:00+00',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000401',
          'quantity',
          '1',
          'unit',
          'kg',
          'amount_paid',
          '10',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  is (
    (
      select
        window_start
      from
        app.accounting_window_watermark
      where
        id = 1
    ),
    app.restatement_window_start ('2026-11-09 12:00:00+00'),
    '[E4] watermark advances inside transaction before rollback'
  );

rollback to savepoint e4_rollback;

select
  is (
    (
      select
        window_start
      from
        app.accounting_window_watermark
      where
        id = 1
    ),
    app.restatement_window_start ('2026-11-08 12:00:00+00'),
    '[E4] rollback restores watermark to Day 8 boundary'
  );

rollback to savepoint e4_suite;

-- ============================================================================
-- E5. Closed spans (Design §7): stale 10/100 vs 5/100 + failure between staging and commit.
-- ============================================================================
savepoint e5_suite;

select
  pg_temp.pin_time ('2026-10-05 12:00:00+00');

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000501',
    'E5 fish',
    'seafood',
    'kg',
    'daily'
  );

select
  pg_temp.map_item (
    'pos-e5-fish',
    'e8000000-0000-4000-8000-000000000501',
    '2026-09-01 00:00:00+00'
  );

select
  app.record_opening_stock (
    '2026-10-01 08:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000501',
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
    'e8000000-0000-4000-8000-000000005101'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000005102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  pg_temp.drain_worker ();

-- Day 1 order: 10 kg @ 10 = 100.00 recognized.
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e5-d1',
        'opened_at',
        '2026-10-02 06:00:00+00',
        'closed_at',
        '2026-10-02 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-10-02 22:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e5-stale',
        'shift_id',
        'shift-e5-d1',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-10-02 10:00:00+00',
        'subtotal',
        200,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        200,
        'pos_update_time',
        '2026-10-02 10:05:00+00',
        'content_hash',
        rpad(md5('ord-e5-stale-v1'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e5-fish',
            'item_name',
            'E5 fish',
            'quantity',
            10,
            'options',
            '[]'::jsonb,
            'line_total',
            200
          )
        )
      )
    )
  );

select
  pg_temp.drain_worker ();

-- Day 3 (still mutable): backdated Day 1.5 purchase 10@30 raises avg to 20.00,
-- and real POS edit reduces ord-e5-stale qty 10 -> 5, so real live recognized state is 5 / 100.00!
select
  pg_temp.pin_time ('2026-10-06 12:00:00+00');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000005103',
      'purchased_at',
      '2026-10-01 12:00:00+00',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000501',
          'quantity',
          '10',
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
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e5-d1',
        'opened_at',
        '2026-10-02 06:00:00+00',
        'closed_at',
        '2026-10-02 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-10-02 22:05:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e5-stale',
        'shift_id',
        'shift-e5-d1',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-10-02 10:00:00+00',
        'subtotal',
        100,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        100,
        'pos_update_time',
        '2026-10-03 10:00:00+00',
        'content_hash',
        rpad(md5('ord-e5-stale-v2-qty5'), 64, 'b'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e5-fish',
            'item_name',
            'E5 fish',
            'quantity',
            5,
            'options',
            '[]'::jsonb,
            'line_total',
            100
          )
        )
      )
    )
  );

select
  pg_temp.drain_worker ();

-- Verify real writers produced exact live recognized 5 / 100.00!
select
  is (
    (
      select
        quantity::text || '/' || amount::text
      from
        app.recognized_contribution
      where
        source_kind = 'order'
        and source_id = 'ord-e5-stale'
        and item_id = 'e8000000-0000-4000-8000-000000000501'
    ),
    '5.000000/100.00',
    '[E5-setup] real writers produced live recognized 5/100.00'
  );

-- Move clock past 35 days so ord-e5-stale (Oct 2) is closed.
select
  pg_temp.pin_time ('2026-11-20 12:00:00+00');

-- Create a real configuration change reducing pos-e5-fish mapping from 1 kg -> 0.4 kg (5 units -> 2 kg)
-- effective from Oct 1: triggers a real accounting_rederive_spans row.
select
  app.set_pos_base_mapping (
    gen_random_uuid(),
    'pos-e5-fish',
    '["none"]'::jsonb,
    '2026-10-01 00:00:00+00',
    null,
    jsonb_build_object(
      'stock_item_id',
      'e8000000-0000-4000-8000-000000000501',
      'quantity_per_basis',
      '0.4',
      'unit',
      'kg'
    ),
    app.pos_base_schedule ('pos-e5-fish', '["none"]'::jsonb) ->> 'token',
    '8e test span change'
  );

-- Record a stale cached accrual version at 10/100 (same 100.00 value, stale 10 qty vs live 5 qty).
create temp table t_e5 (
  span_id bigint,
  stale_ver_id bigint,
  attempt_id uuid
) on
commit
drop;

insert into
  t_e5 (span_id)
select
  sp.id
from
  app.accounting_rederive_spans sp
where
  sp.completed_at is null
order by
  sp.id asc
limit
  1;

update t_e5
set
  stale_ver_id = app.record_accrual_version (
    span_id,
    (
      select
        sp.change_id
      from
        app.accounting_rederive_spans sp
      where
        sp.id = t_e5.span_id
    ),
    app.restatement_window_start (),
    app.order_processing_input_id ('ord-e5-stale'),
    (
      select
        ds.event_id
      from
        app.order_disposition_state ds
      where
        ds.order_id = 'ord-e5-stale'
    ),
    'order',
    'ord-e5-stale',
    'e8000000-0000-4000-8000-000000000501',
    10,
    100.00
  );

-- First test E5-2: failure between staging and commit rolls back EVERYTHING.
savepoint e5_fail_between_stage_and_commit;

create temp table t_e5_before (snap jsonb) on
commit
drop;

insert into
  t_e5_before
values
  (pg_temp.app_schema_snapshot ());

create function pg_temp.e5_fail_on_progress () returns trigger language plpgsql as $$
begin
  raise exception 'e5_injected_progress_failure' using errcode = 'P0001';
end;
$$;

create trigger trg_e5_fail_progress
after insert on app.accounting_attempt_progress for each row
execute function pg_temp.e5_fail_on_progress ();

do $e5_inj$
declare
  v_msg text;
begin
  begin
    perform app.run_accounting_work ('e8000000-0000-4000-8000-000000005555', 1, null, null);
    raise exception 'expected e5_injected_progress_failure did not fire';
  exception
    when sqlstate 'P0001' then
      get stacked diagnostics v_msg = message_text;
      if v_msg <> 'e5_injected_progress_failure' then
        raise;
      end if;
  end;
end;
$e5_inj$;

drop trigger trg_e5_fail_progress on app.accounting_attempt_progress;

select
  is (
    pg_temp.app_schema_snapshot (),
    (
      select
        snap
      from
        t_e5_before
    ),
    '[E5] failure between staging and commit rolls back span slice, accrual versions, movements, balances, progress, and watermark'
  );

rollback to savepoint e5_fail_between_stage_and_commit;

-- Now run the SAME attempt_id cleanly via real run_accounting_work!
select
  app.run_accounting_work (
    'e8000000-0000-4000-8000-000000005555',
    1,
    null,
    null
  );

select
  is (
    jsonb_build_object(
      'stale_voided',
      (
        select
          v.voided_at is not null
        from
          app.accounting_accrual_versions v
        where
          v.id = (
            select
              stale_ver_id
            from
              t_e5
          )
      ),
      'fresh_committed',
      (
        select
          exists (
            select
              1
            from
              app.accounting_accrual_versions v
            where
              v.span_id = (
                select
                  span_id
                from
                  t_e5
              )
              and v.source_id = 'ord-e5-stale'
              and v.recognized_qty = 5
              and v.recognized_value = 100.00
              and v.voided_at is null
              and v.committed_at is not null
          )
      ),
      'span_completed',
      (
        select
          sp.completed_at is not null
        from
          app.accounting_rederive_spans sp
        where
          sp.id = (
            select
              span_id
            from
              t_e5
          )
      ),
      'progress_committed',
      (
        select
          exists (
            select
              1
            from
              app.accounting_attempt_progress p
            where
              p.attempt_id = 'e8000000-0000-4000-8000-000000005555'
          )
      ),
      'returned_qty',
      (
        select
          coalesce(sum(sm.quantity), 0)
        from
          app.stock_movements sm
          join app.closed_span_orders cso on cso.cause_id = sm.batch_id
        where
          cso.span_id = (
            select
              span_id
            from
              t_e5
          )
          and cso.order_id = 'ord-e5-stale'
      ),
      'returned_val',
      (
        select
          coalesce(sum(sm.total_cost), 0)
        from
          app.stock_movements sm
          join app.closed_span_orders cso on cso.cause_id = sm.batch_id
        where
          cso.span_id = (
            select
              span_id
            from
              t_e5
          )
          and cso.order_id = 'ord-e5-stale'
      )
    ),
    jsonb_build_object(
      'stale_voided',
      true,
      'fresh_committed',
      true,
      'span_completed',
      true,
      'progress_committed',
      true,
      'returned_qty',
      3,
      'returned_val',
      60.00
    ),
    '[E5] stale 10/100 slice voided at 5/100, recomputed to exact 3/60.00 return (5->2), committed with progress'
  );

rollback to savepoint e5_suite;

-- ============================================================================
-- E6. Atomic publication: failure injection after each publication step
--     for a run touching a purchase, a count, a sort, and an order.
-- ============================================================================
savepoint e6_suite;

-- Ensure no fault-injection helper exists in production code.
select
  is (
    (
      select
        count(*)
      from
        pg_catalog.pg_proc p
        join pg_catalog.pg_namespace n on n.oid = p.pronamespace
      where
        n.nspname in ('app', 'public')
        and p.prokind = 'f'
        and (
          p.proname ~* 'inject|fault|fail_step'
          or pg_catalog.pg_get_functiondef (p.oid) ~* 'app\.inject_fail|fault_inject'
        )
    ),
    0::bigint,
    '[E6] no fault-injection code exists in production functions'
  );

select
  pg_temp.pin_time ('2026-10-01 12:00:00+00');

-- Two items connected by a sort: Mixed -> Sized.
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
    'e8000000-0000-4000-8000-000000000601',
    'E6 mixed fish',
    'fish_mixed',
    'kg',
    'daily',
    null
  ),
  (
    'e8000000-0000-4000-8000-000000000602',
    'E6 sized fish',
    'fish_size',
    'kg',
    'daily',
    'e8000000-0000-4000-8000-000000000601'
  );

select
  pg_temp.map_item (
    'pos-e6-sized',
    'e8000000-0000-4000-8000-000000000602',
    '2026-01-01 00:00:00+00'
  );

-- Oct 1: opening on mixed 20@10; sized starts at zero stock.
select
  app.record_opening_stock (
    '2026-10-01 08:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000601',
        'quantity',
        '20',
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
    'e8000000-0000-4000-8000-000000006101'
  );

select
  app.activate_inventory (
    'e8000000-0000-4000-8000-000000006102',
    app.opening_manifest_token (),
    array['e8000000-0000-4000-8000-000000000602']::uuid[]
  );

select
  pg_temp.drain_worker ();

-- Oct 2: sort 10 kg mixed -> 10 kg sized, then POS order sells 12 kg sized (2 kg open provisional deficit!).
select
  pg_temp.pin_time ('2026-10-02 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000006103',
      'mixed_item_id',
      'e8000000-0000-4000-8000-000000000601',
      'occurred_at',
      '2026-10-02 08:00:00+00',
      'qty_taken',
      '10',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000602',
          'quantity',
          '10'
        )
      )
    )
  );

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e6-oct2',
        'opened_at',
        '2026-10-02 06:00:00+00',
        'closed_at',
        '2026-10-02 18:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-10-02 18:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e6-closed-dep',
        'shift_id',
        'shift-e6-oct2',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-10-02 10:00:00+00',
        'subtotal',
        300,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        300,
        'pos_update_time',
        '2026-10-02 10:05:00+00',
        'content_hash',
        rpad(md5('ord-e6-closed-dep-v1'), 64, 'a'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e6-sized',
            'item_name',
            'E6 sized fish',
            'quantity',
            12,
            'options',
            '[]'::jsonb,
            'line_total',
            300
          )
        )
      )
    ),
    jsonb_build_object('from', '2026-10-01 00:00:00+00')
  );

select
  pg_temp.drain_worker ();

-- Nov 10 (Day 40; Oct 2 is now closed):
-- 1) Purchase 4 kg @ 20 on sized at 08:00 -> covers Oct 2's 2 kg deficit (creates mutable deficit_settlements!).
-- 2) Cancel ord-e6-closed-dep and decide 'made' at 09:00 -> creates mutable dependent_operation_heads!
select
  pg_temp.pin_time ('2026-11-10 09:00:00+00');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000006104',
      'purchased_at',
      '2026-11-10 08:00:00+00',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000602',
          'quantity',
          '4',
          'unit',
          'kg',
          'amount_paid',
          '80',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e6-oct2',
        'opened_at',
        '2026-10-02 06:00:00+00',
        'closed_at',
        '2026-10-02 18:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-10-02 18:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e6-closed-dep',
        'shift_id',
        'shift-e6-oct2',
        'status',
        'canceled',
        'order_type',
        'hall',
        'ordered_at',
        '2026-10-02 10:00:00+00',
        'subtotal',
        300,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        300,
        'pos_update_time',
        '2026-11-10 08:30:00+00',
        'content_hash',
        rpad(md5('ord-e6-closed-dep-v2-canceled'), 64, 'b'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e6-sized',
            'item_name',
            'E6 sized fish',
            'quantity',
            12,
            'options',
            '[]'::jsonb,
            'line_total',
            300
          )
        )
      )
    )
  );

select
  pg_temp.drain_worker ();

select
  app.set_order_disposition (
    'e8000000-0000-4000-8000-000000006105',
    'ord-e6-closed-dep',
    'made',
    (
      select
        ds.token
      from
        app.order_disposition_state ds
      where
        ds.order_id = 'ord-e6-closed-dep'
    ),
    'E6 dependent reclass',
    null
  );

select
  pg_temp.drain_worker ();

-- Nov 11: mutable sort 5 kg mixed -> 5 kg sized (total sized on hand = 2 + 5 = 7 kg).
select
  pg_temp.pin_time ('2026-11-11 12:00:00+00');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000006106',
      'mixed_item_id',
      'e8000000-0000-4000-8000-000000000601',
      'occurred_at',
      '2026-11-11 08:00:00+00',
      'qty_taken',
      '5',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000602',
          'quantity',
          '5'
        )
      )
    )
  );

-- Nov 12: mutable POS order sells 10 kg sized (opens 3 kg provisional deficit!).
select
  pg_temp.pin_time ('2026-11-12 12:00:00+00');

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e6-nov12',
        'opened_at',
        '2026-11-12 06:00:00+00',
        'closed_at',
        '2026-11-12 18:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-12 18:00:00+00'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e6-mut-sale',
        'shift_id',
        'shift-e6-nov12',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-11-12 10:00:00+00',
        'subtotal',
        250,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        250,
        'pos_update_time',
        '2026-11-12 10:05:00+00',
        'content_hash',
        rpad(md5('ord-e6-mut-sale'), 64, 'c'),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l1',
            'item_id',
            'pos-e6-sized',
            'item_name',
            'E6 sized fish',
            'quantity',
            10,
            'options',
            '[]'::jsonb,
            'line_total',
            250
          )
        )
      )
    ),
    jsonb_build_object('from', '2026-11-01 00:00:00+00')
  );

select
  pg_temp.drain_worker ();

-- Nov 13: purchase 4 kg @ 18 on sized -> covers Nov 12's 3 kg deficit, leaves 1 kg on hand.
select
  pg_temp.pin_time ('2026-11-13 12:00:00+00');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000006108',
      'purchased_at',
      '2026-11-13 08:00:00+00',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000602',
          'quantity',
          '4',
          'unit',
          'kg',
          'amount_paid',
          '72',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

-- Nov 14: count both mixed (4 kg -> -1 kg) and sized (0.5 kg -> -0.5 kg) after shift-e6-nov12 closed.
select
  pg_temp.pin_time ('2026-11-14 12:00:00+00');

select
  app.record_count (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000006107',
      'frequency',
      'daily',
      'counted_at',
      '2026-11-14 08:00:00+00',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000601',
          'counted_qty',
          '4',
          'expected_base_unit',
          'kg'
        ),
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000602',
          'counted_qty',
          '0.5',
          'expected_base_unit',
          'kg'
        )
      )
    )
  );

-- Sync after prepare so record_count posts!
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e6-oct2',
        'opened_at',
        '2026-10-02 06:00:00+00',
        'closed_at',
        '2026-10-02 18:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-10-02 18:00:00+00'
      ),
      jsonb_build_object(
        'id',
        'shift-e6-nov12',
        'opened_at',
        '2026-11-12 06:00:00+00',
        'closed_at',
        '2026-11-12 18:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-12 18:00:00+00'
      )
    ),
    '[]'::jsonb,
    jsonb_build_object('from', '2026-10-01 00:00:00+00')
  );

select
  is (
    app.record_count (
      jsonb_build_object(
        'request_id',
        'e8000000-0000-4000-8000-000000006107',
        'frequency',
        'daily',
        'counted_at',
        '2026-11-14 08:00:00+00',
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'item_id',
            'e8000000-0000-4000-8000-000000000601',
            'counted_qty',
            '4',
            'expected_base_unit',
            'kg'
          ),
          jsonb_build_object(
            'item_id',
            'e8000000-0000-4000-8000-000000000602',
            'counted_qty',
            '0.5',
            'expected_base_unit',
            'kg'
          )
        )
      )
    ) ->> 'status',
    'posted',
    '[E6-setup] count posted before backdated coupled purchase'
  );

-- Nov 15: backdated 2-line purchase at Nov 10 07:00 (mixed 10@25 + sized 2@30)
-- touches: purchase, sort, order, settlement pair, dependent head, count derivations,
-- deficits, balances, checkpoints, heads, and watermark!
select
  pg_temp.pin_time ('2026-11-15 12:00:00+00');

savepoint e6_pre_run;

create temp table t_e6_state (
  before_snap jsonb,
  clean_digest jsonb,
  retry_digest jsonb
) on
commit
drop;

insert into
  t_e6_state (before_snap)
values
  (pg_temp.app_schema_snapshot ());

-- Clean control run first: execute inside an inner subtransaction, keep v_clean in PL/pgSQL memory,
-- roll back the subtransaction, then store v_clean in t_e6_state.
do $e6_clean$
declare
  v_clean jsonb;
begin
  begin
    perform app.record_purchase (jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000006999',
      'purchased_at', '2026-11-10 07:00:00+00',
      'lines', jsonb_build_array(
        jsonb_build_object(
          'item_id', 'e8000000-0000-4000-8000-000000000601',
          'quantity', '10', 'unit', 'kg', 'amount_paid', '250',
          'expected_base_unit', 'kg', 'expected_factor', '1'
        ),
        jsonb_build_object(
          'item_id', 'e8000000-0000-4000-8000-000000000602',
          'quantity', '2', 'unit', 'kg', 'amount_paid', '60',
          'expected_base_unit', 'kg', 'expected_factor', '1'
        )
      )
    ));

    v_clean := pg_temp.accounting_outcome_digest (array[
      'e8000000-0000-4000-8000-000000000601'::uuid,
      'e8000000-0000-4000-8000-000000000602'::uuid
    ]);

    raise exception 'e6_clean_capture_rollback' using errcode = 'P0002';
  exception
    when sqlstate 'P0002' then
      null;
  end;

  update t_e6_state
  set clean_digest = v_clean;
end;
$e6_clean$;

-- Fault-injection helper: trigger function raises distinct message naming the step.
create function pg_temp.e6_fail_step () returns trigger language plpgsql as $$
begin
  raise exception 'e6_injected_after_%', tg_argv[0] using errcode = 'P0001';
end;
$$;

-- Inject failure after EACH publication step, verify trigger fired, verify FULL app schema equals before_snap!
do $e6_steps$
declare
  v_step record;
  v_msg text;
  v_before jsonb;
  v_after jsonb;
  v_tbl text;
begin
  select before_snap into strict v_before from t_e6_state;

  for v_step in
    select * from (values
      (1, 'accounting_runs',                'after insert',                   'app.accounting_runs'),
      (2, 'purchases',                      'after insert',                   'app.purchases'),
      (3, 'stock_movements_base',           'after insert',                   'app.stock_movements'),
      (4, 'period_revisions',               'after insert',                   'app.period_revisions'),
      (5, 'stock_count_derivations',        'after insert',                   'app.stock_count_derivations'),
      (6, 'deficit_settlement_events',      'after insert',                   'app.deficit_settlement_events'),
      (7, 'dependent_operation_heads',      'after insert or update',         'app.dependent_operation_heads'),
      (8, 'provisional_deficits',           'after insert or update or delete','app.provisional_deficits'),
      (9, 'item_balances',                  'after update',                   'app.item_balances'),
      (10, 'replay_checkpoint_invalidations','after insert',                  'app.replay_checkpoint_invalidations'),
      (11, 'replay_checkpoints',            'after insert',                   'app.replay_checkpoints'),
      (12, 'movement_value_heads',          'after insert or update',         'app.movement_value_heads')
    ) as steps (ord, step_name, timing, target_table)
    order by ord
  loop
    execute pg_catalog.format(
      'create trigger trg_e6_inj_%s %s on %s for each row execute function pg_temp.e6_fail_step(%L)',
      v_step.ord,
      v_step.timing,
      v_step.target_table,
      v_step.step_name
    );

    begin
      perform app.record_purchase (jsonb_build_object(
        'request_id', 'e8000000-0000-4000-8000-000000006999',
        'purchased_at', '2026-11-10 07:00:00+00',
        'lines', jsonb_build_array(
          jsonb_build_object(
            'item_id', 'e8000000-0000-4000-8000-000000000601',
            'quantity', '10', 'unit', 'kg', 'amount_paid', '250',
            'expected_base_unit', 'kg', 'expected_factor', '1'
          ),
          jsonb_build_object(
            'item_id', 'e8000000-0000-4000-8000-000000000602',
            'quantity', '2', 'unit', 'kg', 'amount_paid', '60',
            'expected_base_unit', 'kg', 'expected_factor', '1'
          )
        )
      ));
      raise exception 'E6 step % (%) did not fire injected failure', v_step.ord, v_step.step_name;
    exception
      when sqlstate 'P0001' then
        get stacked diagnostics v_msg = message_text;
        if v_msg <> ('e6_injected_after_' || v_step.step_name) then
          raise exception 'E6 step % unexpected P0001: %', v_step.step_name, v_msg;
        end if;
    end;

    execute pg_catalog.format(
      'drop trigger trg_e6_inj_%s on %s',
      v_step.ord,
      v_step.target_table
    );

    v_after := pg_temp.app_schema_snapshot ();
    if v_after is distinct from v_before then
      select k
      into v_tbl
      from jsonb_object_keys(v_before) as k
      where (v_before -> k) is distinct from (v_after -> k)
      limit 1;
      raise exception 'E6 step % (%) left dirty table % after rollback', v_step.ord, v_step.step_name, coalesce(v_tbl, '<unknown>');
    end if;
  end loop;
end;
$e6_steps$;

select
  is (
    pg_temp.app_schema_snapshot (),
    (
      select
        before_snap
      from
        t_e6_state
    ),
    '[E6] every table in schema app matches pre-run state after failure at all 12 publication steps'
  );

-- Now send the EXACT SAME request_id again and compare with the clean control run!
select
  lives_ok (
    $$select app.record_purchase(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000006999',
      'purchased_at', '2026-11-10 07:00:00+00',
      'lines', jsonb_build_array(
        jsonb_build_object(
          'item_id', 'e8000000-0000-4000-8000-000000000601',
          'quantity', '10', 'unit', 'kg', 'amount_paid', '250',
          'expected_base_unit', 'kg', 'expected_factor', '1'
        ),
        jsonb_build_object(
          'item_id', 'e8000000-0000-4000-8000-000000000602',
          'quantity', '2', 'unit', 'kg', 'amount_paid', '60',
          'expected_base_unit', 'kg', 'expected_factor', '1'
        )
      )
    ))$$,
    '[E6] same request_id succeeds after all 12 injected rollbacks'
  );

select
  is (
    pg_temp.accounting_outcome_digest (
      array[
        'e8000000-0000-4000-8000-000000000601'::uuid,
        'e8000000-0000-4000-8000-000000000602'::uuid
      ]
    ),
    (
      select
        clean_digest
      from
        t_e6_state
    ),
    '[E6] retried run matches clean control run across balances, movements, deficits, settlements, recognized, and count derivations'
  );

rollback to savepoint e6_suite;

-- ============================================================================
-- E7. Which shift is open.
-- ============================================================================
savepoint e7_suite;

select
  pg_temp.pin_time ('2026-12-16 18:00:00+00');

-- Helper privacy check.
select
  ok (
    not exists (
      select
        1
      from
        unnest(
          array['public', 'anon', 'authenticated', 'service_role']
        ) as r (role_name)
      where
        has_function_privilege(
          r.role_name,
          'app.pos_shift_state(text, timestamptz)',
          'EXECUTE'
        )
    ),
    '[E7] app.pos_shift_state is private and revoked from API roles'
  );

insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000701',
    'E7 fish',
    'seafood',
    'kg',
    'daily'
  );

select
  app.record_opening_stock (
    '2026-12-01 06:00:00+00',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'e8000000-0000-4000-8000-000000000701',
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
    'e8000000-0000-4000-8000-000000007101'
  );

-- Case 1: open shift whose closed_at equals opened_at (real POS behavior, is_active = true).
savepoint e7_closed_eq_opened;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-eq',
        'opened_at',
        '2026-12-16 10:00:00+00',
        'closed_at',
        '2026-12-16 10:00:00+00',
        'is_active',
        true,
        'pos_update_time',
        '2026-12-16 10:00:00+00'
      )
    ),
    '[]'::jsonb
  );

select
  throws_ok (
    $$select app.record_count(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000007201',
      'frequency', 'daily',
      'counted_at', '2026-12-16 12:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000701',
        'counted_qty', '10', 'expected_base_unit', 'kg'
      ))
    ))$$,
    '22023',
    'a shift is still open',
    '[E7] count during open shift with closed_at = opened_at is refused'
  );

select
  is (
    jsonb_build_array(
      app.closed_containing_shift ('2026-12-16 12:00:00+00'),
      app.resolve_shift_id ('2026-12-16 12:00:00+00'),
      app.current_shift_start (),
      (
        select
          (row -> 'causes') ? 'shift_open'
          and (row ->> 'shift_open')::boolean
        from
          app.list_shift_accounting_status () as row
        where
          row ->> 'shift_id' = 'shift-e7-eq'
      )
    ),
    jsonb_build_array(
      'shift-e7-eq',
      'shift-e7-eq',
      '2026-12-16 10:00:00+00'::timestamptz,
      true
    ),
    '[E7] open shift with closed_at = opened_at is open in containing, resolve, current_shift_start, and shift status'
  );

rollback to savepoint e7_closed_eq_opened;

-- Case 2: open shift with closed_at null.
savepoint e7_closed_null;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-null',
        'opened_at',
        '2026-12-16 10:00:00+00',
        'closed_at',
        null,
        'is_active',
        true,
        'pos_update_time',
        '2026-12-16 10:00:00+00'
      )
    ),
    '[]'::jsonb
  );

select
  throws_ok (
    $$select app.record_count(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000007202',
      'frequency', 'daily',
      'counted_at', '2026-12-16 12:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000701',
        'counted_qty', '10', 'expected_base_unit', 'kg'
      ))
    ))$$,
    '22023',
    'a shift is still open',
    '[E7] count during open shift with closed_at null is refused'
  );

rollback to savepoint e7_closed_null;

-- Case 3a: no sync ever covered the abandoned shift. The readers must agree
-- with record_count, or every later shift stays incomplete for ever.
savepoint e7_abandoned_uncovered;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-old',
        'opened_at',
        '2026-10-18 10:00:00+00',
        'closed_at',
        '2026-10-18 10:00:00+00',
        'is_active',
        true,
        'pos_update_time',
        '2026-10-18 10:00:00+00'
      )
    ),
    '[]'::jsonb,
    jsonb_build_object('from', '2026-12-01 00:00:00+00')
  );

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-new',
        'opened_at',
        '2026-12-15 08:00:00+00',
        'closed_at',
        '2026-12-15 14:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-15 14:00:00+00'
      )
    ),
    '[]'::jsonb,
    jsonb_build_object('from', '2026-12-01 00:00:00+00')
  );

select
  is (
    app.count_sync_scope_covered ('2026-12-15 15:00:00+00'),
    true,
    '[E7] an abandoned shift outside every sync scope does not make a count uncovered'
  );

insert into
  app.pos_shift_transactions (shift_id, tx_id, tx_type, amount, occurred_at)
values
  (
    'shift-e7-old',
    'tx-e7-old',
    0,
    1,
    '2026-10-18 10:30:00+00'
  );

select
  is (
    app.count_sync_scope_covered ('2026-12-15 15:00:00+00'),
    false,
    '[E7] the same shift with one transaction is required again'
  );

rollback to savepoint e7_abandoned_uncovered;

-- Case 3, 4, 5: abandoned shift from weeks ago + two closed shifts ->
-- count between the two shifts works; closed-period effect between shifts is NOT given to abandoned shift;
-- adding one order OR one transaction makes it block counts again!
savepoint e7_abandoned;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-abandoned',
        'opened_at',
        '2026-10-18 10:00:00+00',
        'closed_at',
        '2026-10-18 10:00:00+00',
        'is_active',
        true,
        'pos_update_time',
        '2026-10-18 10:00:00+00'
      ),
      jsonb_build_object(
        'id',
        'shift-e7-s1',
        'opened_at',
        '2026-12-15 08:00:00+00',
        'closed_at',
        '2026-12-15 14:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-15 14:00:00+00'
      ),
      jsonb_build_object(
        'id',
        'shift-e7-s2',
        'opened_at',
        '2026-12-15 16:00:00+00',
        'closed_at',
        '2026-12-15 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-15 22:00:00+00'
      )
    ),
    '[]'::jsonb,
    jsonb_build_object('from', '2026-10-01 00:00:00+00')
  );

-- Prepare count between s1 and s2 (15:00) while abandoned shift exists.
select
  is (
    app.record_count (
      jsonb_build_object(
        'request_id',
        'e8000000-0000-4000-8000-000000007203',
        'frequency',
        'daily',
        'counted_at',
        '2026-12-15 15:00:00+00',
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'item_id',
            'e8000000-0000-4000-8000-000000000701',
            'counted_qty',
            '9',
            'expected_base_unit',
            'kg'
          )
        )
      )
    ) ->> 'status',
    'waiting_for_sync',
    '[E7] count between two shifts prepares cleanly while abandoned shift from weeks ago exists'
  );

-- Run a sync presenting only s1 and s2 (not the abandoned shift from October), then post the count!
select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-s1',
        'opened_at',
        '2026-12-15 08:00:00+00',
        'closed_at',
        '2026-12-15 14:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-15 14:00:00+00'
      ),
      jsonb_build_object(
        'id',
        'shift-e7-s2',
        'opened_at',
        '2026-12-15 16:00:00+00',
        'closed_at',
        '2026-12-15 22:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-15 22:00:00+00'
      )
    ),
    '[]'::jsonb,
    jsonb_build_object('from', '2026-12-01 00:00:00+00')
  );

select
  is (
    app.record_count (
      jsonb_build_object(
        'request_id',
        'e8000000-0000-4000-8000-000000007203',
        'frequency',
        'daily',
        'counted_at',
        '2026-12-15 15:00:00+00',
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'item_id',
            'e8000000-0000-4000-8000-000000000701',
            'counted_qty',
            '9',
            'expected_base_unit',
            'kg'
          )
        )
      )
    ) ->> 'status',
    'posted',
    '[E7] count between two shifts posts cleanly while abandoned shift exists'
  );

-- Abandoned shift has shift_open = false and no shift_open cause in list_shift_accounting_status.
select
  is (
    (
      select
        jsonb_build_array(
          (row -> 'causes') ? 'shift_open',
          (row ->> 'shift_open')::boolean
        )
      from
        app.list_shift_accounting_status () as row
      where
        row ->> 'shift_id' = 'shift-e7-abandoned'
    ),
    '[false, false]'::jsonb,
    '[E7] abandoned shift has no shift_open cause and shift_open=false in packet'
  );

-- Closed-period effect between two shifts (15:00) is NOT given to abandoned shift!
select
  is (
    app.closed_containing_shift ('2026-12-15 15:00:00+00'),
    null::text,
    '[E7] closed_containing_shift between two shifts is null, not the abandoned shift'
  );

-- Verify a real closed-period purchase posted at 2026-12-15 15:00:00+00 (for an aged date) gets shift_id IS NULL!
savepoint e7_closed_effect;

select
  pg_temp.pin_time ('2026-12-15 15:00:00+00');

-- (Need watermark <= Dec 15; here we're inside e7_abandoned where opening was at Dec 16 18:00,
-- so use a time on Dec 16 between two closed shifts on Dec 16 instead!)
rollback to savepoint e7_closed_effect;

savepoint e7_closed_effect_real;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-d16-a',
        'opened_at',
        '2026-12-16 08:00:00+00',
        'closed_at',
        '2026-12-16 14:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-16 14:00:00+00'
      ),
      jsonb_build_object(
        'id',
        'shift-e7-d16-b',
        'opened_at',
        '2026-12-16 19:00:00+00',
        'closed_at',
        '2026-12-16 23:00:00+00',
        'is_active',
        false,
        'pos_update_time',
        '2026-12-16 23:00:00+00'
      )
    ),
    '[]'::jsonb
  );

-- Clock is pinned to 2026-12-16 18:00:00+00 (strictly between shift-e7-d16-a and shift-e7-d16-b).
-- Record a purchase dated before window (2026-10-20 -> closed_period at t_change = 2026-12-16 18:00).
-- Use a second item without opening floor restriction (via opening price).
insert into
  app.stock_items (id, name, kind, base_unit, count_frequency)
values
  (
    'e8000000-0000-4000-8000-000000000702',
    'E7 closed fish',
    'seafood',
    'kg',
    'daily'
  );

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'e8000000-0000-4000-8000-000000007209',
      'purchased_at',
      '2026-10-20 10:00:00+00',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'e8000000-0000-4000-8000-000000000702',
          'quantity',
          '5',
          'unit',
          'kg',
          'amount_paid',
          '50',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  is (
    (
      select
        sm.shift_id
      from
        app.stock_movements sm
      where
        sm.item_id = 'e8000000-0000-4000-8000-000000000702'
        and sm.movement_type = 'closed_period'
      limit
        1
    ),
    null::text,
    '[E7] closed-period movement between two shifts is not given to the abandoned shift'
  );

rollback to savepoint e7_closed_effect_real;

-- Case 4a: one order arrives for the abandoned shift -> blocks counts again!
savepoint e7_abandoned_order;

select
  pg_temp.sync_pos (
    '[]'::jsonb,
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-e7-revive',
        'shift_id',
        'shift-e7-abandoned',
        'status',
        'complete',
        'order_type',
        'hall',
        'ordered_at',
        '2026-10-18 10:30:00+00',
        'subtotal',
        20,
        'discount',
        0,
        'tax',
        0,
        'service_tax',
        0,
        'delivery_fee',
        0,
        'total',
        20,
        'pos_update_time',
        '2026-10-18 10:35:00+00',
        'content_hash',
        rpad(md5('ord-e7-revive'), 64, 'a'),
        'lines',
        '[]'::jsonb
      )
    )
  );

select
  throws_ok (
    $$select app.record_count(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000007204',
      'frequency', 'daily',
      'counted_at', '2026-12-15 15:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000701',
        'counted_qty', '9', 'expected_base_unit', 'kg'
      ))
    ))$$,
    '22023',
    'a shift is still open',
    '[E7] abandoned shift with one order blocks count again'
  );

rollback to savepoint e7_abandoned_order;

-- Case 4b: one transaction arrives for the abandoned shift -> blocks counts again!
savepoint e7_abandoned_tx;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-abandoned',
        'opened_at',
        '2026-10-18 10:00:00+00',
        'closed_at',
        '2026-10-18 10:00:00+00',
        'is_active',
        true,
        'pos_update_time',
        '2026-10-18 10:05:00+00',
        'transactions',
        jsonb_build_array(
          jsonb_build_object(
            'tx_id',
            'tx-e7-revive',
            'tx_type',
            0,
            'amount',
            15,
            'occurred_at',
            '2026-10-18 10:05:00+00'
          )
        )
      )
    ),
    '[]'::jsonb
  );

select
  throws_ok (
    $$select app.record_count(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000007205',
      'frequency', 'daily',
      'counted_at', '2026-12-15 15:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000701',
        'counted_qty', '9', 'expected_base_unit', 'kg'
      ))
    ))$$,
    '22023',
    'a shift is still open',
    '[E7] abandoned shift with one transaction blocks count again'
  );

rollback to savepoint e7_abandoned_tx;

rollback to savepoint e7_abandoned;

-- Case 6: two open shifts where the newest is empty -> the newest is NEVER abandoned!
savepoint e7_two_open_newest_empty;

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-e7-old-empty',
        'opened_at',
        '2026-10-18 10:00:00+00',
        'closed_at',
        '2026-10-18 10:00:00+00',
        'is_active',
        true,
        'pos_update_time',
        '2026-10-18 10:00:00+00'
      ),
      jsonb_build_object(
        'id',
        'shift-e7-newest-empty',
        'opened_at',
        '2026-12-16 14:00:00+00',
        'closed_at',
        '2026-12-16 14:00:00+00',
        'is_active',
        true,
        'pos_update_time',
        '2026-12-16 14:00:00+00'
      )
    ),
    '[]'::jsonb
  );

select
  throws_ok (
    $$select app.record_count(jsonb_build_object(
      'request_id', 'e8000000-0000-4000-8000-000000007206',
      'frequency', 'daily',
      'counted_at', '2026-12-16 15:00:00+00',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', 'e8000000-0000-4000-8000-000000000701',
        'counted_qty', '10', 'expected_base_unit', 'kg'
      ))
    ))$$,
    '22023',
    'a shift is still open',
    '[E7] two open shifts where newest is empty: newest is never abandoned and blocks count'
  );

select
  is (
    jsonb_build_array(
      app.pos_shift_state ('shift-e7-old-empty'),
      app.pos_shift_state ('shift-e7-newest-empty'),
      app.current_shift_start (),
      (
        select
          (row -> 'causes') ? 'shift_open'
          and (row ->> 'shift_open')::boolean
        from
          app.list_shift_accounting_status () as row
        where
          row ->> 'shift_id' = 'shift-e7-newest-empty'
      )
    ),
    jsonb_build_array(
      'abandoned',
      'open',
      '2026-12-16 14:00:00+00'::timestamptz,
      true
    ),
    '[E7] older empty open shift is abandoned; newest empty open shift stays open'
  );

select
  *
from
  finish ();

rollback;
