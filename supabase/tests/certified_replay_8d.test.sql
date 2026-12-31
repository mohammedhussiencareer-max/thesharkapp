begin;

select
  plan (72);

-- ============================================================================
-- Round 8d: Certified Replay Fixtures
-- Covers settlement_fixture_inventory.md 8d ownership:
--   F03  (Row 3 — Checkpoint before D + full/resumed equivalence)
--   F04c (Row 4 — Resumed walk with prefix cover outside walk + equivalence)
--   F06b (Row 6 — Economic checkpoint cut at -50 despite dated -100 + equiv)
--   F06c (Row 6 — Count anchor identity on resume + equiv)
--   F17b (Row 17 — Multi-output sort coherent cuts & preserved unrelated cut)
--   Invalidation matrix (D, I, zero-money, count, same-price, reversal, reuse)
--   Full/resumed complete-state equivalence across ALL 8b/8c writer paths
--   F19b (Row 19 pgTAP — 1 active in 100k inactive pairs; 1k receipts vs 20k
--         open deficits; indexed suffix, queue, pair & sort-adjacency scans)
--   Cutover-8d deletions & grants verification
-- ============================================================================
select
  set_config('app.test_clock', '2026-10-01 12:00:00+00', true);

select
  set_config('app.t_change_chosen', '', true);

insert into
  auth.users (id, aud, role, email)
values
  (
    '8d000000-0000-4000-8000-000000000001',
    'authenticated',
    'authenticated',
    'certified-replay-8d@theshark.test'
  );

insert into
  app.owner (user_id)
values
  ('8d000000-0000-4000-8000-000000000001');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"8d000000-0000-4000-8000-000000000001","role":"authenticated"}',
    true
  );

-- Item 6 lock guard: prove replay_certify_cut_before requires the ledger advisory lock
-- BEFORE any writer in this transaction acquires it.
create temp table t_fix1_lock (err text);

do $$
declare
  v_err text := 'no_error';
begin
  begin
    perform app.replay_certify_cut_before (
      array['8d000000-0000-4000-8000-0000000000ff']::uuid[],
      '2026-10-01 00:00:00+00'::timestamptz
    );
  exception
    when others then
      v_err := sqlstate || ':' || sqlerrm;
  end;
  insert into t_fix1_lock values (v_err);
end $$;

select
  is (
    (
      select
        err
      from
        t_fix1_lock
    ),
    '55000:ledger lock is required',
    '[Fix1-6-lock] replay_certify_cut_before rejects calls when ledger advisory lock is not held'
  );

insert into
  app.costing_changes (request_id, kind, payload, result)
values
  (
    '8d000000-0000-4000-8000-0000000000c0',
    'legacy',
    '{}'::jsonb,
    '{}'::jsonb
  );

select
  app.set_order_type_packaging (
    gen_random_uuid(),
    'hall',
    '2026-09-01T00:00:00Z',
    null,
    '{"none": true}'::jsonb,
    (
      select
        app.packaging_order_type_schedule ('hall') ->> 'token'
    ),
    'initial 8d hall packaging'
  );

-- Activate inventory cleanly (empty bound -> seals immediately) so ordinary
-- worker runs work through production run_accounting_work.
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
    '8d000000-0000-4000-8000-0000000000ff',
    '8d activation anchor',
    'seafood',
    'kg',
    'daily',
    null
  );

select
  app.record_opening_stock (
    '2026-09-15T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8d000000-0000-4000-8000-0000000000ff',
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
    '8d000000-0000-4000-8000-00000000f001'
  );

insert into
  app.inventory_activation (
    stock_started_at,
    approved_by,
    request_id,
    opening_manifest_hash
  )
values
  (
    '2026-09-01 08:00:00+00',
    '8d000000-0000-4000-8000-000000000001',
    '8d000000-0000-4000-8000-00000000f002',
    repeat('d', 32)
  );

-- Drain once to seal empty activation history bound.
select
  app.run_accounting_work (gen_random_uuid(), 1);

-- ============================================================================
-- Shared production helpers & complete-state snapshot comparator
-- ============================================================================
create function pg_temp.pin_time (p_at timestamptz) returns void language plpgsql as $$
begin
  perform set_config('app.test_clock', p_at::text, true);
  perform set_config('app.t_change_chosen', '', true);
  delete from app.accounting_window_watermark
  where window_start > app.restatement_window_start (p_at)
    or window_start < app.restatement_window_start (p_at) - interval '60 days';
end;
$$;

create function pg_temp.mk_item (
  p_id uuid,
  p_name text,
  p_seed numeric default null,
  p_kind text default 'seafood',
  p_parent uuid default null
) returns void language plpgsql as $$
begin
  insert into app.stock_items (id, name, kind, base_unit, count_frequency, parent_item_id)
  values (p_id, p_name, p_kind, 'kg', 'daily', p_parent);

  if p_seed is not null then
    perform app.set_item_opening_price (
      gen_random_uuid (), p_id, p_seed, null, null,
      'kg|' || p_kind || '|' || coalesce(p_parent::text, '') || '|'
    );
  end if;
end;
$$;

create function pg_temp.open_item (
  p_item uuid,
  p_at timestamptz,
  p_qty numeric,
  p_unit_cost numeric
) returns uuid language sql as $$
  select app.record_opening_stock (
    p_at,
    jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg',
      'unit_cost', p_unit_cost::text,
      'expected_base_unit', 'kg', 'expected_factor', '1'
    )),
    gen_random_uuid ()
  );
$$;

create function pg_temp.buy (
  p_item uuid,
  p_at timestamptz,
  p_qty numeric,
  p_amount_paid numeric
) returns uuid language sql as $$
  select app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'purchased_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg',
      'amount_paid', p_amount_paid::text,
      'expected_base_unit', 'kg', 'expected_factor', '1'
    ))
  ));
$$;

create function pg_temp.count_item (p_item uuid, p_at timestamptz, p_qty numeric) returns uuid language plpgsql as $$
declare
  v_req uuid := gen_random_uuid ();
  v_payload jsonb := jsonb_build_object(
    'request_id', v_req,
    'frequency', 'daily',
    'counted_at', p_at,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', p_item,
      'counted_qty', p_qty::text,
      'expected_base_unit', 'kg'
    ))
  );
  v_res jsonb;
  v_run_id bigint;
  v_now timestamptz;
begin
  v_res := app.record_count (v_payload);
  if v_res ->> 'status' = 'waiting_for_sync' then
    v_now := greatest(clock_timestamp(), now(), p_at) + interval '10 seconds';
    insert into app.pos_sync_runs (mode, started_at, finished_at, status)
    values ('recent', v_now, v_now + interval '1 second', 'ok')
    returning id into v_run_id;

    v_res := app.record_count (v_payload);
  end if;

  if v_res ->> 'status' <> 'posted' then
    raise exception 'count_item failed: %', v_res;
  end if;

  return (v_res ->> 'count_id')::uuid;
end;
$$;

create function pg_temp.sort_fish (
  p_mixed uuid,
  p_at timestamptz,
  p_taken numeric,
  p_sizes jsonb
) returns uuid language sql as $$
  select app.record_sort (jsonb_build_object(
    'request_id', gen_random_uuid (),
    'mixed_item_id', p_mixed,
    'occurred_at', p_at,
    'qty_taken', p_taken::text,
    'lines', p_sizes
  ));
$$;

create function pg_temp.waste_doc (
  p_item uuid,
  p_at text,
  p_qty numeric,
  p_reason text default 'spoilage',
  p_pred bigint default null,
  p_expl text default null
) returns bigint language sql as $$
  select (app.record_waste (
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
        'lines', jsonb_build_array(jsonb_build_object(
          'item_id', p_item, 'quantity', p_qty::text, 'unit', 'kg'
        ))
      )
    end
  ) ->> 'document_id')::bigint;
$$;

create function pg_temp.map_pos_item (
  p_pos text,
  p_item uuid,
  p_from timestamptz default '2026-09-01 00:00:00+00'
) returns void language plpgsql as $$
begin
  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  select p_from, c.id, p_item, 0
  from app.costing_changes c
  where c.request_id = '8d000000-0000-4000-8000-0000000000c0';

  perform app.set_pos_option_policy (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, p_from, null,
    'none_expected',
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8d mapping'
  );

  perform app.set_base_packaging (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, p_from, null,
    '{"none": true}'::jsonb,
    (select app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8d mapping'
  );

  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos, '["none"]'::jsonb, p_from, null,
    jsonb_build_object('stock_item_id', p_item, 'quantity_per_basis', '1', 'unit', 'kg'),
    (select app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token'), 'initial 8d mapping'
  );
end;
$$;

-- run_accounting_work reports a failed order only in its result (and in
-- app.accounting_work_state); it does not raise. Every helper that drains the
-- queue passes the result here so that a failure stops the test with its cause.
create function pg_temp.assert_work_not_failed (p_result jsonb, p_order_id text) returns void language plpgsql as $$
begin
  if coalesce((p_result ->> 'failed')::integer, 0) > 0 then
    raise exception 'order accounting failed for %: % (%)', p_order_id,
      (select ws.last_error_code || ' ' || coalesce(ws.last_reason, '')
       from app.accounting_work_state ws where ws.order_id = p_order_id),
      p_result;
  end if;
end;
$$;

create function pg_temp.post_pos_order (
  p_order_id text,
  p_shift_id text,
  p_at timestamptz,
  p_pos_item text,
  p_qty numeric,
  p_status text default 'complete',
  p_total numeric default 0
) returns void language plpgsql as $$
declare
  v_head jsonb;
  v_res jsonb;
  v_i integer := 0;
  v_hash text := rpad(md5(p_order_id || '|' || p_status || '|' || p_qty::text || '|' || clock_timestamp()::text), 64, 'd');
begin
  insert into app.pos_orders (
    id, shift_id, status, order_type, ordered_at,
    subtotal, discount, tax, service_tax, delivery_fee, total,
    pos_update_time, content_hash, missing_from_pos
  ) values (
    p_order_id, p_shift_id, p_status, 'hall', p_at,
    p_total, 0, 0, 0, 0, p_total,
    p_at, v_hash, false
  )
  on conflict (id) do update set
    shift_id = excluded.shift_id,
    ordered_at = excluded.ordered_at,
    status = excluded.status,
    subtotal = excluded.subtotal,
    total = excluded.total,
    version = app.pos_orders.version + 1,
    pos_update_time = app.pos_orders.pos_update_time + interval '1 second',
    content_hash = excluded.content_hash;

  delete from app.pos_order_lines where order_id = p_order_id;
  insert into app.pos_order_lines (
    order_id, line_id, item_id, item_name, quantity,
    weighted_qty, weighted_unit, options, line_total
  ) values (
    p_order_id, 'l1-' || p_order_id, p_pos_item, p_pos_item, p_qty,
    null, null, '[]'::jsonb, p_total
  );

  perform app.capture_pos_order_snapshot (p_order_id, null, 'sync');
  perform app.append_pos_cost_input (p_order_id, null, 'sync');

  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_head <> 'null'::jsonb and v_i < 200 loop
    v_res := app.run_accounting_work (
      gen_random_uuid (), 1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    -- The worker swallows a failed run and counts it. A helper that ignored it
    -- would let a failed posting pass as "nothing to do".
    perform pg_temp.assert_work_not_failed (v_res, v_head ->> 'order_id');
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
  if v_head is not null and v_head <> 'null'::jsonb then
    raise exception 'failed to drain accounting_next_work for % (head=%)', p_order_id, v_head;
  end if;
end;
$$;

create function pg_temp.decide_order (p_order_id text, p_decision text) returns void language plpgsql as $$
declare
  v_head jsonb;
  v_res jsonb;
  v_i integer := 0;
begin
  perform app.set_order_disposition (
    gen_random_uuid (),
    p_order_id,
    p_decision,
    (select ds.token from app.order_disposition_state ds where ds.order_id = p_order_id),
    '8d decision ' || p_decision,
    null
  );

  v_head := app.accounting_next_work () -> 'head';
  while v_head is not null and v_head <> 'null'::jsonb and v_i < 200 loop
    v_res := app.run_accounting_work (
      gen_random_uuid (), 1,
      v_head ->> 'order_id',
      (v_head ->> 'work_generation')::integer
    );
    perform pg_temp.assert_work_not_failed (v_res, v_head ->> 'order_id');
    v_head := app.accounting_next_work () -> 'head';
    v_i := v_i + 1;
  end loop;
  if v_head is not null and v_head <> 'null'::jsonb then
    raise exception 'failed to drain accounting_next_work for % (head=%)', p_order_id, v_head;
  end if;
end;
$$;

-- Since round 8t a change of class together with a quantity inside the window replaces
-- the lines and makes no return. B4b, B8 and the silent B9 are about what a standing
-- return does under later walks, so their first such reduction is saved alone at a
-- clock at which the order has left the window (a closed correction: the return) and
-- the clock then goes back; the change of class follows with the quantity unchanged.
-- A clock does not go back in production: there a return beside living lines comes
-- from a date that left the window and came back (dependent_valuation_8c, FIX5-B).
create function pg_temp.return_after_window (
  p_order_id text,
  p_shift_id text,
  p_at timestamptz,
  p_pos_item text,
  p_qty numeric,
  p_clock timestamptz default '2026-11-20 12:00:00+00'
) returns void language plpgsql as $$
declare
  v_now timestamptz := current_setting ('app.test_clock')::timestamptz;
begin
  perform pg_temp.pin_time (p_clock);
  perform pg_temp.post_pos_order (p_order_id, p_shift_id, p_at, p_pos_item, p_qty);
  perform pg_temp.pin_time (v_now);
end;
$$;

create function pg_temp.certify_now (p_items uuid[]) returns void language sql as $$
  select app.replay_execute (p_items, '[]'::jsonb, gen_random_uuid (), true);
$$;

create function pg_temp.latest_valid_cp (p_item uuid) returns bigint language sql as $$
  select cp.id
  from app.replay_checkpoints cp
  where cp.item_id = p_item
    and not exists (
      select 1 from app.replay_checkpoint_invalidations inv
      where inv.checkpoint_id = cp.id
    )
  order by cp.cut_occurred_at desc, cp.id desc
  limit 1;
$$;

create function pg_temp.cp_is_valid (p_cp_id bigint) returns boolean language sql as $$
  select exists (
    select 1 from app.replay_checkpoints cp
    where cp.id = p_cp_id
      and not exists (
        select 1 from app.replay_checkpoint_invalidations inv
        where inv.checkpoint_id = cp.id
      )
  );
$$;

create function pg_temp.plan_root_buffers (p_plan text) returns bigint language sql immutable as $$
  select coalesce(sum((page.hit[1])::bigint), 0)
  from (
    select pg_catalog.regexp_match(
      coalesce(p_plan, ''),
      'shared((?:\s+(?:hit|read|dirtied|written)=[0-9]+)+)'
    ) as seg
  ) first_seg,
  lateral pg_catalog.regexp_matches(coalesce(first_seg.seg[1], ''), '(?:hit|read)=([0-9]+)', 'g') as page (hit);
$$;

create function pg_temp.inventory_equation_holds (p_item uuid) returns boolean language sql as $$
  select (
    select coalesce(sum(sm.total_cost), 0) = b.on_hand_value
       and coalesce(sum(sm.quantity), 0) = b.on_hand_qty
    from app.stock_movements sm
    join app.item_balances b on b.item_id = sm.item_id
    where sm.item_id = p_item
    group by b.on_hand_value, b.on_hand_qty
  );
$$;

create function pg_temp.profit_equation_holds (p_item uuid) returns boolean language sql as $$
  select (
    select
      coalesce(sum(sm.total_cost) filter (
        where sm.movement_type in ('opening', 'purchase', 'sort_in', 'sort_out')
           or (sm.movement_type = 'closed_period' and sm.closed_bucket in ('inventory', 'sort_transfer'))
      ), 0) - b.on_hand_value
      =
      -coalesce(sum(sm.total_cost) filter (
        where sm.movement_type in (
          'sale', 'sale_reversal', 'waste', 'waste_reversal',
          'sort_loss', 'count_adjustment', 'count_compensation', 'cost_adjustment'
        )
        or (sm.movement_type = 'closed_period' and sm.closed_bucket in ('cogs', 'waste', 'count'))
      ), 0)
    from app.stock_movements sm
    join app.item_balances b on b.item_id = sm.item_id
    where sm.item_id = p_item
    group by b.on_hand_value
  );
$$;

-- Complete-state snapshot comparator (C1): maps generated IDs to deterministic
-- logical piece/movement/source keys and covers balances, unfiltered
-- provisional_deficits, open_deficit_queue (all FIFO columns), physical
-- stock_movements, deficit_settlements + effects, deficit_settlement_events +
-- deltas, movement_value_heads, dependent_operation_heads + class_amounts,
-- reversal_settlement_splits, stock_count_postings, stock_count_derivations,
-- movement_attributions, source_classification_intervals,
-- recognized_class_amounts, recognized_contribution, replay_checkpoints +
-- deficits + invalidations, and equations.
-- Rule M: under one pinned clock every posting gets its own instant, some
-- microseconds after the one before it. The full and the resumed item are posted
-- one after the other, so their instants differ only below the millisecond.
create function pg_temp.to_ms (p jsonb) returns jsonb language sql immutable as $$
  select regexp_replace(p::text, '(T[0-9]{2}:[0-9]{2}:[0-9]{2})[.]000[0-9]{3}([+])', '\1\2', 'g')::jsonb;
$$;

create function pg_temp.snapshot_raw (p_items uuid[]) returns jsonb language sql as $$
  with mapped as (
    select u.item_id, 'item_' || u.ord::text as lbl
    from unnest(p_items) with ordinality as u (item_id, ord)
  ),
  -- Deterministic per-item logical key for every physical stock_movements row.
  mov_ranked as (
    select
      m.lbl,
      sm.id as movement_id,
      sm.item_id,
      dense_rank() over (
        partition by m.lbl
        order by coalesce(sm.event_position, sm.id)
      ) as ev_pos_rank,
      jsonb_build_array(
        m.lbl,
        date_trunc('milliseconds', sm.occurred_at),
        sm.movement_type,
        sm.piece_position,
        row_number() over (
          partition by m.lbl, date_trunc('milliseconds', sm.occurred_at), sm.movement_type, sm.piece_position
          order by coalesce(sm.event_position, sm.id), sm.id
        )
      ) as mov_lkey
    from mapped m
    join app.stock_movements sm on sm.item_id = m.item_id
  ),
  -- Deterministic per-item logical key for every (source_kind, source_id) pair.
  src_all as (
    select m.lbl, m.item_id, k.source_kind, k.source_id, min(k.occurred_at) as first_at, min(k.id) as first_id
    from mapped m join app.accounting_piece_keys k on k.item_id = m.item_id
    group by m.lbl, m.item_id, k.source_kind, k.source_id
    union all
    select m.lbl, m.item_id, dh.source_kind, dh.source_id, min(dh.economic_at), min(dh.id)
    from mapped m join app.dependent_operation_heads dh on dh.item_id = m.item_id
    group by m.lbl, m.item_id, dh.source_kind, dh.source_id
    union all
    select m.lbl, m.item_id, sci.source_kind, sci.source_id, min(sci.effective_from_at), min(sci.id)
    from mapped m join app.source_classification_intervals sci on sci.item_id = m.item_id
    group by m.lbl, m.item_id, sci.source_kind, sci.source_id
    union all
    select m.lbl, m.item_id, r.source_kind, r.source_id, 'infinity'::timestamptz, 9223372036854775807::bigint
    from mapped m join app.recognized_class_amounts r on r.item_id = m.item_id
    group by m.lbl, m.item_id, r.source_kind, r.source_id
    union all
    select m.lbl, m.item_id, rc.source_kind, rc.source_id, 'infinity'::timestamptz, 9223372036854775807::bigint
    from mapped m join app.recognized_contribution rc on rc.item_id = m.item_id
    group by m.lbl, m.item_id, rc.source_kind, rc.source_id
  ),
  src_ranked as (
    select
      lbl,
      item_id,
      source_kind,
      source_id,
      source_kind || '#' || row_number() over (
        partition by lbl, source_kind
        order by min(first_at), min(first_id)
      )::text as src_lkey
    from src_all
    group by lbl, item_id, source_kind, source_id
  ),
  -- Deterministic per-item logical key for every accounting_piece_keys row.
  piece_ranked as (
    select
      m.lbl,
      pk.id as piece_id,
      pk.item_id,
      dense_rank() over (partition by m.lbl order by pk.event_position) as ev_pos_rank,
      dense_rank() over (partition by m.lbl order by pk.tie_breaker) as tb_rank,
      pk.event_position as pk_ev,
      pk.tie_breaker as pk_tb,
      jsonb_build_array(
        m.lbl,
        pk.origin_kind,
        date_trunc('milliseconds', pk.occurred_at),
        pk.ord_class,
        pk.piece_position,
        coalesce(sr.src_lkey, pk.source_kind),
        sm.movement_type,
        pk.count_line_no,
        row_number() over (
          partition by m.lbl, pk.origin_kind, date_trunc('milliseconds', pk.occurred_at), pk.ord_class, pk.piece_position, coalesce(sr.src_lkey, pk.source_kind), sm.movement_type, pk.count_line_no
          order by pk.event_position, pk.tie_breaker, pk.id
        )
      ) as piece_lkey
    from mapped m
    join app.accounting_piece_keys pk on pk.item_id = m.item_id
    left join app.stock_movements sm on sm.id = pk.movement_id
    left join src_ranked sr on sr.item_id = pk.item_id and sr.source_kind = pk.source_kind and sr.source_id = pk.source_id
  ),
  -- Rank of every stored event position / tie breaker among the item's piece keys.
  pk_ev_rank as (
    select s.item_id, s.event_position, dense_rank() over (partition by s.item_id order by s.event_position) as rk
    from (select distinct k.item_id, k.event_position from mapped m join app.accounting_piece_keys k on k.item_id = m.item_id) s
  ),
  pk_tb_rank as (
    select s.item_id, s.tie_breaker, dense_rank() over (partition by s.item_id order by s.tie_breaker) as rk
    from (select distinct k.item_id, k.tie_breaker from mapped m join app.accounting_piece_keys k on k.item_id = m.item_id) s
  ),
  pk_mov_ev as (
    select distinct k.movement_id, k.event_position
    from mapped m join app.accounting_piece_keys k on k.item_id = m.item_id
    where k.movement_id is not null
  ),
  -- Deterministic per-item logical key for every dependent operation head.
  dh_ranked as (
    select
      dh.id as op_id,
      jsonb_build_array(
        m.lbl,
        coalesce(sr.src_lkey, dh.source_kind),
        dh.operation_kind,
        date_trunc('milliseconds', dh.economic_at),
        dh.quantity_intent,
        coalesce(dh.reclass_value, 0),
        row_number() over (
          partition by m.lbl, coalesce(sr.src_lkey, dh.source_kind), dh.operation_kind, date_trunc('milliseconds', dh.economic_at), dh.quantity_intent, coalesce(dh.reclass_value, 0)
          order by dh.event_position, dh.id
        )
      ) as op_lkey
    from mapped m
    join app.dependent_operation_heads dh on dh.item_id = m.item_id
    left join src_ranked sr on sr.item_id = dh.item_id and sr.source_kind = dh.source_kind and sr.source_id = dh.source_id
  ),
  -- Deterministic logical key for every deficit settlement event.
  ev_ranked as (
    select
      ev.id as event_id,
      jsonb_build_array(m.lbl, dp.piece_lkey, ip.piece_lkey, ev.event_no) as ev_lkey
    from mapped m
    join app.deficit_settlements ds on ds.item_id = m.item_id
    join piece_ranked dp on dp.piece_id = ds.deficit_piece_id
    join piece_ranked ip on ip.piece_id = ds.inflow_piece_id
    join app.deficit_settlement_events ev on ev.settlement_id = ds.id
  ),
  -- Deterministic per-item logical key for every count anchor (count_id, line_no).
  count_ranked as (
    select
      m.lbl,
      a.count_id,
      a.line_no,
      jsonb_build_array(
        m.lbl,
        a.counted_at,
        a.line_no,
        a.actual_qty,
        a.economic,
        row_number() over (
          partition by m.lbl, a.counted_at, a.line_no
          order by a.count_id
        )
      ) as count_lkey
    from mapped m
    join app.stock_count_anchors a on a.item_id = m.item_id
  )
  select jsonb_build_object(
    'balances', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, b.on_hand_qty, b.on_hand_value, b.avg_cost, b.has_uncovered_deficit, b.last_occurred_at
      ) order by m.lbl)
      from mapped m
      join app.item_balances b on b.item_id = m.item_id
    ), '[]'::jsonb),
    'provisional_deficits', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, mr.mov_lkey, pd.qty_uncovered, pd.value_uncovered, pd.provisional_unit_cost
      ) order by m.lbl, mr.mov_lkey)
      from mapped m
      join app.provisional_deficits pd on pd.item_id = m.item_id
      join mov_ranked mr on mr.movement_id = pd.movement_id
    ), '[]'::jsonb),
    'open_deficit_queue', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, pr.piece_lkey, q.occurred_at, q.ord_class, pr.ev_pos_rank, q.piece_position, pr.tb_rank,
        coalesce(sr.src_lkey, q.source_kind), q.qty_uncovered, q.value_uncovered, q.provisional_unit_cost,
        -- The queue's own stored order columns: equal to the piece key's, and
        -- ranked among the item's stored event positions and tie breakers.
        q.event_position = pr.pk_ev,
        q.tie_breaker = pr.pk_tb,
        qev.rk,
        qtb.rk
      ) order by m.lbl, q.occurred_at, q.ord_class, pr.ev_pos_rank, q.piece_position, pr.tb_rank, pr.piece_lkey)
      from mapped m
      join app.open_deficit_queue q on q.item_id = m.item_id
      join piece_ranked pr on pr.piece_id = q.piece_id
      left join src_ranked sr on sr.item_id = q.item_id and sr.source_kind = q.source_kind and sr.source_id = q.source_id
      left join pk_ev_rank qev on qev.item_id = q.item_id and qev.event_position = q.event_position
      left join pk_tb_rank qtb on qtb.item_id = q.item_id and qtb.tie_breaker = q.tie_breaker
    ), '[]'::jsonb),
    'stock_movements', coalesce((
      select jsonb_agg(jsonb_build_object(
        'lkey', mr.mov_lkey,
        'ev_rank', mr.ev_pos_rank,
        'qty', sm.quantity,
        'unit', sm.unit_cost,
        'total', sm.total_cost,
        'prov', sm.is_provisional,
        'shift', sm.shift_id,
        'src_type', sm.source_type,
        'adj_tgt', adj.mov_lkey,
        'rev_tgt', rev.mov_lkey,
        'closed_bkt', sm.closed_bucket,
        'closed_ek', sm.closed_economic_kind,
        'cov_inf', cinf.mov_lkey,
        'cov_def', cdef.mov_lkey,
        'locus', sm.settlement_locus,
        'dep_role', sm.dependent_role,
        'dep_mode', sm.dependent_mode,
        'post_bkt', sm.posting_bucket,
        'post_wr', sm.posting_waste_reason,
        'post_rc', sm.posting_report_class,
        'dep_op', case when sm.dependent_operation_id is null then null else coalesce(dhr.op_lkey, '"unmapped"'::jsonb) end,
        'settle_ev', case when sm.settlement_event_id is null then null else coalesce(evr.ev_lkey, '"unmapped"'::jsonb) end
      ) order by m.lbl, sm.occurred_at, sm.movement_type, sm.piece_position, mr.ev_pos_rank,
                 coalesce(adj.mov_lkey, 'null'::jsonb), coalesce(rev.mov_lkey, 'null'::jsonb),
                 coalesce(cinf.mov_lkey, 'null'::jsonb), coalesce(cdef.mov_lkey, 'null'::jsonb),
                 sm.quantity, sm.total_cost, coalesce(sm.posting_bucket, ''), coalesce(sm.closed_bucket, ''),
                 coalesce(sm.dependent_role, ''), coalesce(sm.settlement_locus, ''), mr.mov_lkey)
      from mapped m
      join app.stock_movements sm on sm.item_id = m.item_id
      join mov_ranked mr on mr.movement_id = sm.id
      left join mov_ranked adj on adj.movement_id = sm.adjusts_movement_id
      left join mov_ranked rev on rev.movement_id = sm.reverses_movement_id
      left join mov_ranked cinf on cinf.movement_id = sm.cover_inflow_movement_id
      left join mov_ranked cdef on cdef.movement_id = sm.cover_deficit_movement_id
      left join dh_ranked dhr on dhr.op_id = sm.dependent_operation_id
      left join ev_ranked evr on evr.event_id = sm.settlement_event_id
    ), '[]'::jsonb),
    'settlements', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item', m.lbl,
        'def', dp.piece_lkey,
        'inf', ip.piece_lkey,
        'kind', ds.settlement_kind,
        'qty', ds.settled_qty,
        'P', ds.provisional_value,
        'V', ds.inflow_value,
        'bucket', ds.required_bucket,
        'reason', ds.required_waste_reason,
        'report', ds.required_report_class,
        'shift_res', ds.carrier_shift_resolved,
        'shift_id', ds.carrier_shift_id,
        'event_no', ds.event_no,
        'effects', coalesce((
          select jsonb_agg(jsonb_build_array(
            e.bucket, e.waste_reason, e.report_class, e.posted_b, e.posted_c
          ) order by e.bucket, coalesce(e.waste_reason, ''), coalesce(e.report_class, ''))
          from app.deficit_settlement_effects e
          where e.settlement_id = ds.id
        ), '[]'::jsonb)
      ) order by m.lbl, dp.piece_lkey, ip.piece_lkey)
      from mapped m
      join app.deficit_settlements ds on ds.item_id = m.item_id
      join piece_ranked dp on dp.piece_id = ds.deficit_piece_id
      join piece_ranked ip on ip.piece_id = ds.inflow_piece_id
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item', m.lbl,
        'def', dp.piece_lkey,
        'inf', ip.piece_lkey,
        'event_no', ev.event_no,
        'op', ev.operation,
        'econ_at', ev.economic_at,
        'post_at', ev.posting_at,
        'old', jsonb_build_array(ev.old_kind, ev.old_qty, ev.old_provisional_value, ev.old_inflow_value),
        'new', jsonb_build_array(ev.new_kind, ev.new_qty, ev.new_provisional_value, ev.new_inflow_value),
        'db', ev.delta_b_total,
        'dc', ev.delta_c_total,
        'deltas', coalesce((
          select jsonb_agg(jsonb_build_array(
            d.bucket, d.waste_reason, d.report_class, d.locus, d.delta_amount
          ) order by d.bucket, coalesce(d.waste_reason, ''), coalesce(d.report_class, ''), d.locus)
          from app.deficit_settlement_event_deltas d
          where d.event_id = ev.id
        ), '[]'::jsonb)
      ) order by m.lbl, dp.piece_lkey, ip.piece_lkey, ev.event_no)
      from mapped m
      join app.deficit_settlements ds on ds.item_id = m.item_id
      join piece_ranked dp on dp.piece_id = ds.deficit_piece_id
      join piece_ranked ip on ip.piece_id = ds.inflow_piece_id
      join app.deficit_settlement_events ev on ev.settlement_id = ds.id
    ), '[]'::jsonb),
    'movement_heads', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, pr.piece_lkey,
        h.base_qty, h.base_total, h.base_unit_cost,
        h.opened_deficit_qty, h.opened_deficit_value,
        h.base_adjustment_total, h.settlement_adjustment_total
      ) order by m.lbl, pr.piece_lkey)
      from mapped m
      join app.movement_value_heads h on h.item_id = m.item_id
      join piece_ranked pr on pr.piece_id = h.piece_id
    ), '[]'::jsonb),
    'dependent_heads', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item', m.lbl,
        'src', coalesce(sr.src_lkey, dh.source_kind),
        'kind', dh.operation_kind,
        'econ_at', dh.economic_at,
        'qty_intent', dh.quantity_intent,
        'basis_qty', dh.basis_qty,
        'eff_receipt', dh.effective_receipt_credit,
        'orig_signed', dh.original_signed_source_credit,
        'held', dh.certified_held_effect,
        'cap', dh.cap_allocation,
        'retained_qty', dh.retained_qty,
        'old_bkt', dh.old_bucket,
        'old_wr', dh.old_waste_reason,
        'old_rc', dh.old_report_class,
        'new_bkt', dh.new_bucket,
        'new_wr', dh.new_waste_reason,
        'new_rc', dh.new_report_class,
        'reclass_val', dh.reclass_value,
        'canceled', dh.cancelled_at is not null,
        'classes', coalesce((
          select jsonb_agg(jsonb_build_array(
            c.bucket, c.waste_reason, c.report_class,
            c.basis_amount, c.required_amount,
            c.posted_receipt_amount, c.posted_original_source_amount,
            c.posted_current_date_source_amount, c.posted_cap_amount,
            c.posted_original_reclass_amount, c.posted_current_date_reclass_amount
          ) order by c.bucket, coalesce(c.waste_reason, ''), coalesce(c.report_class, ''))
          from app.dependent_operation_class_amounts c
          where c.operation_id = dh.id
        ), '[]'::jsonb)
      ) order by m.lbl, coalesce(sr.src_lkey, dh.source_kind), dh.economic_at, dh.operation_kind, dh.event_position, dh.quantity_intent, coalesce(dh.reclass_value, 0))
      from mapped m
      join app.dependent_operation_heads dh on dh.item_id = m.item_id
      left join src_ranked sr on sr.item_id = dh.item_id and sr.source_kind = dh.source_kind and sr.source_id = dh.source_id
    ), '[]'::jsonb),
    'reversal_splits', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, mr.mov_lkey, rs.line_no, rs.split_kind,
        dp.piece_lkey, ip.piece_lkey, ev.event_no,
        rs.quantity, rs.amount, rs.bucket, rs.waste_reason, rs.report_class
      ) order by m.lbl, mr.mov_lkey, rs.line_no)
      from mapped m
      join app.stock_movements sm on sm.item_id = m.item_id
      join mov_ranked mr on mr.movement_id = sm.id
      join app.reversal_settlement_splits rs on rs.reversal_movement_id = sm.id
      left join app.deficit_settlements ds on ds.id = rs.settlement_id
      left join piece_ranked dp on dp.piece_id = ds.deficit_piece_id
      left join piece_ranked ip on ip.piece_id = ds.inflow_piece_id
      left join app.deficit_settlement_events ev on ev.id = rs.settlement_event_id
    ), '[]'::jsonb),
    'count_postings', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, cr.count_lkey, scp.posting_role, mr.mov_lkey
      ) order by m.lbl, cr.count_lkey, scp.posting_role, mr.mov_lkey)
      from mapped m
      join app.stock_movements sm on sm.item_id = m.item_id
      join mov_ranked mr on mr.movement_id = sm.id
      join app.stock_count_postings scp on scp.movement_id = sm.id
      join count_ranked cr on cr.count_id = scp.count_id and cr.line_no = scp.line_no
    ), '[]'::jsonb),
    'count_derivations', coalesce((
      select jsonb_agg(jsonb_build_array(
        d.lbl, d.count_lkey, d.deriv_no,
        d.expected_qty, d.required_qty, d.required_value, d.has_pred
      ) order by d.lbl, d.count_lkey, d.deriv_no)
      from (
        select
          m.lbl,
          cr.count_lkey,
          row_number() over (partition by m.lbl, cr.count_lkey order by scd.id) as deriv_no,
          scd.expected_qty,
          scd.required_qty,
          scd.required_value,
          case
            when scd.predecessor_id is null then null
            else coalesce((
              select p.deriv_no
              from (
                select
                  x.id,
                  row_number() over (partition by x.count_id, x.line_no order by x.id) as deriv_no
                from app.stock_count_derivations x
                where x.count_id = a.count_id and x.line_no = a.line_no
              ) p
              where p.id = scd.predecessor_id
            ), -1)
          end as has_pred
        from mapped m
        join app.stock_count_anchors a on a.item_id = m.item_id
        join count_ranked cr on cr.count_id = a.count_id and cr.line_no = a.line_no
        join app.stock_count_derivations scd on scd.count_id = a.count_id and scd.line_no = a.line_no
      ) d
    ), '[]'::jsonb),
    'movement_attributions', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, mr.mov_lkey, ma.shift_id
      ) order by m.lbl, mr.mov_lkey)
      from mapped m
      join app.stock_movements sm on sm.item_id = m.item_id
      join mov_ranked mr on mr.movement_id = sm.id
      join app.movement_attributions ma on ma.movement_id = sm.id
    ), '[]'::jsonb),
    'classification_intervals', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, coalesce(sr.src_lkey, sci.source_kind),
        sci.effective_from_at, sci.effective_to_at,
        sci.bucket, sci.waste_reason, sci.report_class
      ) order by m.lbl, coalesce(sr.src_lkey, sci.source_kind), sci.effective_from_at, sci.effective_from_pos, sci.id)
      from mapped m
      join app.source_classification_intervals sci on sci.item_id = m.item_id
      left join src_ranked sr on sr.item_id = sci.item_id and sr.source_kind = sci.source_kind and sr.source_id = sci.source_id
    ), '[]'::jsonb),
    'recognized_classes', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, coalesce(sr.src_lkey, r.source_kind), r.bucket, r.waste_reason, r.report_class, r.amount
      ) order by m.lbl, coalesce(sr.src_lkey, r.source_kind), r.bucket, coalesce(r.waste_reason, ''), coalesce(r.report_class, ''), r.amount)
      from mapped m
      join app.recognized_class_amounts r on r.item_id = m.item_id
      left join src_ranked sr on sr.item_id = r.item_id and sr.source_kind = r.source_kind and sr.source_id = r.source_id
    ), '[]'::jsonb),
    'recognized_contribution', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, coalesce(sr.src_lkey, rc.source_kind), rc.bucket, rc.quantity, rc.amount
      ) order by m.lbl, coalesce(sr.src_lkey, rc.source_kind), rc.bucket, rc.quantity, rc.amount)
      from mapped m
      join app.recognized_contribution rc on rc.item_id = m.item_id
      left join src_ranked sr on sr.item_id = rc.item_id and sr.source_kind = rc.source_kind and sr.source_id = rc.source_id
    ), '[]'::jsonb),
    'checkpoints', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item', m.lbl,
        'cut_at', cp.cut_occurred_at,
        'max_mov', maxm.mov_lkey,
        'qty', cp.on_hand_qty,
        'val', cp.on_hand_value,
        'avg', cp.avg_cost,
        'cost_known', cp.cost_known,
        'has_def', cp.has_uncovered_deficit,
        'anchors', cp.anchor_count,
        'inv_reason', inv.reason,
        'deficits', coalesce((
          select jsonb_agg(jsonb_build_array(
            dm.mov_lkey, d.qty_uncovered, d.value_uncovered, d.provisional_unit_cost,
            d.occurred_at, d.ord_class,
            -- stored order of the checkpoint deficit, ranked among the item's
            -- stored event positions, and equal to its piece key's value
            dev.rk,
            pkm.movement_id is not null,
            d.piece_position
          ) order by d.occurred_at, d.ord_class, dev.rk, d.piece_position, dm.mov_lkey)
          from app.replay_checkpoint_deficits d
          join mov_ranked dm on dm.movement_id = d.movement_id
          left join pk_ev_rank dev on dev.item_id = d.item_id and dev.event_position = d.event_position
          left join pk_mov_ev pkm on pkm.movement_id = d.movement_id and pkm.event_position = d.event_position
          where d.checkpoint_id = cp.id
        ), '[]'::jsonb)
      ) order by m.lbl, cp.cut_occurred_at, coalesce(inv.reason, ''), cp.id)
      from mapped m
      join app.replay_checkpoints cp on cp.item_id = m.item_id
      join mov_ranked maxm on maxm.movement_id = cp.max_movement_id
      left join app.replay_checkpoint_invalidations inv on inv.checkpoint_id = cp.id
    ), '[]'::jsonb),
    'equations', coalesce((
      select jsonb_agg(jsonb_build_array(
        m.lbl, pg_temp.inventory_equation_holds (m.item_id), pg_temp.profit_equation_holds (m.item_id)
      ) order by m.lbl)
      from mapped m
    ), '[]'::jsonb)
  );
$$;

create function pg_temp.snapshot_state (p_items uuid[]) returns jsonb language sql as $$
  select pg_temp.to_ms(pg_temp.snapshot_raw(p_items));
$$;

-- Ordered suffix trace comparator (Item 7c, strengthened in round 8d fix 2).
-- The expected resumed trace is derived from the cut the resumed run really
-- selected (selected_cuts: checkpoint, cut time and cut movement of each item),
-- not from how many rows the resumed run returned. For every item of the resumed
-- run it keeps the full run's pieces that lie after that cut (time, and at the
-- cut instant the movement id), identifies movements by their logical key (item
-- label, time, type, piece position, rank) and compares the resumed pieces one
-- by one in processing order. A missing first row, a dropped or extra row, or an
-- empty result where a suffix is expected, all fail. An item without a selected
-- cut entry, or with resumed pieces but no entry, fails as well.
create function pg_temp.trace_is_exact_suffix (
  p_full_probe jsonb,
  p_res_probe jsonb,
  p_full_items uuid[],
  p_res_items uuid[]
) returns boolean language sql as $$
  with full_map as (
    select u.item_id, 'item_' || u.ord::text as lbl
    from unnest(p_full_items) with ordinality as u (item_id, ord)
  ),
  res_map as (
    select u.item_id, 'item_' || u.ord::text as lbl
    from unnest(p_res_items) with ordinality as u (item_id, ord)
  ),
  mov_keys as (
    select
      sm.id,
      mm.lbl,
      jsonb_build_array(
        mm.lbl,
        sm.occurred_at,
        sm.movement_type,
        sm.piece_position,
        row_number() over (
          partition by mm.item_id, date_trunc('milliseconds', sm.occurred_at), sm.movement_type, sm.piece_position
          order by coalesce(sm.event_position, sm.id), sm.id
        )
      ) as lkey
    from (select * from full_map union all select * from res_map) mm
    join app.stock_movements sm on sm.item_id = mm.item_id
  ),
  cuts as (
    select
      rm.lbl,
      (c ->> 'checkpoint_id') is not null as has_cp,
      date_trunc('milliseconds', (c ->> 'cut_occurred_at')::timestamptz) as cut_at,
      (c ->> 'max_movement_id')::bigint as max_mov
    from jsonb_array_elements(coalesce(p_res_probe -> 'selected_cuts', '[]'::jsonb)) c
    join res_map rm on rm.item_id = (c ->> 'item_id')::uuid
  ),
  full_rows as (
    select
      coalesce(fm.lbl, e ->> 'item_id') as lbl,
      (e ->> 'piece_seq')::bigint as seq,
      date_trunc('milliseconds', (e ->> 'occurred_at')::timestamptz) as occurred_at,
      coalesce((e ->> 'is_pending')::boolean, false) as is_pending,
      (e ->> 'movement_id')::bigint as movement_id,
      rk.id as res_movement_id,
      jsonb_build_array(
        coalesce(fm.lbl, e ->> 'item_id'),
        e ->> 'piece_kind',
        e ->> 'occurred_at',
        e ->> 'movement_type',
        (e ->> 'is_pending')::boolean,
        e ->> 'count_line_no',
        fk.lkey
      ) as sig
    from jsonb_array_elements(coalesce(p_full_probe -> 'processed_pieces', '[]'::jsonb)) e
    left join full_map fm on fm.item_id = (e ->> 'item_id')::uuid
    left join mov_keys fk on fk.id = (e ->> 'movement_id')::bigint
    left join mov_keys rk on pg_temp.to_ms(rk.lkey) = pg_temp.to_ms(fk.lkey) and rk.id <> fk.id
  ),
  res_rows as (
    select
      coalesce(rm.lbl, e ->> 'item_id') as lbl,
      (e ->> 'piece_seq')::bigint as seq,
      jsonb_build_array(
        coalesce(rm.lbl, e ->> 'item_id'),
        e ->> 'piece_kind',
        e ->> 'occurred_at',
        e ->> 'movement_type',
        (e ->> 'is_pending')::boolean,
        e ->> 'count_line_no',
        rk.lkey
      ) as sig
    from jsonb_array_elements(coalesce(p_res_probe -> 'processed_pieces', '[]'::jsonb)) e
    left join res_map rm on rm.item_id = (e ->> 'item_id')::uuid
    left join mov_keys rk on rk.id = (e ->> 'movement_id')::bigint
  ),
  expected as (
    select fr.sig, fr.seq
    from full_rows fr
    join cuts cu on cu.lbl = fr.lbl
    where
      not cu.has_cp
      or fr.is_pending
      or fr.occurred_at > cu.cut_at
      or (
        fr.movement_id is not null
        and fr.occurred_at = cu.cut_at
        and coalesce(fr.res_movement_id, 9223372036854775807) > cu.max_mov
      )
  )
  select
    not exists (select 1 from full_rows fr where fr.lbl not in (select lbl from full_map))
    and not exists (select 1 from res_rows rr where rr.lbl not in (select lbl from cuts))
    and exists (select 1 from cuts)
    and pg_temp.to_ms(coalesce((select jsonb_agg(sig order by seq) from expected), '[]'::jsonb))
      = pg_temp.to_ms(coalesce((select jsonb_agg(sig order by seq) from res_rows), '[]'::jsonb));
$$;

-- Self-test of the comparator on synthetic traces (no movement rows). The full
-- trace has four pieces, one per hour from 08:00. The resumed run cut at 09:00.
create function pg_temp.synthetic_trace (
  p_rows integer[],
  p_cut_hour integer,
  p_with_cut boolean default true
) returns jsonb language sql as $$
  select jsonb_build_object(
    'processed_pieces', coalesce((
      select jsonb_agg(jsonb_build_object(
        'piece_seq', n, 'item_id', '8d000000-0000-4000-8000-0000000fa001',
        'piece_kind', 'movement', 'movement_id', null, 'count_line_no', null,
        'movement_type', 'purchase', 'is_pending', false,
        'occurred_at', to_char(('2026-10-01 08:00:00+00'::timestamptz + (n - 1) * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"+00:00"')
      ) order by n)
      from unnest(p_rows) n
    ), '[]'::jsonb),
    'selected_cuts', case when p_with_cut then jsonb_build_array(jsonb_build_object(
      'item_id', '8d000000-0000-4000-8000-0000000fa001',
      'checkpoint_id', 1,
      'cut_occurred_at', to_char(('2026-10-01 00:00:00+00'::timestamptz + p_cut_hour * interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"+00:00"'),
      'max_movement_id', 1
    )) else '[]'::jsonb end
  );
$$;

create temp table t_trace_selftest as
select
  jsonb_build_array(
    -- exact suffix after the 09:00 cut (rows 3 and 4)
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      pg_temp.synthetic_trace (array[3, 4], 9),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- the first expected row missing
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      pg_temp.synthetic_trace (array[4], 9),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- an empty result where a suffix is expected
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      pg_temp.synthetic_trace (array[]::integer[], 9),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- an extra prefix row (row 2, at the cut)
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      pg_temp.synthetic_trace (array[2, 3, 4], 9),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- a cut after the last piece expects an empty suffix
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      pg_temp.synthetic_trace (array[]::integer[], 12),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- no cut entry at all
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      pg_temp.synthetic_trace (array[3, 4], 9, false),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- stray row of an unmapped item in the resumed trace
    pg_temp.trace_is_exact_suffix (
      pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
      jsonb_set(
        pg_temp.synthetic_trace (array[3, 4], 9),
        '{processed_pieces}',
        (
          pg_temp.synthetic_trace (array[3, 4], 9) -> 'processed_pieces'
        ) || jsonb_build_array(
          jsonb_build_object(
            'piece_seq',
            5,
            'item_id',
            '8d000000-0000-4000-8000-0000000fa999',
            'piece_kind',
            'movement',
            'movement_id',
            null,
            'count_line_no',
            null,
            'movement_type',
            'purchase',
            'is_pending',
            false,
            'occurred_at',
            '2026-10-01T12:00:00+00:00'
          )
        )
      ),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    ),
    -- stray row of an unmapped item in the full trace
    pg_temp.trace_is_exact_suffix (
      jsonb_set(
        pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false),
        '{processed_pieces}',
        (
          pg_temp.synthetic_trace (array[1, 2, 3, 4], 0, false) -> 'processed_pieces'
        ) || jsonb_build_array(
          jsonb_build_object(
            'piece_seq',
            5,
            'item_id',
            '8d000000-0000-4000-8000-0000000fa999',
            'piece_kind',
            'movement',
            'movement_id',
            null,
            'count_line_no',
            null,
            'movement_type',
            'purchase',
            'is_pending',
            false,
            'occurred_at',
            '2026-10-01T12:00:00+00:00'
          )
        )
      ),
      pg_temp.synthetic_trace (array[3, 4], 9),
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[],
      array['8d000000-0000-4000-8000-0000000fa001']::uuid[]
    )
  ) as val;

-- ============================================================================
-- GROUP 1: [F03] Row 3 — Checkpoint before D (+ full/resumed equivalence)
-- ============================================================================
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    close_recorded_at,
    is_active,
    pos_update_time
  )
values
  (
    'shift-8d-d2',
    '2026-10-02 00:00:00+00',
    '2026-10-02 23:00:00+00',
    '2026-10-02 23:05:00+00',
    false,
    '2026-10-02 23:00:00+00'
  ),
  (
    'shift-8d-d20',
    '2026-10-20 00:00:00+00',
    '2026-10-20 23:00:00+00',
    '2026-10-20 23:05:00+00',
    false,
    '2026-10-20 23:00:00+00'
  ),
  (
    'shift-8d-d30',
    '2026-10-30 00:00:00+00',
    '2026-10-30 23:00:00+00',
    '2026-10-30 23:05:00+00',
    false,
    '2026-10-30 23:00:00+00'
  ),
  (
    'shift-8d-d40',
    '2026-11-10 00:00:00+00',
    '2026-11-10 23:00:00+00',
    '2026-11-10 23:05:00+00',
    false,
    '2026-11-10 23:00:00+00'
  );

create temp table t_f03 (
  full_item uuid,
  res_item uuid,
  cp_open bigint,
  p0_id bigint,
  p1_id bigint,
  d_id bigint,
  open_id bigint,
  full_probe jsonb,
  res_probe jsonb
);

do $f03$
declare
  v_full uuid := '8d000000-0000-4000-8000-000000000301';
  v_res  uuid := '8d000000-0000-4000-8000-000000000302';
  v_cp_open bigint;
  v_open_id bigint;
  v_d_id bigint;
  v_p1_id bigint;
  v_p0_id bigint;
  v_full_probe jsonb;
  v_res_probe jsonb;
begin
  perform pg_temp.mk_item (v_full, 'F03 full');
  perform pg_temp.mk_item (v_res, 'F03 resumed');
  perform pg_temp.map_pos_item ('pos-8d-f03-full', v_full);
  perform pg_temp.map_pos_item ('pos-8d-f03-res', v_res);

  -- Day 1: open 1@10 + certify opening cut on both.
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_full, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_res,  '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_full, v_res]);
  v_cp_open := pg_temp.latest_valid_cp (v_res);

  select id into strict v_open_id
  from app.stock_movements where item_id = v_res and movement_type = 'opening';

  -- Day 2: sell 6 (normal 1/10 + deficit 5/50 at D).
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-f03-full', 'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-f03-full', 6);
  perform pg_temp.post_pos_order ('ord-8d-f03-res',  'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-f03-res',  6);

  select id into strict v_d_id
  from app.stock_movements where item_id = v_res and movement_type = 'sale' and is_provisional;

  -- Day 30: receive P1 5@20 (mutable D covered -> CA -50 at D, invalidates Day 2 cut, preserves cp_open).
  perform pg_temp.pin_time ('2026-10-30 12:00:00+00');
  perform pg_temp.buy (v_full, '2026-10-30 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_res,  '2026-10-30 10:00:00+00', 5, 100);

  select id into strict v_p1_id
  from app.stock_movements where item_id = v_res and movement_type = 'purchase';

  -- Day 40 (D aged, P0 and P1 mutable): insert Day-20 P0 1@20.
  perform pg_temp.pin_time ('2026-11-10 12:00:00+00');

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_full, '2026-10-20 10:00:00+00', 1, 20);
  perform app.replay_probe_clear ();
  select jsonb_build_object(
    'selected_cuts', p.selected_cuts,
    'processed_pieces', p.processed_pieces,
    'prefix_rows', p.prefix_rows
  ) into v_full_probe
  from app.replay_read_probe p order by p.id desc limit 1;

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_res, '2026-10-20 10:00:00+00', 1, 20);
  perform app.replay_probe_clear ();
  select jsonb_build_object(
    'selected_cuts', p.selected_cuts,
    'processed_pieces', p.processed_pieces,
    'prefix_rows', p.prefix_rows
  ) into v_res_probe
  from app.replay_read_probe p order by p.id desc limit 1;

  select id into strict v_p0_id
  from app.stock_movements
  where item_id = v_res and movement_type = 'purchase' and id <> v_p1_id;

  insert into t_f03 values (v_full, v_res, v_cp_open, v_p0_id, v_p1_id, v_d_id, v_open_id, v_full_probe, v_res_probe);
end;
$f03$;

select
  is (
    (
      select
        jsonb_build_array(
          (
            res_probe -> 'selected_cuts' -> 0 ->> 'checkpoint_id'
          )::bigint = cp_open,
          (
            full_probe -> 'selected_cuts' -> 0 -> 'checkpoint_id'
          ) = 'null'::jsonb,
          (res_probe ->> 'prefix_rows')::bigint = 0,
          (
            select
              bool_and((elem ->> 'movement_id')::bigint <> open_id)
            from
              jsonb_array_elements(res_probe -> 'processed_pieces') elem
          ),
          (
            select
              array_agg(
                (elem ->> 'movement_id')::bigint
                order by
                  (elem ->> 'piece_seq')::bigint
              ) = array[
                (
                  select
                    sm.id
                  from
                    app.stock_movements sm
                  where
                    sm.item_id = t_f03.res_item
                    and sm.movement_type = 'sale'
                    and not sm.is_provisional
                ),
                d_id,
                p0_id,
                p1_id
              ]
            from
              jsonb_array_elements(res_probe -> 'processed_pieces') elem
          )
          and pg_temp.trace_is_exact_suffix (
            full_probe,
            res_probe,
            array[full_item],
            array[res_item]
          )
        )
      from
        t_f03
    ),
    '[true,true,true,true,true]'::jsonb,
    '[F03] production selector picks exact opening cut strictly before D and walks D, P0, P1 without opening'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = f.res_item
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = f.res_item
          ),
          (
            select
              total_cost
            from
              app.stock_movements
            where
              item_id = f.res_item
              and movement_type = 'closed_period'
              and cover_inflow_movement_id = f.p0_id
              and cover_deficit_movement_id = f.d_id
          ),
          (
            select
              total_cost
            from
              app.stock_movements
            where
              item_id = f.res_item
              and movement_type = 'closed_period'
              and cover_inflow_movement_id = f.p1_id
              and cover_deficit_movement_id = f.d_id
          ),
          pg_temp.inventory_equation_holds (f.res_item),
          pg_temp.profit_equation_holds (f.res_item)
        )
      from
        t_f03 f
    ),
    '[1.000000,20.00,-10.00,10.00,true,true]'::jsonb,
    '[F03] carriers are -10 at P0 and +10 at P1 with exact endpoints and closing balance 1/20'
  );

select
  is (
    pg_temp.snapshot_state (
      array[
        (
          select
            res_item
          from
            t_f03
        )
      ]
    ),
    pg_temp.snapshot_state (
      array[
        (
          select
            full_item
          from
            t_f03
        )
      ]
    ),
    '[F03-equiv] resumed walk matches forced-full walk across complete state'
  );

-- ============================================================================
-- GROUP 2: [F04c] Row 4 — Resumed walk with prefix cover outside walk
-- ============================================================================
create temp table t_f04c (
  full_item uuid,
  res_item uuid,
  cp_day5 bigint,
  d_id bigint,
  p1_id bigint,
  p2_id bigint,
  res_probe jsonb,
  full_probe jsonb
);

do $f04c$
declare
  v_full uuid := '8d000000-0000-4000-8000-000000000401';
  v_res  uuid := '8d000000-0000-4000-8000-000000000402';
  v_cp5 bigint;
  v_d bigint;
  v_p1 bigint;
  v_p2 bigint;
  v_fp jsonb;
  v_rp jsonb;
begin
  perform pg_temp.mk_item (v_full, 'F04c full', 10);
  perform pg_temp.mk_item (v_res,  'F04c resumed', 10);
  perform pg_temp.map_pos_item ('pos-8d-f04c-full', v_full);
  perform pg_temp.map_pos_item ('pos-8d-f04c-res',  v_res);

  -- Day 1: D 10@10 (-10/-100).
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-f04c-full', 'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-f04c-full', 10);
  perform pg_temp.post_pos_order ('ord-8d-f04c-res',  'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-f04c-res',  10);

  select id into strict v_d
  from app.stock_movements where item_id = v_res and movement_type = 'sale' and is_provisional;

  -- Day 5: prefix cover P1 5@20 (leaves 5/50 open residual in checkpoint cp_day5).
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.buy (v_full, '2026-10-05 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_res,  '2026-10-05 10:00:00+00', 5, 100);
  v_cp5 := pg_temp.latest_valid_cp (v_res);

  select id into strict v_p1
  from app.stock_movements where item_id = v_res and movement_type = 'purchase';

  -- Day 45 (D and P1 aged): suffix inflow P2 5@15 settles restored 5/50 residual.
  perform pg_temp.pin_time ('2026-11-15 12:00:00+00');

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_full, '2026-11-15 10:00:00+00', 5, 75);
  perform app.replay_probe_clear ();
  select jsonb_build_object(
    'selected_cuts', p.selected_cuts,
    'processed_pieces', p.processed_pieces,
    'prefix_rows', p.prefix_rows
  ) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_res, '2026-11-15 10:00:00+00', 5, 75);
  perform app.replay_probe_clear ();
  select jsonb_build_object(
    'selected_cuts', p.selected_cuts,
    'processed_pieces', p.processed_pieces,
    'prefix_rows', p.prefix_rows
  ) into v_rp
  from app.replay_read_probe p order by p.id desc limit 1;

  select id into strict v_p2
  from app.stock_movements
  where item_id = v_res and movement_type = 'purchase' and id <> v_p1;

  insert into t_f04c values (v_full, v_res, v_cp5, v_d, v_p1, v_p2, v_rp, v_fp);
end;
$f04c$;

select
  is (
    (
      select
        jsonb_build_array(
          (
            res_probe -> 'selected_cuts' -> 0 ->> 'checkpoint_id'
          )::bigint = cp_day5,
          (res_probe ->> 'prefix_rows')::bigint = 0,
          (
            select
              array_agg(
                (elem ->> 'movement_id')::bigint
                order by
                  (elem ->> 'piece_seq')::bigint
              )
            from
              jsonb_array_elements(res_probe -> 'processed_pieces') elem
          ) = array[p2_id]
          and pg_temp.trace_is_exact_suffix (
            full_probe,
            res_probe,
            array[full_item],
            array[res_item]
          ),
          (
            full_probe -> 'selected_cuts' -> 0 -> 'checkpoint_id'
          ) = 'null'::jsonb
        )
      from
        t_f04c
    ),
    '[true,true,true,true]'::jsonb,
    '[F04c] resumed walk starts at exact cut after prefix cover and visits only suffix P2 (prefix D and P1 absent)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              on_hand_qty
            from
              app.item_balances
            where
              item_id = f.res_item
          ),
          (
            select
              on_hand_value
            from
              app.item_balances
            where
              item_id = f.res_item
          ),
          (
            select
              jsonb_build_array(ds.event_no, e.posted_b, e.posted_c)
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
              join app.deficit_settlement_effects e on e.settlement_id = ds.id
            where
              ik.movement_id = f.p1_id
          ),
          (
            select
              jsonb_build_array(
                ds.settled_qty,
                ds.provisional_value,
                ds.inflow_value,
                e.posted_b,
                e.posted_c
              )
            from
              app.deficit_settlements ds
              join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
              join app.deficit_settlement_effects e on e.settlement_id = ds.id
            where
              ik.movement_id = f.p2_id
          )
        )
      from
        t_f04c f
    ),
    '[0.000000,0.00,[1,-50.00,0.00],[5.000000,50.00,75.00,0.00,-25.00]]'::jsonb,
    '[F04c] prefix pair (D,P1) stays untouched (event_no=1, B=-50) while suffix P2 settles restored 5/50 (C=-25)'
  );

select
  is (
    pg_temp.snapshot_state (
      array[
        (
          select
            res_item
          from
            t_f04c
        )
      ]
    ),
    pg_temp.snapshot_state (
      array[
        (
          select
            full_item
          from
            t_f04c
        )
      ]
    ),
    '[F04c-equiv] resumed walk with prefix cover matches forced-full walk across complete state'
  );

-- ============================================================================
-- GROUP 3: [F06b] Row 6 — Economic checkpoint cut at -50 despite dated -100
-- ============================================================================
create temp table t_f06b (
  full_item uuid,
  res_item uuid,
  after_item uuid,
  cut_cap text,
  cut_id bigint,
  cut_vals jsonb,
  dated_prefix numeric,
  res_between_probe jsonb,
  after_result jsonb
);

do $f06b$
declare
  v_full  uuid := '8d000000-0000-4000-8000-000000000601';
  v_res   uuid := '8d000000-0000-4000-8000-000000000602';
  v_after uuid := '8d000000-0000-4000-8000-000000000603';
  v_cap text := 'ok';
  v_cut_id bigint;
  v_after_cut bigint;
  v_cut_vals jsonb;
  v_dated numeric;
  v_rp jsonb;
  v_after_res jsonb;
  v_d_id bigint;
  v_i_id bigint;
  v_p2_id bigint;
begin
  perform pg_temp.mk_item (v_full,  'F06b full', 10);
  perform pg_temp.mk_item (v_res,   'F06b res', 10);
  perform pg_temp.mk_item (v_after, 'F06b after', 10);
  perform pg_temp.map_pos_item ('pos-8d-f06b-full',  v_full);
  perform pg_temp.map_pos_item ('pos-8d-f06b-res',   v_res);
  perform pg_temp.map_pos_item ('pos-8d-f06b-after', v_after);

  -- Day 1: D (-5/-50).
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-f06b-full',  'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-f06b-full',  5);
  perform pg_temp.post_pos_order ('ord-8d-f06b-res',   'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-f06b-res',   5);
  perform pg_temp.post_pos_order ('ord-8d-f06b-after', 'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-f06b-after', 5);

  -- Day 10: I (+5/+100) -> books settlement CA -50 dated Day 1, so dated prefix <= Day 1 is -100.
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  perform pg_temp.buy (v_full,  '2026-10-10 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_res,   '2026-10-10 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_after, '2026-10-10 10:00:00+00', 5, 100);

  select sum(sm.total_cost) into v_dated
  from app.stock_movements sm
  where sm.item_id = v_res and sm.occurred_at <= '2026-10-01 23:59:59+00';

  if to_regprocedure('app.replay_certify_cut_before(uuid[],timestamptz)') is null then
    v_cap := 'missing_capability:replay_certify_cut_before';
  else
    execute 'select app.replay_certify_cut_before($1, $2)'
      using array[v_full, v_res, v_after], '2026-10-05 00:00:00+00'::timestamptz;

    select cp.id, jsonb_build_array(
      cp.on_hand_qty, cp.on_hand_value,
      (select d.qty_uncovered from app.replay_checkpoint_deficits d where d.checkpoint_id = cp.id),
      (select d.value_uncovered from app.replay_checkpoint_deficits d where d.checkpoint_id = cp.id),
      pg_temp.inventory_equation_holds (v_res)
    )
    into v_cut_id, v_cut_vals
    from app.replay_checkpoints cp
    where cp.item_id = v_res
      and cp.cut_occurred_at < '2026-10-05 00:00:00+00'
      and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id)
    order by cp.cut_occurred_at desc, cp.id desc
    limit 1;

    select cp.id into v_after_cut
    from app.replay_checkpoints cp
    where cp.item_id = v_after
      and cp.cut_occurred_at < '2026-10-05 00:00:00+00'
      and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id)
    order by cp.cut_occurred_at desc, cp.id desc
    limit 1;

    -- Backdated Day-5 purchase P2 (5@16 = 80) between D (Day 1) and I (Day 10).
    declare
      v_fp_6b jsonb;
    begin
      perform pg_temp.pin_time ('2026-10-12 12:00:00+00');
      delete from app.replay_read_probe;
      perform app.replay_probe_arm (true, 'forced_full');
      perform pg_temp.buy (v_full, '2026-10-05 10:00:00+00', 5, 80);
      perform app.replay_probe_clear ();
      select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp_6b
      from app.replay_read_probe p order by p.id desc limit 1;

      delete from app.replay_read_probe;
      perform app.replay_probe_arm (true, 'none');
      perform pg_temp.buy (v_res, '2026-10-05 10:00:00+00', 5, 80);
      perform app.replay_probe_clear ();

      select id into strict v_d_id from app.stock_movements where item_id = v_res and movement_type = 'sale';
      select id into strict v_i_id from app.stock_movements where item_id = v_res and movement_type = 'purchase' and occurred_at = '2026-10-10 10:00:00+00';
      select id into strict v_p2_id from app.stock_movements where item_id = v_res and movement_type = 'purchase' and occurred_at = '2026-10-05 10:00:00+00';

      select jsonb_build_array(
        (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cut_id,
        p.prefix_rows = 0,
        (select bool_and((e ->> 'movement_id')::bigint <> v_d_id) from jsonb_array_elements(p.processed_pieces) e),
        (select array_agg((e ->> 'movement_id')::bigint order by (e ->> 'piece_seq')::bigint) from jsonb_array_elements(p.processed_pieces) e) = array[v_p2_id, v_i_id]
          and pg_temp.trace_is_exact_suffix (v_fp_6b, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_full], array[v_res]),
        (select on_hand_qty from app.item_balances where item_id = v_res),
        (select on_hand_value from app.item_balances where item_id = v_res),
        pg_temp.inventory_equation_holds (v_res)
      )
      into v_rp
      from app.replay_read_probe p order by p.id desc limit 1;
    end;

    -- Also resume v_after from its Day 1 economic cut when Day 11 purchase arrives (forced_cut).
    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'forced_cut', jsonb_build_object(v_after::text, v_after_cut));
    perform pg_temp.buy (v_after, '2026-10-11 10:00:00+00', 1, 15);
    perform app.replay_probe_clear ();

    select jsonb_build_array(
      (select on_hand_qty from app.item_balances where item_id = v_after),
      (select on_hand_value from app.item_balances where item_id = v_after),
      (select count(*) from app.stock_movements where item_id = v_after and movement_type = 'cost_adjustment'),
      pg_temp.inventory_equation_holds (v_after),
      pg_temp.profit_equation_holds (v_after)
    )
    into v_after_res;
  end if;

  insert into t_f06b values (v_full, v_res, v_after, v_cap, v_cut_id, v_cut_vals, v_dated, v_rp, v_after_res);
end;
$f06b$;

select
  is (
    (
      select
        case
          when cut_cap <> 'ok' then to_jsonb(cut_cap)
          else jsonb_build_array(dated_prefix, cut_vals)
        end
      from
        t_f06b
    ),
    '[-100.00,[-5.000000,-50.00,5.000000,50.00,true]]'::jsonb,
    '[F06b] economic cut at Day 1 stores -50.00 and residual 5/50 despite dated ledger prefix -100.00'
  );

select
  is (
    (
      select
        case
          when cut_cap <> 'ok' then to_jsonb(cut_cap)
          else res_between_probe
        end
      from
        t_f06b
    ),
    '[true,true,true,true,5.000000,100.00,true]'::jsonb,
    '[F06b-resume-between] Day-5 purchase resumes from Day-1 economic cut, walks P2 & I only, and closes at 5/100'
  );

select
  is (
    (
      select
        case
          when cut_cap <> 'ok' then to_jsonb(cut_cap)
          else to_jsonb(
            pg_temp.snapshot_state (array[res_item]) = pg_temp.snapshot_state (array[full_item])
          )
        end
      from
        t_f06b
    ),
    'true'::jsonb,
    '[F06b-equiv] economic-cut resumed walk matches forced-full walk across complete state'
  );

select
  is (
    (
      select
        case
          when cut_cap <> 'ok' then to_jsonb(cut_cap)
          else after_result
        end
      from
        t_f06b
    ),
    '[1.000000,15.00,1,true,true]'::jsonb,
    '[F06b-resume-after] resuming from Day-1 economic cut across existing I + new Day-11 purchase adds 0 extra CA and conserves'
  );

-- ============================================================================
-- GROUP 4: [F06c-resumed] Row 6 — Count anchor identity on resume
-- ============================================================================
create temp table t_f06c (
  full_item uuid,
  res_item uuid,
  zero_delta_check jsonb,
  resumed_cut_check jsonb,
  comp_ca_check jsonb
);

do $f06c$
declare
  v_full uuid := '8d000000-0000-4000-8000-0000000006c1';
  v_res  uuid := '8d000000-0000-4000-8000-0000000006c2';
  v_cp_d bigint;
  v_cp_cnt bigint;
  v_cnt1_res uuid;
  v_cnt2_res uuid;
  v_cnt1_full uuid;
  v_cnt2_full uuid;
  v_zero_chk jsonb;
  v_res_chk jsonb;
  v_ca_chk jsonb;
  v_cp_d6 bigint;
begin
  perform pg_temp.mk_item (v_full, 'F06c full');
  perform pg_temp.mk_item (v_res,  'F06c res');
  perform pg_temp.map_pos_item ('pos-8d-f06c-full', v_full);
  perform pg_temp.map_pos_item ('pos-8d-f06c-res',  v_res);

  -- Day 1: open 10@10.
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_full, '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.open_item (v_res,  '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.certify_now (array[v_full, v_res]);

  -- Day 2: sell 15 -> deficit 5/50 at D -> certify cp_d.
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-f06c-full', 'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-f06c-full', 15);
  perform pg_temp.post_pos_order ('ord-8d-f06c-res',  'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-f06c-res',  15);
  v_cp_d := pg_temp.latest_valid_cp (v_res);

  -- Day 5: count actual=0 -> covering anchor (+5/+50) covers D (5/50, zero-money).
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  v_cnt1_full := pg_temp.count_item (v_full, '2026-10-05 10:00:00+00', 0);
  v_cnt1_res  := pg_temp.count_item (v_res,  '2026-10-05 10:00:00+00', 0);
  perform pg_temp.certify_now (array[v_full, v_res]);
  v_cp_cnt := pg_temp.latest_valid_cp (v_res);

  -- Day 6: zero-delta count observation at Day 6 -> creates durable piece_key,
  -- and if a cut exists at Day 6 (create one at Day 6 via forward buy + certify,
  -- then test zero-delta count at same instant or check invalidation).
  -- Let's post a Day-6 forward buy 2@10, certify cp_d6 at Day 6 10:00, then
  -- post a zero-delta count at Day 6 10:00 (exact same instant -> must invalidate cp_d6!).
  perform pg_temp.pin_time ('2026-10-06 12:00:00+00');
  perform pg_temp.buy (v_full, '2026-10-06 10:00:00+00', 2, 20);
  perform pg_temp.buy (v_res,  '2026-10-06 10:00:00+00', 2, 20);
  perform pg_temp.certify_now (array[v_full, v_res]);
  v_cp_d6 := pg_temp.latest_valid_cp (v_res);

  v_cnt2_full := pg_temp.count_item (v_full, '2026-10-06 10:00:00+00', 2);
  v_cnt2_res  := pg_temp.count_item (v_res,  '2026-10-06 10:00:00+00', 2);

  select jsonb_build_array(
    exists (
      select 1 from app.accounting_piece_keys k
      where k.count_id = v_cnt2_res and k.count_line_no = 1 and k.origin_kind = 'count_anchor'
    ),
    (select count(*) from app.stock_count_postings p where p.count_id = v_cnt2_res),
    not pg_temp.cp_is_valid (v_cp_d6),
    pg_temp.cp_is_valid (v_cp_cnt)
  ) into v_zero_chk;

  -- Day 8: backdated purchase 5@20 at Day 3 (between D on Day 2 and Count1 on Day 5).
  -- Twin B must resume from exact cp_d (Day 2), turning Count1 into zero-delta
  -- (count_compensation -5/-50), emitting E2 removal on former anchor pair!
  perform pg_temp.pin_time ('2026-10-08 12:00:00+00');

  declare
    v_fp_6c jsonb;
  begin
    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'forced_full');
    perform pg_temp.buy (v_full, '2026-10-03 10:00:00+00', 5, 100);
    perform app.replay_probe_clear ();
    select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp_6c
    from app.replay_read_probe p order by p.id desc limit 1;

    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'none');
    perform pg_temp.buy (v_res, '2026-10-03 10:00:00+00', 5, 100);
    perform app.replay_probe_clear ();

    select jsonb_build_array(
      (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp_d,
      p.prefix_rows = 0,
      exists (
        select 1 from jsonb_array_elements(p.processed_pieces) e
        where e ->> 'piece_kind' = 'count_anchor' and (e ->> 'count_id')::uuid = v_cnt1_res
      ) and pg_temp.trace_is_exact_suffix (v_fp_6c, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_full], array[v_res]),
      exists (
        select 1 from app.stock_count_postings scp
        join app.stock_movements sm on sm.id = scp.movement_id
        where scp.count_id = v_cnt1_res and scp.posting_role = 'compensation'
          and sm.movement_type = 'count_compensation' and sm.quantity = -5 and sm.total_cost = -50
      ),
      exists (
        select 1 from app.deficit_settlements ds
        join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
        join app.deficit_settlement_events ev on ev.settlement_id = ds.id
        where ik.count_id = v_cnt1_res and ds.settlement_kind = 'inactive'
          and ds.settled_qty = 0 and ev.operation = 'remove'
      ),
      not pg_temp.cp_is_valid (v_cp_cnt),
      (select on_hand_qty from app.item_balances where item_id = v_res),
      (select on_hand_value from app.item_balances where item_id = v_res)
    )
    into v_res_chk
    from app.replay_read_probe p order by p.id desc limit 1;
  end;

  -- Day 9: backdated purchase 2@30 at Day 4 changes Count1 compensation base value
  -- (and Day 6 count2 stays 2); then backdated 1@40 at Day 4 11:00 changes value only -> base CA!
  perform pg_temp.pin_time ('2026-10-09 12:00:00+00');
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_full, '2026-10-04 10:00:00+00', 2, 60);
  perform app.replay_probe_clear ();

  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_res, '2026-10-04 10:00:00+00', 2, 60);
  perform app.replay_probe_clear ();

  -- Now certify a cut at Day 6, then insert a Day 5 11:00 purchase 2@40 (after Count1, before Count2)
  -- -> Count2 gets compensation, and earlier Day 4 09:00 purchase changes Count1 base without colliding
  -- with any settlement CA.
  select jsonb_build_array(
    pg_temp.inventory_equation_holds (v_res),
    pg_temp.profit_equation_holds (v_res),
    (
      select count(*) from app.stock_count_postings scp
      join app.stock_movements sm on sm.id = scp.movement_id
      where scp.count_id = v_cnt1_res and sm.movement_type = 'count_compensation'
    ) >= 2,
    (
      select h.base_qty = -2 and h.base_total = -60
      from app.movement_value_heads h
      join app.accounting_piece_keys pk on pk.id = h.piece_id
      where pk.count_id = v_cnt1_res and pk.count_line_no = 1
    )
  ) into v_ca_chk;

  insert into t_f06c values (v_full, v_res, v_zero_chk, v_res_chk, v_ca_chk);
end;
$f06c$;

select
  is (
    (
      select
        zero_delta_check
      from
        t_f06c
    ),
    '[true,0,true,true]'::jsonb,
    '[F06c-zero-delta] zero-delta count reserves durable count_anchor key and invalidates same-instant cut while preserving earlier cut'
  );

select
  is (
    (
      select
        resumed_cut_check
      from
        t_f06c
    ),
    '[true,true,true,true,true,true,2.000000,20.00]'::jsonb,
    '[F06c-resumed-cut] resumed walk from cp_d re-derives count anchor, emits E2 anchor pair removal, and posts compensation'
  );

select
  is (
    (
      select
        comp_ca_check
      from
        t_f06c
    ),
    '[true,true,true,true]'::jsonb,
    '[F06c-comp-base-ca] subsequent backdate updates count anchor compensation and value head cleanly'
  );

select
  is (
    pg_temp.snapshot_state (
      array[
        (
          select
            res_item
          from
            t_f06c
        )
      ]
    ),
    pg_temp.snapshot_state (
      array[
        (
          select
            full_item
          from
            t_f06c
        )
      ]
    ),
    '[F06c-equiv] resumed count-anchor walk matches forced-full walk across complete state'
  );

-- ============================================================================
-- GROUP 5: [F17b-cuts] Row 17 — Multi-output sort coherent cuts & preserved unrelated cut
-- ============================================================================
create temp table t_f17b (
  full_items uuid[],
  res_items uuid[],
  sgi_check jsonb,
  demote_check jsonb,
  unrelated_check jsonb
);

do $f17b$
declare
  v_raw_f uuid := '8d000000-0000-4000-8000-000000017b01';
  v_sa_f  uuid := '8d000000-0000-4000-8000-000000017b02';
  v_sb_f  uuid := '8d000000-0000-4000-8000-000000017b03';
  v_u_f   uuid := '8d000000-0000-4000-8000-000000017b04';
  v_raw_r uuid := '8d000000-0000-4000-8000-000000017b11';
  v_sa_r  uuid := '8d000000-0000-4000-8000-000000017b12';
  v_sb_r  uuid := '8d000000-0000-4000-8000-000000017b13';
  v_u_r   uuid := '8d000000-0000-4000-8000-000000017b14';
  v_cp1_raw bigint;
  v_cp4_sa bigint;
  v_cp4_sb bigint;
  v_cp8_u bigint;
  v_sort_batch uuid;
  v_sgi_chk jsonb;
  v_demote_chk jsonb;
  v_unrel_chk jsonb;
  v_sgi_plan text := '';
  v_line text;
begin
  perform pg_temp.mk_item (v_raw_f, 'F17b raw full', null, 'fish_mixed', null);
  perform pg_temp.mk_item (v_sa_f,  'F17b sizeA full', 10, 'fish_size', v_raw_f);
  perform pg_temp.mk_item (v_sb_f,  'F17b sizeB full', 10, 'fish_size', v_raw_f);
  perform pg_temp.mk_item (v_u_f,   'F17b unrel full', 10, 'seafood', null);

  perform pg_temp.mk_item (v_raw_r, 'F17b raw res', null, 'fish_mixed', null);
  perform pg_temp.mk_item (v_sa_r,  'F17b sizeA res', 10, 'fish_size', v_raw_r);
  perform pg_temp.mk_item (v_sb_r,  'F17b sizeB res', 10, 'fish_size', v_raw_r);
  perform pg_temp.mk_item (v_u_r,   'F17b unrel res', 10, 'seafood', null);

  perform pg_temp.map_pos_item ('pos-8d-f17b-sa-f', v_sa_f);
  perform pg_temp.map_pos_item ('pos-8d-f17b-sb-f', v_sb_f);
  perform pg_temp.map_pos_item ('pos-8d-f17b-sa-r', v_sa_r);
  perform pg_temp.map_pos_item ('pos-8d-f17b-sb-r', v_sb_r);

  -- Day 1: open all items + certify Day 1 cuts.
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_raw_f, '2026-10-01 08:00:00+00', 20, 10);
  perform pg_temp.open_item (v_sa_f,  '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_sb_f,  '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_u_f,   '2026-10-01 08:00:00+00', 10, 10);

  perform pg_temp.open_item (v_raw_r, '2026-10-01 08:00:00+00', 20, 10);
  perform pg_temp.open_item (v_sa_r,  '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_sb_r,  '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_u_r,   '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.certify_now (array[v_raw_f, v_sa_f, v_sb_f, v_u_f, v_raw_r, v_sa_r, v_sb_r, v_u_r]);
  v_cp1_raw := pg_temp.latest_valid_cp (v_raw_r);

  -- Day 2: forward buys on sizeA/sizeB + certify Day 2 cuts (strictly before Day 4 deficit & Day 5 sort).
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.buy (v_sa_f, '2026-10-02 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_f, '2026-10-02 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_r, '2026-10-02 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_r, '2026-10-02 10:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_sa_f, v_sb_f, v_sa_r, v_sb_r]);
  -- Day 4: downstream deficits on sizeA (sell 4 -> 2/20 deficit) and sizeB (sell 4 -> 2/20 deficit).
  perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-f17b-sa-f', 'shift-8d-d2', '2026-10-04 10:00:00+00', 'pos-8d-f17b-sa-f', 4);
  perform pg_temp.post_pos_order ('ord-8d-f17b-sb-f', 'shift-8d-d2', '2026-10-04 10:00:00+00', 'pos-8d-f17b-sb-f', 4);
  perform pg_temp.post_pos_order ('ord-8d-f17b-sa-r', 'shift-8d-d2', '2026-10-04 10:00:00+00', 'pos-8d-f17b-sa-r', 4);
  perform pg_temp.post_pos_order ('ord-8d-f17b-sb-r', 'shift-8d-d2', '2026-10-04 10:00:00+00', 'pos-8d-f17b-sb-r', 4);
  v_cp4_sa := pg_temp.latest_valid_cp (v_sa_r);
  v_cp4_sb := pg_temp.latest_valid_cp (v_sb_r);

  -- Day 5: multi-output sort (10 taken -> 6 sizeA, 3 sizeB, 1 loss).
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.sort_fish (
    v_raw_f, '2026-10-05 10:00:00+00', 10,
    jsonb_build_array(
      jsonb_build_object('item_id', v_sa_f, 'quantity', '6'),
      jsonb_build_object('item_id', v_sb_f, 'quantity', '3')
    )
  );
  v_sort_batch := pg_temp.sort_fish (
    v_raw_r, '2026-10-05 10:00:00+00', 10,
    jsonb_build_array(
      jsonb_build_object('item_id', v_sa_r, 'quantity', '6'),
      jsonb_build_object('item_id', v_sb_r, 'quantity', '3')
    )
  );

  -- Day 8: forward purchases on all 4 items + certify Day 8 cuts (AFTER the Day 5 sort!).
  perform pg_temp.pin_time ('2026-10-08 12:00:00+00');
  perform pg_temp.buy (v_raw_f, '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_f,  '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_f,  '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_u_f,   '2026-10-08 10:00:00+00', 1, 10);

  perform pg_temp.buy (v_raw_r, '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_r,  '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_r,  '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.buy (v_u_r,   '2026-10-08 10:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_raw_f, v_sa_f, v_sb_f, v_u_f, v_raw_r, v_sa_r, v_sb_r, v_u_r]);
  v_cp8_u := pg_temp.latest_valid_cp (v_u_r);

  -- Verify sort_group_items populated and indexed, and replay_cut_has_straddle's
  -- exact query uses sort_group_items_item_at_batch_idx with bounded buffers
  -- when 2,000 historical sort_group_items rows exist for the target item.
  declare
    v_sgi_ok boolean := false;
  begin
    begin
      with hist as (
        select
          gen_random_uuid () as batch_id,
          '2026-09-01 00:00:00+00'::timestamptz + (g * interval '1 minute') as occurred_at
        from generate_series(1, 2000) g
      )
      insert into app.sort_group_items (item_id, batch_id, occurred_at)
      select v_sa_r, hist.batch_id, hist.occurred_at from hist
      union all
      select v_raw_r, hist.batch_id, hist.occurred_at from hist
      union all
      select v_sb_r, hist.batch_id, hist.occurred_at from hist;

      delete from ledger_scratch.replay_resume;
      insert into ledger_scratch.replay_resume (
        item_id, checkpoint_id, cut_occurred_at, max_movement_id,
        on_hand_qty, on_hand_value, avg_cost, cost_known, has_uncovered_deficit
      ) values
        (v_raw_r, v_cp1_raw, '2026-10-01 08:00:00+00', 1, 20, 200, 10, true, false),
        (v_sa_r,  v_cp4_sa,  '2026-10-08 10:00:00+00', 2,  1,  10, 10, true, false),
        (v_sb_r,  v_cp4_sb,  '2026-10-08 10:00:00+00', 3,  1,  10, 10, true, false);

      analyze app.sort_group_items;
      analyze ledger_scratch.replay_resume;

      -- Warm once, then capture EXPLAIN (ANALYZE, BUFFERS) of replay_cut_has_straddle's query.
      perform 1
      from app.sort_group_items mine
      join app.sort_group_items partner
        on partner.batch_id = mine.batch_id
       and partner.item_id <> mine.item_id
      join ledger_scratch.replay_resume other
        on other.item_id = partner.item_id
      where mine.item_id = v_sa_r
        and mine.occurred_at > '2026-10-01 08:00:00+00'
        and mine.occurred_at <= '2026-10-08 10:00:00+00'
        and partner.item_id = any (array[v_raw_r, v_sb_r])
        and (other.checkpoint_id is null or mine.occurred_at > other.cut_occurred_at);

      for v_line in execute pg_catalog.format(
        $ex$
        explain (analyze, buffers)
        select 1
        from app.sort_group_items mine
        join app.sort_group_items partner
          on partner.batch_id = mine.batch_id
         and partner.item_id <> mine.item_id
        join ledger_scratch.replay_resume other
          on other.item_id = partner.item_id
        where mine.item_id = %1$L::uuid
          and mine.occurred_at > '2026-10-01 08:00:00+00'::timestamptz
          and mine.occurred_at <= '2026-10-08 10:00:00+00'::timestamptz
          and partner.item_id = any (%2$L::uuid[])
          and (other.checkpoint_id is null or mine.occurred_at > other.cut_occurred_at)
        $ex$,
        v_sa_r,
        array[v_raw_r, v_sb_r]
      ) loop
        v_sgi_plan := v_sgi_plan || v_line || e'\n';
      end loop;

      v_sgi_ok := v_sgi_plan like '%sort_group_items_item_at_batch_idx%'
        and v_sgi_plan not like '%Seq Scan on sort_group_items%'
        and pg_temp.plan_root_buffers (v_sgi_plan) < 25;

      raise exception 'sgi_probe:%|||%|||%', v_sgi_ok, pg_temp.plan_root_buffers (v_sgi_plan), v_sgi_plan using errcode = 'P0001';
    exception
      when sqlstate 'P0001' then
        if sqlerrm like 'sgi_probe:%' then
          v_sgi_ok := split_part(split_part(sqlerrm, ':', 2), '|||', 1)::boolean;
          v_sgi_plan := 'buffers=' || split_part(sqlerrm, '|||', 2) || ' ' || split_part(sqlerrm, '|||', 3);
        else
          raise;
        end if;
    end;

    select jsonb_build_array(
      (select count(*) from app.sort_group_items where batch_id = v_sort_batch) = 3,
      position('sort_group_items' in pg_get_functiondef('app.replay_cut_has_straddle(uuid,timestamptz)'::regprocedure)) > 0,
      position('sort_group_items' in pg_get_functiondef('app.replay_untracked_sort_siblings(uuid,timestamptz)'::regprocedure)) > 0,
      case when v_sgi_ok then to_jsonb(true) else to_jsonb(v_sgi_plan) end
    ) into v_sgi_chk;
  end;

  -- Day 10: backdated purchase on raw at Day 3 (10@25 = 250, reprices raw from 10 to 15,
  -- so Day 5 sort withdrawal becomes 150 -> loss 15, sizeA 90, sizeB 45 -> reprices downstream covers!).
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');

  declare
    v_fp_17b jsonb;
  begin
    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'forced_full');
    perform pg_temp.buy (v_raw_f, '2026-10-03 10:00:00+00', 10, 250);
    perform app.replay_probe_clear ();
    select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp_17b
    from app.replay_read_probe p order by p.id desc limit 1;

    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'none');
    perform pg_temp.buy (v_raw_r, '2026-10-03 10:00:00+00', 10, 250);
    perform app.replay_probe_clear ();

    select jsonb_build_array(
      (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(p.selected_cuts) e where (e ->> 'item_id')::uuid = v_raw_r) = v_cp1_raw,
      (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(p.selected_cuts) e where (e ->> 'item_id')::uuid = v_sa_r) = v_cp4_sa,
      (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(p.selected_cuts) e where (e ->> 'item_id')::uuid = v_sb_r) = v_cp4_sb,
      p.prefix_rows = 0,
      (select count(*) from jsonb_array_elements(p.processed_pieces) e where e ->> 'movement_type' = 'sort_out') = 1
        and pg_temp.trace_is_exact_suffix (
          v_fp_17b,
          jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts),
          array[v_raw_f, v_sa_f, v_sb_f, v_u_f],
          array[v_raw_r, v_sa_r, v_sb_r, v_u_r]
        ),
      -- Conservation: raw sort_out + sort_loss + sizeA sort_in + sizeB sort_in (with CAs) = 0 for sort transfer!
      (
        select sum(sm.total_cost + coalesce((select sum(ca.total_cost) from app.stock_movements ca where ca.adjusts_movement_id = sm.id and ca.settlement_event_id is null), 0))
        from app.stock_movements sm
        where sm.batch_id = v_sort_batch and sm.movement_type in ('sort_out', 'sort_in')
      ) = 0
    )
    into v_demote_chk
    from app.replay_read_probe p order by p.id desc limit 1;
  end;

  -- Verify unrelated item U preserved its Day 8 cut!
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform app.replay_execute (array[v_raw_r, v_sa_r, v_sb_r, v_u_r], '[]'::jsonb, gen_random_uuid (), true);
  perform app.replay_probe_clear ();

  select jsonb_build_array(
    pg_temp.cp_is_valid (v_cp8_u),
    (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(p.selected_cuts) e where (e ->> 'item_id')::uuid = v_u_r) = v_cp8_u,
    (select (e ->> 'prefix_rows')::bigint from jsonb_array_elements(p.resume_detail) e where (e ->> 'item_id')::uuid = v_u_r) = 0
  )
  into v_unrel_chk
  from app.replay_read_probe p order by p.id desc limit 1;

  insert into t_f17b values (
    array[v_raw_f, v_sa_f, v_sb_f, v_u_f],
    array[v_raw_r, v_sa_r, v_sb_r, v_u_r],
    v_sgi_chk,
    v_demote_chk,
    v_unrel_chk
  );
end;
$f17b$;

select
  is (
    (
      select
        sgi_check
      from
        t_f17b
    ),
    '[true,true,true,true]'::jsonb,
    '[F17b-sort-group-items] sort_group_items populated immediately and used by sort-straddle helpers'
  );

select
  is (
    (
      select
        demote_check
      from
        t_f17b
    ),
    '[true,true,true,true,true,true]'::jsonb,
    '[F17b-coherent-demotion] backdated raw purchase coherently demotes raw/sizeA/sizeB before Day-5 sort, walks sort once, conserves'
  );

select
  is (
    (
      select
        unrelated_check
      from
        t_f17b
    ),
    '[true,true,true]'::jsonb,
    '[F17b-unrelated-preserved] unrelated item U keeps its valid Day-8 cut with 0 prefix rows'
  );

select
  is (
    pg_temp.snapshot_state (
      (
        select
          res_items
        from
          t_f17b
      )
    ),
    pg_temp.snapshot_state (
      (
        select
          full_items
        from
          t_f17b
      )
    ),
    '[F17b-equiv] multi-output sort coherent resumed walk matches forced-full walk across all 4 items'
  );

-- ============================================================================
-- GROUP 6: Invalidation Matrix & Checkpoint Reuse (Cutover Deletion #1)
-- ============================================================================
create temp table t_inv (
  reuse_chk jsonb,
  zero_money_chk jsonb,
  same_price_chk jsonb,
  rev_bc_chk jsonb,
  q8_vs_o_chk jsonb
);

do $inv$
declare
  v_i1 uuid := '8d000000-0000-4000-8000-000000001001';
  v_i2 uuid := '8d000000-0000-4000-8000-000000001002';
  v_i3 uuid := '8d000000-0000-4000-8000-000000001003';
  v_i4 uuid := '8d000000-0000-4000-8000-000000001004';
  v_i5 uuid := '8d000000-0000-4000-8000-000000001005';
  v_cp1 bigint;
  v_cp2 bigint;
  v_cp_before bigint;
  v_cp_mid bigint;
  v_cp_after bigint;
  v_cnt_before bigint;
  v_cnt_after bigint;
  v_inv_sup bigint;
  v_reuse jsonb;
  v_zm jsonb;
  v_sp jsonb;
  v_rbc jsonb;
  v_q8o jsonb;
  v_doc bigint;
  v_wmove bigint;
  v_cp_d1 bigint;
  v_cp_d5 bigint;
  v_cp_d10 bigint;
  v_cp_d45 bigint;
begin
  -- (1) Checkpoint reuse on identical same-day re-confirmation.
  perform pg_temp.mk_item (v_i1, 'Inv reuse');
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_i1, '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.certify_now (array[v_i1]);
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.buy (v_i1, '2026-10-05 10:00:00+00', 5, 50);
  perform pg_temp.certify_now (array[v_i1]);
  v_cp1 := pg_temp.latest_valid_cp (v_i1);
  select count(*) into v_cnt_before from app.replay_checkpoints where item_id = v_i1;

  -- Force a full walk re-confirming the exact same Day-5 state on the same Cairo day!
  perform app.replay_probe_arm (true, 'forced_full');
  perform app.replay_execute (array[v_i1], '[]'::jsonb, gen_random_uuid (), true);
  perform app.replay_probe_clear ();
  v_cp2 := pg_temp.latest_valid_cp (v_i1);
  select count(*) into v_cnt_after from app.replay_checkpoints where item_id = v_i1;
  select count(*) into v_inv_sup
  from app.replay_checkpoint_invalidations inv
  where inv.checkpoint_id = v_cp1 and inv.reason = 'superseded';

  v_reuse := jsonb_build_array(v_cp1 = v_cp2, v_cnt_before = v_cnt_after, v_inv_sup = 0, pg_temp.cp_is_valid (v_cp1));

  -- (2) Zero-money FIFO cover (5/50 at unit 10, A=0): invalidates cuts >= I, preserves cut between D and I!
  perform pg_temp.mk_item (v_i2, 'Inv zero money', 10);
  perform pg_temp.map_pos_item ('pos-8d-inv2', v_i2);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-inv2', 'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-inv2', 5);
  v_cp_mid := pg_temp.latest_valid_cp (v_i2); -- cut at Day 1 (after D, before I!)
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  perform pg_temp.buy (v_i2, '2026-10-10 10:00:00+00', 1, 20); -- covers 1/10 (creates Day 10 cut)
  -- Re-certify a clean cut at Day 5 after a fresh setup on v_i2: wait, Day 10 posted CA at Day 1 so v_cp_mid invalidated.
  -- Let's test zero-money cleanly: open Day 1 (0? no, seed 10), Day 2 sell 5 (-5/-50), Day 5 buy 1@10 (A=0, zero money -> cp_d5!),
  -- Day 10 buy 1@10 (A=0, zero money -> cp_d10!), then backdate Day 7 buy 2@10 (A=0, zero money!):
  -- cp_d10 (>= Day 7) MUST be invalidated, while cp_d5 (< Day 7) MUST stay valid!
  perform pg_temp.mk_item (v_i3, 'Inv zero money clean', 10);
  perform pg_temp.map_pos_item ('pos-8d-inv3', v_i3);
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-inv3', 'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-inv3', 5);
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.buy (v_i3, '2026-10-05 10:00:00+00', 1, 10); -- zero-money cover (q=1,P=10,V=10,A=0)
  v_cp_d5 := pg_temp.latest_valid_cp (v_i3);
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  perform pg_temp.buy (v_i3, '2026-10-10 10:00:00+00', 1, 10); -- zero-money cover (q=1,P=10,V=10,A=0)
  v_cp_d10 := pg_temp.latest_valid_cp (v_i3);
  perform pg_temp.pin_time ('2026-10-12 12:00:00+00');
  perform pg_temp.buy (v_i3, '2026-10-07 10:00:00+00', 2, 20); -- zero-money backdated cover at Day 7!

  v_zm := jsonb_build_array(
    pg_temp.cp_is_valid (v_cp_d5),
    not pg_temp.cp_is_valid (v_cp_d10),
    (select count(*) from app.stock_movements where item_id = v_i3 and movement_type = 'cost_adjustment') = 0
  );

  -- (3) Same-price backdated purchase (0 CAs): invalidates cuts >= occurred_at, preserves cuts < occurred_at!
  perform pg_temp.mk_item (v_i4, 'Inv same price');
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_i4, '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.certify_now (array[v_i4]);
  v_cp_before := pg_temp.latest_valid_cp (v_i4);
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.buy (v_i4, '2026-10-05 10:00:00+00', 5, 50);
  perform pg_temp.certify_now (array[v_i4]);
  v_cp_after := pg_temp.latest_valid_cp (v_i4);
  perform pg_temp.pin_time ('2026-10-08 12:00:00+00');
  perform pg_temp.buy (v_i4, '2026-10-03 10:00:00+00', 2, 20); -- same unit cost 10, 0 CAs!

  v_sp := jsonb_build_array(
    pg_temp.cp_is_valid (v_cp_before),
    not pg_temp.cp_is_valid (v_cp_after),
    (select count(*) from app.stock_movements where item_id = v_i4 and movement_type = 'cost_adjustment') = 0
  );

  -- (4) Full-cost reversal of deficit D invalidates cuts >= D (including cut between D and I when both B and C exist)!
  perform pg_temp.mk_item (v_i5, 'Inv rev BC', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_i5, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_i5]);
  v_cp_d1 := pg_temp.latest_valid_cp (v_i5);
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  v_doc := pg_temp.waste_doc (v_i5, '2026-10-02T10:00:00Z', 6, 'spoilage'); -- 1/10 normal + 5/50 deficit
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.buy (v_i5, '2026-10-05 10:00:00+00', 2, 40); -- covers 2/20 (B=-20 at Day 2)
  v_cp_d5 := pg_temp.latest_valid_cp (v_i5);
  -- Void mutable waste doc on Day 10 -> reverses Day 2 waste! Must invalidate cp_d5 (Day 5) while keeping cp_d1 (Day 1)!
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  perform pg_temp.waste_doc (v_i5, null, null, null, v_doc);

  v_rbc := jsonb_build_array(
    pg_temp.cp_is_valid (v_cp_d1),
    not pg_temp.cp_is_valid (v_cp_d5)
  );

  -- (5) Closed-D cover (Q8) preserves cut between D and I & invalidates >= I;
  --     mutable-D cover (Plan O) invalidates cut between D and I & preserves < D!
  declare
    v_q8 uuid := '8d000000-0000-4000-8000-000000001006';
    v_po uuid := '8d000000-0000-4000-8000-000000001007';
    v_q8_mid bigint;
    v_po_pre bigint;
    v_po_mid bigint;
  begin
    perform pg_temp.mk_item (v_q8, 'Inv Q8', 10);
    perform pg_temp.map_pos_item ('pos-8d-inv-q8', v_q8);
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.post_pos_order ('ord-8d-inv-q8', 'shift-8d-d2', '2026-10-01 10:00:00+00', 'pos-8d-inv-q8', 5);
    v_q8_mid := pg_temp.latest_valid_cp (v_q8); -- Day 1 cut (between D and Day 45 I!)
    perform pg_temp.pin_time ('2026-11-15 12:00:00+00');
    perform pg_temp.buy (v_q8, '2026-11-15 10:00:00+00', 5, 100); -- closed D cover -> carrier at Day 45, cp at Day 1 stays valid!

    perform pg_temp.mk_item (v_po, 'Inv Plan O', 10);
    perform pg_temp.map_pos_item ('pos-8d-inv-po', v_po);
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.open_item (v_po, '2026-10-01 08:00:00+00', 1, 10);
    perform pg_temp.certify_now (array[v_po]);
    v_po_pre := pg_temp.latest_valid_cp (v_po);
    perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
    perform pg_temp.post_pos_order ('ord-8d-inv-po', 'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-inv-po', 6);
    v_po_mid := pg_temp.latest_valid_cp (v_po);
    perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
    perform pg_temp.buy (v_po, '2026-10-10 10:00:00+00', 5, 100); -- mutable D cover -> CA at Day 2 -> invalidates Day 2 cut, preserves Day 1 cut!

    v_q8o := jsonb_build_array(
      pg_temp.cp_is_valid (v_q8_mid),
      pg_temp.cp_is_valid (v_po_pre),
      not pg_temp.cp_is_valid (v_po_mid)
    );
  end;

  insert into t_inv values (v_reuse, v_zm, v_sp, v_rbc, v_q8o);
end;
$inv$;

select
  is (
    (
      select
        reuse_chk
      from
        t_inv
    ),
    '[true,true,true,true]'::jsonb,
    '[Reuse] identical same-day re-confirmation reuses checkpoint_id with zero superseded invalidations'
  );

select
  is (
    (
      select
        zero_money_chk
      from
        t_inv
    ),
    '[true,true,true]'::jsonb,
    '[Inv-zero-money-cover] zero-money FIFO cover invalidates cuts >= I while preserving cuts < I'
  );

select
  is (
    (
      select
        same_price_chk
      from
        t_inv
    ),
    '[true,true,true]'::jsonb,
    '[Inv-same-price-backdate] same-price backdated purchase (0 CAs) invalidates cuts >= occurred_at'
  );

select
  is (
    (
      select
        rev_bc_chk
      from
        t_inv
    ),
    '[true,true]'::jsonb,
    '[Inv-reversal-both-bc] deficit reversal invalidates cuts >= D while preserving cuts < D'
  );

select
  is (
    (
      select
        q8_vs_o_chk
      from
        t_inv
    ),
    '[true,true,true]'::jsonb,
    '[Inv-closed-D-Q8] closed-D cover preserves cut between D and I (Q8); mutable-D cover invalidates >= D (Plan O)'
  );

-- ============================================================================
-- GROUP 7: Full vs Resumed Complete-State Equivalence Across ALL 8b/8c Writers
-- ============================================================================
create temp table t_equiv (
  scenario text primary key,
  resumed_ok boolean,
  full_snap jsonb,
  res_snap jsonb
);

do $equiv$
declare
  v_f uuid;
  v_r uuid;
  v_cp bigint;
  v_res_ok boolean;
  v_fp jsonb;
  v_doc_f bigint;
  v_doc_r bigint;
  v_doc2_f bigint;
  v_doc2_r bigint;
begin
  -- 1. Purchases + Q4 reassignment + existing C.
  v_f := '8d000000-0000-4000-8000-000000002001';
  v_r := '8d000000-0000-4000-8000-000000002002';
  perform pg_temp.mk_item (v_f, 'Eq1 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq1 res', 10);
  perform pg_temp.map_pos_item ('pos-8d-eq1-f', v_f);
  perform pg_temp.map_pos_item ('pos-8d-eq1-r', v_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-eq1-f', 'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-eq1-f', 6);
  perform pg_temp.post_pos_order ('ord-8d-eq1-r', 'shift-8d-d2', '2026-10-02 10:00:00+00', 'pos-8d-eq1-r', 6);
  perform pg_temp.pin_time ('2026-10-30 12:00:00+00');
  perform pg_temp.buy (v_f, '2026-10-30 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_r, '2026-10-30 10:00:00+00', 5, 100);
  perform pg_temp.pin_time ('2026-11-10 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_f, '2026-10-20 10:00:00+00', 5, 100);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_r, '2026-10-20 10:00:00+00', 5, 100);
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('purchases_q4', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));

  -- 2. Orders (normal + provisional sale + late cover).
  v_f := '8d000000-0000-4000-8000-000000002011';
  v_r := '8d000000-0000-4000-8000-000000002012';
  perform pg_temp.mk_item (v_f, 'Eq2 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq2 res', 10);
  perform pg_temp.map_pos_item ('pos-8d-eq2-f', v_f);
  perform pg_temp.map_pos_item ('pos-8d-eq2-r', v_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 3, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 3, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.post_pos_order ('ord-8d-eq2-f', 'shift-8d-d2', '2026-10-05 10:00:00+00', 'pos-8d-eq2-f', 8);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.post_pos_order ('ord-8d-eq2-r', 'shift-8d-d2', '2026-10-05 10:00:00+00', 'pos-8d-eq2-r', 8);
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('orders_prov', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));

  -- 3. Waste return chain + negative return credit + binding cap (F11b shape) repriced on resume!
  v_f := '8d000000-0000-4000-8000-000000002021';
  v_r := '8d000000-0000-4000-8000-000000002022';
  perform pg_temp.mk_item (v_f, 'Eq3 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq3 res', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  v_doc_f := pg_temp.waste_doc (v_f, '2026-10-02T10:00:00Z', 6, 'spoilage');
  v_doc_r := pg_temp.waste_doc (v_r, '2026-10-02T10:00:00Z', 6, 'spoilage');
  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform pg_temp.buy (v_f, '2026-10-03 10:00:00+00', 1, 100);
  perform pg_temp.buy (v_r, '2026-10-03 10:00:00+00', 1, 100);
  perform pg_temp.certify_now (array[v_f, v_r]);
  -- Closed waste increase after aging, partial return, full void, then backdated 5@1 between returns:
  perform pg_temp.pin_time ('2026-11-10 12:00:00+00');
  v_doc2_f := pg_temp.waste_doc (v_f, '2026-10-02T10:00:00Z', 10, 'spoilage', v_doc_f);
  v_doc2_r := pg_temp.waste_doc (v_r, '2026-10-02T10:00:00Z', 10, 'spoilage', v_doc_r);
  perform pg_temp.pin_time ('2026-11-11 12:00:00+00');
  v_doc2_f := pg_temp.waste_doc (v_f, '2026-10-02T10:00:00Z', 6, 'spoilage', v_doc2_f);
  v_doc2_r := pg_temp.waste_doc (v_r, '2026-10-02T10:00:00Z', 6, 'spoilage', v_doc2_r);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r); -- cut at Day 41 (preserved across Day-43 zero-money own_source return!)
  perform pg_temp.pin_time ('2026-11-13 12:00:00+00');
  perform pg_temp.waste_doc (v_f, null, null, null, v_doc2_f);
  perform pg_temp.waste_doc (v_r, null, null, null, v_doc2_r);

  perform pg_temp.pin_time ('2026-11-14 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_f, '2026-11-12 10:00:00+00', 5, 5);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_r, '2026-11-12 10:00:00+00', 5, 5);
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('waste_return_cap', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));

  -- 4. Order reclassification (sale -> prepared_waste) + backdated repricing on resume!
  v_f := '8d000000-0000-4000-8000-000000002031';
  v_r := '8d000000-0000-4000-8000-000000002032';
  perform pg_temp.mk_item (v_f, 'Eq4 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq4 res', 10);
  perform pg_temp.map_pos_item ('pos-8d-eq4-f', v_f);
  perform pg_temp.map_pos_item ('pos-8d-eq4-r', v_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 10, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-eq4-f', 'shift-8d-d2', '2026-10-05 10:00:00+00', 'pos-8d-eq4-f', 5, 'complete');
  perform pg_temp.post_pos_order ('ord-8d-eq4-r', 'shift-8d-d2', '2026-10-05 10:00:00+00', 'pos-8d-eq4-r', 5, 'complete');
  perform pg_temp.post_pos_order ('ord-8d-eq4-f', 'shift-8d-d2', '2026-10-05 10:00:00+00', 'pos-8d-eq4-f', 5, 'canceled');
  perform pg_temp.post_pos_order ('ord-8d-eq4-r', 'shift-8d-d2', '2026-10-05 10:00:00+00', 'pos-8d-eq4-r', 5, 'canceled');
  perform pg_temp.decide_order ('ord-8d-eq4-f', 'made');
  perform pg_temp.decide_order ('ord-8d-eq4-r', 'made');
  -- Now reprice via backdated purchase at Day 3 (after Day 1 cut, before Day 5 order!).
  perform pg_temp.pin_time ('2026-10-06 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_f, '2026-10-03 10:00:00+00', 10, 300);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_r, '2026-10-03 10:00:00+00', 10, 300);
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and exists (
      select 1 from jsonb_array_elements(p.processed_pieces) e
      where e ->> 'piece_kind' = 'reclassification' and (e ->> 'dependent_operation_id') is not null
    )
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('reclass_order', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));

  -- 5. Waste reason change (spoilage -> other) + backdated cover + full void on resume!
  v_f := '8d000000-0000-4000-8000-000000002041';
  v_r := '8d000000-0000-4000-8000-000000002042';
  perform pg_temp.mk_item (v_f, 'Eq5 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq5 res', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);

  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  v_doc_f := pg_temp.waste_doc (v_f, '2026-10-02T10:00:00Z', 6, 'spoilage');
  v_doc_r := pg_temp.waste_doc (v_r, '2026-10-02T10:00:00Z', 6, 'spoilage');
  v_cp := pg_temp.latest_valid_cp (v_r); -- Day 2 cut (deficit 5/50 open)

  perform pg_temp.pin_time ('2026-11-10 12:00:00+00');
  v_doc2_f := pg_temp.waste_doc (v_f, '2026-10-02T10:00:00Z', 6, 'other', v_doc_f, '8d reason change');
  v_doc2_r := pg_temp.waste_doc (v_r, '2026-10-02T10:00:00Z', 6, 'other', v_doc_r, '8d reason change');

  perform pg_temp.pin_time ('2026-11-11 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_f, '2026-11-09 10:00:00+00', 5, 100);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_r, '2026-11-09 10:00:00+00', 5, 100);
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and exists (
      select 1 from jsonb_array_elements(p.processed_pieces) e
      where e ->> 'piece_kind' = 'reclassification' and (e ->> 'dependent_operation_id') is not null
    )
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('reclass_waste', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));

  -- 6. Order cancellation (not_made) with E1/E2 reversal splits on resume!
  v_f := '8d000000-0000-4000-8000-000000002051';
  v_r := '8d000000-0000-4000-8000-000000002052';
  perform pg_temp.mk_item (v_f, 'Eq6 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq6 res', 10);
  perform pg_temp.map_pos_item ('pos-8d-eq6-f', v_f);
  perform pg_temp.map_pos_item ('pos-8d-eq6-r', v_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-eq6-f', 'shift-8d-d2', '2026-10-03 10:00:00+00', 'pos-8d-eq6-f', 6);
  perform pg_temp.post_pos_order ('ord-8d-eq6-r', 'shift-8d-d2', '2026-10-03 10:00:00+00', 'pos-8d-eq6-r', 6);
  perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
  perform pg_temp.buy (v_f, '2026-10-04 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_r, '2026-10-04 10:00:00+00', 5, 100);
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-eq6-f', 'shift-8d-d2', '2026-10-03 10:00:00+00', 'pos-8d-eq6-f', 6, 'canceled');
  perform pg_temp.post_pos_order ('ord-8d-eq6-r', 'shift-8d-d2', '2026-10-03 10:00:00+00', 'pos-8d-eq6-r', 6, 'canceled');

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.decide_order ('ord-8d-eq6-f', 'not_made');
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.decide_order ('ord-8d-eq6-r', 'not_made');
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('cancel_order', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));

  -- 7. Time correction (waste moved to earlier date inside window) on resume!
  v_f := '8d000000-0000-4000-8000-000000002061';
  v_r := '8d000000-0000-4000-8000-000000002062';
  perform pg_temp.mk_item (v_f, 'Eq7 full', 10);
  perform pg_temp.mk_item (v_r, 'Eq7 res', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 5, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 5, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
  perform pg_temp.buy (v_f, '2026-10-04 10:00:00+00', 5, 150); -- avg becomes 20
  perform pg_temp.buy (v_r, '2026-10-04 10:00:00+00', 5, 150);
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  v_doc_f := pg_temp.waste_doc (v_f, '2026-10-05T10:00:00Z', 2, 'spoilage');
  v_doc_r := pg_temp.waste_doc (v_r, '2026-10-05T10:00:00Z', 2, 'spoilage');

  -- Move waste back from Day 5 to Day 3 (before Day 4 purchase, after Day 1 cut -> reprices from 20 to 10!).
  perform pg_temp.pin_time ('2026-10-06 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.waste_doc (v_f, '2026-10-03T10:00:00Z', 2, 'spoilage', v_doc_f);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.waste_doc (v_r, '2026-10-03T10:00:00Z', 2, 'spoilage', v_doc_r);
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp
    and p.prefix_rows = 0
    and pg_temp.trace_is_exact_suffix (v_fp, jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts), array[v_f], array[v_r])
  into v_res_ok from app.replay_read_probe p order by p.id desc limit 1;
  insert into t_equiv values ('time_correction', v_res_ok, pg_temp.snapshot_state (array[v_f]), pg_temp.snapshot_state (array[v_r]));
end;
$equiv$;

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'purchases_q4'
    ),
    '[true,true]'::jsonb,
    '[Equiv-purchases] backdated Q4 reassignment resumed walk equals forced-full across complete state'
  );

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'orders_prov'
    ),
    '[true,true]'::jsonb,
    '[Equiv-orders] order normal+provisional resumed walk equals forced-full across complete state'
  );

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'waste_return_cap'
    ),
    '[true,true]'::jsonb,
    '[Equiv-waste-return-cap] waste partial+full negative-credit capped return resumed walk equals forced-full'
  );

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'reclass_order'
    ),
    '[true,true]'::jsonb,
    '[Equiv-reclass-order] order reclassification repricing resumed walk equals forced-full'
  );

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'reclass_waste'
    ),
    '[true,true]'::jsonb,
    '[Equiv-reclass-waste] waste spoilage->other reclassification + late cover resumed walk equals forced-full'
  );

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'cancel_order'
    ),
    '[true,true]'::jsonb,
    '[Equiv-cancel-order] order not_made cancellation with E1/E2 splits resumed walk equals forced-full'
  );

select
  is (
    (
      select
        jsonb_build_array(resumed_ok, res_snap = full_snap)
      from
        t_equiv
      where
        scenario = 'time_correction'
    ),
    '[true,true]'::jsonb,
    '[Equiv-time-correction] waste time move resumed walk equals forced-full across complete state'
  );

-- ============================================================================
-- GROUP 8: [F19b] Row 19 — Scale and Bounded Reads (pgTAP)
--   1 active pair among 100,000 inactive pairs
--   1,000 receipts against 20,000 open deficits
-- ============================================================================
create temp table t_f19b (
  pairs_100k_chk jsonb,
  deficits_20k_fwd_chk jsonb,
  deficits_20k_replay_chk jsonb,
  suffix_idx_chk jsonb
);

do $f19b$
declare
  v_item_p uuid := '8d000000-0000-4000-8000-000000019b01';
  v_item_f uuid := '8d000000-0000-4000-8000-000000019b02';
  v_item_r uuid := '8d000000-0000-4000-8000-000000019b03';
  v_def_pk bigint;
  v_inf_pk bigint;
  v_inact_def_pk bigint;
  v_plan_inf text := '';
  v_plan_def text := '';
  v_plan_exact text := '';
  v_plan_q_fifo text := '';
  v_plan_q_src text := '';
  v_line text;
  v_i integer;
  v_batch uuid;
  v_pairs_chk jsonb;
  v_fwd_chk jsonb;
  v_rep_chk jsonb;
  v_suf_chk jsonb;
  v_rem_q bigint;
  v_cp_r bigint;
  v_lines jsonb;
  v_has_rdef_idx boolean;
begin
  begin
  -- (A) 1 active pair among 100,000 inactive pairs on the SAME inflow piece!
  perform pg_temp.mk_item (v_item_p, 'F19b 100k pairs', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');

  -- Insert 505 deficit pieces x 200 inflow pieces = 101,000 pairs (100,800 inactive pairs
  -- + 200 active pairs, 1 active per inflow), so v_inf_pk has 1 active + 504 inactive pairs
  -- and active_inflow_idx / active_deficit_idx are both strictly selective (est. 1 row).
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
  )
  select
    '8d000000-0000-4000-8000-000000019b10'::uuid,
    v_item_p,
    'sale'::app.movement_type,
    '2026-10-01 08:00:00+00'::timestamptz + (g * interval '1 millisecond'),
    -1, 10, -10, true
  from generate_series(1, 505) g;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
  )
  select
    '8d000000-0000-4000-8000-000000019b11'::uuid,
    v_item_p,
    'purchase'::app.movement_type,
    '2026-10-02 08:00:00+00'::timestamptz + (g * interval '1 millisecond'),
    1, 12, 12, false
  from generate_series(1, 200) g;

  analyze app.stock_movements;

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker, source_kind, source_id, initial_bucket
  )
  select
    v_item_p, 'movement', m.id, m.occurred_at, 0,
    m.id, 0, m.id,
    case when m.movement_type = 'sale' then 'movement' else 'purchase' end,
    case when m.movement_type = 'sale' then m.id::text else 'f19b-inf-' || m.id::text end,
    case when m.movement_type = 'sale' then 'cogs' else 'inventory' end
  from app.stock_movements m
  where m.item_id = v_item_p;

  analyze app.accounting_piece_keys;

  select min(id) into strict v_inf_pk
  from app.accounting_piece_keys
  where item_id = v_item_p and initial_bucket = 'inventory';

  with d as (
    select id, row_number() over (order by id) as rn
    from app.accounting_piece_keys
    where item_id = v_item_p and initial_bucket = 'cogs'
  ),
  i as (
    select id, row_number() over (order by id) as rn
    from app.accounting_piece_keys
    where item_id = v_item_p and initial_bucket = 'inventory'
  ),
  ins_pairs as (
    insert into app.deficit_settlements (
      item_id, deficit_piece_id, inflow_piece_id, settlement_kind,
      settled_qty, provisional_value, inflow_value, required_bucket
    )
    select
      v_item_p,
      d.id,
      i.id,
      case when d.rn = i.rn then 'fifo' else 'inactive' end,
      case when d.rn = i.rn then 1 else 0 end,
      case when d.rn = i.rn then 10 else 0 end,
      case when d.rn = i.rn then 12 else 0 end,
      case when d.rn = i.rn then 'cogs' else null end
    from d cross join i
    returning deficit_piece_id, inflow_piece_id, settled_qty
  )
  select
    max(deficit_piece_id) filter (where inflow_piece_id = v_inf_pk and settled_qty > 0),
    min(deficit_piece_id) filter (where inflow_piece_id = v_inf_pk and settled_qty = 0)
  into v_def_pk, v_inact_def_pk
  from ins_pairs;

  analyze app.deficit_settlements;

  -- Warm catalog caches once before capturing EXPLAIN (ANALYZE, BUFFERS) of
  -- the exact statements run by replay_inflow, refresh_accounting_posting_heads,
  -- and publish_settlement_target.
  perform pair.settlement_kind, pair.settled_qty, pair.provisional_value, pair.inflow_value,
    coalesce(d.movement_id, -a.anchor_ord) as deficit_movement_id
  from app.deficit_settlements pair
  join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
  left join ledger_scratch.recompute_anchor a on a.count_id = d.count_id and a.line_no = d.count_line_no
  where pair.inflow_piece_id = v_inf_pk and pair.settled_qty > 0
  order by d.occurred_at, d.ord_class, d.event_position, d.piece_position, d.tie_breaker;

  perform coalesce(sum(pair.settled_qty), 0), coalesce(sum(pair.provisional_value), 0)
  from app.deficit_settlements pair
  where pair.deficit_piece_id = v_def_pk and pair.settled_qty > 0 and pair.settlement_kind <> 'inactive';

  perform pair.*
  from app.deficit_settlements pair
  where pair.deficit_piece_id = v_inact_def_pk and pair.inflow_piece_id = v_inf_pk;

  for v_line in execute pg_catalog.format(
    $ex$
    explain (analyze, buffers)
    select pair.settlement_kind, pair.settled_qty, pair.provisional_value, pair.inflow_value,
      coalesce(d.movement_id, -a.anchor_ord) as deficit_movement_id
    from app.deficit_settlements pair
    join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
    left join ledger_scratch.recompute_anchor a on a.count_id = d.count_id and a.line_no = d.count_line_no
    where pair.inflow_piece_id = %s and pair.settled_qty > 0
    order by d.occurred_at, d.ord_class, d.event_position, d.piece_position, d.tie_breaker
    $ex$,
    v_inf_pk
  ) loop
    v_plan_inf := v_plan_inf || v_line || e'\n';
  end loop;

  for v_line in execute pg_catalog.format(
    $ex$
    explain (analyze, buffers)
    select coalesce(sum(pair.settled_qty), 0), coalesce(sum(pair.provisional_value), 0)
    from app.deficit_settlements pair
    where pair.deficit_piece_id = %s
      and pair.settled_qty > 0
      and pair.settlement_kind <> 'inactive'
    $ex$,
    v_def_pk
  ) loop
    v_plan_def := v_plan_def || v_line || e'\n';
  end loop;

  for v_line in execute pg_catalog.format(
    $ex$
    explain (analyze, buffers)
    select pair.*
    from app.deficit_settlements pair
    where pair.deficit_piece_id = %s and pair.inflow_piece_id = %s
    $ex$,
    v_inact_def_pk, v_inf_pk
  ) loop
    v_plan_exact := v_plan_exact || v_line || e'\n';
  end loop;

  v_pairs_chk := jsonb_build_array(
    v_plan_inf like '%deficit_settlements_active_inflow_idx%' and v_plan_inf not like '%Seq Scan on deficit_settlements%',
    pg_temp.plan_root_buffers (v_plan_inf) < 25,
    v_plan_def like '%deficit_settlements_active_deficit_idx%' and v_plan_def not like '%Seq Scan on deficit_settlements%',
    pg_temp.plan_root_buffers (v_plan_def) < 25,
    v_plan_exact like '%deficit_settlements_deficit_piece_id_inflow_piece_id_key%' and v_plan_exact not like '%Seq Scan on deficit_settlements%',
    position('pair.settlement_kind <> ''inactive''' in pg_get_functiondef('app.replay_inflow(bigint,uuid,app.movement_type,timestamp with time zone,numeric,numeric,numeric,boolean,integer,text,text,text,text)'::regprocedure)) = 0
  );

  -- (B) 1,000 forward receipts via apply_inflow_movement against 20,000 open deficits!
  perform pg_temp.mk_item (v_item_f, 'F19b 20k fwd', 10);
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
  )
  select
    '8d000000-0000-4000-8000-000000019b20'::uuid,
    v_item_f,
    'sale'::app.movement_type,
    '2026-10-01 08:00:00+00'::timestamptz + (g * interval '1 millisecond'),
    -1, 10, -10, true
  from generate_series(1, 20000) g;

  analyze app.stock_movements;

  insert into app.provisional_deficits (movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered)
  select id, v_item_f, 1, 10, 10
  from app.stock_movements where item_id = v_item_f;

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker, source_kind, source_id, initial_bucket
  )
  select
    v_item_f, 'movement', m.id, m.occurred_at, 0,
    m.id, 0, m.id, 'order', 'f19b-ord-' || m.id::text, 'cogs'
  from app.stock_movements m where m.item_id = v_item_f;

  insert into app.open_deficit_queue (
    piece_id, item_id, occurred_at, ord_class, event_position, piece_position, tie_breaker,
    source_kind, source_id, qty_uncovered, value_uncovered, provisional_unit_cost
  )
  select
    k.id, k.item_id, k.occurred_at, k.ord_class, k.event_position, k.piece_position, k.tie_breaker,
    k.source_kind, k.source_id, 1, 10, 10
  from app.accounting_piece_keys k where k.item_id = v_item_f;

  insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
  values (v_item_f, -20000, -200000, 10, true, '2026-10-01 09:00:00+00')
  on conflict (item_id) do update set
    on_hand_qty = excluded.on_hand_qty, on_hand_value = excluded.on_hand_value,
    avg_cost = excluded.avg_cost, has_uncovered_deficit = excluded.has_uncovered_deficit,
    last_occurred_at = excluded.last_occurred_at;

  analyze app.open_deficit_queue;
  analyze app.provisional_deficits;

  for v_line in execute pg_catalog.format(
    $ex$
    explain (analyze, buffers)
    select q.piece_id, k.movement_id, k.count_id, k.count_line_no,
      q.qty_uncovered, q.value_uncovered, q.provisional_unit_cost
    from app.open_deficit_queue q
    join app.accounting_piece_keys k on k.id = q.piece_id
    where q.item_id = %L::uuid and q.qty_uncovered > 0
    order by q.occurred_at asc, q.ord_class asc, q.event_position asc, q.piece_position asc, q.tie_breaker asc
    limit 1
    for update of q
    $ex$,
    v_item_f
  ) loop
    v_plan_q_fifo := v_plan_q_fifo || v_line || e'\n';
  end loop;

  for v_line in execute pg_catalog.format(
    $ex$
    explain (analyze, buffers)
    select q.piece_id
    from app.open_deficit_queue q
    where q.item_id = %L::uuid
      and q.source_kind = 'order'
      and q.source_id = 'f19b-ord-1'
      and q.qty_uncovered > 0
    order by q.occurred_at asc, q.ord_class asc, q.event_position asc, q.piece_position asc, q.tie_breaker asc
    limit 1
    $ex$,
    v_item_f
  ) loop
    v_plan_q_src := v_plan_q_src || v_line || e'\n';
  end loop;

  -- Run 1,000 forward receipts via apply_inflow_movement only when open_deficit_queue is wired
  -- into apply_inflow_movement (avoiding O(20k * 1k) timeout on baseline c75a601!).
  if position('open_deficit_queue' in pg_get_functiondef(
    'app.apply_inflow_movement(uuid,uuid,app.movement_type,timestamp with time zone,numeric,numeric,text,text,text,text,numeric)'::regprocedure
  )) > 0 then
    v_batch := gen_random_uuid ();
    for v_i in 1..1000 loop
      perform app.apply_inflow_movement (
        v_batch,
        v_item_f,
        'purchase'::app.movement_type,
        '2026-10-05 08:00:00+00'::timestamptz + (v_i * interval '1 millisecond'),
        1, 12, null, 'purchase', 'f19b-' || v_i::text, null, 12
      );
    end loop;

    select count(*) into v_rem_q from app.open_deficit_queue where item_id = v_item_f;

    v_fwd_chk := jsonb_build_array(
      v_plan_q_fifo like '%open_deficit_queue_fifo_idx%' and v_plan_q_fifo not like '%Seq Scan%',
      v_plan_q_src like '%open_deficit_queue_source_idx%' and v_plan_q_src not like '%Seq Scan%',
      v_rem_q = 19000,
      (select on_hand_qty from app.item_balances where item_id = v_item_f) = -19000,
      (select on_hand_value from app.item_balances where item_id = v_item_f) = -190000,
      pg_temp.inventory_equation_holds (v_item_f)
    );
  else
    v_fwd_chk := to_jsonb('missing_capability:apply_inflow_movement_open_deficit_queue'::text);
  end if;

  -- (C) 1,000-line record_purchase replayed against 20,000 restored checkpoint deficits!
  select exists (
    select 1 from pg_indexes
    where schemaname = 'ledger_scratch' and tablename = 'recompute_def'
      and indexname = 'recompute_def_open_fifo_idx'
  ) into v_has_rdef_idx;

  if v_has_rdef_idx then
    perform pg_temp.mk_item (v_item_r, 'F19b 20k replay', 10);
    perform pg_temp.pin_time ('2026-10-05 12:00:00+00');

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
    )
    select
      '8d000000-0000-4000-8000-000000019b30'::uuid,
      v_item_r,
      'sale'::app.movement_type,
      '2026-10-01 08:00:00+00'::timestamptz + (g * interval '1 millisecond'),
      -1, 10, -10, true
    from generate_series(1, 20000) g;

    analyze app.stock_movements;

    insert into app.provisional_deficits (movement_id, item_id, qty_uncovered, provisional_unit_cost, value_uncovered)
    select id, v_item_r, 1, 10, 10 from app.stock_movements where item_id = v_item_r;

    insert into app.accounting_piece_keys (
      item_id, origin_kind, movement_id, occurred_at, ord_class,
      event_position, piece_position, tie_breaker, source_kind, source_id, initial_bucket
    )
    select
      v_item_r, 'movement', m.id, m.occurred_at, 0,
      m.id, 0, m.id, 'movement', m.id::text, 'cogs'
    from app.stock_movements m where m.item_id = v_item_r;

    insert into app.open_deficit_queue (
      piece_id, item_id, occurred_at, ord_class, event_position, piece_position, tie_breaker,
      source_kind, source_id, qty_uncovered, value_uncovered, provisional_unit_cost
    )
    select
      k.id, k.item_id, k.occurred_at, k.ord_class, k.event_position, k.piece_position, k.tie_breaker,
      k.source_kind, k.source_id, 1, 10, 10
    from app.accounting_piece_keys k where k.item_id = v_item_r;

    insert into app.replay_checkpoints (
      item_id, cut_occurred_at, max_movement_id, on_hand_qty, on_hand_value,
      avg_cost, cost_known, has_uncovered_deficit, anchor_count, digest
    )
    select
      v_item_r, max(occurred_at), max(id), -20000, -200000, 10, false, true, 0, md5('f19b-20k')
    from app.stock_movements where item_id = v_item_r
    returning id into v_cp_r;

    insert into app.replay_checkpoint_deficits (
      checkpoint_id, movement_id, item_id, qty_uncovered, value_uncovered,
      provisional_unit_cost, occurred_at, ord_class, event_position, piece_position
    )
    select
      v_cp_r, m.id, v_item_r, 1, 10, 10, m.occurred_at, 0, m.id, 0
    from app.stock_movements m where m.item_id = v_item_r;

    insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, last_occurred_at)
    values (v_item_r, -20000, -200000, 10, true, '2026-10-01 09:00:00+00')
    on conflict (item_id) do update set
      on_hand_qty = excluded.on_hand_qty, on_hand_value = excluded.on_hand_value,
      avg_cost = excluded.avg_cost, has_uncovered_deficit = excluded.has_uncovered_deficit,
      last_occurred_at = excluded.last_occurred_at;

    v_cp_r := pg_temp.latest_valid_cp (v_item_r);

    -- Seed 999 suffix receipts after v_cp_r and post the 1,000th via production record_purchase
    -- so ONE resumed walk replays all 1,000 receipts against the 20,000 restored deficits!
    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional
    )
    select
      '8d000000-0000-4000-8000-000000019b31'::uuid,
      v_item_r,
      'purchase'::app.movement_type,
      '2026-10-05 09:00:00+00'::timestamptz + (g * interval '1 millisecond'),
      1, 12, 12, false
    from generate_series(1, 999) g;

    update app.item_balances
    set on_hand_qty = on_hand_qty + 999, on_hand_value = on_hand_value + (999 * 12)
    where item_id = v_item_r;

    v_lines := jsonb_build_array(jsonb_build_object(
      'item_id', v_item_r,
      'quantity', '1',
      'unit', 'kg',
      'amount_paid', '12.00',
      'expected_base_unit', 'kg',
      'expected_factor', '1'
    ));

    -- The walk empties its scratch tables when it finishes, so an EXPLAIN after the
    -- call measures an empty table. Statement triggers on the scratch table run the
    -- EXPLAIN of the FIFO query and count the rows at the moment before the table is
    -- emptied, and keep both; the last observation is the one asserted below.
    create temp table t_f19b_scratch (id serial primary key, scratch_rows bigint not null, open_rows bigint not null, plan text not null);
    execute $sql$
      create function pg_temp.f19b_scratch_probe () returns trigger language plpgsql as $fn$
      declare
        v_rows bigint;
        v_open bigint;
        v_plan text := '';
        v_l text;
      begin
        select count(*), count(*) filter (where d.qty_uncovered > 0) into v_rows, v_open
        from ledger_scratch.recompute_def d where d.item_id = tg_argv[0]::uuid;
        if v_rows > 0 then
          for v_l in execute pg_catalog.format(
            'explain (analyze, buffers) select d.movement_id, d.qty_uncovered, d.value_uncovered, d.provisional_unit_cost, d.occurred_at from ledger_scratch.recompute_def d where d.item_id = %L::uuid and d.qty_uncovered > 0 order by d.occurred_at asc, d.ord_class asc, d.event_position asc, d.piece_position asc, d.movement_id asc limit 1',
            tg_argv[0]
          ) loop
            v_plan := v_plan || v_l || e'\n';
          end loop;
          insert into t_f19b_scratch (scratch_rows, open_rows, plan) values (v_rows, v_open, v_plan);
        end if;
        return null;
      end;
      $fn$
    $sql$;
    execute pg_catalog.format('create trigger trg_f19b_scratch_trunc before truncate on ledger_scratch.recompute_def for each statement execute function pg_temp.f19b_scratch_probe (%L)', v_item_r);
    execute pg_catalog.format('create trigger trg_f19b_scratch_del before delete on ledger_scratch.recompute_def for each statement execute function pg_temp.f19b_scratch_probe (%L)', v_item_r);

    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'none');
    perform app.record_purchase (jsonb_build_object(
      'request_id', gen_random_uuid (),
      'purchased_at', '2026-10-05 10:00:00+00',
      'lines', v_lines
    ));
    perform app.replay_probe_clear ();
    drop trigger trg_f19b_scratch_trunc on ledger_scratch.recompute_def;
    drop trigger trg_f19b_scratch_del on ledger_scratch.recompute_def;

    -- EXPLAIN the exact replay_inflow FIFO query on ledger_scratch.recompute_def
    -- while 19,000 open deficits remain in scratch after the resumed walk.
    declare
      v_plan_rdef_fifo text := '';
      v_rdef_rows bigint;
      v_rdef_open bigint;
    begin
      -- The last observation before the scratch table was emptied: its open and total row counts and its plan.
      select s.plan, s.open_rows, s.scratch_rows into v_plan_rdef_fifo, v_rdef_open, v_rdef_rows from t_f19b_scratch s order by s.id desc limit 1;

      select jsonb_build_array(
        (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint = v_cp_r,
        p.prefix_rows = 0,
        p.time_arm_index,
        p.id_arm_index,
        p.deficit_index,
        (select on_hand_qty from app.item_balances where item_id = v_item_r) = -19000,
        (select on_hand_value from app.item_balances where item_id = v_item_r) = -190000,
        (select count(*) from app.open_deficit_queue where item_id = v_item_r) = 19000,
        pg_temp.inventory_equation_holds (v_item_r),
        position('rebuilt.dirty' in pg_get_functiondef('app.replay_replace_movement_ids(uuid[])'::regprocedure)) > 0
          and v_plan_rdef_fifo like '%recompute_def_open_fifo_idx%'
          and v_plan_rdef_fifo not like '%Seq Scan%',
        -- the measured table really holds the 19,000 open deficits
        v_rdef_open = 19000 and v_rdef_rows >= 19000
      )
      into v_rep_chk
      from app.replay_read_probe p order by p.id desc limit 1;
    end;

    select jsonb_build_array(
      p.time_arm_index,
      p.id_arm_index,
      p.deficit_index,
      p.prefix_rows = 0
    )
    into v_suf_chk
    from app.replay_read_probe p order by p.id desc limit 1;
  else
    v_rep_chk := to_jsonb('missing_capability:recompute_def_open_fifo_idx'::text);
    v_suf_chk := to_jsonb('missing_capability:recompute_def_open_fifo_idx'::text);
  end if;

  raise exception 'f19b_done' using errcode = 'P0001';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'f19b_done' then
        raise;
      end if;
  end;

  insert into t_f19b values (v_pairs_chk, v_fwd_chk, v_rep_chk, v_suf_chk);
end;
$f19b$;

select
  is (
    (
      select
        pairs_100k_chk
      from
        t_f19b
    ),
    '[true,true,true,true,true,true]'::jsonb,
    '[F19b-100k-pairs] 1 active pair in 100,000 inactive uses active partial indexes (<25 buffers) and exact unique pair key'
  );

select
  is (
    (
      select
        deficits_20k_fwd_chk
      from
        t_f19b
    ),
    '[true,true,true,true,true,true]'::jsonb,
    '[F19b-20k-deficits-forward] 1,000 forward receipts vs 20,000 open deficits use open_deficit_queue indexes and delete exhausted rows'
  );

select
  is (
    (
      select
        deficits_20k_replay_chk
      from
        t_f19b
    ),
    '[true,true,true,true,true,true,true,true,true,true,true]'::jsonb,
    '[F19b-20k-deficits-replay] 1,000 replayed receipts vs 20,000 restored deficits use recompute_def_open_fifo_idx & dirty-only replacement'
  );

select
  is (
    (
      select
        suffix_idx_chk
      from
        t_f19b
    ),
    '[true,true,true,true]'::jsonb,
    '[F19b-suffix-indexes] resumed suffix reads use time, id, and deficit indexes with zero prefix rows'
  );

-- ============================================================================
-- GROUP 9: [Cutover-8d] Cutover Deletions & Security Verification
-- ============================================================================
select
  is (
    jsonb_build_array(
      -- 1. Blanket resumed-item skipping removed from replay_write_cover_pairs
      position(
        'resume.checkpoint_id is not null' in pg_get_functiondef(
          'app.replay_write_cover_pairs(uuid)'::regprocedure
        )
      ) = 0,
      -- 2. Unconditional same-day supersession replaced with identical-cut reuse in replay_publish_checkpoints
      position(
        'v_reuse_id' in pg_get_functiondef(
          'app.replay_publish_checkpoints(uuid[])'::regprocedure
        )
      ) > 0,
      -- 3. Production replay_execute replaces whole-ledger sum(sm.total_cost) scan with run-local conservation
      position(
        'select' || e'\n' || '          coalesce(sum(sm.total_cost), 0)' in pg_get_functiondef(
          'app.replay_execute(uuid[],jsonb,uuid,boolean)'::regprocedure
        )
      ) = 0
      and position(
        'v_has_parent_run' in pg_get_functiondef(
          'app.replay_execute(uuid[],jsonb,uuid,boolean)'::regprocedure
        )
      ) > 0
    ),
    '[true,true,true]'::jsonb,
    '[Cutover-8d-deletions] 8d cutover deletions verified (no blanket resumed skip, identical-cut reuse, run-local balance check)'
  );

select
  is (
    (
      select
        case
          when to_regprocedure(
            'app.replay_certify_cut_before(uuid[],timestamptz)'
          ) is null then to_jsonb(
            'missing_capability:replay_certify_cut_before'::text
          )
          else jsonb_build_array(
            not has_function_privilege(
              'public',
              'app.replay_certify_cut_before(uuid[],timestamptz)',
              'execute'
            ),
            not has_function_privilege(
              'anon',
              'app.replay_certify_cut_before(uuid[],timestamptz)',
              'execute'
            ),
            not has_function_privilege(
              'authenticated',
              'app.replay_certify_cut_before(uuid[],timestamptz)',
              'execute'
            ),
            not has_function_privilege(
              'service_role',
              'app.replay_certify_cut_before(uuid[],timestamptz)',
              'execute'
            ),
            case
              when exists (
                select
                  1
                from
                  pg_roles
                where
                  rolname = 'backup_reader'
              ) then not has_function_privilege(
                'backup_reader',
                'app.replay_certify_cut_before(uuid[],timestamptz)',
                'execute'
              )
              else true
            end,
            (
              select
                'search_path=""' = any (p.proconfig)
              from
                pg_proc p
              where
                p.oid = to_regprocedure(
                  'app.replay_certify_cut_before(uuid[],timestamptz)'
                )
            )
          )
        end
    ),
    '[true,true,true,true,true,true]'::jsonb,
    '[Cutover-8d-grants] new 8d private helper revokes EXECUTE from public/anon/authenticated/service_role/backup_reader and pins search_path'
  );

-- ============================================================================
-- GROUP 10: Fix Round 1 — B1a/C4, B1b, B3a/C3, B4/C5, B2c
-- ============================================================================
create temp table t_fix1_repro (k text primary key, val jsonb);

do $fix1_repro$
declare
  -- Item 1 (B1a / C4)
  v_b1a_c4_err text := 'no_error';
  v_b1a_f uuid := '8d000000-0000-4000-8000-000000100101';
  v_b1a_r uuid := '8d000000-0000-4000-8000-000000100102';
  v_b1a_cp bigint;
  v_b1a_mid_res jsonb;
  v_b1a_mid_full jsonb;
  v_b1a_fin_res jsonb;
  v_b1a_fin_full jsonb;
  v_b1a_res_cp bigint;
  v_b1a_uw_f uuid := '8d000000-0000-4000-8000-000000100111';
  v_b1a_uw_r uuid := '8d000000-0000-4000-8000-000000100112';
  v_b1a_uw_cp bigint;
  v_b1a_uw_mid_res jsonb;
  v_b1a_uw_mid_full jsonb;
  v_b1a_uw_fin_res jsonb;
  v_b1a_uw_fin_full jsonb;

  -- Item 2 (B1b)
  v_b1b_neg_err text := 'no_error';
  v_b1b_f uuid := '8d000000-0000-4000-8000-000000100201';
  v_b1b_r uuid := '8d000000-0000-4000-8000-000000100202';

  -- Item 3 (B3a / C3)
  v_b3a_f uuid := '8d000000-0000-4000-8000-000000100301';
  v_b3a_r uuid := '8d000000-0000-4000-8000-000000100302';
  v_op_f uuid;
  v_op_r uuid;
  v_b3a_cp bigint;
  v_b3a_res_cp bigint;

  -- Item 4 (B4 / C5)
  v_b4a_f uuid := '8d000000-0000-4000-8000-000000100401';
  v_b4a_r uuid := '8d000000-0000-4000-8000-000000100402';
  v_b4a_src_kind text;
  v_b4a_cp bigint;
  v_b4b_f uuid := '8d000000-0000-4000-8000-000000100411';
  v_b4b_r uuid := '8d000000-0000-4000-8000-000000100412';
  v_b4b_cp bigint;

  -- Item 5c (post_closed_backdated_batch -> finish_closed_cause)
  v_b2c_i uuid := '8d000000-0000-4000-8000-000000100501';
  v_b2c_err text := 'ok';
begin
  -- --------------------------------------------------------------------------
  -- 1a. Check C4 literal negative count_qty (-5) via real record_count
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b1a_f, 'B1a full', 10);
  perform pg_temp.mk_item (v_b1a_r, 'B1a res', 10);
  perform pg_temp.map_pos_item ('pos-8d-b1a-f', v_b1a_f);
  perform pg_temp.map_pos_item ('pos-8d-b1a-r', v_b1a_r);

  begin
    perform app.record_count (jsonb_build_object(
      'request_id', gen_random_uuid (),
      'frequency', 'daily',
      'counted_at', '2026-10-05T09:00:00Z',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', v_b1a_r, 'counted_qty', '-5', 'expected_base_unit', 'kg'
      ))
    ));
  exception
    when others then
      v_b1a_c4_err := sqlstate || ':' || sqlerrm;
  end;
  insert into t_fix1_repro values ('1a_neg_count', to_jsonb(v_b1a_c4_err));

  -- --------------------------------------------------------------------------
  -- 1b. C4 legal counted_qty = 0: W1(-5), W2(-5), certify CP_D2, W3(-5),
  --     C1(actual=0) covers D1/D2/D3 with A=0 keeping CP_D2 valid; Day 6 void W3
  --     resumes from CP_D2; Day 7 buy +5@20 closes with full=resumed.
  -- --------------------------------------------------------------------------
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.waste_doc (v_b1a_f, '2026-10-01T09:00:00Z', 5, 'spoilage');
  perform pg_temp.waste_doc (v_b1a_r, '2026-10-01T09:00:00Z', 5, 'spoilage');
  perform pg_temp.waste_doc (v_b1a_f, '2026-10-01T10:00:00Z', 5, 'spoilage');
  perform pg_temp.waste_doc (v_b1a_r, '2026-10-01T10:00:00Z', 5, 'spoilage');
  perform pg_temp.certify_now (array[v_b1a_f, v_b1a_r]);
  v_b1a_cp := pg_temp.latest_valid_cp (v_b1a_r);

  declare
    v_w3_f bigint;
    v_w3_r bigint;
  begin
    perform pg_temp.pin_time ('2026-11-15 12:00:00+00');
    v_w3_f := pg_temp.waste_doc (v_b1a_f, '2026-11-15T09:00:00Z', 5, 'spoilage');
    v_w3_r := pg_temp.waste_doc (v_b1a_r, '2026-11-15T09:00:00Z', 5, 'spoilage');

    perform pg_temp.pin_time ('2026-11-16 12:00:00+00');
    perform pg_temp.count_item (v_b1a_f, '2026-11-16 09:00:00+00', 0);
    perform pg_temp.count_item (v_b1a_r, '2026-11-16 09:00:00+00', 0);

    perform pg_temp.pin_time ('2026-11-17 12:00:00+00');
    perform app.replay_probe_arm (true, 'forced_full');
    perform pg_temp.waste_doc (v_b1a_f, null, null, null, v_w3_f);
    perform app.replay_probe_clear ();

    delete from app.replay_read_probe;
    perform app.replay_probe_arm (true, 'none');
    perform pg_temp.waste_doc (v_b1a_r, null, null, null, v_w3_r);
    perform app.replay_probe_clear ();
    select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint
    into v_b1a_res_cp from app.replay_read_probe p order by p.id desc limit 1;
  end;

  select jsonb_build_array(
    v_b1a_res_cp = v_b1a_cp,
    (select on_hand_qty from app.item_balances where item_id = v_b1a_r),
    (select on_hand_value from app.item_balances where item_id = v_b1a_r),
    pg_temp.snapshot_state (array[v_b1a_r]) = pg_temp.snapshot_state (array[v_b1a_f])
  ) into v_b1a_mid_res;

  perform pg_temp.pin_time ('2026-11-18 12:00:00+00');
  perform pg_temp.buy (v_b1a_f, '2026-11-18 09:00:00+00', 5, 100);
  perform pg_temp.buy (v_b1a_r, '2026-11-18 09:00:00+00', 5, 100);

  select jsonb_build_array(
    (select on_hand_qty from app.item_balances where item_id = v_b1a_r),
    (select on_hand_value from app.item_balances where item_id = v_b1a_r),
    pg_temp.snapshot_state (array[v_b1a_r]) = pg_temp.snapshot_state (array[v_b1a_f])
  ) into v_b1a_fin_res;

  insert into t_fix1_repro values ('1b_c4_legal', jsonb_build_object(
    'mid', v_b1a_mid_res, 'fin', v_b1a_fin_res
  ));

  -- --------------------------------------------------------------------------
  -- 1c. B1a walked-inflow + closed unwind equivalence: R0 (+10) covers D1+D2,
  --     then O0 restored -> full and resumed match on open deficits and next buy.
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b1a_uw_f, 'B1a uw full', 10);
  perform pg_temp.mk_item (v_b1a_uw_r, 'B1a uw res', 10);
  perform pg_temp.map_pos_item ('pos-8d-b1a-uw-f', v_b1a_uw_f);
  perform pg_temp.map_pos_item ('pos-8d-b1a-uw-r', v_b1a_uw_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_b1a_uw_f, '2026-10-01 08:00:00+00', 15, 10);
  perform pg_temp.open_item (v_b1a_uw_r, '2026-10-01 08:00:00+00', 15, 10);
  perform pg_temp.post_pos_order ('ord-8d-b1a-uw-f', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b1a-uw-f', 10);
  perform pg_temp.post_pos_order ('ord-8d-b1a-uw-r', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b1a-uw-r', 10);
  perform pg_temp.waste_doc (v_b1a_uw_f, '2026-10-01T09:00:00Z', 10, 'spoilage');
  perform pg_temp.waste_doc (v_b1a_uw_r, '2026-10-01T09:00:00Z', 10, 'spoilage');
  perform pg_temp.waste_doc (v_b1a_uw_f, '2026-10-01T10:00:00Z', 5, 'spoilage');
  perform pg_temp.waste_doc (v_b1a_uw_r, '2026-10-01T10:00:00Z', 5, 'spoilage');
  perform pg_temp.certify_now (array[v_b1a_uw_f, v_b1a_uw_r]);

  perform pg_temp.pin_time ('2026-11-15 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-b1a-uw-f', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b1a-uw-f', 10, 'canceled');
  perform pg_temp.post_pos_order ('ord-8d-b1a-uw-r', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b1a-uw-r', 10, 'canceled');
  perform pg_temp.decide_order ('ord-8d-b1a-uw-f', 'not_made');
  perform pg_temp.decide_order ('ord-8d-b1a-uw-r', 'not_made');

  perform pg_temp.pin_time ('2026-11-17 12:00:00+00');
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.post_pos_order ('ord-8d-b1a-uw-f', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b1a-uw-f', 10, 'complete');
  perform app.replay_probe_clear ();

  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.post_pos_order ('ord-8d-b1a-uw-r', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b1a-uw-r', 10, 'complete');
  perform app.replay_probe_clear ();

  select jsonb_build_array(
    (select on_hand_qty from app.item_balances where item_id = v_b1a_uw_r),
    (select has_uncovered_deficit from app.item_balances where item_id = v_b1a_uw_r),
    (select coalesce(sum(qty_uncovered), 0) from app.provisional_deficits where item_id = v_b1a_uw_r and qty_uncovered > 0),
    (select coalesce(sum(qty_uncovered), 0) from app.open_deficit_queue where item_id = v_b1a_uw_r),
    pg_temp.snapshot_state (array[v_b1a_uw_r]) = pg_temp.snapshot_state (array[v_b1a_uw_f])
  ) into v_b1a_uw_mid_res;

  perform pg_temp.pin_time ('2026-11-18 12:00:00+00');
  perform pg_temp.buy (v_b1a_uw_f, '2026-11-18 09:00:00+00', 10, 200);
  perform pg_temp.buy (v_b1a_uw_r, '2026-11-18 09:00:00+00', 10, 200);

  select jsonb_build_array(
    (select on_hand_qty from app.item_balances where item_id = v_b1a_uw_r),
    (select on_hand_value from app.item_balances where item_id = v_b1a_uw_r),
    pg_temp.snapshot_state (array[v_b1a_uw_r]) = pg_temp.snapshot_state (array[v_b1a_uw_f])
  ) into v_b1a_uw_fin_res;

  insert into t_fix1_repro values ('1c_unwind_equiv', jsonb_build_object(
    'mid', v_b1a_uw_mid_res, 'fin', v_b1a_uw_fin_res
  ));

  -- --------------------------------------------------------------------------
  -- 2. B1b: count anchor negative qty is rejected; count with qty=0 cannot open deficit
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b1b_f, 'B1b full', 10);
  perform pg_temp.mk_item (v_b1b_r, 'B1b res', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_b1b_f, '2026-10-01 08:00:00+00', 5, 10);
  perform pg_temp.open_item (v_b1b_r, '2026-10-01 08:00:00+00', 5, 10);
  begin
    perform app.record_count (jsonb_build_object(
      'request_id', gen_random_uuid (),
      'frequency', 'daily',
      'counted_at', '2026-10-01T09:00:00Z',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', v_b1b_r, 'counted_qty', '-5', 'expected_base_unit', 'kg'
      ))
    ));
  exception
    when others then
      v_b1b_neg_err := sqlstate || ':' || sqlerrm;
  end;
  perform pg_temp.count_item (v_b1b_f, '2026-10-01 09:00:00+00', 0);
  perform pg_temp.count_item (v_b1b_r, '2026-10-01 09:00:00+00', 0);
  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform pg_temp.buy (v_b1b_f, '2026-10-02 09:00:00+00', 5, 100);
  perform pg_temp.buy (v_b1b_r, '2026-10-02 09:00:00+00', 5, 100);
  perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
  perform pg_temp.buy (v_b1b_f, '2026-10-04 09:00:00+00', 5, 150);
  perform pg_temp.buy (v_b1b_r, '2026-10-04 09:00:00+00', 5, 150);

  insert into t_fix1_repro values ('2_b1b', jsonb_build_object(
    'neg_err', v_b1b_neg_err,
    'queue_cnt', (select count(*) from app.open_deficit_queue where item_id = v_b1b_r),
    'res_bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b1b_r),
    'full_bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b1b_f)
  ));

  -- --------------------------------------------------------------------------
  -- 3. B3a / C3: set_item_opening_price after W1 certified with cost_known=false
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b3a_f, 'B3a full', 10);
  perform pg_temp.mk_item (v_b3a_r, 'B3a res', 10);
  select id into strict v_op_f from app.item_opening_prices where item_id = v_b3a_f and superseded_change_id is null;
  select id into strict v_op_r from app.item_opening_prices where item_id = v_b3a_r and superseded_change_id is null;

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.waste_doc (v_b3a_f, '2026-10-01T09:00:00Z', 5, 'spoilage');
  perform pg_temp.waste_doc (v_b3a_r, '2026-10-01T09:00:00Z', 5, 'spoilage');
  perform pg_temp.certify_now (array[v_b3a_f, v_b3a_r]);
  v_b3a_cp := pg_temp.latest_valid_cp (v_b3a_r);

  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform app.set_item_opening_price (gen_random_uuid (), v_b3a_f, 20, null, v_op_f, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), v_b3a_r, 20, null, v_op_r, 'kg|seafood||');

  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.waste_doc (v_b3a_f, '2026-10-03T09:00:00Z', 2, 'spoilage');
  perform app.replay_probe_clear ();

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.waste_doc (v_b3a_r, '2026-10-03T09:00:00Z', 2, 'spoilage');
  perform app.replay_probe_clear ();
  select (p.selected_cuts -> 0 ->> 'checkpoint_id')::bigint
  into v_b3a_res_cp from app.replay_read_probe p order by p.id desc limit 1;

  insert into t_fix1_repro values ('3_b3a', jsonb_build_object(
    'cp_valid', pg_temp.cp_is_valid (v_b3a_cp),
    'resumed_cp', v_b3a_res_cp = v_b3a_cp,
    'seed_r', (select unit_cost from app.item_provisional_seeds where item_id = v_b3a_r),
    'res_bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b3a_r),
    'full_bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b3a_f),
    'equiv', pg_temp.snapshot_state (array[v_b3a_r]) = pg_temp.snapshot_state (array[v_b3a_f])
  ));

  -- 3b. Opening price change BEFORE any provisional seed exists uses new price on both full & resumed.
  declare
    v_b3b_f uuid := '8d000000-0000-4000-8000-000000100311';
    v_b3b_r uuid := '8d000000-0000-4000-8000-000000100312';
    v_op3b_f uuid;
    v_op3b_r uuid;
  begin
    perform pg_temp.mk_item (v_b3b_f, 'B3b full', 10);
    perform pg_temp.mk_item (v_b3b_r, 'B3b res', 10);
    select id into strict v_op3b_f from app.item_opening_prices where item_id = v_b3b_f and superseded_change_id is null;
    select id into strict v_op3b_r from app.item_opening_prices where item_id = v_b3b_r and superseded_change_id is null;
    perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
    perform app.set_item_opening_price (gen_random_uuid (), v_b3b_f, 20, null, v_op3b_f, 'kg|seafood||');
    perform app.set_item_opening_price (gen_random_uuid (), v_b3b_r, 20, null, v_op3b_r, 'kg|seafood||');
    perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
    perform app.replay_probe_arm (true, 'forced_full');
    perform pg_temp.waste_doc (v_b3b_f, '2026-10-03T09:00:00Z', 5, 'spoilage');
    perform app.replay_probe_clear ();
    perform app.replay_probe_arm (true, 'none');
    perform pg_temp.waste_doc (v_b3b_r, '2026-10-03T09:00:00Z', 5, 'spoilage');
    perform app.replay_probe_clear ();
    insert into t_fix1_repro values ('3b_b3a_preseed', jsonb_build_object(
      'seed_r', (select unit_cost from app.item_provisional_seeds where item_id = v_b3b_r),
      'res_bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b3b_r),
      'full_bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b3b_f),
      'equiv', pg_temp.snapshot_state (array[v_b3b_r]) = pg_temp.snapshot_state (array[v_b3b_f])
    ));
  end;

  -- --------------------------------------------------------------------------
  -- 4a. B4 / C5 count-anchor path + check order-engine piece source_kind
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b4a_f, 'B4a full', 10);
  perform pg_temp.mk_item (v_b4a_r, 'B4a res', 10);
  perform pg_temp.map_pos_item ('pos-8d-b4a-f', v_b4a_f);
  perform pg_temp.map_pos_item ('pos-8d-b4a-r', v_b4a_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_b4a_f, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.open_item (v_b4a_r, '2026-10-01 08:00:00+00', 1, 10);
  perform pg_temp.post_pos_order ('ord-8d-b4a-f', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4a-f', 12);
  perform pg_temp.post_pos_order ('ord-8d-b4a-r', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4a-r', 12);

  select k.source_kind into v_b4a_src_kind
  from app.stock_movements sm
  join app.accounting_piece_keys k on k.movement_id = sm.id
  where sm.item_id = v_b4a_r and sm.movement_type = 'sale' and sm.is_provisional
  limit 1;

  -- Day 35 (O1 closed): partial return R1 of 4 kg (12 -> 8; D1 11 -> 7).
  perform pg_temp.pin_time ('2026-11-05 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-b4a-f', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4a-f', 8);
  perform pg_temp.post_pos_order ('ord-8d-b4a-r', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4a-r', 8);
  perform pg_temp.certify_now (array[v_b4a_f, v_b4a_r]);

  -- Day 36: reclassify O1 cogs -> waste/prepared_waste.
  perform pg_temp.pin_time ('2026-11-06 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-b4a-f', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4a-f', 8, 'canceled');
  perform pg_temp.post_pos_order ('ord-8d-b4a-r', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4a-r', 8, 'canceled');
  perform pg_temp.decide_order ('ord-8d-b4a-f', 'made');
  perform pg_temp.decide_order ('ord-8d-b4a-r', 'made');
  perform pg_temp.certify_now (array[v_b4a_f, v_b4a_r]);

  -- Day 68 (R1 & RC now frozen): buy 1@20 -> covers 1 of D1, sets avg=20, D1=6/60 open!
  perform pg_temp.pin_time ('2026-12-08 12:00:00+00');
  perform pg_temp.buy (v_b4a_f, '2026-12-08 09:00:00+00', 1, 20);
  perform pg_temp.buy (v_b4a_r, '2026-12-08 09:00:00+00', 1, 20);
  perform pg_temp.certify_now (array[v_b4a_f, v_b4a_r]);
  v_b4a_cp := pg_temp.latest_valid_cp (v_b4a_r);

  -- Day 70: count actual=0 -> +6/+120 @ avg 20 covers D1 (6/60) -> +60 cover recognition on O1!
  perform pg_temp.pin_time ('2026-12-10 12:00:00+00');
  perform pg_temp.count_item (v_b4a_f, '2026-12-10 09:00:00+00', 0);
  perform pg_temp.count_item (v_b4a_r, '2026-12-10 09:00:00+00', 0);

  -- Day 71: full return R2 of remaining 8 kg of O1 (not_made) -> basis includes +60 cover!
  perform pg_temp.pin_time ('2026-12-11 12:00:00+00');
  perform pg_temp.decide_order ('ord-8d-b4a-f', 'not_made');
  perform pg_temp.decide_order ('ord-8d-b4a-r', 'not_made');

  -- Day 72: backdate purchase +6@10 at Day 69 -> covers D1 at A=0, shrinking Day 70 count to 0!
  perform pg_temp.pin_time ('2026-12-12 12:00:00+00');
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_b4a_f, '2026-12-09 09:00:00+00', 6, 60);
  perform app.replay_probe_clear ();

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_b4a_r, '2026-12-09 09:00:00+00', 6, 60);
  perform app.replay_probe_clear ();

  insert into t_fix1_repro values ('4a_anchor', jsonb_build_object(
    'src_kind', v_b4a_src_kind,
    'rec_res', (select coalesce(sum(amount), 0) from app.recognized_class_amounts where source_kind = 'order' and source_id = 'ord-8d-b4a-r'),
    'rec_full', (select coalesce(sum(amount), 0) from app.recognized_class_amounts where source_kind = 'order' and source_id = 'ord-8d-b4a-f'),
    'r2_res', (select effective_receipt_credit from app.dependent_operation_heads where source_kind = 'order' and source_id = 'ord-8d-b4a-r' and operation_kind = 'return' and cancelled_at is null order by id desc limit 1),
    'r2_full', (select effective_receipt_credit from app.dependent_operation_heads where source_kind = 'order' and source_id = 'ord-8d-b4a-f' and operation_kind = 'return' and cancelled_at is null order by id desc limit 1)
  ));

  -- --------------------------------------------------------------------------
  -- 4b. B4 / C5 unwound covering closed receipt path (in-window O_other return
  --     unwound by time-move -> unwind_source_effects actually runs!)
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b4b_f, 'B4b full', 10);
  perform pg_temp.mk_item (v_b4b_r, 'B4b res', 10);
  perform pg_temp.map_pos_item ('pos-8d-b4b-f', v_b4b_f);
  perform pg_temp.map_pos_item ('pos-8d-b4b-r', v_b4b_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_b4b_f, '2026-10-01 08:00:00+00', 7, 20);
  perform pg_temp.open_item (v_b4b_r, '2026-10-01 08:00:00+00', 7, 20);
  perform pg_temp.post_pos_order ('ord-8d-b4b-oth-f', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b4b-f', 7);
  perform pg_temp.post_pos_order ('ord-8d-b4b-oth-r', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b4b-r', 7);
  perform pg_temp.buy (v_b4b_f, '2026-10-01 08:45:00+00', 1, 10);
  perform pg_temp.buy (v_b4b_r, '2026-10-01 08:45:00+00', 1, 10);
  perform pg_temp.post_pos_order ('ord-8d-b4b-o1-f', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4b-f', 11);
  perform pg_temp.post_pos_order ('ord-8d-b4b-o1-r', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4b-r', 11);

  -- Day 2 (still in-window): O1 reclassifies cogs -> prepared_waste AND partially returns 4 kg (11 -> 7; D1 10 -> 6).
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.return_after_window ('ord-8d-b4b-o1-f', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4b-f', 7);
  perform pg_temp.post_pos_order ('ord-8d-b4b-o1-f', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4b-f', 7, 'canceled');
  perform pg_temp.return_after_window ('ord-8d-b4b-o1-r', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4b-r', 7);
  perform pg_temp.post_pos_order ('ord-8d-b4b-o1-r', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b4b-r', 7, 'canceled');
  perform pg_temp.decide_order ('ord-8d-b4b-o1-f', 'made');
  perform pg_temp.decide_order ('ord-8d-b4b-o1-r', 'made');
  perform pg_temp.certify_now (array[v_b4b_f, v_b4b_r]);
  v_b4b_cp := pg_temp.latest_valid_cp (v_b4b_r);

  -- Day 10 (still in-window): O_other reclassifies + partially returns 6 kg (7 -> 1) -> R_other (+6/+120) covers D1 (6/60) -> +60 cover on O1!
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  perform pg_temp.return_after_window ('ord-8d-b4b-oth-f', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b4b-f', 1);
  perform pg_temp.post_pos_order ('ord-8d-b4b-oth-f', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b4b-f', 1, 'canceled');
  perform pg_temp.return_after_window ('ord-8d-b4b-oth-r', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b4b-r', 1);
  perform pg_temp.post_pos_order ('ord-8d-b4b-oth-r', 'shift-8d-d2', '2026-10-01 08:30:00+00', 'pos-8d-b4b-r', 1, 'canceled');
  perform pg_temp.decide_order ('ord-8d-b4b-oth-f', 'made');
  perform pg_temp.decide_order ('ord-8d-b4b-oth-r', 'made');

  -- Day 11: O1 full return R2 (not_made) -> basis 130 (70 + 60 cover), credits 130!
  perform pg_temp.pin_time ('2026-10-11 12:00:00+00');
  perform pg_temp.decide_order ('ord-8d-b4b-o1-f', 'not_made');
  perform pg_temp.decide_order ('ord-8d-b4b-o1-r', 'not_made');

  -- Day 12 (still in-window!): time-move O_other by 1 minute (back to complete qty 7) -> unwind_source_effects UNWINDS R_other!
  perform pg_temp.pin_time ('2026-10-12 12:00:00+00');
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.post_pos_order ('ord-8d-b4b-oth-f', 'shift-8d-d2', '2026-10-01 08:31:00+00', 'pos-8d-b4b-f', 7, 'complete');
  perform app.replay_probe_clear ();

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.post_pos_order ('ord-8d-b4b-oth-r', 'shift-8d-d2', '2026-10-01 08:31:00+00', 'pos-8d-b4b-r', 7, 'complete');
  perform app.replay_probe_clear ();

  insert into t_fix1_repro values ('4b_unwound_receipt', jsonb_build_object(
    'r_other_cancelled', (select count(*) from app.dependent_operation_heads where source_kind = 'order' and source_id = 'ord-8d-b4b-oth-r' and operation_kind = 'return' and cancelled_at is not null),
    'rec_res', (select coalesce(sum(amount), 0) from app.recognized_class_amounts where source_kind = 'order' and source_id = 'ord-8d-b4b-o1-r'),
    'rec_full', (select coalesce(sum(amount), 0) from app.recognized_class_amounts where source_kind = 'order' and source_id = 'ord-8d-b4b-o1-f'),
    'r2_res', (select effective_receipt_credit from app.dependent_operation_heads where source_kind = 'order' and source_id = 'ord-8d-b4b-o1-r' and operation_kind = 'return' and cancelled_at is null order by id desc limit 1),
    'r2_full', (select effective_receipt_credit from app.dependent_operation_heads where source_kind = 'order' and source_id = 'ord-8d-b4b-o1-f' and operation_kind = 'return' and cancelled_at is null order by id desc limit 1),
    'bal_res', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b4b_r),
    'bal_full', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = v_b4b_f)
  ));

  -- --------------------------------------------------------------------------
  -- 5c. post_closed_backdated_batch called without an open run when replay posts a carrier
  -- --------------------------------------------------------------------------
  perform pg_temp.mk_item (v_b2c_i, 'B2c closed batch', 10);
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.waste_doc (v_b2c_i, '2026-10-01T09:00:00Z', 5, 'spoilage');
  perform pg_temp.pin_time ('2026-11-15 12:00:00+00');
  begin
    perform app.post_closed_backdated_batch (
      gen_random_uuid (),
      jsonb_build_array(jsonb_build_object(
        'item_id', v_b2c_i,
        'movement_type', 'purchase',
        'occurred_at', '2026-10-02T09:00:00Z',
        'quantity', 5,
        'unit_cost', 15,
        'total_cost', 75,
        'is_input_total', true
      ))
    );
  exception
    when others then
      v_b2c_err := sqlstate || ':' || sqlerrm;
  end;
  insert into t_fix1_repro values ('5c_closed_batch', to_jsonb(v_b2c_err));

  -- --------------------------------------------------------------------------
  -- 5a. Negative test: validate_accounting_posting rejects corrupted reversal
  --     (both newly posted reversal and existing reversal whose target gets CA).
  -- --------------------------------------------------------------------------
  declare
    v_5a_item uuid := '8d000000-0000-4000-8000-000000100511';
    v_5a_doc bigint;
    v_5a_rev_id bigint;
    v_5a_tgt_id bigint;
    v_5a_run_id bigint;
    v_5a_err1 text := 'no_error';
    v_5a_err2 text := 'no_error';
  begin
    perform pg_temp.mk_item (v_5a_item, 'B2a rev check', 10);
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.open_item (v_5a_item, '2026-10-01 08:00:00+00', 10, 10);
    v_5a_doc := pg_temp.waste_doc (v_5a_item, '2026-10-01T09:00:00Z', 4, 'spoilage');
    perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
    perform pg_temp.waste_doc (v_5a_item, null, null, null, v_5a_doc);

    select sm.id, sm.reverses_movement_id, sm.accounting_run_id
    into strict v_5a_rev_id, v_5a_tgt_id, v_5a_run_id
    from app.stock_movements sm
    where sm.item_id = v_5a_item and sm.reverses_movement_id is not null;

    -- Case A: corrupt newly posted reversal total_cost (+0.01) & its split so split check passes
    -- while target + rev + CAs <> 0. The setup runs outside the guarded block, inside a frame
    -- that rolls it back; only the validation call is guarded, and only 23514 is caught.
    begin
      alter table app.stock_movements disable trigger user;
      alter table app.reversal_settlement_splits disable trigger user;
      update app.stock_movements set total_cost = total_cost + 0.01 where id = v_5a_rev_id;
      update app.reversal_settlement_splits set amount = amount + 0.01 where reversal_movement_id = v_5a_rev_id;
      alter table app.reversal_settlement_splits enable trigger user;
      alter table app.stock_movements enable trigger user;

      begin
        perform app.validate_accounting_posting (v_5a_run_id);
        v_5a_err1 := 'no_error';
      exception
        when sqlstate '23514' then
          v_5a_err1 := sqlstate || ':' || sqlerrm;
      end;
      raise exception 'frame_done' using errcode = 'P0001';
    exception
      when sqlstate 'P0001' then
        if sqlerrm <> 'frame_done' then
          raise;
        end if;
    end;

    -- Case B: insert a rogue cost_adjustment on the already-reversed target in a new run
    -- without offsetting the reversal -> validate_accounting_posting(v_run2) must reject!
    declare
      v_run2 bigint;
    begin
      begin
        insert into app.accounting_runs (cause_id, entry_point, t_change, window_start)
        values (gen_random_uuid (), 'test_5a_ca', '2026-10-02 12:00:00+00', '2026-09-01 00:00:00+00')
        returning id into v_run2;

        insert into app.stock_movements (
          batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
          is_provisional, adjusts_movement_id, accounting_run_id
        ) values (
          gen_random_uuid (), v_5a_item, 'cost_adjustment', '2026-10-01 09:00:00+00',
          0, 0, -0.05, false, v_5a_tgt_id, v_run2
        );

        begin
          perform app.validate_accounting_posting (v_run2);
          v_5a_err2 := 'no_error';
        exception
          when sqlstate '23514' then
            v_5a_err2 := sqlstate || ':' || sqlerrm;
        end;
        raise exception 'frame_done' using errcode = 'P0001';
      exception
        when sqlstate 'P0001' then
          if sqlerrm <> 'frame_done' then
            raise;
          end if;
      end;
    end;

    insert into t_fix1_repro values ('5a_rev_neg', jsonb_build_array(
      v_5a_err1 = '23514:reversal does not cancel its target movement and cost adjustments',
      v_5a_err2 = '23514:reversal does not cancel its target movement and cost adjustments'
    ));
  end;

  -- --------------------------------------------------------------------------
  -- 5b. Negative test: standalone full-walk replay_execute detects balance drift.
  -- --------------------------------------------------------------------------
  declare
    v_5b_item uuid := '8d000000-0000-4000-8000-000000100521';
    v_5b_err text := 'no_error';
  begin
    perform pg_temp.mk_item (v_5b_item, 'B2b bal check', 10);
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.open_item (v_5b_item, '2026-10-01 08:00:00+00', 10, 10);

    begin
      create or replace function pg_temp.corrupt_5b_balance () returns trigger language plpgsql as $trg$
      begin
        if new.item_id = '8d000000-0000-4000-8000-000000100521'::uuid then
          new.on_hand_value := new.on_hand_value + 0.01;
        end if;
        return new;
      end;
      $trg$;

      create trigger trg_test_corrupt_5b_balance
        before update on app.item_balances
        for each row execute function pg_temp.corrupt_5b_balance ();

      perform app.replay_probe_arm (true, 'forced_full');
      perform app.replay_execute (array[v_5b_item], '[]'::jsonb, gen_random_uuid (), true);
      raise exception 'expected_recompute_failure' using errcode = 'P0002';
    exception
      when sqlstate '22023' then
        v_5b_err := sqlstate || ':' || sqlerrm;
    end;
    perform app.replay_probe_clear ();

    insert into t_fix1_repro values ('5b_bal_neg', to_jsonb(v_5b_err like '22023:%'));
  end;

  -- --------------------------------------------------------------------------
  -- 6. Checkpoint digest: path-independence across certify_cut_before, full walk,
  --    resumed walk, and non-reuse when stored digest is tampered.
  -- --------------------------------------------------------------------------
  declare
    v_6_item uuid := '8d000000-0000-4000-8000-000000100601';
    v_cp_before bigint;
    v_cp_full bigint;
    v_cp_res bigint;
    v_cp_tamper bigint;
    v_d_before text;
    v_d_full text;
    v_d_res text;
    v_d_tamper text;
    v_tamper_new boolean := false;
  begin
    perform pg_temp.mk_item (v_6_item, 'B5 digest', 10);
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.open_item (v_6_item, '2026-10-01 08:00:00+00', 3, 10);
    perform pg_temp.waste_doc (v_6_item, '2026-10-01T09:00:00Z', 8, 'spoilage');

    -- Certify via replay_certify_cut_before
    perform app.replay_certify_cut_before (array[v_6_item], '2026-10-02 00:00:00+00'::timestamptz);
    select cp.id, cp.digest into strict v_cp_before, v_d_before
    from app.replay_checkpoints cp where cp.id = pg_temp.latest_valid_cp (v_6_item);

    -- Re-certify via forced_full replay_execute -> must match digest and reuse checkpoint_id!
    perform app.replay_probe_arm (true, 'forced_full');
    perform app.replay_execute (array[v_6_item], '[]'::jsonb, gen_random_uuid (), true);
    perform app.replay_probe_clear ();
    select cp.id, cp.digest into strict v_cp_full, v_d_full
    from app.replay_checkpoints cp where cp.id = pg_temp.latest_valid_cp (v_6_item);

    -- Re-certify via resumed replay_execute -> must match digest and reuse checkpoint_id!
    perform app.replay_probe_arm (true, 'none');
    perform app.replay_execute (array[v_6_item], '[]'::jsonb, gen_random_uuid (), true);
    perform app.replay_probe_clear ();
    select cp.id, cp.digest into strict v_cp_res, v_d_res
    from app.replay_checkpoints cp where cp.id = pg_temp.latest_valid_cp (v_6_item);

    -- Tamper stored digest inside a rolled-back savepoint -> reuse must NOT match!
    begin
      alter table app.replay_checkpoints disable trigger user;
      update app.replay_checkpoints set digest = md5('tampered-digest') where id = v_cp_before;
      alter table app.replay_checkpoints enable trigger user;

      perform app.replay_probe_arm (true, 'forced_full');
      perform app.replay_execute (array[v_6_item], '[]'::jsonb, gen_random_uuid (), true);
      perform app.replay_probe_clear ();

      select cp.id, cp.digest into strict v_cp_tamper, v_d_tamper
      from app.replay_checkpoints cp where cp.id = pg_temp.latest_valid_cp (v_6_item);

      v_tamper_new := (v_cp_tamper <> v_cp_before) and (v_d_tamper = v_d_before) and (not pg_temp.cp_is_valid (v_cp_before));
      raise exception 'tamper_ok:%', v_tamper_new using errcode = 'P0001';
    exception
      when sqlstate 'P0001' then
        if sqlerrm like 'tamper_ok:%' then
          v_tamper_new := split_part(sqlerrm, ':', 2)::boolean;
        else
          raise;
        end if;
    end;

    insert into t_fix1_repro values ('6_digest', jsonb_build_array(
      v_cp_full = v_cp_before,
      v_cp_res = v_cp_before,
      v_d_full = v_d_before,
      v_d_res = v_d_before,
      v_tamper_new
    ));
  end;
end;
$fix1_repro$;

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '1a_neg_count'
    ),
    '"22023:counted_qty must be a finite number >= 0"'::jsonb,
    '[Fix1-1a] record_count rejects negative counted_qty'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '1b_c4_legal'
    ),
    '{"mid":[true,0.000000,0.00,true],"fin":[5.000000,100.00,true]}'::jsonb,
    '[Fix1-1b] C4 with legal counted_qty=0 resumes from CP_D2 and matches full before and after next purchase'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '1c_unwind_equiv'
    ),
    '{"mid":[-10.000000,true,10.000000,10.000000,true],"fin":[0.000000,0.00,true]}'::jsonb,
    '[Fix1-1c] unwind lost cover restores open deficits and matches full before and after next purchase'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '2_b1b'
    ),
    '{"neg_err":"22023:counted_qty must be a finite number >= 0","queue_cnt":0,"res_bal":[10.000000,250.00],"full_bal":[10.000000,250.00]}'::jsonb,
    '[Fix1-2] B1b count cannot open negative deficit through record_count'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '3_b3a'
    ),
    '{"cp_valid":true,"resumed_cp":true,"seed_r":10.000000,"res_bal":[-7.000000,-70.00],"full_bal":[-7.000000,-70.00],"equiv":true}'::jsonb,
    '[Fix1-3a] B3a set_item_opening_price after immutable provisional seed preserves full=resumed equivalence'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '3b_b3a_preseed'
    ),
    '{"seed_r":20.000000,"res_bal":[-5.000000,-100.00],"full_bal":[-5.000000,-100.00],"equiv":true}'::jsonb,
    '[Fix1-3b] set_item_opening_price before provisional seed uses updated price on full and resumed'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '4a_anchor'
    ),
    '{"src_kind":"order","rec_res":0.00,"rec_full":0.00,"r2_res":90.00,"r2_full":90.00}'::jsonb,
    '[Fix1-4a] B4/C5 count-anchor shrink reverses cover recognition for order deficit'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '4b_unwound_receipt'
    ),
    '{"r_other_cancelled":1,"rec_res":0.00,"rec_full":0.00,"r2_res":70.00,"r2_full":70.00,"bal_res":[1.000000,10.00],"bal_full":[1.000000,10.00]}'::jsonb,
    '[Fix1-4b] B4/C5 unwound closed receipt reverses cover recognition for later return'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '5a_rev_neg'
    ),
    '[true,true]'::jsonb,
    '[Fix1-5a-neg] validate_accounting_posting rejects corrupted reversal and un-offset target CA'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '5b_bal_neg'
    ),
    'true'::jsonb,
    '[Fix1-5b-neg] standalone full-walk replay_execute detects balance corruption'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '5c_closed_batch'
    ),
    '"ok"'::jsonb,
    '[Fix1-5c] post_closed_backdated_batch without open run does not raise false 23514'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_repro
      where
        k = '6_digest'
    ),
    '[true,true,true,true,true]'::jsonb,
    '[Fix1-6-digest] canonical checkpoint digest is path-independent and compared on reuse'
  );

select
  is (
    (
      select
        jsonb_build_array(
          not has_function_privilege(
            'public',
            'app.replay_checkpoint_digest(uuid,timestamptz,bigint,bigint,numeric,numeric,numeric,boolean,boolean)',
            'execute'
          ),
          not has_function_privilege(
            'anon',
            'app.replay_checkpoint_digest(uuid,timestamptz,bigint,bigint,numeric,numeric,numeric,boolean,boolean)',
            'execute'
          ),
          not has_function_privilege(
            'authenticated',
            'app.replay_checkpoint_digest(uuid,timestamptz,bigint,bigint,numeric,numeric,numeric,boolean,boolean)',
            'execute'
          ),
          not has_function_privilege(
            'service_role',
            'app.replay_checkpoint_digest(uuid,timestamptz,bigint,bigint,numeric,numeric,numeric,boolean,boolean)',
            'execute'
          ),
          case
            when exists (
              select
                1
              from
                pg_roles
              where
                rolname = 'backup_reader'
            ) then not has_function_privilege(
              'backup_reader',
              'app.replay_checkpoint_digest(uuid,timestamptz,bigint,bigint,numeric,numeric,numeric,boolean,boolean)',
              'execute'
            )
            else true
          end,
          (
            select
              'search_path=""' = any (p.proconfig)
            from
              pg_proc p
            where
              p.oid = to_regprocedure(
                'app.replay_checkpoint_digest(uuid,timestamptz,bigint,bigint,numeric,numeric,numeric,boolean,boolean)'
              )
          )
        )
    ),
    '[true,true,true,true,true,true]'::jsonb,
    '[Fix1-6-grants] replay_checkpoint_digest revokes EXECUTE from public/anon/authenticated/service_role/backup_reader and pins search_path'
  );

-- ============================================================================
-- GROUP 11: Item 7d (Comparator Self-Test), 7e (40-Seed Differential), 7f (L5/B3b)
-- ============================================================================
create temp table t_fix1_g11 (k text primary key, val jsonb);

-- 7d: Prove pg_temp.snapshot_state detects single-field mutations in EVERY group.
do $g11_7d$
declare
  v_item uuid := '8d000000-0000-4000-8000-000000110701';
  v_doc bigint;
  v_base jsonb;
  v_mut jsonb;
  v_ok boolean;
  v_res jsonb := '{}'::jsonb;
  v_id bigint;
  v_uuid uuid;
  v_swap_a bigint;
  v_swap_b bigint;
  v_swap_x bigint;
  v_swap_y bigint;
begin
  perform pg_temp.mk_item (v_item, '7d oracle self-test', 10);
  perform pg_temp.map_pos_item ('pos-8d-7d', v_item);

  -- Build state covering all 16 tables + equations.
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_item, '2026-10-01 08:00:00+00', 2, 10);
  v_doc := pg_temp.waste_doc (v_item, '2026-10-01T09:00:00Z', 6, 'spoilage'); -- opens deficit 4/40
  perform pg_temp.certify_now (array[v_item]); -- CP1 with open deficit 4/40
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.buy (v_item, '2026-10-02 09:00:00+00', 2, 40); -- settles 2 of 4 (settlements, effects, events, deltas, invalidates CP1!)

  -- Order posted + canceled not_made -> reversal_settlement_splits + recognized_classes + recognized_contribution.
  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-7d-rev', 'shift-8d-d2', '2026-10-03 09:00:00+00', 'pos-8d-7d', 2);
  perform pg_temp.post_pos_order ('ord-8d-7d-rev', 'shift-8d-d2', '2026-10-03 09:00:00+00', 'pos-8d-7d', 2, 'canceled');
  perform pg_temp.decide_order ('ord-8d-7d-rev', 'not_made');

  -- Order posted + canceled made -> dependent_operation_heads + class_amounts + source_classification_intervals.
  perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
  perform pg_temp.post_pos_order ('ord-8d-7d-rc', 'shift-8d-d2', '2026-10-04 09:00:00+00', 'pos-8d-7d', 3);
  perform pg_temp.post_pos_order ('ord-8d-7d-rc', 'shift-8d-d2', '2026-10-04 09:00:00+00', 'pos-8d-7d', 3, 'canceled');
  perform pg_temp.decide_order ('ord-8d-7d-rc', 'made');

  -- Count + backdated buy -> stock_count_postings + stock_count_derivations.
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.count_item (v_item, '2026-10-05 09:00:00+00', 0);
  perform pg_temp.pin_time ('2026-10-06 12:00:00+00');
  perform pg_temp.buy (v_item, '2026-10-04 15:00:00+00', 1, 15);
  -- A second backdated buy re-derives the count line again: the derivation chain (predecessor link) the swap below uses.
  perform pg_temp.buy (v_item, '2026-10-04 16:00:00+00', 1, 15);
  -- Re-open a fresh deficit so open_deficit_queue + provisional_deficits + CP deficits are populated!
  perform pg_temp.waste_doc (v_item, '2026-10-06T09:00:00Z', 3, 'spoilage');
  perform pg_temp.certify_now (array[v_item]);

  -- Ensure a movement_attributions row exists for v_item (for unshifted waste).
  if not exists (
    select 1 from app.movement_attributions ma
    join app.stock_movements sm on sm.id = ma.movement_id
    where sm.item_id = v_item
  ) then
    select sm.id into strict v_id from app.stock_movements sm where sm.item_id = v_item order by sm.id limit 1;
    insert into app.movement_attributions (movement_id, shift_id) values (v_id, 'shift-8d-d2');
  end if;

  v_base := pg_temp.snapshot_state (array[v_item]);

  -- 1. balances
  begin
    update app.item_balances set on_hand_value = on_hand_value + 0.01 where item_id = v_item;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'balances') <> (v_base -> 'balances')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('balances', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 2. provisional_deficits
  begin
    update app.provisional_deficits set qty_uncovered = qty_uncovered + 1
    where movement_id = (select movement_id from app.provisional_deficits where item_id = v_item order by movement_id limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'provisional_deficits') <> (v_base -> 'provisional_deficits')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('provisional_deficits', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 3. open_deficit_queue
  begin
    update app.open_deficit_queue set value_uncovered = value_uncovered + 0.01
    where piece_id = (select piece_id from app.open_deficit_queue where item_id = v_item order by piece_id limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'open_deficit_queue') <> (v_base -> 'open_deficit_queue')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('open_deficit_queue', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 4. stock_movements
  begin
    alter table app.stock_movements disable trigger user;
    update app.stock_movements set total_cost = total_cost + 0.01
    where id = (select id from app.stock_movements where item_id = v_item order by id limit 1);
    alter table app.stock_movements enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'stock_movements') <> (v_base -> 'stock_movements')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('stock_movements', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 5. settlements
  begin
    update app.deficit_settlements set inflow_value = inflow_value + 0.01
    where id = (select id from app.deficit_settlements where item_id = v_item order by id limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'settlements') <> (v_base -> 'settlements')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('settlements', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 6. events
  begin
    alter table app.deficit_settlement_events disable trigger user;
    update app.deficit_settlement_events set delta_b_total = delta_b_total + 0.01
    where id = (select ev.id from app.deficit_settlement_events ev join app.deficit_settlements ds on ds.id = ev.settlement_id where ds.item_id = v_item order by ev.id limit 1);
    alter table app.deficit_settlement_events enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'events') <> (v_base -> 'events')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('events', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 7. movement_heads
  begin
    update app.movement_value_heads set base_adjustment_total = base_adjustment_total + 0.01
    where piece_id = (select piece_id from app.movement_value_heads where item_id = v_item order by piece_id limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'movement_heads') <> (v_base -> 'movement_heads')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('movement_heads', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 8. dependent_heads
  begin
    alter table app.dependent_operation_heads disable trigger user;
    update app.dependent_operation_heads set reclass_value = coalesce(reclass_value, 0) + 0.01
    where id = (select id from app.dependent_operation_heads where item_id = v_item order by id limit 1);
    alter table app.dependent_operation_heads enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'dependent_heads') <> (v_base -> 'dependent_heads')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('dependent_heads', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 9. reversal_splits
  begin
    alter table app.reversal_settlement_splits disable trigger user;
    update app.reversal_settlement_splits set amount = amount + 0.01
    where (reversal_movement_id, line_no) = (
      select rs.reversal_movement_id, rs.line_no
      from app.reversal_settlement_splits rs
      join app.stock_movements sm on sm.id = rs.reversal_movement_id
      where sm.item_id = v_item order by rs.reversal_movement_id, rs.line_no limit 1
    );
    alter table app.reversal_settlement_splits enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'reversal_splits') <> (v_base -> 'reversal_splits')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('reversal_splits', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 10. count_postings
  begin
    alter table app.stock_count_postings disable trigger user;
    update app.stock_count_postings set posting_role = case when posting_role = 'original' then 'compensation' else 'original' end
    where movement_id = (
      select scp.movement_id from app.stock_count_postings scp
      join app.stock_movements sm on sm.id = scp.movement_id
      where sm.item_id = v_item order by scp.movement_id limit 1
    );
    alter table app.stock_count_postings enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'count_postings') <> (v_base -> 'count_postings')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('count_postings', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 11. count_derivations
  begin
    alter table app.stock_count_derivations disable trigger user;
    update app.stock_count_derivations set required_value = required_value + 0.01
    where id = (
      select scd.id from app.stock_count_derivations scd
      join app.stock_count_anchors a on a.count_id = scd.count_id and a.line_no = scd.line_no
      where a.item_id = v_item order by scd.id limit 1
    );
    alter table app.stock_count_derivations enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'count_derivations') <> (v_base -> 'count_derivations')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('count_derivations', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 12. movement_attributions
  begin
    alter table app.movement_attributions disable trigger user;
    update app.movement_attributions set shift_id = 'shift-8d-d30'
    where movement_id = (
      select ma.movement_id from app.movement_attributions ma
      join app.stock_movements sm on sm.id = ma.movement_id
      where sm.item_id = v_item order by ma.movement_id limit 1
    );
    alter table app.movement_attributions enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'movement_attributions') <> (v_base -> 'movement_attributions')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('movement_attributions', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 13. classification_intervals
  begin
    alter table app.source_classification_intervals disable trigger user;
    update app.source_classification_intervals set report_class = 'tampered'
    where id = (select id from app.source_classification_intervals where item_id = v_item order by id limit 1);
    alter table app.source_classification_intervals enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'classification_intervals') <> (v_base -> 'classification_intervals')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('classification_intervals', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 14. recognized_classes
  begin
    update app.recognized_class_amounts set amount = amount + 0.01
    where ctid = (select ctid from app.recognized_class_amounts where item_id = v_item limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'recognized_classes') <> (v_base -> 'recognized_classes')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('recognized_classes', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 15. recognized_contribution
  begin
    update app.recognized_contribution set amount = amount + 0.01
    where ctid = (select ctid from app.recognized_contribution where item_id = v_item limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'recognized_contribution') <> (v_base -> 'recognized_contribution')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('recognized_contribution', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 16. checkpoints (checkpoint + deficits + invalidations)
  begin
    alter table app.replay_checkpoints disable trigger user;
    update app.replay_checkpoints set on_hand_value = on_hand_value + 0.01
    where id = (select id from app.replay_checkpoints where item_id = v_item order by id desc limit 1);
    alter table app.replay_checkpoints enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'checkpoints') <> (v_base -> 'checkpoints')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('checkpoints', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 17. checkpoint deficits
  begin
    alter table app.replay_checkpoint_deficits disable trigger user;
    update app.replay_checkpoint_deficits set value_uncovered = value_uncovered + 0.01
    where (checkpoint_id, movement_id) = (
      select checkpoint_id, movement_id from app.replay_checkpoint_deficits where item_id = v_item order by checkpoint_id desc, movement_id limit 1
    );
    alter table app.replay_checkpoint_deficits enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'checkpoints') <> (v_base -> 'checkpoints')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('checkpoint_deficits', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 18. checkpoint invalidations
  begin
    alter table app.replay_checkpoint_invalidations disable trigger user;
    update app.replay_checkpoint_invalidations set reason = 'tampered'
    where checkpoint_id = (
      select inv.checkpoint_id from app.replay_checkpoint_invalidations inv
      join app.replay_checkpoints cp on cp.id = inv.checkpoint_id
      where cp.item_id = v_item order by inv.checkpoint_id limit 1
    );
    alter table app.replay_checkpoint_invalidations enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'checkpoints') <> (v_base -> 'checkpoints')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('checkpoint_invalidations', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 19. open_deficit_queue stored event_position (not a rank computed from the movement)
  begin
    update app.open_deficit_queue set event_position = event_position + 1000000
    where piece_id = (select piece_id from app.open_deficit_queue where item_id = v_item order by piece_id limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'open_deficit_queue') <> (v_base -> 'open_deficit_queue')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('queue_event_position', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 20. open_deficit_queue stored tie_breaker
  begin
    update app.open_deficit_queue set tie_breaker = tie_breaker + 1000000
    where piece_id = (select piece_id from app.open_deficit_queue where item_id = v_item order by piece_id limit 1);
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'open_deficit_queue') <> (v_base -> 'open_deficit_queue')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('queue_tie_breaker', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 21. checkpoint deficit stored event_position
  begin
    alter table app.replay_checkpoint_deficits disable trigger user;
    update app.replay_checkpoint_deficits set event_position = event_position + 1000000
    where (checkpoint_id, movement_id) = (
      select checkpoint_id, movement_id from app.replay_checkpoint_deficits where item_id = v_item order by checkpoint_id desc, movement_id limit 1
    );
    alter table app.replay_checkpoint_deficits enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'checkpoints') <> (v_base -> 'checkpoints')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('checkpoint_deficit_event_position', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 22. stock_movements.dependent_operation_id: swap the links of two movements of different operations
  begin
    select a.id, b.id, a.dependent_operation_id, b.dependent_operation_id
    into v_swap_a, v_swap_b, v_swap_x, v_swap_y
    from app.stock_movements a
    join app.stock_movements b
      on b.item_id = a.item_id and b.dependent_operation_id is not null and b.dependent_operation_id <> a.dependent_operation_id
    where a.item_id = v_item and a.dependent_operation_id is not null
    order by a.id, b.id limit 1;
    if v_swap_a is null then
      raise exception 'mut:%', false using errcode = 'P0001';
    end if;
    alter table app.stock_movements disable trigger user;
    update app.stock_movements set dependent_operation_id = case when id = v_swap_a then v_swap_y else v_swap_x end where id in (v_swap_a, v_swap_b);
    alter table app.stock_movements enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'stock_movements') <> (v_base -> 'stock_movements')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('swap_dependent_operation_id', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 23. stock_movements.settlement_event_id: swap the links of two movements of different events
  begin
    v_swap_a := null;
    select a.id, b.id, a.settlement_event_id, b.settlement_event_id
    into v_swap_a, v_swap_b, v_swap_x, v_swap_y
    from app.stock_movements a
    join app.stock_movements b
      on b.item_id = a.item_id and b.settlement_event_id is not null and b.settlement_event_id <> a.settlement_event_id
    where a.item_id = v_item and a.settlement_event_id is not null
    order by a.id, b.id limit 1;
    if v_swap_a is null then
      raise exception 'mut:%', false using errcode = 'P0001';
    end if;
    alter table app.stock_movements disable trigger user;
    update app.stock_movements set settlement_event_id = case when id = v_swap_a then v_swap_y else v_swap_x end where id in (v_swap_a, v_swap_b);
    alter table app.stock_movements enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'stock_movements') <> (v_base -> 'stock_movements')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('swap_settlement_event_id', split_part(sqlerrm, ':', 2)::boolean); end;

  -- 24. stock_count_derivations.predecessor_id: swap the chain direction of a derivation and its predecessor
  begin
    v_swap_a := null;
    select a.id, a.predecessor_id
    into v_swap_a, v_swap_b
    from app.stock_count_derivations a
    join app.stock_count_anchors an on an.count_id = a.count_id and an.line_no = a.line_no
    where an.item_id = v_item and a.predecessor_id is not null
    order by a.id limit 1;
    if v_swap_a is null then
      raise exception 'mut:%', false using errcode = 'P0001';
    end if;
    alter table app.stock_count_derivations disable trigger user;
    update app.stock_count_derivations set predecessor_id = case when id = v_swap_a then null else v_swap_a end where id in (v_swap_a, v_swap_b);
    alter table app.stock_count_derivations enable trigger user;
    v_mut := pg_temp.snapshot_state (array[v_item]);
    raise exception 'mut:%', (v_mut <> v_base and (v_mut -> 'count_derivations') <> (v_base -> 'count_derivations')) using errcode = 'P0001';
  exception when sqlstate 'P0001' then v_res := v_res || jsonb_build_object('swap_predecessor_id', split_part(sqlerrm, ':', 2)::boolean); end;

  select bool_and((val)::boolean) into v_ok from jsonb_each_text(v_res) as e (k, val);
  insert into t_fix1_g11 values ('7d_oracle', jsonb_build_object('all_detected', v_ok, 'groups', v_res));
end;
$g11_7d$;

-- ============================================================================
-- Rule 2 wrapper: rename app.replay_execute inside this test transaction and
-- wrap every write walk with a forced-full second write walk for the same
-- items with no new input. Fails clearly on any movement, settlement event,
-- revision, derivation, dependent basis, head, balance, queue, or class diff.
-- Active across B8, B9, the 40-seed (480 random op) generator, and all 4
-- scripted seeds, plus negative savepoint tests against pre-fix B8 and B9.
-- ============================================================================
create function app.replay_idem_snapshot (p_items uuid[]) returns jsonb language sql security definer
set
  search_path = '' as $$
  select pg_catalog.jsonb_build_object(
    'mov_count', (select count(*) from app.stock_movements),
    'mov_max_id', (select coalesce(max(id), 0) from app.stock_movements),
    'ev_count', (select count(*) from app.deficit_settlement_events),
    'ev_max_id', (select coalesce(max(id), 0) from app.deficit_settlement_events),
    'rev_count', (select count(*) from app.period_revisions),
    'rev_max_id', (select coalesce(max(id), 0) from app.period_revisions),
    'deriv_count', (select count(*) from app.stock_count_derivations),
    'deriv_max_id', (select coalesce(max(id), 0) from app.stock_count_derivations),
    'shift_flags', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(f.shift_id, f.profit_delta, f.sort_transfer_delta)
        order by f.shift_id
      )
      from app.shift_report_flags f
    ), '[]'::jsonb),
    'dep_heads', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          h.id, h.operation_kind, h.basis_qty, h.effective_receipt_credit,
          h.original_signed_source_credit, h.certified_held_effect, h.cap_allocation,
          h.reclass_value, h.pinned_shift_id, h.pinned_shift_resolved, h.cancelled_at, h.last_run_id
        ) order by h.id
      )
      from app.dependent_operation_heads h
      where h.item_id = any (p_items)
    ), '[]'::jsonb),
    'dep_basis', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          c.operation_id, c.bucket, c.waste_reason, c.report_class,
          c.booked_amount, c.basis_amount, c.required_amount,
          c.posted_receipt_amount, c.posted_original_source_amount,
          c.posted_current_date_source_amount, c.posted_cap_amount,
          c.posted_current_date_cap_amount, c.posted_original_reclass_amount,
          c.posted_current_date_reclass_amount
        ) order by c.operation_id, c.bucket, coalesce(c.waste_reason, ''), coalesce(c.report_class, '')
      )
      from app.dependent_operation_class_amounts c
      join app.dependent_operation_heads h on h.id = c.operation_id
      where h.item_id = any (p_items)
    ), '[]'::jsonb),
    'mov_heads', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          h.piece_id, h.base_qty, h.base_total, h.base_unit_cost,
          h.opened_deficit_qty, h.opened_deficit_value,
          h.base_adjustment_total, h.settlement_adjustment_total, h.last_run_id
        ) order by h.piece_id
      )
      from app.movement_value_heads h
      where h.item_id = any (p_items)
    ), '[]'::jsonb),
    'settlements', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          s.id, s.settlement_kind, s.settled_qty, s.provisional_value, s.inflow_value,
          s.required_bucket, s.required_waste_reason, s.required_report_class, s.event_no, s.last_run_id
        ) order by s.id
      )
      from app.deficit_settlements s
      where s.item_id = any (p_items)
    ), '[]'::jsonb),
    'settlement_effects', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          e.settlement_id, e.bucket, e.waste_reason, e.report_class, e.posted_b, e.posted_c
        ) order by e.settlement_id, e.bucket, coalesce(e.waste_reason, ''), coalesce(e.report_class, '')
      )
      from app.deficit_settlement_effects e
      join app.deficit_settlements s on s.id = e.settlement_id
      where s.item_id = any (p_items)
    ), '[]'::jsonb),
    'balances', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          b.item_id, b.on_hand_qty, b.on_hand_value, b.avg_cost, b.has_uncovered_deficit
        ) order by b.item_id
      )
      from app.item_balances b
      where b.item_id = any (p_items)
    ), '[]'::jsonb),
    'deficit_queue', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          q.piece_id, q.item_id, q.occurred_at, q.ord_class, q.event_position,
          q.piece_position, q.tie_breaker, q.source_kind, q.source_id,
          q.qty_uncovered, q.value_uncovered, q.provisional_unit_cost
        ) order by q.piece_id
      )
      from app.open_deficit_queue q
      where q.item_id = any (p_items)
    ), '[]'::jsonb),
    'prov_deficits', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          d.movement_id, d.item_id, d.qty_uncovered, d.provisional_unit_cost, d.value_uncovered
        ) order by d.movement_id
      )
      from app.provisional_deficits d
      where d.item_id = any (p_items)
    ), '[]'::jsonb),
    'rec_classes', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          r.source_kind, r.source_id, r.item_id, r.bucket, r.waste_reason, r.report_class, r.amount
        ) order by r.item_id, r.source_kind, r.source_id, r.bucket, coalesce(r.waste_reason, ''), coalesce(r.report_class, '')
      )
      from app.recognized_class_amounts r
      where r.item_id = any (p_items)
    ), '[]'::jsonb),
    'rec_contrib', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_array(
          c.source_kind, c.source_id, c.item_id, c.bucket, c.quantity, c.amount
        ) order by c.item_id, c.source_kind, c.source_id, c.bucket
      )
      from app.recognized_contribution c
      where c.item_id = any (p_items)
    ), '[]'::jsonb)
  );
$$;

alter function app.replay_execute (uuid[], jsonb, uuid, boolean)
rename to replay_execute_impl;

create function app.replay_execute (
  p_item_ids uuid[],
  p_pending jsonb,
  p_cause uuid,
  p_write boolean
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_items uuid[];
  v_before jsonb;
  v_after jsonb;
  v_diff text;
  v_err_code text;
  v_err_msg text;
  v_msg text;
  v_walks bigint;
  v_runs_before bigint;
  v_runs_after bigint;
  v_empty_runs bigint;
begin
  perform app.replay_execute_impl (p_item_ids, p_pending, p_cause, p_write);

  if not p_write
  or coalesce(pg_catalog.current_setting('app.idem_wrapper_active', true), '') <> 'on' then
    return;
  end if;

  select coalesce(pg_catalog.array_agg(distinct u.item_id order by u.item_id), '{}'::uuid[])
  into v_items
  from pg_catalog.unnest(coalesce(p_item_ids, '{}'::uuid[]) || app.recompute_item_set (p_item_ids)) as u (item_id)
  where u.item_id is not null;

  v_before := app.replay_idem_snapshot (v_items);
  select count(*) into v_runs_before from app.accounting_runs;

  -- The second walk runs in a subtransaction that is always rolled back. It only
  -- answers the question "would it change something?". Later steps must go on
  -- from what the first walk left: its checkpoints, its recompute_effect and its
  -- probe settings. Otherwise a fault of a resumed checkpoint would be hidden.
  begin
    perform pg_catalog.set_config('app.idem_wrapper_active', 'off', true);
    -- forced_full with probe disabled re-walks every piece rather than
    -- short-circuiting on walk 1's new tip checkpoint.
    perform app.replay_probe_arm (false, 'forced_full', '{}'::jsonb);
    perform app.replay_execute_impl (p_item_ids, p_pending, p_cause, true);
    v_after := app.replay_idem_snapshot (v_items);
    select count(*) into v_runs_after from app.accounting_runs;
    raise exception 'undo the second walk' using errcode = 'R2000';
  exception
    when sqlstate 'R2000' then
      null;
    when others then
      get stacked diagnostics v_err_code = returned_sqlstate, v_err_msg = message_text;
      v_msg := 'RULE2 VIOLATION: second write walk raised ' || v_err_code || ': ' || v_err_msg;
      raise exception '%', v_msg using errcode = 'R2001';
  end;
  if v_after is distinct from v_before then
    select pg_catalog.string_agg(
      k || ' [before=' || (v_before -> k)::text || ' after=' || (v_after -> k)::text || ']',
      '; '
    )
    into v_diff
    from pg_catalog.jsonb_object_keys(v_before) as k
    where (v_before -> k) is distinct from (v_after -> k);

    v_msg := 'RULE2 VIOLATION: second write walk changed ' || coalesce(v_diff, 'unknown');
    raise exception '%', v_msg using errcode = 'R2002';
  end if;

  v_walks := coalesce(nullif(pg_catalog.current_setting('app.idem_walk_count', true), ''), '0')::bigint + 1;
  perform pg_catalog.set_config('app.idem_walk_count', v_walks::text, true);

  if v_runs_after > v_runs_before then
    v_empty_runs := coalesce(nullif(pg_catalog.current_setting('app.idem_empty_runs', true), ''), '0')::bigint
      + (v_runs_after - v_runs_before);
    perform pg_catalog.set_config('app.idem_empty_runs', v_empty_runs::text, true);
  end if;
end;
$$;

select
  set_config('app.idem_wrapper_active', 'on', true),
  set_config('app.idem_walk_count', '0', true),
  set_config('app.idem_empty_runs', '0', true);

-- ============================================================================
-- B8: an unwound cover must change the basis of a dependent operation once per
-- run, however many walks the run makes. Nine steps on item X (with item Y that
-- receives the corrected order), driven through the real writers. The worker
-- swallows a failed order, so the helpers raise when it reports one.
-- ============================================================================
create function pg_temp.b8_run (
  p_x uuid,
  p_y uuid,
  p_tag text,
  p_mode text,
  p_variant text,
  p_far boolean default false
) returns jsonb language plpgsql as $$
declare
  v_posx text := 'pos-8d-b8-x-' || p_tag;
  v_posy text := 'pos-8d-b8-y-' || p_tag;
  v_o1 text := 'ord-8d-b8-o1-' || p_tag;
  v_oth text := 'ord-8d-b8-oth-' || p_tag;
  v_w1 bigint;
  v_w2 bigint;
  v_err text := 'ok';
  v_s8 jsonb;
  v_s6 jsonb;
  v_step9_at timestamptz := case when p_far then '2026-12-02 12:00:00+00' else '2026-10-12 12:00:00+00' end;
begin
  perform pg_temp.mk_item (p_x, 'B8 X ' || p_tag, 10);
  perform pg_temp.mk_item (p_y, 'B8 Y ' || p_tag, 10);
  perform pg_temp.map_pos_item (v_posx, p_x);
  perform pg_temp.map_pos_item (v_posy, p_y);

  perform app.replay_probe_arm (true, p_mode);
  -- step 1: opening X 7 x 11, Y plenty
  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (p_x, '2026-10-01 08:00:00+00', 7, 11);
  perform pg_temp.open_item (p_y, '2026-10-01 08:00:00+00', 100, 10);
  perform pg_temp.certify_now (array[p_x, p_y]);
  -- step 2: O_other consumes 7 of X (or waste of 7)
  if p_variant = 'waste' then
    v_w1 := pg_temp.waste_doc (p_x, '2026-10-01T08:30:00Z', 7, 'spoilage');
  else
    perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 08:30:00+00', v_posx, 7);
  end if;
  -- step 3: physical count 0 after the sale
  perform pg_temp.count_item (p_x, '2026-10-01 08:40:00+00', 0);
  -- step 4: purchase 1 x 10
  perform pg_temp.buy (p_x, '2026-10-01 08:45:00+00', 1, 10);
  -- step 5: O1 consumes 11
  perform pg_temp.post_pos_order (v_o1, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 11);
  v_s6 := jsonb_build_array(
    (select on_hand_qty from app.item_balances where item_id = p_x),
    (select on_hand_value from app.item_balances where item_id = p_x));
  -- step 6: O1 amended to 7, cancelled, made
  perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
  perform pg_temp.return_after_window (v_o1, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 7);
  perform pg_temp.post_pos_order (v_o1, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 7, 'canceled');
  perform pg_temp.decide_order (v_o1, 'made');
  perform pg_temp.certify_now (array[p_x, p_y]);
  -- step 7: O_other amended 7 -> 1, cancelled, made
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  if p_variant = 'waste' then
    v_w2 := pg_temp.waste_doc (p_x, '2026-10-01T08:30:00Z', 1, 'spoilage', v_w1);
  else
    perform pg_temp.return_after_window (v_oth, 'shift-8d-d2', '2026-10-01 08:30:00+00', v_posx, 1);
    perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 08:30:00+00', v_posx, 1, 'canceled');
    perform pg_temp.decide_order (v_oth, 'made');
  end if;
  -- step 8: O1 not_made
  perform pg_temp.pin_time ('2026-10-11 12:00:00+00');
  perform pg_temp.decide_order (v_o1, 'not_made');
  v_s8 := jsonb_build_array(
    (select coalesce(sum(effective_receipt_credit), 0) from app.dependent_operation_heads where source_kind = 'order' and source_id = v_o1 and operation_kind = 'return' and cancelled_at is null order by 1 limit 1));
  -- step 9: O_other moved by a minute, item changed to Y, complete
  perform pg_temp.pin_time (v_step9_at);
  begin
    if p_variant = 'waste' then
      perform pg_temp.waste_doc (p_y, '2026-10-01T08:31:00Z', 7, 'spoilage', v_w2);
    else
      perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 08:31:00+00', v_posy, 7, 'complete');
    end if;
  exception when others then
    v_err := sqlstate || ':' || sqlerrm;
  end;
  perform app.replay_probe_clear ();
  return jsonb_build_object('err', v_err, 's6', v_s6, 's8_r2', v_s8);
end;
$$;

create function pg_temp.b8_summary (p_x uuid, p_tag text) returns jsonb language sql as $$
  select jsonb_build_object(
    'bal', (select jsonb_build_array(on_hand_qty, on_hand_value) from app.item_balances where item_id = p_x),
    'o1_rec', (select coalesce(sum(amount), 0) from app.recognized_class_amounts where source_kind = 'order' and source_id = 'ord-8d-b8-o1-' || p_tag),
    'r2', (select jsonb_agg(jsonb_build_array(h.id, h.effective_receipt_credit, (select jsonb_agg(sm.total_cost order by sm.id) from app.stock_movements sm where sm.dependent_operation_id = h.id and sm.dependent_role = 'effective_receipt')) order by h.id) from app.dependent_operation_heads h where h.source_kind = 'order' and h.source_id = 'ord-8d-b8-o1-' || p_tag and h.operation_kind = 'return' and h.cancelled_at is null)
  );
$$;

create temp table t_b8 (k text primary key, v jsonb);

do $b8$
declare
  v_case record;
  v_xf uuid; v_yf uuid; v_xr uuid; v_yr uuid;
  v_rf jsonb; v_rr jsonb; v_before jsonb; v_after jsonb;
  v_n integer := 0;
begin
  for v_case in
    select * from (values
      ('order_x_lt_y', 'order', false, true),
      ('order_y_lt_x', 'order', false, false),
      ('waste_x_lt_y', 'waste', false, true),
      ('waste_y_lt_x', 'waste', false, false),
      ('closed_x_lt_y', 'order', true, true),
      ('closed_y_lt_x', 'order', true, false)
    ) c (name, variant, far, x_first)
  loop
    v_n := v_n + 1;
    v_xf := ('8d000000-0000-4000-8000-0000b8' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0001' else '0002' end)::uuid;
    v_yf := ('8d000000-0000-4000-8000-0000b8' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0002' else '0001' end)::uuid;
    v_xr := ('8d000000-0000-4000-8000-0000b8' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0011' else '0012' end)::uuid;
    v_yr := ('8d000000-0000-4000-8000-0000b8' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0012' else '0011' end)::uuid;

    v_rf := pg_temp.b8_run (v_xf, v_yf, v_case.name || 'f', 'forced_full', v_case.variant, v_case.far);
    v_rr := pg_temp.b8_run (v_xr, v_yr, v_case.name || 'r', 'none', v_case.variant, v_case.far);

    -- A full replay without checkpoints over the resumed items changes nothing.
    v_before := pg_temp.snapshot_state (array[v_xr, v_yr]) - 'checkpoints';
    perform app.replay_probe_arm (true, 'forced_full');
    perform pg_temp.certify_now (array[v_xr, v_yr]);
    perform app.replay_probe_clear ();
    v_after := pg_temp.snapshot_state (array[v_xr, v_yr]) - 'checkpoints';

    insert into t_b8 values (v_case.name, jsonb_build_object(
      'err_full', v_rf ->> 'err',
      'err_res', v_rr ->> 'err',
      'same_as_full', pg_temp.snapshot_state (array[v_xr, v_yr]) - 'checkpoints'
        = pg_temp.snapshot_state (array[v_xf, v_yf]) - 'checkpoints',
      'full_replay_noop', v_before = v_after,
      'res', pg_temp.b8_summary (v_xr, v_case.name || 'r'),
      'full', pg_temp.b8_summary (v_xf, v_case.name || 'f')
    ));
  end loop;
end;
$b8$;

select
  is (
    (
      select
        jsonb_agg(
          v -> 'err_full' || (v -> 'err_res')
          order by
            k
        )
      from
        t_b8
    ),
    '[["ok","ok"],["ok","ok"],["ok","ok"],["ok","ok"],["ok","ok"],["ok","ok"]]'::jsonb,
    '[B8-run] the corrected order posts without a worker failure in all six cases, full and resumed'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(v -> 'same_as_full', v -> 'full_replay_noop')
          order by
            k
        )
      from
        t_b8
    ),
    '[[true,true],[true,true],[true,true],[true,true],[true,true],[true,true]]'::jsonb,
    '[B8-state] resumed state equals full state, and a full replay of it changes nothing'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            v -> 'res' -> 'bal',
            v -> 'res' -> 'o1_rec',
            v -> 'res' -> 'r2' -> 1 -> 1,
            v -> 'res' -> 'r2' -> 1 -> 2
          )
          order by
            k
        )
      from
        t_b8
      where
        k in ('order_x_lt_y', 'order_y_lt_x')
    ),
    '[[[1.000000,10.00],0.00,70.00,[76.00,-6.00]],[[1.000000,10.00],0.00,70.00,[76.00,-6.00]]]'::jsonb,
    '[B8-numbers] return 70, order cost 0, balance 1 / 10, exactly one adjustment (-6) of the return, both id orders'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            v -> 'res' -> 'bal',
            v -> 'res' -> 'o1_rec',
            v -> 'res' -> 'r2' -> 1 -> 1,
            v -> 'res' -> 'r2' -> 1 -> 2
          )
          order by
            k
        )
      from
        t_b8
      where
        k in ('waste_x_lt_y', 'waste_y_lt_x')
    ),
    '[[[1.000000,10.00],0.00,70.00,[70.00]],[[1.000000,10.00],0.00,70.00,[70.00]]]'::jsonb,
    '[B8-waste] the same nine steps through record_waste: return 70, order cost 0, balance 1 / 10, one posting'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            v -> 'res' -> 'o1_rec',
            v -> 'res' -> 'r2' -> 1 -> 1
          )
          order by
            k
        )
      from
        t_b8
      where
        k in ('closed_x_lt_y', 'closed_y_lt_x')
    ),
    '[[0.00,76.00],[0.00,76.00]]'::jsonb,
    '[B8-closed] the corrected order closed outside the window posts, order cost 0'
  );

-- ============================================================================
-- B9: stale movement_value_heads.base_total across write walks in one run.
-- Six-step order and waste cases (both id orders) plus the silent variant
-- where an unwound cover of +50 offsets the first -50 base drop on walk 1.
-- ============================================================================
create function pg_temp.b9_run (
  p_x uuid,
  p_y uuid,
  p_tag text,
  p_mode text,
  p_variant text
) returns jsonb language plpgsql as $$
declare
  v_posx text := 'pos-8d-b9-x-' || p_tag;
  v_posy text := 'pos-8d-b9-y-' || p_tag;
  v_o1 text := 'ord-8d-b9-o1-' || p_tag;
  v_oth text := 'ord-8d-b9-oth-' || p_tag;
  v_omid text := 'ord-8d-b9-mid-' || p_tag;
  v_w1 bigint;
  v_err text := 'ok';
begin
  perform pg_temp.mk_item (p_x, 'B9 X ' || p_tag, 10);
  perform pg_temp.mk_item (p_y, 'B9 Y ' || p_tag, 10);
  perform pg_temp.map_pos_item (v_posx, p_x);
  perform pg_temp.map_pos_item (v_posy, p_y);

  perform app.replay_probe_arm (true, p_mode);

  if p_variant = 'silent' then
    -- Silent B9: O1 has normal 5@20 (-100) + provisional 5@20 (-100) after O_mid takes 5@20.
    -- O_other returns 5@10 (+50), covering O1's 5@20 deficit (target +50 -> O1 cogs = 150).
    -- O1 cancels made -> C1 basis 150. Editing O_other to Y unwinds the +50 cover (E = +50)
    -- and reprices O1's two pieces by -25 each (-50 total), cancelling on walk 1 (-50 + 50 = 0)
    -- so C1 posts zero movements in walk 1 and marks E used. With stale base_total, walk 2
    -- re-applies -50 alone and silently commits C1 basis 100 (cogs 50, waste 100).
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.open_item (p_y, '2026-10-01 08:00:00+00', 100, 10);
    perform pg_temp.open_item (p_x, '2026-10-01 08:00:00+00', 10, 10);
    perform pg_temp.certify_now (array[p_x, p_y]);

    perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 10);

    perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
    perform pg_temp.buy (p_x, '2026-10-02 09:00:00+00', 10, 200);
    perform pg_temp.post_pos_order (v_omid, 'shift-8d-d2', '2026-10-02 10:00:00+00', v_posx, 5);

    perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
    perform pg_temp.post_pos_order (v_o1, 'shift-8d-d2', '2026-10-03 09:00:00+00', v_posx, 10);

    perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
    perform pg_temp.return_after_window (v_oth, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 5, '2026-11-06 12:00:00+00');
    perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 5, 'canceled');
    perform pg_temp.decide_order (v_oth, 'made');

    perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
    perform pg_temp.post_pos_order (v_o1, 'shift-8d-d2', '2026-10-03 09:00:00+00', v_posx, 10, 'canceled');
    perform pg_temp.decide_order (v_o1, 'made');
    perform pg_temp.certify_now (array[p_x, p_y]);

    perform pg_temp.pin_time ('2026-10-06 12:00:00+00');
    begin
      perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 09:01:00+00', v_posy, 10, 'complete');
    exception when others then
      v_err := sqlstate || ':' || sqlerrm;
    end;
  else
    -- Step 1 (T1): opening Y 10x10, opening X 10x10.
    perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
    perform pg_temp.open_item (p_y, '2026-10-01 08:00:00+00', 10, 10);
    perform pg_temp.open_item (p_x, '2026-10-01 08:00:00+00', 10, 10);
    perform pg_temp.certify_now (array[p_x, p_y]);

    -- Step 2 (T2): O_other (or waste) consumes 10 of X (-10/-100).
    if p_variant = 'waste' then
      v_w1 := pg_temp.waste_doc (p_x, '2026-10-01T09:00:00Z', 10, 'spoilage');
    else
      perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posx, 10);
    end if;

    -- Step 3 (T3): purchase on X 10x20 = 200.
    perform pg_temp.pin_time ('2026-10-02 12:00:00+00');
    perform pg_temp.buy (p_x, '2026-10-02 09:00:00+00', 10, 200);

    -- Step 4 (T4): O1 consumes 10 of X (-10/-200).
    perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
    perform pg_temp.post_pos_order (v_o1, 'shift-8d-d2', '2026-10-03 09:00:00+00', v_posx, 10);

    -- Step 5 (T5): cancel O1 with disposition made -> C1 (basis 200).
    perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
    perform pg_temp.post_pos_order (v_o1, 'shift-8d-d2', '2026-10-03 09:00:00+00', v_posx, 10, 'canceled');
    perform pg_temp.decide_order (v_o1, 'made');
    perform pg_temp.certify_now (array[p_x, p_y]);

    -- Step 6 (T6): edit O_other (or waste) from 10 of X to 10 of Y at T2.
    perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
    begin
      if p_variant = 'waste' then
        perform pg_temp.waste_doc (p_y, '2026-10-01T09:00:00Z', 10, 'spoilage', v_w1);
      else
        perform pg_temp.post_pos_order (v_oth, 'shift-8d-d2', '2026-10-01 09:00:00+00', v_posy, 10, 'complete');
      end if;
    exception when others then
      v_err := sqlstate || ':' || sqlerrm;
    end;
  end if;

  perform app.replay_probe_clear ();
  return jsonb_build_object('err', v_err);
end;
$$;

create function pg_temp.b9_summary (p_x uuid, p_tag text) returns jsonb language sql as $$
  with o1 as (
    select 'ord-8d-b9-o1-' || p_tag as oid
  ),
  m_o1 as (
    select sm.id, sm.total_cost
    from app.order_cost_movement_links l
    join o1 on o1.oid = l.order_id
    join app.stock_movements sm on sm.id = l.movement_id
    where sm.item_id = p_x
      and sm.movement_type = 'sale'
      and not exists (
        select 1 from app.stock_movements rev where rev.reverses_movement_id = sm.id
      )
  )
  select jsonb_build_object(
    'm_o1_net', (
      select coalesce(sum(m.total_cost), 0) + coalesce((
        select sum(ca.total_cost)
        from app.stock_movements ca
        where ca.adjusts_movement_id in (select id from m_o1)
          and ca.movement_type = 'cost_adjustment'
      ), 0)
      from m_o1 m
    ),
    'c1_basis', (
      select coalesce(sum(c.basis_amount), 0)
      from app.dependent_operation_heads h
      join o1 on o1.oid = h.source_id
      join app.dependent_operation_class_amounts c on c.operation_id = h.id
      where h.source_kind = 'order'
        and h.item_id = p_x
        and h.operation_kind = 'reclassification'
        and h.cancelled_at is null
        and c.bucket = 'cogs'
    ),
    'c1_moves', (
      select count(*)
      from app.dependent_operation_heads h
      join o1 on o1.oid = h.source_id
      join app.stock_movements sm on sm.dependent_operation_id = h.id
      where h.source_kind = 'order'
        and h.item_id = p_x
        and h.operation_kind = 'reclassification'
        and h.cancelled_at is null
    ),
    'cogs_net', (
      select coalesce(sum(r.amount), 0)
      from app.recognized_class_amounts r
      join o1 on o1.oid = r.source_id
      where r.source_kind = 'order'
        and r.item_id = p_x
        and r.bucket = 'cogs'
    ),
    'waste_net', (
      select coalesce(sum(r.amount), 0)
      from app.recognized_class_amounts r
      join o1 on o1.oid = r.source_id
      where r.source_kind = 'order'
        and r.item_id = p_x
        and r.bucket = 'waste'
        and r.report_class = 'prepared_waste'
    ),
    'bal', (
      select jsonb_build_array(on_hand_qty, on_hand_value)
      from app.item_balances
      where item_id = p_x
    )
  );
$$;

create temp table t_b9 (k text primary key, v jsonb);

do $b9$
declare
  v_case record;
  v_xf uuid; v_yf uuid; v_xr uuid; v_yr uuid;
  v_rf jsonb; v_rr jsonb; v_before jsonb; v_after jsonb;
  v_n integer := 0;
begin
  for v_case in
    select * from (values
      ('order_x_lt_y', 'order', true),
      ('order_y_lt_x', 'order', false),
      ('waste_x_lt_y', 'waste', true),
      ('waste_y_lt_x', 'waste', false),
      ('silent_x_lt_y', 'silent', true),
      ('silent_y_lt_x', 'silent', false)
    ) c (name, variant, x_first)
  loop
    v_n := v_n + 1;
    v_xf := ('8d000000-0000-4000-8000-0000b9' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0001' else '0002' end)::uuid;
    v_yf := ('8d000000-0000-4000-8000-0000b9' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0002' else '0001' end)::uuid;
    v_xr := ('8d000000-0000-4000-8000-0000b9' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0011' else '0012' end)::uuid;
    v_yr := ('8d000000-0000-4000-8000-0000b9' || lpad(v_n::text, 2, '0') || case when v_case.x_first then '0012' else '0011' end)::uuid;

    v_rf := pg_temp.b9_run (v_xf, v_yf, v_case.name || 'f', 'forced_full', v_case.variant);
    v_rr := pg_temp.b9_run (v_xr, v_yr, v_case.name || 'r', 'none', v_case.variant);

    v_before := pg_temp.snapshot_state (array[v_xr, v_yr]) - 'checkpoints';
    perform app.replay_probe_arm (true, 'forced_full');
    perform pg_temp.certify_now (array[v_xr, v_yr]);
    perform app.replay_probe_clear ();
    v_after := pg_temp.snapshot_state (array[v_xr, v_yr]) - 'checkpoints';

    insert into t_b9 values (v_case.name, jsonb_build_object(
      'err_full', v_rf ->> 'err',
      'err_res', v_rr ->> 'err',
      'same_as_full', pg_temp.snapshot_state (array[v_xr, v_yr]) - 'checkpoints'
        = pg_temp.snapshot_state (array[v_xf, v_yf]) - 'checkpoints',
      'full_replay_noop', v_before = v_after,
      'res', pg_temp.b9_summary (v_xr, v_case.name || 'r'),
      'full', pg_temp.b9_summary (v_xf, v_case.name || 'f')
    ));
  end loop;
end;
$b9$;

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(v ->> 'err_full', v ->> 'err_res')
          order by
            k
        )
      from
        t_b9
    ),
    '[["ok","ok"],["ok","ok"],["ok","ok"],["ok","ok"],["ok","ok"],["ok","ok"]]'::jsonb,
    '[B9-run] the edit succeeds in all six B9 cases (order, waste, silent; both id orders), full and resumed'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(v -> 'same_as_full', v -> 'full_replay_noop')
          order by
            k
        )
      from
        t_b9
    ),
    '[[true,true],[true,true],[true,true],[true,true],[true,true],[true,true]]'::jsonb,
    '[B9-state] resumed state equals full state, and a full replay of it changes nothing'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            v -> 'res' -> 'm_o1_net',
            v -> 'res' -> 'c1_basis',
            v -> 'res' -> 'cogs_net',
            v -> 'res' -> 'waste_net',
            v -> 'res' -> 'bal'
          )
          order by
            k
        )
      from
        t_b9
      where
        k in ('order_x_lt_y', 'order_y_lt_x')
    ),
    '[[-150.00,150.00,0.00,150.00,[10.000000,150.00]],[-150.00,150.00,0.00,150.00,[10.000000,150.00]]]'::jsonb,
    '[B9-numbers] M_O1 net -150, C1 basis 150, cogs 0, waste/prepared_waste 150, X balance 10/150, both id orders'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            v -> 'res' -> 'm_o1_net',
            v -> 'res' -> 'c1_basis',
            v -> 'res' -> 'cogs_net',
            v -> 'res' -> 'waste_net',
            v -> 'res' -> 'bal'
          )
          order by
            k
        )
      from
        t_b9
      where
        k in ('waste_x_lt_y', 'waste_y_lt_x')
    ),
    '[[-150.00,150.00,0.00,150.00,[10.000000,150.00]],[-150.00,150.00,0.00,150.00,[10.000000,150.00]]]'::jsonb,
    '[B9-waste] same six steps through record_waste: M_O1 net -150, C1 basis 150, cogs 0, waste 150, X balance 10/150'
  );

select
  is (
    (
      select
        jsonb_agg(
          jsonb_build_array(
            v -> 'res' -> 'm_o1_net',
            v -> 'res' -> 'c1_basis',
            v -> 'res' -> 'c1_moves',
            v -> 'res' -> 'cogs_net',
            v -> 'res' -> 'waste_net',
            v -> 'res' -> 'bal'
          )
          order by
            k
        )
      from
        t_b9
      where
        k in ('silent_x_lt_y', 'silent_y_lt_x')
    ),
    '[[-150.00,150.00,2,0.00,150.00,[5.000000,75.00]],[-150.00,150.00,2,0.00,150.00,[5.000000,75.00]]]'::jsonb,
    '[B9-silent] unwound +50 cover cancels -50 base drop: C1 stays at 150 with zero extra movements, cogs 0, waste 150, X balance 5/75'
  );

-- Helper to invoke process_order_accounting directly (without run_accounting_work
-- swallowing the exception text) for negative wrapper proofs.
create function pg_temp.post_pos_order_direct (
  p_order_id text,
  p_shift_id text,
  p_at timestamptz,
  p_pos_item text,
  p_qty numeric,
  p_status text default 'complete'
) returns void language plpgsql as $$
declare
  v_hash text := rpad(md5(p_order_id || '|' || p_status || '|' || p_qty::text || '|' || clock_timestamp()::text), 64, 'd');
  v_gen integer;
begin
  insert into app.pos_orders (
    id, shift_id, status, order_type, ordered_at,
    subtotal, discount, tax, service_tax, delivery_fee, total,
    pos_update_time, content_hash, missing_from_pos
  ) values (
    p_order_id, p_shift_id, p_status, 'hall', p_at,
    0, 0, 0, 0, 0, 0,
    p_at, v_hash, false
  )
  on conflict (id) do update set
    shift_id = excluded.shift_id,
    ordered_at = excluded.ordered_at,
    status = excluded.status,
    version = app.pos_orders.version + 1,
    pos_update_time = app.pos_orders.pos_update_time + interval '1 second',
    content_hash = excluded.content_hash;

  delete from app.pos_order_lines where order_id = p_order_id;
  insert into app.pos_order_lines (
    order_id, line_id, item_id, item_name, quantity,
    weighted_qty, weighted_unit, options, line_total
  ) values (
    p_order_id, 'l1-' || p_order_id, p_pos_item, p_pos_item, p_qty,
    null, null, '[]'::jsonb, 0
  );

  perform app.capture_pos_order_snapshot (p_order_id, null, 'sync');
  perform app.append_pos_cost_input (p_order_id, null, 'sync');
  select pe.eff_generation into v_gen from app.accounting_order_pending (p_order_id) pe;
  perform app.process_order_accounting (p_order_id, gen_random_uuid (), v_gen);
end;
$$;

-- Prove the Rule-2 wrapper catches pre-round-2 B8 and pre-round-3 B9 (loud + silent)
-- inside rolled-back savepoints while still in the 2026-10 clock epoch (before g11_7e
-- creates 2027+ orders).
create temp table t_rule2_neg (
  neg_b8 jsonb,
  neg_b9_loud jsonb,
  neg_b9_waste jsonb,
  neg_b9_silent jsonb
);

do $rule2_neg$
declare
  v_def text;
  v_patched text;
  v_res jsonb;
  v_viol text;
  v_neg_b8 jsonb;
  v_neg_b9_loud jsonb;
  v_neg_b9_waste jsonb;
  v_neg_b9_silent jsonb;
begin
  -- Negative 1: pre-round-2 B8 (publish_replayed_dependents without unwind_used_* marking).
  begin
    select pg_get_functiondef('app.publish_replayed_dependents(uuid)'::regprocedure) into v_def;
    v_patched := regexp_replace(
      v_def,
      'if coalesce\(pg_catalog\.cardinality\(v_t\.consumed_events\), 0\) > 0 then',
      'if false and coalesce(pg_catalog.cardinality(v_t.consumed_events), 0) > 0 then'
    );
    if v_patched = v_def then
      raise exception 'could not patch publish_replayed_dependents for pre-round-2 B8 test';
    end if;
    execute v_patched;
    v_res := pg_temp.b8_run (
      '8d000000-0000-4000-8000-0000f2010001'::uuid,
      '8d000000-0000-4000-8000-0000f2010002'::uuid,
      'neg_b8', 'none', 'order', false
    );
    v_viol := '';
    begin
      perform pg_temp.post_pos_order_direct (
        'ord-8d-b8-oth-neg_b8', 'shift-8d-d2', '2026-10-01 08:31:00+00', 'pos-8d-b8-y-neg_b8', 7, 'complete'
      );
    exception when others then
      v_viol := sqlstate || ':' || sqlerrm;
    end;
    raise exception 'neg_done:%|||%', (v_res ->> 'err'), v_viol using errcode = 'P0001';
  exception
    when sqlstate 'P0001' then
      if sqlerrm like 'neg_done:%' then
        v_neg_b8 := jsonb_build_object(
          'caught', split_part(sqlerrm, '|||', 1) like '%R2001%'
            and split_part(sqlerrm, '|||', 2) like 'R2001:RULE2 VIOLATION: second write walk raised 23505:%',
          'err', substring(split_part(sqlerrm, '|||', 1) from 10),
          'violation', split_part(sqlerrm, '|||', 2)
        );
      else
        raise;
      end if;
  end;

  -- Negative 2: pre-round-3 B9 loud on order (replay_execute_impl without movement_value_heads base update).
  begin
    select pg_get_functiondef('app.replay_execute_impl(uuid[],jsonb,uuid,boolean)'::regprocedure) into v_def;
    v_patched := regexp_replace(
      v_def,
      'if v_fx_pk\.id is not null then\s+update app\.movement_value_heads h',
      'if false and v_fx_pk.id is not null then update app.movement_value_heads h'
    );
    if v_patched = v_def then
      raise exception 'could not patch replay_execute_impl for pre-round-3 B9 test';
    end if;
    execute v_patched;
    v_res := pg_temp.b9_run (
      '8d000000-0000-4000-8000-0000f2020001'::uuid,
      '8d000000-0000-4000-8000-0000f2020002'::uuid,
      'neg_b9_loud', 'none', 'order'
    );
    v_viol := '';
    begin
      perform pg_temp.post_pos_order_direct (
        'ord-8d-b9-oth-neg_b9_loud', 'shift-8d-d2', '2026-10-01 09:00:00+00', 'pos-8d-b9-y-neg_b9_loud', 10, 'complete'
      );
    exception when others then
      v_viol := sqlstate || ':' || sqlerrm;
    end;
    raise exception 'neg_done:%|||%', (v_res ->> 'err'), v_viol using errcode = 'P0001';
  exception
    when sqlstate 'P0001' then
      if sqlerrm like 'neg_done:%' then
        v_neg_b9_loud := jsonb_build_object(
          'caught', split_part(sqlerrm, '|||', 1) like '%R2001%'
            and split_part(sqlerrm, '|||', 2) like 'R2001:RULE2 VIOLATION: second write walk raised 23505:%',
          'err', substring(split_part(sqlerrm, '|||', 1) from 10),
          'violation', split_part(sqlerrm, '|||', 2)
        );
      else
        raise;
      end if;
  end;

  -- Negative 3: pre-round-3 B9 loud on waste (direct exception from record_waste).
  begin
    select pg_get_functiondef('app.replay_execute_impl(uuid[],jsonb,uuid,boolean)'::regprocedure) into v_def;
    v_patched := regexp_replace(
      v_def,
      'if v_fx_pk\.id is not null then\s+update app\.movement_value_heads h',
      'if false and v_fx_pk.id is not null then update app.movement_value_heads h'
    );
    if v_patched = v_def then
      raise exception 'could not patch replay_execute_impl for pre-round-3 B9 waste test';
    end if;
    execute v_patched;
    v_res := pg_temp.b9_run (
      '8d000000-0000-4000-8000-0000f2040001'::uuid,
      '8d000000-0000-4000-8000-0000f2040002'::uuid,
      'neg_b9_waste', 'none', 'waste'
    );
    raise exception 'neg_done:%', (v_res ->> 'err') using errcode = 'P0001';
  exception
    when sqlstate 'P0001' then
      if sqlerrm like 'neg_done:%' then
        v_neg_b9_waste := jsonb_build_object(
          'caught', substring(sqlerrm from 10) like 'R2001:RULE2 VIOLATION: second write walk raised 23505:%',
          'violation', substring(sqlerrm from 10)
        );
      else
        raise;
      end if;
  end;

  -- Negative 4: pre-round-3 B9 silent (unwound cover hides first publication; wrapper catches silent mutation).
  begin
    select pg_get_functiondef('app.replay_execute_impl(uuid[],jsonb,uuid,boolean)'::regprocedure) into v_def;
    v_patched := regexp_replace(
      v_def,
      'if v_fx_pk\.id is not null then\s+update app\.movement_value_heads h',
      'if false and v_fx_pk.id is not null then update app.movement_value_heads h'
    );
    if v_patched = v_def then
      raise exception 'could not patch replay_execute_impl for pre-round-3 B9 silent test';
    end if;
    execute v_patched;
    v_res := pg_temp.b9_run (
      '8d000000-0000-4000-8000-0000f2030001'::uuid,
      '8d000000-0000-4000-8000-0000f2030002'::uuid,
      'neg_b9_silent', 'none', 'silent'
    );
    v_viol := '';
    begin
      perform pg_temp.post_pos_order_direct (
        'ord-8d-b9-oth-neg_b9_silent', 'shift-8d-d2', '2026-10-01 09:01:00+00', 'pos-8d-b9-y-neg_b9_silent', 10, 'complete'
      );
    exception when others then
      v_viol := sqlstate || ':' || sqlerrm;
    end;
    raise exception 'neg_done:%|||%', (v_res ->> 'err'), v_viol using errcode = 'P0001';
  exception
    when sqlstate 'P0001' then
      if sqlerrm like 'neg_done:%' then
        v_neg_b9_silent := jsonb_build_object(
          'caught', split_part(sqlerrm, '|||', 1) like '%R2002%'
            and split_part(sqlerrm, '|||', 2) like 'R2002:RULE2 VIOLATION: second write walk changed %'
            and split_part(sqlerrm, '|||', 2) like '%dep_basis%'
            and split_part(sqlerrm, '|||', 2) like '%mov_count%',
          'err', substring(split_part(sqlerrm, '|||', 1) from 10),
          'violation', split_part(sqlerrm, '|||', 2)
        );
      else
        raise;
      end if;
  end;

  insert into t_rule2_neg values (v_neg_b8, v_neg_b9_loud, v_neg_b9_waste, v_neg_b9_silent);
end;
$rule2_neg$;

-- Step classification for the seeded generator. For the resumed arm ('none') of one
-- step it reads the probe rows written since p_mark and reports which cut each
-- item really used: 'forward' (no replay at all), 'full' (replayed, no cut chosen),
-- 'resumed' (a cut chosen and a non-empty suffix walked), 'resumed_empty' (a cut
-- chosen and nothing walked after it).
create temp table t_gen_steps (
  seed integer not null,
  op integer not null,
  kind text not null,
  cls text not null,
  cuts jsonb not null,
  primary key (seed, op)
);

create function pg_temp.gen_classify (p_mark bigint, p_items uuid[]) returns jsonb language sql as $$
  with rws as (
    select p.id, p.selected_cuts, p.processed_pieces
    from app.replay_read_probe p
    where p.id > p_mark and p.override_mode = 'none'
  ),
  cuts as (
    select
      r.id,
      u.ord as item_no,
      (c ->> 'checkpoint_id')::bigint as checkpoint_id,
      c ->> 'cut_occurred_at' as cut_at,
      exists (
        select 1 from jsonb_array_elements(r.processed_pieces) e where (e ->> 'item_id')::uuid = (c ->> 'item_id')::uuid
      ) as walked
    from rws r
    cross join lateral jsonb_array_elements(r.selected_cuts) c
    join unnest(p_items) with ordinality as u (item_id, ord) on u.item_id = (c ->> 'item_id')::uuid
  )
  select jsonb_build_object(
    'cls', case
      when not exists (select 1 from rws) then 'forward'
      when exists (select 1 from cuts where checkpoint_id is not null and walked) then 'resumed'
      when exists (select 1 from cuts where checkpoint_id is not null) then 'resumed_empty'
      else 'full'
    end,
    'cuts', coalesce((
      select jsonb_agg(jsonb_build_array(item_no, checkpoint_id, cut_at, walked) order by id, item_no)
      from cuts
    ), '[]'::jsonb)
  );
$$;

create function pg_temp.gen_both (p_f text, p_r text) returns void language plpgsql as $$
begin
  perform app.replay_probe_arm (true, 'forced_full');
  execute p_f;
  perform app.replay_probe_clear ();
  perform app.replay_probe_arm (true, 'none');
  execute p_r;
  perform app.replay_probe_clear ();
end;
$$;

-- 7e: Deterministic seeded differential test: 40 sequences x 12 operations comparing
--     forced_full vs resumed snapshot_state after EVERY single operation.
do $g11_7e$
declare
  v_seed integer;
  v_op integer;
  v_rng bigint;
  v_roll integer;
  v_f uuid;
  v_r uuid;
  v_cf uuid;
  v_cr uuid;
  v_pos_f text;
  v_pos_r text;
  v_now timestamptz;
  v_open_at timestamptz;
  v_at timestamptz;
  v_last_at timestamptz;
  v_wdoc_f bigint;
  v_wdoc_r bigint;
  v_wdoc_at timestamptz;
  v_wdoc_qty numeric;
  v_wdoc_reason text;
  v_ord_f text;
  v_ord_r text;
  v_ord_at timestamptz;
  v_ord_qty numeric;
  v_ord_status text;
  v_ord_seq integer;
  v_op_f uuid;
  v_op_r uuid;
  v_qty numeric;
  v_price numeric;
  v_avail numeric;
  v_sort_in numeric;
  v_kind text;
  v_sf jsonb;
  v_sr jsonb;
  v_diff_keys text;
  v_total_ops integer := 0;
  v_mark bigint;
  v_cls jsonb;
  v_audit_problems jsonb;
  v_audit_seeds integer := 0;
begin
  -- Drain any open rederive spans / pending work from earlier test groups
  -- before starting the isolated 40-seed differential loop.
  while exists (select 1 from app.accounting_rederive_spans where completed_at is null) loop
    perform app.run_accounting_work (gen_random_uuid (), 1, null, null);
  end loop;
  while (app.accounting_next_work () -> 'head') is not null
    and (app.accounting_next_work () -> 'head') <> 'null'::jsonb loop
    perform app.run_accounting_work (
      gen_random_uuid (), 1,
      app.accounting_next_work () -> 'head' ->> 'order_id',
      (app.accounting_next_work () -> 'head' ->> 'work_generation')::integer
    );
  end loop;

  for v_seed in 1..40 loop
    v_rng := (v_seed::bigint * 2654435761) % 2147483647;
    if v_rng = 0 then v_rng := 1; end if;

    v_f  := ('8d000000-0000-4000-8000-00007e' || lpad(v_seed::text, 4, '0') || '01')::uuid;
    v_r  := ('8d000000-0000-4000-8000-00007e' || lpad(v_seed::text, 4, '0') || '02')::uuid;
    v_cf := ('8d000000-0000-4000-8000-00007e' || lpad(v_seed::text, 4, '0') || '03')::uuid;
    v_cr := ('8d000000-0000-4000-8000-00007e' || lpad(v_seed::text, 4, '0') || '04')::uuid;
    v_pos_f := 'pos-8d-diff-' || v_seed::text || '-f';
    v_pos_r := 'pos-8d-diff-' || v_seed::text || '-r';

    perform pg_temp.mk_item (v_f,  'Diff ' || v_seed || ' f',  10, 'fish_mixed', null);
    perform pg_temp.mk_item (v_r,  'Diff ' || v_seed || ' r',  10, 'fish_mixed', null);
    perform pg_temp.mk_item (v_cf, 'Diff ' || v_seed || ' cf', 10, 'fish_size', v_f);
    perform pg_temp.mk_item (v_cr, 'Diff ' || v_seed || ' cr', 10, 'fish_size', v_r);
    v_now := '2027-01-01 12:00:00+00'::timestamptz + ((v_seed - 1) * interval '60 days');
    v_last_at := v_now - interval '4 hours';
    perform pg_temp.map_pos_item (v_pos_f, v_cf, v_now - interval '10 days');
    perform pg_temp.map_pos_item (v_pos_r, v_cr, v_now - interval '10 days');
    while exists (select 1 from app.accounting_rederive_spans where completed_at is null) loop
      perform app.run_accounting_work (gen_random_uuid (), 1, null, null);
    end loop;
    v_wdoc_f := null; v_wdoc_r := null; v_wdoc_at := null; v_wdoc_qty := null; v_wdoc_reason := null;
    v_ord_f := null; v_ord_r := null; v_ord_at := null; v_ord_qty := null; v_ord_status := null; v_ord_seq := 0;

    perform pg_temp.pin_time (v_now);
    v_open_at := null;
    if v_seed % 2 = 0 then
      v_open_at := v_last_at;
      perform pg_temp.open_item (v_f,  v_last_at, 4, 10);
      perform pg_temp.open_item (v_r,  v_last_at, 4, 10);
      perform pg_temp.open_item (v_cf, v_last_at, 2, 10);
      perform pg_temp.open_item (v_cr, v_last_at, 2, 10);
      perform pg_temp.certify_now (array[v_f, v_cf, v_r, v_cr]);
    end if;

    for v_op in 1..12 loop
      v_rng := (v_rng * 1103515245 + 12345) % 2147483648;
      v_roll := (v_rng % 11)::integer;

      -- Advance clock: on op 6 with even seed jump +35 days to cross restatement window;
      -- otherwise 25% reuse exact previous timestamp (stress equal-timestamp ordering),
      -- 75% advance 1-2 days.
      if v_op = 6 and v_seed % 2 = 0 then
        v_now := v_now + interval '35 days';
        v_at := v_now - interval '2 hours';
      elsif ((v_rng / 11) % 4) = 0 then
        v_at := v_last_at;
      else
        v_now := v_now + (((v_rng / 44) % 2) + 1) * interval '1 day';
        v_at := v_now - interval '2 hours';
      end if;
      perform pg_temp.pin_time (v_now);
      v_mark := coalesce((select max(id) from app.replay_read_probe), 0);

      v_qty := (((v_rng / 88) % 5) + 1)::numeric;
      v_price := (((v_rng / 440) % 15) + 8)::numeric;

      if v_roll = 0 then
        v_kind := 'purchase';
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.buy (v_f, v_at, v_qty, v_qty * v_price);
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.buy (v_r, v_at, v_qty, v_qty * v_price);
        perform app.replay_probe_clear ();
      elsif v_roll = 1 then
        v_kind := 'backdated_purchase';
        v_at := v_now - ((((v_rng / 13) % 4) + 1) * interval '1 day') - interval '3 hours';
        if v_open_at is not null and v_at < v_open_at then
          v_at := v_open_at;
        end if;
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.buy (v_f, v_at, v_qty, v_qty * v_price);
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.buy (v_r, v_at, v_qty, v_qty * v_price);
        perform app.replay_probe_clear ();
      elsif v_roll = 2 then
        v_kind := 'waste';
        v_wdoc_reason := case when (v_rng % 2) = 0 then 'spoilage' else 'other' end;
        v_wdoc_qty := v_qty + 2;
        v_wdoc_at := v_at;
        perform app.replay_probe_arm (true, 'forced_full');
        v_wdoc_f := pg_temp.waste_doc (v_f, to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), v_wdoc_qty, v_wdoc_reason, null, case when v_wdoc_reason = 'other' then 'diff other' else null end);
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        v_wdoc_r := pg_temp.waste_doc (v_r, to_char(v_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), v_wdoc_qty, v_wdoc_reason, null, case when v_wdoc_reason = 'other' then 'diff other' else null end);
        perform app.replay_probe_clear ();
      elsif v_roll = 3 and v_wdoc_f is not null then
        if ((v_rng / 7) % 2) = 0 then
          v_kind := 'waste_void';
          perform app.replay_probe_arm (true, 'forced_full');
          perform pg_temp.waste_doc (v_f, null, null, null, v_wdoc_f);
          perform app.replay_probe_clear ();
          perform app.replay_probe_arm (true, 'none');
          perform pg_temp.waste_doc (v_r, null, null, null, v_wdoc_r);
          perform app.replay_probe_clear ();
          v_wdoc_f := null; v_wdoc_r := null;
        else
          v_kind := 'waste_reclass';
          v_wdoc_reason := case when v_wdoc_reason = 'spoilage' then 'other' else 'spoilage' end;
          perform app.replay_probe_arm (true, 'forced_full');
          v_wdoc_f := pg_temp.waste_doc (v_f, to_char(v_wdoc_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), v_wdoc_qty, v_wdoc_reason, v_wdoc_f, case when v_wdoc_reason = 'other' then 'diff reclass' else null end);
          perform app.replay_probe_clear ();
          perform app.replay_probe_arm (true, 'none');
          v_wdoc_r := pg_temp.waste_doc (v_r, to_char(v_wdoc_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), v_wdoc_qty, v_wdoc_reason, v_wdoc_r, case when v_wdoc_reason = 'other' then 'diff reclass' else null end);
          perform app.replay_probe_clear ();
        end if;
      elsif v_roll = 4 then
        v_kind := 'count';
        v_at := v_now - interval '1 hour';
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.count_item (v_f, v_at, (v_rng % 5)::numeric);
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.count_item (v_r, v_at, (v_rng % 5)::numeric);
        perform app.replay_probe_clear ();
      elsif v_roll = 5 then
        v_at := v_now - interval '1 hour';
        select coalesce(on_hand_qty, 0) into v_avail from app.item_balances where item_id = v_f;
        if coalesce(v_avail, 0) >= 2 and not exists (select 1 from app.open_deficit_queue where item_id = v_f) then
          v_kind := 'sort';
          v_sort_in := least(v_qty + 1, floor(v_avail));
          perform app.replay_probe_arm (true, 'forced_full');
          perform pg_temp.sort_fish (v_f, v_at, v_sort_in, jsonb_build_array(jsonb_build_object('item_id', v_cf, 'quantity', (v_sort_in - 1)::text)));
          perform app.replay_probe_clear ();
          perform app.replay_probe_arm (true, 'none');
          perform pg_temp.sort_fish (v_r, v_at, v_sort_in, jsonb_build_array(jsonb_build_object('item_id', v_cr, 'quantity', (v_sort_in - 1)::text)));
          perform app.replay_probe_clear ();
        else
          v_kind := 'purchase_for_sort';
          perform app.replay_probe_arm (true, 'forced_full');
          perform pg_temp.buy (v_f, v_at, v_qty + 3, (v_qty + 3) * v_price);
          perform app.replay_probe_clear ();
          perform app.replay_probe_arm (true, 'none');
          perform pg_temp.buy (v_r, v_at, v_qty + 3, (v_qty + 3) * v_price);
          perform app.replay_probe_clear ();
        end if;
      elsif v_roll = 6 or (v_roll in (7, 8, 9) and v_ord_f is null) then
        v_kind := 'order';
        v_ord_seq := v_ord_seq + 1;
        v_ord_f := 'ord-8d-d-' || v_seed || '-' || v_ord_seq || '-f';
        v_ord_r := 'ord-8d-d-' || v_seed || '-' || v_ord_seq || '-r';
        v_ord_at := v_at;
        v_ord_qty := v_qty + 2;
        v_ord_status := 'complete';
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.post_pos_order (v_ord_f, 'shift-8d-d2', v_ord_at, v_pos_f, v_ord_qty, 'complete');
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.post_pos_order (v_ord_r, 'shift-8d-d2', v_ord_at, v_pos_r, v_ord_qty, 'complete');
        perform app.replay_probe_clear ();
      elsif v_roll = 7 and v_ord_status = 'complete' and v_ord_qty >= 2 then
        v_kind := 'partial_return';
        v_ord_qty := v_ord_qty - 1;
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.post_pos_order (v_ord_f, 'shift-8d-d2', v_ord_at, v_pos_f, v_ord_qty, 'complete');
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.post_pos_order (v_ord_r, 'shift-8d-d2', v_ord_at, v_pos_r, v_ord_qty, 'complete');
        perform app.replay_probe_clear ();
      elsif v_roll = 8 and v_ord_status in ('complete', 'made') then
        v_kind := 'full_return';
        if v_ord_status = 'complete' then
          perform app.replay_probe_arm (true, 'forced_full');
          perform pg_temp.post_pos_order (v_ord_f, 'shift-8d-d2', v_ord_at, v_pos_f, v_ord_qty, 'canceled');
          perform app.replay_probe_clear ();
          perform app.replay_probe_arm (true, 'none');
          perform pg_temp.post_pos_order (v_ord_r, 'shift-8d-d2', v_ord_at, v_pos_r, v_ord_qty, 'canceled');
          perform app.replay_probe_clear ();
        end if;
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.decide_order (v_ord_f, 'not_made');
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.decide_order (v_ord_r, 'not_made');
        perform app.replay_probe_clear ();
        v_ord_f := null; v_ord_r := null; v_ord_status := null;
      elsif v_roll = 9 and v_ord_status = 'complete' then
        v_kind := 'order_reclass';
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.post_pos_order (v_ord_f, 'shift-8d-d2', v_ord_at, v_pos_f, v_ord_qty, 'canceled');
        perform pg_temp.decide_order (v_ord_f, 'made');
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.post_pos_order (v_ord_r, 'shift-8d-d2', v_ord_at, v_pos_r, v_ord_qty, 'canceled');
        perform pg_temp.decide_order (v_ord_r, 'made');
        perform app.replay_probe_clear ();
        v_ord_status := 'made';
      else
        v_kind := 'opening_price_and_certify';
        select id into v_op_f from app.item_opening_prices where item_id = v_f and superseded_change_id is null;
        select id into v_op_r from app.item_opening_prices where item_id = v_r and superseded_change_id is null;
        perform app.set_item_opening_price (gen_random_uuid (), v_f, v_price, null, v_op_f, 'kg|fish_mixed||');
        perform app.set_item_opening_price (gen_random_uuid (), v_r, v_price, null, v_op_r, 'kg|fish_mixed||');
        perform app.replay_probe_arm (true, 'forced_full');
        perform pg_temp.certify_now (array[v_f, v_cf]);
        perform app.replay_probe_clear ();
        perform app.replay_probe_arm (true, 'none');
        perform pg_temp.certify_now (array[v_r, v_cr]);
        perform app.replay_probe_clear ();
      end if;

      v_last_at := v_at;
      v_total_ops := v_total_ops + 1;

      v_cls := pg_temp.gen_classify (v_mark, array[v_r, v_cr]);
      insert into t_gen_steps values (v_seed, v_op, v_kind, v_cls ->> 'cls', v_cls -> 'cuts');

      v_sf := pg_temp.snapshot_state (array[v_f, v_cf]);
      v_sr := pg_temp.snapshot_state (array[v_r, v_cr]);
      if v_sr <> v_sf then
        select string_agg(k || ': FULL=' || (v_sf -> k)::text || ' ||| RES=' || (v_sr -> k)::text, ' ### ') into v_diff_keys
        from jsonb_object_keys(v_sf) k
        where (v_sf -> k) is distinct from (v_sr -> k);
        raise exception 'DIFF FAIL seed=% op=% kind=% diff=%', v_seed, v_op, v_kind, v_diff_keys;
      end if;
    end loop;

    select coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb)
    into v_audit_problems
    from app.audit_accounting_state () r;
    if v_audit_problems <> '[]'::jsonb then
      raise exception 'F3 AUDIT FAIL after 7e seed=%: %', v_seed, v_audit_problems::text;
    end if;
    v_audit_seeds := v_audit_seeds + 1;
  end loop;

  insert into t_fix1_g11 values ('7e_diff', jsonb_build_object('seeds', 40, 'total_ops', v_total_ops));
  insert into t_fix1_g11 values ('7e_audit', jsonb_build_object('audited_seeds', v_audit_seeds, 'problems', 0));
end;
$g11_7e$;

-- 7e2: scripted seeds 41-44. A partial return of an order that is already closed
-- (outside the restatement window), then its reclassification, then its full
-- return; each step runs forced_full on one item and resumed on the other, and
-- the complete state is compared after every step.
create function pg_temp.gen_finish (
  p_seed integer,
  p_op integer,
  p_kind text,
  p_mark bigint,
  p_f uuid,
  p_r uuid
) returns void language plpgsql as $$
declare
  v_cls jsonb := pg_temp.gen_classify (p_mark, array[p_r]);
  v_sf jsonb;
  v_sr jsonb;
  v_diff text;
begin
  insert into t_gen_steps values (p_seed, p_op, p_kind, v_cls ->> 'cls', v_cls -> 'cuts');
  v_sf := pg_temp.snapshot_state (array[p_f]);
  v_sr := pg_temp.snapshot_state (array[p_r]);
  if v_sr <> v_sf then
    select string_agg(k || ': FULL=' || (v_sf -> k)::text || ' ||| RES=' || (v_sr -> k)::text, ' ### ') into v_diff
    from jsonb_object_keys(v_sf) k
    where (v_sf -> k) is distinct from (v_sr -> k);
    raise exception 'SCRIPTED DIFF FAIL seed=% op=% kind=% diff=%', p_seed, p_op, p_kind, v_diff;
  end if;
end;
$$;

do $g11_7e2$
declare
  v_seed integer;
  v_f uuid;
  v_r uuid;
  v_pos_f text;
  v_pos_r text;
  v_ord_f text;
  v_ord_r text;
  v_t0 timestamptz;
  v_mark bigint;
  v_op integer;
  v_steps integer := 0;
  v_audit_problems jsonb;
  v_audit_seeds integer := 0;
begin
  for v_seed in 41..44 loop
    v_f := ('8d000000-0000-4000-8000-00007e' || lpad(v_seed::text, 4, '0') || '01')::uuid;
    v_r := ('8d000000-0000-4000-8000-00007e' || lpad(v_seed::text, 4, '0') || '02')::uuid;
    v_pos_f := 'pos-8d-diff-' || v_seed::text || '-f';
    v_pos_r := 'pos-8d-diff-' || v_seed::text || '-r';
    v_ord_f := 'ord-8d-d-' || v_seed::text || '-1-f';
    v_ord_r := 'ord-8d-d-' || v_seed::text || '-1-r';
    v_t0 := '2036-01-01 12:00:00+00'::timestamptz + ((v_seed - 41) * interval '120 days');
    v_op := 0;

    perform pg_temp.mk_item (v_f, 'Scripted ' || v_seed || ' f', 10, 'seafood', null);
    perform pg_temp.mk_item (v_r, 'Scripted ' || v_seed || ' r', 10, 'seafood', null);
    perform pg_temp.map_pos_item (v_pos_f, v_f, v_t0 - interval '10 days');
    perform pg_temp.map_pos_item (v_pos_r, v_r, v_t0 - interval '10 days');
    perform pg_temp.pin_time (v_t0);
    perform pg_temp.open_item (v_f, v_t0 - interval '4 hours', 8, 10);
    perform pg_temp.open_item (v_r, v_t0 - interval '4 hours', 8, 10);
    if v_seed in (41, 43, 44) then
      perform pg_temp.certify_now (array[v_f, v_r]);
    end if;

    -- 1. the order, inside the window
    v_op := v_op + 1;
    v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
    perform pg_temp.gen_both (
      format('select pg_temp.post_pos_order (%L, %L, %L, %L, %s, %L)', v_ord_f, 'shift-8d-d2', v_t0 - interval '2 hours', v_pos_f, 5, 'complete'),
      format('select pg_temp.post_pos_order (%L, %L, %L, %L, %s, %L)', v_ord_r, 'shift-8d-d2', v_t0 - interval '2 hours', v_pos_r, 5, 'complete')
    );
    perform pg_temp.gen_finish (v_seed, v_op, 'order', v_mark, v_f, v_r);

    if v_seed in (41, 43, 44) then
      v_op := v_op + 1;
      v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
      perform pg_temp.gen_both (
        format('select pg_temp.certify_now (array[%L::uuid])', v_f),
        format('select pg_temp.certify_now (array[%L::uuid])', v_r)
      );
      perform pg_temp.gen_finish (v_seed, v_op, 'certify', v_mark, v_f, v_r);
    end if;

    -- the order is now closed: the clock moves 40 days on
    perform pg_temp.pin_time (v_t0 + interval '40 days');

    if v_seed = 44 then
      v_op := v_op + 1;
      v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
      perform pg_temp.gen_both (
        format('select pg_temp.buy (%L::uuid, %L::timestamptz, 3, 36)', v_f, v_t0 + interval '30 days'),
        format('select pg_temp.buy (%L::uuid, %L::timestamptz, 3, 36)', v_r, v_t0 + interval '30 days')
      );
      perform pg_temp.gen_finish (v_seed, v_op, 'backdated_purchase', v_mark, v_f, v_r);
    end if;

    -- 2. partial return of the closed order
    v_op := v_op + 1;
    v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
    perform pg_temp.gen_both (
      format('select pg_temp.post_pos_order (%L, %L, %L, %L, %s, %L)', v_ord_f, 'shift-8d-d2', v_t0 - interval '2 hours', v_pos_f, 4, 'complete'),
      format('select pg_temp.post_pos_order (%L, %L, %L, %L, %s, %L)', v_ord_r, 'shift-8d-d2', v_t0 - interval '2 hours', v_pos_r, 4, 'complete')
    );
    perform pg_temp.gen_finish (v_seed, v_op, 'partial_return', v_mark, v_f, v_r);

    if v_seed in (43, 44) then
      v_op := v_op + 1;
      v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
      perform pg_temp.gen_both (
        format('select pg_temp.certify_now (array[%L::uuid])', v_f),
        format('select pg_temp.certify_now (array[%L::uuid])', v_r)
      );
      perform pg_temp.gen_finish (v_seed, v_op, 'certify', v_mark, v_f, v_r);
    end if;

    -- 3. reclassification of the closed order (cancelled, then decided made)
    perform pg_temp.pin_time (v_t0 + interval '41 days');
    v_op := v_op + 1;
    v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
    perform pg_temp.gen_both (
      format('select pg_temp.post_pos_order (%L, %L, %L, %L, %s, %L)', v_ord_f, 'shift-8d-d2', v_t0 - interval '2 hours', v_pos_f, 4, 'canceled'),
      format('select pg_temp.post_pos_order (%L, %L, %L, %L, %s, %L)', v_ord_r, 'shift-8d-d2', v_t0 - interval '2 hours', v_pos_r, 4, 'canceled')
    );
    perform pg_temp.gen_both (
      format('select pg_temp.decide_order (%L, %L)', v_ord_f, 'made'),
      format('select pg_temp.decide_order (%L, %L)', v_ord_r, 'made')
    );
    perform pg_temp.gen_finish (v_seed, v_op, 'order_reclass', v_mark, v_f, v_r);

    -- 4. full return of the closed order
    perform pg_temp.pin_time (v_t0 + interval '42 days');
    v_op := v_op + 1;
    v_mark := coalesce((select max(id) from app.replay_read_probe), 0);
    perform pg_temp.gen_both (
      format('select pg_temp.decide_order (%L, %L)', v_ord_f, 'not_made'),
      format('select pg_temp.decide_order (%L, %L)', v_ord_r, 'not_made')
    );
    perform pg_temp.gen_finish (v_seed, v_op, 'full_return', v_mark, v_f, v_r);

    v_steps := v_steps + v_op;

    select coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb)
    into v_audit_problems
    from app.audit_accounting_state () r;
    if v_audit_problems <> '[]'::jsonb then
      raise exception 'F3 AUDIT FAIL after 7e2 seed=%: %', v_seed, v_audit_problems::text;
    end if;
    v_audit_seeds := v_audit_seeds + 1;
  end loop;

  insert into t_fix1_g11 values ('7e2_scripted', jsonb_build_object('seeds', 4, 'steps', v_steps));
  insert into t_fix1_g11 values ('7e2_audit', jsonb_build_object('audited_seeds', v_audit_seeds, 'problems', 0));
end;
$g11_7e2$;

create temp table t_rule2 as
select
  coalesce(
    nullif(current_setting('app.idem_walk_count', true), ''),
    '0'
  )::bigint as walks,
  coalesce(
    nullif(current_setting('app.idem_empty_runs', true), ''),
    '0'
  )::bigint as empty_runs,
  neg.neg_b8,
  neg.neg_b9_loud,
  neg.neg_b9_waste,
  neg.neg_b9_silent
from
  t_rule2_neg neg;

select
  set_config('app.idem_wrapper_active', 'off', true);

drop function app.replay_execute (uuid[], jsonb, uuid, boolean);

drop function app.replay_idem_snapshot (uuid[]);

alter function app.replay_execute_impl (uuid[], jsonb, uuid, boolean)
rename to replay_execute;

select
  diag (
    'rule2 wrapper: walks=' || (
      select
        walks
      from
        t_rule2
    )::text || ' empty_standalone_runs=' || (
      select
        empty_runs
      from
        t_rule2
    )::text || e'\nneg_b8: ' || (
      select
        (neg_b8 ->> 'violation')
      from
        t_rule2
    ) || e'\nneg_b9_loud: ' || (
      select
        (neg_b9_loud ->> 'violation')
      from
        t_rule2
    ) || e'\nneg_b9_waste: ' || (
      select
        (neg_b9_waste ->> 'violation')
      from
        t_rule2
    ) || e'\nneg_b9_silent: ' || left(
      (
        select
          (neg_b9_silent ->> 'violation')
        from
          t_rule2
      ),
      300
    )
  );

select
  ok (
    (
      select
        walks >= 500
      from
        t_rule2
    ),
    '[Rule2-idem-walks] every write walk in B8, B9, 480 random ops, and 4 scripted seeds is idempotent on forced-full re-walk'
  );

select
  is (
    (
      select
        jsonb_build_array(
          neg_b8 -> 'caught',
          neg_b9_loud -> 'caught',
          neg_b9_waste -> 'caught',
          neg_b9_silent -> 'caught'
        )
      from
        t_rule2
    ),
    '[true,true,true,true]'::jsonb,
    '[Rule2-idem-negative] wrapper catches pre-round-2 B8 and pre-round-3 B9 (loud order, loud waste, and silent mutation)'
  );

select
  diag (
    'generator classes: ' || (
      select
        coalesce(jsonb_object_agg(cls, n), '{}'::jsonb)::text
      from
        (
          select
            cls,
            count(*) as n
          from
            t_gen_steps
          group by
            cls
        ) c
    ) || e'\nscripted: ' || (
      select
        coalesce(
          jsonb_agg(
            jsonb_build_array(seed, op, kind, cls)
            order by
              seed,
              op
          ),
          '[]'::jsonb
        )::text
      from
        t_gen_steps
      where
        seed > 40
    )
  );

select
  ok (
    (
      select
        coalesce(
          sum(n) filter (
            where
              cls = 'full'
          ),
          0
        ) >= 25
        and coalesce(
          sum(n) filter (
            where
              cls = 'forward'
          ),
          0
        ) >= 90
        and coalesce(
          sum(n) filter (
            where
              cls = 'resumed'
          ),
          0
        ) >= 200
        and coalesce(
          sum(n) filter (
            where
              cls = 'resumed_empty'
          ),
          0
        ) >= 90
      from
        (
          select
            cls,
            count(*) as n
          from
            t_gen_steps
          group by
            cls
        ) c
    ),
    '[Fix2-7e-classes] the generator covers every class: full >= 25, forward >= 90, resumed >= 200, resumed-with-empty-suffix >= 90 steps'
  );

select
  is (
    (
      select
        jsonb_build_array(
          (
            select
              val
            from
              t_fix1_g11
            where
              k = '7e2_scripted'
          ),
          (
            select
              count(*)
            from
              t_gen_steps
            where
              seed > 40
              and kind in ('partial_return', 'order_reclass', 'full_return')
              and cls = 'resumed'
          )
        )
    ),
    '[{"seeds":4,"steps":22},12]'::jsonb,
    '[Fix2-7e-scripted] four scripted seeds (partial return of a closed order, then reclassification, then full return) match full vs resumed after every step, and their return steps resume from a cut'
  );

-- 7f-1 (L5a): Equal timestamps with distinct event_position/piece_position on resume.
do $g11_7f1$
declare
  v_f uuid := '8d000000-0000-4000-8000-000000110711';
  v_r uuid := '8d000000-0000-4000-8000-000000110712';
  v_cp bigint;
  v_fp jsonb;
  v_rp jsonb;
begin
  perform pg_temp.mk_item (v_f, '7f1 equal ts full', 10);
  perform pg_temp.mk_item (v_r, '7f1 equal ts res', 10);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_f, '2026-10-01 08:00:00+00', 2, 10);
  perform pg_temp.open_item (v_r, '2026-10-01 08:00:00+00', 2, 10);
  perform pg_temp.certify_now (array[v_f, v_r]);
  v_cp := pg_temp.latest_valid_cp (v_r);

  -- Three operations at the EXACT same instant 2026-10-03 10:00:00+00 (distinct event_position & piece_position).
  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform pg_temp.waste_doc (v_f, '2026-10-03T10:00:00Z', 3, 'spoilage');
  perform pg_temp.waste_doc (v_r, '2026-10-03T10:00:00Z', 3, 'spoilage');
  perform pg_temp.waste_doc (v_f, '2026-10-03T10:00:00Z', 4, 'other', null, 'second equal-ts waste');
  perform pg_temp.waste_doc (v_r, '2026-10-03T10:00:00Z', 4, 'other', null, 'second equal-ts waste');
  perform pg_temp.buy (v_f, '2026-10-03 10:00:00+00', 5, 100);
  perform pg_temp.buy (v_r, '2026-10-03 10:00:00+00', 5, 100);

  -- Backdate purchase at Day 2 -> resumes from CP1 across all equal-timestamp pieces!
  perform pg_temp.pin_time ('2026-10-04 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_f, '2026-10-02 10:00:00+00', 3, 90);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_r, '2026-10-02 10:00:00+00', 3, 90);
  perform app.replay_probe_clear ();
  select jsonb_build_object('selected_cuts', p.selected_cuts, 'processed_pieces', p.processed_pieces, 'prefix_rows', p.prefix_rows) into v_rp
  from app.replay_read_probe p order by p.id desc limit 1;

  insert into t_fix1_g11 values ('7f_equal_ts', jsonb_build_array(
    (v_rp -> 'selected_cuts' -> 0 ->> 'checkpoint_id')::bigint = v_cp,
    (v_rp ->> 'prefix_rows')::bigint = 0,
    pg_temp.trace_is_exact_suffix (v_fp, v_rp, array[v_f], array[v_r]),
    pg_temp.snapshot_state (array[v_r]) = pg_temp.snapshot_state (array[v_f])
  ));
end;
$g11_7f1$;

-- 7f-2 (L5b): Two overlapping sorts S1(raw,sizeA) at Day 5 and S2(raw,sizeB) at Day 7
--             requiring multi-iteration transitive demotion.
do $g11_7f2$
declare
  v_raw_f uuid := '8d000000-0000-4000-8000-000000110721';
  v_sa_f  uuid := '8d000000-0000-4000-8000-000000110722';
  v_sb_f  uuid := '8d000000-0000-4000-8000-000000110723';
  v_raw_r uuid := '8d000000-0000-4000-8000-000000110724';
  v_sa_r  uuid := '8d000000-0000-4000-8000-000000110725';
  v_sb_r  uuid := '8d000000-0000-4000-8000-000000110726';
  v_cp3_raw bigint;
  v_cp3_sa bigint;
  v_cp6_sb bigint;
  v_fp jsonb;
  v_rp jsonb;
begin
  perform pg_temp.mk_item (v_raw_f, '7f2 raw f', null, 'fish_mixed', null);
  perform pg_temp.mk_item (v_sa_f,  '7f2 sa f',  10,   'fish_size', v_raw_f);
  perform pg_temp.mk_item (v_sb_f,  '7f2 sb f',  10,   'fish_size', v_raw_f);
  perform pg_temp.mk_item (v_raw_r, '7f2 raw r', null, 'fish_mixed', null);
  perform pg_temp.mk_item (v_sa_r,  '7f2 sa r',  10,   'fish_size', v_raw_r);
  perform pg_temp.mk_item (v_sb_r,  '7f2 sb r',  10,   'fish_size', v_raw_r);

  perform pg_temp.pin_time ('2026-10-01 12:00:00+00');
  perform pg_temp.open_item (v_raw_f, '2026-10-01 08:00:00+00', 30, 10);
  perform pg_temp.open_item (v_sa_f,  '2026-10-01 08:00:00+00', 2, 10);
  perform pg_temp.open_item (v_sb_f,  '2026-10-01 08:00:00+00', 2, 10);
  perform pg_temp.open_item (v_raw_r, '2026-10-01 08:00:00+00', 30, 10);
  perform pg_temp.open_item (v_sa_r,  '2026-10-01 08:00:00+00', 2, 10);
  perform pg_temp.open_item (v_sb_r,  '2026-10-01 08:00:00+00', 2, 10);
  perform pg_temp.certify_now (array[v_raw_f, v_sa_f, v_sb_f, v_raw_r, v_sa_r, v_sb_r]);

  perform pg_temp.pin_time ('2026-10-03 12:00:00+00');
  perform pg_temp.buy (v_raw_f, '2026-10-03 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_f,  '2026-10-03 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_raw_r, '2026-10-03 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_r,  '2026-10-03 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_raw_f, v_sa_f, v_raw_r, v_sa_r]);
  v_cp3_raw := pg_temp.latest_valid_cp (v_raw_r);
  v_cp3_sa  := pg_temp.latest_valid_cp (v_sa_r);

  -- Day 5: S1(raw -> sizeA)
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.sort_fish (v_raw_f, '2026-10-05 10:00:00+00', 10, jsonb_build_array(jsonb_build_object('item_id', v_sa_f, 'quantity', '9')));
  perform pg_temp.sort_fish (v_raw_r, '2026-10-05 10:00:00+00', 10, jsonb_build_array(jsonb_build_object('item_id', v_sa_r, 'quantity', '9')));

  -- Day 6: certify sizeB cut between S1(Day 5) and S2(Day 7).
  perform pg_temp.pin_time ('2026-10-06 12:00:00+00');
  perform pg_temp.buy (v_sb_f, '2026-10-06 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_r, '2026-10-06 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_sb_f, v_sb_r]);
  v_cp6_sb := pg_temp.latest_valid_cp (v_sb_r);

  -- Day 7: S2(raw -> sizeB)
  perform pg_temp.pin_time ('2026-10-07 12:00:00+00');
  perform pg_temp.sort_fish (v_raw_f, '2026-10-07 10:00:00+00', 10, jsonb_build_array(jsonb_build_object('item_id', v_sb_f, 'quantity', '9')));
  perform pg_temp.sort_fish (v_raw_r, '2026-10-07 10:00:00+00', 10, jsonb_build_array(jsonb_build_object('item_id', v_sb_r, 'quantity', '9')));

  -- Day 8: forward buys + Day-8 cuts on all 3 items.
  perform pg_temp.pin_time ('2026-10-08 12:00:00+00');
  perform pg_temp.buy (v_raw_f, '2026-10-08 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_f,  '2026-10-08 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_f,  '2026-10-08 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_raw_r, '2026-10-08 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sa_r,  '2026-10-08 08:00:00+00', 1, 10);
  perform pg_temp.buy (v_sb_r,  '2026-10-08 08:00:00+00', 1, 10);
  perform pg_temp.certify_now (array[v_raw_f, v_sa_f, v_sb_f, v_raw_r, v_sa_r, v_sb_r]);

  -- Day 10: backdate on sizeA at Day 4 -> iter 1 demotes raw < S1(Day 5) to cp3_raw,
  --         iter 2 sees S2(Day 7) straddling raw(Day 3) and sizeB(Day 8) -> demotes sizeB to cp6_sb!
  perform pg_temp.pin_time ('2026-10-10 12:00:00+00');
  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_sa_f, '2026-10-04 10:00:00+00', 5, 125);
  perform app.replay_probe_clear ();
  select jsonb_build_object('processed_pieces', p.processed_pieces, 'selected_cuts', p.selected_cuts) into v_fp
  from app.replay_read_probe p order by p.id desc limit 1;

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_sa_r, '2026-10-04 10:00:00+00', 5, 125);
  perform app.replay_probe_clear ();
  select jsonb_build_object('selected_cuts', p.selected_cuts, 'processed_pieces', p.processed_pieces, 'prefix_rows', p.prefix_rows) into v_rp
  from app.replay_read_probe p order by p.id desc limit 1;

  insert into t_fix1_g11 values ('7f_overlap_sorts', jsonb_build_array(
    (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(v_rp -> 'selected_cuts') e where (e ->> 'item_id')::uuid = v_raw_r) = v_cp3_raw,
    (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(v_rp -> 'selected_cuts') e where (e ->> 'item_id')::uuid = v_sa_r) = v_cp3_sa,
    (select (e ->> 'checkpoint_id')::bigint from jsonb_array_elements(v_rp -> 'selected_cuts') e where (e ->> 'item_id')::uuid = v_sb_r) = v_cp6_sb,
    (v_rp ->> 'prefix_rows')::bigint = 0,
    pg_temp.trace_is_exact_suffix (v_fp, v_rp, array[v_raw_f, v_sa_f, v_sb_f], array[v_raw_r, v_sa_r, v_sb_r]),
    pg_temp.snapshot_state (array[v_raw_r, v_sa_r, v_sb_r]) = pg_temp.snapshot_state (array[v_raw_f, v_sa_f, v_sb_f])
  ));
end;
$g11_7f2$;

-- 7f-3 (B3b): Movement inserted via forward apply_outflow_movement (record_sort)
--             at the EXACT cut_occurred_at of a valid checkpoint is NEVER missed
--             because replay_bind_resume's sm.id > max_movement_id watermark rejects it.
do $g11_7f3$
declare
  v_raw_f uuid := '8d000000-0000-4000-8000-000000110731';
  v_sa_f  uuid := '8d000000-0000-4000-8000-000000110732';
  v_raw_r uuid := '8d000000-0000-4000-8000-000000110733';
  v_sa_r  uuid := '8d000000-0000-4000-8000-000000110734';
  v_cp_raw bigint;
  v_selected_cp bigint;
begin
  perform pg_temp.mk_item (v_raw_f, '7f3 raw f', null, 'fish_mixed', null);
  perform pg_temp.mk_item (v_sa_f,  '7f3 sa f',  10,   'fish_size', v_raw_f);
  perform pg_temp.mk_item (v_raw_r, '7f3 raw r', null, 'fish_mixed', null);
  perform pg_temp.mk_item (v_sa_r,  '7f3 sa r',  10,   'fish_size', v_raw_r);

  -- Day 5 09:00: purchase +10@10 -> certify CP_raw at exact 2026-10-05 09:00:00+00 (10 / 100).
  perform pg_temp.pin_time ('2026-10-05 12:00:00+00');
  perform pg_temp.buy (v_raw_f, '2026-10-05 09:00:00+00', 10, 100);
  perform pg_temp.buy (v_raw_r, '2026-10-05 09:00:00+00', 10, 100);
  perform pg_temp.certify_now (array[v_raw_f, v_raw_r]);
  v_cp_raw := pg_temp.latest_valid_cp (v_raw_r);

  -- At EXACT cut_occurred_at 2026-10-05 09:00:00+00: forward record_sort takes 4 kg -> on_hand = 6/60!
  perform pg_temp.sort_fish (v_raw_f, '2026-10-05 09:00:00+00', 4, jsonb_build_array(jsonb_build_object('item_id', v_sa_f, 'quantity', '4')));
  perform pg_temp.sort_fish (v_raw_r, '2026-10-05 09:00:00+00', 4, jsonb_build_array(jsonb_build_object('item_id', v_sa_r, 'quantity', '4')));

  -- Day 7: forward buy at Day 7 + backdated buy at Day 6 -> replay runs on raw;
  -- must reject v_cp_raw via sm.id > max_movement_id watermark and NEVER miss the Day 5 09:00 sort_out!
  perform pg_temp.pin_time ('2026-10-07 12:00:00+00');
  perform pg_temp.buy (v_raw_f, '2026-10-07 09:00:00+00', 2, 40);
  perform pg_temp.buy (v_raw_r, '2026-10-07 09:00:00+00', 2, 40);

  perform app.replay_probe_arm (true, 'forced_full');
  perform pg_temp.buy (v_raw_f, '2026-10-06 09:00:00+00', 2, 30);
  perform app.replay_probe_clear ();

  delete from app.replay_read_probe;
  perform app.replay_probe_arm (true, 'none');
  perform pg_temp.buy (v_raw_r, '2026-10-06 09:00:00+00', 2, 30);
  perform app.replay_probe_clear ();
  select (e ->> 'checkpoint_id')::bigint into v_selected_cp
  from app.replay_read_probe p, jsonb_array_elements(p.selected_cuts) e
  where (e ->> 'item_id')::uuid = v_raw_r
  order by p.id desc limit 1;

  insert into t_fix1_g11 values ('7f_exact_cut', jsonb_build_array(
    v_selected_cp is distinct from v_cp_raw,
    (select on_hand_qty from app.item_balances where item_id = v_raw_r) = 10,
    (select on_hand_value from app.item_balances where item_id = v_raw_r) = 130,
    pg_temp.snapshot_state (array[v_raw_r, v_sa_r]) = pg_temp.snapshot_state (array[v_raw_f, v_sa_f])
  ));
end;
$g11_7f3$;

select
  diag (
    'oracle groups: ' || (
      select
        (val -> 'groups')::text
      from
        t_fix1_g11
      where
        k = '7d_oracle'
    )
  );

select
  is (
    (
      select
        val -> 'all_detected'
      from
        t_fix1_g11
      where
        k = '7d_oracle'
    ),
    'true'::jsonb,
    '[Fix1-7d-oracle] snapshot_state detects single-field mutations across every C1 state group'
  );

select
  is (
    (
      select
        val
      from
        t_trace_selftest
    ),
    '[true,false,false,false,true,false,false,false]'::jsonb,
    '[Fix2-trace-comparator] trace_is_exact_suffix passes the exact suffix and fails a missing first row, an empty result, an extra prefix row, a missing cut entry, and an unmapped item in either trace'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_g11
      where
        k = '7e_diff'
    ),
    '{"seeds":40,"total_ops":480}'::jsonb,
    '[Fix1-7e-diff] 40-seed x 12-op differential test matches full vs resumed after every operation'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_g11
      where
        k = '7e_audit'
    ),
    '{"audited_seeds":40,"problems":0}'::jsonb,
    '[F3-7e-audit] app.audit_accounting_state() returns 0 problems at the end of all 40 seeded differential sequences'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_g11
      where
        k = '7e2_audit'
    ),
    '{"audited_seeds":4,"problems":0}'::jsonb,
    '[F3-7e2-audit] app.audit_accounting_state() returns 0 problems at the end of all 4 scripted differential sequences'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_g11
      where
        k = '7f_equal_ts'
    ),
    '[true,true,true,true]'::jsonb,
    '[Fix1-7f-equal-ts] equal timestamps with distinct positions on resume match full and trace suffix'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_g11
      where
        k = '7f_overlap_sorts'
    ),
    '[true,true,true,true,true,true]'::jsonb,
    '[Fix1-7f-overlap-sorts] overlapping S1(raw,sizeA) and S2(raw,sizeB) transitively demote and match full'
  );

select
  is (
    (
      select
        val
      from
        t_fix1_g11
      where
        k = '7f_exact_cut'
    ),
    '[true,true,true,true]'::jsonb,
    '[Fix1-7f-exact-cut] movement inserted at exact cut_occurred_at is never missed by resume watermark'
  );

select
  *
from
  finish ();

rollback;
