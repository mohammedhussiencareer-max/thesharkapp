-- PR 63 round 8o, invariants R0 and O0 for the share of a closed sort. A cover that comes later changes
-- the price of what a closed sort took; the difference is passed on to the sizes on the day of the cover.
--   * the share is computed after everything else of that instant, so a replay applies it after all of it
--   * when one purchase takes the place of another as the cover, the sizes get the difference once, net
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
    'c8000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'share8o@theshark.test',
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
  ('c8000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"c8000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('c8000000-0000-4000-8000-000000000001', 'M'),
  ('c8000000-0000-4000-8000-000000000002', 'L'),
  ('c8000000-0000-4000-8000-000000000003', 'S');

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
select
  k.id,
  '8o ' || k.name,
  case k.name
    when 'M' then 'fish_mixed'
    else 'fish_size'
  end::text,
  'kg',
  'daily',
  0,
  case k.name
    when 'M' then null
    else 'c8000000-0000-4000-8000-000000000001'::uuid
  end
from
  t_item k
order by
  k.name <> 'M';

select
  app.set_item_opening_price (
    gen_random_uuid(),
    k.id,
    10,
    null,
    null,
    'kg|fish_size|c8000000-0000-4000-8000-000000000001|'
  )
from
  t_item k
where
  k.name <> 'M';

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'c8000000-0000-4000-8000-000000000001',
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
    gen_random_uuid()
  );

select
  app.activate_inventory (
    gen_random_uuid(),
    app.opening_manifest_token (),
    array[
      'c8000000-0000-4000-8000-000000000002',
      'c8000000-0000-4000-8000-000000000003'
    ]::uuid[]
  );

create function pg_temp.at (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, true), set_config('app.t_change_chosen', '', true);
$$;

create function pg_temp.id (p_name text) returns uuid language sql as $$ select id from t_item where name = p_name; $$;

create function pg_temp.sort (
  p_at timestamptz,
  p_taken numeric,
  p_l numeric,
  p_s numeric default 0
) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_sort (jsonb_build_object('request_id', gen_random_uuid (), 'mixed_item_id', pg_temp.id ('M'), 'occurred_at', p_at, 'qty_taken', p_taken::text,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (x.n), 'quantity', x.q::text)) from (values ('L', p_l), ('S', p_s)) x (n, q) where x.q > 0)));
$$;

create function pg_temp.waste (p_at timestamptz, p_item text, p_qty numeric) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid (), jsonb_build_object('occurred_at', p_at, 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id (p_item), 'quantity', p_qty::text, 'unit', 'kg')))) ->> 'document_id';
$$;

create function pg_temp.remove (p_doc text) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', p_doc, 'lines', '[]'::jsonb));
$$;

-- p_lines: {"M": [5, 150], "L": [5, 50]} is quantity and amount per item.
create function pg_temp.buy (p_at timestamptz, p_lines jsonb) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_purchase (jsonb_build_object('request_id', gen_random_uuid (), 'purchased_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (e.key), 'quantity', e.value ->> 0, 'unit', 'kg', 'amount_paid', e.value ->> 1,
      'expected_base_unit', 'kg', 'expected_factor', '1') order by e.key desc) from jsonb_each(p_lines) e)));
$$;

create function pg_temp.count (p_at timestamptz, p_lines jsonb) returns text language plpgsql as $$
declare v_payload jsonb; v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_payload := jsonb_build_object('request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (e.key), 'counted_qty', e.value #>> '{}', 'expected_base_unit', 'kg') order by e.key desc) from jsonb_each(p_lines) e));
  perform app.record_count (v_payload);
  v_run := app.start_pos_sync_run ('window35');
  perform app.ingest_pos_batch (v_run, '[]'::jsonb, '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set started_at = greatest(r.started_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '2 seconds')
  where r.id = v_run;
  return app.record_count (v_payload) ->> 'status';
end;
$$;

create function pg_temp.stock () returns text language sql as $$
  select string_agg(k.name || ' ' || b.on_hand_qty::numeric(20, 2) || '/' || b.on_hand_value, ' ' order by k.id)
  from app.item_balances b join t_item k on k.id = b.item_id where b.on_hand_qty <> 0 or b.on_hand_value <> 0;
$$;

create function pg_temp.line (p_bucket text) returns numeric language sql as $$
  select coalesce(-sum(sm.total_cost), 0)::numeric(14, 2)
  from app.stock_movements sm left join app.stock_movements t on t.id = sm.adjusts_movement_id
  where coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) = p_bucket;
$$;

create function pg_temp.gap () returns numeric language sql as $$
  select (select sum(sm.total_cost) from app.stock_movements sm where sm.movement_type in ('opening', 'purchase'))
    - (select sum(b.on_hand_value) from app.item_balances b) - pg_temp.line ('cogs') - pg_temp.line ('waste') - pg_temp.line ('count');
$$;

create function pg_temp.bal (p_item uuid) returns text language sql as $$
  select b.on_hand_qty || '/' || b.on_hand_value || '/' || b.avg_cost from app.item_balances b where b.item_id = p_item;
$$;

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

-- The mixed fish and its sizes are walked together, as a writer does.
create function pg_temp.all_items () returns jsonb language sql as $$
  select jsonb_object_agg(k.name, pg_temp.item_snapshot (k.id)) from t_item k;
$$;

create function pg_temp.r0_both_noop () returns boolean language plpgsql as $$
declare
  v_before jsonb;
  v_after_cp jsonb;
  v_after_full jsonb;
  v_ok boolean := false;
begin
  v_before := pg_temp.all_items ();
  begin
    -- 1. Forced replay from earliest valid checkpoint (no invalidation)
    perform app.replay_execute ((select array_agg(k.id) from t_item k), '[]'::jsonb, gen_random_uuid (), true);
    v_after_cp := pg_temp.all_items ();

    -- 2. Forced replay from scratch (invalidate all checkpoints)
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, '8k_r0_forced_full'
    from app.replay_checkpoints cp
    where cp.item_id in (select k.id from t_item k)
      and not exists (
        select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id
      );

    perform app.replay_execute ((select array_agg(k.id) from t_item k), '[]'::jsonb, gen_random_uuid (), true);
    v_after_full := pg_temp.all_items ();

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

-- ---- A delivery of the mixed fish and of the size at one instant, the instant of the change
savepoint s;

do $$
begin
  perform pg_temp.at('2026-11-09 12:00:00+00');
  perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
  perform pg_temp.at('2026-11-09 13:00:00+00');
  perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 7.5);
  perform pg_temp.at('2026-11-09 14:00:00+00');
  perform pg_temp.waste('2026-11-09 14:00:00+00', 'L', 7);
  perform pg_temp.at('2026-11-10 06:00:00+00');
  perform pg_temp.buy('2026-11-10 06:00:00+00', '{"M": [5, 150], "L": [5, 50]}');
end;
$$;

select
  is (
    (pg_temp.stock ()),
    'M 2.50/75.00 L 3.00/45.00',
    '[delivery] the size holds its delivery and its part of the share'
  );

select
  is (
    (pg_temp.line ('cogs')),
    '0.00',
    '[delivery] nothing was sold, nothing is a cost of goods'
  );

select
  is (
    (
      select
        count(*) filter (
          where
            sm.event_position > (
              select
                max(p.id)
              from
                app.stock_movements p
              where
                p.movement_type = 'purchase'
            )
        ) || ' of ' || count(*)
      from
        app.stock_movements sm
      where
        sm.replay_last
    ),
    '2 of 2',
    '[delivery] the share stands after the delivery'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[delivery] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[delivery] a second walk writes nothing, from the checkpoint and from the start'
  );

select
  is (
    pg_temp.gap (),
    0.00,
    '[delivery] every pound paid is in the stock or in a line'
  );

do $$
begin
  perform pg_temp.at('2026-11-10 07:00:00+00');
  perform pg_temp.waste('2026-11-10 06:00:00+00', 'L', 1);
  perform pg_temp.buy('2026-11-09 15:00:00+00', '{"L": [1, 10]}');
end;
$$;

select
  is (
    (pg_temp.line ('cogs')),
    '0.00',
    '[delivery] later entries, one of them at the same instant, keep it so'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[delivery, later] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[delivery, later] a second walk writes nothing, from the checkpoint and from the start'
  );

select
  is (
    pg_temp.gap (),
    0.00,
    '[delivery, later] every pound paid is in the stock or in a line'
  );

rollback to savepoint s;

-- ---- A count of both, the count of the mixed fish covers what the closed sort took too much
do $$
begin
  perform pg_temp.at('2026-11-09 12:00:00+00');
  perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
  perform pg_temp.at('2026-11-09 13:00:00+00');
  perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 7.5);
  perform pg_temp.at('2026-11-09 13:40:00+00');
  perform pg_temp.buy('2026-11-09 13:30:00+00', '{"M": [1, 30]}');
  perform pg_temp.at('2026-11-09 14:00:00+00');
  perform pg_temp.waste('2026-11-09 14:00:00+00', 'L', 7);
end;
$$;

savepoint c;

select
  pg_temp.at ('2026-11-10 06:00:00+00');

select
  is (
    (
      pg_temp.count ('2026-11-10 06:00:00+00', '{"M": 3, "L": 3}')
    ),
    'posted',
    '[count] the count is posted'
  );

select
  is (
    (pg_temp.stock ()),
    'M 3.00/90.00 L 3.00/51.00',
    '[count] the size keeps its part of the share'
  );

select
  is (
    (pg_temp.line ('cogs')),
    '0.00',
    '[count] nothing was sold, nothing is a cost of goods'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[count] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[count] a second walk writes nothing, from the checkpoint and from the start'
  );

select
  is (
    pg_temp.gap (),
    0.00,
    '[count] every pound paid is in the stock or in a line'
  );

rollback to savepoint c;

-- What the stock can no longer hold goes to the line that consumed the size.
do $$
begin
  perform pg_temp.at('2026-11-10 06:00:00+00');
  perform pg_temp.buy('2026-11-10 05:00:00+00', '{"L": [4, 40], "M": [2, 80]}');
  perform pg_temp.at('2026-11-10 07:00:00+00');
  perform pg_temp.waste('2026-11-10 05:30:00+00', 'L', 2);
end;
$$;

select
  is (
    (pg_temp.line ('cogs')),
    '0.00',
    '[late waste] the waste of the size takes the value, not the cost of goods'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[late waste] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[late waste] a second walk writes nothing, from the checkpoint and from the start'
  );

select
  is (
    pg_temp.gap (),
    0.00,
    '[late waste] every pound paid is in the stock or in a line'
  );

rollback to savepoint s;

-- ---- A waste of the mixed fish and of the size, corrected several times, then removed
savepoint v;

select
  lives_ok (
    $void$
do $$
declare
  v_m uuid := 'c8000000-0000-4000-8000-000000000001';
  v_l uuid := 'c8000000-0000-4000-8000-000000000002';
  v_w1 text;
begin
  perform set_config('app.test_clock', '2026-11-09 10:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_sort (jsonb_build_object(
    'request_id', gen_random_uuid (), 'mixed_item_id', v_m,
    'occurred_at', '2026-10-02T10:00:00Z', 'qty_taken', '5',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_l, 'quantity', '5'))
  ));

  perform set_config('app.test_clock', '2026-11-09 10:05:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_w1 := app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-08T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_m, 'quantity', '5', 'unit', 'kg'))
  )) ->> 'document_id';

  perform set_config('app.test_clock', '2026-11-09 10:10:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-08T09:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_m, 'quantity', '10', 'unit', 'kg'))
  ));

  perform set_config('app.test_clock', '2026-11-09 10:15:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (), 'purchased_at', '2026-11-09T10:15:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_m, 'quantity', '5', 'unit', 'kg', 'amount_paid', '200', 'expected_base_unit', 'kg', 'expected_factor', '1'))
  ));

  perform set_config('app.test_clock', '2026-11-09 10:20:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_waste (gen_random_uuid (), jsonb_build_object(
    'occurred_at', '2026-11-09T10:20:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_l, 'quantity', '5', 'unit', 'kg'))
  ));

  perform set_config('app.test_clock', '2026-11-09 10:25:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_w1 := app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', v_w1, 'occurred_at', '2026-10-02T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_m, 'quantity', '5', 'unit', 'kg'))
  )) ->> 'document_id';

  perform set_config('app.test_clock', '2026-11-09 10:30:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_w1 := app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', v_w1, 'occurred_at', '2026-11-08T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', v_m, 'quantity', '5', 'unit', 'kg'),
      jsonb_build_object('item_id', v_l, 'quantity', '5', 'unit', 'kg')
    )
  )) ->> 'document_id';

  perform set_config('app.test_clock', '2026-11-09 10:35:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (), 'purchased_at', '2026-11-09T10:35:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_l, 'quantity', '1', 'unit', 'kg', 'amount_paid', '100', 'expected_base_unit', 'kg', 'expected_factor', '1'))
  ));

  perform set_config('app.test_clock', '2026-11-09 10:40:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_w1 := app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', v_w1, 'occurred_at', '2026-11-08T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', v_m, 'quantity', '5', 'unit', 'kg'),
      jsonb_build_object('item_id', v_l, 'quantity', '10', 'unit', 'kg')
    )
  )) ->> 'document_id';

  perform set_config('app.test_clock', '2026-11-09 10:45:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  v_w1 := app.record_waste (gen_random_uuid (), jsonb_build_object(
    'predecessor_id', v_w1, 'occurred_at', '2026-11-08T08:00:00Z', 'reason_code', 'spoilage',
    'lines', jsonb_build_array(
      jsonb_build_object('item_id', v_m, 'quantity', '5', 'unit', 'kg'),
      jsonb_build_object('item_id', v_l, 'quantity', '6', 'unit', 'kg')
    )
  )) ->> 'document_id';

  perform set_config('app.test_clock', '2026-11-09 10:50:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (), 'purchased_at', '2026-11-09T10:50:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_l, 'quantity', '5', 'unit', 'kg', 'amount_paid', '5', 'expected_base_unit', 'kg', 'expected_factor', '1'))
  ));

  perform set_config('app.test_clock', '2026-11-09 10:55:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (), 'purchased_at', '2026-11-09T10:55:00Z',
    'lines', jsonb_build_array(jsonb_build_object('item_id', v_l, 'quantity', '1', 'unit', 'kg', 'amount_paid', '50', 'expected_base_unit', 'kg', 'expected_factor', '1'))
  ));

  perform set_config('app.test_clock', '2026-11-09 11:00:00+00', true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_waste (gen_random_uuid (), jsonb_build_object('predecessor_id', v_w1, 'lines', '[]'::jsonb));
end;
$$;
$void$,
    '[void] the document can be removed'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[void] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[void] a second walk writes nothing, from the checkpoint and from the start'
  );

select
  is (
    pg_temp.gap (),
    0.00,
    '[void] every pound paid is in the stock or in a line'
  );

rollback to savepoint v;

-- ---- The order in which two deliveries are written does not matter
create temp table t_order (way text, stock text, waste numeric) on
commit
drop;

do $$
declare v_way text; v_res text; v_waste numeric;
begin
  foreach v_way in array array['in order', 'the first one later'] loop
    begin
      perform pg_temp.at('2026-11-09 12:00:00+00');
      perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
      perform pg_temp.at('2026-11-09 13:00:00+00');
      perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 10);
      perform pg_temp.at('2026-11-10 06:00:00+00');
      if v_way = 'in order' then
        perform pg_temp.buy('2026-11-10 02:00:00+00', '{"M": [5, 150]}');
      end if;
      perform pg_temp.buy('2026-11-10 04:00:00+00', '{"M": [5, 150]}');
      perform pg_temp.at('2026-11-10 08:00:00+00');
      perform pg_temp.waste('2026-11-10 08:00:00+00', 'L', 5);
      perform pg_temp.buy('2026-11-10 08:00:00.5+00', '{"L": [5, 5]}');
      perform pg_temp.at('2026-11-10 09:00:00+00');
      if v_way <> 'in order' then
        perform pg_temp.buy('2026-11-10 02:00:00+00', '{"M": [5, 150]}');
      end if;
      v_res := pg_temp.stock (); v_waste := pg_temp.line ('waste');
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      insert into t_order values (v_way, v_res, v_waste);
    end;
  end loop;
end;
$$;

select
  is (
    (
      select
        string_agg(
          o.stock || ' waste ' || o.waste,
          '; '
          order by
            o.way
        )
      from
        t_order o
    ),
    'M 5.00/150.00 L 5.00/5.00 waste 250.00; M 5.00/150.00 L 5.00/5.00 waste 250.00',
    '[order] the same stock and the same waste both ways'
  );

-- ---- Random entries around closed sorts of the mixed fish into two sizes
create temp table t_bad (seed int, step int, op text, what text) on
commit
drop;

create temp table t_seen (
  seed int,
  step int,
  op text,
  shares bigint,
  err text
) on
commit
drop;

do $$
declare
  v_op text; v_now timestamptz; v_at timestamptz; v_item text; v_docs text[]; v_err text; v_bad jsonb; v_rows jsonb; v_what text; v_start timestamptz; v_n bigint;
begin
  for v_seed in 1..8 loop
    perform setseed(v_seed / 50.0);
    v_bad := '[]'; v_rows := '[]'; v_docs := '{}';
    begin
      perform pg_temp.at('2026-11-09 08:00:00+00');
      perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 3, 1);
      perform pg_temp.sort('2026-10-03 10:00:00+00', 3, 1, 2);
      -- An older waste takes what the closed sorts used: they wait for a price.
      v_docs := v_docs || pg_temp.waste('2026-11-08 05:00:00+00', 'M', (4 + floor(random() * 6)::int)::numeric);
      for v_step in 1..12 loop
        -- Two entries stand at one instant, then the clock goes on.
        v_now := '2026-11-09 09:00:00+00'::timestamptz + make_interval(hours => v_step / 2);
        perform pg_temp.at(v_now);
        v_op := (array['waste', 'waste', 'waste', 'buy', 'buy', 'buy', 'sort', 'remove'])[1 + floor(random() * 8)::int];
        v_item := (array['M', 'M', 'L', 'S'])[1 + floor(random() * 4)::int];
        v_at := (array[v_now, v_now, '2026-11-08 06:00:00+00'::timestamptz + make_interval(mins => floor(random() * 1500)::int)])[1 + floor(random() * 3)::int];
        v_err := null; v_what := null;
        begin
          if v_op = 'waste' then
            v_docs := v_docs || pg_temp.waste(v_at, v_item, (1 + floor(random() * 6)::int)::numeric);
          elsif v_op = 'buy' then
            perform pg_temp.buy(v_at, case when random() < 0.4
              then jsonb_build_object('M', jsonb_build_array(4, 40 * (1 + floor(random() * 4)::int)), v_item, jsonb_build_array(3, 30 * (1 + floor(random() * 3)::int)))
              else jsonb_build_object(v_item, jsonb_build_array(2 + floor(random() * 4)::int, 20 * (1 + floor(random() * 8)::int))) end);
          elsif v_op = 'sort' then
            perform pg_temp.sort((array['2026-10-04 10:00:00+00'::timestamptz + make_interval(mins => v_step), v_at])[1 + floor(random() * 2)::int], 3, 2, 1);
          elsif coalesce(cardinality(v_docs), 0) > 0 then
            perform pg_temp.remove(v_docs[cardinality(v_docs)]);
            v_docs := v_docs[1:cardinality(v_docs) - 1];
          end if;
        exception when others then
          if sqlerrm not like 'not enough stock to sort%' then v_err := sqlstate || ' ' || sqlerrm; end if;
        end;
        begin
          if not pg_temp.r0_both_noop () then v_what := 'writes'; end if;
        exception when others then
          v_what := sqlerrm;
        end;
        if v_what is not null then v_bad := v_bad || jsonb_build_object('step', v_step, 'op', v_op, 'what', 'second walk ' || v_what); end if;
        select string_agg(a::text, ' ') into v_what from (select a from app.audit_accounting_state () a limit 2) x;
        if v_what is not null then v_bad := v_bad || jsonb_build_object('step', v_step, 'op', v_op, 'what', 'audit ' || v_what); end if;
        if pg_temp.gap () <> 0 then v_bad := v_bad || jsonb_build_object('step', v_step, 'op', v_op, 'what', 'gap ' || pg_temp.gap ()); end if;
        if pg_temp.line ('cogs') <> 0 then v_bad := v_bad || jsonb_build_object('step', v_step, 'op', v_op, 'what', 'cost of goods ' || pg_temp.line ('cogs')); end if;
        if exists (select 1 from ledger_scratch.sort_share_pending) then v_bad := v_bad || jsonb_build_object('step', v_step, 'op', v_op, 'what', 'a share is left'); end if;
        v_rows := v_rows || jsonb_build_object('step', v_step, 'op', v_op, 'err', v_err, 'shares', (select count(*) from app.stock_movements sm where sm.replay_last));
      end loop;
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      insert into t_bad select v_seed, (b.value ->> 'step')::int, b.value ->> 'op', b.value ->> 'what' from jsonb_array_elements(v_bad) b;
      insert into t_seen select v_seed, (b.value ->> 'step')::int, b.value ->> 'op', (b.value ->> 'shares')::bigint, b.value ->> 'err' from jsonb_array_elements(v_rows) b;
    end;
  end loop;
end;
$$;

select
  is (
    (
      select
        string_agg(
          format(
            'seed %s step %s %s: %s',
            b.seed,
            b.step,
            b.op,
            left(b.what, 200)
          ),
          E'\n'
        )
      from
        (
          select
            *
          from
            t_bad
          order by
            seed,
            step
          limit
            12
        ) b
    ),
    null,
    '[random] a second walk, the audit, the total and the lines hold after every entry'
  );

select
  is (
    (
      select
        string_agg(distinct s.op || ': ' || s.err, E'\n')
      from
        t_seen s
      where
        s.err is not null
    ),
    null,
    '[random] no entry is refused, except a sort of more than there is'
  );

select
  cmp_ok (
    (
      select
        count(*)
      from
        (
          select
            1
          from
            t_seen s
          group by
            s.seed
          having
            max(s.shares) > 0
        ) x
    ),
    '>=',
    6::bigint,
    '[random] most runs pass shares on'
  );

-- ---- The new column says what it is for
select
  throws_ok (
    $$insert into app.stock_movements (batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost, is_provisional, source_type, source_id, replay_last)
  select gen_random_uuid (), pg_temp.id ('M'), 'purchase', '2026-11-10 06:00:00+00', 1, 1, 1, false, 'purchase', 'x', true$$,
    '23514',
    null,
    '[column] only a share without a quantity can stand last'
  );

select
  *
from
  finish ();

rollback;
