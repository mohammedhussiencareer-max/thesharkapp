-- PR 63 round 8k: replay determinism (R0), closed-day immutability (C0),
-- audit coverage (A0), and LATER 1-4 from round 8j review.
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
    '8f000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-8k@theshark.test',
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
  ('8f000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"8f000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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

-- The first test seeds 25.00 on one side only. G0 names exactly that value, and
-- any other difference counts as a problem.
create function pg_temp.audit_count () returns bigint language sql as $$
  select count(*) from app.audit_accounting_state () a
  where (a.check_name, a.found) is distinct from ('ledger_unbalanced', '25.00');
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

-- Full R0 snapshot: movement count + exact ordered projection + balance + period_revisions
create function pg_temp.item_snapshot (p_item uuid) returns jsonb language sql as $$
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
      from app.stock_movements sm
      where sm.item_id = p_item
    ), ''),
    'rev_cnt', (select count(*) from app.period_revisions pr where pr.item_id = p_item),
    'rev_digest', coalesce((
      select md5(string_agg(
        concat_ws('|', pr.id, pr.source_movement_id, pr.bucket, pr.amount),
        E'\n' order by pr.id
      ))
      from app.period_revisions pr
      where pr.item_id = p_item
    ), '')
  );
$$;

-- Check BOTH from-checkpoint replay and from-scratch forced replay inside a subtransaction
-- (rolling back only temporary checkpoint invalidations so live checkpoints stay intact).
create function pg_temp.r0_both_noop (p_item uuid) returns boolean language plpgsql as $$
declare
  v_before jsonb;
  v_after_cp jsonb;
  v_after_full jsonb;
  v_ok boolean := false;
begin
  v_before := pg_temp.item_snapshot (p_item);
  begin
    -- 1. Forced replay from earliest valid checkpoint (no invalidation)
    perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);
    v_after_cp := pg_temp.item_snapshot (p_item);

    -- 2. Forced replay from scratch (invalidate all checkpoints)
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, '8k_r0_forced_full'
    from app.replay_checkpoints cp
    where cp.item_id = p_item
      and not exists (
        select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id
      );

    perform app.replay_execute (array[p_item], '[]'::jsonb, gen_random_uuid (), true);
    v_after_full := pg_temp.item_snapshot (p_item);

    v_ok := (v_before = v_after_cp and v_before = v_after_full);
    raise exception 'r0_rollback';
  exception
    when others then
      if sqlerrm <> 'r0_rollback' then
        raise;
      end if;
  end;
  return v_ok;
end;
$$;

create function pg_temp.sync_pos (p_shifts jsonb, p_orders jsonb) returns void language plpgsql as $$
declare
  v_run_id bigint;
begin
  v_run_id := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run_id, p_shifts, p_orders, null);
  perform app.finish_pos_sync_run (v_run_id, 'ok', '{}'::jsonb, '');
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

create function pg_temp.map_item (p_pos_id text, p_item uuid) returns void language plpgsql as $$
declare
  v_tok text;
  v_cid bigint;
begin
  insert into app.costing_changes (request_id, kind, payload, result)
  values (gen_random_uuid (), 'owner', '{}'::jsonb, '{}'::jsonb)
  returning id into v_cid;

  insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct)
  values ('2000-01-01 00:00:00+00', v_cid, p_item, 0);

  v_tok := app.pos_base_schedule (p_pos_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid (), p_pos_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8k');
  v_tok := app.packaging_base_schedule (p_pos_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid (), p_pos_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8k');
  v_tok := app.pos_base_schedule (p_pos_id, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (
    gen_random_uuid (), p_pos_id, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'),
    v_tok, '8k'
  );
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule ('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule ('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid (), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8k');
  end if;
end;
$$;

-- ============================================================================
-- Fixture items (all activated together on 2026-10-01 08:00):
--   ...0001: B1 repro (attack3b immediate replay + attack3 Jan 25 closed-day check)
--   ...0002: LATER 2 target item B (normal checkpoint cut after historical order)
--   ...0003: LATER 3 same-microsecond multi-run current_date_source item
--   ...0004: LATER 4(a) uncapped negative return credit (F < 0, H = F, K = 0)
--   ...0005: LATER 4(b) post_closed_legs(+25, 'inventory') at qty = 0
--   ...0006: LATER 1 mixed item (direct Branch 0A sort_transfer scoping check)
--   ...0099: anchor item (opening 1@10)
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
    '8f000000-0000-4000-8000-000000000001',
    '8k-b1-item',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000000002',
    '8k-l2-item-b',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000000003',
    '8k-l3-item',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000000004',
    '8k-l4a-uncapped',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000000005',
    '8k-l4b-pcl-zero',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000000006',
    '8k-l1-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000000099',
    '8k-anchor',
    'seafood',
    'kg',
    'daily',
    0
  );

do $$
begin
  perform app.set_item_opening_price (gen_random_uuid (), '8f000000-0000-4000-8000-000000000001', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8f000000-0000-4000-8000-000000000002', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8f000000-0000-4000-8000-000000000003', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8f000000-0000-4000-8000-000000000004', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8f000000-0000-4000-8000-000000000005', 10, null, null, 'kg|seafood||');
  perform app.set_item_opening_price (gen_random_uuid (), '8f000000-0000-4000-8000-000000000006', 10, null, null, 'kg|fish_mixed||');
  perform pg_temp.map_item ('pos-8k-b1', '8f000000-0000-4000-8000-000000000001');
  perform pg_temp.map_item ('pos-8k-l3', '8f000000-0000-4000-8000-000000000003');
end;
$$;

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        '8f000000-0000-4000-8000-000000000099',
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
      '8f000000-0000-4000-8000-000000000001',
      '8f000000-0000-4000-8000-000000000002',
      '8f000000-0000-4000-8000-000000000003',
      '8f000000-0000-4000-8000-000000000004',
      '8f000000-0000-4000-8000-000000000005',
      '8f000000-0000-4000-8000-000000000006'
    ]::uuid[]
  );

select
  pg_temp.drain_accounting ();

create temp table t8k_docs (lbl text primary key, doc_id bigint) on
commit
drop;

-- ============================================================================
-- [8k-L4b] LATER 4(b): post_closed_legs(+25, 'inventory') at qty = 0
--   Under V0, positive value cannot remain on stock at qty = 0.
--   Branch 0B clamps v_eff_total = 0 and posts a -25.00 cost_adjustment in 'cogs'.
--   Conservation: purchases 0 = stock 0 + closed_period(+25) + cost_adjustment(-25) = 0.
-- ============================================================================
do $$
declare
  v_cause uuid := gen_random_uuid ();
begin
  perform app.post_closed_legs (
    v_cause,
    jsonb_build_array(
      jsonb_build_object(
        'item_id', '8f000000-0000-4000-8000-000000000005',
        'quantity', 0,
        'total_cost', 25,
        'bucket', 'inventory',
        'source_kind', 'manual',
        'source_id', '8k-l4b'
      )
    )
  );
end;
$$;

select
  is (
    pg_temp.bal ('8f000000-0000-4000-8000-000000000005'),
    '[0, 0, 0, false]'::jsonb,
    '[8k-L4b] post_closed_legs(+25, inventory) at qty=0 ends at 0/0.00 under V0'
  );

select
  is (
    (
      select
        jsonb_build_array(sm.total_cost::numeric, sm.posting_bucket)
      from
        app.stock_movements sm
      where
        sm.item_id = '8f000000-0000-4000-8000-000000000005'
        and sm.movement_type = 'cost_adjustment'
    ),
    '[-25, "cogs"]'::jsonb,
    '[8k-L4b] post_closed_legs(+25, inventory) at qty=0 spills -25.00 cost_adjustment to cogs'
  );

select
  ok (
    pg_temp.v0_ok ('8f000000-0000-4000-8000-000000000005')
    and pg_temp.r0_both_noop ('8f000000-0000-4000-8000-000000000005')
    and pg_temp.audit_count () = 0,
    '[8k-L4b] V0 holds, R0 forced replay is a no-op, and audit returns 0 rows'
  );

select
  is (
    (
      select
        string_agg(a.found, ',')
      from
        app.audit_accounting_state () a
      where
        a.check_name = 'ledger_unbalanced'
    ),
    '25.00',
    '[G0] the audit names a value that entered the stock on one side only'
  );

-- ============================================================================
-- Day 1 (2026-10-01): Setup for B1 repro (...0001), LATER 2 (...0002),
-- LATER 3 (...0003), and LATER 4(a) (...0004).
-- ============================================================================
do $$
declare
  v_d bigint;
begin
  -- B1 (...0001): exact fresh_attack3 setup
  --   09:00 buy 10@100 (1,000); 11:00 waste W1=10 (-1,000);
  --   11:30 buy 10@10 (100);    12:00 waste W2=10 (-100);
  --   12:30 buy 10@100 (1,000). Total purchases = 2,100.00.
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8k_docs values ('b1_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T12:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8k_docs values ('b1_w2', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000001', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- LATER 2 (...0002): buy 5@10 on Oct 1 so we can later create a valid checkpoint at Oct 15
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000002', 'quantity', '5', 'unit', 'kg', 'amount_paid', '50', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- LATER 3 (...0003): two buys (10@100, 10@10) + waste W3=10 at 11:00 + buy 10@100 at 12:30
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T09:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '1000', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T11:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8k_docs values ('l3_w1', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T11:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T12:30:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000003', 'quantity', '10', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));

  -- LATER 4(a) (...0004): F11a-style negative recognized waste, but with positive shelf value absorbing F!
  --   09:00 waste W4=5 (provisional D1: 5@10=-50, stock -5/-50);
  --   10:00 buy 1@100 (covers 1/10 of D1, A=-90, W4 waste=140, D1=4/40, avg=100, stock -4/-40).
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', '2026-10-01T09:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000004', 'quantity', '5', 'unit', 'kg')))) ->> 'document_id')::bigint;
  insert into t8k_docs values ('l4a_w', v_d);
  perform app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', '2026-10-01T10:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000004', 'quantity', '1', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))));
end;
$$;

-- Oct 15: buy on item B (...0002) and certify a checkpoint at 2026-10-15 12:00 (after Oct 1 10:00)
select
  set_config('app.test_clock', '2026-10-15 12:00:00+00', true);

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2026-10-15T10:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000002',
          'quantity',
          '2',
          'unit',
          'kg',
          'amount_paid',
          '20',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

-- ============================================================================
-- Day 40-43 (2026-11-10 .. 2026-11-13):
--   - B1 (...0001): op1 returns 9 of W1 (Nov 10 12:00), waste 6 (Nov 10 13:00),
--                   op2 returns 5 of W2 (Nov 11 12:00)
--   - LATER 3 (...0003): op3 returns 9 of l3_w1 (Nov 10 12:00), waste 16 (Nov 10 13:00)
--   - LATER 4(a) (...0004): uncapped negative return credit (F = -111, H = -111, K = 0)
-- ============================================================================
select
  set_config('app.test_clock', '2026-11-10 12:00:00+00', true);

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          doc_id::text
        from
          t8k_docs
        where
          lbl = 'b1_w1'
      ),
      'occurred_at',
      '2026-10-01T11:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000001',
          'quantity',
          '1',
          'unit',
          'kg'
        )
      )
    )
  );

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          doc_id::text
        from
          t8k_docs
        where
          lbl = 'l3_w1'
      ),
      'occurred_at',
      '2026-10-01T11:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000003',
          'quantity',
          '1',
          'unit',
          'kg'
        )
      )
    )
  );

-- LATER 4(a) Day 40: closed waste W4: 5 -> 10 (+5@100 = -500, D2: 5/500, W4 waste = 640, stock -9/-540)
do $$
declare v_d bigint;
begin
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8k_docs where lbl = 'l4a_w'),
    'occurred_at', '2026-10-01T09:00:00Z',
    'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000004', 'quantity', '10', 'unit', 'kg'))
  )) ->> 'document_id')::bigint;
  update t8k_docs set doc_id = v_d where lbl = 'l4a_w';
end;
$$;

select
  set_config('app.test_clock', '2026-11-10 13:00:00+00', true);

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'occurred_at',
      '2026-11-10T13:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000001',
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
    gen_random_uuid(),
    jsonb_build_object(
      'occurred_at',
      '2026-11-10T13:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000003',
          'quantity',
          '24',
          'unit',
          'kg'
        )
      )
    )
  );

select
  set_config('app.test_clock', '2026-11-11 12:00:00+00', true);

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          doc_id::text
        from
          t8k_docs
        where
          lbl = 'b1_w2'
      ),
      'occurred_at',
      '2026-10-01T12:00:00Z',
      'reason_code',
      'spoilage',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000001',
          'quantity',
          '5',
          'unit',
          'kg'
        )
      )
    )
  );

-- LATER 4(a) Day 41: partial return W4: 10 -> 6 (4/256 cancels D1 4/40 via Q6: K=-216, COGS +216, W4 waste=384, stock -5/-500)
do $$
declare v_d bigint;
begin
  v_d := (app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', (select doc_id::text from t8k_docs where lbl = 'l4a_w'),
    'occurred_at', '2026-10-01T09:00:00Z',
    'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', '8f000000-0000-4000-8000-000000000004', 'quantity', '6', 'unit', 'kg'))
  )) ->> 'document_id')::bigint;
  update t8k_docs set doc_id = v_d where lbl = 'l4a_w';
end;
$$;

-- LATER 4(a) Day 42: buy 5@1 covers D2 5/500 (A=+495 -> W4 waste = -111, stock 0/0);
--                    then buy 10@50 (500 -> stock 10/500.00, avg 50).
select
  set_config('app.test_clock', '2026-11-12 12:00:00+00', true);

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2026-11-12T09:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000004',
          'quantity',
          '5',
          'unit',
          'kg',
          'amount_paid',
          '5',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2026-11-12T10:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000004',
          'quantity',
          '10',
          'unit',
          'kg',
          'amount_paid',
          '500',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

-- LATER 4(a) Day 43: void W4 (6 -> 0):
--   Recognized waste = -111.00 => receipt = 0 (qty +6), F = -111.00.
--   Shelf value before F = 500.00 >= 111.00 => UNCAPPED: H = -111.00, K = 0.00!
--   Ending stock = 16 / 389.00 (avg = round(389 / 16, 6) = 24.312500).
--   Conservation: purchases 605.00 = stock 389.00 + waste 0.00 + COGS 216.00.
select
  set_config('app.test_clock', '2026-11-13 12:00:00+00', true);

select
  app.record_waste (
    gen_random_uuid(),
    jsonb_build_object(
      'predecessor_id',
      (
        select
          doc_id::text
        from
          t8k_docs
        where
          lbl = 'l4a_w'
      ),
      'lines',
      '[]'::jsonb
    )
  );

select
  is (
    pg_temp.bal ('8f000000-0000-4000-8000-000000000004'),
    '[16, 389, 24.3125, false]'::jsonb,
    '[8k-L4a] uncapped negative return credit (F=-111) lands at stock 16/389.00 (avg 24.3125)'
  );

select
  is (
    (
      select
        jsonb_build_array(
          h.effective_receipt_credit::numeric,
          h.original_signed_source_credit::numeric,
          h.certified_held_effect::numeric,
          h.cap_allocation::numeric
        )
      from
        app.dependent_operation_heads h
      where
        h.item_id = '8f000000-0000-4000-8000-000000000004'
        and h.quantity_intent = 6
    ),
    '[0, -111, -111, 0]'::jsonb,
    '[8k-L4a] uncapped negative return head has receipt=0, F=-111, H=-111, K=0'
  );

select
  ok (
    pg_temp.v0_ok ('8f000000-0000-4000-8000-000000000004')
    and pg_temp.r0_both_noop ('8f000000-0000-4000-8000-000000000004')
    and pg_temp.audit_count () = 0,
    '[8k-L4a] V0 holds, R0 forced replay is a no-op, and audit returns 0 rows'
  );

-- ============================================================================
-- Day 80 (2026-12-20): B1 repro (both fresh_attack3b and fresh_attack3)
--   Authorized historical order R (qty=10 at 2026-10-01 10:00) on ...0001:
--     - Consumes 10@100 purchase -> W1 drops 1000->100 (op1 delta -810.00),
--       W2 rises 100->1000 (op2 delta +450.00).
--     - Stock before Dec 20 = 8 / 350.00.
--     - Canonical publish & replay order applies op1 (Nov 10) BEFORE op2 (Nov 11):
--       * op1 (-810): v_raw=-720, floor at 0 => v_held=-350, cap_offset=+460 (waste), stock 8/0.00.
--       * op2 (+450): v_raw=+450 => v_held=+450, cap_offset=0, stock 8/450.00 (avg 56.25).
--     - Conservation: purchases 2100 = COGS 1000 + waste (10 + 600 + 500 - 460 = 650) + stock 450.
--   Also tests LATER 2 immediately after this historical order in the same tx!
-- ============================================================================
select
  set_config('app.test_clock', '2026-12-20 12:00:00+00', true);

-- Certify a valid checkpoint on item B (...0002) at 2026-10-15 10:00 (after R's ordered_at 2026-10-01 10:00)
create temp table t8k_l2_cp (cp_id bigint) on
commit
drop;

do $$
declare
  v_cp bigint;
begin
  perform app.replay_certify_cut_before (array['8f000000-0000-4000-8000-000000000002'::uuid], '2026-11-01 00:00:00+00');
  select cp.id into v_cp
  from app.replay_checkpoints cp
  where cp.item_id = '8f000000-0000-4000-8000-000000000002'
    and cp.cut_occurred_at >= '2026-10-15 10:00:00+00'
    and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id)
  order by cp.cut_occurred_at desc, cp.id desc
  limit 1;
  if v_cp is null then
    raise exception 'expected valid checkpoint on item B at 2026-10-15';
  end if;
  insert into t8k_l2_cp values (v_cp);
end;
$$;

do $$
begin
  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8k-b1', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(jsonb_build_object(
      'id', 'ord-8k-b1', 'order_number', 9801, 'shift_id', 'sh-8k-b1', 'status', 'complete',
      'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z',
      'subtotal', 1000, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 1000,
      'financial_revision', 1, 'last_financial_operation_key', 'op-8k-b1', 'pos_update_time', '2026-10-01T10:05:00Z',
      'content_hash', repeat('61', 32),
      'lines', jsonb_build_array(
        jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8k-b1', 'item_name', 'pos-8k-b1', 'size_name', null, 'quantity', 10, 'unit_price', 100, 'line_total', 1000, 'options', '[]'::jsonb)
      )
    ))
  );

  delete from app.activation_history_loaded;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select ci.order_id, b.bound_at, ci.id, o.ordered_at
  from app.pos_cost_inputs ci
  join app.pos_orders o on o.id = ci.order_id
  cross join app.activation_history_bound b
  where ci.order_id = 'ord-8k-b1'
  order by ci.input_revision desc
  limit 1;

  perform pg_temp.drain_accounting ();
end;
$$;

-- [8k-L2] Immediately after historical order ord-8k-b1 in the SAME transaction,
-- call finish_closed_cause on item B (...0002): must pick the normal 2026-10-15 checkpoint!
create temp table t8k_l2_res (
  guc_frozen text,
  picked_cp bigint,
  forged_picked_cp bigint
) on
commit
drop;

do $$
declare
  v_guc text;
  v_picked bigint;
  v_forged bigint;
begin
  v_guc := coalesce(current_setting('app.replay_frozen', true), '');

  perform app.finish_closed_cause (gen_random_uuid (), array['8f000000-0000-4000-8000-000000000002'::uuid]);
  select r.checkpoint_id into v_picked
  from ledger_scratch.replay_resume r
  where r.item_id = '8f000000-0000-4000-8000-000000000002';

  -- Also verify forging app.replay_frozen=1 / app.replay_order_at is ignored by replay_bind_resume
  perform set_config('app.replay_frozen', '1', true);
  perform set_config('app.replay_order_at', '2026-10-01 10:00:00+00', true);
  perform app.finish_closed_cause (gen_random_uuid (), array['8f000000-0000-4000-8000-000000000002'::uuid]);
  select r.checkpoint_id into v_forged
  from ledger_scratch.replay_resume r
  where r.item_id = '8f000000-0000-4000-8000-000000000002';
  perform set_config('app.replay_frozen', '', true);
  perform set_config('app.replay_order_at', '', true);

  insert into t8k_l2_res values (v_guc, v_picked, v_forged);
end;
$$;

select
  is (
    (
      select
        guc_frozen
      from
        t8k_l2_res
    ),
    '',
    '[8k-L2] process_order_accounting leaves no stale app.replay_frozen GUC'
  );

select
  is (
    (
      select
        picked_cp
      from
        t8k_l2_res
    ),
    (
      select
        cp_id
      from
        t8k_l2_cp
    ),
    '[8k-L2] finish_closed_cause after historical order in same tx picks normal 2026-10-15 checkpoint'
  );

select
  is (
    (
      select
        forged_picked_cp
      from
        t8k_l2_res
    ),
    (
      select
        cp_id
      from
        t8k_l2_cp
    ),
    '[8k-L2] replay_bind_resume ignores forged app.replay_frozen / app.replay_order_at GUCs'
  );

-- [8k-B1-3b] Immediate forced replay right after Dec 20 (repro fresh_attack3b_immediate_replay.sql)
select
  is (
    pg_temp.bal ('8f000000-0000-4000-8000-000000000001'),
    '[8, 450, 56.25, false]'::jsonb,
    '[8k-B1-3b] Dec 20 balance after historical R is 8/450.00 (avg 56.25)'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements sm
      where
        sm.item_id = '8f000000-0000-4000-8000-000000000001'
    ),
    14::bigint,
    '[8k-B1-3b] Dec 20 has exactly 14 movements before forced replay'
  );

select
  ok (
    (
      select
        min(
          case
            when sm.total_cost < 0 then sm.piece_position
          end
        ) < min(
          case
            when sm.total_cost > 0 then sm.piece_position
          end
        )
        and bool_and(coalesce(sm.event_position, 0) > 0)
      from
        app.stock_movements sm
      where
        sm.item_id = '8f000000-0000-4000-8000-000000000001'
        and sm.dependent_mode = 'current_date_source'
    ),
    '[8k-B1-3b] op1 (-810) precedes op2 (+450) in shared (event_position, piece_position) order'
  );

select
  ok (
    pg_temp.r0_both_noop ('8f000000-0000-4000-8000-000000000001'),
    '[8k-B1-3b] immediate forced replay (both from-checkpoint and from-scratch) is an exact no-op'
  );

select
  is (
    pg_temp.bal ('8f000000-0000-4000-8000-000000000001'),
    '[8, 450, 56.25, false]'::jsonb,
    '[8k-B1-3b] balance remains 8/450.00 (avg 56.25) after forced replay'
  );

select
  is (
    pg_temp.audit_count (),
    0::bigint,
    '[8k-B1-3b] audit_accounting_state() returns 0 rows after Dec 20'
  );

-- ============================================================================
-- [8k-L3] LATER 3: Same-microsecond multi-run grouping in Branch 0A
--   On ...0003 at pinned clock 2026-12-20 12:00:00+00, TWO separate authorized
--   historical orders (ord-8k-l3-1 and ord-8k-l3-2) each post a current_date_source
--   delta for the SAME (item_id, dependent_operation_id) at identical occurred_at!
--   Branch 0A must group by accounting_run_id (not merge both runs), and forced
--   full replay must be an exact no-op.
-- ============================================================================
do $$
begin
  perform pg_temp.sync_pos (
    jsonb_build_array(jsonb_build_object(
      'id', 'sh-8k-l3', 'opened_at', '2026-10-01T07:00:00Z', 'closed_at', '2026-10-01T22:00:00Z',
      'is_active', false, 'pos_update_time', '2026-10-01T22:00:00Z', 'transactions', '[]'::jsonb
    )),
    jsonb_build_array(
      jsonb_build_object(
        'id', 'ord-8k-l3-1', 'order_number', 9802, 'shift_id', 'sh-8k-l3', 'status', 'complete',
        'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:00:00Z',
        'subtotal', 500, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 500,
        'financial_revision', 1, 'last_financial_operation_key', 'op-8k-l3-1', 'pos_update_time', '2026-10-01T10:05:00Z',
        'content_hash', repeat('62', 32),
        'lines', jsonb_build_array(
          jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8k-l3', 'item_name', 'pos-8k-l3', 'size_name', null, 'quantity', 5, 'unit_price', 100, 'line_total', 500, 'options', '[]'::jsonb)
        )
      ),
      jsonb_build_object(
        'id', 'ord-8k-l3-2', 'order_number', 9803, 'shift_id', 'sh-8k-l3', 'status', 'complete',
        'order_type', 'hall', 'payment_type', 'cash', 'ordered_at', '2026-10-01T10:30:00Z',
        'subtotal', 500, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 500,
        'financial_revision', 1, 'last_financial_operation_key', 'op-8k-l3-2', 'pos_update_time', '2026-10-01T10:35:00Z',
        'content_hash', repeat('63', 32),
        'lines', jsonb_build_array(
          jsonb_build_object('line_id', 'l1', 'item_id', 'pos-8k-l3', 'item_name', 'pos-8k-l3', 'size_name', null, 'quantity', 5, 'unit_price', 100, 'line_total', 500, 'options', '[]'::jsonb)
        )
      )
    )
  );

  delete from app.activation_history_loaded;
  insert into app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select ci.order_id, b.bound_at, ci.id, o.ordered_at
  from app.pos_cost_inputs ci
  join app.pos_orders o on o.id = ci.order_id
  cross join app.activation_history_bound b
  where ci.order_id in ('ord-8k-l3-1', 'ord-8k-l3-2')
  order by o.ordered_at, ci.input_revision desc;

  perform pg_temp.drain_accounting ();
end;
$$;

select
  ok (
    (
      select
        count(distinct sm.accounting_run_id) = 2
        and count(distinct sm.occurred_at) = 1
        and count(distinct sm.event_position) = 2
      from
        app.stock_movements sm
      where
        sm.item_id = '8f000000-0000-4000-8000-000000000003'
        and sm.dependent_mode = 'current_date_source'
    ),
    '[8k-L3] two runs at identical pinned occurred_at produce two distinct event_position groups for same op'
  );

select
  ok (
    pg_temp.v0_ok ('8f000000-0000-4000-8000-000000000003')
    and pg_temp.r0_both_noop ('8f000000-0000-4000-8000-000000000003')
    and pg_temp.audit_count () = 0,
    '[8k-L3] same-microsecond multi-run current_date_source replays deterministically with V0 and audit=0'
  );

-- ============================================================================
-- Day 116 (2027-01-25, window_start = 2026-12-21 -> 2026-12-20 is CLOSED!):
--   [8k-B1-3a] Repro fresh_attack3_order_inversion.sql:
--     Ordinary sealed in-window purchases: 1@10 on Jan 24, then 1@10 on Jan 10.
--     Expected: stock = 10 / 470.00 (avg 47.00), ZERO new movements and ZERO
--     new period_revisions on closed day 2026-12-20, audit = 0, R0 no-op!
-- ============================================================================
select
  set_config('app.test_clock', '2027-01-25 12:00:00+00', true);

create temp table t8k_dec20_before (mov_cnt bigint, rev_cnt bigint) on
commit
drop;

insert into
  t8k_dec20_before
select
  (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.item_id = '8f000000-0000-4000-8000-000000000001'
      and sm.occurred_at::date = '2026-12-20'
  ),
  (
    select
      count(*)
    from
      app.period_revisions pr
      join app.stock_movements sm on sm.id = pr.source_movement_id
    where
      pr.item_id = '8f000000-0000-4000-8000-000000000001'
      and sm.occurred_at::date = '2026-12-20'
  );

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2027-01-24T10:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000001',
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
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2027-01-10T10:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000000001',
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
    pg_temp.bal ('8f000000-0000-4000-8000-000000000001'),
    '[10, 470, 47, false]'::jsonb,
    '[8k-B1-3a] Jan 25 sealed in-window purchases leave stock at 10/470.00 (avg 47.00)'
  );

select
  is (
    (
      select
        count(*)
      from
        app.stock_movements sm
      where
        sm.item_id = '8f000000-0000-4000-8000-000000000001'
        and sm.occurred_at::date = '2026-12-20'
    ),
    (
      select
        mov_cnt
      from
        t8k_dec20_before
    ),
    '[8k-B1-3a] C0: zero new movements written onto closed day 2026-12-20'
  );

select
  is (
    (
      select
        count(*)
      from
        app.period_revisions pr
        join app.stock_movements sm on sm.id = pr.source_movement_id
      where
        pr.item_id = '8f000000-0000-4000-8000-000000000001'
        and sm.occurred_at::date = '2026-12-20'
    ),
    (
      select
        rev_cnt
      from
        t8k_dec20_before
    ),
    '[8k-B1-3a] C0: zero new period_revisions written onto closed day 2026-12-20'
  );

select
  ok (
    pg_temp.v0_ok ('8f000000-0000-4000-8000-000000000001')
    and pg_temp.r0_both_noop ('8f000000-0000-4000-8000-000000000001')
    and pg_temp.audit_count () = 0,
    '[8k-B1-3a] V0 holds, R0 forced replay is a no-op, and audit returns 0 rows after Jan 25'
  );

-- ============================================================================
-- [8k-C0-guard] C0 writer assertion test:
--   Attempting to publish a curr_cap_targets delta onto closed day 2026-12-20
--   outside an authorized historical run must raise 55000 instead of writing.
-- ============================================================================
create temp table t8k_c0_probe (sqlstate_got text, errmsg_got text) on
commit
drop;

do $$
declare
  v_op_id bigint;
  v_src_mov bigint;
  v_src_ep bigint;
  v_src_pp integer;
  v_state text := 'NO_ERROR';
  v_msg text := '';
begin
  select sm.dependent_operation_id, sm.id, sm.event_position, sm.piece_position
  into v_op_id, v_src_mov, v_src_ep, v_src_pp
  from app.stock_movements sm
  where sm.item_id = '8f000000-0000-4000-8000-000000000001'
    and sm.dependent_mode = 'current_date_source'
    and sm.total_cost < 0
  order by sm.id
  limit 1;

  begin
    perform app.assert_ledger_write_allowed ();
    perform app.lock_owner_sync_shares ();
    delete from ledger_scratch.recompute_dep_target;
    delete from ledger_scratch.recompute_effect;
    insert into ledger_scratch.recompute_effect (
      movement_id, item_id, movement_type, base_total, unit_cost, cover_total, curr_cap_targets
    ) values (
      v_src_mov,
      '8f000000-0000-4000-8000-000000000001',
      'closed_period'::app.movement_type,
      -810,
      0,
      0,
      jsonb_build_object(
        'operation_id', v_op_id,
        'occurred_at', '2026-12-20 12:00:00+00',
        'event_position', v_src_ep,
        'piece_position', v_src_pp,
        'cogs', 0,
        'waste', 90,
        'count', 0
      )
    );
    perform app.publish_replayed_dependents (gen_random_uuid ());
    raise exception 'unexpected_success';
  exception
    when others then
      v_state := sqlstate;
      v_msg := sqlerrm;
  end;

  insert into t8k_c0_probe values (v_state, v_msg);
end;
$$;

select
  is (
    (
      select
        sqlstate_got
      from
        t8k_c0_probe
    ),
    '55000',
    '[8k-C0-guard] publish_replayed_dependents rejects non-historical closed-day curr_cap_targets with SQLSTATE 55000'
  );

select
  ok (
    (
      select
        errmsg_got like '%C0%'
      from
        t8k_c0_probe
    ),
    '[8k-C0-guard] raised error identifies C0 closed-day immutability violation'
  );

-- ============================================================================
-- [8k-A0-audit] A0 audit checks:
--   Verify audit_accounting_state() catches (a) non-historical closed-day
--   current_date_cap_offset, (b) inverted current_date_source ordering within
--   one run, and (c) dependent_operation_class_amounts.required_amount mismatch.
--   Each probe runs in a rolled-back subtransaction.
-- ============================================================================
create temp table t8k_a0_res (
  caught_closed_mut boolean,
  caught_order_inv boolean,
  caught_req_mismatch boolean
) on
commit
drop;

do $$
declare
  v_op1 bigint;
  v_op2 bigint;
  v_run_id bigint;
  v_new_run bigint;
  v_c1 boolean := false;
  v_c2 boolean := false;
  v_c3 boolean := false;
begin
  select sm.dependent_operation_id, sm.accounting_run_id
  into v_op1, v_run_id
  from app.stock_movements sm
  where sm.item_id = '8f000000-0000-4000-8000-000000000001'
    and sm.dependent_mode = 'current_date_source'
    and sm.total_cost < 0
  order by sm.id limit 1;

  select sm.dependent_operation_id
  into v_op2
  from app.stock_movements sm
  where sm.item_id = '8f000000-0000-4000-8000-000000000001'
    and sm.dependent_mode = 'current_date_source'
    and sm.total_cost > 0
  order by sm.id limit 1;

  -- Probe (a): non-historical run on Jan 25 (window_start = Dec 21) writes current_date_cap_offset at Dec 20
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (gen_random_uuid (), 'probe_a0', '2027-01-25 12:00:00+00', '2026-12-21 00:00:00+00', false)
    returning id into v_new_run;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id,
      dependent_operation_id, dependent_role, dependent_mode, posting_bucket
    ) values (
      gen_random_uuid (), '8f000000-0000-4000-8000-000000000001', 'closed_period', '2026-12-20 12:00:00+00',
      0, 0, -10, false, 'closed_period', 'probe', 'waste', gen_random_uuid (),
      0, 9, v_new_run, v_op1, 'cap_allocation', 'current_date_cap_offset', 'waste'
    );

    select exists (
      select 1 from app.audit_accounting_state () a
      where a.check_name = 'closed_day_current_date_mutation'
    ) into v_c1;
    raise exception 'a0_rollback';
  exception
    when others then
      if sqlerrm <> 'a0_rollback' then raise; end if;
  end;

  -- Probe (b): two current_date_source ops in the same run with inverted piece_position (op1 > op2)
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (gen_random_uuid (), 'probe_a0_ord', '2027-01-25 12:00:00+00', '2026-12-21 00:00:00+00', false)
    returning id into v_new_run;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id,
      dependent_operation_id, dependent_role, dependent_mode, posting_bucket
    ) values
      (gen_random_uuid (), '8f000000-0000-4000-8000-000000000001', 'closed_period', '2027-01-25 12:00:00+00',
       0, 0, -5, false, 'closed_period', 'probe', 'waste', gen_random_uuid (),
       9999999, 8, v_new_run, v_op1, 'signed_source', 'current_date_source', 'waste'),
      (gen_random_uuid (), '8f000000-0000-4000-8000-000000000001', 'closed_period', '2027-01-25 12:00:00+00',
       0, 0, 5, false, 'closed_period', 'probe', 'waste', gen_random_uuid (),
       9999999, 2, v_new_run, v_op2, 'signed_source', 'current_date_source', 'waste');

    select exists (
      select 1 from app.audit_accounting_state () a
      where a.check_name = 'current_date_source_order_inversion'
    ) into v_c2;
    raise exception 'a0_rollback';
  exception
    when others then
      if sqlerrm <> 'a0_rollback' then raise; end if;
  end;

  -- Probe (c): dependent_operation_class_amounts.required_amount disagrees with posted sum
  begin
    update app.dependent_operation_class_amounts
    set required_amount = required_amount + 1
    where operation_id = v_op1 and bucket = 'waste' and waste_reason = 'spoilage';

    select exists (
      select 1 from app.audit_accounting_state () a
      where a.check_name = 'dependent_class_required_vs_posted'
    ) into v_c3;
    raise exception 'a0_rollback';
  exception
    when others then
      if sqlerrm <> 'a0_rollback' then raise; end if;
  end;

  insert into t8k_a0_res values (v_c1, v_c2, v_c3);
end;
$$;

select
  ok (
    (
      select
        caught_closed_mut
      from
        t8k_a0_res
    ),
    '[8k-A0-audit] audit_accounting_state() catches non-historical closed-day current_date_cap_offset'
  );

select
  ok (
    (
      select
        caught_order_inv
      from
        t8k_a0_res
    ),
    '[8k-A0-audit] audit_accounting_state() catches inverted current_date_source order within a run'
  );

select
  ok (
    (
      select
        caught_req_mismatch
      from
        t8k_a0_res
    ),
    '[8k-A0-audit] audit_accounting_state() catches dependent_operation_class_amounts required_amount vs posted mismatch'
  );

-- ============================================================================
-- [8k-L1] LATER 1: v_posted_sort_out in Branch 0A is scoped per dependent_operation_id.
--   Note: Unreachable via production owner RPCs because fish_mixed cannot be
--   mapped to POS (pos_map_apply), so an authorized historical order R cannot
--   emit current_date_source + sort_transfer for two ops under one closed_cause_id.
--   Verified directly via Branch 0A unit check in a rolled-back subtransaction.
-- ============================================================================
create temp table t8k_l1_res (op1_cogs numeric, op2_cogs numeric) on
commit
drop;

do $$
declare
  v_item uuid := '8f000000-0000-4000-8000-000000000006';
  v_cause uuid := gen_random_uuid ();
  v_run_id bigint;
  v_op1 bigint;
  v_op2 bigint;
  v_m1 bigint;
  v_m2 bigint;
  v_st1 bigint;
  v_st2 bigint;
  v_c1 numeric;
  v_c2 numeric;
begin
  begin
    insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
    values (v_cause, 'probe_l1', '2027-01-25 12:00:00+00', '2026-12-21 00:00:00+00', false)
    returning id into v_run_id;

    insert into app.dependent_operation_heads (
      operation_kind, item_id, source_kind, source_id, economic_at, event_position, piece_position,
      quantity_intent, basis_qty, effective_receipt_credit, original_signed_source_credit,
      certified_held_effect, cap_allocation, last_run_id
    ) values
      ('return', v_item, 'waste', 'l1-w1', '2026-11-10 12:00:00+00', 1001, 0, 5, 5, 50, 0, 0, 0, v_run_id)
    returning id into v_op1;

    insert into app.dependent_operation_heads (
      operation_kind, item_id, source_kind, source_id, economic_at, event_position, piece_position,
      quantity_intent, basis_qty, effective_receipt_credit, original_signed_source_credit,
      certified_held_effect, cap_allocation, last_run_id
    ) values
      ('return', v_item, 'waste', 'l1-w2', '2026-11-11 12:00:00+00', 1002, 0, 5, 5, 50, 0, 0, 0, v_run_id)
    returning id into v_op2;

    -- Two current_date_source ops and two sending sort_transfer legs in the SAME closed_cause_id & run
    -- at 2027-01-25 12:00 (in-window):
    --   op1: current_date_source = +100, own sort_transfer = -40 -> natural = 100 - 0 - 40 = 60 -> target cogs = -60
    --   op2: current_date_source = +100, own sort_transfer = -10 -> natural = 100 - 0 - 10 = 90 -> target cogs = -90
    -- Without LATER 1 scoping, BOTH ops would subtract 40 + 10 = 50 -> both would get -50!
    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id,
      dependent_operation_id, dependent_role, dependent_mode, posting_bucket
    ) values
      (v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, 100,
       false, 'closed_period', 'l1-w1', 'waste', v_cause, 500001, 10, v_run_id,
       v_op1, 'signed_source', 'current_date_source', 'waste')
    returning id into v_m1;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id,
      dependent_operation_id, dependent_role, dependent_mode, posting_bucket
    ) values
      (v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, 100,
       false, 'closed_period', 'l1-w2', 'waste', v_cause, 500001, 20, v_run_id,
       v_op2, 'signed_source', 'current_date_source', 'waste')
    returning id into v_m2;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, posting_bucket
    ) values
      (v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, -40,
       false, 'closed_period', 'l1-w1', 'sort_transfer', v_cause, 500001, 12, v_run_id, 'sort_transfer')
    returning id into v_st1;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, source_type, source_id, closed_bucket, closed_cause_id,
      event_position, piece_position, accounting_run_id, posting_bucket
    ) values
      (v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, -10,
       false, 'closed_period', 'l1-w2', 'sort_transfer', v_cause, 500001, 22, v_run_id, 'sort_transfer')
    returning id into v_st2;

    execute
      'insert into app.closed_period_sources (movement_id, closed_cause_id, source_kind, source_id, dependent_operation_id) values ($1, $2, ''waste'', ''l1-w1'', $3), ($4, $2, ''waste'', ''l1-w2'', $5)'
      using v_st1, v_cause, v_op1, v_st2, v_op2;

    perform app.replay_prepare_tables ();
    insert into ledger_scratch.recompute_bal (item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, cost_known)
    values (v_item, 0, 0, 10, false, true);

    insert into ledger_scratch.recompute_row (
      movement_id, is_pending, batch_id, item_id, movement_type, occurred_at,
      quantity, unit_cost, total_cost, is_input_total, ord_class, line_key, consumed,
      event_position, piece_position, engine_valued, dependent_operation_id, dependent_role, dependent_mode
    ) values
      (v_m1, false, v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, 100, false, 0, 0, false, 500001, 10, false, v_op1, 'signed_source', 'current_date_source'),
      (v_st1, false, v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, -40, false, 0, 0, false, 500001, 12, false, null, null, null),
      (v_m2, false, v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, 100, false, 0, 0, false, 500001, 20, false, v_op2, 'signed_source', 'current_date_source'),
      (v_st2, false, v_cause, v_item, 'closed_period', '2027-01-25 12:00:00+00', 0, 0, -10, false, 0, 0, false, 500001, 22, false, null, null, null);

    perform app.replay_apply_closed_period (v_m1, v_item, '2027-01-25 12:00:00+00', 0, 0, 100, false, 0, null, 'closed_period', 'l1-w1', null);
    perform app.replay_apply_closed_period (v_m2, v_item, '2027-01-25 12:00:00+00', 0, 0, 100, false, 0, null, 'closed_period', 'l1-w2', null);

    select (curr_cap_targets ->> 'cogs')::numeric into v_c1 from ledger_scratch.recompute_effect where movement_id = v_m1;
    select (curr_cap_targets ->> 'cogs')::numeric into v_c2 from ledger_scratch.recompute_effect where movement_id = v_m2;
    raise exception 'l1_rollback';
  exception
    when others then
      if sqlerrm <> 'l1_rollback' then
        v_c1 := null;
        v_c2 := null;
      end if;
  end;

  insert into t8k_l1_res values (v_c1, v_c2);
end;
$$;

select
  is (
    (
      select
        jsonb_build_array(op1_cogs, op2_cogs)
      from
        t8k_l1_res
    ),
    '[-60, -90]'::jsonb,
    '[8k-L1] Branch 0A scopes v_posted_sort_out per dependent_operation_id (-60 and -90, not -50 and -50)'
  );

-- ============================================================================
-- [8k-FIX6-4-bloat-guard] Resumed replay budget (< 500 buffers) under table
--   growth and dead-tuple bloat across durable and ledger_scratch tables.
--   Guards against:
--     1. Un-truncated ledger_scratch.* bloat (recompute_dep_class_target,
--        recompute_dep_target, recompute_source_diff, replay_resume,
--        recompute_bal, recompute_cover_pair, etc.);
--     2. Unparameterized full-index or sequential scans on app.stock_movements,
--        app.replay_checkpoints, app.replay_checkpoint_deficits,
--        app.dependent_operation_heads, app.stock_items,
--        ledger_scratch.accounting_run_context, and
--        ledger_scratch.replay_probe_control.
-- ============================================================================
select
  set_config('app.test_clock', '2027-02-06 12:00:00+00', true);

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
    '8f000000-0000-4000-8000-000000f64001',
    '8k-fix6-4-bloat-target',
    'seafood',
    'kg',
    'daily',
    0
  ),
  (
    '8f000000-0000-4000-8000-000000f64099',
    '8k-fix6-4-bloat-other',
    'seafood',
    'kg',
    'daily',
    0
  );

-- Insert 250 extra unrelated stock_items, plus 5,000 stock_movements, 800
-- dependent_operation_heads, 400 replay_checkpoints, and 2,000
-- replay_checkpoint_deficits for the unrelated item, AND dead tuples across
-- ledger_scratch.* (including accounting_run_context and replay_probe_control).
do $$
declare
  v_other uuid := '8f000000-0000-4000-8000-000000f64099';
  v_run_id bigint;
  v_other_mov bigint;
  v_cp_ids bigint[];
  v_i integer;
begin
  insert into app.stock_items (id, name, kind, base_unit, count_frequency, loss_pct)
  select
    gen_random_uuid (),
    '8k-bloat-extra-' || n,
    'seafood',
    'kg',
    'daily',
    0
  from generate_series(1, 250) as n;

  insert into app.accounting_runs (cause_id, entry_point, t_change, window_start, historical_authorized)
  values (gen_random_uuid (), '8k_bloat_guard', '2027-02-06 12:00:00+00', '2027-01-02 00:00:00+00', false)
  returning id into v_run_id;

  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, source_type, source_id
  )
  select
    gen_random_uuid (),
    v_other,
    'purchase'::app.movement_type,
    '2027-01-05 00:00:00+00'::timestamptz + (n * interval '1 second'),
    1,
    10,
    10,
    false,
    'purchase',
    'bloat-' || n
  from generate_series(1, 5000) as n;

  select min(id) into v_other_mov
  from app.stock_movements
  where item_id = v_other;

  insert into app.dependent_operation_heads (
    operation_kind, item_id, source_kind, source_id, economic_at, event_position, piece_position,
    quantity_intent, basis_qty, effective_receipt_credit, original_signed_source_credit,
    certified_held_effect, cap_allocation, last_run_id
  )
  select
    'return',
    v_other,
    'waste',
    'bloat-op-' || n,
    '2027-01-06 00:00:00+00'::timestamptz + (n * interval '1 second'),
    n,
    0,
    1,
    1,
    10,
    0,
    0,
    0,
    v_run_id
  from generate_series(1, 800) as n;

  with ins_cp as (
    insert into app.replay_checkpoints (
      item_id, cut_occurred_at, max_movement_id,
      on_hand_qty, on_hand_value, avg_cost, cost_known, has_uncovered_deficit,
      anchor_count, digest
    )
    select
      v_other,
      '2027-01-07 00:00:00+00'::timestamptz + (n * interval '1 minute'),
      v_other_mov + n,
      n,
      n * 10,
      10,
      true,
      false,
      0,
      md5('bloat-cp-' || n)
    from generate_series(1, 400) as n
    returning id
  )
  select array_agg(id order by id) into v_cp_ids from ins_cp;

  insert into app.replay_checkpoint_deficits (
    checkpoint_id, movement_id, item_id, qty_uncovered, value_uncovered,
    provisional_unit_cost, occurred_at, ord_class, event_position, piece_position
  )
  select
    v_cp_ids[1 + ((n - 1) % array_length(v_cp_ids, 1))],
    v_other_mov + ((n - 1) / array_length(v_cp_ids, 1)),
    v_other,
    1,
    10,
    10,
    '2027-01-05 00:00:00+00'::timestamptz,
    0,
    n,
    0
  from generate_series(1, 2000) as n;

  -- Dead-tuple bloat in ledger_scratch tables that replay_prepare_tables() touches
  -- (each kept under 64 KB individually or across tables that previously escaped truncate).
  for v_i in 1..4 loop
    insert into ledger_scratch.recompute_dep_class_target (
      operation_id, bucket, waste_reason, report_class,
      new_basis_amount, new_required_amount,
      new_receipt_target, new_orig_source_target,
      new_current_source_target, new_reclass_target
    )
    select n, 'cogs', null, null, 0, 0, 0, 0, 0, 0
    from generate_series(1, 1000) as n;
    delete from ledger_scratch.recompute_dep_class_target where operation_id is not null;

    insert into ledger_scratch.recompute_dep_target (
      operation_id, operation_kind, item_id, source_kind, source_id,
      economic_at, event_position, piece_position, is_mutable,
      new_basis_qty, post_at_t_change
    )
    select n, 'return', v_other, 'waste', 'b-' || n, '2027-01-05 00:00:00+00', n, 0, true, 1, false
    from generate_series(1, 600) as n;
    delete from ledger_scratch.recompute_dep_target where operation_id is not null;

    insert into ledger_scratch.recompute_source_diff (
      source_kind, source_id, item_id, bucket, waste_reason, report_class, event_id, delta_amount
    )
    select 'waste', 'b-' || n, v_other, 'cogs', null, null, n, 1
    from generate_series(1, 600) as n;
    delete from ledger_scratch.recompute_source_diff where source_kind is not null;

    insert into ledger_scratch.replay_resume (item_id)
    select gen_random_uuid () from generate_series(1, 600);
    delete from ledger_scratch.replay_resume where item_id is not null;

    insert into ledger_scratch.recompute_bal (
      item_id, on_hand_qty, on_hand_value, avg_cost, has_uncovered_deficit, cost_known
    )
    select gen_random_uuid (), 0, 0, 0, false, false from generate_series(1, 800);
    delete from ledger_scratch.recompute_bal where item_id is not null;

    insert into ledger_scratch.recompute_cover_pair (
      inflow_movement_id, deficit_movement_id, covered_qty, value_adj,
      settlement_kind, provisional_value, inflow_value
    )
    select n, n, 1, 0, 'fifo', 10, 10 from generate_series(1, 600) as n;
    delete from ledger_scratch.recompute_cover_pair where inflow_movement_id is not null;
  end loop;

  -- Dead-tuple bloat in accounting_run_context & replay_probe_control via rolled-back savepoint.
  begin
    insert into ledger_scratch.accounting_run_context (
      backend_pid, xact_id, run_token, entry_point, phase, t_change, window_start, active
    )
    select
      100000 + n,
      pg_current_xact_id (),
      gen_random_uuid (),
      'bloat',
      'authorize',
      '2027-02-06 12:00:00+00',
      '2027-01-02 00:00:00+00',
      false
    from generate_series(1, 2000) as n;

    insert into ledger_scratch.replay_probe_control (backend_pid, xact_id, probe_enabled)
    select 100000 + n, pg_current_xact_id (), false
    from generate_series(1, 1500) as n;

    raise exception 'bloat_rollback';
  exception
    when others then
      if sqlerrm <> 'bloat_rollback' then
        raise;
      end if;
  end;
end;
$$;

-- Target item: test 132's exact 1,500 historical anchors + buy at 02:00 + checkpoint + 1 new anchor at 03:00.
select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2027-02-06T00:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000f64001',
          'quantity',
          '100',
          'unit',
          'kg',
          'amount_paid',
          '1000',
          'expected_base_unit',
          'kg',
          'expected_factor',
          '1'
        )
      )
    )
  );

with
  g as (
    select
      gen_random_uuid() as cid,
      n
    from
      generate_series(1, 1500) as n
  ),
  ins_c as (
    insert into
      app.stock_counts (
        id,
        request_id,
        frequency,
        counted_at,
        note,
        created_by
      )
    select
      cid,
      gen_random_uuid(),
      'daily',
      '2027-02-06 00:01:00+00'::timestamptz + (n * interval '1 second'),
      'bloat-hist-anchor',
      '8f000000-0000-4000-8000-0000000000a1'
    from
      g
    returning
      id
  )
insert into
  app.stock_count_lines (
    count_id,
    line_no,
    item_id,
    expected_base_unit,
    counted_qty,
    expected_qty,
    delta_qty,
    delta_value,
    movement_id
  )
select
  id,
  1,
  '8f000000-0000-4000-8000-000000f64001',
  'kg',
  100,
  100,
  0,
  0,
  null
from
  ins_c;

select
  app.record_purchase (
    jsonb_build_object(
      'request_id',
      gen_random_uuid(),
      'purchased_at',
      '2027-02-06T02:00:00Z',
      'lines',
      jsonb_build_array(
        jsonb_build_object(
          'item_id',
          '8f000000-0000-4000-8000-000000f64001',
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
  app.replay_execute (
    array['8f000000-0000-4000-8000-000000f64001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    true
  );

with
  ins_c as (
    insert into
      app.stock_counts (
        id,
        request_id,
        frequency,
        counted_at,
        note,
        created_by
      )
    values
      (
        gen_random_uuid(),
        gen_random_uuid(),
        'daily',
        '2027-02-06 03:00:00+00',
        'bloat-new-anchor',
        '8f000000-0000-4000-8000-0000000000a1'
      )
    returning
      id
  )
insert into
  app.stock_count_lines (
    count_id,
    line_no,
    item_id,
    expected_base_unit,
    counted_qty,
    expected_qty,
    delta_qty,
    delta_value,
    movement_id
  )
select
  id,
  1,
  '8f000000-0000-4000-8000-000000f64001',
  'kg',
  101,
  101,
  0,
  0,
  null
from
  ins_c;

-- Warm once, then measure EXPLAIN (ANALYZE, BUFFERS) on resumed replay under table/scratch bloat.
select
  app.replay_execute (
    array['8f000000-0000-4000-8000-000000f64001'::uuid],
    '[]'::jsonb,
    gen_random_uuid(),
    false
  );

create temp table t8k_fix6_4_bloat (
  replay_buf bigint,
  anchors_loaded bigint,
  resumed boolean
) on
commit
drop;

do $measure_8k_bloat$
declare
  v_plan text := '';
  v_line text;
begin
  for v_line in execute
    $ex$
    explain (analyze, buffers)
    select app.replay_execute (
      array['8f000000-0000-4000-8000-000000f64001'::uuid],
      '[]'::jsonb,
      gen_random_uuid (),
      false
    )
    $ex$
  loop
    v_plan := v_plan || v_line || e'\n';
  end loop;

  insert into t8k_fix6_4_bloat (replay_buf, anchors_loaded, resumed)
  values (
    app.replay_plan_shared_buffers (v_plan),
    (select count(*) from ledger_scratch.recompute_anchor where item_id = '8f000000-0000-4000-8000-000000f64001'),
    exists (
      select 1 from ledger_scratch.replay_resume
      where item_id = '8f000000-0000-4000-8000-000000f64001'
        and checkpoint_id is not null
    )
  );
end;
$measure_8k_bloat$;

select
  diag (
    '8k-FIX6-4-bloat-guard buffers=' || (
      select
        replay_buf::text
      from
        t8k_fix6_4_bloat
    )
  );

select
  is (
    (
      select
        jsonb_build_array(resumed, anchors_loaded, replay_buf < 500)
      from
        t8k_fix6_4_bloat
    ),
    '[true, 1, true]'::jsonb,
    '[8k-FIX6-4-bloat-guard] resumed replay with 1500 historical + 1 new anchor stays < 500 buffers under large durable-table growth and dead-tuple bloat'
  );

-- The walk marker is given back on every way out of the walk.
select
  ok (
    body.walk like '%loop%'
    and body.walk !~ '\mreturn\M\s*;',
    'replay_execute has no early return while app.replay_in_walk is set'
  )
from
  (
    select
      split_part(
        split_part(
          p.prosrc,
          'set_config(''app.replay_in_walk'', ''1'', true)',
          2
        ),
        'set_config(''app.replay_in_walk'', '''', true)',
        1
      ) as walk
    from
      pg_proc p
    where
      p.oid = 'app.replay_execute(uuid[], jsonb, uuid, boolean)'::regprocedure
  ) body;

select
  *
from
  finish ();

rollback;
