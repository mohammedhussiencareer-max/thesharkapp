-- PR 63 Round 8l: Current-date dependent row identity (K1-K5) and LATER 3-7 deterministic tests.
--
-- Covers:
--   [8l-B1-3b]          Review repro attack3b: two historical runs on Dec 20 & Dec 21 (sealing),
--                       then ordinary sealed backdated record_purchase on Dec 22 (was 23505).
--   [8l-B1-sealed-ops]  Sealed backdated waste, waste edit/void, count, and sort after >=2 earlier
--                       current-date runs on the same dependent operation.
--   [8l-B2-1d]          Review repro attack1d: two historical runs at the EXACT same instant
--                       reusing event_position via v_cct -> audit=0 -> replay critical failure.
--   [8l-multi-hist]     Three historical orders across 3 days AND two historical orders at 1 instant.
--   [8l-B1-1b]          Review repro attack1b: two-day historical catch-up (Dec 20 & Dec 21)
--                       updating earlier cap offset + posting new cap offset in one run (was 23505).
--   [8l-K4-audit]       audit_accounting_state() detects K2/K3 violations (shared ep across runs,
--                       unlinked current_date_cap_offset, group cap sum mismatch) with 0 false positives.
--   [8l-L3]             Two unposted historical orders swept by an undrained config span: never nested
--                       in post_accumulated_closed_span, both update same deficit settlement cleanly,
--                       accounting_runs.historical_authorized = true, audit = 0.
--   [8l-L4]             Seeded damaged closed-day state fails fast (55000) on is_closed_residual.
--   [8l-L5]             replay_bind_resume Loop 2 skips invalidated checkpoints before straddle check.
--   [8l-L6]             settle_count_anchors C0 guard when sealed + same-instant count anchor (ord_class=1)
--                       vs current_date_source (ord_class=2) ordering (both arrival orders, R0 holds).
--   [8l-L7]             Branch 0A 4-way sort_transfer split matches publish (T=1.00, w=[5,1,1,1]:
--                       [-0.63,-0.13,-0.13] instead of old 3-way [-0.64,-0.13,-0.12]).
--   [8l-seed241-half-cent] Fuzz seed 241 half-piaster (.xx5) rounding alignment between
--                       publish_replayed_dependents (v_held_qty numeric(20,6)), closed_allocation,
--                       Branch 0A, and Audit Check 12f.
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
    '8b000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8l@theshark.test',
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
  ('8b000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"8b000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

create function pg_temp.sync_pos (
  p_shifts jsonb,
  p_orders jsonb,
  p_scope jsonb default null
) returns void language plpgsql as $$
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
end;
$$;

create function pg_temp.do_count (p_item uuid, p_at text, p_actual numeric) returns jsonb language plpgsql as $$
declare
  v_payload jsonb;
  v_shifts jsonb;
  v_res jsonb;
begin
  v_payload := jsonb_build_object(
    'request_id', gen_random_uuid (),
    'frequency', 'daily',
    'counted_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item,
      'counted_qty', p_actual::text,
      'expected_base_unit', 'kg'
    ))
  );
  v_res := app.record_count (v_payload);
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', s.id,
    'opened_at', to_char(s.opened_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    'closed_at', case when s.closed_at is not null then to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') end,
    'is_active', s.is_active,
    'pos_update_time', to_char(coalesce(s.closed_at, s.opened_at) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    'transactions', '[]'::jsonb
  )), '[]'::jsonb)
  into v_shifts
  from app.pos_shifts s;
  perform pg_temp.sync_pos (v_shifts, '[]'::jsonb, jsonb_build_object('from', '2026-09-01T00:00:00Z'));
  v_res := app.record_count (v_payload);
  if v_res ->> 'status' is distinct from 'posted' then
    raise exception 'do_count failed: %', v_res;
  end if;
  return v_res;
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
    exit when v_i > 80;
    if exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
      v_res := app.run_accounting_work (gen_random_uuid (), 1, null, null);
      continue;
    end if;
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    v_res := app.run_accounting_work (
      gen_random_uuid (), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::integer
    );
    if v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated')
    or coalesce((v_res ->> 'failed')::integer, 0) > 0 then
      exit;
    end if;
  end loop;
end;
$$;

create function pg_temp.map_item (p_pos_id text, p_item uuid) returns void language plpgsql as $$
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
  v_tok := app.pos_base_schedule (p_pos_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid (), p_pos_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8l');
  v_tok := app.packaging_base_schedule (p_pos_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), p_pos_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8l');
  v_tok := app.pos_base_schedule (p_pos_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'),
    v_tok, '8l'
  );
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8l');
  end if;
end;
$$;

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

create function pg_temp.item_snap (p_item uuid) returns jsonb language sql as $$
  select jsonb_build_object(
    'bal', pg_temp.bal (p_item),
    'mov_cnt', (select count(*) from app.stock_movements sm where sm.item_id = p_item),
    'mov_digest', coalesce((
      select md5(string_agg(
        concat_ws('|',
          sm.id, sm.occurred_at, sm.movement_type, sm.quantity, sm.total_cost,
          coalesce(sm.event_position::text, ''), coalesce(sm.piece_position::text, ''),
          coalesce(sm.dependent_operation_id::text, ''), coalesce(sm.dependent_mode, ''),
          coalesce(sm.posting_bucket, '')
        ),
        E'\n' order by sm.id
      ))
      from app.stock_movements sm where sm.item_id = p_item
    ), ''),
    'rev_cnt', (select count(*) from app.period_revisions pr where pr.item_id = p_item),
    'rev_digest', coalesce((
      select md5(string_agg(
        concat_ws('|', pr.id, pr.source_movement_id, pr.bucket, pr.amount),
        E'\n' order by pr.id
      ))
      from app.period_revisions pr where pr.item_id = p_item
    ), '')
  );
$$;

create function pg_temp.r0_both_noop (p_item uuid) returns boolean language plpgsql as $$
declare
  v_before jsonb := pg_temp.item_snap (p_item);
  v_cp jsonb;
  v_full jsonb;
  v_ok boolean := false;
begin
  begin
    perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);
    v_cp := pg_temp.item_snap (p_item);

    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, '8l_r0_full'
    from app.replay_checkpoints cp
    where cp.item_id = p_item
      and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);

    perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);
    v_full := pg_temp.item_snap (p_item);

    v_ok := (v_before = v_cp and v_before = v_full);
    raise exception 'r0_done';
  exception
    when others then
      if sqlerrm <> 'r0_done' then
        return false;
      end if;
  end;
  return v_ok;
end;
$$;

create function pg_temp.register_hist_order (p_order_id text) returns void language sql as $$
  delete from app.activation_history_loaded;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select ci.order_id, b.bound_at, ci.id, o.ordered_at
  from app.pos_cost_inputs ci
  join app.pos_orders o on o.id = ci.order_id
  cross join app.activation_history_bound b
  where ci.order_id = p_order_id
  order by ci.input_revision desc
  limit 1;
$$;

-- ============================================================================
-- Seed items & activate inventory once on 2026-10-01 08:00
-- ============================================================================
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
    '8b000000-0000-4000-8000-000000000001',
    '8l-3b-sealed-ops',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000002',
    '8l-1b-two-days',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000003',
    '8l-1d-same-instant',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000004',
    '8l-multi-hist',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000005',
    '8l-sort-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000006',
    '8l-sort-child',
    'fish_size',
    'kg',
    'daily',
    0,
    '8b000000-0000-4000-8000-000000000005'
  ),
  (
    '8b000000-0000-4000-8000-000000000007',
    '8l-l3-span-hist',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000008',
    '8l-l6-count-curr',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000009',
    '8l-l5-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-00000000000a',
    '8l-l5-child',
    'fish_size',
    'kg',
    'daily',
    0,
    '8b000000-0000-4000-8000-000000000009'
  ),
  (
    '8b000000-0000-4000-8000-00000000000b',
    '8l-l7-split',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-00000000000d',
    '8l-l3-span-collision',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-00000000000c',
    '8l-seed241-half-cent',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    '8b000000-0000-4000-8000-000000000099',
    '8l-anchor',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

do $$
begin
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000001', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000002', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000003', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000004', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000005', 10, null, null, 'kg|fish_mixed||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000006', 10, null, null, 'kg|fish_size|8b000000-0000-4000-8000-000000000005|');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000007', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000008', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-000000000009', 10, null, null, 'kg|fish_mixed||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-00000000000a', 10, null, null, 'kg|fish_size|8b000000-0000-4000-8000-000000000009|');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-00000000000b', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-00000000000c', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8b000000-0000-4000-8000-00000000000d', 10, null, null, 'kg|seafood||');

  perform pg_temp.map_item ('pos-8l-3b', '8b000000-0000-4000-8000-000000000001');
  perform pg_temp.map_item ('pos-8l-1b', '8b000000-0000-4000-8000-000000000002');
  perform pg_temp.map_item ('pos-8l-1d', '8b000000-0000-4000-8000-000000000003');
  perform pg_temp.map_item ('pos-8l-mh', '8b000000-0000-4000-8000-000000000004');
  perform pg_temp.map_item ('pos-8l-l6', '8b000000-0000-4000-8000-000000000008');
  perform pg_temp.map_item ('pos-8l-s241', '8b000000-0000-4000-8000-00000000000c');
end;
$$;

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000099',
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
      '8b000000-0000-4000-8000-000000000001'::uuid,
      '8b000000-0000-4000-8000-000000000002'::uuid,
      '8b000000-0000-4000-8000-000000000003'::uuid,
      '8b000000-0000-4000-8000-000000000004'::uuid,
      '8b000000-0000-4000-8000-000000000005'::uuid,
      '8b000000-0000-4000-8000-000000000006'::uuid,
      '8b000000-0000-4000-8000-000000000007'::uuid,
      '8b000000-0000-4000-8000-000000000008'::uuid,
      '8b000000-0000-4000-8000-000000000009'::uuid,
      '8b000000-0000-4000-8000-00000000000a'::uuid,
      '8b000000-0000-4000-8000-00000000000b'::uuid,
      '8b000000-0000-4000-8000-00000000000c'::uuid,
      '8b000000-0000-4000-8000-00000000000d'::uuid
    ]
  );

select
  pg_temp.drain_accounting ();

-- ============================================================================
-- 11 (setup, rolled back cleanly before Day 1): [8l-seed241-half-cent]
-- Fuzz seed 241 exact sequence: half-piaster (.xx5) boundary where
-- publish_replayed_dependents rounds v_held_qty to numeric(20,6) before v_raw
-- (matching closed_allocation); Branch 0A and Audit Check 12f must use the
-- exact same v_held_qty numeric(20,6) formula so audit=0 and R0 holds.
-- ============================================================================
create temp table t8l_s241_res (
  audit_rows bigint,
  audit_detail text,
  r0_ok boolean,
  v0_ok boolean,
  bal jsonb
) on
commit
drop;

do $$
declare
  v_item uuid := '8b000000-0000-4000-8000-00000000000c';
  v_w1 bigint;
  v_w1_e bigint;
  v_w2 bigint;
  v_wf bigint;
  v_r0 boolean;
  v_audit bigint;
  v_audit_detail text;
  v_v0 boolean;
  v_bal jsonb;
begin
  begin
    perform set_config('app.test_clock', '2026-10-01 12:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);

    -- Day 1: (9@80, 9@5, 10@120) with wastes W1=9 (11:00) and W2=9 (12:00)
    perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '9', 'unit', 'kg', 'amount_paid', '720', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
    v_w1 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '9', 'unit', 'kg')))) ->> 'document_id')::bigint;
    perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '9', 'unit', 'kg', 'amount_paid', '45', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
    v_w2 := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '9', 'unit', 'kg')))) ->> 'document_id')::bigint;
    perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '10', 'unit', 'kg', 'amount_paid', '1200', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

    -- Step 1: BUY 2 for 200 at 15:55
    perform set_config('app.test_clock', '2026-10-01 16:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T15:55:00Z',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '2', 'unit', 'kg', 'amount_paid', '200', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

    -- Step 2: WASTE_EDIT W1 qty 9->9
    perform set_config('app.test_clock', '2026-10-01 20:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    v_w1_e := (app.record_waste (gen_random_uuid (), jsonb_build_object(
      'predecessor_id', v_w1::text, 'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'staff_meal',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '9', 'unit', 'kg')))) ->> 'document_id')::bigint;

    -- Step 3-4: CLOCK1 +36d -> 2026-11-06 20:00, then +4h -> 2026-11-07 00:00: CLOSED_RETURN W1 9->5
    perform set_config('app.test_clock', '2026-11-07 00:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_waste (gen_random_uuid (), jsonb_build_object(
      'predecessor_id', v_w1_e::text, 'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'staff_meal',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '5', 'unit', 'kg'))));

    -- Step 5: FLOOR_WASTE 9 at 2026-11-07 03:50
    perform set_config('app.test_clock', '2026-11-07 04:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    v_wf := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-11-07T03:50:00Z', 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '9', 'unit', 'kg')))) ->> 'document_id')::bigint;

    -- Step 6: CLOSED_RETURN W2 9->3 at 2026-11-07 08:00
    perform set_config('app.test_clock', '2026-11-07 08:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_waste (gen_random_uuid (), jsonb_build_object(
      'predecessor_id', v_w2::text, 'occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '3', 'unit', 'kg'))));

    -- Step 7: COUNT actual=13 at 2026-11-07 11:59
    perform set_config('app.test_clock', '2026-11-07 12:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform pg_temp.do_count (v_item, '2026-11-07T11:59:00Z', 13);

    -- Step 8: WASTE_EDIT floor waste 9->11 at 2026-11-07 16:00
    perform set_config('app.test_clock', '2026-11-07 16:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_waste (gen_random_uuid (), jsonb_build_object(
      'predecessor_id', v_wf::text, 'occurred_at', '2026-11-07T03:50:00Z', 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '11', 'unit', 'kg'))));

    -- Step 9: BUY 1 for 0 at 2026-10-28 20:00 (clock 2026-11-07 20:00)
    perform set_config('app.test_clock', '2026-11-07 20:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-28T20:00:00Z',
      'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', '1', 'unit', 'kg', 'amount_paid', '0', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

    -- Step 10-11: CLOCK2 +36d -> 2026-12-13 20:00, then +4h -> 2026-12-14 00:00: HIST_R1 qty=4 at 2026-10-01 10:00
    perform set_config('app.test_clock', '2026-12-14 00:00:00+00', true);
    perform set_config('app.t_change_chosen', '', true);
    perform pg_temp.drain_accounting ();
    perform pg_temp.sync_pos (
      jsonb_build_array(jsonb_build_object(
        'id', 'sh-8l-s241-1', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
        'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
      )),
      jsonb_build_array(jsonb_build_object(
        'id', 'ord-8l-s241-r1', 'order_number', 9241, 'shift_id', 'sh-8l-s241-1', 'status', 'complete',
        'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z',
        'subtotal', 400, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 400,
        'financial_revision', 1, 'last_financial_operation_key', 'op-8l-s241-r1',
        'pos_update_time', '2026-10-01T10:05:00Z', 'content_hash', repeat('f1', 32),
        'lines', jsonb_build_array(jsonb_build_object(
          'line_id', 'ls241-1', 'item_id', 'pos-8l-s241', 'item_name', 'Seed 241 Dish',
          'size_name', null, 'quantity', 4, 'unit_price', 100, 'line_total', 400, 'options', '[]'::jsonb
        ))
      )),
      null
    );
    perform pg_temp.register_hist_order ('ord-8l-s241-r1');
    perform pg_temp.drain_accounting ();

    select
      count(*),
      string_agg(a.check_name || ':' || a.expected || '!=' || a.found, '; ')
    into v_audit, v_audit_detail
    from app.audit_accounting_state () a
    where a.subject like '%' || v_item::text || '%';

    v_r0 := pg_temp.r0_both_noop (v_item);
    v_v0 := pg_temp.v0_ok (v_item);
    v_bal := pg_temp.bal (v_item);

    raise exception 's241_rb';
  exception
    when others then
      if sqlerrm <> 's241_rb' then raise; end if;
  end;
  perform set_config('app.test_clock', '2026-10-01 08:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  insert into t8l_s241_res values (v_audit, v_audit_detail, v_r0, v_v0, v_bal);
end;
$$;

create temp table t8l_docs (lbl text primary key, doc_id bigint) on
commit
drop;

-- ============================================================================
-- Day 1 (2026-10-01) base ledger setup for all scenarios
-- ============================================================================
do $$
declare
  v_d bigint;
begin
  -- Item 1 ([8l-B1-3b] exact attack3b_ordinary_purchase_23505.sql):
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('3b_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'amount_paid', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item 2 ([8l-B1-1b] exact attack1b_two_days_23505.sql):
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('1b_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('1b_w2', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item 3 ([8l-B2-1d] exact attack1d_ep_collision_money.sql):
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('1d_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('1d_w2', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T14:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('1d_w3', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T14:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item 4 ([8l-multi-hist]: 3 historical orders across 3 days + 2 at one instant):
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000004', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000004', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('mh_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000004', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000004', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item 5 ([8l-B1-sealed-ops] fish_mixed sort parent):
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000005', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000005', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('sort_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000005', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000005', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item 7 ([8l-L3]): open provisional deficit covered by buy (creating a deficit_settlements row!)
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T08:30:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000007', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('l3_def_w', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000007', 'quantity', '20', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item d ([8l-L3-span-collision]): buy 10@100 at 08:00, waste 12 at 10:00 (2kg deficit D),
  -- buy 20@50 at 12:00 (settles D -> deficit_settlements row S). Two frozen orders at 09:00 & 09:30
  -- in ONE span both grow D (2->4->6kg) and update the EXACT SAME settlement_id S.
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T08:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-00000000000d', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T10:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-00000000000d', 'quantity', '12', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('l3c_def_w', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-00000000000d', 'quantity', '20', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- Item 8 ([8l-L6]): buy 10@100, W1=10, buy 10@10, buy 10@100
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000008', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000008', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8l_docs values ('l6_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000008', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000008', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
end;
$$;

-- ============================================================================
-- Day 40-42 (2026-11-10 .. 2026-11-12): Closed returns -> freeze by Day 80
-- ============================================================================
select
  set_config('app.test_clock', '2026-11-10 12:00:00+00', true);

do $$
begin
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = '3b_w1'),
    'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '1', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = '1b_w1'),
    'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '1', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = '1d_w1'),
    'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '1', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = 'mh_w1'),
    'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000004', 'quantity', '1', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = 'sort_w1'),
    'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000005', 'quantity', '1', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = 'l6_w1'),
    'occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000008', 'quantity', '1', 'unit', 'kg'))));
end;
$$;

select
  set_config('app.test_clock', '2026-11-10 13:00:00+00', true);

do $$
begin
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T13:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '24', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T13:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '6', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T13:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '11', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T13:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000004', 'quantity', '18', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T13:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000005', 'quantity', '12', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-10T13:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000008', 'quantity', '10', 'unit', 'kg'))));
end;
$$;

select
  set_config('app.test_clock', '2026-11-11 12:00:00+00', true);

do $$
begin
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = '1b_w2'),
    'occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg'))));
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8l_docs where lbl = '1d_w2'),
    'occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000003', 'quantity', '5', 'unit', 'kg'))));
end;
$$;

select
  set_config('app.test_clock', '2026-11-12 12:00:00+00', true);

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          doc_id::text
        from
          t8l_docs
        where
          lbl = '1d_w3'
      ),
      'occurred_at',
      '2026-10-01T14:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8b000000-0000-4000-8000-000000000003',
          'quantity',
          '1',
          'unit',
          'kg'
        )
      )
    )
  );

-- ============================================================================
-- Day 80 (2026-12-20 12:00:00+00) — Monotonic clock timeline:
--   Sync each day's batch of historical orders right before draining so every
--   order is the queue head when run_accounting_work processes it.
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-20 12:00:00+00', true);

create function pg_temp.run_named_order (p_order_id text) returns integer language plpgsql as $$
declare
  v_gen integer;
  v_res jsonb;
begin
  select coalesce(work_generation, 1) into v_gen
  from app.accounting_work_state where order_id = p_order_id;
  v_res := app.run_accounting_work (gen_random_uuid (), 1, p_order_id, coalesce(v_gen, 1));
  return coalesce((v_res ->> 'applied')::integer, 0);
end;
$$;

do $$
begin
  perform pg_temp.sync_pos (
    jsonb_build_array(
      jsonb_build_object('id', 'sh-8l-3b', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb),
      jsonb_build_object('id', 'sh-8l-mh', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb),
      jsonb_build_object('id', 'sh-8l-1d', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb),
      jsonb_build_object('id', 'sh-8l-1b', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z', 'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb)
    ),
    jsonb_build_array(
      jsonb_build_object('id', 'ord-8l-3b-1', 'order_number', 9121, 'shift_id', 'sh-8l-3b', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:05:00Z', 'subtotal', 500, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 500, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-3b-1', 'pos_update_time', '2026-10-01T09:06:00Z', 'content_hash', repeat('c1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-3b', 'item_name', 'pos-8l-3b', 'size_name', null, 'quantity', 5, 'unit_price', 100, 'line_total', 500, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-mh-1', 'order_number', 9131, 'shift_id', 'sh-8l-mh', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:10:00Z', 'subtotal', 300, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 300, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-mh-1', 'pos_update_time', '2026-10-01T09:15:00Z', 'content_hash', repeat('d1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-mh', 'item_name', 'pos-8l-mh', 'size_name', null, 'quantity', 3, 'unit_price', 100, 'line_total', 300, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-1b-r1', 'order_number', 9111, 'shift_id', 'sh-8l-1b', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:50:00Z', 'subtotal', 600, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 600, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-1b-r1', 'pos_update_time', '2026-10-01T09:55:00Z', 'content_hash', repeat('b1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-1b', 'item_name', 'pos-8l-1b', 'size_name', null, 'quantity', 6, 'unit_price', 100, 'line_total', 600, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-1d-r1', 'order_number', 9101, 'shift_id', 'sh-8l-1d', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z', 'subtotal', 1000, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 1000, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-1d-r1', 'pos_update_time', '2026-10-01T10:05:00Z', 'content_hash', repeat('a1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-1d', 'item_name', 'pos-8l-1d', 'size_name', null, 'quantity', 10, 'unit_price', 100, 'line_total', 1000, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-1d-r2', 'order_number', 9102, 'shift_id', 'sh-8l-1d', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T13:00:00Z', 'subtotal', 800, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 800, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-1d-r2', 'pos_update_time', '2026-10-01T13:05:00Z', 'content_hash', repeat('a2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-1d', 'item_name', 'pos-8l-1d', 'size_name', null, 'quantity', 8, 'unit_price', 100, 'line_total', 800, 'options', '[]'::jsonb)))
    )
  );
  perform pg_temp.register_hist_order ('ord-8l-3b-1');
  perform pg_temp.register_hist_order ('ord-8l-mh-1');
  perform pg_temp.register_hist_order ('ord-8l-1b-r1');
  perform pg_temp.register_hist_order ('ord-8l-1d-r1');
  perform pg_temp.register_hist_order ('ord-8l-1d-r2');
end;
$$;

-- Dec 20 (Day 80): run 3b-1, fish_mixed-1, mh-1, 1b-r1, 1d-r1 & 1d-r2 (same instant!)
select
  is (
    pg_temp.run_named_order ('ord-8l-3b-1'),
    1,
    '[8l-B1-3b] R1 applies on Dec 20'
  );

select
  app.post_engine_outflows (
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8b000000-0000-4000-8000-000000000005',
        'movement_type',
        'waste',
        'occurred_at',
        '2026-10-01T10:00:00Z',
        'quantity',
        5
      )
    )
  );

select
  is (
    pg_temp.run_named_order ('ord-8l-mh-1'),
    1,
    '[8l-multi-hist] historical order 1 applies on Dec 20'
  );

select
  is (
    pg_temp.run_named_order ('ord-8l-1b-r1'),
    1,
    '[8l-B1-1b] R1 (qty=6) applies on Dec 20'
  );

select
  is (
    pg_temp.run_named_order ('ord-8l-1d-r1'),
    1,
    '[8l-B2-1d] R1 applies at 2026-12-20 12:00:00Z'
  );

select
  is (
    pg_temp.run_named_order ('ord-8l-1d-r2'),
    1,
    '[8l-B2-1d] R2 applies at exact same instant 2026-12-20 12:00:00Z'
  );

-- [8l-B2-1d] assertions immediately after same-instant R1+R2
select
  is (
    (
      select
        count(distinct event_position)
      from
        app.stock_movements
      where
        item_id = '8b000000-0000-4000-8000-000000000003'
        and occurred_at = '2026-12-20 12:00:00+00'
        and dependent_mode = 'current_date_source'
    ),
    2::bigint,
    '[8l-B2-1d] R1 and R2 own two distinct event_positions (K2: no ep reuse via v_cct)'
  );

select
  is (
    pg_temp.bal ('8b000000-0000-4000-8000-000000000003'),
    '[4, 648, 162, false]'::jsonb,
    '[8l-B2-1d] stock balance after same-instant R1+R2 is 4/648.00 (avg 162.00)'
  );

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000003')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000003')
    and pg_temp.audit_count () = 0,
    '[8l-B2-1d] V0 holds, R0 forced replay (checkpoint + scratch) is an exact no-op, audit = 0'
  );

-- ============================================================================
-- Day 81 (2026-12-21 12:00:00+00):
--   Sync & run Day 81 orders (3b-2, mh-2, 1b-r2) + fish_mixed run 2!
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-21 12:00:00+00', true);

do $$
begin
  perform pg_temp.sync_pos (
    '[]'::jsonb,
    jsonb_build_array(
      jsonb_build_object('id', 'ord-8l-3b-2', 'order_number', 9122, 'shift_id', 'sh-8l-3b', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:30:00Z', 'subtotal', 500, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 500, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-3b-2', 'pos_update_time', '2026-10-01T10:35:00Z', 'content_hash', repeat('c2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-3b', 'item_name', 'pos-8l-3b', 'size_name', null, 'quantity', 5, 'unit_price', 100, 'line_total', 500, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-mh-2', 'order_number', 9132, 'shift_id', 'sh-8l-mh', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:35:00Z', 'subtotal', 300, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 300, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-mh-2', 'pos_update_time', '2026-10-01T10:36:00Z', 'content_hash', repeat('d2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-mh', 'item_name', 'pos-8l-mh', 'size_name', null, 'quantity', 3, 'unit_price', 100, 'line_total', 300, 'options', '[]'::jsonb)))
    )
  );
  perform pg_temp.register_hist_order ('ord-8l-3b-2');
  perform pg_temp.register_hist_order ('ord-8l-mh-2');
end;
$$;

select
  is (
    pg_temp.run_named_order ('ord-8l-3b-2'),
    1,
    '[8l-B1-3b] R2 applies on Dec 21'
  );

select
  lives_ok (
    $$select app.post_engine_outflows (jsonb_build_array(jsonb_build_object(
    'item_id', '8b000000-0000-4000-8000-000000000005',
    'movement_type', 'waste', 'occurred_at', '2026-10-01T10:30:00Z', 'quantity', 5
  )))$$,
    '[8l-B1-sealed-ops] second pre-seal current-date run on fish_mixed succeeds (no 23505)'
  );

select
  is (
    pg_temp.run_named_order ('ord-8l-mh-2'),
    1,
    '[8l-multi-hist] historical order 2 applies on Dec 21'
  );

-- Sync & run 1b-r2 on Dec 21 (was 23505!)
do $$
begin
  perform pg_temp.sync_pos (
    '[]'::jsonb,
    jsonb_build_array(
      jsonb_build_object('id', 'ord-8l-1b-r2', 'order_number', 9112, 'shift_id', 'sh-8l-1b', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:40:00Z', 'subtotal', 400, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 400, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-1b-r2', 'pos_update_time', '2026-10-01T10:41:00Z', 'content_hash', repeat('b2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-1b', 'item_name', 'pos-8l-1b', 'size_name', null, 'quantity', 4, 'unit_price', 100, 'line_total', 400, 'options', '[]'::jsonb)))
    )
  );
  perform pg_temp.register_hist_order ('ord-8l-1b-r2');
end;
$$;

select
  is (
    pg_temp.run_named_order ('ord-8l-1b-r2'),
    1,
    '[8l-B1-1b] R2 (qty=4) applies on Dec 21 without 23505'
  );

-- Economic derivation for [8l-B1-1b]:
--   After R1 (6@100) + R2 (4@100): entering Dec 20 stock is 8/350.
--   Dec 20: op1 (-486, raw=-432 -> floor -350, cap=+136 -> 8/0); op2 (+270 -> 8/270).
--   Dec 21: op1 (-324, raw=-288 -> floor -270, cap=+54 -> 8/0); op2 (+180 -> 8/180, avg=22.50).
select
  is (
    pg_temp.bal ('8b000000-0000-4000-8000-000000000002'),
    '[8, 180, 22.5, false]'::jsonb,
    '[8l-B1-1b] stock balance after two-day R1+R2 is 8/180.00 (avg 22.50)'
  );

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000002')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000002')
    and pg_temp.audit_count () = 0,
    '[8l-B1-1b] V0, R0 (checkpoint + scratch), and audit = 0 hold after two-day catch-up'
  );

-- ============================================================================
-- Day 82 (2026-12-22 12:00:00+00):
--   Sync & run mh-3 AND mh-4 at exact same instant Dec 22 12:00:00Z!
--   Seals activation_history_loaded once all historical orders finish!
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-22 12:00:00+00', true);

do $$
begin
  perform pg_temp.sync_pos (
    '[]'::jsonb,
    jsonb_build_array(
      jsonb_build_object('id', 'ord-8l-mh-3', 'order_number', 9133, 'shift_id', 'sh-8l-mh', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:30:00Z', 'subtotal', 200, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 200, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-mh-3', 'pos_update_time', '2026-10-01T09:35:00Z', 'content_hash', repeat('d3', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-mh', 'item_name', 'pos-8l-mh', 'size_name', null, 'quantity', 2, 'unit_price', 100, 'line_total', 200, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-mh-4', 'order_number', 9134, 'shift_id', 'sh-8l-mh', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:40:00Z', 'subtotal', 200, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 200, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-mh-4', 'pos_update_time', '2026-10-01T09:45:00Z', 'content_hash', repeat('d4', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-mh', 'item_name', 'pos-8l-mh', 'size_name', null, 'quantity', 2, 'unit_price', 100, 'line_total', 200, 'options', '[]'::jsonb)))
    )
  );
  perform pg_temp.register_hist_order ('ord-8l-mh-3');
  perform pg_temp.register_hist_order ('ord-8l-mh-4');
end;
$$;

select
  is (
    pg_temp.run_named_order ('ord-8l-mh-3'),
    1,
    '[8l-multi-hist] historical order 3 applies on Dec 22'
  );

select
  is (
    pg_temp.run_named_order ('ord-8l-mh-4'),
    1,
    '[8l-multi-hist] historical order 4 applies at exact same instant Dec 22 12:00:00Z'
  );

select
  ok (
    exists (
      select
        1
      from
        app.activation_history_loaded
    ),
    '[8l-B1-3b] activation_history_loaded is sealed after all historical orders finish'
  );

select
  ok (
    (
      select
        count(distinct event_position) = 2
      from
        app.stock_movements
      where
        item_id = '8b000000-0000-4000-8000-000000000004'
        and occurred_at = '2026-12-22 12:00:00+00'
        and dependent_mode = 'current_date_source'
    )
    and pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000004')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000004')
    and pg_temp.audit_count () = 0,
    '[8l-multi-hist] 3 days + 2 same-instant runs own distinct eps, pass V0, R0, and audit = 0'
  );

-- ============================================================================
-- Day 82 (2026-12-22 14:00:00+00, SEALED):
--   - [8l-B1-3b] Ordinary sealed backdated record_purchase on Dec 19 (was 23505!)
--   - [8l-B1-sealed-ops] Sealed backdated waste, edit, void, closed count, in-window count, sort!
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-22 14:00:00+00', true);

select
  lives_ok (
    $$select app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'purchased_at', '2026-12-19T12:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', '8b000000-0000-4000-8000-000000000001',
      'quantity', '10', 'unit', 'kg', 'amount_paid', '1000',
      'expected_base_unit', 'kg', 'expected_factor', '1'
    ))
  ))$$,
    '[8l-B1-3b] sealed backdated record_purchase after two earlier current-date runs succeeds (no 23505)'
  );

select
  is (
    pg_temp.bal ('8b000000-0000-4000-8000-000000000001'),
    '[5, 346.38, 69.276, false]'::jsonb,
    '[8l-B1-3b] exact balance after Dec 19 sealed purchase is 5/346.38 (avg 69.276000)'
  );

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000001')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000001')
    and pg_temp.audit_count () = 0,
    '[8l-B1-3b] V0, R0 (checkpoint + scratch), and audit = 0 hold after sealed purchase'
  );

select
  lives_ok (
    $$do $ops$
    declare
      v_w_id bigint;
      v_w_ed bigint;
    begin
      -- Sealed backdated waste, edit, and void on Dec 19 touching BOTH Dec 20 & Dec 21 groups
      v_w_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
        'occurred_at', '2026-12-19T13:00:00Z', 'reason_code', 'spoilage',
        'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '2', 'unit', 'kg'))
      )) ->> 'document_id')::bigint;

      v_w_ed := (app.record_waste (gen_random_uuid (), jsonb_build_object(
        'predecessor_id', v_w_id::text,
        'occurred_at', '2026-12-19T13:00:00Z', 'reason_code', 'spoilage',
        'lines', jsonb_build_array(jsonb_build_object('item_id', '8b000000-0000-4000-8000-000000000001', 'quantity', '1', 'unit', 'kg'))
      )) ->> 'document_id')::bigint;

      perform app.record_waste (gen_random_uuid (), jsonb_build_object(
        'predecessor_id', v_w_ed::text, 'lines', '[]'::jsonb
      ));

      -- Sealed backdated closed count (2026-11-10T14:00:00Z -> finish_closed_cause)
      -- AND forward in-window count (2026-12-22T14:00:00Z) after two current-date runs!
      perform pg_temp.do_count ('8b000000-0000-4000-8000-000000000001', '2026-11-10T14:00:00Z', 4);
      perform pg_temp.do_count ('8b000000-0000-4000-8000-000000000001', '2026-12-22T14:00:00Z', 3);
    end;
  $ops$;$$,
    '[8l-B1-sealed-ops] sealed backdated waste, edit, void, and counts after two current-date runs succeed (no 23505)'
  );

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000001')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000001')
    and pg_temp.audit_count () = 0,
    '[8l-B1-sealed-ops] sealed backdated waste/edit/void/counts pass V0, R0, audit = 0'
  );

select
  lives_ok (
    $$select app.record_sort (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'mixed_item_id', '8b000000-0000-4000-8000-000000000005',
    'occurred_at', '2026-12-19T12:00:00Z',
    'qty_taken', '4',
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', '8b000000-0000-4000-8000-000000000006',
      'quantity', '4'
    ))
  ))$$,
    '[8l-B1-sealed-ops] sealed backdated record_sort after two current-date runs succeeds (no 23505)'
  );

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000005')
    and pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000006')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000005')
    and pg_temp.audit_count () = 0,
    '[8l-B1-sealed-ops] sealed backdated sort preserves V0, R0, and audit = 0'
  );

-- ============================================================================
-- 5. [8l-K4-audit] Audit catches K2/K3 violations in rolled-back probes:
--    (a) two runs owning the same event_position on (item, occurred_at);
--    (b) an unlinked current_date_cap_offset row;
--    (c) a group cap sum disagreeing with the replayed target.
-- ============================================================================
create temp table t8l_k4_res (
  caught_shared_ep boolean,
  caught_unlinked_cap boolean,
  caught_group_sum boolean
) on
commit
drop;

do $$
declare
  v_item uuid := '8b000000-0000-4000-8000-000000000003';
  v_op bigint;
  v_ep bigint;
  v_run2 bigint;
  v_c1 boolean := false;
  v_c2 boolean := false;
  v_c3 boolean := false;
begin
  select sm.dependent_operation_id, sm.event_position
  into v_op, v_ep
  from app.stock_movements sm
  where sm.item_id = v_item
    and sm.dependent_mode = 'current_date_source'
    and sm.occurred_at = '2026-12-20 12:00:00+00'
  order by sm.id
  limit 1;

  -- Probe (a): second run steals v_ep on current_date_source at same (item, occurred_at)
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (gen_random_uuid (), '8l_k4_probe_a', '2026-12-22 14:00:00+00', '2026-11-17 00:00:00+00', false)
    returning id into v_run2;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, dependent_operation_id,
      dependent_role, dependent_mode, posting_bucket
    ) values (
      gen_random_uuid (), v_item, 'closed_period', '2026-12-20 12:00:00+00', 0, 0, 10,
      false, 'closed_period', 'probe', 'waste', gen_random_uuid (),
      v_ep, 10, v_run2, v_op, 'signed_source', 'current_date_source', 'waste'
    );
    v_c1 := exists (
      select 1 from app.audit_accounting_state () a
      where a.check_name = 'current_date_position_ownership'
    );
    raise exception 'k4_rb';
  exception when others then
    if sqlerrm <> 'k4_rb' then raise; end if;
  end;

  -- Probe (b): unlinked current_date_cap_offset pointing to non-existent ep
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (gen_random_uuid (), '8l_k4_probe_b', '2026-12-22 14:00:00+00', '2026-11-17 00:00:00+00', false)
    returning id into v_run2;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, dependent_operation_id,
      dependent_role, dependent_mode, posting_bucket
    ) values (
      gen_random_uuid (), v_item, 'closed_period', '2026-12-20 12:00:00+00', 0, 0, 10,
      false, 'closed_period', 'probe', 'waste', gen_random_uuid (),
      987654321, 11, v_run2, v_op, 'cap_allocation', 'current_date_cap_offset', 'waste'
    );
    v_c2 := exists (
      select 1 from app.audit_accounting_state () a
      where a.check_name = 'current_date_cap_offset_unlinked'
    );
    raise exception 'k4_rb';
  exception when others then
    if sqlerrm <> 'k4_rb' then raise; end if;
  end;

  -- Probe (c): tamper cap offset on valid group (v_ep) so posted cap sum disagrees with replayed target
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (gen_random_uuid (), '8l_k4_probe_c', '2026-12-22 14:00:00+00', '2026-11-17 00:00:00+00', false)
    returning id into v_run2;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, dependent_operation_id,
      dependent_role, dependent_mode, posting_bucket
    ) values (
      gen_random_uuid (), v_item, 'closed_period', '2026-12-20 12:00:00+00', 0, 0, 5.00,
      false, 'closed_period', 'probe', 'cogs', gen_random_uuid (),
      v_ep, 11, v_run2, v_op, 'cap_allocation', 'current_date_cap_offset', 'cogs'
    );
    v_c3 := exists (
      select 1 from app.audit_accounting_state () a
      where a.check_name = 'current_date_group_cap_mismatch'
    );
    raise exception 'k4_rb';
  exception when others then
    if sqlerrm <> 'k4_rb' then raise; end if;
  end;

  insert into t8l_k4_res values (v_c1, v_c2, v_c3);
end;
$$;

select
  is (
    (
      select
        jsonb_build_array(
          caught_shared_ep,
          caught_unlinked_cap,
          caught_group_sum
        )
      from
        t8l_k4_res
    ),
    '[true, true, true]'::jsonb,
    '[8l-K4-audit] audit catches shared event_position, unlinked cap_offset, and group cap sum mismatch'
  );

-- ============================================================================
-- 6. [8l-L3] Two unposted historical orders swept by an undrained config span:
--    Never nested in post_accumulated_closed_span, both update same deficit
--    settlement cleanly without collision, historical_authorized=true, audit=0!
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-22 15:00:00+00', true);

select
  lives_ok (
    $$do $l3$
    begin
      perform pg_temp.map_item ('pos-8l-l3', '8b000000-0000-4000-8000-000000000007');
      perform pg_temp.sync_pos (
        jsonb_build_array(jsonb_build_object(
          'id', 'sh-8l-l3', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
          'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
        )),
        jsonb_build_array(
          jsonb_build_object('id', 'ord-8l-l3-1', 'order_number', 9141, 'shift_id', 'sh-8l-l3', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:00:00Z', 'subtotal', 300, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 300, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-l3-1', 'pos_update_time', '2026-10-01T09:05:00Z', 'content_hash', repeat('e1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-l3', 'item_name', 'pos-8l-l3', 'size_name', null, 'quantity', 3, 'unit_price', 100, 'line_total', 300, 'options', '[]'::jsonb))),
          jsonb_build_object('id', 'ord-8l-l3-2', 'order_number', 9142, 'shift_id', 'sh-8l-l3', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:30:00Z', 'subtotal', 300, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 300, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-l3-2', 'pos_update_time', '2026-10-01T09:35:00Z', 'content_hash', repeat('e2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-l3', 'item_name', 'pos-8l-l3', 'size_name', null, 'quantity', 3, 'unit_price', 100, 'line_total', 300, 'options', '[]'::jsonb)))
        )
      );
      perform pg_temp.register_hist_order ('ord-8l-l3-1');
      perform pg_temp.register_hist_order ('ord-8l-l3-2');
      perform pg_temp.drain_accounting ();
    end;
  $l3$;$$,
    '[8l-L3] draining undrained config span with two unposted historical orders succeeds'
  );

select
  ok (
    (
      select
        count(*) = 2
      from
        app.order_cost_applications a
      where
        a.order_id in ('ord-8l-l3-1', 'ord-8l-l3-2')
        and a.receipt_kind = 'posting'
    )
    and not exists (
      select
        1
      from
        app.closed_period_sources cps
      where
        cps.source_id in ('ord-8l-l3-1', 'ord-8l-l3-2')
    )
    and (
      select
        count(*) = 2
        and count(distinct r.id) = 2
        and bool_and(r.historical_authorized)
        and bool_and(r.entry_point = 'process_order_accounting')
      from
        app.order_cost_movement_links l
        join app.stock_movements sm on sm.id = l.movement_id
        join app.accounting_runs r on r.id = sm.accounting_run_id
      where
        l.order_id in ('ord-8l-l3-1', 'ord-8l-l3-2')
    )
    and pg_temp.audit_count () = 0,
    '[8l-L3] two unposted historical orders swept by config span run via own historical_authorized runs (no nesting, no settlement collision, audit=0)'
  );

-- ============================================================================
-- 6b. [8l-L3-span-collision] Two unposted frozen orders in ONE single
--     run_accounting_work span call that BOTH update the EXACT SAME
--     deficit_settlements row (the old deficit_settlement_events_settlement_id_run_id_key
--     collision shape): posted immediately at original instants in two distinct
--     top-level historical_authorized = true runs, exact balance = 14 / 700.00,
--     no double posting on subsequent drain, audit = 0.
-- ============================================================================
select
  lives_ok (
    $$do $l3c$
    begin
      perform pg_temp.map_item ('pos-8l-l3c', '8b000000-0000-4000-8000-00000000000d');
      perform pg_temp.sync_pos (
        jsonb_build_array(jsonb_build_object(
          'id', 'sh-8l-l3c', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
          'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
        )),
        jsonb_build_array(
          jsonb_build_object('id', 'ord-8l-l3c-1', 'order_number', 9151, 'shift_id', 'sh-8l-l3c', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:00:00Z', 'subtotal', 200, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 200, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-l3c-1', 'pos_update_time', '2026-10-01T09:05:00Z', 'content_hash', repeat('f1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-l3c', 'item_name', 'pos-8l-l3c', 'size_name', null, 'quantity', 2, 'unit_price', 100, 'line_total', 200, 'options', '[]'::jsonb))),
          jsonb_build_object('id', 'ord-8l-l3c-2', 'order_number', 9152, 'shift_id', 'sh-8l-l3c', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T09:30:00Z', 'subtotal', 200, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 200, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-l3c-2', 'pos_update_time', '2026-10-01T09:35:00Z', 'content_hash', repeat('f2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-l3c', 'item_name', 'pos-8l-l3c', 'size_name', null, 'quantity', 2, 'unit_price', 100, 'line_total', 200, 'options', '[]'::jsonb)))
        )
      );
      perform pg_temp.register_hist_order ('ord-8l-l3c-1');
      perform pg_temp.register_hist_order ('ord-8l-l3c-2');
      -- Exactly ONE maintenance span call (no drain loop yet):
      perform app.run_accounting_work (gen_random_uuid (), 1, null, null);
    end;
  $l3c$;$$,
    '[8l-L3-span-collision] single span call posts two frozen orders updating the same deficit settlement without 23505'
  );

select
  ok (
    (
      select
        count(*) = 2
        and count(distinct sm.accounting_run_id) = 2
        and bool_and(r.historical_authorized)
      from
        app.order_cost_movement_links l
        join app.stock_movements sm on sm.id = l.movement_id
        join app.pos_orders o on o.id = l.order_id
        join app.accounting_runs r on r.id = sm.accounting_run_id
      where
        l.order_id in ('ord-8l-l3c-1', 'ord-8l-l3c-2')
        and sm.movement_type = 'sale'
        and sm.occurred_at = o.ordered_at
    )
    and not exists (
      select
        1
      from
        app.closed_span_orders cso
      where
        cso.order_id in ('ord-8l-l3c-1', 'ord-8l-l3c-2')
    )
    and not exists (
      select
        1
      from
        app.closed_period_sources cps
      where
        cps.source_id in ('ord-8l-l3c-1', 'ord-8l-l3c-2')
    )
    and exists (
      select
        1
      from
        app.deficit_settlement_events e
        join app.deficit_settlements s on s.id = e.settlement_id
      where
        s.item_id = '8b000000-0000-4000-8000-00000000000d'
        and e.run_id in (
          select
            sm.accounting_run_id
          from
            app.order_cost_movement_links l
            join app.stock_movements sm on sm.id = l.movement_id
          where
            l.order_id in ('ord-8l-l3c-1', 'ord-8l-l3c-2')
        )
      group by
        e.settlement_id
      having
        count(distinct e.run_id) = 2
    ),
    '[8l-L3-span-collision] single span call posted both frozen orders in 2 distinct historical_authorized runs updating the same settlement_id'
  );

select
  ok (
    (
      select
        b.on_hand_qty = 14::numeric(20, 6)
        and b.on_hand_value = 700.00::numeric(14, 2)
        and b.avg_cost = 50::numeric(20, 6)
      from
        app.item_balances b
      where
        b.item_id = '8b000000-0000-4000-8000-00000000000d'
    )
    and pg_temp.audit_count () = 0,
    '[8l-L3-span-collision] balance matches direct execution (14 kg / 700.00 / avg 50) and audit = 0'
  );

do $$
begin
  perform pg_temp.drain_accounting ();
end;
$$;

select
  is (
    (
      select
        count(*)
      from
        app.order_cost_movement_links l
        join app.stock_movements sm on sm.id = l.movement_id
      where
        l.order_id in ('ord-8l-l3c-1', 'ord-8l-l3c-2')
        and sm.movement_type = 'sale'
    ),
    2::bigint,
    '[8l-L3-span-collision] draining remaining queue events does not double-post frozen orders'
  );

-- ============================================================================
-- 7. [8l-L6] (a) Same-instant count anchor (ord_class=1) vs current_date_source (ord_class=2)
--    Test BOTH arrival orders:
--      - Dec 23 12:00:00Z: count anchor FIRST, then historical order R1 at exact same instant;
--      - Dec 24 12:00:00Z: historical order R2 FIRST, then count anchor at exact same instant!
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-23 12:00:00+00', true);

do $$
begin
  -- Count FIRST at 2026-12-23 12:00:00Z (drops stock on item 8 from 19 -> 4)
  perform pg_temp.do_count ('8b000000-0000-4000-8000-000000000008', '2026-12-23T12:00:00Z', 4);

  -- Historical orders R1 (qty=6) & R2 (qty=4)
  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8l-l6', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(
      jsonb_build_object('id', 'ord-8l-l6-1', 'order_number', 9151, 'shift_id', 'sh-8l-l6', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z', 'subtotal', 600, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 600, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-l6-1', 'pos_update_time', '2026-10-01T10:05:00Z', 'content_hash', repeat('f1', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-l6', 'item_name', 'pos-8l-l6', 'size_name', null, 'quantity', 6, 'unit_price', 100, 'line_total', 600, 'options', '[]'::jsonb))),
      jsonb_build_object('id', 'ord-8l-l6-2', 'order_number', 9152, 'shift_id', 'sh-8l-l6', 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:30:00Z', 'subtotal', 400, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 400, 'financial_revision', 1, 'last_financial_operation_key', 'op-8l-l6-2', 'pos_update_time', '2026-10-01T10:35:00Z', 'content_hash', repeat('f2', 32), 'lines', jsonb_build_array(jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8l-l6', 'item_name', 'pos-8l-l6', 'size_name', null, 'quantity', 4, 'unit_price', 100, 'line_total', 400, 'options', '[]'::jsonb)))
    )
  );
  perform pg_temp.register_hist_order ('ord-8l-l6-1');
  perform pg_temp.register_hist_order ('ord-8l-l6-2');
  perform app.run_accounting_work (gen_random_uuid (), 1, 'ord-8l-l6-1', 1);
end;
$$;

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000008')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000008')
    and pg_temp.audit_count () = 0,
    '[8l-L6] count anchor FIRST then current_date_source at exact same instant passes V0, R0 (checkpoint + scratch), audit=0'
  );

-- Arrival order 2: Dec 24 12:00:00Z: historical order R2 FIRST, then count anchor at exact same instant!
select
  set_config('app.test_clock', '2026-12-24 12:00:00+00', true);

select
  lives_ok (
    $$do $l6b$
    begin
      perform app.run_accounting_work (gen_random_uuid (), 1, 'ord-8l-l6-2', 1);
      perform pg_temp.do_count ('8b000000-0000-4000-8000-000000000008', '2026-12-24T12:00:00Z', 2);
    end;
  $l6b$;$$,
    '[8l-L6] current_date_source FIRST then count anchor at exact same instant succeeds'
  );

select
  ok (
    pg_temp.v0_ok ('8b000000-0000-4000-8000-000000000008')
    and pg_temp.r0_both_noop ('8b000000-0000-4000-8000-000000000008')
    and pg_temp.audit_count () = 0,
    '[8l-L6] current_date_source FIRST then count anchor at exact same instant passes V0, R0, audit=0'
  );

-- ============================================================================
-- 8. [8l-L4] Defensive is_closed_residual fails fast (55000) on damaged closed-day state
--    [8l-L6] (b) settle_count_anchors C0 guard fails fast (55000) when sealed on closed anchor
-- ============================================================================
select
  set_config('app.test_clock', '2027-02-02 12:00:00+00', true);

create temp table t8l_l4_l6_probe (l4_state text, l4_msg text, l6_state text) on
commit
drop;

do $$
declare
  v_l4_state text := 'NO_ERROR';
  v_l4_msg text := '';
  v_l6_state text := 'NO_ERROR';
  v_anchor record;
  v_op bigint;
  v_src_mov bigint;
  v_src_ep bigint;
  v_src_pp integer;
begin
  -- L4 probe: seed a damaged closed-day residual in recompute_effect (is_closed_residual = true)
  -- and call publish_replayed_dependents: old code silently wrote an unlinked current_date_cap_offset
  -- without subtracting prior postings; new code fails fast with 55000 ('C0 closed-day residual...').
  select sm.dependent_operation_id, sm.id, sm.event_position, sm.piece_position
  into v_op, v_src_mov, v_src_ep, v_src_pp
  from app.stock_movements sm
  where sm.item_id = '8b000000-0000-4000-8000-000000000003'
    and sm.dependent_mode = 'current_date_source'
    and sm.occurred_at = '2026-12-20 12:00:00+00'
  order by sm.id
  limit 1;

  begin
    perform app.assert_ledger_write_allowed ();
    perform app.lock_owner_sync_shares ();
    perform app.replay_prepare_tables ();
    insert into ledger_scratch.recompute_effect (
      movement_id, item_id, movement_type, base_total, unit_cost, cover_total, curr_cap_targets
    ) values (
      v_src_mov,
      '8b000000-0000-4000-8000-000000000003',
      'closed_period'::app.movement_type,
      -810,
      0,
      0,
      jsonb_build_object(
        'operation_id', v_op,
        'occurred_at', '2027-02-02 12:00:00+00',
        'source_occurred_at', '2026-12-20 12:00:00+00',
        'event_position', v_src_ep,
        'piece_position', v_src_pp,
        'is_closed_residual', true,
        'cogs', 0,
        'waste', 50,
        'count', 0
      )
    );
    perform app.publish_replayed_dependents (gen_random_uuid ());
    raise exception 'l4_unexpected_ok';
  exception
    when others then
      v_l4_state := sqlstate;
      v_l4_msg := sqlerrm;
  end;

  -- L6 probe: settle_count_anchors called on a closed-day anchor (2026-12-23 < window_start) when sealed
  begin
    select a.* into v_anchor
    from app.stock_count_anchors a
    where a.item_id = '8b000000-0000-4000-8000-000000000008'
      and a.counted_at = '2026-12-23 12:00:00+00'
    limit 1;

    perform app.replay_prepare_tables ();
    insert into ledger_scratch.recompute_anchor (
      anchor_ord, count_id, line_no, item_id, counted_at, actual_qty, shift_id,
      expected_qty, required_qty, required_value
    ) values (
      1, v_anchor.count_id, v_anchor.line_no, v_anchor.item_id, v_anchor.counted_at,
      v_anchor.actual_qty, v_anchor.shift_id, 10, -10, -100
    );
    perform app.settle_count_anchors (gen_random_uuid (), array['8b000000-0000-4000-8000-000000000008'::uuid]);
    raise exception 'l6_unexpected_ok';
  exception
    when others then
      v_l6_state := sqlstate;
  end;

  insert into t8l_l4_l6_probe values (v_l4_state, v_l4_msg, v_l6_state);
end;
$$;

select
  ok (
    (
      select
        l4_state = '55000'
        and l4_msg like '%closed-day residual%'
      from
        t8l_l4_l6_probe
    ),
    '[8l-L4] is_closed_residual fails fast with SQLSTATE 55000 (closed-day residual) on seeded damaged state'
  );

select
  is (
    (
      select
        l6_state
      from
        t8l_l4_l6_probe
    ),
    '55000',
    '[8l-L6] settle_count_anchors enforces C0 guard (SQLSTATE 55000) on closed-day anchor when sealed'
  );

-- ============================================================================
-- 9. [8l-L5] replay_bind_resume Loop 2 skips invalidated checkpoints before straddle check
-- ============================================================================
create temp table t8l_l5_res (resumed_cp bigint, expected_cp bigint) on
commit
drop;

do $$
declare
  v_parent uuid := '8b000000-0000-4000-8000-000000000009';
  v_child uuid := '8b000000-0000-4000-8000-00000000000a';
  v_cp_valid bigint;
  v_cp_picked bigint;
begin
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2027-01-10T10:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_parent, 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2027-01-10T10:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_child, 'quantity', '5', 'unit', 'kg', 'amount_paid', '50', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.replay_certify_cut_before (array[v_parent, v_child], '2027-01-11 00:00:00+00');

  select cp.id into v_cp_valid
  from app.replay_checkpoints cp
  where cp.item_id = v_child
    and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id)
  order by cp.cut_occurred_at desc, cp.id desc limit 1;

  perform app.record_sort (jsonb_build_object(
    'request_id', gen_random_uuid (), 'mixed_item_id', v_parent, 'occurred_at', '2027-01-15T10:00:00Z',
    'qty_taken', '4', 'lines', jsonb_build_array(jsonb_build_object('item_id', v_child, 'quantity', '4'))
  ));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2027-01-16T10:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_child, 'quantity', '1', 'unit', 'kg', 'amount_paid', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.replay_certify_cut_before (array[v_child], '2027-01-17 00:00:00+00');
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2027-01-18T10:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_child, 'quantity', '1', 'unit', 'kg', 'amount_paid', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.replay_certify_cut_before (array[v_child], '2027-01-19 00:00:00+00');

  insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
  select cp.id, '8l_l5_inv'
  from app.replay_checkpoints cp
  where cp.item_id = v_child
    and cp.cut_occurred_at >= '2027-01-16 00:00:00+00'
    and cp.cut_occurred_at < '2027-01-17 00:00:00+00'
    and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);

  perform app.replay_prepare_tables ();
  perform app.replay_bind_resume (
    array[v_parent, v_child],
    jsonb_build_array(jsonb_build_object('item_id', v_parent::text, 'occurred_at', '2027-01-12T10:00:00Z')),
    false
  );
  select r.checkpoint_id into v_cp_picked
  from ledger_scratch.replay_resume r where r.item_id = v_child;

  insert into t8l_l5_res values (v_cp_picked, v_cp_valid);
end;
$$;

select
  is (
    (
      select
        resumed_cp
      from
        t8l_l5_res
    ),
    (
      select
        expected_cp
      from
        t8l_l5_res
    ),
    '[8l-L5] replay_bind_resume Loop 2 skips invalidated checkpoint and demotes cleanly to valid non-straddling cut'
  );

-- ============================================================================
-- 10. [8l-L7] Branch 0A sort-transfer 4-way split matches publish remainder rule:
--     T=1.00, weights=[5,1,1,1] -> publish 4-way [-0.63,-0.13,-0.13] (sort -0.11);
--     old Branch 0A 3-way produced [-0.64,-0.13,-0.12] (0.01 drift on cogs & count)!
-- ============================================================================
create temp table t8l_l7_res (got jsonb) on
commit
drop;

do $$
declare
  v_item uuid := '8b000000-0000-4000-8000-00000000000b';
  v_run_id bigint;
  v_cause uuid := gen_random_uuid ();
  v_op bigint;
  v_src_id bigint;
  v_st_id bigint;
  v_got jsonb;
begin
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (v_cause, '8l_l7_test', '2027-02-02 12:00:00+00', '2026-12-29 00:00:00+00', false)
    returning id into v_run_id;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
    ) values
      (gen_random_uuid (), v_item, 'sale', '2027-01-10 12:00:00+00', -5, 10, -50, false),
      (gen_random_uuid (), v_item, 'waste', '2027-01-11 12:00:00+00', -1, 10, -10, false),
      (gen_random_uuid (), v_item, 'count_adjustment', '2027-01-12 12:00:00+00', -1, 10, -10, false),
      (gen_random_uuid (), v_item, 'sort_out', '2027-01-13 12:00:00+00', -1, 10, -10, false);

    insert into app.dependent_operation_heads (
      operation_kind, item_id, source_kind, source_id, economic_at, event_position, piece_position,
      quantity_intent, basis_qty, effective_receipt_credit, original_signed_source_credit,
      certified_held_effect, cap_allocation, last_run_id
    ) values (
      'return', v_item, 'waste', 'l7-w', '2027-01-05 12:00:00+00', 700001, 0,
      8, 8, 80, 0, 0, 0, v_run_id
    ) returning id into v_op;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, dependent_operation_id,
      dependent_role, dependent_mode, posting_bucket
    ) values (
      v_cause, v_item, 'closed_period', '2027-02-02 12:00:00+00', 0, 0, 1.00,
      false, 'closed_period', 'l7-w', 'waste', v_cause,
      700002, 10, v_run_id, v_op, 'signed_source', 'current_date_source', 'waste'
    ) returning id into v_src_id;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, posting_bucket
    ) values (
      v_cause, v_item, 'closed_period', '2027-02-02 12:00:00+00', 0, 0, -0.11,
      false, 'closed_period', 'l7-w', 'sort_transfer', v_cause,
      700002, 12, v_run_id, 'sort_transfer'
    ) returning id into v_st_id;

    insert into app.closed_period_sources (movement_id, closed_cause_id, source_kind, source_id, dependent_operation_id)
    values (v_st_id, v_cause, 'waste', 'l7-w', v_op);

    perform app.replay_prepare_tables ();
    insert into ledger_scratch.recompute_bal (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, cost_known)
    values (v_item, 0, 0, 10, false, true);

    insert into ledger_scratch.recompute_row (
      movement_id, is_pending, batch_id, item_id, movement_type, occurred_at,
      quantity, unit_cost, total_cost, is_input_total, ord_class, line_key, consumed,
      event_position, piece_position, engine_valued, dependent_operation_id, dependent_role, dependent_mode
    ) values
      (v_src_id, false, v_cause, v_item, 'closed_period', '2027-02-02 12:00:00+00', 0, 0, 1.00, false, 2, 0, false, 700002, 10, false, v_op, 'signed_source', 'current_date_source'),
      (v_st_id, false, v_cause, v_item, 'closed_period', '2027-02-02 12:00:00+00', 0, 0, -0.11, false, 0, 0, false, 700002, 12, false, null, null, null);

    perform app.replay_apply_closed_period (v_src_id, v_item, '2027-02-02 12:00:00+00', 0, 0, 1.00, false, 0, null, 'closed_period', 'l7-w', null);

    select jsonb_build_array(
      (curr_cap_targets ->> 'cogs')::numeric,
      (curr_cap_targets ->> 'waste')::numeric,
      (curr_cap_targets ->> 'count')::numeric
    )
    into v_got
    from ledger_scratch.recompute_effect
    where movement_id = v_src_id;

    raise exception 'l7_rb';
  exception
    when others then
      if sqlerrm <> 'l7_rb' then raise; end if;
  end;
  insert into t8l_l7_res values (v_got);
end;
$$;

select
  is (
    (
      select
        got
      from
        t8l_l7_res
    ),
    '[-0.63, -0.13, -0.13]'::jsonb,
    '[8l-L7] Branch 0A 4-way sort_transfer split matches publish ([-0.63,-0.13,-0.13], not old 3-way [-0.64,-0.13,-0.12])'
  );

-- ============================================================================
-- 11. [8l-seed241-half-cent] Assertions for Seed 241 half-piaster boundary
-- ============================================================================
select
  is (
    (
      select
        audit_detail
      from
        t8l_s241_res
    ),
    null::text,
    '[8l-seed241-half-cent] audit Check 12f agrees with publish_replayed_dependents at exact .xx5 boundary (0 rows)'
  );

select
  ok (
    (
      select
        r0_ok
        and v0_ok
      from
        t8l_s241_res
    ),
    '[8l-seed241-half-cent] Branch 0A replay (checkpoint + scratch) matches publish to the piaster (R0 + V0 hold)'
  );

select
  *
from
  finish ();

rollback;
