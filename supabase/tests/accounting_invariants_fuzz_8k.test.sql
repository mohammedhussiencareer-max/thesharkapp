-- PR 63 round 8k: systematic generated-sequence invariant fuzz test for V0, R0, C0, A0.
-- Targets the B1 class shape:
--   Phase 1 (Day 1): alternating high/low price purchases & multiple wastes so an
--                    earlier historical order R flips wastes in OPPOSITE directions.
--   Phase 2 (CLOCK1 +36d): multiple closed dependent returns (op1, op2, ...) plus
--                          in-window outflows keeping shelf value near the 0 floor.
--   Phase 3 (CLOCK2 +36d): authorized historical order R updating >= 2 frozen returns
--                          of OPPOSITE sign in one run near the 0 value floor.
--   Phase 4 (CLOCK3 +36d): ordinary sealed in-window purchases (forward & backdated),
--                          wastes, edits, and counts after the HIST_R day closes.
-- After EVERY step asserts:
--   - V0, V2, audit_accounting_state() = 0 rows, ledger sum == balance, conservation,
--     and no negative recognized bucket quantity;
--   - C0: on every non-historical step, zero new stock_movements and zero new
--         period_revisions dated before restatement_window_start();
--   - R0: inside a rolled-back savepoint (so live checkpoints stay intact), BOTH
--         from-checkpoint and from-scratch forced full replay leave movements
--         (count, amounts, keys, days), balances, and period_revisions identical.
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
    '00000000-0000-0000-8000-000000000000',
    'ef800000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8k-fuzz@theshark.test',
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
  ('ef800000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"ef800000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

create function pg_temp.rng_step (p_state bigint) returns bigint language sql immutable as $$
  select (p_state * 1103515245 + 12345) % 2147483648;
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
    if coalesce((v_res ->> 'failed')::integer, 0) > 0 then
      raise exception 'run_accounting_work failed on %: %', v_head ->> 'order_id', v_res;
    end if;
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
  perform app.set_pos_option_policy (gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8k fuzz');
  v_tok := app.packaging_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8k fuzz');
  v_tok := app.pos_base_schedule (p_pos_item_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos_item_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_stock_item_id::text, 'quantity_per_basis', '1', 'unit', 'kg'),
    v_tok, '8k fuzz'
  );
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8k fuzz');
  end if;
end;
$$;

create function pg_temp.item_snapshot (p_item uuid) returns jsonb language sql as $$
  select jsonb_build_object(
    'bal', (
      select jsonb_build_array(on_hand_qty::numeric, on_hand_value::numeric, avg_cost::numeric, has_uncovered_deficit)
      from app.item_balances where item_id = p_item
    ),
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

create function pg_temp.check_step_invariants (
  p_item uuid,
  p_total_inflow numeric(14, 2),
  p_is_historical boolean,
  p_win_before timestamptz,
  p_max_mov_before bigint,
  p_max_rev_before bigint,
  p_check_r0 boolean
) returns text language plpgsql as $$
declare
  v_audit text;
  v_bal app.item_balances;
  v_sum_qty numeric(20, 6);
  v_sum_val numeric(14, 2);
  v_open_def boolean;
  v_uncovered_val numeric(14, 2);
  v_uncovered_qty numeric(20, 6);
  v_neg_bucket text;
  v_rec_cost numeric(14, 2);
  v_c0_mov text;
  v_c0_rev text;
  v_snap_before jsonb;
  v_snap_cp jsonb;
  v_snap_full jsonb;
  v_r0_err text := null;
begin
  -- 1. C0: non-historical step must not write any movement or period_revision dated < p_win_before
  if not p_is_historical and p_win_before is not null then
    select string_agg(
      format('mov#%s(%s at %s cost=%s mode=%s)', sm.id, sm.movement_type, sm.occurred_at, sm.total_cost, coalesce(sm.dependent_mode, '')),
      ', '
    )
    into v_c0_mov
    from app.stock_movements sm
    where sm.item_id = p_item
      and sm.id > p_max_mov_before
      and sm.occurred_at < p_win_before;

    if v_c0_mov is not null then
      return format('C0 violated (closed-day movement < %s): %s', p_win_before, v_c0_mov);
    end if;

    select string_agg(
      format('rev#%s(mov#%s at %s %s=%s)', pr.id, sm.id, sm.occurred_at, pr.bucket, pr.amount),
      ', '
    )
    into v_c0_rev
    from app.period_revisions pr
    join app.stock_movements sm on sm.id = pr.source_movement_id
    where pr.item_id = p_item
      and pr.id > p_max_rev_before
      and sm.occurred_at < p_win_before;

    if v_c0_rev is not null then
      return format('C0 violated (closed-day revision < %s): %s', p_win_before, v_c0_rev);
    end if;
  end if;

  -- 2. Audit empty (includes A0 checks)
  select string_agg(a.check_name || ':' || a.subject || ' exp=' || a.expected || ' got=' || a.found, '; ')
  into v_audit
  from app.audit_accounting_state () a;

  if v_audit is not null then
    return 'audit failed: ' || v_audit;
  end if;

  -- 3. V0 + V2 + ledger sum + conservation
  select ib.* into v_bal
  from app.item_balances ib
  where ib.item_id = p_item;

  if not found then
    if exists (select 1 from app.stock_movements sm where sm.item_id = p_item) then
      return 'missing item_balances row';
    end if;
    return null;
  end if;

  select
    coalesce(sum(pd.qty_uncovered), 0::numeric(20, 6)),
    coalesce(sum(pd.value_uncovered), 0::numeric(14, 2))
  into v_uncovered_qty, v_uncovered_val
  from app.provisional_deficits pd
  where pd.item_id = p_item and pd.qty_uncovered > 0;

  v_open_def := (v_uncovered_qty > 0);

  if v_bal.on_hand_qty <= 0 then
    if v_bal.on_hand_value <> -v_uncovered_val then
      return format('V0 violated: qty=%s val=%s exp=%s', v_bal.on_hand_qty, v_bal.on_hand_value, -v_uncovered_val);
    end if;
    if v_bal.on_hand_qty = 0 and v_open_def then
      return format('V0 violated (open deficit at qty=0): uq=%s uv=%s', v_uncovered_qty, v_uncovered_val);
    end if;
  else
    if v_open_def then
      return format('V0 violated (open deficit at qty>0): qty=%s uq=%s', v_bal.on_hand_qty, v_uncovered_qty);
    end if;
    if v_bal.on_hand_value < 0 then
      return format('V2 violated (neg val): qty=%s val=%s', v_bal.on_hand_qty, v_bal.on_hand_value);
    end if;
    if v_bal.avg_cost <> round(v_bal.on_hand_value / v_bal.on_hand_qty, 6) then
      return format('V2 violated (avg): qty=%s val=%s avg=%s', v_bal.on_hand_qty, v_bal.on_hand_value, v_bal.avg_cost);
    end if;
  end if;

  select string_agg(c.source_kind || ':' || c.source_id || ':' || c.bucket || '=' || c.quantity::text, ', ')
  into v_neg_bucket
  from app.recognized_contribution c
  where c.item_id = p_item and c.quantity < 0;

  if v_neg_bucket is not null then
    return 'negative recognized_contribution.quantity: ' || v_neg_bucket;
  end if;

  -- D0: what the books recognize as waste is what the live waste documents say.
  select format('recognized %s, live documents %s', r.qty, d.qty)
  into v_neg_bucket
  from
    (
      select coalesce(sum(c.quantity), 0) as qty
      from app.recognized_contribution c
      where c.item_id = p_item and c.source_kind = 'waste'
    ) r
    cross join (select coalesce(sum(w.qty), 0) as qty from fuzz8k_wastes w where w.active) d
  where r.qty <> d.qty;

  if v_neg_bucket is not null then
    return 'D0 violated: ' || v_neg_bucket;
  end if;

  select coalesce(sum(sm.quantity), 0), coalesce(sum(sm.total_cost), 0)
  into v_sum_qty, v_sum_val
  from app.stock_movements sm
  where sm.item_id = p_item;

  if v_sum_qty <> v_bal.on_hand_qty or v_sum_val <> v_bal.on_hand_value then
    return format('ledger sum mismatch: sum=(%s,%s) bal=(%s,%s)', v_sum_qty, v_sum_val, v_bal.on_hand_qty, v_bal.on_hand_value);
  end if;

  select coalesce(
    sum(-sm.total_cost) filter (
      where not (
        sm.movement_type in ('opening', 'purchase')
        or (sm.movement_type = 'closed_period' and coalesce(sm.closed_economic_kind, '') = 'purchase')
      )
    ),
    0
  )
  into v_rec_cost
  from app.stock_movements sm
  where sm.item_id = p_item;

  if p_total_inflow <> v_rec_cost + v_bal.on_hand_value then
    return format('conservation failed: inflow=%s != rec_cost=%s + stock_val=%s', p_total_inflow, v_rec_cost, v_bal.on_hand_value);
  end if;

  -- 4. R0: forced replay (both from earliest valid checkpoint and from scratch) is a no-op
  if p_check_r0 then
    v_snap_before := pg_temp.item_snapshot (p_item);
    begin
      perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);
      v_snap_cp := pg_temp.item_snapshot (p_item);

      insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
      select cp.id, '8k_fuzz_r0_full'
      from app.replay_checkpoints cp
      where cp.item_id = p_item
        and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);

      perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);
      v_snap_full := pg_temp.item_snapshot (p_item);

      if v_snap_before <> v_snap_cp then
        v_r0_err := format('R0 violated (from-checkpoint replay mutated state): before=%s after=%s', v_snap_before, v_snap_cp);
      elsif v_snap_before <> v_snap_full then
        v_r0_err := format('R0 violated (from-scratch replay mutated state): before=%s after=%s', v_snap_before, v_snap_full);
      end if;
      raise exception 'r0_done';
    exception
      when others then
        if sqlerrm <> 'r0_done' then
          raise;
        end if;
    end;

    if v_r0_err is not null then
      return v_r0_err;
    end if;
  end if;

  return null;
end;
$$;

create function pg_temp.run_seed (p_seed integer, p_steps integer default 24) returns text language plpgsql as $$
declare
  v_rng bigint := p_seed;
  v_r integer;
  v_item uuid := 'ef800000-0000-4000-8000-000000000001';
  v_anchor_item uuid := 'ef800000-0000-4000-8000-0000000000ff';
  v_pos_item text := 'pos-8k-fuzz-item';
  v_total_inflow numeric(14, 2) := 0;
  -- 8u rule T1: the last purchase of day 1 is dated 12:30.
  v_now timestamptz := '2026-10-01 12:30:00+00';
  v_start timestamptz := '2026-10-01 08:00:00+00';
  v_log text := '';
  v_step integer;
  v_op integer;
  v_err text;
  v_shift_no integer := 0;
  v_order_no integer := 0;
  v_qty numeric(20, 6);
  v_paid numeric(14, 2);
  v_at timestamptz;
  v_doc_id bigint;
  v_reason text;
  v_reasons text[] := array['spoilage', 'staff_meal', 'other'];
  v_expl text;
  v_w record;
  v_shift_id text;
  v_shifts_json jsonb;
  v_ord_json jsonb;
  v_new_qty integer;
  v_cnt_req uuid;
  v_cnt_payload jsonb;
  v_cnt_res jsonb;
  v_cnt_actual numeric;
  v_cur_qty numeric;
  v_hist_ord_id text;
  v_did_jump1 boolean := false;
  v_did_jump2 boolean := false;
  v_did_jump3 boolean := false;
  v_hist_done integer := 0;
  v_hist_target integer;
  v_hist_split integer;
  v_hist_rem integer;
  v_hist_same_instant boolean;
  v_hist_first_at timestamptz := null;
  v_is_hist_step boolean;
  v_win_before timestamptz;
  v_max_mov_before bigint;
  v_max_rev_before bigint;
  v_p1 numeric;
  v_p2 numeric;
  v_p3 numeric;
  v_q1 integer;
  v_q2 integer;
  v_q3 integer;
  v_r_qty integer;
begin
  perform set_config('app.test_clock', v_now::text, true);
  perform set_config('app.t_change_chosen', '', true);

  insert into app.stock_items (id, name, kind, base_unit, count_frequency, loss_pct)
  values
    (v_item, 'fuzz8k-item-' || p_seed::text, 'seafood', 'kg', 'daily', 0),
    (v_anchor_item, 'fuzz8k-anchor-' || p_seed::text, 'seafood', 'kg', 'daily', 0);

  perform pg_temp.map_item (v_pos_item, v_item);
  perform app.set_item_opening_price (gen_random_uuid (), v_item, 10, null, null, 'kg|seafood||');

  perform app.record_opening_stock (
    v_start,
    jsonb_build_array(
      jsonb_build_object('item_id', v_anchor_item, 'quantity', '1', 'unit', 'kg', 'unit_cost', '1', 'expected_base_unit', 'kg', 'expected_factor', '1')
    ),
    gen_random_uuid ()
  );

  perform app.activate_inventory (
    gen_random_uuid (),
    app.opening_manifest_token (),
    array[v_item]
  );

  perform pg_temp.drain_accounting ();

  create temp table if not exists fuzz8k_wastes (
    doc_id bigint primary key,
    occurred_at timestamptz not null,
    qty numeric(20, 6) not null,
    reason text not null,
    expl text null,
    active boolean not null default true,
    returned boolean not null default false
  ) on commit drop;
  truncate fuzz8k_wastes;

  create temp table if not exists fuzz8k_shifts (
    shift_id text primary key,
    opened_at timestamptz not null,
    closed_at timestamptz not null,
    txs jsonb not null default '[]'::jsonb
  ) on commit drop;
  truncate fuzz8k_shifts;

  -- Seed Phase 1 (Day 1): alternating high/low price purchases and >= 2 wastes so a later
  -- historical order R shifts W1 DOWN (negative delta) and W2 UP (positive delta), or vice versa!
  v_rng := pg_temp.rng_step (v_rng);
  v_q1 := 6 + (v_rng % 7)::integer;
  v_rng := pg_temp.rng_step (v_rng);
  v_q2 := 6 + (v_rng % 7)::integer;
  v_rng := pg_temp.rng_step (v_rng);
  v_q3 := 6 + (v_rng % 7)::integer;
  v_rng := pg_temp.rng_step (v_rng);
  if (v_rng % 2) = 0 then
    v_p1 := 100; v_p2 := 10; v_p3 := 100;
  else
    v_p1 := 80; v_p2 := 5; v_p3 := 120;
  end if;
  v_r_qty := v_q1;
  v_hist_rem := v_r_qty;
  v_hist_target := case when (p_seed % 3) = 0 then 3 else 2 end;
  v_hist_same_instant := ((p_seed % 2) = 0);

  v_log := format('seed=%s d1=(%s@%s, %s@%s, %s@%s)', p_seed, v_q1, v_p1, v_q2, v_p2, v_q3, v_p3);

  -- Buy 1 (09:00), Waste 1 (11:00), Buy 2 (11:30), Waste 2 (12:00), Buy 3 (12:30)
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_q1::text, 'unit', 'kg', 'amount_paid', (v_q1 * v_p1)::text, 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_total_inflow := v_total_inflow + v_q1 * v_p1;

  v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_q1::text, 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, active) values (v_doc_id, '2026-10-01T11:00:00Z', v_q1, 'spoilage', true);

  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_q2::text, 'unit', 'kg', 'amount_paid', (v_q2 * v_p2)::text, 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_total_inflow := v_total_inflow + v_q2 * v_p2;

  v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_q2::text, 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, active) values (v_doc_id, '2026-10-01T12:00:00Z', v_q2, 'spoilage', true);

  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_q3::text, 'unit', 'kg', 'amount_paid', (v_q3 * v_p3)::text, 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_total_inflow := v_total_inflow + v_q3 * v_p3;

  v_err := pg_temp.check_step_invariants (v_item, v_total_inflow, false, null, 0, 0, true);
  if v_err is not null then
    return v_log || E'\n  -> FAIL after Day 1 setup: ' || v_err;
  end if;

  for v_step in 1..p_steps loop
    v_is_hist_step := false;

    -- Clock jumps:
    --   step 3: +36d (Day 1 wastes close -> create multiple dependent returns op1, op2)
    --   step 10: +36d (op1, op2 freeze -> run 2-3 HIST_R orders across days and at same instant)
    --   step 16: +36d (HIST_R current-date days close -> run sealed in-window backdated buys/wastes/edits/counts)
    if v_step = 3 and not v_did_jump1 then
      v_now := v_now + interval '36 days';
      v_did_jump1 := true;
      perform set_config('app.test_clock', v_now::text, true);
      perform set_config('app.t_change_chosen', '', true);
      v_log := v_log || format(E'\n  step %s: CLOCK1 +36d -> %s', v_step, v_now);
      continue;
    elsif v_step = 10 and not v_did_jump2 then
      v_now := v_now + interval '36 days';
      v_did_jump2 := true;
      perform set_config('app.test_clock', v_now::text, true);
      perform set_config('app.t_change_chosen', '', true);
      v_log := v_log || format(E'\n  step %s: CLOCK2 +36d -> %s', v_step, v_now);
      continue;
    elsif v_step = 16 and not v_did_jump3 then
      v_now := v_now + interval '36 days';
      v_did_jump3 := true;
      perform set_config('app.test_clock', v_now::text, true);
      perform set_config('app.t_change_chosen', '', true);
      v_log := v_log || format(E'\n  step %s: CLOCK3 +36d -> %s', v_step, v_now);
      continue;
    end if;

    -- Keep exact same instant for 2nd historical order on even seeds (B2 same-instant multi-run shape);
    -- advance +1 day on odd seeds or 3rd historical order (B1 multi-day catch-up shape).
    if v_did_jump2 and not v_did_jump3 and v_hist_done > 0 and v_hist_done < v_hist_target then
      if v_hist_done = 1 and v_hist_same_instant then
        -- Pinned clock: exact same v_now as HIST_R1!
        perform set_config('app.test_clock', v_now::text, true);
        perform set_config('app.t_change_chosen', '', true);
      else
        v_now := v_now + interval '1 day';
        perform set_config('app.test_clock', v_now::text, true);
        perform set_config('app.t_change_chosen', '', true);
      end if;
    else
      v_now := v_now + interval '4 hours';
      perform set_config('app.test_clock', v_now::text, true);
      perform set_config('app.t_change_chosen', '', true);
    end if;

    v_win_before := app.restatement_window_start (v_now);
    select coalesce(max(id), 0) into v_max_mov_before from app.stock_movements where item_id = v_item;
    select coalesce(max(id), 0) into v_max_rev_before from app.period_revisions where item_id = v_item;

    -- Right after CLOCK1 (steps 4..7): preferentially return closed Day-1 wastes to create
    -- >= 2 dependent returns (op1, op2) and drain stock near the 0 value floor.
    if v_did_jump1 and not v_did_jump2 and v_step in (4, 6) and exists (
      select 1 from fuzz8k_wastes w where w.active and not w.returned and w.occurred_at < v_win_before
    ) then
      select w.* into v_w
      from fuzz8k_wastes w
      where w.active and not w.returned and w.occurred_at < v_win_before
      order by w.occurred_at, w.doc_id
      limit 1;

      v_rng := pg_temp.rng_step (v_rng);
      v_qty := greatest(1, least(v_w.qty - 1, 1 + (v_rng % greatest(1, (v_w.qty - 1)::integer))::integer));

      v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
        'predecessor_id', v_w.doc_id::text,
        'occurred_at', to_char(v_w.occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'reason_code', v_w.reason,
        'explanation', v_w.expl,
        'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg'))
      )) ->> 'document_id')::bigint;

      update fuzz8k_wastes set active = false, returned = true where doc_id = v_w.doc_id;
      insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, expl, active, returned)
      values (v_doc_id, v_w.occurred_at, v_qty, v_w.reason, v_w.expl, true, true);
      v_log := v_log || format(E'\n  step %s: CLOSED_RETURN pred=%s -> doc=%s qty=%s->%s', v_step, v_w.doc_id, v_doc_id, v_w.qty, v_qty);

    -- Between op1 and op2 (step 5): in-window waste to pull stock near the 0 value floor
    elsif v_did_jump1 and not v_did_jump2 and v_step = 5 then
      select coalesce(on_hand_qty, 0) into v_cur_qty from app.item_balances where item_id = v_item;
      v_rng := pg_temp.rng_step (v_rng);
      v_qty := greatest(1, least(greatest(1, v_cur_qty - 2), 4 + (v_rng % 6)::integer));
      v_at := v_now - interval '10 minutes';
      v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
        'occurred_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'reason_code', 'spoilage',
        'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg'))
      )) ->> 'document_id')::bigint;
      insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, active) values (v_doc_id, v_at, v_qty, 'spoilage', true);
      v_log := v_log || format(E'\n  step %s: FLOOR_WASTE doc=%s qty=%s at %s', v_step, v_doc_id, v_qty, v_at);

    -- Right after CLOCK2 (steps 11..13): 2-3 authorized historical orders across multiple days
    -- AND (on even seeds) at the exact same instant, updating >= 2 frozen returns near the 0 floor!
    elsif v_did_jump2 and not v_did_jump3 and v_hist_done < v_hist_target and v_hist_rem > 0 and exists (
      select 1 from app.dependent_operation_heads h
      where h.item_id = v_item and h.operation_kind = 'return' and h.cancelled_at is null and h.economic_at < v_win_before
    ) then
      v_hist_done := v_hist_done + 1;
      v_is_hist_step := true;
      if v_hist_first_at is null then
        v_hist_first_at := v_now;
      end if;
      if v_hist_done = v_hist_target then
        v_hist_split := v_hist_rem;
      else
        v_hist_split := greatest(1, least(v_hist_rem - (v_hist_target - v_hist_done), greatest(1, v_hist_rem / (v_hist_target - v_hist_done + 1))));
      end if;
      v_hist_rem := v_hist_rem - v_hist_split;

      perform pg_temp.drain_accounting ();
      v_shift_no := v_shift_no + 1;
      v_order_no := v_order_no + 1;
      v_shift_id := format('sh8k-%s-r%s', p_seed, v_shift_no);
      v_hist_ord_id := format('ord8k-%s-r%s', p_seed, v_order_no);
      v_at := '2026-10-01 09:50:00+00'::timestamptz + (v_hist_done * interval '10 minutes');

      insert into fuzz8k_shifts (shift_id, opened_at, closed_at, txs)
      values (v_shift_id, '2026-10-01 07:00:00+00', '2026-10-01 22:00:00+00', '[]'::jsonb);

      v_shifts_json := jsonb_build_array(jsonb_build_object(
        'id', v_shift_id, 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
        'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
      ));
      v_ord_json := jsonb_build_array(jsonb_build_object(
        'id', v_hist_ord_id, 'order_number', 9000 + v_order_no, 'shift_id', v_shift_id, 'status', 'complete',
        'order_type', 'hall', 'payment_type', 'cash',
        'ordered_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'subtotal', v_hist_split * 100, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', v_hist_split * 100,
        'financial_revision', 1, 'last_financial_operation_key', format('op8k-%s-r%s', p_seed, v_order_no),
        'pos_update_time', to_char((v_at + interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'content_hash', repeat(substr(md5(v_hist_ord_id), 1, 2), 32),
        'lines', jsonb_build_array(jsonb_build_object(
          'line_id', 'lr-' || v_order_no::text, 'item_id', v_pos_item, 'item_name', 'Fuzz8k Dish',
          'size_name', null, 'quantity', v_hist_split, 'unit_price', 100, 'line_total', v_hist_split * 100, 'options', '[]'::jsonb
        ))
      ));

      perform pg_temp.sync_pos (v_shifts_json, v_ord_json, null);
      delete from app.activation_history_loaded;
      insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
      select ci.order_id, b.bound_at, ci.id, o.ordered_at
      from app.pos_cost_inputs ci
      join app.pos_orders o on o.id = ci.order_id
      cross join app.activation_history_bound b
      where ci.order_id = v_hist_ord_id
      order by ci.input_revision desc
      limit 1;

      perform pg_temp.drain_accounting ();
      v_log := v_log || format(E'\n  step %s: HIST_R%s %s qty=%s at %s (clock=%s)', v_step, v_hist_done, v_hist_ord_id, v_hist_split, v_at, v_now);

    -- Right after multi-run HIST_R finishes (steps 14..15, BEFORE CLOCK3):
    -- SEALED backdated purchase / waste / edit strictly BEFORE v_hist_first_at while
    -- >= 2 current-date groups on the same operation are STILL IN-WINDOW (exact B1 attack3b shape!)
    elsif v_did_jump2 and not v_did_jump3 and v_hist_done >= v_hist_target and v_step in (14, 15) and v_hist_first_at is not null then
      v_at := greatest(v_win_before + interval '1 hour', v_hist_first_at - interval '1 day');
      if v_step = 14 then
        v_rng := pg_temp.rng_step (v_rng);
        v_qty := 2 + (v_rng % 7)::integer;
        v_paid := v_qty * 100;
        perform app.record_purchase (jsonb_build_object(
          'request_id', gen_random_uuid (),
          'purchased_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'lines', jsonb_build_array(jsonb_build_object(
            'item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg',
            'amount_paid', v_paid::text, 'expected_base_unit', 'kg', 'expected_factor', '1'
          ))
        ));
        v_total_inflow := v_total_inflow + v_paid;
        v_log := v_log || format(E'\n  step %s: SEALED_BACKDATED_BUY_BEFORE_CURR %s for %s at %s', v_step, v_qty, v_paid, v_at);
      else
        v_rng := pg_temp.rng_step (v_rng);
        v_qty := 1 + (v_rng % 3)::integer;
        v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
          'occurred_at', to_char((v_at + interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'reason_code', 'spoilage',
          'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg'))
        )) ->> 'document_id')::bigint;
        insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, active) values (v_doc_id, v_at + interval '1 hour', v_qty, 'spoilage', true);
        v_log := v_log || format(E'\n  step %s: SEALED_BACKDATED_WASTE_BEFORE_CURR doc=%s qty=%s at %s', v_step, v_doc_id, v_qty, v_at + interval '1 hour');
      end if;

    -- Right after CLOCK3 (steps 17..18): sealed forward purchase then backdated in-window purchase
    -- (exact 8j/8k C0 closed-day trigger shape!)
    elsif v_did_jump3 and v_step in (17, 18) then
      v_rng := pg_temp.rng_step (v_rng);
      v_qty := 1 + (v_rng % 4)::integer;
      v_paid := v_qty * 10;
      if v_step = 17 then
        v_at := v_now - interval '1 hour';
      else
        v_at := greatest(v_win_before + interval '1 day', v_now - interval '10 days');
      end if;
      perform app.record_purchase (jsonb_build_object(
        'request_id', gen_random_uuid (),
        'purchased_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'lines', jsonb_build_array(jsonb_build_object(
          'item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg',
          'amount_paid', v_paid::text, 'expected_base_unit', 'kg', 'expected_factor', '1'
        ))
      ));
      v_total_inflow := v_total_inflow + v_paid;
      v_log := v_log || format(E'\n  step %s: SEALED_BUY %s for %s at %s', v_step, v_qty, v_paid, v_at);

    else
      -- General random operations (purchases, wastes, waste edits/voids, POS sales, counts)
      v_rng := pg_temp.rng_step (v_rng);
      v_op := (v_rng % 100)::integer;

      if v_op < 30 then
        -- Purchase (forward or in-window backdated)
        v_rng := pg_temp.rng_step (v_rng);
        v_qty := 1 + (v_rng % 6)::integer;
        v_rng := pg_temp.rng_step (v_rng);
        v_r := (v_rng % 5)::integer;
        v_paid := case v_r
          when 0 then 0
          when 1 then v_qty * 5
          when 2 then v_qty * 20
          when 3 then round((v_qty * 33.33)::numeric, 2)
          else v_qty * 100
        end;
        v_rng := pg_temp.rng_step (v_rng);
        if (v_rng % 2) = 0 then
          v_rng := pg_temp.rng_step (v_rng);
          v_at := greatest(v_start + interval '10 minutes', v_win_before + interval '1 hour', v_now - ((1 + (v_rng % 14)::integer) * interval '1 day'));
          if v_at > v_now - interval '5 minutes' then
            v_at := v_now - interval '5 minutes';
          end if;
        else
          v_at := v_now - interval '5 minutes';
        end if;
        perform app.record_purchase (jsonb_build_object(
          'request_id', gen_random_uuid (),
          'purchased_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'lines', jsonb_build_array(jsonb_build_object(
            'item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg',
            'amount_paid', v_paid::text, 'expected_base_unit', 'kg', 'expected_factor', '1'
          ))
        ));
        v_total_inflow := v_total_inflow + v_paid;
        v_log := v_log || format(E'\n  step %s: BUY %s for %s at %s', v_step, v_qty, v_paid, v_at);

      elsif v_op < 55 then
        -- Waste (forward or in-window backdated)
        v_rng := pg_temp.rng_step (v_rng);
        v_qty := 1 + (v_rng % 6)::integer;
        v_rng := pg_temp.rng_step (v_rng);
        v_reason := v_reasons[1 + (v_rng % 3)::integer];
        v_expl := case when v_reason = 'other' then 'fuzz8k ' || v_step::text else null end;
        v_rng := pg_temp.rng_step (v_rng);
        if (v_rng % 3) = 0 then
          v_at := greatest(v_start + interval '20 minutes', v_win_before + interval '1 hour', v_now - interval '12 hours');
        else
          v_at := v_now - interval '5 minutes';
        end if;
        v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
          'occurred_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'reason_code', v_reason,
          'explanation', v_expl,
          'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg'))
        )) ->> 'document_id')::bigint;
        insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, expl, active)
        values (v_doc_id, v_at, v_qty, v_reason, v_expl, true);
        v_log := v_log || format(E'\n  step %s: WASTE doc=%s qty=%s at %s', v_step, v_doc_id, v_qty, v_at);

      elsif v_op < 75 and exists (select 1 from fuzz8k_wastes where active) then
        -- Waste correction or void
        select w.* into v_w
        from fuzz8k_wastes w
        where w.active
        order by md5(w.doc_id::text || ':' || v_rng::text)
        limit 1;

        v_rng := pg_temp.rng_step (v_rng);
        v_r := (v_rng % 4)::integer;
        if v_r = 0 then
          v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
            'predecessor_id', v_w.doc_id::text, 'lines', '[]'::jsonb
          )) ->> 'document_id')::bigint;
          update fuzz8k_wastes set active = false where doc_id = v_w.doc_id;
          v_log := v_log || format(E'\n  step %s: WASTE_VOID pred=%s -> doc=%s', v_step, v_w.doc_id, v_doc_id);
        else
          v_qty := case
            when v_r = 1 and v_w.qty > 1 then v_w.qty - 1
            when v_r = 2 then v_w.qty + 2
            else v_w.qty
          end;
          v_reason := case when v_r = 3 then v_reasons[1 + ((v_rng + 1) % 3)::integer] else v_w.reason end;
          v_expl := case when v_reason = 'other' then 'fuzz8k edit ' || v_step::text else v_w.expl end;
          v_doc_id := (app.record_waste (gen_random_uuid (), jsonb_build_object(
            'predecessor_id', v_w.doc_id::text,
            'occurred_at', to_char(v_w.occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            'reason_code', v_reason,
            'explanation', v_expl,
            'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg'))
          )) ->> 'document_id')::bigint;
          update fuzz8k_wastes set active = false where doc_id = v_w.doc_id;
          insert into fuzz8k_wastes (doc_id, occurred_at, qty, reason, expl, active)
          values (v_doc_id, v_w.occurred_at, v_qty, v_reason, v_expl, true);
          v_log := v_log || format(E'\n  step %s: WASTE_EDIT pred=%s -> doc=%s qty=%s->%s', v_step, v_w.doc_id, v_doc_id, v_w.qty, v_qty);
        end if;

      elsif v_op < 90 then
        -- POS sale
        v_shift_no := v_shift_no + 1;
        v_order_no := v_order_no + 1;
        v_shift_id := format('sh8k-%s-%s', p_seed, v_shift_no);
        v_at := v_now - interval '30 minutes';
        v_rng := pg_temp.rng_step (v_rng);
        v_new_qty := 1 + (v_rng % 4)::integer;

        insert into fuzz8k_shifts (shift_id, opened_at, closed_at, txs)
        values (v_shift_id, v_at - interval '30 minutes', v_now - interval '5 minutes', '[]'::jsonb);

        v_shifts_json := jsonb_build_array(jsonb_build_object(
          'id', v_shift_id,
          'opened_at', to_char((v_at - interval '30 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'closed_at', to_char((v_now - interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'is_active', false,
          'pos_update_time', to_char((v_now - interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'transactions', '[]'::jsonb
        ));
        v_ord_json := jsonb_build_array(jsonb_build_object(
          'id', format('ord8k-%s-%s', p_seed, v_order_no), 'order_number', 7000 + v_order_no,
          'shift_id', v_shift_id, 'status', 'complete', 'order_type', 'hall', 'payment_type', 'cash',
          'ordered_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'subtotal', v_new_qty * 100, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', v_new_qty * 100,
          'financial_revision', 1, 'last_financial_operation_key', format('op8k-%s-%s', p_seed, v_order_no),
          'pos_update_time', to_char((v_now - interval '10 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'content_hash', repeat(substr(md5(format('ord8k-%s-%s', p_seed, v_order_no)), 1, 2), 32),
          'lines', jsonb_build_array(jsonb_build_object(
            'line_id', 'l-' || v_order_no::text, 'item_id', v_pos_item, 'item_name', 'Fuzz8k Dish',
            'size_name', null, 'quantity', v_new_qty, 'unit_price', 100, 'line_total', v_new_qty * 100, 'options', '[]'::jsonb
          ))
        ));
        perform pg_temp.sync_pos (v_shifts_json, v_ord_json, null);
        perform pg_temp.drain_accounting ();
        v_log := v_log || format(E'\n  step %s: SALE qty=%s at %s', v_step, v_new_qty, v_at);

      else
        -- Stock count
        select coalesce(ib.on_hand_qty, 0) into v_cur_qty from app.item_balances ib where ib.item_id = v_item;
        v_rng := pg_temp.rng_step (v_rng);
        v_r := (v_rng % 3)::integer;
        v_cnt_actual := case v_r
          when 0 then greatest(0, v_cur_qty)
          when 1 then greatest(0, v_cur_qty) + 2
          else greatest(0, v_cur_qty - 2)
        end;
        -- Every second count is entered late: at an instant that already has later rows (O0).
        v_rng := pg_temp.rng_step (v_rng);
        if (v_rng % 2) = 0 then
          v_at := greatest(v_start + interval '30 minutes', v_win_before + interval '2 hours', v_now - interval '3 days') + v_step * interval '1 second';
        else
          v_at := v_now - interval '1 minute';
        end if;
        v_cnt_req := gen_random_uuid ();
        v_cnt_payload := jsonb_build_object(
          'request_id', v_cnt_req, 'frequency', 'daily',
          'counted_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'lines', jsonb_build_array(jsonb_build_object('item_id', v_item, 'counted_qty', v_cnt_actual::text, 'expected_base_unit', 'kg'))
        );
        v_cnt_res := app.record_count (v_cnt_payload);
        select coalesce(jsonb_agg(jsonb_build_object(
          'id', s.shift_id,
          'opened_at', to_char(s.opened_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'closed_at', to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'is_active', false,
          'pos_update_time', to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'transactions', s.txs
        )), '[]'::jsonb) into v_shifts_json from fuzz8k_shifts s;
        perform pg_temp.sync_pos (v_shifts_json, '[]'::jsonb, jsonb_build_object('from', '2026-09-01T00:00:00Z'));
        v_cnt_res := app.record_count (v_cnt_payload);
        if v_cnt_res ->> 'status' is distinct from 'posted' then
          return v_log || format(E'\n  step %s: COUNT failed: %s', v_step, v_cnt_res);
        end if;
        v_log := v_log || format(E'\n  step %s: COUNT actual=%s (was %s) at %s', v_step, v_cnt_actual, v_cur_qty, v_at);
      end if;
    end if;

    -- Assert V0, C0, A0, and R0 (both from-checkpoint and from-scratch) after EVERY mutating step!
    v_err := pg_temp.check_step_invariants (
      v_item, v_total_inflow, v_is_hist_step, v_win_before, v_max_mov_before, v_max_rev_before, true
    );
    if v_err is not null then
      return v_log || E'\n  -> FAIL at step ' || v_step::text || ': ' || v_err;
    end if;
  end loop;

  return 'ok';
end;
$$;

-- 20 deterministic seeds x 24 steps checking V0, R0, C0, A0 after EVERY mutating step
create temp table fuzz8k_results (seed integer primary key, outcome text not null);

do $$
declare
  v_seeds integer[] := array[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20];
  v_s integer;
  v_out text;
begin
  foreach v_s in array v_seeds loop
    begin
      v_out := pg_temp.run_seed (v_s, 24);
      raise exception 'rollback_seed' using detail = v_out;
    exception
      when others then
        if sqlerrm = 'rollback_seed' then
          get stacked diagnostics v_out = pg_exception_detail;
        else
          v_out := format('seed=%s EXCEPTION: %s (%s)', v_s, sqlerrm, sqlstate);
        end if;
    end;
    insert into fuzz8k_results (seed, outcome) values (v_s, v_out);
  end loop;
end;
$$;

select
  is (
    outcome,
    'ok',
    'fuzz8k seed ' || seed::text || ' passes V0, R0, C0, and A0 after every step'
  )
from
  fuzz8k_results
order by
  seed;

select
  *
from
  finish ();

rollback;
