-- PR 63 round 8p. A closed sort keeps the price that it was booked with. What a later receipt says about
-- that price is cost of goods, and a replay computes it from the whole history like every other cover:
--   * the order in which the same entries are saved does not matter (O0)
--   * nothing is left of an entry that was removed
--   * a count weighs what it did in the end, a correction undoes only the entry that it replaces (C0),
--     and a shortage of a closed day is booked once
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
    'sort8p@theshark.test',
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
  ('c8000000-0000-4000-8000-000000000003', 'S'),
  ('c8000000-0000-4000-8000-000000000004', 'A'),
  ('c8000000-0000-4000-8000-000000000005', 'B');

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
  '8p ' || k.name,
  case
    when k.name = 'M' then 'fish_mixed'
    when k.name in ('L', 'S') then 'fish_size'
    else 'seafood'
  end,
  'kg',
  'daily',
  0,
  case
    when k.name in ('L', 'S') then 'c8000000-0000-4000-8000-000000000001'::uuid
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
  k.name in ('L', 'S');

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    (
      select
        jsonb_agg(
          jsonb_build_object(
            'item_id',
            k.id,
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
        )
      from
        t_item k
      where
        k.name in ('M', 'A', 'B')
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

-- p_lines: {"A": 2, "B": 1}. A document that replaces p_doc.
create function pg_temp.correct (p_doc text, p_at timestamptz, p_lines jsonb) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid (), jsonb_strip_nulls(jsonb_build_object('predecessor_id', p_doc, 'occurred_at', p_at, 'reason_code', 'spoilage',
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (e.key), 'quantity', e.value #>> '{}', 'unit', 'kg') order by e.key) from jsonb_each(p_lines) e)))) ->> 'document_id';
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
    'bal', coalesce(pg_temp.bal (p_item), '0.000000/0.00/0.000000'),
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

create function pg_temp.lines () returns text language sql as $$
  select (select string_agg(k.name || ' ' || b.on_hand_qty::numeric(20, 2) || '/' || b.on_hand_value, ' ' order by k.id)
      from app.item_balances b join t_item k on k.id = b.item_id where k.name in ('M', 'L', 'S') and (b.on_hand_qty <> 0 or b.on_hand_value <> 0))
    || ' cogs ' || pg_temp.line ('cogs') || ' waste ' || pg_temp.line ('waste') || ' count ' || pg_temp.line ('count');
$$;

create temp table t_way (
  scene text,
  way text,
  res text,
  gap numeric,
  audit text,
  quiet boolean
) on
commit
drop;

create function pg_temp.note (p_scene text, p_way text) returns void language sql as $$
  insert into t_way select p_scene, p_way, pg_temp.lines (), pg_temp.gap (),
    (select string_agg(a::text, ' ') from app.audit_accounting_state () a), pg_temp.r0_both_noop ();
$$;

create function pg_temp.sound (p_scene text) returns text language sql as $$
  select string_agg(w.way || ': gap ' || w.gap || ' audit ' || coalesce(w.audit, '-') || ' second walk ' || w.quiet, '; ')
  from t_way w where w.scene = p_scene and (w.gap <> 0 or w.audit is not null or not w.quiet);
$$;

-- Opening of A and B is 200 of the total: pg_temp.gap () counts them on both sides.
-- ---- 1. The size was wasted, the cover arrives, the waste turns out to be a mistake
savepoint s;

do $$
declare v_way text; v_doc text; v_rows jsonb := '[]'; v_row jsonb;
begin
  foreach v_way in array array['one', 'two'] loop
    begin
      perform pg_temp.at('2026-11-09 12:00:00+00');
      perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
      perform pg_temp.at('2026-11-09 13:00:00+00');
      perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 10);
      perform pg_temp.at('2026-11-09 14:00:00+00');
      if v_way = 'one' then v_doc := pg_temp.waste('2026-11-09 14:00:00+00', 'L', 5); end if;
      perform pg_temp.at('2026-11-10 06:00:00+00');
      perform pg_temp.buy('2026-11-10 06:00:00+00', '{"M": [5, 150]}');
      perform pg_temp.at('2026-11-10 07:00:00+00');
      if v_way = 'one' then perform pg_temp.remove(v_doc); end if;
      perform pg_temp.note ('void', v_way);
      select to_jsonb(w) into v_row from t_way w where w.scene = 'void';
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      v_rows := v_rows || v_row;
    end;
  end loop;
  insert into t_way select r.* from jsonb_populate_recordset (null::t_way, v_rows) r;
end;
$$;

select
  is (
    (
      select
        string_agg(distinct w.res, '; ')
      from
        t_way w
      where
        w.scene = 'void'
    ),
    'L 5.00/50.00 cogs 100.00 waste 100.00 count 0.00',
    '[void] nothing is left of a waste that did not happen'
  );

select
  is (
    pg_temp.sound ('void'),
    null,
    '[void] both ways: every pound is accounted for, the audit is quiet, a second walk writes nothing'
  );

-- ---- 2. A part of the size was wasted before the cover, saved before or after it
do $$
declare v_way text; v_doc text; v_rows jsonb := '[]'; v_row jsonb;
begin
  foreach v_way in array array['one', 'two'] loop
    begin
      perform pg_temp.at('2026-11-09 12:00:00+00');
      perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
      perform pg_temp.at('2026-11-09 13:00:00+00');
      perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 10);
      perform pg_temp.at('2026-11-10 06:00:00+00');
      if v_way = 'one' then perform pg_temp.waste('2026-11-09 14:00:00+00', 'L', 2); end if;
      perform pg_temp.buy('2026-11-10 06:00:00+00', '{"M": [5, 150]}');
      perform pg_temp.at('2026-11-10 07:00:00+00');
      if v_way = 'two' then perform pg_temp.waste('2026-11-09 14:00:00+00', 'L', 2); end if;
      perform pg_temp.note ('late waste', v_way);
      select to_jsonb(w) into v_row from t_way w where w.scene = 'late waste';
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      v_rows := v_rows || v_row;
    end;
  end loop;
  insert into t_way select r.* from jsonb_populate_recordset (null::t_way, v_rows) r;
end;
$$;

select
  is (
    (
      select
        string_agg(distinct w.res, '; ')
      from
        t_way w
      where
        w.scene = 'late waste'
    ),
    'L 3.00/30.00 cogs 100.00 waste 120.00 count 0.00',
    '[late waste] the order of entry does not matter'
  );

select
  is (
    pg_temp.sound ('late waste'),
    null,
    '[late waste] both ways: every pound is accounted for, the audit is quiet, a second walk writes nothing'
  );

-- ---- 3. A count, and a delivery of before the count that is saved after it
do $$
declare v_way text; v_doc text; v_rows jsonb := '[]'; v_row jsonb;
begin
  foreach v_way in array array['one', 'two'] loop
    begin
      perform pg_temp.at('2026-11-09 12:00:00+00');
      perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
      perform pg_temp.at('2026-11-09 13:00:00+00');
      perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 10);
      perform pg_temp.at('2026-11-09 16:00:00+00');
      if v_way = 'one' then perform pg_temp.buy('2026-11-09 14:00:00+00', '{"L": [2, 20]}'); end if;
      perform pg_temp.count('2026-11-09 15:00:00+00', '{"L": 5}');
      if v_way = 'two' then perform pg_temp.buy('2026-11-09 14:00:00+00', '{"L": [2, 20]}'); end if;
      perform pg_temp.at('2026-11-10 06:00:00+00');
      perform pg_temp.buy('2026-11-10 06:00:00+00', '{"M": [5, 150]}');
      perform pg_temp.note ('count', v_way);
      select to_jsonb(w) into v_row from t_way w where w.scene = 'count';
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      v_rows := v_rows || v_row;
    end;
  end loop;
  insert into t_way select r.* from jsonb_populate_recordset (null::t_way, v_rows) r;
end;
$$;

select
  is (
    (
      select
        string_agg(distinct w.res, '; ')
      from
        t_way w
      where
        w.scene = 'count'
    ),
    'L 5.00/50.00 cogs 100.00 waste 100.00 count 20.00',
    '[count] the shortage is a shortage, not a cost of goods'
  );

select
  is (
    pg_temp.sound ('count'),
    null,
    '[count] both ways: every pound is accounted for, the audit is quiet, a second walk writes nothing'
  );

-- A count weighs what it did in the end, and only that.
create temp table t_weight (way text, w numeric[], o numeric) on
commit
drop;

do $$
declare v_way text; v_w numeric[]; v_o numeric; v_rows jsonb := '[]';
begin
  foreach v_way in array array['shortage at once', 'shortage by a later delivery', 'shortage that a later waste explains', 'more by a later waste'] loop
    begin
      perform pg_temp.at('2026-11-09 16:00:00+00');
      if v_way = 'shortage at once' then
        perform pg_temp.buy('2026-11-09 14:00:00+00', '{"A": [2, 20]}');
        perform pg_temp.count('2026-11-09 15:00:00+00', '{"A": 10}');
      elsif v_way = 'shortage by a later delivery' then
        perform pg_temp.count('2026-11-09 15:00:00+00', '{"A": 10}');
        perform pg_temp.buy('2026-11-09 14:00:00+00', '{"A": [2, 20]}');
      elsif v_way = 'shortage that a later waste explains' then
        perform pg_temp.count('2026-11-09 15:00:00+00', '{"A": 8}');
        perform pg_temp.waste('2026-11-09 14:00:00+00', 'A', 2);
      else
        perform pg_temp.count('2026-11-09 15:00:00+00', '{"A": 10}');
        perform pg_temp.waste('2026-11-09 14:00:00+00', 'A', 2);
      end if;
      v_w := app.closed_bucket_weights (pg_temp.id ('A'), '2026-10-05 00:00:00+00', '2026-11-09 16:00:00+00');
      v_o := app.closed_net_outflow_qty (pg_temp.id ('A'), '2026-10-05 00:00:00+00', '2026-11-09 16:00:00+00');
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      v_rows := v_rows || jsonb_build_object('way', v_way, 'w', v_w, 'o', v_o);
    end;
  end loop;
  insert into t_weight select r.* from jsonb_populate_recordset (null::t_weight, v_rows) r;
end;
$$;

select
  is (
    (
      select
        string_agg(
          t.way || ' ' || array_to_string(
            array(
              select
                x::numeric(20, 2)
              from
                unnest(t.w) x
            ),
            ','
          ) || ' of ' || t.o::numeric(20, 2),
          '; '
          order by
            t.way
        )
      from
        t_weight t
    ),
    'more by a later waste 0.00,2.00,0.00,0.00 of 2.00; shortage at once 0.00,0.00,2.00,0.00 of 2.00; shortage by a later delivery 0.00,0.00,2.00,0.00 of 2.00; shortage that a later waste explains 0.00,2.00,0.00,0.00 of 2.00',
    '[weights] sale, waste, count and sort weigh the same whatever was saved first'
  );

-- ---- 4. Another delivery takes the place of the cover, at another price
do $$
declare v_way text; v_doc text; v_rows jsonb := '[]'; v_row jsonb;
begin
  foreach v_way in array array['one', 'two'] loop
    begin
      perform pg_temp.at('2026-11-09 12:00:00+00');
      perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 5);
      perform pg_temp.at('2026-11-09 13:00:00+00');
      perform pg_temp.waste('2026-11-08 23:00:00+00', 'M', 10);
      perform pg_temp.at('2026-11-10 07:00:00+00');
      if v_way = 'one' then perform pg_temp.buy('2026-11-10 02:00:00+00', '{"M": [5, 50]}'); end if;
      perform pg_temp.buy('2026-11-10 04:00:00+00', '{"M": [5, 150]}');
      perform pg_temp.at('2026-11-10 08:00:00+00');
      perform pg_temp.waste('2026-11-10 08:00:00+00', 'L', 5);
      perform pg_temp.at('2026-11-10 08:30:00+00');
      perform pg_temp.buy('2026-11-10 08:10:00+00', '{"L": [5, 500]}');
      perform pg_temp.at('2026-11-10 09:00:00+00');
      if v_way = 'two' then perform pg_temp.buy('2026-11-10 02:00:00+00', '{"M": [5, 50]}'); end if;
      perform pg_temp.note ('two deliveries', v_way);
      select to_jsonb(w) into v_row from t_way w where w.scene = 'two deliveries';
      raise exception using errcode = 'P0R01', message = 'undo';
    exception when sqlstate 'P0R01' then
      v_rows := v_rows || v_row;
    end;
  end loop;
  insert into t_way select r.* from jsonb_populate_recordset (null::t_way, v_rows) r;
end;
$$;

select
  is (
    (
      select
        string_agg(distinct w.res, '; ')
      from
        t_way w
      where
        w.scene = 'two deliveries'
    ),
    'M 5.00/150.00 L 5.00/500.00 cogs 0.00 waste 150.00 count 0.00',
    '[two deliveries] the order of entry does not matter'
  );

select
  is (
    pg_temp.sound ('two deliveries'),
    null,
    '[two deliveries] both ways: every pound is accounted for, the audit is quiet, a second walk writes nothing'
  );

-- ---- 5. A waste of two items that is corrected again and again, and grows old
do $$
declare v_doc text;
begin
  perform pg_temp.at('2026-11-09 12:00:00+00');
  v_doc := pg_temp.correct(null, '2026-11-08 12:00:00+00', '{"A": 2}');
  v_doc := pg_temp.correct(v_doc, '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}');
  perform pg_temp.at('2026-11-10 12:00:00+00');
  v_doc := pg_temp.correct(v_doc, '2026-11-10 11:00:00+00', '{"A": 2}');
  perform pg_temp.at('2026-11-11 12:00:00+00');
  v_doc := pg_temp.correct(v_doc, '2026-11-11 11:00:00+00', '{"A": 2, "B": 1}');
  create temp table t_doc on commit drop as select v_doc as id;
end;
$$;

create function pg_temp.waste_days (p_item text) returns text language sql as $$
  select string_agg(to_char(d.day, 'MM-DD') || ' ' || d.amount, ', ' order by d.day)
  from (
    select (coalesce(t.occurred_at, sm.occurred_at) at time zone 'Africa/Cairo')::date as day, -sum(sm.total_cost) as amount
    from app.stock_movements sm left join app.stock_movements t on t.id = sm.adjusts_movement_id
    where sm.item_id = pg_temp.id (p_item) and coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) = 'waste'
    group by 1
  ) d where d.amount <> 0;
$$;

select
  is (
    pg_temp.waste_days ('B'),
    '11-09 10.00, 11-10 -10.00, 11-11 10.00',
    '[aged waste] before: the waste of B, given back, and wasted again'
  );

savepoint d;

do $$
begin
  perform pg_temp.at('2026-12-14 12:00:00+00');
  update t_doc set id = pg_temp.correct(id, '2026-11-12 11:00:00+00', '{"A": 2, "B": 1}');
end;
$$;

select
  is (
    pg_temp.waste_days ('B'),
    '11-09 10.00, 11-10 -10.00, 11-12 10.00',
    '[aged waste] another day moves the living entry; the closed day keeps its waste'
  );

select
  is (
    (
      select
        string_agg(
          k.name || ' ' || b.on_hand_qty::numeric(20, 2) || '/' || b.on_hand_value,
          ' '
          order by
            k.name
        )
      from
        app.item_balances b
        join t_item k on k.id = b.item_id
      where
        k.name in ('A', 'B')
    ),
    'A 8.00/80.00 B 9.00/90.00',
    '[aged waste] and the stock is right'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[aged waste] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[aged waste] a second walk writes nothing'
  );

do $$
begin
  perform pg_temp.at('2026-12-14 13:00:00+00');
  perform pg_temp.remove((select id from t_doc));
end;
$$;

select
  is (
    pg_temp.waste_days ('B'),
    '11-09 10.00, 11-10 -10.00',
    '[aged waste, removed] nothing is left of the living entry, the closed day keeps its waste'
  );

select
  is (
    (
      select
        string_agg(
          k.name || ' ' || b.on_hand_qty::numeric(20, 2) || '/' || b.on_hand_value,
          ' '
          order by
            k.name
        )
      from
        app.item_balances b
        join t_item k on k.id = b.item_id
      where
        k.name in ('A', 'B')
    ),
    'A 10.00/100.00 B 10.00/100.00',
    '[aged waste, removed] the stock is back'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[aged waste, removed] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[aged waste, removed] a second walk writes nothing'
  );

rollback to savepoint s;

-- ---- 6. A shortage of a closed day is booked once
select
  pg_temp.at ('2026-11-09 12:00:00+00');

select
  is (
    pg_temp.count ('2026-10-02 10:00:00+00', '{"A": 8}'),
    'posted',
    '[old count] the count of a closed day is posted'
  );

select
  is (
    pg_temp.bal (pg_temp.id ('A')),
    '8.000000/80.00/10.000000',
    '[old count] its shortage is booked today'
  );

select
  throws_ok (
    $$select pg_temp.count('2026-10-02 10:00:00+00', '{"A": 8}')$$,
    'P0001',
    'back-dated movement not supported yet',
    '[old count] the same count again is refused'
  );

select
  throws_ok (
    $$select pg_temp.count('2026-10-02 11:00:00+00', '{"A": 8}')$$,
    'P0001',
    'back-dated movement not supported yet',
    '[old count] so is a count of an hour later: the book of that day does not show the shortage'
  );

select
  throws_ok (
    $$select pg_temp.count('2026-10-01 20:00:00+00', '{"A": 8}')$$,
    'P0001',
    'back-dated movement not supported yet',
    '[old count] so is a count of an hour before'
  );

select
  throws_ok (
    $$select pg_temp.count('2026-11-07 10:00:00+00', '{"A": 8}')$$,
    'P0001',
    'back-dated movement not supported yet',
    '[old count] and a late count of a day between'
  );

select
  is (
    pg_temp.bal (pg_temp.id ('A')),
    '8.000000/80.00/10.000000',
    '[old count] the stock is as before'
  );

select
  is (
    pg_temp.count ('2026-10-02 10:00:00+00', '{"B": 9}'),
    'posted',
    '[old count] another item can be counted at that instant'
  );

select
  pg_temp.at ('2026-11-10 12:00:00+00');

select
  is (
    pg_temp.count ('2026-11-10 10:00:00+00', '{"A": 7}'),
    'posted',
    '[old count] the next count is an ordinary count'
  );

select
  is (
    pg_temp.bal (pg_temp.id ('A')),
    '7.000000/70.00/10.000000',
    '[old count] that books only what is new'
  );

select
  throws_ok (
    $$select pg_temp.count('2026-10-03 10:00:00+00', '{"A": 7}')$$,
    'P0001',
    'back-dated movement not supported yet',
    '[old count] a count of a closed day after a later count is refused'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    '[old count] the audit finds nothing'
  );

select
  ok (
    pg_temp.r0_both_noop (),
    '[old count] a second walk writes nothing'
  );

rollback to savepoint s;

-- ---- Sixty days are sixty days, also when the last of them has no midnight
select
  is (
    (
      '2027-04-30 00:00'::timestamp at time zone 'Africa/Cairo'
    ) at time zone 'Africa/Cairo',
    '2027-04-30 01:00'::timestamp,
    '[clock] the night of the scene has no midnight'
  );

select
  lives_ok (
    $$select app.assert_accounting_clock_step ('2027-04-30 00:00'::timestamp at time zone 'Africa/Cairo', '2027-03-01 00:00'::timestamp at time zone 'Africa/Cairo')$$,
    '[clock] a step of sixty days goes on'
  );

select
  throws_ok (
    $$select app.assert_accounting_clock_step ('2027-04-30 00:00'::timestamp at time zone 'Africa/Cairo', '2027-02-28 00:00'::timestamp at time zone 'Africa/Cairo')$$,
    '55000',
    null,
    '[clock] a step of sixty-one days is refused'
  );

-- ---- The same entries in any order give the same stock and the same lines
create temp table t_random (seed int, res text) on
commit
drop;

do $$
declare v_events jsonb; v_e jsonb; v_res text[]; v_bad text; v_n int; v_skip boolean;
begin
  for v_seed in 1..14 loop
    perform setseed(v_seed / 50.0);
    select jsonb_agg(jsonb_build_object(
        'at', '2026-11-08 06:00:00+00'::timestamptz + make_interval(mins => n * 170 + floor(random() * 160)::int),
        'op', (array['waste', 'waste', 'buy', 'buy', 'buy', 'count'])[1 + floor(random() * 6)::int],
        'item', (array['M', 'M', 'L', 'S'])[1 + floor(random() * 4)::int],
        'qty', 1 + floor(random() * 6)::int, 'price', 5 * (1 + floor(random() * 9)::int)))
      into v_events from generate_series(0, 8) n;
    v_res := '{}'; v_bad := null; v_skip := false;
    for v_way in 1..3 loop
      begin
        perform pg_temp.at('2026-11-07 12:00:00+00');
        perform pg_temp.sort('2026-10-02 10:00:00+00', 5, 3, 1);
        perform pg_temp.sort('2026-10-02 11:00:00+00', 3, 1, 2);
        perform pg_temp.at('2026-11-10 12:00:00+00');
        for v_e in select e.value from jsonb_array_elements(v_events) with ordinality e (value, n)
          order by case v_way when 1 then e.n when 2 then -e.n else 0 end, md5(v_seed || ':' || e.n)
        loop
          case v_e ->> 'op'
            when 'waste' then perform pg_temp.waste((v_e ->> 'at')::timestamptz, v_e ->> 'item', (v_e ->> 'qty')::numeric);
            when 'buy' then perform pg_temp.buy((v_e ->> 'at')::timestamptz, jsonb_build_object(v_e ->> 'item', jsonb_build_array(v_e -> 'qty', (v_e ->> 'qty')::int * (v_e ->> 'price')::int)));
            else perform pg_temp.count((v_e ->> 'at')::timestamptz, jsonb_build_object(v_e ->> 'item', v_e -> 'qty'));
          end case;
        end loop;
        v_res := v_res || pg_temp.lines ();
        if pg_temp.gap () <> 0 then v_bad := concat_ws(', ', v_bad, 'way ' || v_way || ' gap ' || pg_temp.gap ()); end if;
        if exists (select 1 from app.audit_accounting_state ()) then v_bad := concat_ws(', ', v_bad, 'way ' || v_way || ' audit ' || (select a::text from app.audit_accounting_state () a limit 1)); end if;
        if not pg_temp.r0_both_noop () then v_bad := concat_ws(', ', v_bad, 'way ' || v_way || ' second walk writes'); end if;
        raise exception using errcode = 'P0R01', message = 'undo';
      exception when sqlstate 'P0R01' then null;
      end;
    end loop;
    select count(distinct x) into v_n from unnest(v_res) x;
    insert into t_random values (v_seed, concat_ws(' | ', case when v_n <> 1 then array_to_string(v_res, ' <> ') end, v_bad));
  end loop;
end;
$$;

select
  is (
    (
      select
        string_agg(
          'seed ' || r.seed || ': ' || r.res,
          E'\n'
          order by
            r.seed
        )
      from
        t_random r
      where
        r.res <> ''
    ),
    null,
    '[random] nine entries, saved in three orders'
  );

select
  is (
    (
      select
        count(*)
      from
        t_random
    ),
    14::bigint,
    '[random] every history was run'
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
  v_op text; v_now timestamptz; v_at timestamptz; v_item text; v_docs text[]; v_err text; v_bad jsonb; v_rows jsonb; v_what text; v_qty numeric;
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
        v_op := (array['waste', 'waste', 'waste', 'buy', 'buy', 'buy', 'sort', 'remove', 'count'])[1 + floor(random() * 9)::int];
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
          elsif v_op = 'count' then
            -- What the stock says, or a little more.
            select greatest(b.on_hand_qty, 0) + (array[0, 0, 1])[1 + floor(random() * 3)::int] into v_qty from app.item_balances b where b.item_id = pg_temp.id (v_item);
            perform pg_temp.count(v_now, jsonb_build_object(v_item, coalesce(v_qty, 0)));
          elsif coalesce(cardinality(v_docs), 0) > 0 then
            perform pg_temp.remove(v_docs[cardinality(v_docs)]);
            v_docs := v_docs[1:cardinality(v_docs) - 1];
          end if;
        exception when others then
          if sqlerrm not like 'not enough stock to sort%' and not (v_op = 'count' and sqlerrm = 'back-dated movement not supported yet') then v_err := sqlstate || ' ' || sqlerrm; end if;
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
        v_rows := v_rows || jsonb_build_object('step', v_step, 'op', v_op, 'err', v_err, 'shares', (select count(*) from app.stock_movements sm where sm.settlement_event_id is not null and sm.posting_bucket = 'cogs' and sm.total_cost <> 0));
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
    '[steps] a second walk, the audit and the total hold after every entry'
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
    '[steps] no entry is refused, except a sort of more than there is and a second count at one instant'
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
    '[steps] most runs book the price of a closed sort'
  );

rollback to savepoint s;

select
  is (
    pg_temp.gap (),
    0.00,
    '[end] the scenes left nothing behind'
  );

select
  *
from
  finish ();

rollback;
