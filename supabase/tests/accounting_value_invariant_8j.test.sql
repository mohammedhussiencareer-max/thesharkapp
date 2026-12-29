-- PR 63 round 8j: unified value invariant V0, B1, B2 (F13a/F13b), V0 transition
-- types ("21 residuals"), writer gap (assert_not_before_opening), and LATER #4/#5.
begin;

select
  no_plan ();

select
  set_config('app.test_clock', '2026-10-01 12:00:00+00', true);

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
    '8e000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8j@theshark.test',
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
  ('8e000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"8e000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

create function pg_temp.bal (p_item uuid) returns jsonb language sql as $$
  select jsonb_build_array(
    on_hand_qty::numeric,
    on_hand_value::numeric,
    avg_cost::numeric,
    has_uncovered_deficit
  )
  from app.item_balances
  where item_id = p_item;
$$;

create function pg_temp.audit_count () returns bigint language sql as $$
  select count(*) from app.audit_accounting_state ();
$$;

create function pg_temp.v0_ok (p_item uuid) returns boolean language plpgsql as $$
declare
  v_bal app.item_balances;
  v_uq numeric(20, 6);
  v_uv numeric(14, 2);
begin
  select * into v_bal from app.item_balances where item_id = p_item;
  if not found then
    return true;
  end if;
  select coalesce(sum(qty_uncovered), 0), coalesce(sum(value_uncovered), 0)
  into v_uq, v_uv
  from app.provisional_deficits
  where item_id = p_item and qty_uncovered > 0;

  if v_bal.on_hand_qty <= 0 then
    return v_bal.on_hand_value = -v_uv and (v_bal.on_hand_qty < 0 or v_uq = 0);
  else
    return v_uq = 0
      and v_bal.on_hand_value >= 0
      and v_bal.avg_cost = round(v_bal.on_hand_value / v_bal.on_hand_qty, 6);
  end if;
end;
$$;

create function pg_temp.forced_replay_noop (p_item uuid) returns boolean language plpgsql as $$
declare
  v_b_mov bigint;
  v_a_mov bigint;
  v_b_rev bigint;
  v_a_rev bigint;
  v_b_bal jsonb;
  v_a_bal jsonb;
begin
  select count(*) into v_b_mov from app.stock_movements where item_id = p_item;
  select count(*) into v_b_rev from app.period_revisions where item_id = p_item;
  v_b_bal := pg_temp.bal (p_item);

  insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
  select cp.id, '8j_forced_full'
  from app.replay_checkpoints cp
  where cp.item_id = p_item
    and not exists (
      select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id
    );

  perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);

  select count(*) into v_a_mov from app.stock_movements where item_id = p_item;
  select count(*) into v_a_rev from app.period_revisions where item_id = p_item;
  v_a_bal := pg_temp.bal (p_item);

  return v_b_mov = v_a_mov and v_b_rev = v_a_rev and v_b_bal = v_a_bal;
end;
$$;

create function pg_temp.map_pos (p_pos text, p_item uuid) returns void language plpgsql as $$
declare
  v_tok text;
  v_cid bigint;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb)
  returning id into v_cid;

  if not exists (
    select 1 from app.item_loss_versions where item_id = p_item and superseded_change_id is null
  ) then
    insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
    values ('2000-01-01 00:00:00+00', v_cid, p_item, 0);
  end if;

  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8j');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8j');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid (), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8j');

  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8j');
  end if;
end;
$$;

create function pg_temp.drain () returns void language plpgsql as $$
declare
  v_i integer;
  v_head jsonb;
  v_res jsonb;
begin
  for v_i in 1..40 loop
    if exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
      v_res := app.run_accounting_work (gen_random_uuid (), 1, null, null);
      continue;
    end if;
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    v_res := app.run_accounting_work (gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::int);
    exit when v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated');
  end loop;
end;
$$;

create function pg_temp.sync_pos (
  p_shifts jsonb,
  p_orders jsonb,
  p_scope jsonb default null
) returns bigint language plpgsql as $$
declare
  v_run bigint;
begin
  v_run := app.start_pos_sync_run (case when p_scope is not null then 'window35' else 'recent' end);
  perform app.ingest_pos_batch (v_run, p_shifts, p_orders, p_scope);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set
    started_at = greatest(r.started_at, clock_timestamp(),
      coalesce((select max(cr.prepared_at) from app.stock_count_requests cr), r.started_at) + interval '1 second',
      coalesce((select max(s.close_recorded_at) from app.pos_shifts s), r.started_at) + interval '1 second'),
    finished_at = greatest(r.finished_at, clock_timestamp(),
      coalesce((select max(cr.prepared_at) from app.stock_count_requests cr), r.finished_at) + interval '1 second',
      coalesce((select max(s.close_recorded_at) from app.pos_shifts s), r.finished_at) + interval '1 second')
  where r.id = v_run;
  return v_run;
end;
$$;

create function pg_temp.buy (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_paid numeric
) returns void language plpgsql as $$
begin
  perform app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'purchased_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg',
      'amount_paid', p_paid::text, 'expected_base_unit', 'kg', 'expected_factor', '1'
    ))
  ));
end;
$$;

create function pg_temp.waste (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_pred bigint default null
) returns bigint language plpgsql as $$
declare
  v_payload jsonb;
begin
  if p_qty = 0 then
    v_payload := jsonb_build_object('predecessor_id', p_pred::text, 'lines', '[]'::jsonb);
  else
    v_payload := jsonb_build_object(
      'occurred_at', p_at,
      'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg'))
    );
    if p_pred is not null then
      v_payload := v_payload || jsonb_build_object('predecessor_id', p_pred::text);
    end if;
  end if;
  return (app.record_waste (gen_random_uuid (), v_payload) ->> 'document_id')::bigint;
end;
$$;

create function pg_temp.do_count (p_item uuid, p_at text, p_actual numeric) returns jsonb language plpgsql as $$
declare
  v_req uuid := gen_random_uuid ();
  v_payload jsonb;
  v_res jsonb;
  v_shifts jsonb;
begin
  v_payload := jsonb_build_object(
    'request_id', v_req,
    'frequency', 'daily',
    'counted_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'counted_qty', p_actual::text, 'expected_base_unit', 'kg'
    ))
  );
  v_res := app.record_count (v_payload);
  if v_res ->> 'status' = 'waiting_for_sync' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', s.id,
      'opened_at', to_char(s.opened_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'closed_at', to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'is_active', s.is_active,
      'pos_update_time', to_char(coalesce(s.closed_at, s.opened_at) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'transactions', '[]'::jsonb
    )), '[]'::jsonb) into v_shifts from app.pos_shifts s;
    perform pg_temp.sync_pos (v_shifts, '[]'::jsonb, jsonb_build_object('from', '2026-09-01T00:00:00Z'));
    v_res := app.record_count (v_payload);
  end if;
  return v_res;
end;
$$;

-- ============================================================================
-- Shared inventory setup (activated at 2026-10-01T08:00:00Z)
-- ============================================================================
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
    '8e000000-0000-4000-8000-000000000001',
    '8j-b1-a1',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000002',
    '8j-b1-a2',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000003',
    '8j-b1-a3',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000011',
    '8j-f13a',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000012',
    '8j-f13b',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000021',
    '8j-v0-q6-void',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000022',
    '8j-v0-q6-cnt',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000023',
    '8j-v0-ord-inwin',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000024',
    '8j-v0-closed-out',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000025',
    '8j-v0-closed-val',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000026',
    '8j-v0-zero-rep',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000031',
    '8j-wg-zero',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000032',
    '8j-wg-norm',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000038',
    '8j-wg-zero-open',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000033',
    '8j-wg-mix-zero',
    'fish_mixed',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000035',
    '8j-wg-mix-norm',
    'fish_mixed',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000041',
    '8j-later4-item',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8e000000-0000-4000-8000-000000000051',
    '8j-later5-item',
    'seafood',
    'kg',
    'daily',
    0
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
    '8e000000-0000-4000-8000-000000000034',
    '8j-wg-sz-zero',
    'fish_size',
    'kg',
    'daily',
    0,
    '8e000000-0000-4000-8000-000000000033'
  ),
  (
    '8e000000-0000-4000-8000-000000000036',
    '8j-wg-sz-norm',
    'fish_size',
    'kg',
    'daily',
    0,
    '8e000000-0000-4000-8000-000000000035'
  );

do $$
begin
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000001', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000002', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000003', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000011', 35.20, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000012', 35.20, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000021', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000022', 35.20, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000023', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000024', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000025', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000026', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000031', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000038', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000041', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8e000000-0000-4000-8000-000000000051', 10, null, null, 'kg|seafood||');

  perform pg_temp.map_pos ('pos-8j-a1', '8e000000-0000-4000-8000-000000000001');
  perform pg_temp.map_pos ('pos-8j-a2', '8e000000-0000-4000-8000-000000000002');
  perform pg_temp.map_pos ('pos-8j-a3', '8e000000-0000-4000-8000-000000000003');
  perform pg_temp.map_pos ('pos-8j-ord', '8e000000-0000-4000-8000-000000000023');
  perform pg_temp.map_pos ('pos-8j-l5', '8e000000-0000-4000-8000-000000000051');
end;
$$;

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8e000000-0000-4000-8000-000000000032',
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
      ),
      jsonb_build_object(
        'item_id',
        '8e000000-0000-4000-8000-000000000035',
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
      ),
      jsonb_build_object(
        'item_id',
        '8e000000-0000-4000-8000-000000000036',
        'quantity',
        '1',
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
    array[
      '8e000000-0000-4000-8000-000000000001',
      '8e000000-0000-4000-8000-000000000002',
      '8e000000-0000-4000-8000-000000000003',
      '8e000000-0000-4000-8000-000000000011',
      '8e000000-0000-4000-8000-000000000012',
      '8e000000-0000-4000-8000-000000000021',
      '8e000000-0000-4000-8000-000000000022',
      '8e000000-0000-4000-8000-000000000023',
      '8e000000-0000-4000-8000-000000000024',
      '8e000000-0000-4000-8000-000000000025',
      '8e000000-0000-4000-8000-000000000026',
      '8e000000-0000-4000-8000-000000000031',
      '8e000000-0000-4000-8000-000000000038',
      '8e000000-0000-4000-8000-000000000033',
      '8e000000-0000-4000-8000-000000000034',
      '8e000000-0000-4000-8000-000000000041',
      '8e000000-0000-4000-8000-000000000051'
    ]::uuid[]
  );

-- Drain pre-activation config spans cleanly
select
  pg_temp.drain ();

-- ============================================================================
-- [8j-WG] Writer gap: assert_not_before_opening (explicit-zero & normal items)
-- ============================================================================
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
    '8e000000-0000-4000-8000-000000000037',
    '8j-wg-post-act',
    'seafood',
    'kg',
    'daily',
    0
  );

select
  throws_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000031', '2026-10-01T07:00:00Z', 2, 20)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_purchase rejects explicit-zero item dated before stock_started_at'
  );

select
  throws_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000032', '2026-10-01T07:00:00Z', 2, 20)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_purchase rejects normal item dated before stock_started_at'
  );

select
  throws_ok (
    $$select pg_temp.waste('8e000000-0000-4000-8000-000000000031', '2026-10-01T07:00:00Z', 1)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_waste rejects explicit-zero item dated before stock_started_at'
  );

select
  throws_ok (
    $$select pg_temp.waste('8e000000-0000-4000-8000-000000000032', '2026-10-01T07:00:00Z', 1)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_waste rejects normal item dated before stock_started_at'
  );

select
  throws_ok (
    $$select pg_temp.do_count('8e000000-0000-4000-8000-000000000031', '2026-10-01T07:00:00Z', 1)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_count rejects explicit-zero item dated before stock_started_at'
  );

select
  throws_ok (
    $$select pg_temp.do_count('8e000000-0000-4000-8000-000000000032', '2026-10-01T07:00:00Z', 4)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_count rejects normal item dated before stock_started_at'
  );

select
  throws_ok (
    $$select app.record_sort(jsonb_build_object(
    'request_id', gen_random_uuid(),
    'mixed_item_id', '8e000000-0000-4000-8000-000000000033',
    'occurred_at', '2026-10-01T07:00:00Z',
    'qty_taken', '1',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8e000000-0000-4000-8000-000000000034', 'quantity', '1'))
  ))$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_sort rejects explicit-zero mixed/size items dated before stock_started_at'
  );

select
  throws_ok (
    $$select app.record_sort(jsonb_build_object(
    'request_id', gen_random_uuid(),
    'mixed_item_id', '8e000000-0000-4000-8000-000000000035',
    'occurred_at', '2026-10-01T07:00:00Z',
    'qty_taken', '1',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8e000000-0000-4000-8000-000000000036', 'quantity', '1'))
  ))$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_sort rejects normal mixed/size items dated before stock_started_at'
  );

select
  throws_ok (
    $$select app.record_opening_stock(
    '2026-10-01T07:00:00Z',
    jsonb_build_array(jsonb_build_object(
      'item_id', '8e000000-0000-4000-8000-000000000038',
      'quantity', '1', 'unit', 'kg', 'unit_cost', '10',
      'expected_base_unit', 'kg', 'expected_factor', '1'
    )),
    gen_random_uuid()
  )$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_opening_stock rejects explicit-zero item dated before stock_started_at'
  );

select
  throws_ok (
    $$select app.record_opening_stock(
    '2026-10-01T07:00:00Z',
    jsonb_build_array(jsonb_build_object(
      'item_id', '8e000000-0000-4000-8000-000000000037',
      'quantity', '1', 'unit', 'kg', 'unit_cost', '10',
      'expected_base_unit', 'kg', 'expected_factor', '1'
    )),
    gen_random_uuid()
  )$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] record_opening_stock rejects post-activation item dated before stock_started_at'
  );

-- Control: movements dated AT stock_started_at succeed for explicit-zero item
select
  lives_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000038', '2026-10-01T08:00:00Z', 2, 20)$$,
    '[8j-WG] record_purchase at stock_started_at succeeds for explicit-zero item'
  );

-- ============================================================================
-- [8j-T3] In-window order reduction with Q6 V > P ending at qty = 0
-- ============================================================================
-- Day 1: order sale 4 -> opens deficit 4 @ 10 = 40; buy 2 @ 30 = 60 settles 2/20 (A=-40),
-- so order recognized cost = 40 + 40 = 80 (20/unit), remaining deficit = 2/20, stock -2/-20.
-- Cancel order to 2 prepared (return 2 @ 40.00): Q6 cancels deficit 2/20 using 40.00 ->
-- P - V = 20 - 40 = -20.00 -> H = K = -20.00 (COGS +20.00), stock 0/0.00 (no +20 residual!).
do $$
begin
  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8j-t3', 'opened_at', '2026-10-01T08:00:00Z', 'closed_at', '2026-10-01T20:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T20:00:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(jsonb_build_object(
      'id', 'ord-8j-t3', 'order_number', 8301, 'shift_id', 'sh-8j-t3', 'status', 'complete',
      'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:00:00Z',
      'subtotal', 400, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 400,
      'financial_revision', 1, 'last_financial_operation_key', 'op-8j-t3-1', 'pos_update_time', '2026-10-01T09:05:00Z',
      'content_hash', repeat('31', 32),
      'lines', jsonb_build_array(jsonb_build_object(
        'line_id', 'l1', 'item_id', 'pos-8j-ord', 'item_name', 'pos-8j-ord', 'size_name', null,
        'quantity', 4, 'unit_price', 100, 'line_total', 400, 'options', '[]'::jsonb
      ))
    )),
    null
  );
  perform pg_temp.drain ();
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000023', '2026-10-01T10:00:00Z', 2, 60);

  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8j-t3', 'opened_at', '2026-10-01T08:00:00Z', 'closed_at', '2026-10-01T20:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T20:01:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(jsonb_build_object(
      'id', 'ord-8j-t3', 'order_number', 8301, 'shift_id', 'sh-8j-t3', 'status', 'canceled',
      'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:00:00Z',
      'subtotal', 200, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 200,
      'financial_revision', 2, 'last_financial_operation_key', 'op-8j-t3-2', 'pos_update_time', '2026-10-01T11:05:00Z',
      'content_hash', repeat('32', 32),
      'lines', jsonb_build_array(jsonb_build_object(
        'line_id', 'l1', 'item_id', 'pos-8j-ord', 'item_name', 'pos-8j-ord', 'size_name', null,
        'quantity', 2, 'unit_price', 100, 'line_total', 200, 'options', '[]'::jsonb
      ))
    )),
    null
  );
  perform pg_temp.drain ();
end;
$$;

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000023'),
    '[0,0,30,false]'::jsonb,
    '[8j-T3] in-window order reduction with Q6 V > P ends at 0/0.00 (no positive residual)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000023'),
    '[8j-T3] V0 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000023'),
    '[8j-T3] forced full replay is a no-op'
  );

-- ============================================================================
-- Day 1 setup for B1, B2 (F13a/F13b), T1, T2, T4, T5, T6, LATER #4, LATER #5
-- ============================================================================
create temp table t_docs (lbl text primary key, id bigint) on
commit
drop;

do $$
declare
  v_item uuid;
begin
  -- B1 items A1, A2, A3 + LATER #5 item
  foreach v_item in array array[
    '8e000000-0000-4000-8000-000000000001'::uuid,
    '8e000000-0000-4000-8000-000000000002'::uuid,
    '8e000000-0000-4000-8000-000000000003'::uuid,
    '8e000000-0000-4000-8000-000000000051'::uuid
  ] loop
    perform pg_temp.buy (v_item, '2026-10-01T09:00:00Z', 10, 1000);
    insert into t_docs values (v_item::text, pg_temp.waste (v_item, '2026-10-01T11:00:00Z', 10));
    perform pg_temp.buy (v_item, '2026-10-01T11:30:00Z', 10, 100);
  end loop;

  -- B2 F13a, F13b, and T2 (same setup as F13b + COUNT actual=0)
  insert into t_docs values
    ('f13a_1', pg_temp.waste ('8e000000-0000-4000-8000-000000000011', '2026-10-01T10:00:00Z', 7)),
    ('f13b_1', pg_temp.waste ('8e000000-0000-4000-8000-000000000012', '2026-10-01T10:00:00Z', 7)),
    ('t2_1',   pg_temp.waste ('8e000000-0000-4000-8000-000000000022', '2026-10-01T10:00:00Z', 7));
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000011', '2026-10-01T11:00:00Z', 2, 20);
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000012', '2026-10-01T11:00:00Z', 2, 20);
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000022', '2026-10-01T11:00:00Z', 2, 20);

  -- T1: Closed waste correction down / void with Q6 V > P ending at qty = 0
  -- Waste 5 @ 10 = 50 -> buy 3 @ 30 = 90 settles 3/30 (A = -60, waste = 110, D = 2/20, stock -2/-20).
  insert into t_docs values
    ('t1_1', pg_temp.waste ('8e000000-0000-4000-8000-000000000021', '2026-10-01T09:00:00Z', 5));
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000021', '2026-10-01T10:00:00Z', 3, 90);

  -- T4: Backdated purchase repricing stock BEFORE a fixed closed-period outflow draining stock
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000024', '2026-10-01T09:00:00Z', 5, 50);
  insert into t_docs values
    ('t4_1', pg_temp.waste ('8e000000-0000-4000-8000-000000000024', '2026-10-01T10:00:00Z', 5));
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000024', '2026-10-01T11:00:00Z', 5, 50);

  -- T5: Closed value-only correction on negative stock (waste 2 @ 10 -> -2/-20)
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000025', '2026-10-01T09:00:00Z', 2);

  -- T6: Non-dependent zero-qty closed_period row replayed after backdated outflow
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000026', '2026-10-01T09:00:00Z', 5, 50);

  -- LATER #4 item (mappings added AFTER activation to create an undrained config span!)
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000041', '2026-10-01T09:00:00Z', 10, 1000);
  insert into t_docs values
    ('l4_1', pg_temp.waste ('8e000000-0000-4000-8000-000000000041', '2026-10-01T11:00:00Z', 10));
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000041', '2026-10-01T11:30:00Z', 10, 100);
end;
$$;

-- ============================================================================
-- Day 40 (2026-11-10): closed-period operations
-- ============================================================================
select
  set_config('app.test_clock', '2026-11-10 12:00:00+00', true);

-- Closed-period waste dated before stock_started_at must also be rejected
select
  throws_ok (
    $$select pg_temp.waste('8e000000-0000-4000-8000-000000000031', '2026-10-01T07:00:00Z', 1)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] closed-period record_waste rejects explicit-zero item dated before stock_started_at'
  );

select
  throws_ok (
    $$select pg_temp.waste('8e000000-0000-4000-8000-000000000032', '2026-10-01T07:00:00Z', 1)$$,
    'P0001',
    'movement is before opening stock',
    '[8j-WG] closed-period record_waste rejects normal item dated before stock_started_at'
  );

do $$
declare
  v_item uuid;
  v_t6_buy bigint;
begin
  -- B1 + LATER #5: closed partial return 10 -> 5 (5/500)
  foreach v_item in array array[
    '8e000000-0000-4000-8000-000000000001'::uuid,
    '8e000000-0000-4000-8000-000000000002'::uuid,
    '8e000000-0000-4000-8000-000000000003'::uuid,
    '8e000000-0000-4000-8000-000000000051'::uuid
  ] loop
    perform pg_temp.waste (v_item, '2026-10-01T11:00:00Z', 5, (select id from t_docs where lbl = v_item::text));
  end loop;

  -- B2 F13a, F13b, T2: closed waste increase 7 -> 12
  insert into t_docs values
    ('f13a_2', pg_temp.waste ('8e000000-0000-4000-8000-000000000011', '2026-10-01T10:00:00Z', 12, (select id from t_docs where lbl = 'f13a_1'))),
    ('f13b_2', pg_temp.waste ('8e000000-0000-4000-8000-000000000012', '2026-10-01T10:00:00Z', 12, (select id from t_docs where lbl = 'f13b_1'))),
    ('t2_2',   pg_temp.waste ('8e000000-0000-4000-8000-000000000022', '2026-10-01T10:00:00Z', 12, (select id from t_docs where lbl = 't2_1')));

  -- T1: closed waste correction 5 -> 3 (returns 2 units @ 22.00 = 44.00; Q6 cancels D=2/20 ->
  -- P - V = 20 - 44 = -24.00 -> H = K = -24.00, stock 0/0.00!)
  insert into t_docs values
    ('t1_2', pg_temp.waste ('8e000000-0000-4000-8000-000000000021', '2026-10-01T09:00:00Z', 3, (select id from t_docs where lbl = 't1_1')));

  -- T4: closed waste increase 5 -> 10 (posts fixed closed_period outflow -5/-50 draining 5/50 to 0/0)
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000024', '2026-10-01T10:00:00Z', 10, (select id from t_docs where lbl = 't4_1'));

  -- T5: closed_allocation with v_on_qty = -2 < 0 and p_affected_qty = 0 (LATER #2)
  perform app.post_closed_document_correction (
    gen_random_uuid (), '8e000000-0000-4000-8000-000000000025', null,
    -25.00, 0, 0, 'purchase', 't5-neg', 'purchase', null, null, null
  );

  -- T6: non-dependent zero-qty closed_period debit -30 on 5/50 -> leaves 5/20
  select sm.id into v_t6_buy
  from app.stock_movements sm
  where sm.item_id = '8e000000-0000-4000-8000-000000000026' and sm.movement_type = 'purchase'
  limit 1;
  perform app.post_closed_document_correction (
    gen_random_uuid (), '8e000000-0000-4000-8000-000000000026', v_t6_buy,
    -30.00, 0, 5, 'purchase', v_t6_buy::text, 'purchase', null, null, null
  );
end;
$$;

-- Check T1 (closed waste correction down with Q6 V > P -> 0/0.00)
select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000021'),
    '[0,0,30,false]'::jsonb,
    '[8j-T1] closed waste correction down (Q6 V=44 > P=20) ends at 0/0.00 (no +24 residual)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000021'),
    '[8j-T1] V0 holds after closed return'
  );

-- T1 continuation: closed waste void (3 -> 0) returns 3/66.00 to shelf (3/66.00, avg 22.00)
select
  pg_temp.waste (
    '8e000000-0000-4000-8000-000000000021',
    '2026-10-01T09:00:00Z',
    0,
    (
      select
        id
      from
        t_docs
      where
        lbl = 't1_2'
    )
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000021'),
    '[3,66,22,false]'::jsonb,
    '[8j-T1] subsequent closed waste void lands at 3/66.00 (avg 22.00)'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000021'),
    '[8j-T1] forced full replay is a no-op'
  );

-- Check T5 (closed_allocation on negative stock with p_affected_qty = 0, both signs)
select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000025'),
    '[-2,-20,0,true]'::jsonb,
    '[8j-T5] closed_allocation with qty < 0 and affected_qty = 0 obeys V0 for -25.00 (held=0, stock stays -2/-20)'
  );

select
  app.post_closed_document_correction (
    gen_random_uuid(),
    '8e000000-0000-4000-8000-000000000025',
    null,
    25.00,
    0,
    0,
    'purchase',
    't5-pos',
    'purchase',
    null,
    null,
    null
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000025'),
    '[-2,-20,0,true]'::jsonb,
    '[8j-T5] closed_allocation with qty < 0 and affected_qty = 0 obeys V0 for +25.00 (held=0, stock stays -2/-20)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000025'),
    '[8j-T5] V0 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000025'),
    '[8j-T5] forced full replay is a no-op'
  );

-- ============================================================================
-- Day 41 (2026-11-11): B2 Day 41 + T4 + T6 backdated in-window operations
-- ============================================================================
select
  set_config('app.test_clock', '2026-11-11 12:00:00+00', true);

do $$
begin
  -- B2 F13a, F13b, T2 Day 41: partial return 12 -> 7 (5/102.50, Q6 cancels D1 5/176 -> K=+73.50)
  insert into t_docs values
    ('f13a_3', pg_temp.waste ('8e000000-0000-4000-8000-000000000011', '2026-10-01T10:00:00Z', 7, (select id from t_docs where lbl = 'f13a_2'))),
    ('f13b_3', pg_temp.waste ('8e000000-0000-4000-8000-000000000012', '2026-10-01T10:00:00Z', 7, (select id from t_docs where lbl = 'f13b_2'))),
    ('t2_3',   pg_temp.waste ('8e000000-0000-4000-8000-000000000022', '2026-10-01T10:00:00Z', 7, (select id from t_docs where lbl = 't2_2')));

  -- T4: backdated purchase 5@30 (150) + waste 5 (-100) on Nov 9 -> stock before Nov 10 fixed closed
  -- outflow (-5/-50) becomes 5/100; V0 adjusts Nov 10 closed outflow to -100 via cost_adjustment -50 -> 0/0.00!
  perform pg_temp.buy ('8e000000-0000-4000-8000-000000000024', '2026-11-09T09:00:00Z', 5, 150);
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000024', '2026-11-09T10:00:00Z', 5);

  -- T6: backdated waste 5 on Nov 9 leaves 0/0 before Nov 10's non-dependent zero-qty closed_period -30 ->
  -- replay caps zero-qty row to 0 via cost_adjustment +30 in cogs -> 0/0.00!
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000026', '2026-11-09T10:00:00Z', 5);
end;
$$;

-- Check B2 Day 41
select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000011'),
    '[-5,-50,10,true]'::jsonb,
    '[8j-B2] Day 41: K=+73.50 (COGS -73.50), stock -5/-50.00'
  );

-- Check T4
select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000024'),
    '[0,0,20,false]'::jsonb,
    '[8j-T4] backdated purchase repricing stock before fixed closed outflow drains cleanly to 0/0.00'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000024'),
    '[8j-T4] V0 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000024'),
    '[8j-T4] forced full replay is a no-op'
  );

-- Check T6
select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000026'),
    '[0,0,10,false]'::jsonb,
    '[8j-T6] non-dependent zero-qty closed_period row replayed after backdated outflow obeys V0 (0/0.00)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000026'),
    '[8j-T6] V0 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000026'),
    '[8j-T6] forced full replay is a no-op'
  );

select
  lives_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000026', '2026-11-11T11:00:00Z', 1, 10)$$,
    '[8j-T6] following ordinary purchase succeeds cleanly'
  );

-- ============================================================================
-- Day 42 (2026-11-12): B2 F13a, F13b, and T2 (Q6 V > P + COUNT actual=0)
-- ============================================================================
select
  set_config('app.test_clock', '2026-11-12 12:00:00+00', true);

do $$
begin
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000011', '2026-10-01T10:00:00Z', 1, (select id from t_docs where lbl = 'f13a_3'));
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000012', '2026-10-01T10:00:00Z', 3, (select id from t_docs where lbl = 'f13b_3'));
  perform pg_temp.waste ('8e000000-0000-4000-8000-000000000022', '2026-10-01T10:00:00Z', 3, (select id from t_docs where lbl = 't2_3'));
end;
$$;

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000011'),
    '[1,20.5,20.5,false]'::jsonb,
    '[8j-B2-F13a] Day 42 balance is 1/20.50 (avg 20.50)'
  );

select
  is (
    (
      select
        jsonb_build_object(
          'cogs_day41',
          coalesce(
            sum(- pr.amount) filter (
              where
                pr.bucket = 'cogs'
                and sm.occurred_at::date = '2026-11-11'
            ),
            0
          ),
          'cogs_day42',
          coalesce(
            sum(- pr.amount) filter (
              where
                pr.bucket = 'cogs'
                and sm.occurred_at::date = '2026-11-12'
            ),
            0
          ),
          'waste_total',
          coalesce(
            sum(- pr.amount) filter (
              where
                pr.bucket = 'waste'
            ),
            0
          )
        )
      from
        app.period_revisions pr
        join app.stock_movements sm on sm.id = pr.source_movement_id
      where
        pr.item_id = '8e000000-0000-4000-8000-000000000011'
    ),
    '{"cogs_day41": -73.50, "cogs_day42": 52.50, "waste_total": 20.50}'::jsonb,
    '[8j-B2-F13a] Day 41 COGS -73.50, Day 42 COGS +52.50 at Day 42 key, waste 20.50 (conservation = 20.00)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000011'),
    '[8j-B2-F13a] V0/V2 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000011'),
    '[8j-B2-F13a] forced full replay is a no-op'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000012'),
    '[-1,-10,10,true]'::jsonb,
    '[8j-B2-F13b] Day 42 balance is -1/-10.00 (avg 10, deficit 1/10 open)'
  );

select
  is (
    (
      select
        jsonb_build_object(
          'cogs_day41',
          coalesce(
            sum(- pr.amount) filter (
              where
                pr.bucket = 'cogs'
                and sm.occurred_at::date = '2026-11-11'
            ),
            0
          ),
          'cogs_day42',
          coalesce(
            sum(- pr.amount) filter (
              where
                pr.bucket = 'cogs'
                and sm.occurred_at::date = '2026-11-12'
            ),
            0
          ),
          'waste_total',
          coalesce(
            sum(- pr.amount) filter (
              where
                pr.bucket = 'waste'
            ),
            0
          )
        )
      from
        app.period_revisions pr
        join app.stock_movements sm on sm.id = pr.source_movement_id
      where
        pr.item_id = '8e000000-0000-4000-8000-000000000012'
    ),
    '{"cogs_day41": -73.50, "cogs_day42": 42.00, "waste_total": 61.50}'::jsonb,
    '[8j-B2-F13b] Day 41 COGS -73.50, Day 42 COGS +42.00 at Day 42 key, waste 61.50 (conservation = 20.00)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000012'),
    '[8j-B2-F13b] V0 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000012'),
    '[8j-B2-F13b] forced full replay is a no-op'
  );

-- Day 43 continuation on F13b: buy 2 @ 10 -> 1/10.00 (avg 10)
select
  set_config('app.test_clock', '2026-11-13 12:00:00+00', true);

select
  pg_temp.buy (
    '8e000000-0000-4000-8000-000000000012',
    '2026-11-13T10:00:00Z',
    2,
    20
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000012'),
    '[1,10,10,false]'::jsonb,
    '[8j-B2-F13b] Day 43 buy 2@10 covers 1/10 deficit and puts 1/10.00 (avg 10) on shelf'
  );

-- T2: COUNT actual=0 after Q6 V > P leaves -1/-10.00 -> settles cleanly to 0/0.00
select
  is (
    pg_temp.do_count (
      '8e000000-0000-4000-8000-000000000022',
      '2026-11-13T11:00:00Z',
      0
    ) ->> 'status',
    'posted',
    '[8j-T2] count surplus into negative stock posts'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000022'),
    '[0,0,10,false]'::jsonb,
    '[8j-T2] count surplus to 0 after Q6 V > P ends at 0/0.00 (no positive residual)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000022'),
    '[8j-T2] V0 holds'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000022'),
    '[8j-T2] forced full replay is a no-op'
  );

-- ============================================================================
-- Day 80 (2026-12-20): B1 setup (frozen Nov 10 returns receive -450 current_date_source)
--                      + LATER #5 GUC forgery check + LATER #4 undrained span check
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-20 12:00:00+00', true);

-- LATER #5: forging app.replay_frozen=1 outside an authorized run must NOT recalculate a frozen return
do $$
declare
  v_before_cap numeric(14, 2);
  v_after_cap numeric(14, 2);
begin
  select h.cap_allocation into v_before_cap
  from app.dependent_operation_heads h
  where h.item_id = '8e000000-0000-4000-8000-000000000051' and h.operation_kind = 'return';

  perform set_config('app.replay_frozen', '1', true);
  perform set_config('app.replay_order_at', '2026-10-01 09:00:00+00', true);
  insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
  select cp.id, '8j_later5_guc_test'
  from app.replay_checkpoints cp
  where cp.item_id = '8e000000-0000-4000-8000-000000000051'
    and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);
  perform app.replay_execute (array['8e000000-0000-4000-8000-000000000051'::uuid], '[]'::jsonb, gen_random_uuid (), true);
  perform set_config('app.replay_frozen', '', true);
  perform set_config('app.replay_order_at', '', true);

  select h.cap_allocation into v_after_cap
  from app.dependent_operation_heads h
  where h.item_id = '8e000000-0000-4000-8000-000000000051' and h.operation_kind = 'return';

  if v_before_cap is distinct from v_after_cap then
    raise exception 'LATER #5: forged GUC mutated frozen cap_allocation (% -> %)', v_before_cap, v_after_cap;
  end if;
end;
$$;

select
  pass (
    '[8j-L5] replay_apply_dependent_return ignores forged app.replay_frozen GUC and reads trusted run context'
  );

-- B1: authorized historical order R on Oct 1 10:00 posts -450 current_date_source at Dec 20 12:00
do $$
begin
  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8j-b1', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(jsonb_build_object(
      'id', 'ord-8j-b1', 'order_number', 9101, 'shift_id', 'sh-8j-b1', 'status', 'complete',
      'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z',
      'subtotal', 1000, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 1000,
      'financial_revision', 1, 'last_financial_operation_key', 'op-8j-b1', 'pos_update_time', '2026-10-01T10:05:00Z',
      'content_hash', repeat('41', 32),
      'lines', jsonb_build_array(
        jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8j-a1', 'item_name', 'pos-8j-a1', 'size_name', null, 'quantity', 10, 'unit_price', 100, 'line_total', 1000, 'options', '[]'::jsonb),
        jsonb_build_object('line_id', 'l2', 'item_id', 'pos-8j-a2', 'item_name', 'pos-8j-a2', 'size_name', null, 'quantity', 10, 'unit_price', 100, 'line_total', 1000, 'options', '[]'::jsonb),
        jsonb_build_object('line_id', 'l3', 'item_id', 'pos-8j-a3', 'item_name', 'pos-8j-a3', 'size_name', null, 'quantity', 10, 'unit_price', 100, 'line_total', 1000, 'options', '[]'::jsonb)
      )
    )),
    null
  );

  delete from app.activation_history_loaded;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select ci.order_id, b.bound_at, ci.id, o.ordered_at
  from app.pos_cost_inputs ci
  join app.pos_orders o on o.id = ci.order_id
  cross join app.activation_history_bound b
  where ci.order_id = 'ord-8j-b1'
  order by ci.input_revision desc
  limit 1;

  perform pg_temp.drain ();
end;
$$;

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000001'),
    '[5,50,10,false]'::jsonb,
    '[8j-B1] pre-Dec-21 A1 balance is 5/50.00'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1] audit is 0 rows before Dec 21 backdated wastes'
  );

-- LATER #4: Map pos-8j-l4 AFTER activation (leaving an undrained config span!) and process
-- an unposted activation_history_input order through post_accumulated_closed_span.
do $$
begin
  perform pg_temp.map_pos ('pos-8j-l4', '8e000000-0000-4000-8000-000000000041');
  -- Do NOT drain spans first! Ingest the activation_history_input order so post_accumulated_closed_span runs it.
  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8j-l4', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(jsonb_build_object(
      'id', 'ord-8j-l4', 'order_number', 9102, 'shift_id', 'sh-8j-l4', 'status', 'complete',
      'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z',
      'subtotal', 1000, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 1000,
      'financial_revision', 1, 'last_financial_operation_key', 'op-8j-l4', 'pos_update_time', '2026-10-01T10:05:00Z',
      'content_hash', repeat('42', 32),
      'lines', jsonb_build_array(
        jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8j-l4', 'item_name', 'pos-8j-l4', 'size_name', null, 'quantity', 10, 'unit_price', 100, 'line_total', 1000, 'options', '[]'::jsonb)
      )
    )),
    null
  );

  delete from app.activation_history_loaded;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select ci.order_id, b.bound_at, ci.id, o.ordered_at
  from app.pos_cost_inputs ci
  join app.pos_orders o on o.id = ci.order_id
  cross join app.activation_history_bound b
  where ci.order_id = 'ord-8j-l4'
  order by ci.input_revision desc
  limit 1;

  perform pg_temp.drain ();
end;
$$;

select
  is (
    (
      select
        amount
      from
        app.recognized_class_amounts
      where
        source_kind = 'order'
        and source_id = 'ord-8j-l4'
        and item_id = '8e000000-0000-4000-8000-000000000041'
    ),
    1000.00::numeric(14, 2),
    '[8j-L4] post_accumulated_closed_span sets nested order source context so recognized_class_amounts is 1000.00'
  );

select
  is (
    (
      select
        quantity
      from
        app.recognized_contribution
      where
        source_kind = 'order'
        and source_id = 'ord-8j-l4'
        and item_id = '8e000000-0000-4000-8000-000000000041'
    ),
    10.000000::numeric(20, 6),
    '[8j-L4] recognized_contribution quantity is 10.000000'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-L4] audit is 0 rows after post_accumulated_closed_span'
  );

-- ============================================================================
-- Day 81 (2026-12-21): B1 Cases A1, A2, A3 + following ordinary purchases
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-21 12:00:00+00', true);

-- Case A1: backdated waste 5 on Dec 19 -> 0/0.00 before Dec 20's -450 -> V0 caps to 0/0.00!
select
  lives_ok (
    $$select pg_temp.waste('8e000000-0000-4000-8000-000000000001', '2026-12-19T12:00:00Z', 5)$$,
    '[8j-B1-A1] backdated waste 5 before zero-qty current_date_source debit succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000001'),
    '[0,0,100,false]'::jsonb,
    '[8j-B1-A1] balance is 0/0.00'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000001'),
    '[8j-B1-A1] V0 holds'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A1] audit is 0 rows'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000001'),
    '[8j-B1-A1] forced full replay is a no-op'
  );

select
  lives_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000001', '2026-12-21T11:00:00Z', 1, 10)$$,
    '[8j-B1-A1] following ordinary forward purchase 1@10 succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000001'),
    '[1,10,10,false]'::jsonb,
    '[8j-B1-A1] balance after buy 1@10 is 1/10.00'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A1] audit is 0 rows after purchase'
  );

-- Case A2: backdated waste 7 on Dec 19 -> -2/-200 before Dec 20's -450 -> V0 holds at -2/-200!
select
  lives_ok (
    $$select pg_temp.waste('8e000000-0000-4000-8000-000000000002', '2026-12-19T12:00:00Z', 7)$$,
    '[8j-B1-A2] backdated waste 7 before zero-qty current_date_source debit succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000002'),
    '[-2,-200,100,true]'::jsonb,
    '[8j-B1-A2] balance is -2/-200.00 (= -uncovered)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000002'),
    '[8j-B1-A2] V0 holds'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A2] audit is 0 rows'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000002'),
    '[8j-B1-A2] forced full replay is a no-op'
  );

select
  lives_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000002', '2026-12-21T11:00:00Z', 3, 30)$$,
    '[8j-B1-A2] following ordinary purchase 3@10 succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000002'),
    '[1,10,10,false]'::jsonb,
    '[8j-B1-A2] balance after buy 3@10 is 1/10.00'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A2] audit is 0 rows after purchase'
  );

-- Case A3: backdated waste 4 on Dec 19 -> 1/100 before Dec 20's -450 -> re-derived held=-90, cap=+360 -> 1/10.00!
select
  lives_ok (
    $$insert into t_docs values ('a3_w', pg_temp.waste('8e000000-0000-4000-8000-000000000003', '2026-12-19T12:00:00Z', 4))$$,
    '[8j-B1-A3] backdated waste 4 before zero-qty current_date_source debit succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000003'),
    '[1,10,10,false]'::jsonb,
    '[8j-B1-A3] balance is 1/10.00 (avg 10.00)'
  );

select
  ok (
    pg_temp.v0_ok ('8e000000-0000-4000-8000-000000000003'),
    '[8j-B1-A3] V0/V2 holds'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A3] audit is 0 rows'
  );

select
  ok (
    pg_temp.forced_replay_noop ('8e000000-0000-4000-8000-000000000003'),
    '[8j-B1-A3] forced full replay is a no-op'
  );

select
  lives_ok (
    $$select pg_temp.buy('8e000000-0000-4000-8000-000000000003', '2026-12-21T11:00:00Z', 1, 20)$$,
    '[8j-B1-A3] following ordinary purchase 1@20 succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000003'),
    '[2,30,15,false]'::jsonb,
    '[8j-B1-A3] balance after buy 1@20 is 2/30.00 (avg 15)'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A3] audit is 0 rows after purchase'
  );

-- Voiding Case A3's Dec 19 waste restores the Dec 20 cap offset back to 0 (5/50 + 1/20 = 6/70)
select
  lives_ok (
    $$select pg_temp.waste ('8e000000-0000-4000-8000-000000000003', '2026-12-19T12:00:00Z', 0, (select id from t_docs where lbl = 'a3_w'))$$,
    '[8j-B1-A3] voiding Dec 19 waste succeeds'
  );

select
  is (
    pg_temp.bal ('8e000000-0000-4000-8000-000000000003'),
    '[6,70,11.666667,false]'::jsonb,
    '[8j-B1-A3] voiding Dec 19 waste restores Dec 20 held=-450 -> 6/70.00'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j-B1-A3] audit is 0 rows after voiding Dec 19 waste'
  );

-- Final global audit check across all items in the file
select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8j] final audit_accounting_state() returns 0 rows'
  );

select
  *
from
  finish ();

rollback;
