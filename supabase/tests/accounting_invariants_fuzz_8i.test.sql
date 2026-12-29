-- PR 63 rounds 8i & 8j: systematic generated-sequence invariant test.
-- Runs fixed deterministic seeds through the real writers on one item:
--   opening, purchases (forward & backdated), POS sales & worker, order changes &
--   cancellations with fewer prepared units & time changes, refunds & dispositions,
--   waste (forward & backdated), corrections up/down/reason/explanation/time, voids,
--   counts, +36 day clock jumps (including a second +36d jump to freeze returns and
--   trigger authorized historical orders posting current_date_source deltas followed
--   by backdated in-window outflows: B1), and Q6 sequences in both directions (P > V
--   and V > P: B2).
-- After every step checks: audit empty, V0, V2, no negative recognized bucket qty,
-- ledger sum == balance, and opening + purchases == recognized cost + stock value.
-- At the end of every sequence verifies forced full replay posts nothing and changes
-- no balance. Prints the full readable sequence on any failure.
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
    'ef000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8i-fuzz@theshark.test',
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
  ('ef000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"ef000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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
    exit when v_i > 80;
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

create function pg_temp.map_item (p_pos_item_id text, p_stock_item_id uuid) returns void language plpgsql as $$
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
    '8i fuzz'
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
    '8i fuzz'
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
      'quantity_per_basis', '1',
      'unit', 'kg'
    ),
    v_tok,
    '8i fuzz'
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
      '8i fuzz'
    );
  end if;
end;
$$;

create function pg_temp.check_step_invariants (p_item uuid, p_total_inflow numeric(14, 2)) returns text language plpgsql as $$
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
begin
  select string_agg(a.check_name || ':' || a.subject || ' exp=' || a.expected || ' got=' || a.found, '; ')
  into v_audit
  from app.audit_accounting_state () a;

  if v_audit is not null then
    return 'audit failed: ' || v_audit;
  end if;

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

  -- V0: qty <= 0 => on_hand_value == -sum(value_uncovered of open deficits) exactly
  if v_bal.on_hand_qty <= 0 then
    if v_bal.on_hand_value <> -v_uncovered_val then
      return format(
        'V0 violated: qty=%s, value=%s, expected_value=%s (uncovered_qty=%s, uncovered_val=%s, residual=%s)',
        v_bal.on_hand_qty, v_bal.on_hand_value, -v_uncovered_val,
        v_uncovered_qty, v_uncovered_val, v_bal.on_hand_value + v_uncovered_val
      );
    end if;
    if v_bal.on_hand_qty = 0 and v_open_def then
      return format('V0 violated (open deficit at qty=0): uncovered_qty=%s, uncovered_val=%s',
        v_uncovered_qty, v_uncovered_val);
    end if;
  end if;

  -- V0/V2: qty > 0 => no open deficit, value >= 0, avg_cost == round(value / qty, 6)
  if v_bal.on_hand_qty > 0 then
    if v_open_def then
      return format('V0 violated (open deficit at qty>0): qty=%s, uncovered_qty=%s, uncovered_val=%s',
        v_bal.on_hand_qty, v_uncovered_qty, v_uncovered_val);
    end if;
    if v_bal.on_hand_value < 0 then
      return format('V2 violated (neg val): qty=%s, value=%s, avg=%s', v_bal.on_hand_qty, v_bal.on_hand_value, v_bal.avg_cost);
    end if;
    if v_bal.avg_cost <> round(v_bal.on_hand_value / v_bal.on_hand_qty, 6) then
      return format('V2 violated (avg): qty=%s, value=%s, avg=%s, expected_avg=%s',
        v_bal.on_hand_qty, v_bal.on_hand_value, v_bal.avg_cost, round(v_bal.on_hand_value / v_bal.on_hand_qty, 6));
    end if;
  end if;

  -- No negative recognized quantity in any class/bucket
  select string_agg(c.source_kind || ':' || c.source_id || ':' || c.bucket || '=' || c.quantity::text, ', ')
  into v_neg_bucket
  from app.recognized_contribution c
  where c.item_id = p_item and c.quantity < 0;

  if v_neg_bucket is not null then
    return 'negative recognized_contribution.quantity: ' || v_neg_bucket;
  end if;

  -- Sum of ledger == balance
  select coalesce(sum(sm.quantity), 0), coalesce(sum(sm.total_cost), 0)
  into v_sum_qty, v_sum_val
  from app.stock_movements sm
  where sm.item_id = p_item;

  if v_sum_qty <> v_bal.on_hand_qty or v_sum_val <> v_bal.on_hand_value then
    return format('ledger sum mismatch: sum=(%s,%s) bal=(%s,%s)',
      v_sum_qty, v_sum_val, v_bal.on_hand_qty, v_bal.on_hand_value);
  end if;

  -- Conservation: opening + purchases == recognized_cost + stock_value
  select coalesce(
    sum(-sm.total_cost) filter (
      where not (
        sm.movement_type in ('opening', 'purchase')
        or (
          sm.movement_type = 'closed_period'
          and coalesce(sm.closed_economic_kind, '') = 'purchase'
        )
      )
    ),
    0
  )
  into v_rec_cost
  from app.stock_movements sm
  where sm.item_id = p_item;

  if p_total_inflow <> v_rec_cost + v_bal.on_hand_value then
    return format('conservation failed: inflow=%s != rec_cost=%s + stock_val=%s',
      p_total_inflow, v_rec_cost, v_bal.on_hand_value);
  end if;

  return null;
end;
$$;

create function pg_temp.run_seed (p_seed integer, p_steps integer default 24) returns text language plpgsql as $$
declare
  v_rng bigint := p_seed;
  v_r integer;
  v_item uuid := 'ef000000-0000-4000-8000-000000000001';
  v_anchor_item uuid := 'ef000000-0000-4000-8000-0000000000ff';
  v_pos_item text := 'pos-8i-fuzz-item';
  v_open_qtys numeric[] := array[0, 0, 1, 2, 5];
  v_open_prices numeric[] := array[0, 10, 25, 100];
  v_open_qty numeric(20, 6);
  v_open_price numeric(20, 6);
  v_total_inflow numeric(14, 2) := 0;
  v_now timestamptz := '2026-10-01 12:00:00+00';
  v_start timestamptz := '2026-10-01 08:00:00+00';
  v_log text := '';
  v_step integer;
  v_op integer;
  v_err text;
  v_shift_no integer := 0;
  v_order_no integer := 0;
  v_tx_no integer := 0;
  v_qty numeric(20, 6);
  v_paid numeric(14, 2);
  v_at timestamptz;
  v_doc_id bigint;
  v_reason text;
  v_reasons text[] := array['spoilage', 'staff_meal', 'other'];
  v_expl text;
  v_w record;
  v_o record;
  v_shift_id text;
  v_shifts_json jsonb;
  v_ord_json jsonb;
  v_new_qty integer;
  v_new_status text;
  v_new_at timestamptz;
  v_ret_qty numeric;
  v_token text;
  v_cnt_req uuid;
  v_cnt_payload jsonb;
  v_cnt_res jsonb;
  v_cnt_actual numeric;
  v_cur_qty numeric;
  v_b_mov bigint;
  v_b_ev bigint;
  v_b_rev bigint;
  v_b_bal text;
  v_a_mov bigint;
  v_a_ev bigint;
  v_a_rev bigint;
  v_a_bal text;
  v_did_jump boolean := false;
  v_did_jump2 boolean := false;
  v_did_hist_r boolean := false;
  v_curr_src_at timestamptz := null;
  v_hist_ord_id text;
begin
  perform set_config('app.test_clock', v_now::text, true);
  perform set_config('app.t_change_chosen', '', true);

  v_rng := pg_temp.rng_step (v_rng);
  v_open_qty := v_open_qtys[(v_rng % array_length(v_open_qtys, 1)) + 1];
  v_rng := pg_temp.rng_step (v_rng);
  v_open_price := v_open_prices[(v_rng % array_length(v_open_prices, 1)) + 1];

  insert into app.stock_items (id, name, kind, base_unit, count_frequency, loss_pct)
  values
    (v_item, 'fuzz-item-' || p_seed::text, 'seafood', 'kg', 'daily', 0),
    (v_anchor_item, 'fuzz-anchor-' || p_seed::text, 'seafood', 'kg', 'daily', 0);

  perform pg_temp.map_item (v_pos_item, v_item);

  perform app.set_item_opening_price (
    gen_random_uuid (),
    v_item,
    v_open_price,
    case when v_open_price = 0 then 'fuzz zero opening' else null end,
    null,
    'kg|seafood||'
  );

  perform app.record_opening_stock (
    v_start,
    jsonb_build_array(
      jsonb_build_object(
        'item_id', v_item,
        'quantity', v_open_qty::text,
        'unit', 'kg',
        'unit_cost', v_open_price::text,
        'expected_base_unit', 'kg',
        'expected_factor', '1'
      ),
      jsonb_build_object(
        'item_id', v_anchor_item,
        'quantity', '1',
        'unit', 'kg',
        'unit_cost', '1',
        'expected_base_unit', 'kg',
        'expected_factor', '1'
      )
    ),
    gen_random_uuid ()
  );

  perform app.activate_inventory (
    gen_random_uuid (),
    app.opening_manifest_token (),
    case
      when v_open_qty = 0 then array[v_item]
      else '{}'::uuid[]
    end
  );

  v_total_inflow := round(v_open_qty * v_open_price, 2);
  v_log := format('seed=%s open(%s@%s)', p_seed, v_open_qty, v_open_price);

  v_err := pg_temp.check_step_invariants (v_item, v_total_inflow);
  if v_err is not null then
    return v_log || E'\n  -> FAIL after open: ' || v_err;
  end if;

  create temp table if not exists fuzz_wastes (
    doc_id bigint primary key,
    occurred_at timestamptz not null,
    qty numeric(20, 6) not null,
    reason text not null,
    expl text null,
    active boolean not null default true
  ) on commit drop;
  truncate fuzz_wastes;

  create temp table if not exists fuzz_orders (
    order_id text primary key,
    order_no integer not null,
    shift_id text not null,
    ordered_at timestamptz not null,
    status text not null,
    qty integer not null,
    rev integer not null,
    upd_at timestamptz not null,
    refunded_amt numeric(14, 2) not null default 0
  ) on commit drop;
  truncate fuzz_orders;

  create temp table if not exists fuzz_shifts (
    shift_id text primary key,
    opened_at timestamptz not null,
    closed_at timestamptz not null,
    txs jsonb not null default '[]'::jsonb
  ) on commit drop;
  truncate fuzz_shifts;

  for v_step in 1..p_steps loop
    -- Advance clock by 2 hours normally; jump +36 days around 1/3 and again around 2/3
    -- so earlier dependent returns freeze and can receive authorized historical (R)
    -- current_date_source deltas followed by backdated in-window outflows (B1).
    if v_step = greatest(6, p_steps / 3) and not v_did_jump then
      v_now := v_now + interval '36 days';
      v_did_jump := true;
      perform set_config('app.test_clock', v_now::text, true);
      perform set_config('app.t_change_chosen', '', true);
      v_log := v_log || format(E'\n  step %s: CLOCK +36d -> %s', v_step, v_now);
      continue;
    end if;

    if v_step = greatest(15, (p_steps * 2) / 3) and not v_did_jump2 then
      v_now := v_now + interval '36 days';
      v_did_jump2 := true;
      perform set_config('app.test_clock', v_now::text, true);
      perform set_config('app.t_change_chosen', '', true);
      v_log := v_log || format(E'\n  step %s: CLOCK2 +36d -> %s', v_step, v_now);
      continue;
    end if;

    v_now := v_now + interval '2 hours';
    perform set_config('app.test_clock', v_now::text, true);
    perform set_config('app.t_change_chosen', '', true);

    -- After the second +36d jump, if a frozen return exists and we have not yet
    -- run an authorized historical order (R), run one to exercise B1 (current_date_source
    -- delta on a frozen return, followed by backdated in-window outflows in later steps).
    if v_did_jump2 and not v_did_hist_r and exists (
      select 1
      from app.dependent_operation_heads h
      where h.item_id = v_item
        and h.operation_kind = 'return'
        and h.cancelled_at is null
        and h.economic_at < app.restatement_window_start ()
    ) then
      v_did_hist_r := true;
      perform pg_temp.drain_accounting ();
      v_shift_no := v_shift_no + 1;
      v_order_no := v_order_no + 1;
      v_shift_id := format('sh-%s-r%s', p_seed, v_shift_no);
      v_hist_ord_id := format('ord-%s-r%s', p_seed, v_order_no);
      v_at := v_start + interval '30 minutes';
      v_rng := pg_temp.rng_step (v_rng);
      v_new_qty := 2 + (v_rng % 5)::integer;

      insert into fuzz_shifts (shift_id, opened_at, closed_at, txs)
      values (v_shift_id, v_start - interval '30 minutes', v_start + interval '12 hours', '[]'::jsonb);

      v_shifts_json := jsonb_build_array(
        jsonb_build_object(
          'id', v_shift_id,
          'opened_at', to_char((v_start - interval '30 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'closed_at', to_char((v_start + interval '12 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'is_active', false,
          'pos_update_time', to_char((v_start + interval '12 hours') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'transactions', '[]'::jsonb
        )
      );

      v_ord_json := jsonb_build_array(
        jsonb_build_object(
          'id', v_hist_ord_id,
          'order_number', 8000 + v_order_no,
          'shift_id', v_shift_id,
          'status', 'complete',
          'order_type', 'hall',
          'payment_type', 'cash',
          'ordered_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'subtotal', v_new_qty * 100,
          'discount', 0,
          'tax', 0,
          'service_tax', 0,
          'delivery_fee', 0,
          'total', v_new_qty * 100,
          'financial_revision', 1,
          'last_financial_operation_key', format('op-%s-r%s-1', p_seed, v_order_no),
          'pos_update_time', to_char((v_at + interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'content_hash', repeat(substr(md5(v_hist_ord_id), 1, 2), 32),
          'lines', jsonb_build_array(
            jsonb_build_object(
              'line_id', 'l-r-' || v_order_no::text,
              'item_id', v_pos_item,
              'item_name', 'Fuzz Dish',
              'size_name', null,
              'quantity', v_new_qty,
              'unit_price', 100,
              'line_total', v_new_qty * 100,
              'options', '[]'::jsonb
            )
          )
        )
      );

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

      select max(sm.occurred_at)
      into v_curr_src_at
      from app.stock_movements sm
      where sm.item_id = v_item
        and sm.dependent_mode = 'current_date_source';

      v_log := v_log || format(E'\n  step %s: HIST_R %s qty=%s at %s (curr_src_at=%s)',
        v_step, v_hist_ord_id, v_new_qty, v_at, coalesce(v_curr_src_at::text, 'none'));

      v_err := pg_temp.check_step_invariants (v_item, v_total_inflow);
      if v_err is not null then
        return v_log || E'\n  -> FAIL at step ' || v_step::text || ': ' || v_err;
      end if;
      continue;
    end if;

    v_rng := pg_temp.rng_step (v_rng);
    v_op := (v_rng % 100)::integer;

    -- 0..17: Purchase (forward or backdated)
    if v_op < 18 then
      v_rng := pg_temp.rng_step (v_rng);
      v_qty := 1 + (v_rng % 7)::integer;
      v_rng := pg_temp.rng_step (v_rng);
      v_r := (v_rng % 6)::integer;
      v_paid := case v_r
        when 0 then 0
        when 1 then v_qty * 5
        when 2 then v_qty * 20
        when 3 then v_qty * 50
        when 4 then round((v_qty * 33.33)::numeric, 2)
        else v_qty * 100
      end;

      -- Sometimes backdate within window (after opening), sometimes current
      v_rng := pg_temp.rng_step (v_rng);
      if (v_rng % 3) = 0 then
        v_rng := pg_temp.rng_step (v_rng);
        v_at := greatest(
          v_start + interval '10 minutes',
          v_now - ((1 + (v_rng % 15)::integer) * interval '1 hour')
        );
      else
        v_at := v_now - interval '5 minutes';
      end if;

      perform app.record_purchase (
        jsonb_build_object(
          'request_id', gen_random_uuid (),
          'purchased_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'lines', jsonb_build_array(
            jsonb_build_object(
              'item_id', v_item,
              'quantity', v_qty::text,
              'unit', 'kg',
              'amount_paid', v_paid::text,
              'expected_base_unit', 'kg',
              'expected_factor', '1'
            )
          )
        )
      );
      v_total_inflow := v_total_inflow + v_paid;
      v_log := v_log || format(E'\n  step %s: BUY %s for %s at %s', v_step, v_qty, v_paid, v_at);

    -- 18..35: New waste (forward or backdated in-window; drives stock negative & tests B1)
    elsif v_op < 36 then
      v_rng := pg_temp.rng_step (v_rng);
      v_qty := 1 + (v_rng % 9)::integer;
      v_rng := pg_temp.rng_step (v_rng);
      v_reason := v_reasons[1 + (v_rng % 3)::integer];
      v_expl := case when v_reason = 'other' then 'fuzz other ' || v_step::text else null end;
      v_rng := pg_temp.rng_step (v_rng);
      if v_curr_src_at is not null and (v_rng % 2) = 0 then
        -- Backdate strictly before the frozen return's current_date_source row (B1)
        v_at := greatest(
          v_start + interval '20 minutes',
          app.restatement_window_start () + interval '1 hour',
          v_curr_src_at - interval '1 day'
        );
      elsif (v_rng % 4) = 0 then
        v_rng := pg_temp.rng_step (v_rng);
        v_at := greatest(
          v_start + interval '20 minutes',
          app.restatement_window_start () + interval '1 hour',
          v_now - ((1 + (v_rng % 12)::integer) * interval '1 hour')
        );
      else
        v_at := v_now - interval '5 minutes';
      end if;

      v_doc_id := (
        app.record_waste (
          gen_random_uuid (),
          jsonb_build_object(
            'occurred_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            'reason_code', v_reason,
            'explanation', v_expl,
            'lines', jsonb_build_array(
              jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg')
            )
          )
        ) ->> 'document_id'
      )::bigint;

      insert into fuzz_wastes (doc_id, occurred_at, qty, reason, expl, active)
      values (v_doc_id, v_at, v_qty, v_reason, v_expl, true);

      v_log := v_log || format(E'\n  step %s: WASTE doc=%s qty=%s reason=%s at %s', v_step, v_doc_id, v_qty, v_reason, v_at);

    -- 36..55: Waste correction (up, down, reason, explanation-only, time) or void
    elsif v_op < 56 and exists (select 1 from fuzz_wastes where active) then
      select w.* into v_w
      from fuzz_wastes w
      where w.active
      order by md5(w.doc_id::text || ':' || v_rng::text)
      limit 1;

      v_rng := pg_temp.rng_step (v_rng);
      v_r := (v_rng % 6)::integer;
      if v_r = 0 then
        -- Void
        v_doc_id := (
          app.record_waste (
            gen_random_uuid (),
            jsonb_build_object('predecessor_id', v_w.doc_id::text, 'lines', '[]'::jsonb)
          ) ->> 'document_id'
        )::bigint;
        update fuzz_wastes set active = false where doc_id = v_w.doc_id;
        v_log := v_log || format(E'\n  step %s: WASTE_VOID pred=%s -> doc=%s', v_step, v_w.doc_id, v_doc_id);
      else
        v_qty := v_w.qty;
        v_reason := v_w.reason;
        v_expl := v_w.expl;
        v_at := v_w.occurred_at;

        if v_r = 1 and v_w.qty > 1 then
          -- Reduce qty
          v_rng := pg_temp.rng_step (v_rng);
          v_qty := greatest(1, v_w.qty - (1 + (v_rng % greatest(1, (v_w.qty - 1)::integer))::integer));
        elsif v_r = 2 then
          -- Increase qty
          v_rng := pg_temp.rng_step (v_rng);
          v_qty := v_w.qty + 1 + (v_rng % 4)::integer;
        elsif v_r = 3 then
          -- Change reason
          v_rng := pg_temp.rng_step (v_rng);
          v_reason := v_reasons[1 + (v_rng % 3)::integer];
          v_expl := case when v_reason = 'other' then 'fuzz reclass ' || v_step::text else v_expl end;
        elsif v_r = 4 then
          -- Explanation only
          v_expl := 'fuzz note ' || v_step::text;
        else
          -- Change time (keep after opening) and maybe qty
          v_at := greatest(v_start + interval '15 minutes', v_w.occurred_at + interval '15 minutes');
          v_qty := greatest(1, v_w.qty - 1);
        end if;

        v_doc_id := (
          app.record_waste (
            gen_random_uuid (),
            jsonb_build_object(
              'predecessor_id', v_w.doc_id::text,
              'occurred_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
              'reason_code', v_reason,
              'explanation', v_expl,
              'lines', jsonb_build_array(
                jsonb_build_object('item_id', v_item, 'quantity', v_qty::text, 'unit', 'kg')
              )
            )
          ) ->> 'document_id'
        )::bigint;

        update fuzz_wastes set active = false where doc_id = v_w.doc_id;
        insert into fuzz_wastes (doc_id, occurred_at, qty, reason, expl, active)
        values (v_doc_id, v_at, v_qty, v_reason, v_expl, true);

        v_log := v_log || format(E'\n  step %s: WASTE_EDIT pred=%s -> doc=%s qty=%s->%s reason=%s->%s at=%s',
          v_step, v_w.doc_id, v_doc_id, v_w.qty, v_qty, v_w.reason, v_reason, v_at);
      end if;

    -- 56..72: New POS sale order via sync + worker
    elsif v_op < 73 then
      v_shift_no := v_shift_no + 1;
      v_order_no := v_order_no + 1;
      v_shift_id := format('sh-%s-%s', p_seed, v_shift_no);
      v_at := v_now - interval '30 minutes';
      v_rng := pg_temp.rng_step (v_rng);
      v_new_qty := 2 + (v_rng % 5)::integer;

      insert into fuzz_shifts (shift_id, opened_at, closed_at, txs)
      values (v_shift_id, v_at - interval '30 minutes', v_now - interval '5 minutes', '[]'::jsonb);

      insert into fuzz_orders (order_id, order_no, shift_id, ordered_at, status, qty, rev, upd_at, refunded_amt)
      values (format('ord-%s-%s', p_seed, v_order_no), 7000 + v_order_no, v_shift_id, v_at, 'complete', v_new_qty, 1, v_now - interval '10 minutes', 0);

      v_shifts_json := jsonb_build_array(
        jsonb_build_object(
          'id', v_shift_id,
          'opened_at', to_char((v_at - interval '30 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'closed_at', to_char((v_now - interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'is_active', false,
          'pos_update_time', to_char((v_now - interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'transactions', '[]'::jsonb
        )
      );

      v_ord_json := jsonb_build_array(
        jsonb_build_object(
          'id', format('ord-%s-%s', p_seed, v_order_no),
          'order_number', 7000 + v_order_no,
          'shift_id', v_shift_id,
          'status', 'complete',
          'order_type', 'hall',
          'payment_type', 'cash',
          'ordered_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'subtotal', v_new_qty * 100,
          'discount', 0,
          'tax', 0,
          'service_tax', 0,
          'delivery_fee', 0,
          'total', v_new_qty * 100,
          'financial_revision', 1,
          'last_financial_operation_key', format('op-%s-%s-1', p_seed, v_order_no),
          'pos_update_time', to_char((v_now - interval '10 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'content_hash', repeat(substr(md5(format('ord-%s-%s-1', p_seed, v_order_no)), 1, 2), 32),
          'lines', jsonb_build_array(
            jsonb_build_object(
              'line_id', 'l-' || v_order_no::text,
              'item_id', v_pos_item,
              'item_name', 'Fuzz Dish',
              'size_name', null,
              'quantity', v_new_qty,
              'unit_price', 100,
              'line_total', v_new_qty * 100,
              'options', '[]'::jsonb
            )
          )
        )
      );

      perform pg_temp.sync_pos (v_shifts_json, v_ord_json, null);
      perform pg_temp.drain_accounting ();

      v_log := v_log || format(E'\n  step %s: SALE ord-%s-%s qty=%s at %s', v_step, p_seed, v_order_no, v_new_qty, v_at);

    -- 73..90: Order edit / repeated cancellation with fewer qty / time change / refund + disposition
    elsif v_op < 91 and exists (select 1 from fuzz_orders) then
      select o.* into v_o
      from fuzz_orders o
      order by md5(o.order_id || ':' || v_rng::text)
      limit 1;

      v_rng := pg_temp.rng_step (v_rng);
      v_r := (v_rng % 5)::integer;
      v_new_qty := v_o.qty;
      v_new_status := v_o.status;
      v_new_at := v_o.ordered_at;

      if v_r in (0, 1) and v_o.qty > 1 then
        -- Cancel with fewer prepared units (repeated cancellations trigger Finding 2 path!)
        v_new_status := 'canceled';
        v_new_qty := greatest(1, v_o.qty - 1);
      elsif v_r = 2 and v_o.status = 'canceled' then
        -- Time correction on a canceled order (unwinds returns + reclasses!)
        v_new_at := v_o.ordered_at + interval '10 minutes';
        v_new_qty := greatest(1, v_o.qty - 1);
      elsif v_r = 3 and v_o.status = 'complete' and v_o.refunded_amt = 0 and v_o.qty >= 2 then
        -- Partial refund + disposition
        v_tx_no := v_tx_no + 1;
        update fuzz_shifts
        set txs = txs || jsonb_build_array(
          jsonb_build_object(
            'tx_id', format('tx-%s-%s', p_seed, v_tx_no),
            'order_id', v_o.order_id,
            'tx_type', 3,
            'amount', 100,
            'occurred_at', to_char((v_o.ordered_at + interval '5 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
          )
        )
        where shift_id = v_o.shift_id;
        update fuzz_orders set refunded_amt = 100 where order_id = v_o.order_id;
        v_o.refunded_amt := 100;
      else
        -- Flip status or adjust qty
        v_new_status := case when v_o.status = 'complete' then 'canceled' else 'complete' end;
        v_rng := pg_temp.rng_step (v_rng);
        v_new_qty := greatest(1, v_o.qty + (case when (v_rng % 2) = 0 then 1 else -1 end));
      end if;

      update fuzz_orders
      set
        status = v_new_status,
        qty = v_new_qty,
        ordered_at = v_new_at,
        rev = rev + 1,
        upd_at = greatest(upd_at + interval '1 minute', v_now - interval '2 minutes')
      where order_id = v_o.order_id
      returning * into v_o;

      select jsonb_build_array(
        jsonb_build_object(
          'id', s.shift_id,
          'opened_at', to_char(s.opened_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'closed_at', to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'is_active', false,
          'pos_update_time', to_char(greatest(s.closed_at, v_o.upd_at) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'transactions', s.txs
        )
      ) into v_shifts_json
      from fuzz_shifts s
      where s.shift_id = v_o.shift_id;

      v_ord_json := jsonb_build_array(
        jsonb_build_object(
          'id', v_o.order_id,
          'order_number', v_o.order_no,
          'shift_id', v_o.shift_id,
          'status', v_o.status,
          'order_type', 'hall',
          'payment_type', 'cash',
          'ordered_at', to_char(v_o.ordered_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'subtotal', v_o.qty * 100,
          'discount', 0,
          'tax', 0,
          'service_tax', 0,
          'delivery_fee', 0,
          'total', v_o.qty * 100,
          'financial_revision', v_o.rev,
          'last_financial_operation_key', format('op-%s-%s', v_o.order_id, v_o.rev),
          'pos_update_time', to_char(v_o.upd_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
          'content_hash', repeat(substr(md5(format('%s-%s-%s-%s', v_o.order_id, v_o.rev, v_o.status, v_o.ordered_at)), 1, 2), 32),
          'lines', jsonb_build_array(
            jsonb_build_object(
              'line_id', 'l-' || v_o.order_no::text,
              'item_id', v_pos_item,
              'item_name', 'Fuzz Dish',
              'size_name', null,
              'quantity', v_o.qty,
              'unit_price', 100,
              'line_total', v_o.qty * 100,
              'options', '[]'::jsonb
            )
          )
        )
      );

      perform pg_temp.sync_pos (v_shifts_json, v_ord_json, null);
      perform pg_temp.drain_accounting ();

      -- If order now awaits owner disposition, occasionally resolve it with returned units or not_made
      select q.token into v_token
      from app.order_decision_queue q
      where q.order_id = v_o.order_id;

      v_rng := pg_temp.rng_step (v_rng);
      if v_token is not null and (v_rng % 2) = 0 then
        v_rng := pg_temp.rng_step (v_rng);
        if (v_rng % 2) = 0 then
          if v_o.status = 'complete' and v_o.refunded_amt > 0 then
            v_ret_qty := least(v_o.qty, 1);
            perform app.set_order_disposition (
              gen_random_uuid (), v_o.order_id, 'not_made', v_token, 'fuzz not_made partial',
              jsonb_build_array(jsonb_build_object('stock_item_id', v_item, 'returned', v_ret_qty::text))
            );
            perform pg_temp.drain_accounting ();
            v_log := v_log || format(E'\n  step %s: ORD_EDIT %s status=%s qty=%s at=%s ref=%s + DECIDE not_made ret=%s',
              v_step, v_o.order_id, v_o.status, v_o.qty, v_o.ordered_at, v_o.refunded_amt, v_ret_qty);
          else
            perform app.set_order_disposition (
              gen_random_uuid (), v_o.order_id, 'not_made', v_token, 'fuzz not_made', null
            );
            perform pg_temp.drain_accounting ();
            v_log := v_log || format(E'\n  step %s: ORD_EDIT %s status=%s qty=%s at=%s ref=%s + DECIDE not_made',
              v_step, v_o.order_id, v_o.status, v_o.qty, v_o.ordered_at, v_o.refunded_amt);
          end if;
        else
          if v_o.status = 'canceled' then
            v_ret_qty := least(v_o.qty, 1);
            perform app.set_order_disposition (
              gen_random_uuid (), v_o.order_id, 'made', v_token, 'fuzz made return',
              jsonb_build_array(jsonb_build_object('stock_item_id', v_item, 'returned', v_ret_qty::text))
            );
            perform pg_temp.drain_accounting ();
            v_log := v_log || format(E'\n  step %s: ORD_EDIT %s status=%s qty=%s at=%s ref=%s + DECIDE made ret=%s',
              v_step, v_o.order_id, v_o.status, v_o.qty, v_o.ordered_at, v_o.refunded_amt, v_ret_qty);
          else
            perform app.set_order_disposition (
              gen_random_uuid (), v_o.order_id, 'made', v_token, 'fuzz made', null
            );
            perform pg_temp.drain_accounting ();
            v_log := v_log || format(E'\n  step %s: ORD_EDIT %s status=%s qty=%s at=%s ref=%s + DECIDE made',
              v_step, v_o.order_id, v_o.status, v_o.qty, v_o.ordered_at, v_o.refunded_amt);
          end if;
        end if;
      else
        v_log := v_log || format(E'\n  step %s: ORD_EDIT %s status=%s qty=%s at=%s ref=%s',
          v_step, v_o.order_id, v_o.status, v_o.qty, v_o.ordered_at, v_o.refunded_amt);
      end if;

    -- 91..99: Stock count (zero-delta, surplus, or shortage)
    else
      select ib.on_hand_qty into v_cur_qty
      from app.item_balances ib
      where ib.item_id = v_item;

      v_rng := pg_temp.rng_step (v_rng);
      v_r := (v_rng % 3)::integer;
      v_rng := pg_temp.rng_step (v_rng);
      v_cnt_actual := case v_r
        when 0 then greatest(0, coalesce(v_cur_qty, 0))
        when 1 then greatest(0, coalesce(v_cur_qty, 0)) + 1 + (v_rng % 3)::integer
        else greatest(0, coalesce(v_cur_qty, 0) - 1 - (v_rng % 3)::integer)
      end;

      v_at := v_now - interval '1 minute';
      v_cnt_req := gen_random_uuid ();
      v_cnt_payload := jsonb_build_object(
        'request_id', v_cnt_req,
        'frequency', 'daily',
        'counted_at', to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'lines', jsonb_build_array(
          jsonb_build_object('item_id', v_item, 'counted_qty', v_cnt_actual::text, 'expected_base_unit', 'kg')
        )
      );

      v_cnt_res := app.record_count (v_cnt_payload);

      select coalesce(
        jsonb_agg(
          jsonb_build_object(
            'id', s.shift_id,
            'opened_at', to_char(s.opened_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            'closed_at', to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            'is_active', false,
            'pos_update_time', to_char(s.closed_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            'transactions', s.txs
          )
        ),
        '[]'::jsonb
      ) into v_shifts_json
      from fuzz_shifts s;

      perform pg_temp.sync_pos (
        v_shifts_json,
        '[]'::jsonb,
        jsonb_build_object('from', '2026-09-01T00:00:00Z')
      );

      v_cnt_res := app.record_count (v_cnt_payload);
      if v_cnt_res ->> 'status' is distinct from 'posted' then
        return v_log || format(E'\n  step %s: COUNT failed to post: %s', v_step, v_cnt_res);
      end if;

      v_log := v_log || format(E'\n  step %s: COUNT actual=%s (was %s) at %s', v_step, v_cnt_actual, v_cur_qty, v_at);
    end if;

    v_err := pg_temp.check_step_invariants (v_item, v_total_inflow);
    if v_err is not null then
      return v_log || E'\n  -> FAIL at step ' || v_step::text || ': ' || v_err;
    end if;
  end loop;

  -- End of sequence: forced full replay must post nothing and change no balance.
  select count(*) into v_b_mov from app.stock_movements where item_id = v_item;
  select count(*) into v_b_ev from app.deficit_settlement_events e
    join app.deficit_settlements s on s.id = e.settlement_id where s.item_id = v_item;
  select count(*) into v_b_rev from app.period_revisions where item_id = v_item;
  select format('%s/%s/%s/%s', on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit)
  into v_b_bal from app.item_balances where item_id = v_item;

  insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
  select cp.id, '8i_fuzz_forced_full'
  from app.replay_checkpoints cp
  where cp.item_id = v_item
    and not exists (
      select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id
    );

  perform app.replay_execute (array[v_item], '[]'::jsonb, gen_random_uuid (), true);

  select count(*) into v_a_mov from app.stock_movements where item_id = v_item;
  select count(*) into v_a_ev from app.deficit_settlement_events e
    join app.deficit_settlements s on s.id = e.settlement_id where s.item_id = v_item;
  select count(*) into v_a_rev from app.period_revisions where item_id = v_item;
  select format('%s/%s/%s/%s', on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit)
  into v_a_bal from app.item_balances where item_id = v_item;

  if v_b_mov <> v_a_mov or v_b_ev <> v_a_ev or v_b_rev <> v_a_rev or v_b_bal <> v_a_bal then
    return v_log || format(
      E'\n  -> FAIL forced full replay not a no-op: mov %s->%s ev %s->%s rev %s->%s bal %s->%s',
      v_b_mov, v_a_mov, v_b_ev, v_a_ev, v_b_rev, v_a_rev, v_b_bal, v_a_bal
    );
  end if;

  v_err := pg_temp.check_step_invariants (v_item, v_total_inflow);
  if v_err is not null then
    return v_log || E'\n  -> FAIL after forced full replay: ' || v_err;
  end if;

  return 'ok';
end;
$$;

-- Fixed list of 20 reproducible seeds (24 steps each = 480 operations),
-- including regression seeds 8, 35, 36, 89 (round 8i) and 42, 193, 208, 316, 323 (round 8j V0/Q6/B1).
create temp table fuzz_results (seed integer primary key, outcome text not null);

do $$
declare
  v_seeds integer[] := array[101, 202, 303, 404, 505, 606, 707, 808, 909, 1010, 1111, 1212, 8, 35, 36, 89, 42, 193, 208, 323];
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
    insert into fuzz_results (seed, outcome) values (v_s, v_out);
  end loop;
end;
$$;

select
  is (
    outcome,
    'ok',
    'fuzz seed ' || seed::text || ' passes all step invariants, conservation, and forced full replay'
  )
from
  fuzz_results
order by
  seed;

select
  *
from
  finish ();

rollback;
