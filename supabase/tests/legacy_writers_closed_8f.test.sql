-- PR 63 Round 8f F2: writers register pieces and open_deficit_queue immediately,
-- reaching no legacy fallback branches and leaving no legacy rows.
-- Synthetic ids and values only.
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
    'f2000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8f-f2@theshark.test',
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
  ('f2000000-0000-4000-8000-0000000000a1');

create function pg_temp.as_owner () returns void language sql as $$
  select
    set_config(
      'request.jwt.claims',
      '{"sub":"f2000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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
    exit when v_i > 40;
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
    '8f f2 mapping'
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
    '8f f2 mapping'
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
      'quantity_per_basis', '2',
      'unit', 'kg'
    ),
    v_tok,
    '8f f2 mapping'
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
      '8f f2 mapping'
    );
  end if;
end;
$$;

-- Mid-run fallback probe table + test-local triggers (detects fallback branches
-- reached DURING a writer before refresh_accounting_posting_heads runs).
create temp table f2_fallbacks (
  id serial primary key,
  stage text not null,
  branch text not null,
  detail text not null
);

create temp table f2_stage (label text not null);

insert into
  f2_stage
values
  ('init');

create function pg_temp.set_stage (p_label text) returns void language plpgsql as $$
begin
  update f2_stage set label = p_label;
end;
$$;

create function pg_temp.f2_probe_inflow () returns trigger language plpgsql as $$
declare
  v_stage text;
begin
  select label into v_stage from f2_stage;
  if new.quantity > 0
  and new.movement_type in ('purchase', 'opening', 'sort_in', 'count_adjustment')
  and exists (
    select 1
    from app.provisional_deficits pd
    where pd.item_id = new.item_id
      and pd.qty_uncovered > 0
  )
  and not exists (
    select 1
    from app.open_deficit_queue q
    where q.item_id = new.item_id
      and q.qty_uncovered > 0
  ) then
    insert into f2_fallbacks (stage, branch, detail)
    values (
      v_stage,
      'apply_inflow_legacy_queue_fallback',
      format('item=%s movement_type=%s', new.item_id, new.movement_type)
    );
  end if;

  if new.movement_type = 'cost_adjustment'
  and new.settlement_event_id is null
  and (new.source_type = 'recompute_cover' or new.posting_bucket is null) then
    insert into f2_fallbacks (stage, branch, detail)
    values (
      v_stage,
      'legacy_recompute_cover_ca',
      format('item=%s source_type=%s adjusts=%s', new.item_id, new.source_type, new.adjusts_movement_id)
    );
  end if;
  return null;
end;
$$;

create function pg_temp.f2_probe_balance () returns trigger language plpgsql as $$
declare
  v_stage text;
  v_missing text;
begin
  select label into v_stage from f2_stage;

  -- Check 1: any uncovered provisional_deficit missing from open_deficit_queue
  select string_agg(pd.movement_id::text, ',' order by pd.movement_id)
  into v_missing
  from app.provisional_deficits pd
  where pd.item_id = new.item_id
    and pd.qty_uncovered > 0
    and not exists (
      select 1
      from app.accounting_piece_keys pk
      join app.open_deficit_queue q on q.piece_id = pk.id
      where pk.movement_id = pd.movement_id
        and q.qty_uncovered > 0
    );

  if v_missing is not null then
    insert into f2_fallbacks (stage, branch, detail)
    values (
      v_stage,
      'outflow_missing_open_deficit_queue',
      format('item=%s movements=%s', new.item_id, v_missing)
    );
  end if;

  -- Check 2: any outflow movement on this item lacking a piece key when
  -- apply_outflow_movement updates item_balances
  select string_agg(sm.movement_type::text || ':' || sm.id::text, ',' order by sm.id)
  into v_missing
  from app.stock_movements sm
  where sm.item_id = new.item_id
    and sm.quantity < 0
    and sm.reverses_movement_id is null
    and sm.movement_type in ('sale', 'waste', 'sort_out', 'sort_loss')
    and not exists (
      select 1
      from app.accounting_piece_keys pk
      where pk.movement_id = sm.id
    );

  if v_missing is not null then
    insert into f2_fallbacks (stage, branch, detail)
    values (
      v_stage,
      'apply_outflow_missing_piece',
      format('item=%s missing=%s', new.item_id, v_missing)
    );
  end if;

  return null;
end;
$$;

create function pg_temp.f2_probe_checkpoint () returns trigger language plpgsql as $$
declare
  v_stage text;
  v_missing text;
begin
  select label into v_stage from f2_stage;

  -- Fires inside confirming replay_execute (replay_publish_checkpoints),
  -- strictly BEFORE finish_accounting_posting -> refresh_accounting_posting_heads.
  -- Any non-reversal quantity-bearing movement lacking a piece key here means
  -- replay_execute saw v_fx_pk.id IS NULL and flipped v_legacy_cover_path = true.
  select string_agg(sm.movement_type::text || ':' || sm.id::text, ',' order by sm.id)
  into v_missing
  from app.stock_movements sm
  where sm.item_id = new.item_id
    and sm.quantity <> 0
    and sm.reverses_movement_id is null
    and not exists (
      select 1
      from app.accounting_piece_keys pk
      where pk.movement_id = sm.id
    )
    and not exists (
      select 1
      from app.stock_count_postings scp
      join app.accounting_piece_keys pk
        on pk.count_id = scp.count_id
       and pk.count_line_no = scp.line_no
      where scp.movement_id = sm.id
    )
    and not (
      sm.movement_type = 'count_adjustment'
      and sm.batch_id is not null
      and exists (
        select 1
        from app.accounting_piece_keys pk
        where pk.count_id = sm.batch_id
          and pk.item_id = sm.item_id
      )
    );

  if v_missing is not null then
    insert into f2_fallbacks (stage, branch, detail)
    values (
      v_stage,
      'replay_execute_v_fx_pk_null_legacy_cover_path',
      format('item=%s missing=%s', new.item_id, v_missing)
    );
  end if;

  return new;
end;
$$;

create trigger trg_f2_probe_inflow
after insert on app.stock_movements for each row
execute function pg_temp.f2_probe_inflow ();

create trigger trg_f2_probe_balance
after update on app.item_balances for each row
execute function pg_temp.f2_probe_balance ();

create trigger trg_f2_probe_checkpoint
before insert on app.replay_checkpoints for each row
execute function pg_temp.f2_probe_checkpoint ();

create function pg_temp.f2_post_writer_problems () returns jsonb language sql as $$
  select jsonb_build_object(
    'missing_piece', (
      select count(*)
      from app.stock_movements sm
      where sm.quantity <> 0
        and sm.reverses_movement_id is null
        and not exists (
          select 1
          from app.accounting_piece_keys pk
          where pk.movement_id = sm.id
        )
        and not exists (
          select 1
          from app.stock_count_postings scp
          join app.accounting_piece_keys pk
            on pk.count_id = scp.count_id
           and pk.count_line_no = scp.line_no
          where scp.movement_id = sm.id
        )
    ),
    'duplicate_count_piece', (
      select count(*)
      from app.stock_count_postings scp
      join app.accounting_piece_keys pk on pk.movement_id = scp.movement_id
    ),
    'legacy_cover_ca', (
      select count(*)
      from app.stock_movements sm
      where sm.movement_type = 'cost_adjustment'
        and sm.settlement_event_id is null
        and (
          sm.source_type = 'recompute_cover'
          or sm.posting_bucket is null
        )
    ),
    'legacy_cover_carrier', (
      select count(*)
      from app.stock_movements sm
      where sm.movement_type = 'closed_period'
        and sm.settlement_event_id is null
        and (
          sm.cover_inflow_movement_id is not null
          or sm.cover_deficit_movement_id is not null
        )
    ),
    'legacy_cert_groups', (select count(*) from app.legacy_certification_groups),
    'legacy_cert_members', (select count(*) from app.legacy_certification_members),
    'legacy_cert_splits', (select count(*) from app.legacy_certification_splits),
    'audit_problems', (
      select coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb)
      from app.audit_accounting_state () r
    )
  );
$$;

create function pg_temp.assert_f2_clean (p_label text) returns text language sql as $$
  select is(
    pg_temp.f2_post_writer_problems (),
    jsonb_build_object(
      'missing_piece', 0,
      'duplicate_count_piece', 0,
      'legacy_cover_ca', 0,
      'legacy_cover_carrier', 0,
      'legacy_cert_groups', 0,
      'legacy_cert_members', 0,
      'legacy_cert_splits', 0,
      'audit_problems', '[]'::jsonb
    ),
    '[F2+F3] clean state and audit after ' || p_label
  );
$$;

-- Items & recipe setup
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
    'f2000000-0000-4000-8000-000000000001',
    'f2-shrimp',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f2000000-0000-4000-8000-000000000002',
    'f2-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f2000000-0000-4000-8000-000000000003',
    'f2-size-a',
    'fish_size',
    'kg',
    'daily',
    0,
    'f2000000-0000-4000-8000-000000000002'
  ),
  (
    'f2000000-0000-4000-8000-000000000004',
    'f2-size-b',
    'fish_size',
    'kg',
    'daily',
    0,
    'f2000000-0000-4000-8000-000000000002'
  ),
  (
    'f2000000-0000-4000-8000-000000000005',
    'f2-salmon',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

select
  pg_temp.map_item (
    'pos-f2-shrimp',
    'f2000000-0000-4000-8000-000000000001'
  );

-- 1. Opening stock
select
  pg_temp.set_stage ('opening');

select
  app.record_opening_stock (
    '2026-11-10T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f2000000-0000-4000-8000-000000000001',
        'quantity',
        '10',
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
        'f2000000-0000-4000-8000-000000000002',
        'quantity',
        '40',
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
        'f2000000-0000-4000-8000-000000000003',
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
        'f2000000-0000-4000-8000-000000000004',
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
        'f2000000-0000-4000-8000-000000000005',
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
    'f2000000-0000-4000-8000-000000000101'
  );

select
  pg_temp.assert_f2_clean ('record_opening_stock');

-- Activate inventory
select
  pg_temp.set_stage ('activate');

select
  app.activate_inventory (
    'f2000000-0000-4000-8000-000000000102',
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

select
  pg_temp.assert_f2_clean ('activate_inventory');

-- 2. Forward purchase
select
  pg_temp.set_stage ('forward_purchase');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000103',
      'purchased_at',
      '2026-11-11T09:00:00Z',
      'supplier',
      'f2-sup',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000001',
          'quantity',
          '10',
          'unit',
          'kg',
          'amount_paid',
          '1200.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        ),
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000002',
          'quantity',
          '10',
          'unit',
          'kg',
          'amount_paid',
          '600.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('forward record_purchase');

-- 3. Backdated purchase (pure purchase path in post_backdated_batch)
select
  pg_temp.set_stage ('backdated_purchase');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000104',
      'purchased_at',
      '2026-11-10T12:00:00Z',
      'supplier',
      'f2-sup',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000001',
          'quantity',
          '5',
          'unit',
          'kg',
          'amount_paid',
          '450.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('backdated record_purchase');

-- 4. Forward sort (with loss)
select
  pg_temp.set_stage ('forward_sort');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000105',
      'mixed_item_id',
      'f2000000-0000-4000-8000-000000000002',
      'occurred_at',
      '2026-11-12T09:00:00Z',
      'qty_taken',
      '10',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000003',
          'quantity',
          '5'
        ),
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000004',
          'quantity',
          '4'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('forward record_sort');

-- 5. Backdated sort (post_backdated_batch general recompute_piece path)
select
  pg_temp.set_stage ('backdated_sort');

select
  app.record_sort (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000106',
      'mixed_item_id',
      'f2000000-0000-4000-8000-000000000002',
      'occurred_at',
      '2026-11-11T10:00:00Z',
      'qty_taken',
      '8',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000003',
          'quantity',
          '4'
        ),
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000004',
          'quantity',
          '4'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('backdated record_sort');

-- 6. Forward waste + backdated waste + waste correction
select
  pg_temp.set_stage ('forward_waste');

select
  app.record_waste (
    'f2000000-0000-4000-8000-000000000107',
    jsonb_build_object(
      'occurred_at',
      '2026-11-12T10:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000001',
          'quantity',
          '2',
          'unit',
          'kg'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('forward record_waste');

select
  pg_temp.set_stage ('backdated_waste');

select
  app.record_waste (
    'f2000000-0000-4000-8000-000000000108',
    jsonb_build_object(
      'occurred_at',
      '2026-11-11T11:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000001',
          'quantity',
          '1',
          'unit',
          'kg'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('backdated record_waste');

select
  pg_temp.set_stage ('waste_correction');

select
  app.record_waste (
    'f2000000-0000-4000-8000-000000000109',
    jsonb_build_object(
      'predecessor_id',
      (
        select
          id::text
        from
          app.waste_documents
        where
          request_id = 'f2000000-0000-4000-8000-000000000107'
      ),
      'occurred_at',
      '2026-11-12T10:00:00Z',
      'reason_code',
      'other',
      'explanation',
      'f2 correction',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000001',
          'quantity',
          '3',
          'unit',
          'kg'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('record_waste correction');

-- 7. Orders (forward, backdated, canceled + disposition flip)
select
  pg_temp.set_stage ('orders');

select
  pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'shift-f2-1',
        'opened_at',
        '2026-11-10T09:00:00Z',
        'closed_at',
        '2026-11-10T22:00:00Z',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-10T22:00:00Z'
      ),
      jsonb_build_object(
        'id',
        'shift-f2-2',
        'opened_at',
        '2026-11-12T08:00:00Z',
        'closed_at',
        '2026-11-12T22:00:00Z',
        'is_active',
        false,
        'pos_update_time',
        '2026-11-12T22:00:00Z'
      )
    ),
    jsonb_build_array(
      jsonb_build_object(
        'id',
        'ord-f2-fwd',
        'order_number',
        2001,
        'shift_id',
        'shift-f2-2',
        'status',
        'complete',
        'order_type',
        'hall',
        'payment_type',
        'cash',
        'ordered_at',
        '2026-11-12T14:00:00Z',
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
        'financial_revision',
        1,
        'last_financial_operation_key',
        'op-f2-1',
        'pos_update_time',
        '2026-11-12T14:00:00Z',
        'content_hash',
        repeat('11', 32),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l-f2-1',
            'item_id',
            'pos-f2-shrimp',
            'item_name',
            'F2 Shrimp',
            'size_name',
            null,
            'quantity',
            2,
            'line_total',
            300,
            'options',
            '[]'::jsonb
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-f2-back',
        'order_number',
        2002,
        'shift_id',
        'shift-f2-1',
        'status',
        'complete',
        'order_type',
        'hall',
        'payment_type',
        'cash',
        'ordered_at',
        '2026-11-10T15:00:00Z',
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
        'financial_revision',
        1,
        'last_financial_operation_key',
        'op-f2-2',
        'pos_update_time',
        '2026-11-10T15:00:00Z',
        'content_hash',
        repeat('22', 32),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l-f2-2',
            'item_id',
            'pos-f2-shrimp',
            'item_name',
            'F2 Shrimp',
            'size_name',
            null,
            'quantity',
            1,
            'line_total',
            150,
            'options',
            '[]'::jsonb
          )
        )
      ),
      jsonb_build_object(
        'id',
        'ord-f2-cancel',
        'order_number',
        2003,
        'shift_id',
        'shift-f2-2',
        'status',
        'canceled',
        'order_type',
        'hall',
        'payment_type',
        'cash',
        'ordered_at',
        '2026-11-12T15:00:00Z',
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
        'financial_revision',
        1,
        'last_financial_operation_key',
        'op-f2-3',
        'pos_update_time',
        '2026-11-12T15:00:00Z',
        'content_hash',
        repeat('33', 32),
        'lines',
        jsonb_build_array(
          jsonb_build_object(
            'line_id',
            'l-f2-3',
            'item_id',
            'pos-f2-shrimp',
            'item_name',
            'F2 Shrimp',
            'size_name',
            null,
            'quantity',
            1,
            'line_total',
            150,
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

select
  pg_temp.assert_f2_clean ('POS orders via run_accounting_work');

select
  pg_temp.set_stage ('order_disposition');

select
  app.set_order_disposition (
    'f2000000-0000-4000-8000-000000000110',
    'ord-f2-cancel',
    'not_made',
    (
      select
        token
      from
        app.order_decision_queue
      where
        order_id = 'ord-f2-cancel'
    ),
    'f2 flip',
    null
  );

select
  pg_temp.assert_f2_clean ('set_order_disposition');

-- 8. Forward count (surplus, shortage, zero-delta) at 2026-11-15T13:00:00Z
select
  pg_temp.pin_time ('2026-11-15 13:00:00+00');

select
  pg_temp.set_stage ('forward_count');

do $$
declare
  v_res jsonb;
  v_shrimp_qty numeric;
begin
  select on_hand_qty into v_shrimp_qty from app.item_balances where item_id = 'f2000000-0000-4000-8000-000000000001';
  v_res := app.record_count (
    jsonb_build_object(
      'request_id', 'f2000000-0000-4000-8000-000000000111',
      'counted_at', '2026-11-15T13:00:00Z',
      'frequency', 'daily',
      'lines', jsonb_build_array(
        jsonb_build_object('item_id', 'f2000000-0000-4000-8000-000000000001', 'counted_qty', (v_shrimp_qty - 1)::text, 'expected_base_unit', 'kg'),
        jsonb_build_object('item_id', 'f2000000-0000-4000-8000-000000000003', 'counted_qty', '15', 'expected_base_unit', 'kg'),
        jsonb_build_object('item_id', 'f2000000-0000-4000-8000-000000000004', 'counted_qty', (select on_hand_qty::text from app.item_balances where item_id = 'f2000000-0000-4000-8000-000000000004'), 'expected_base_unit', 'kg')
      )
    )
  );
  if v_res ->> 'status' = 'waiting_for_sync' then
    perform pg_temp.sync_pos (
      jsonb_build_array(
        jsonb_build_object('id', 'shift-f2-1', 'opened_at', '2026-11-10T09:00:00Z', 'closed_at', '2026-11-10T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-11-10T22:00:00Z'),
        jsonb_build_object('id', 'shift-f2-2', 'opened_at', '2026-11-12T08:00:00Z', 'closed_at', '2026-11-12T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-11-12T22:00:00Z')
      ),
      '[]'::jsonb,
      jsonb_build_object('from', '2026-11-01T00:00:00Z')
    );
    v_res := app.record_count (
      jsonb_build_object(
        'request_id', 'f2000000-0000-4000-8000-000000000111',
        'counted_at', '2026-11-15T13:00:00Z',
        'frequency', 'daily',
        'lines', jsonb_build_array(
          jsonb_build_object('item_id', 'f2000000-0000-4000-8000-000000000001', 'counted_qty', (v_shrimp_qty - 1)::text, 'expected_base_unit', 'kg'),
          jsonb_build_object('item_id', 'f2000000-0000-4000-8000-000000000003', 'counted_qty', '15', 'expected_base_unit', 'kg'),
          jsonb_build_object('item_id', 'f2000000-0000-4000-8000-000000000004', 'counted_qty', (select on_hand_qty::text from app.item_balances where item_id = 'f2000000-0000-4000-8000-000000000004'), 'expected_base_unit', 'kg')
        )
      )
    );
  end if;
  if v_res ->> 'status' <> 'posted' then
    raise exception 'forward count expected posted, got %', v_res;
  end if;
end;
$$;

select
  pg_temp.assert_f2_clean ('forward record_count');

-- 9. Backdated purchase before the count (re-derives count anchor via count_compensation)
select
  pg_temp.set_stage ('backdated_before_count');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000112',
      'purchased_at',
      '2026-11-14T08:00:00Z',
      'supplier',
      'f2-sup',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000001',
          'quantity',
          '3',
          'unit',
          'kg',
          'amount_paid',
          '330.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('backdated purchase re-deriving count');

-- 10. Multi-line forward batch with a deficit and its cover in ONE batch
-- salmon currently has 2 kg @ 10.00. Sale of 7 kg opens a 5 kg deficit,
-- followed in the SAME batch by a purchase of 6 kg @ 20.00 that covers it.
select
  pg_temp.set_stage ('forward_multi_deficit_cover');

select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f2000000-0000-4000-8000-000000000005',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-13T10:00:00Z',
        'quantity',
        7,
        'shift_id',
        'shift-f2-2'
      ),
      jsonb_build_object(
        'item_id',
        'f2000000-0000-4000-8000-000000000005',
        'movement_type',
        'purchase',
        'occurred_at',
        '2026-11-13T10:05:00Z',
        'quantity',
        6,
        'unit_cost',
        20,
        'shift_id',
        'shift-f2-2'
      )
    )
  );

select
  pg_temp.assert_f2_clean ('forward multi-line deficit+cover batch');

-- 11. Multi-line backdated batch with a deficit and its cover in ONE batch
-- Insert a later movement first so the next batch is backdated.
select
  pg_temp.set_stage ('backdated_multi_setup');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000113',
      'purchased_at',
      '2026-11-14T10:00:00Z',
      'supplier',
      'f2-sup',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000005',
          'quantity',
          '2',
          'unit',
          'kg',
          'amount_paid',
          '50.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  pg_temp.set_stage ('backdated_multi_deficit_cover');

select
  app.post_movements_internal (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f2000000-0000-4000-8000-000000000005',
        'movement_type',
        'sale',
        'occurred_at',
        '2026-11-13T12:00:00Z',
        'quantity',
        5,
        'shift_id',
        'shift-f2-2'
      ),
      jsonb_build_object(
        'item_id',
        'f2000000-0000-4000-8000-000000000005',
        'movement_type',
        'purchase',
        'occurred_at',
        '2026-11-13T12:05:00Z',
        'quantity',
        6,
        'unit_cost',
        30,
        'shift_id',
        'shift-f2-2'
      )
    )
  );

select
  pg_temp.assert_f2_clean ('backdated multi-line deficit+cover batch');

-- 12. Closed-period movement with a quantity (insert_closed_movement -> finish_closed_cause)
-- Advance clock > 35 days past 2026-11-15 so 2026-11-13 is closed.
select
  pg_temp.pin_time ('2026-12-25 12:00:00+00');

select
  pg_temp.set_stage ('closed_period_quantity');

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      'f2000000-0000-4000-8000-000000000114',
      'purchased_at',
      '2026-11-13T14:00:00Z',
      'supplier',
      'f2-sup',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          'f2000000-0000-4000-8000-000000000005',
          'quantity',
          '4',
          'unit',
          'kg',
          'amount_paid',
          '160.00',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  pg_temp.assert_f2_clean ('closed-period quantity movement');

-- Verify zero mid-run fallback branches were reached across all writers.
select
  is (
    coalesce(
      (
        select
          jsonb_agg(
            jsonb_build_object(
              'stage',
              stage,
              'branch',
              branch,
              'detail',
              detail
            )
            order by
              id
          )
        from
          f2_fallbacks
      ),
      '[]'::jsonb
    ),
    '[]'::jsonb,
    '[F2] zero legacy fallback branches reached across all writers'
  );

-- Verify we actually created settlements, pieces, counts, and closed movements.
select
  cmp_ok (
    (
      select
        count(*)
      from
        app.deficit_settlements
      where
        settled_qty > 0
    ),
    '>=',
    2::bigint,
    '[F2] real settlements were created'
  );

select
  cmp_ok (
    (
      select
        count(*)
      from
        app.accounting_piece_keys
      where
        origin_kind = 'count_anchor'
    ),
    '>=',
    3::bigint,
    '[F2] count_anchor pieces were created and reused'
  );

select
  cmp_ok (
    (
      select
        count(*)
      from
        app.stock_movements
      where
        movement_type = 'closed_period'
        and quantity <> 0
    ),
    '>=',
    1::bigint,
    '[F2] closed-period quantity movement was created'
  );

select
  *
from
  finish ();

rollback;
