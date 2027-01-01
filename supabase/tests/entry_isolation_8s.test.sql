-- PR 63 round 8s. An entry of a source (what app.source_entry_end tells) keeps to
-- itself: its differences, what of it still stands, and the path of its correction.
-- And no effect of a decision stands before the sale or the waste that it follows.
-- The expected numbers are worked out by hand from purchases, sales and waste.
begin;

create extension if not exists pgtap
with
  schema extensions;

set
  local search_path = public,
  extensions;

select
  plan (47);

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
    'cd000000-0000-4000-8000-0000000000e1',
    'authenticated',
    'authenticated',
    'entry8s@theshark.test',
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
  ('cd000000-0000-4000-8000-0000000000e1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"cd000000-0000-4000-8000-0000000000e1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('cd000000-0000-4000-8000-0000000000e4', 'A'),
  ('cd000000-0000-4000-8000-0000000000e5', 'B');

insert into
  app.stock_items (
    id,
    name,
    kind,
    base_unit,
    count_frequency,
    loss_pct
  )
select
  k.id,
  '8s ' || k.name,
  'seafood',
  'kg',
  'daily',
  0
from
  t_item k;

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
    ),
    gen_random_uuid()
  );

select
  app.activate_inventory (
    gen_random_uuid(),
    app.opening_manifest_token (),
    '{}'::uuid[]
  );

create function pg_temp.at (p_at timestamptz) returns void language sql as $$
  select set_config('app.test_clock', p_at::text, true), set_config('app.t_change_chosen', '', true);
$$;

create function pg_temp.id (p_name text) returns uuid language sql as $$
  select id from t_item where name = p_name;
$$;

create function pg_temp.waste (
  p_at timestamptz,
  p_item text,
  p_qty numeric,
  p_reason text default 'spoilage'
) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_strip_nulls(jsonb_build_object('occurred_at', p_at, 'reason_code', p_reason,
    'explanation', case when p_reason = 'other' then 'x' end,
    'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id(p_item), 'quantity', p_qty::text, 'unit', 'kg'))))) ->> 'document_id';
$$;

create function pg_temp.correct (
  p_doc text,
  p_at timestamptz,
  p_lines jsonb,
  p_reason text default 'spoilage'
) returns text language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_strip_nulls(jsonb_build_object('predecessor_id', p_doc, 'occurred_at', p_at, 'reason_code', p_reason,
    'explanation', case when p_reason = 'other' then 'x' end,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id(e.key), 'quantity', e.value #>> '{}', 'unit', 'kg') order by e.key) from jsonb_each(p_lines) e)))) ->> 'document_id';
$$;

create function pg_temp.buy (p_at timestamptz, p_lines jsonb) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_purchase (jsonb_build_object('request_id', gen_random_uuid(), 'purchased_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id(e.key), 'quantity', e.value ->> 0, 'unit', 'kg', 'amount_paid', e.value ->> 1,
      'expected_base_unit', 'kg', 'expected_factor', '1') order by e.key desc) from jsonb_each(p_lines) e)));
$$;

create function pg_temp.map_item (p_pos text, p_item uuid) returns void language plpgsql as $$
declare v_tok text; v_cid bigint;
begin
  insert into app.costing_changes (request_id, kind, payload, result) values (gen_random_uuid(), 'owner', '{}'::jsonb, '{}'::jsonb) returning id into v_cid;
  if not exists (select 1 from app.item_loss_versions where item_id = p_item and superseded_change_id is null) then
    insert into app.item_loss_versions (effective_from, created_change_id, item_id, loss_pct) values ('2000-01-01 00:00:00+00', v_cid, p_item, 0);
  end if;
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_option_policy (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8s');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8s');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8s');
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid(), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8s');
  end if;
end;
$$;

create function pg_temp.drain () returns void language plpgsql as $$
declare v_res jsonb; v_head jsonb; v_i int := 0;
begin
  loop
    v_i := v_i + 1; exit when v_i > 60;
    perform set_config('app.t_change_chosen', '', true);
    if exists (select 1 from app.accounting_rederive_spans where completed_at is null) then
      perform app.run_accounting_work (gen_random_uuid(), 1, null, null); continue;
    end if;
    v_head := app.accounting_next_work () -> 'head';
    exit when v_head is null;
    v_res := app.run_accounting_work (gen_random_uuid(), 1, v_head ->> 'order_id', (v_head ->> 'work_generation')::int);
    exit when v_res ->> 'status' in ('empty', 'busy', 'sync_running', 'not_activated');
  end loop;
end;
$$;

create function pg_temp.sell (
  p_oid text,
  p_at timestamptz,
  p_lines jsonb,
  p_rev int,
  p_status text default 'complete'
) returns void language plpgsql as $$
declare v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_run := app.start_pos_sync_run ('recent');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-8s', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', p_oid, 'order_number', 9101, 'shift_id', 'sh-8s', 'status', p_status, 'order_type', 'hall', 'payment_type', 'cash',
      'ordered_at', p_at, 'subtotal', 100, 'discount', 0, 'tax', 0, 'service_tax', 0, 'delivery_fee', 0, 'total', 100,
      'financial_revision', p_rev, 'last_financial_operation_key', 'op-' || p_rev, 'pos_update_time', current_setting('app.test_clock')::timestamptz,
      'content_hash', repeat(substr(md5(p_oid || ':' || p_rev::text), 1, 2), 32),
      'lines', (select jsonb_agg(jsonb_build_object('line_id', 'l-' || e.key, 'item_id', 'dish-' || e.key, 'item_name', 'dish-' || e.key, 'size_name', null,
        'quantity', e.value, 'unit_price', 0, 'line_total', 0, 'options', '[]'::jsonb) order by e.key) from jsonb_each(p_lines) e))),
    null);
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  perform pg_temp.drain ();
end;
$$;

create function pg_temp.line (p_bucket text) returns numeric language sql as $$
  select coalesce(-sum(coalesce(s.amount, sm.total_cost)), 0)::numeric(14, 2)
  from app.stock_movements sm
  left join app.stock_movements t on t.id = sm.adjusts_movement_id
  left join app.reversal_settlement_splits s on s.reversal_movement_id = sm.id
  where coalesce(s.bucket, sm.posting_bucket, sm.closed_bucket, app.profit_bucket(coalesce(t.movement_type, sm.movement_type))) = p_bucket;
$$;

create function pg_temp.count (p_at timestamptz, p_lines jsonb) returns text language plpgsql as $$
declare v_payload jsonb; v_run bigint;
begin
  perform set_config('app.t_change_chosen', '', true);
  v_payload := jsonb_build_object('request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', p_at,
    'lines', (select jsonb_agg(jsonb_build_object('item_id', pg_temp.id (e.key), 'counted_qty', e.value #>> '{}', 'expected_base_unit', 'kg') order by e.key desc) from jsonb_each(p_lines) e));
  perform app.record_count (v_payload);
  v_run := app.start_pos_sync_run ('window35');
  perform app.ingest_pos_batch (v_run,
    jsonb_build_array(jsonb_build_object('id', 'sh-8s', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
  perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
  update app.pos_sync_runs r
  set started_at = greatest(r.started_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(q.prepared_at) from app.stock_count_requests q) + interval '2 seconds')
  where r.id = v_run;
  return app.record_count (v_payload) ->> 'status';
end;
$$;

create function pg_temp.take_back (p_doc text) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_build_object('predecessor_id', p_doc, 'lines', '[]'::jsonb));
$$;

-- What a second walk of each kind must leave untouched.
create function pg_temp.snap () returns text language sql as $$
  select (select md5(string_agg(concat_ws('|', sm.id, sm.item_id, sm.occurred_at, sm.quantity, sm.total_cost, sm.posting_bucket), ',' order by sm.id)) from app.stock_movements sm)
    || (select string_agg(concat_ws('|', k.name, b.on_hand_qty::numeric(20, 6), b.on_hand_value), ' ' order by k.name) from app.item_balances b join t_item k on k.id = b.item_id);
$$;

create function pg_temp.walks_change_nothing () returns boolean language plpgsql as $$
declare v_s0 text; v_s1 text; v_s2 text; v_items uuid[];
begin
  select array_agg(id) into v_items from t_item;
  v_s0 := pg_temp.snap();
  begin
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s1 := pg_temp.snap();
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, 'entry_8s_full' from app.replay_checkpoints cp
    where not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s2 := pg_temp.snap();
    raise exception using errcode = 'ZZ002';
  exception when sqlstate 'ZZ002' then null;
  end;
  return v_s1 = v_s0 and v_s2 = v_s0;
end;
$$;

-- Stock of A and B, the three cost lines, open audit rows, work left or parked,
-- and whether both kinds of replay leave the books as they are.
create function pg_temp.told () returns text language sql as $$
  select format('%s cogs=%s waste=%s count=%s audit=%s work=%s walks=%s',
    (select string_agg(format('%s %s/%s', k.name, b.on_hand_qty::numeric(12, 2), b.on_hand_value), ' ' order by k.name)
      from app.item_balances b join t_item k on k.id = b.item_id),
    pg_temp.line('cogs'), pg_temp.line('waste'), pg_temp.line('count'),
    (select count(*) from app.audit_accounting_state()),
    (select count(*) from app.accounting_work_queue q where q.eligible)
      + (select count(*) from app.accounting_work_state w where w.failed_at is not null),
    case when pg_temp.walks_change_nothing() then 'same' else 'differ' end);
$$;

-- Every scene runs alone and leaves nothing behind.
create function pg_temp.scene (p_sql text) returns text language plpgsql as $$
declare v_told text;
begin
  begin
    execute p_sql;
    v_told := pg_temp.told();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return v_told;
    when others then
      return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end;
$$;

-- ---------------------------------------------------------------------------
-- Finding 2: a return takes only the differences of its own entry.
-- B opens with 10 for 100 and all of it is wasted. An order gets 1 B in a closed
-- correction (a deficit at 10), is canceled as prepared, the purchase of 13:30 pays
-- that deficit, B is removed again (the return gives the paid unit back), and the
-- order comes back as a sale dated before both purchases. A: 2 units for 20.
-- The later purchase (13:45) pays the new sale, so it costs p_c2; the returned unit
-- of the old entry is on the shelf at p_c1.
--   costs 50 and 30: B 1/50, cogs 20 + 30 = 50; 80 + 50 + 50 + 100 = 100 + 180.
--   costs 1 and 1:   B 1/1,  cogs 20 + 1 = 21.
--   reopened:        A 10/100, cogs 0, B 2/(p_c1 + p_c2), waste 100.
-- With a count of 0 B at 13:45 in place of the purchase, the count finds the unit
-- that pays the new sale at a value p: cogs 20 + p and count -p, so cogs + count = 20,
-- and B keeps the returned unit at 50.
-- ---------------------------------------------------------------------------
create function pg_temp.old_return (p_c1 int, p_c2 int, p_how text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.map_item('dish-B', pg_temp.id('B'));
  perform pg_temp.at('2026-11-09 12:00:00+00');
  perform pg_temp.waste('2026-11-08 08:00:00+00', 'B', 10);
  perform pg_temp.sell('ord-8s', '2026-11-08 12:00:00+00', '{"A": 2}', 1);
  perform pg_temp.sell('ord-8s', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 2);
  perform pg_temp.at('2026-11-10 13:00:00+00');
  perform pg_temp.sell('ord-8s', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 3, 'canceled');
  perform pg_temp.at('2026-11-10 13:30:00+00');
  perform pg_temp.buy('2026-11-10 13:30:00+00', jsonb_build_object('B', jsonb_build_array(1, p_c1)));
  if p_how = 'in time' then
    perform pg_temp.at('2026-11-10 13:45:00+00');
    perform pg_temp.buy('2026-11-10 13:45:00+00', jsonb_build_object('B', jsonb_build_array(1, p_c2)));
  end if;
  perform pg_temp.at('2026-11-10 14:00:00+00');
  perform pg_temp.sell('ord-8s', '2026-11-10 11:00:00+00', '{"A": 2}', 4, 'canceled');
  perform pg_temp.at('2026-11-11 12:00:00+00');
  perform pg_temp.sell('ord-8s', '2026-11-10 10:00:00+00', '{"A": 2, "B": 1}', 5);
  perform pg_temp.at('2026-11-11 12:30:00+00');
  if p_how in ('late', 'reopened') then
    perform pg_temp.buy('2026-11-10 13:45:00+00', jsonb_build_object('B', jsonb_build_array(1, p_c2)));
    perform pg_temp.drain();
  elsif p_how = 'count' then
    if pg_temp.count('2026-11-10 13:45:00+00', '{"B": 0}') = 'waiting_for_sync' then
      raise exception 'the count was not posted';
    end if;
    perform pg_temp.drain();
  end if;
  if p_how = 'reopened' then
    perform pg_temp.at('2026-11-11 13:00:00+00');
    perform pg_temp.sell('ord-8s', '2026-11-10 10:00:00+00', '{"A": 2, "B": 1}', 6, 'active');
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format(
        'select pg_temp.old_return(%s, %s, %L)',
        k.c1,
        k.c2,
        k.how
      )
    ),
    k.expected,
    format(
      '[old return] purchases of %s and %s, the second %s',
      k.c1,
      k.c2,
      k.how
    )
  )
from
  (
    values
      (
        1,
        50,
        30,
        'late',
        'A 8.00/80.00 B 1.00/50.00 cogs=50.00 waste=100.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        50,
        30,
        'reopened',
        'A 10.00/100.00 B 2.00/80.00 cogs=0.00 waste=100.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        1,
        1,
        'late',
        'A 8.00/80.00 B 1.00/1.00 cogs=21.00 waste=100.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        50,
        30,
        'in time',
        'A 8.00/80.00 B 1.00/50.00 cogs=50.00 waste=100.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, c1, c2, how, expected)
order by
  k.n;

select
  is (
    (
      select
        format(
          'B=%s cogs+count=%s audit=%s',
          substring(
            x.t
            from
              'B (\S+)'
          ),
          substring(
            x.t
            from
              'cogs=(\S+)'
          )::numeric + substring(
            x.t
            from
              'count=(\S+)'
          )::numeric,
          substring(
            x.t
            from
              'audit=(\d+ work=\d+ walks=\w+)'
          )
        )
      from
        (
          select
            pg_temp.scene ($q$select pg_temp.old_return(50, 0, 'count')$q$) as t
        ) x
    ),
    'B=1.00/50.00 cogs+count=20.00 audit=0 work=0 walks=same',
    '[old return] the second unit comes from a count'
  );

-- ---------------------------------------------------------------------------
-- Finding 3: only the living entry steers. A sale of 2 A (2 October) is opened
-- again 38 days later: all of it comes back. The same order is sold on 10 November,
-- before a purchase of 2 A for 100, and then changed to 4 A. The units left the
-- shelf before the purchase, so each cost 10: 4 cost 40 and 8 are left for 160.
-- Changed to 3: cogs 30, 9/170. Canceled as prepared: the 40 become waste.
-- Opened again: 12/200.
-- ---------------------------------------------------------------------------
create function pg_temp.entry_again (p_then text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-10-02 12:00:00+00');
  perform pg_temp.sell('ord-3', '2026-10-02 12:00:00+00', '{"A": 2}', 1);
  perform pg_temp.at('2026-11-09 12:00:00+00');
  perform pg_temp.sell('ord-3', '2026-10-02 12:00:00+00', '{"A": 2}', 2, 'active');
  perform pg_temp.at('2026-11-10 12:00:00+00');
  perform pg_temp.sell('ord-3', '2026-11-10 10:00:00+00', '{"A": 2}', 3);
  perform pg_temp.at('2026-11-11 12:00:00+00');
  perform pg_temp.buy('2026-11-11 11:00:00+00', '{"A": [2, 100]}');
  perform pg_temp.drain();
  perform pg_temp.at('2026-11-12 12:00:00+00');
  perform pg_temp.sell('ord-3', '2026-11-10 10:00:00+00', '{"A": 4}', 4);
  if p_then = 'none' then return; end if;
  perform pg_temp.at('2026-11-12 13:00:00+00');
  if p_then = 'three' then
    perform pg_temp.sell('ord-3', '2026-11-10 10:00:00+00', '{"A": 3}', 5);
  else
    perform pg_temp.sell('ord-3', '2026-11-10 10:00:00+00', '{"A": 4}', 5, p_then);
  end if;
end;
$$;

select
  is (
    pg_temp.scene (format('select pg_temp.entry_again(%L)', k.then_)),
    k.expected,
    format('[entry again] then %s', k.then_)
  )
from
  (
    values
      (
        1,
        'none',
        'A 8.00/160.00 B 10.00/100.00 cogs=40.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'three',
        'A 9.00/170.00 B 10.00/100.00 cogs=30.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'canceled',
        'A 8.00/160.00 B 10.00/100.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        'active',
        'A 12.00/200.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, then_, expected)
order by
  k.n;

-- The same with a waste document of 2 October (2 A and 1 B): A is taken out of it 38
-- days later (2/20 come back), 2 A are bought for 100, and A is put back with 4 units.
-- That is a closed correction, so it costs today's average: 4 x 200 / 12 = 66.67. Then
-- 3 units: one goes back for its share, 66.67 / 4 = 16.67. Voided: nothing is left.
create function pg_temp.document_again (p_then text) returns void language plpgsql as $$
declare
  v_doc text;
begin
  perform pg_temp.at('2026-10-02 12:00:00+00');
  v_doc := pg_temp.waste('2026-10-02 11:00:00+00', 'A', 2);
  v_doc := pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', '{"A": 2, "B": 1}');
  perform pg_temp.at('2026-11-09 12:00:00+00');
  v_doc := pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', '{"B": 1}');
  perform pg_temp.at('2026-11-10 12:00:00+00');
  perform pg_temp.buy('2026-11-10 12:00:00+00', '{"A": [2, 100]}');
  perform pg_temp.at('2026-11-11 12:00:00+00');
  v_doc := pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', '{"A": 4, "B": 1}');
  perform pg_temp.at('2026-11-12 12:00:00+00');
  if p_then = '3 units' then
    v_doc := pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', '{"A": 3, "B": 1}');
  elsif p_then = 'voided' then
    perform pg_temp.take_back(v_doc);
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.document_again(%L)', k.then_)
    ),
    k.expected,
    format('[document again] %s', k.then_)
  )
from
  (
    values
      (
        1,
        '4 units',
        'A 8.00/133.33 B 9.00/90.00 cogs=0.00 waste=76.67 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        '3 units',
        'A 9.00/150.00 B 9.00/90.00 cogs=0.00 waste=60.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'voided',
        'A 12.00/200.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, then_, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- Finding 4: an effect never stands before its cause. The POS clock runs ahead:
-- the order is dated 22:01, the decision about it is taken at 21:59:30. A purchase
-- of 10 A for 300 dated 22:00 makes the unit cost (100 + 300) / 20 = 20, so the
-- 2 units cost 40: all of it waste after a cancellation (18/360), nothing after the
-- order is opened again (20/400).
-- Between two instants: a purchase of 5 for 100 dated 22:02 changes nothing before it
-- (and leaves a checkpoint), then 10 for 500 dated 22:00:30, after the decision and
-- before the sale: (100 + 300 + 500) / 30 = 30, so the 2 units cost 60, 33/940 stay.
-- Completed again with 3 units ten days later: they cost 20 each, 17/340 stay. The
-- same 35 days after the sale: 3 units for 20 each as well, because the decision and
-- the sale close together and nothing was bought since.
-- ---------------------------------------------------------------------------
create function pg_temp.ahead (p_status text, p_how text) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-09 21:58:00+00');
  perform pg_temp.sell('ord-ahead', '2026-11-09 22:01:00+00', '{"A": 2}', 1);
  if p_how = 'purchase first' then
    perform pg_temp.at('2026-11-09 22:00:10+00');
    perform pg_temp.buy('2026-11-09 22:00:00+00', '{"A": [10, 300]}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-11-09 22:00:30+00');
  else
    perform pg_temp.at('2026-11-09 21:59:30+00');
  end if;
  perform pg_temp.sell('ord-ahead', '2026-11-09 22:01:00+00', '{"A": 2}', 2, p_status);
  -- The order is due at 22:01 by the ledger clock; until then it waits (8u T4).
  perform pg_temp.at('2026-11-09 22:01:00+00');
  perform pg_temp.drain();
  if p_how <> 'purchase first' then
    perform pg_temp.at(case when p_how = '35 days later' then '2026-12-14 12:00:00+00'::timestamptz else '2026-11-10 12:00:00+00' end);
    perform pg_temp.buy('2026-11-09 22:00:00+00', '{"A": [10, 300]}');
    perform pg_temp.drain();
  end if;
  if p_how = 'between' then
    perform pg_temp.at('2026-11-11 12:00:00+00');
    perform pg_temp.buy('2026-11-09 22:02:00+00', '{"A": [5, 100]}');
    perform pg_temp.drain();
    perform pg_temp.at('2026-11-12 12:00:00+00');
    perform pg_temp.buy('2026-11-09 22:00:30+00', '{"A": [10, 500]}');
    perform pg_temp.drain();
  elsif p_how like 'completed%' then
    perform pg_temp.at(case when p_how = 'completed in time' then '2026-11-20 12:00:00+00'::timestamptz else '2026-12-14 12:00:00+00' end);
    perform pg_temp.sell('ord-ahead', '2026-11-09 22:01:00+00', '{"A": 3}', 3);
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format('select pg_temp.ahead(%L, %L)', k.status, k.how)
    ),
    k.expected,
    format('[clock ahead] %s, %s', k.status, k.how)
  )
from
  (
    values
      (
        1,
        'canceled',
        'purchase next day',
        'A 18.00/360.00 B 10.00/100.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        'active',
        'purchase next day',
        'A 20.00/400.00 B 10.00/100.00 cogs=0.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        'canceled',
        '35 days later',
        'A 18.00/360.00 B 10.00/100.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        'canceled',
        'purchase first',
        'A 18.00/360.00 B 10.00/100.00 cogs=0.00 waste=40.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        5,
        'canceled',
        'between',
        'A 33.00/940.00 B 10.00/100.00 cogs=0.00 waste=60.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        6,
        'canceled',
        'completed in time',
        'A 17.00/340.00 B 10.00/100.00 cogs=60.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        7,
        'canceled',
        'completed after 35 days',
        'A 17.00/340.00 B 10.00/100.00 cogs=60.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, status, how, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- Finding 5: a closed quantity addition that the replacement would unwind sends the
-- correction down the closed path. An order of 2 A dated 22:01 is moved to 2 October
-- with 3 A, then back with 4 A (two closed additions), then changed to 5 A around the
-- day boundary: 5 units at 10 are sold, 5/50 are left. Canceled: the 50 become waste.
-- ---------------------------------------------------------------------------
create function pg_temp.additions (p_change timestamptz, p_cancel boolean) returns void language plpgsql as $$
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.at('2026-11-09 21:58:00+00');
  perform pg_temp.sell('ord-5', '2026-11-09 22:01:00+00', '{"A": 2}', 1);
  perform pg_temp.at('2026-11-09 21:59:00+00');
  perform pg_temp.sell('ord-5', '2026-10-02 12:00:00+00', '{"A": 3}', 2);
  perform pg_temp.at('2026-11-09 21:59:30+00');
  perform pg_temp.sell('ord-5', '2026-11-09 22:01:00+00', '{"A": 4}', 3);
  perform pg_temp.at(p_change);
  perform pg_temp.sell('ord-5', '2026-11-09 22:01:00+00', '{"A": 5}', 4);
  if p_cancel then
    perform pg_temp.at(p_change + interval '1 hour');
    perform pg_temp.sell('ord-5', '2026-11-09 22:01:00+00', '{"A": 5}', 5, 'canceled');
  end if;
end;
$$;

select
  is (
    pg_temp.scene (
      format(
        'select pg_temp.additions(%L, %L)',
        k.at,
        k.cancel
      )
    ),
    k.expected,
    format(
      '[additions] changed on %s%s',
      to_char(k.at::timestamptz at time zone 'UTC', 'MM-DD'),
      case
        when k.cancel then ', then canceled'
        else ''
      end
    )
  )
from
  (
    values
      (
        1,
        '2026-12-13 12:00:00+00',
        false,
        'A 5.00/50.00 B 10.00/100.00 cogs=50.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        2,
        '2026-12-14 12:00:00+00',
        false,
        'A 5.00/50.00 B 10.00/100.00 cogs=50.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        3,
        '2026-12-15 12:00:00+00',
        false,
        'A 5.00/50.00 B 10.00/100.00 cogs=50.00 waste=0.00 count=0.00 audit=0 work=0 walks=same'
      ),
      (
        4,
        '2026-12-14 12:00:00+00',
        true,
        'A 5.00/50.00 B 10.00/100.00 cogs=0.00 waste=50.00 count=0.00 audit=0 work=0 walks=same'
      )
  ) k (n, at, cancel, expected)
order by
  k.n;

-- ---------------------------------------------------------------------------
-- Random stories of one order and one waste document of A. The document always
-- holds 1 B too, so that A can be taken out of it and put back. The order is
-- completed, opened again, canceled, changed and moved, with jumps of up to 37
-- days and purchases (some dated earlier) between; in some entries the POS clock
-- is two minutes ahead. After every step: the audit is empty, every pound is on
-- the shelf, in cost of goods or in waste, and no return takes back less than 0.
-- At the end everything is taken back: no cost is left and the stock is worth what
-- was bought.
-- ---------------------------------------------------------------------------
create function pg_temp.r (p_seed int, p_step int, p_k text, p_n int) returns int language sql immutable as $$
  select (('x' || substr(md5(p_seed || ':' || p_step || ':' || p_k), 1, 7))::bit(28)::int) % p_n;
$$;

create function pg_temp.story (p_seed int) returns text language plpgsql as $$
declare
  v_now timestamptz := '2026-10-02 09:00:00+00';
  v_in numeric := 200; v_at timestamptz; v_log text := ''; v_bad text := '-'; v_op int; v_kg int; v_amt int;
  v_oat timestamptz; v_oqty int := 0; v_ost text; v_rev int := 0;
  v_doc text; v_dat timestamptz; v_dqty int := 0; v_total numeric; v_told text;
begin
 begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  for i in 1..10 loop
    v_now := v_now + make_interval(days => (array[0, 1, 3, 12, 37])[1 + pg_temp.r(p_seed, i, 'jump', 5)], hours => 1 + pg_temp.r(p_seed, i, 'h', 5));
    perform pg_temp.at(v_now);
    v_at := case when pg_temp.r(p_seed, i, 'ahead', 3) = 0 then v_now + interval '2 minutes'
      else greatest(v_now - make_interval(hours => pg_temp.r(p_seed, i, 'back', 60)), '2026-10-01 10:00:00+00'::timestamptz) end;
    v_op := pg_temp.r(p_seed, i, 'op', 10);
    if i = 1 or (v_op < 4 and v_rev > 0) or (v_rev = 0 and v_op < 2) then
      v_oqty := 1 + pg_temp.r(p_seed, i, 'qty', 8);
      v_ost := (array['complete', 'complete', 'canceled', 'active'])[1 + pg_temp.r(p_seed, i, 'st', 4)];
      if v_rev = 0 then v_ost := 'complete'; end if;
      if v_rev = 0 or pg_temp.r(p_seed, i, 'move', 3) = 0 then v_oat := v_at; end if;
      v_rev := v_rev + 1;
      perform pg_temp.sell('ord-r', v_oat, jsonb_build_object('A', v_oqty), v_rev, v_ost);
      -- An order dated ahead is posted when its time has come (8u T4).
      if v_oat > v_now then perform pg_temp.at(v_oat); end if;
      v_log := v_log || format(' | %s order %s %s at %s', to_char(v_now, 'MM-DD HH24'), v_oqty, v_ost, to_char(v_oat, 'MM-DD HH24:MI'));
    elsif i = 2 or v_op < 7 then
      v_kg := pg_temp.r(p_seed, i, 'wqty', 7);
      if v_doc is null then
        v_dqty := 1 + v_kg; v_dat := v_at;
        v_doc := pg_temp.waste(v_dat, 'A', v_dqty);
        v_doc := pg_temp.correct(v_doc, v_dat, jsonb_build_object('A', v_dqty, 'B', 1));
      else
        v_dqty := v_kg;
        if pg_temp.r(p_seed, i, 'move', 3) = 0 then v_dat := least(v_at, v_now); end if;
        v_doc := pg_temp.correct(v_doc, v_dat, case when v_dqty = 0 then '{"B": 1}'::jsonb else jsonb_build_object('A', v_dqty, 'B', 1) end);
      end if;
      v_log := v_log || format(' | %s waste %s at %s', to_char(v_now, 'MM-DD HH24'), v_dqty, to_char(v_dat, 'MM-DD HH24:MI'));
    else
      v_kg := 1 + pg_temp.r(p_seed, i, 'kg', 6); v_amt := v_kg * (3 + pg_temp.r(p_seed, i, 'price', 60));
      v_at := case when pg_temp.r(p_seed, i, 'late', 2) = 0 then least(v_at, v_now) else v_now end;
      perform pg_temp.buy(v_at, jsonb_build_object('A', jsonb_build_array(v_kg, v_amt)));
      v_in := v_in + v_amt;
      v_log := v_log || format(' | %s buy %s/%s at %s', to_char(v_now, 'MM-DD HH24'), v_kg, v_amt, to_char(v_at, 'MM-DD HH24:MI'));
    end if;
    perform pg_temp.drain();
    if v_bad = '-' then
      select sum(b.on_hand_value) into v_total from app.item_balances b join t_item k on k.id = b.item_id;
      if v_total + pg_temp.line('cogs') + pg_temp.line('waste') <> v_in then
        v_bad := format('money after step %s: stock %s cogs %s waste %s bought %s', i, v_total, pg_temp.line('cogs'), pg_temp.line('waste'), v_in);
      elsif exists (select 1 from app.audit_accounting_state()) then
        v_bad := format('audit after step %s: %s', i, (select string_agg(a.check_name || ' ' || a.expected || '/' || a.found, ';') from app.audit_accounting_state() a));
      elsif exists (select 1 from app.dependent_operation_heads h join app.dependent_operation_class_amounts c on c.operation_id = h.id
          where h.operation_kind = 'return' and h.cancelled_at is null and c.required_amount < 0) then
        v_bad := format('negative credit after step %s', i);
      elsif exists (select 1 from app.accounting_work_state w where w.failed_at is not null) then
        v_bad := format('parked order after step %s', i);
      end if;
    end if;
  end loop;
  if v_bad = '-' and not pg_temp.walks_change_nothing() then v_bad := 'a second walk changes the books'; end if;
  if v_rev > 0 and v_ost <> 'active' then
    v_now := v_now + interval '1 hour'; perform pg_temp.at(v_now);
    perform pg_temp.sell('ord-r', v_oat, jsonb_build_object('A', v_oqty), v_rev + 1, 'active');
  end if;
  if v_doc is not null then
    v_now := v_now + interval '1 hour'; perform pg_temp.at(v_now);
    perform pg_temp.take_back(v_doc);
  end if;
  perform pg_temp.drain();
  select sum(b.on_hand_value) into v_total from app.item_balances b join t_item k on k.id = b.item_id;
  if v_bad = '-' and pg_temp.line('cogs') = 0 and pg_temp.line('waste') = 0 and v_total = v_in
    and not exists (select 1 from app.audit_accounting_state()) and pg_temp.walks_change_nothing() then
    v_told := 'ok';
  else
    v_told := format('BAD cogs=%s waste=%s stock=%s bought=%s [%s]%s', pg_temp.line('cogs'), pg_temp.line('waste'), v_total, v_in, v_bad, v_log);
  end if;
  raise exception using errcode = 'P0R01', message = 'undo';
 exception
  when sqlstate 'P0R01' then
    return v_told;
  when others then
    return 'ERROR ' || sqlstate || ' ' || sqlerrm || v_log;
 end;
end;
$$;

select
  is (
    pg_temp.story (k.seed),
    'ok',
    format('[story] %s', k.seed)
  )
from
  generate_series(1, 24) k (seed)
order by
  k.seed;

select
  *
from
  finish ();

rollback;
