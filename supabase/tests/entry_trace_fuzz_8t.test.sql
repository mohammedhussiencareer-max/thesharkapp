-- PR 63 round 8t. Random stories against the family of the four findings of the
-- final review: two metamorphic rules, told below before the generator.
begin;

create extension if not exists pgtap
with
  schema extensions;

set
  local search_path = public,
  extensions;

select
  plan (75);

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
    'cf000000-0000-4000-8000-0000000000e1',
    'authenticated',
    'authenticated',
    'entry8u@theshark.test',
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
  ('cf000000-0000-4000-8000-0000000000e1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"cf000000-0000-4000-8000-0000000000e1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('cf000000-0000-4000-8000-0000000000e4', 'A'),
  ('cf000000-0000-4000-8000-0000000000e5', 'B');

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
    'cf000000-0000-4000-8000-0000000000e6',
    '8u M',
    'fish_mixed',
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
select
  k.id,
  '8u ' || k.name,
  case
    when k.name = 'A' then 'fish_size'
    else 'seafood'
  end,
  'kg',
  'daily',
  0,
  case
    when k.name = 'A' then 'cf000000-0000-4000-8000-0000000000e6'::uuid
  end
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
            case
              when k.id = 'cf000000-0000-4000-8000-0000000000e6' then '50'
              else '10'
            end,
            'expected_base_unit',
            'kg',
            'expected_factor',
            '1'
          )
        )
      from
        (
          select
            id
          from
            t_item
          union all
          select
            'cf000000-0000-4000-8000-0000000000e6'::uuid
        ) k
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
  perform app.set_pos_option_policy (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8u');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8u');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8u');
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid(), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8u');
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
    jsonb_build_array(jsonb_build_object('id', 'sh-8u', 'opened_at', '2026-10-01T08:00:00Z', 'closed_at', '2026-10-01T09:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-01T09:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', p_oid, 'order_number', 9101, 'shift_id', 'sh-8u', 'status', p_status, 'order_type', 'hall', 'payment_type', 'cash',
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
    jsonb_build_array(jsonb_build_object('id', 'sh-8u', 'opened_at', '2026-10-01T08:00:00Z', 'closed_at', '2026-10-01T09:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-01T09:00:00Z', 'transactions', '[]'::jsonb)),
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
  select array_agg(id) || 'cf000000-0000-4000-8000-0000000000e6'::uuid into v_items from t_item;
  v_s0 := pg_temp.snap();
  begin
    perform set_config('app.t_change_chosen', '', true);
    perform app.replay_execute (v_items, '[]'::jsonb, gen_random_uuid (), true);
    v_s1 := pg_temp.snap();
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, 'entry_8u_full' from app.replay_checkpoints cp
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
-- Random stories. No random(): every choice is md5 of seed, step and label.
-- A story is a list of steps at increasing wall times: versions of two orders and
-- of a waste document (items A and B), purchases (some dated 1 to 10 minutes
-- ahead of the clock), counts (some at the instant of a sale) and sorts of M
-- into A.
--
-- a. A finished entry leaves no trace. An order or a waste document is posted,
--    perhaps changed, and fully returned (reopened, voided), soon or after the 35
--    days; an order id of the story can be the one that is used again later.
--    With no purchase, count or sort between its posting and its full return, the
--    stock, the open deficits and the cost lines are those of the story without
--    it. With such an event between them the average of that time moves, so what
--    other documents cost can differ; what still holds exactly is: the same
--    quantities and open deficits, no money is made or lost, and an episode with
--    its own id has nothing recognized any more (the return is the charge).
-- b. Only the last word counts inside the window: the final state is that of a
--    ledger in which each document was entered once, with its final content. A
--    canceled order is completed and canceled at the step that first canceled it.
--    Money may differ by 0.01 for each sale that is stored in more than one
--    piece, quantities and open deficits are exact.
--    In b a purchase dated at the instant of a sale moves 1 second later: at
--    one instant the one entered first stands first, and the ledger of last
--    words enters them in another order.
-- After every run: the audit is empty, no work is left, no order is parked and
-- every pound is on the shelf, in cost of goods, in waste or in a count.
-- ---------------------------------------------------------------------------
create function pg_temp.r (p_seed int, p_step int, p_k text, p_n int) returns int language sql immutable as $$
  select (('x' || substr(md5(p_seed || ':' || p_step || ':' || p_k), 1, 7))::bit(28)::int) % p_n;
$$;

create function pg_temp.some_lines (p_seed int, p_step int) returns jsonb language plpgsql immutable as $$
declare
  v_kind int := pg_temp.r(p_seed, p_step, 'kind', 4);
  v_a int := 1 + pg_temp.r(p_seed, p_step, 'qa', 8);
  v_b int := 1 + pg_temp.r(p_seed, p_step, 'qb', 8);
begin
  if v_kind = 0 then return jsonb_build_object('A', v_a);
  elsif v_kind = 1 then return jsonb_build_object('B', v_b);
  end if;
  return jsonb_build_object('A', v_a, 'B', v_b);
end;
$$;

-- p_wide: jumps of up to 40 days (rule a); else everything stays in the window.
create function pg_temp.story_of (p_seed int, p_wide boolean) returns jsonb language plpgsql as $$
declare
  v_ops jsonb := '[]'::jsonb;
  v_now timestamptz := '2026-10-02 09:00:00+00';
  v_at timestamptz;
  v_op int;
  v_id text;
  v_docs jsonb := '{}'::jsonb;
  v_doc jsonb;
  v_waste int := 1;
  v_sales timestamptz[] := '{}';
  v_counts timestamptz[] := '{}';
  v_st text;
  v_lines jsonb;
  v_item text;
  v_kg numeric;
begin
  for i in 1..9 loop
    v_now := v_now + case
      when p_wide then make_interval(days => (array[0, 0, 1, 3, 12, 40])[1 + pg_temp.r(p_seed, i, 'jump', 6)], hours => 1 + pg_temp.r(p_seed, i, 'h', 5))
      else make_interval(days => (array[0, 0, 0, 1, 1, 3])[1 + pg_temp.r(p_seed, i, 'jump', 6)], hours => 1 + pg_temp.r(p_seed, i, 'h', 5))
    end;
    v_at := case when pg_temp.r(p_seed, i, 'ahead', 4) = 0 then v_now + make_interval(mins => 1 + pg_temp.r(p_seed, i, 'mins', 10))
      else greatest(v_now - make_interval(hours => pg_temp.r(p_seed, i, 'back', 30)), '2026-10-01 10:00:00+00'::timestamptz) end;
    v_op := pg_temp.r(p_seed, i, 'op', 20);

    if i = 1 or v_op < 8 then
      v_id := case when i = 1 or pg_temp.r(p_seed, i, 'which', 3) > 0 then 'o1' else 'o2' end;
      v_doc := v_docs -> v_id;
      v_lines := pg_temp.some_lines(p_seed, i);
      if v_doc is null then
        v_st := 'complete';
      else
        v_st := (array['complete', 'complete', 'canceled', 'canceled', 'active'])[1 + pg_temp.r(p_seed, i, 'st', 5)];
        -- A canceled or reopened order keeps its time; only a sale is moved.
        if v_st <> 'complete' or v_doc ->> 'st' <> 'complete' or pg_temp.r(p_seed, i, 'move', 3) > 0 then
          v_at := (v_doc ->> 'at')::timestamptz;
        end if;
        if pg_temp.r(p_seed, i, 'same', 3) = 0 then v_lines := v_doc -> 'lines'; end if;
      end if;
      v_doc := jsonb_build_object('k', 'order', 'id', v_id, 'wall', v_now, 'at', v_at, 'lines', v_lines, 'st', v_st);
      v_docs := jsonb_set(v_docs, array[v_id], v_doc);
      v_sales := v_sales || v_at;
      v_ops := v_ops || jsonb_build_array(v_doc);
    elsif v_op < 12 then
      v_id := 'w' || v_waste;
      v_doc := v_docs -> v_id;
      v_lines := pg_temp.some_lines(p_seed, i);
      if v_doc is null then
        v_at := least(v_at, v_now);
      else
        if pg_temp.r(p_seed, i, 'move', 3) > 0 then v_at := (v_doc ->> 'at')::timestamptz; else v_at := least(v_at, v_now); end if;
        if pg_temp.r(p_seed, i, 'void', 5) = 0 then v_lines := '{}'::jsonb; end if;
      end if;
      v_doc := jsonb_build_object('k', 'waste', 'id', v_id, 'wall', v_now, 'at', v_at, 'lines', v_lines,
        'reason', case when pg_temp.r(p_seed, i, 'reason', 4) = 0 then 'other' else 'spoilage' end);
      if v_lines = '{}'::jsonb then
        v_waste := v_waste + 1;
      else
        v_docs := jsonb_set(v_docs, array[v_id], v_doc);
        v_sales := v_sales || v_at;
      end if;
      v_ops := v_ops || jsonb_build_array(v_doc);
    elsif v_op < 16 then
      v_item := case when pg_temp.r(p_seed, i, 'item', 3) = 0 then 'B' else 'A' end;
      -- Fractions make a late purchase leave a small rest in the middle of a
      -- line that is stored in two pieces.
      v_kg := 1 + pg_temp.r(p_seed, i, 'kg', 6)
        + (array[0, 0.1, 0.35, 0.7])[1 + pg_temp.r(p_seed, i, 'part', 4)];
      if pg_temp.r(p_seed, i, 'late', 2) = 0 then v_at := least(v_at, v_now);
      elsif v_at <= v_now then v_at := v_now;
      end if;
      -- At the very instant of a sale, the one entered first stands first; a
      -- ledger of last words enters them in another order (rule b).
      if not p_wide then v_at := least(v_at + interval '1 second', v_now + interval '10 minutes'); end if;
      v_ops := v_ops || jsonb_build_array(jsonb_build_object('k', 'buy',
        -- The ledger stores no time ahead of its clock (8u): the purchase of the
        -- next second is written in that second.
        'wall', case when not p_wide and v_at = v_now + interval '1 second' then v_at else v_now end, 'at', v_at,
        'item', v_item, 'qty', v_kg, 'amt', round(v_kg * (3 + pg_temp.r(p_seed, i, 'price', 60))
          + 0.01 * pg_temp.r(p_seed, i, 'cents', 100), 2)));
    elsif v_op < 19 then
      v_at := case when pg_temp.r(p_seed, i, 'atsale', 2) = 0 and cardinality(v_sales) > 0
        then v_sales[1 + pg_temp.r(p_seed, i, 'sale', cardinality(v_sales))]
        else v_now - make_interval(mins => pg_temp.r(p_seed, i, 'before', 90)) end;
      -- A count older than the 35 days is refused.
      if v_at > v_now or v_at < v_now - interval '30 days' or v_at = any (v_counts) then v_at := v_now - interval '90 seconds'; end if;
      v_counts := v_counts || v_at;
      v_ops := v_ops || jsonb_build_array(jsonb_build_object('k', 'count', 'wall', v_now, 'at', v_at,
        'lines', jsonb_build_object(case when pg_temp.r(p_seed, i, 'item', 3) = 0 then 'B' else 'A' end, pg_temp.r(p_seed, i, 'found', 15)::text)));
    else
      v_ops := v_ops || jsonb_build_array(jsonb_build_object('k', 'sort', 'wall', v_now, 'at', v_at, 'qty', 1));
    end if;
  end loop;
  return v_ops;
end;
$$;

create function pg_temp.play (p_ops jsonb) returns void language plpgsql as $$
declare
  o jsonb;
  v_revs jsonb := '{}'::jsonb;
  v_docs jsonb := '{}'::jsonb;
  v_id text;
  v_rev int;
  v_doc text;
begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  perform pg_temp.map_item('dish-B', pg_temp.id('B'));
  for o in select e.value from jsonb_array_elements(p_ops) with ordinality e (value, n) order by e.n loop
    begin
    perform pg_temp.at((o ->> 'wall')::timestamptz);
    -- The worker of a running system moves the watermark of the window on.
    perform app.advance_accounting_window_watermark(app.restatement_window_start());
    v_id := o ->> 'id';
    case o ->> 'k'
      when 'order' then
        v_rev := coalesce((v_revs ->> v_id)::int, 0) + 1;
        v_revs := jsonb_set(v_revs, array[v_id], to_jsonb(v_rev));
        perform pg_temp.sell(v_id, (o ->> 'at')::timestamptz, o -> 'lines', v_rev, o ->> 'st');
      when 'waste' then
        v_doc := v_docs ->> v_id;
        perform set_config('app.t_change_chosen', '', true);
        if o -> 'lines' = '{}'::jsonb then
          if v_doc is not null then perform pg_temp.take_back(v_doc); end if;
        else
          v_doc := pg_temp.correct(v_doc, (o ->> 'at')::timestamptz, o -> 'lines', o ->> 'reason');
          v_docs := jsonb_set(v_docs, array[v_id], to_jsonb(v_doc));
        end if;
      when 'buy' then
        perform pg_temp.buy((o ->> 'at')::timestamptz, jsonb_build_object(o ->> 'item', jsonb_build_array(o -> 'qty', o -> 'amt')));
      when 'count' then
        if pg_temp.count((o ->> 'at')::timestamptz, o -> 'lines') = 'waiting_for_sync' then
          raise exception 'the count was not posted';
        end if;
      when 'sort' then
        perform set_config('app.t_change_chosen', '', true);
        perform app.record_sort(jsonb_build_object('request_id', gen_random_uuid(),
          'mixed_item_id', 'cf000000-0000-4000-8000-0000000000e6', 'occurred_at', o ->> 'at', 'qty_taken', '1',
          'lines', jsonb_build_array(jsonb_build_object('item_id', pg_temp.id('A'), 'quantity', '1'))));
    end case;
    perform pg_temp.drain();
    exception when others then raise exception '% [at step %]', sqlerrm, o::text using errcode = sqlstate;
    end;
  end loop;
end;
$$;

-- Plays a story alone and tells the final state: per item quantity, value and open
-- deficit, the cost lines, what is wrong, what the source p_source still holds and
-- in how many sales the pieces can round.
create function pg_temp.state_of (
  p_ops jsonb,
  p_source text default null,
  p_walks boolean default false
) returns jsonb language plpgsql as $$
declare
  v_state jsonb;
  v_bought numeric;
  v_waited int;
  v_due timestamptz;
begin
  begin
    perform pg_temp.play(p_ops);
    -- Rule T: an order dated after the clock is not due, so it is no left work.
    -- The clock then reaches its time and the worker posts it, so that the books
    -- compared are those with every order of the story posted.
    select count(*), max(q.due_at) into v_waited, v_due
    from app.accounting_work_queue q
    where q.eligible and q.due_at > current_setting('app.test_clock')::timestamptz;
    if v_waited > 0 then
      perform pg_temp.at(v_due);
      perform app.advance_accounting_window_watermark(app.restatement_window_start());
      perform pg_temp.drain();
    end if;
    select 700 + coalesce(sum((o.value ->> 'amt')::numeric), 0) into v_bought
    from jsonb_array_elements(p_ops) o where o.value ->> 'k' = 'buy';
    select jsonb_build_object(
      'qty', (select jsonb_object_agg(i.name, b.on_hand_qty order by i.name)
        from app.item_balances b join app.stock_items i on i.id = b.item_id where i.name like '8u %'),
      'open', (select coalesce(jsonb_object_agg(x.name, x.q order by x.name), '{}'::jsonb) from (
        select i.name, sum(d.qty_uncovered) q from app.provisional_deficits d join app.stock_items i on i.id = d.item_id
        where d.qty_uncovered > 0 group by i.name) x),
      'value', (select jsonb_object_agg(i.name, b.on_hand_value order by i.name)
        from app.item_balances b join app.stock_items i on i.id = b.item_id where i.name like '8u %'),
      'waited', v_waited,
      'cogs', pg_temp.line('cogs'), 'waste', pg_temp.line('waste'), 'count', pg_temp.line('count'),
      'pieces', (select count(*) from (
        select 1 from app.stock_movements sm join app.accounting_piece_keys k on k.movement_id = sm.id
        where sm.movement_type in ('sale', 'waste')
          and not exists (select 1 from app.stock_movements rev where rev.reverses_movement_id = sm.id)
        group by k.source_kind, k.source_id, sm.item_id having count(*) > 1) p),
      'held', (select coalesce(sum(abs(c.quantity) + abs(c.amount)), 0) from app.recognized_contribution c where c.source_id = p_source),
      'wrong', concat_ws('; ',
        (select string_agg(a.check_name || ' ' || a.expected || '/' || a.found, ',') from app.audit_accounting_state() a),
        case when exists (select 1 from app.accounting_work_queue q where q.eligible) then 'work left' end,
        case when exists (select 1 from app.accounting_work_state w where w.failed_at is not null) then 'parked' end,
        case when (select sum(b.on_hand_value) from app.item_balances b) + pg_temp.line('cogs') + pg_temp.line('waste') + pg_temp.line('count') <> v_bought
          then 'money' end,
        case when p_walks and not pg_temp.walks_change_nothing() then 'walks differ' end)
    ) into v_state;
    raise exception using errcode = 'P0R01', message = 'undo';
  exception
    when sqlstate 'P0R01' then
      return v_state;
    when others then
      return jsonb_build_object('wrong', 'ERROR ' || sqlstate || ' ' || sqlerrm);
  end;
end;
$$;

-- The story of rule a with its episode put in. p_between tells whether a purchase,
-- a count or a sort stands between the posting and the full return.
create function pg_temp.episode (
  p_seed int,
  p_base jsonb,
  out ops jsonb,
  out source text,
  out between_ boolean,
  out counted boolean
) language plpgsql as $$
declare
  v_n int := jsonb_array_length(p_base);
  v_from int := pg_temp.r(p_seed, 0, 'from', v_n);
  v_len int := pg_temp.r(p_seed, 0, 'len', v_n);
  v_to int;
  v_post timestamptz;
  v_ret timestamptz;
  v_at timestamptz;
  v_kind text := case when pg_temp.r(p_seed, 0, 'ekind', 3) = 0 then 'waste' else 'order' end;
  v_lines jsonb := pg_temp.some_lines(p_seed, 100);
  v_first jsonb;
  v_change jsonb;
  v_back jsonb;
  v_reuse text;
  v_head jsonb;
  v_mid jsonb;
  v_tail jsonb;
begin
  -- Posted after step v_from (0: before the first), returned after step v_to.
  v_to := least(v_n, v_from + case when pg_temp.r(p_seed, 0, 'short', 2) = 0 then v_len % 2 else v_len end);
  v_post := case when v_from = 0 then '2026-10-02 09:00:00+00'::timestamptz else (p_base -> (v_from - 1) ->> 'wall')::timestamptz end + interval '10 minutes';
  v_ret := case when v_to = 0 then v_post + interval '10 minutes' else greatest((p_base -> (v_to - 1) ->> 'wall')::timestamptz + interval '20 minutes', v_post + interval '10 minutes') end;
  -- After the 35 days: only when the story leaves room before its next step.
  if v_to < v_n and pg_temp.r(p_seed, 0, 'far', 2) = 0 and (p_base -> v_to ->> 'wall')::timestamptz > v_ret + interval '36 days' then
    v_ret := (p_base -> v_to ->> 'wall')::timestamptz - interval '1 hour';
  elsif v_to = v_n and pg_temp.r(p_seed, 0, 'far', 2) = 0 then
    v_ret := v_ret + interval '40 days';
  end if;
  v_at := case when pg_temp.r(p_seed, 0, 'ahead', 4) = 0 and v_kind = 'order' then v_post + make_interval(mins => 1 + pg_temp.r(p_seed, 0, 'mins', 8))
    else greatest(v_post - make_interval(hours => pg_temp.r(p_seed, 0, 'back', 30)), '2026-10-01 10:00:00+00'::timestamptz) end;

  source := case when v_kind = 'order' then 'ep' else 'we' end;
  -- An order of the story whose first version comes after the return: the episode
  -- is an earlier life of that very id.
  if v_kind = 'order' and pg_temp.r(p_seed, 0, 'reuse', 2) = 0 then
    select x.id into v_reuse
    from (select e.value ->> 'id' as id, min((e.value ->> 'wall')::timestamptz) as first_
      from jsonb_array_elements(p_base) e where e.value ->> 'k' = 'order' group by 1) x
    where x.first_ > v_ret
    order by x.id desc limit 1;
    source := coalesce(v_reuse, source);
  end if;

  v_first := jsonb_build_object('k', v_kind, 'id', source, 'wall', v_post, 'at', v_at, 'lines', v_lines, 'st', 'complete', 'reason', 'spoilage');
  if pg_temp.r(p_seed, 0, 'change', 2) = 0 then
    v_change := v_first || jsonb_build_object('wall', v_post + interval '5 minutes', 'lines', pg_temp.some_lines(p_seed, 101),
      'st', case when pg_temp.r(p_seed, 0, 'cancel', 3) = 0 then 'canceled' else 'complete' end,
      'reason', case when pg_temp.r(p_seed, 0, 'why', 2) = 0 then 'other' else 'spoilage' end);
  end if;
  v_back := coalesce(v_change, v_first) || jsonb_build_object('wall', v_ret,
    'st', 'active', 'lines', case when v_kind = 'waste' then '{}'::jsonb else coalesce(v_change, v_first) -> 'lines' end);

  select coalesce(jsonb_agg(e.value order by e.n), '[]'::jsonb) into v_head
  from jsonb_array_elements(p_base) with ordinality e (value, n) where e.n <= v_from;
  select coalesce(jsonb_agg(e.value order by e.n), '[]'::jsonb) into v_mid
  from jsonb_array_elements(p_base) with ordinality e (value, n) where e.n > v_from and e.n <= v_to;
  select coalesce(jsonb_agg(e.value order by e.n), '[]'::jsonb) into v_tail
  from jsonb_array_elements(p_base) with ordinality e (value, n) where e.n > v_to;
  ops := v_head || jsonb_build_array(v_first)
    || case when v_change is null then '[]'::jsonb else jsonb_build_array(v_change) end
    || v_mid || jsonb_build_array(v_back) || v_tail;

  counted := exists (
    select 1 from jsonb_array_elements(p_base) e
    where e.value ->> 'k' = 'count' and ((e.value ->> 'wall')::timestamptz > v_post or (e.value ->> 'at')::timestamptz >= v_at)
  );

  -- Entered between, or dated between.
  between_ := exists (
    select 1 from jsonb_array_elements(p_base) e
    where e.value ->> 'k' in ('buy', 'count', 'sort')
      and (
        ((e.value ->> 'wall')::timestamptz between v_post and v_ret)
        or ((e.value ->> 'at')::timestamptz between v_at and v_ret)
        or ((e.value ->> 'wall')::timestamptz > v_ret and (e.value ->> 'at')::timestamptz <= v_ret)
      )
  );
end;
$$;

-- The final words alone: what rule b compares with.
create function pg_temp.last_words (p_ops jsonb) returns jsonb language plpgsql as $$
declare
  v_out jsonb := '[]'::jsonb;
  o record;
  v_last jsonb;
  v_first_cancel bigint;
begin
  for o in
    select e.value, e.n from jsonb_array_elements(p_ops) with ordinality e (value, n) order by e.n
  loop
    if o.value ->> 'id' is null then
      v_out := v_out || jsonb_build_array(o.value);
      continue;
    end if;
    select e.value into v_last
    from jsonb_array_elements(p_ops) with ordinality e (value, n)
    where e.value ->> 'id' = o.value ->> 'id' order by e.n desc limit 1;

    if o.value ->> 'k' = 'order' and v_last ->> 'st' = 'canceled' then
      -- The first of the cancellations that end the story of this order.
      select min(e.n) into v_first_cancel
      from jsonb_array_elements(p_ops) with ordinality e (value, n)
      where e.value ->> 'id' = o.value ->> 'id'
        and e.n > coalesce((select max(f.n) from jsonb_array_elements(p_ops) with ordinality f (value, n)
          where f.value ->> 'id' = o.value ->> 'id' and f.value ->> 'st' <> 'canceled'), 0);
      if o.n = v_first_cancel then
        v_out := v_out || jsonb_build_array(
          v_last || jsonb_build_object('wall', o.value -> 'wall', 'st', 'complete'),
          v_last || jsonb_build_object('wall', o.value -> 'wall'));
      end if;
    elsif o.value = v_last then
      if (o.value ->> 'k' = 'order' and o.value ->> 'st' = 'active')
      or (o.value ->> 'k' = 'waste' and o.value -> 'lines' = '{}'::jsonb) then
        continue;
      end if;
      v_out := v_out || jsonb_build_array(o.value);
    end if;
  end loop;
  return v_out;
end;
$$;

-- Money lines and values that differ by more than p_tol, quantities that differ.
create function pg_temp.differences (
  p_a jsonb,
  p_b jsonb,
  p_money boolean,
  p_tol numeric,
  p_qty boolean default true
) returns text language sql immutable as $$
  select concat_ws(' ',
    case when p_qty and p_a -> 'qty' is distinct from p_b -> 'qty' then format('qty %s / %s', p_a -> 'qty', p_b -> 'qty') end,
    case when p_qty and p_a -> 'open' is distinct from p_b -> 'open' then format('open %s / %s', p_a -> 'open', p_b -> 'open') end,
    case when p_money and exists (
        select 1 from unnest(array['cogs', 'waste', 'count']) k where abs((p_a ->> k)::numeric - (p_b ->> k)::numeric) > p_tol)
      or p_money and exists (
        select 1 from jsonb_each_text(p_a -> 'value') v where abs(v.value::numeric - (p_b -> 'value' ->> v.key)::numeric) > p_tol)
    then format('money cogs %s/%s waste %s/%s count %s/%s value %s/%s', p_a ->> 'cogs', p_b ->> 'cogs', p_a ->> 'waste', p_b ->> 'waste',
      p_a ->> 'count', p_b ->> 'count', p_a -> 'value', p_b -> 'value') end);
$$;

create function pg_temp.rule_a (p_seed int, p_walks boolean default false) returns text language plpgsql as $$
declare
  v_base jsonb := pg_temp.story_of(p_seed, true);
  e record;
  v_with jsonb;
  v_without jsonb;
  v_bad text;
begin
  select * into e from pg_temp.episode(p_seed, v_base);
  v_without := pg_temp.state_of(v_base);
  v_with := pg_temp.state_of(e.ops, e.source, p_walks);
  v_bad := concat_ws(' | ',
    nullif('with: ' || (v_with ->> 'wrong'), 'with: '),
    nullif('without: ' || (v_without ->> 'wrong'), 'without: '));
  if v_bad = '' then
    v_bad := pg_temp.differences(v_with, v_without, not (e.between_ or e.counted), 0, not e.counted);
    if e.source in ('ep', 'we') and (v_with ->> 'held')::numeric <> 0 then
      v_bad := v_bad || ' the episode still holds ' || (v_with ->> 'held');
    end if;
  end if;
  return case when v_bad = '' then 'ok' else v_bad || ' between=' || e.between_ || ' counted=' || e.counted || ' ' || e.ops::text end;
end;
$$;

create function pg_temp.rule_b (p_seed int, p_walks boolean default false) returns text language plpgsql as $$
declare
  v_ops jsonb := pg_temp.story_of(p_seed, false);
  v_all jsonb;
  v_last jsonb;
  v_bad text;
begin
  v_all := pg_temp.state_of(v_ops, null, p_walks);
  v_last := pg_temp.state_of(pg_temp.last_words(v_ops));
  v_bad := concat_ws(' | ',
    nullif('story: ' || (v_all ->> 'wrong'), 'story: '),
    nullif('last words: ' || (v_last ->> 'wrong'), 'last words: '));
  if v_bad = '' then
    v_bad := pg_temp.differences(v_all, v_last, true, 0.01 * greatest((v_all ->> 'pieces')::int, (v_last ->> 'pieces')::int));
  end if;
  return case when v_bad = '' then 'ok' else v_bad || ' ' || v_ops::text end;
end;
$$;

-- c (8u). One outflow, one price: more goes out than there is, and a purchase of
-- a fractional quantity dated before it is entered after it. The books are those
-- of the purchase entered on time, to the piaster. A small rest left by the
-- first piece of the outflow is where a price of its own would show.
create function pg_temp.buy_of (
  p_seed int,
  p_k text,
  p_whole int,
  p_wall timestamptz,
  p_at timestamptz
) returns jsonb language sql immutable as $$
  select jsonb_build_object('k', 'buy', 'wall', p_wall, 'at', p_at, 'item', 'A', 'qty', q.qty,
    'amt', round(q.qty * (3 + pg_temp.r(p_seed, 0, p_k || 'price', 60)) + 0.01 * pg_temp.r(p_seed, 0, p_k || 'cents', 100), 2))
  from (select p_whole + (array[0.1, 0.13, 0.35, 0.7])[1 + pg_temp.r(p_seed, 0, p_k || 'part', 4)] as qty) q;
$$;

create function pg_temp.rule_c (p_seed int, p_walks boolean default false) returns text language plpgsql as $$
declare
  v_first jsonb := pg_temp.buy_of(p_seed, 'first', 1 + pg_temp.r(p_seed, 0, 'n', 5), '2026-10-02 09:00+00', '2026-10-02 08:00+00');
  v_out jsonb := jsonb_build_object('k', case when pg_temp.r(p_seed, 0, 'k', 2) = 0 then 'order' else 'waste' end, 'id', 'o1',
    'wall', '2026-10-03T12:00:00+00:00', 'at', '2026-10-03T11:00:00+00:00', 'st', 'complete', 'reason', 'spoilage',
    'lines', jsonb_build_object('A', 17 + pg_temp.r(p_seed, 0, 'out', 9)));
  v_on_time jsonb := pg_temp.buy_of(p_seed, 'late', 0, '2026-10-03 10:00+00', '2026-10-03 10:00+00');
  v_late jsonb := v_on_time || '{"wall": "2026-10-04T09:00:00+00:00"}';
  v_a jsonb;
  v_b jsonb;
  v_bad text;
begin
  v_a := pg_temp.state_of(jsonb_build_array(v_first, v_out, v_late), null, p_walks);
  v_b := pg_temp.state_of(jsonb_build_array(v_first, v_on_time, v_out));
  v_bad := concat_ws(' | ',
    nullif('late: ' || (v_a ->> 'wrong'), 'late: '),
    nullif('on time: ' || (v_b ->> 'wrong'), 'on time: '));
  if v_bad = '' then
    v_bad := pg_temp.differences(v_a, v_b, true, 0);
  end if;
  return case when v_bad = '' then 'ok' else v_bad end;
end;
$$;

-- d (8v). The story of rule c goes on: after the late purchase something else
-- covers (a purchase or a count), more goes out, and in some stories a last
-- purchase pays what is still short. A third of the stories pass the window
-- border before these last operations. Still the books of the purchase entered
-- on time, to the piaster: the pieces that the late entry left have no price or
-- cover of their own.
create function pg_temp.rule_d (p_seed int, p_walks boolean default false) returns text language plpgsql as $$
declare
  v_first jsonb := pg_temp.buy_of(p_seed, 'first', 1 + pg_temp.r(p_seed, 1, 'n', 5), '2026-10-02 09:00+00', '2026-10-02 08:00+00');
  v_out jsonb := jsonb_build_object('k', case when pg_temp.r(p_seed, 1, 'k', 2) = 0 then 'order' else 'waste' end, 'id', 'o1',
    'wall', '2026-10-03T12:00:00+00:00', 'at', '2026-10-03T11:00:00+00:00', 'st', 'complete', 'reason', 'spoilage',
    'lines', jsonb_build_object('A', 17 + pg_temp.r(p_seed, 1, 'out', 9)));
  v_on_time jsonb := pg_temp.buy_of(p_seed, 'late', 0, '2026-10-03 10:00+00', '2026-10-03 10:00+00');
  v_late jsonb := v_on_time || '{"wall": "2026-10-04T09:00:00+00:00"}';
  v_day timestamptz := case when pg_temp.r(p_seed, 1, 'border', 3) = 0 then '2026-11-13 09:00+00'::timestamptz else '2026-10-05 09:00+00'::timestamptz end;
  v_tail jsonb;
  v_a jsonb;
  v_b jsonb;
  v_bad text;
begin
  v_tail := jsonb_build_array(
    case when pg_temp.r(p_seed, 1, 'cover', 4) = 0
      then jsonb_build_object('k', 'count', 'wall', v_day, 'at', v_day - interval '90 seconds',
        'lines', jsonb_build_object('A', pg_temp.r(p_seed, 1, 'found', 6)::text))
      else pg_temp.buy_of(p_seed, 'cover', pg_temp.r(p_seed, 1, 'c', 12), v_day, v_day - interval '1 minute') end,
    jsonb_build_object('k', case when pg_temp.r(p_seed, 1, 'k2', 2) = 0 then 'order' else 'waste' end, 'id', 'o2',
      'wall', v_day + interval '2 hours', 'at', v_day + interval '1 hour', 'st', 'complete', 'reason', 'spoilage',
      'lines', jsonb_build_object('A', 1 + pg_temp.r(p_seed, 1, 'out2', 9))));
  if pg_temp.r(p_seed, 1, 'last', 2) = 0 then
    v_tail := v_tail || jsonb_build_array(
      pg_temp.buy_of(p_seed, 'end', 2 + pg_temp.r(p_seed, 1, 'e', 25), v_day + interval '3 hours', v_day + interval '150 minutes'));
  end if;
  v_a := pg_temp.state_of(jsonb_build_array(v_first, v_out, v_late) || v_tail, null, p_walks);
  v_b := pg_temp.state_of(jsonb_build_array(v_first, v_on_time, v_out) || v_tail, null, p_walks);
  v_bad := concat_ws(' | ',
    nullif('late: ' || (v_a ->> 'wrong'), 'late: '),
    nullif('on time: ' || (v_b ->> 'wrong'), 'on time: '));
  if v_bad = '' then
    v_bad := pg_temp.differences(v_a, v_b, true, 0);
  end if;
  return case when v_bad = '' then 'ok' else v_bad end;
end;
$$;

-- a: an episode with its own id, a reused id of the story and a waste document;
-- with and without events between; soon and after the 35 days.
select
  is (
    pg_temp.rule_a (k.seed, k.seed in (6, 12)),
    'ok',
    format('[no trace] %s', k.seed)
  )
from
  unnest(
    array[
      1,
      3,
      5,
      6,
      12,
      13,
      15,
      17,
      21,
      30,
      34,
      38,
      190,
      277
    ]
  ) k (seed);

select
  is (
    pg_temp.rule_b (k.seed, k.seed in (4, 12)),
    'ok',
    format('[last word] %s', k.seed)
  )
from
  unnest(
    array[
      1,
      2,
      3,
      4,
      8,
      12,
      17,
      24,
      30,
      32,
      39,
      40,
      190,
      224,
      277
    ]
  ) k (seed);

select
  is (
    pg_temp.rule_c (k.seed, k.seed in (2, 5)),
    'ok',
    format('[one price] %s', k.seed)
  )
from
  generate_series(1, 16) k (seed);

select
  is (
    pg_temp.rule_d (k.seed, k.seed in (2, 3, 7, 11, 40)),
    'ok',
    format('[one price, going on] %s', k.seed)
  )
from
  (
    select
      pg_catalog.generate_series (1, 24)
    union all
    select
      40
  ) k (seed);

-- The stories above that end with an order not yet due: it was waiting, and
-- after its time nothing is left and nothing is wrong.
select
  ok (
    (w.state ->> 'waited')::int > 0
    and coalesce(w.state ->> 'wrong', '') = '',
    format('[due later] %s %s', w.rule, w.seed)
  )
from
  (
    select
      k.rule,
      k.seed,
      pg_temp.state_of (
        case
          when k.rule = 'a' then pg_temp.story_of (k.seed, true)
          else pg_temp.last_words (pg_temp.story_of (k.seed, false))
        end
      ) as state
    from
      (
        values
          ('a', 190),
          ('a', 277),
          ('b', 190),
          ('b', 224),
          ('b', 277)
      ) k (rule, seed)
  ) w;

select
  *
from
  finish ();

rollback;
