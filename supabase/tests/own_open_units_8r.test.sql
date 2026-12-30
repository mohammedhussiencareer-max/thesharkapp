-- PR 63 round 8r. A return takes back what its own units stand at.
-- An entry (a waste document, an order) can hold units that nobody has paid yet: they
-- stand at a provisional value. A return takes those first, each at its own value, and
-- the paid units for what was paid. So nothing is left over that no later return could
-- take back, and an entry that is taken back leaves no trace, however late that is.
begin;

create extension if not exists pgtap
with
  schema extensions;

set
  local search_path = public,
  extensions;

select
  plan (48);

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
    'cb000000-0000-4000-8000-0000000000b1',
    'authenticated',
    'authenticated',
    'own8r@theshark.test',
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
  ('cb000000-0000-4000-8000-0000000000b1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"cb000000-0000-4000-8000-0000000000b1","role":"authenticated"}',
    true
  );

create temp table t_item (id uuid primary key, name text) on
commit
drop;

insert into
  t_item
values
  ('cb000000-0000-4000-8000-0000000000b4', 'A'),
  ('cb000000-0000-4000-8000-0000000000b5', 'B');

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
  '8r ' || k.name,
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
  perform app.set_pos_option_policy (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, 'none_expected', v_tok, '8r');
  v_tok := app.packaging_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_base_packaging (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8r');
  v_tok := app.pos_base_schedule (p_pos, '["none"]'::jsonb) ->> 'token';
  perform app.set_pos_base_mapping (gen_random_uuid(), p_pos, '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
    jsonb_build_object('stock_item_id', p_item::text, 'quantity_per_basis', '1', 'unit', 'kg'), v_tok, '8r');
  if jsonb_array_length(coalesce(app.packaging_order_type_schedule('hall') -> 'entries', '[]'::jsonb)) = 0 then
    v_tok := app.packaging_order_type_schedule('hall') ->> 'token';
    perform app.set_order_type_packaging (gen_random_uuid(), 'hall', '2026-01-01 00:00:00+00', null, '{"none": true}'::jsonb, v_tok, '8r');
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
    jsonb_build_array(jsonb_build_object('id', 'sh-8r', 'opened_at', '2026-10-02T08:00:00Z', 'closed_at', '2026-10-02T22:00:00Z', 'is_active', false,
      'pos_update_time', '2026-10-02T22:00:00Z', 'transactions', '[]'::jsonb)),
    jsonb_build_array(jsonb_build_object('id', p_oid, 'order_number', 9101, 'shift_id', 'sh-8r', 'status', p_status, 'order_type', 'hall', 'payment_type', 'cash',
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

create function pg_temp.take_back (p_doc text) returns void language sql as $$
  select set_config('app.t_change_chosen', '', true);
  select app.record_waste (gen_random_uuid(), jsonb_build_object('predecessor_id', p_doc, 'lines', '[]'::jsonb));
$$;

-- What stands in the books: cost of goods, waste, the stock of A, open audit rows.
create function pg_temp.books () returns text language sql as $$
  select format('cogs=%s waste=%s stock=%s/%s audit=%s', pg_temp.line('cogs'), pg_temp.line('waste'),
    b.on_hand_qty::numeric(12, 2), b.on_hand_value, (select count(*) from app.audit_accounting_state ()))
  from app.item_balances b where b.item_id = pg_temp.id('A');
$$;

-- 10 kg in stock for 100. 12 kg are wasted (2 of them open at 20), 1 kg is bought for
-- 50 and pays one of the two. Then the waste becomes the quantities of p_steps, one
-- after the other (0 takes it back), p_late days after that.
create function pg_temp.waste_scene (p_steps int[], p_late int) returns text language plpgsql as $$
declare
  v_doc text;
  v_told text;
  v_qty int;
  v_now timestamptz := '2026-10-03 13:00:00+00'::timestamptz + make_interval(days => p_late);
begin
  begin
    perform pg_temp.at('2026-10-02 12:00:00+00');
    v_doc := pg_temp.waste('2026-10-02 11:00:00+00', 'A', 12);
    perform pg_temp.at('2026-10-03 12:00:00+00');
    perform pg_temp.buy('2026-10-03 12:00:00+00', '{"A": [1, 50]}');
    foreach v_qty in array p_steps loop
      v_now := v_now + interval '1 day';
      perform pg_temp.at(v_now);
      if v_qty = 0 then
        perform pg_temp.take_back(v_doc);
      else
        v_doc := pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', jsonb_build_object('A', v_qty));
      end if;
    end loop;
    v_told := pg_temp.books ();
    raise exception using errcode = 'P0R01', message = 'undo';
  exception when sqlstate 'P0R01' then
    return v_told;
  end;
end;
$$;

-- A waste that is taken back leaves nothing, a smaller one costs what its units cost,
-- and both say the same inside the 35 days and long after them.
select
  is (
    pg_temp.waste_scene (k.steps, k.late),
    k.expected,
    format(
      '[waste] 12 kg, then %s, %s days later',
      array_to_string(k.steps, ', then '),
      k.late
    )
  )
from
  (
    select
      s.steps,
      l.late,
      s.expected
    from
      (
        values
          (
            array[0],
            'cogs=0.00 waste=0.00 stock=11.00/150.00 audit=0'
          ),
          (
            array[11],
            'cogs=0.00 waste=150.00 stock=0.00/0.00 audit=0'
          ),
          (
            array[11, 0],
            'cogs=0.00 waste=0.00 stock=11.00/150.00 audit=0'
          ),
          (
            array[11, 14, 0],
            'cogs=0.00 waste=0.00 stock=11.00/150.00 audit=0'
          )
      ) as s (steps, expected)
      cross join unnest(array[2, 41]) as l (late)
    order by
      s.steps,
      l.late
  ) k;

-- The return is booked at once with its right value, not with an average and a
-- correction after it.
savepoint s;

do $$
declare
  v_doc text;
begin
  perform pg_temp.at('2026-10-02 12:00:00+00');
  v_doc := pg_temp.waste('2026-10-02 11:00:00+00', 'A', 12);
  perform pg_temp.at('2026-10-03 12:00:00+00');
  perform pg_temp.buy('2026-10-03 12:00:00+00', '{"A": [1, 50]}');
  perform pg_temp.at('2026-11-13 12:00:00+00');
  perform pg_temp.correct(v_doc, '2026-10-02 11:00:00+00', '{"A": 11}');
end;
$$;

select
  results_eq (
    $$select sm.quantity::numeric(12, 2), sm.total_cost, sm.posting_bucket, sm.dependent_role
      from app.stock_movements sm
      where sm.item_id = pg_temp.id ('A') and sm.dependent_operation_id is not null
      order by sm.id$$,
    $$values (1.00::numeric(12, 2), 10.00::numeric(14, 2), 'waste', 'effective_receipt')$$,
    '[booking] the open unit goes back for the 10.00 it stands at, in one row'
  );

rollback to savepoint s;

-- An order is entered, moved to a closed day, canceled there, loses B and gets it again:
-- the return of the first entry stands after the new entry, in time. In the end the order
-- must stand in the books as if it had been entered once.
create function pg_temp.order_scene (
  p_history boolean,
  p_status text,
  p_lines jsonb,
  p_at timestamptz
) returns text language plpgsql as $$
declare
  v_told text;
begin
  begin
    perform pg_temp.map_item('dish-A', pg_temp.id('A'));
    perform pg_temp.map_item('dish-B', pg_temp.id('B'));
    perform pg_temp.at('2026-11-09 12:00:00+00');
    perform pg_temp.waste('2026-11-08 08:00:00+00', 'B', 10);
    if p_history then
      perform pg_temp.sell('ord-8r', '2026-11-08 12:00:00+00', '{"A": 2}', 1);
      perform pg_temp.sell('ord-8r', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 2);
      perform pg_temp.at('2026-11-10 13:00:00+00');
      perform pg_temp.sell('ord-8r', '2026-10-02 12:00:00+00', '{"A": 2, "B": 1}', 3, 'canceled');
    end if;
    perform pg_temp.at('2026-11-10 13:30:00+00');
    perform pg_temp.buy('2026-11-10 13:30:00+00', '{"B": [1, 50]}');
    if p_history then
      perform pg_temp.at('2026-11-10 14:00:00+00');
      perform pg_temp.sell('ord-8r', '2026-11-10 11:00:00+00', '{"A": 2}', 4, 'canceled');
    end if;
    perform pg_temp.at('2026-11-11 12:00:00+00');
    perform pg_temp.sell('ord-8r', '2026-11-10 10:00:00+00', '{"A": 2, "B": 1}', 5);
    perform pg_temp.at(p_at);
    perform pg_temp.sell('ord-8r', '2026-11-10 10:00:00+00', p_lines, 6, p_status);
    v_told := pg_temp.books () || (
      select format(' B=%s/%s', b.on_hand_qty::numeric(12, 2), b.on_hand_value)
      from app.item_balances b where b.item_id = pg_temp.id('B')
    );
    raise exception using errcode = 'P0R01', message = 'undo';
  exception when sqlstate 'P0R01' then
    return v_told;
  end;
end;
$$;

select
  is (
    pg_temp.order_scene (h.history, k.status, k.lines, d.at),
    k.expected,
    format(
      '[order] %s, %s with %s on %s',
      case
        when h.history then 'entered twice'
        else 'entered once'
      end,
      k.status,
      k.lines,
      to_char(d.at at time zone 'UTC', 'MM-DD')
    )
  )
from
  (
    values
      (
        'canceled',
        '{"A": 2, "B": 1}'::jsonb,
        'cogs=0.00 waste=170.00 stock=8.00/80.00 audit=0 B=0.00/0.00'
      ),
      (
        'complete',
        '{"A": 2}'::jsonb,
        'cogs=20.00 waste=100.00 stock=8.00/80.00 audit=0 B=1.00/50.00'
      ),
      (
        'active',
        '{"A": 2, "B": 1}'::jsonb,
        'cogs=0.00 waste=100.00 stock=10.00/100.00 audit=0 B=1.00/50.00'
      )
  ) as k (status, lines, expected)
  cross join unnest(array[false, true]) as h (history)
  cross join unnest(
    array[
      '2026-11-11 13:00:00+00',
      '2026-12-20 13:00:00+00'
    ]::timestamptz[]
  ) as d (at)
order by
  k.status,
  k.lines,
  h.history,
  d.at;

-- The split of a credit over open and paid units and over several classes.
select
  results_eq (
    $$select v.waste_reason, v.basis_amount, v.required_amount
      from app.compute_dependent_return_vector (10, 6,
        '[{"bucket": "waste", "waste_reason": "other", "basis_amount": 130}, {"bucket": "waste", "waste_reason": "spoilage", "basis_amount": 200}]',
        '[{"bucket": "waste", "waste_reason": "other", "open_value": 30, "returned_value": 30}, {"bucket": "waste", "waste_reason": "spoilage", "open_value": 100, "returned_value": 100}]',
        4, 4) v$$,
    $$values ('other', 130.00::numeric(14, 2), 63.33::numeric(14, 2)), ('spoilage', 200.00::numeric(14, 2), 133.34::numeric(14, 2))$$,
    '[split] 4 open units at their own value, 2 of the 6 paid units for a third of the rest, to the cent'
  );

select
  results_eq (
    $$select v.waste_reason, v.basis_amount, v.required_amount
      from app.compute_dependent_return_vector (10, 10,
        '[{"bucket": "waste", "waste_reason": "other", "basis_amount": 130}, {"bucket": "waste", "waste_reason": "spoilage", "basis_amount": 200}]',
        '[{"bucket": "waste", "waste_reason": "spoilage", "open_value": 100, "returned_value": 100}]',
        3, 3) v$$,
    $$values ('other', 130.00::numeric(14, 2), 130.00::numeric(14, 2)), ('spoilage', 200.00::numeric(14, 2), 200.00::numeric(14, 2))$$,
    '[split] a full return takes back exactly what stands in every class'
  );

select
  throws_ok (
    $$select * from app.compute_dependent_return_vector (3, 1, '[{"bucket": "waste", "basis_amount": 30}]', '[]', 4, 1)$$,
    '22023',
    null,
    '[split] more open units than the entry has is refused'
  );

-- Random stories of one item: purchases (some entered late), waste with two reasons, sales
-- that are completed, canceled, opened again, changed and moved, with jumps of up to 37
-- days. After every step the audit is empty and all money is in stock, cost of goods or
-- waste. Both kinds of replay change nothing. When everything is taken back at the end, the
-- stock is worth exactly what was bought. The seeds are stories that went wrong before 8r.
create temp table t_doc (
  n int primary key,
  doc text,
  at timestamptz,
  qty int,
  reason text
) on
commit
drop;

create temp table t_ord (
  n int primary key,
  at timestamptz,
  qty int,
  status text,
  rev int
) on
commit
drop;

create function pg_temp.r (p_seed int, p_step int, p_k text, p_n int) returns int language sql immutable as $$
  select (('x' || substr(md5(p_seed || ':' || p_step || ':' || p_k), 1, 7))::bit(28)::int) % p_n;
$$;

create function pg_temp.snap () returns text language sql as $$
  select (select md5(string_agg(concat_ws('|', sm.id, sm.occurred_at, sm.quantity, sm.total_cost, sm.posting_bucket), ',' order by sm.id)) from app.stock_movements sm where sm.item_id = pg_temp.id('A'))
    || (select concat_ws('|', b.on_hand_qty::numeric(20, 6), b.on_hand_value) from app.item_balances b where b.item_id = pg_temp.id('A'));
$$;

create function pg_temp.program (p_seed int) returns text language plpgsql as $$
declare
  v_now timestamptz := '2026-10-02 09:00:00+00'; v_in numeric := 100; v_q numeric := 10; v_op int; v_d record; v_o record; v_at timestamptz; v_n int := 0; v_id text; v_log text := ''; v_amt int; v_kg int; v_new int; v_st text;
  v_cogs numeric; v_waste numeric; v_audit bigint; v_bal record; v_mid text := '-'; v_s0 text; v_s1 text; v_s2 text; v_told text;
begin
 begin
  perform pg_temp.map_item('dish-A', pg_temp.id('A'));
  for i in 1..9 loop
    v_now := v_now + make_interval(days => (array[0, 1, 3, 12, 37])[1 + pg_temp.r(p_seed, i, 'jump', 5)], hours => 1 + pg_temp.r(p_seed, i, 'h', 5));
    perform pg_temp.at(v_now);
    v_op := pg_temp.r(p_seed, i, 'op', 12); v_at := greatest(v_now - make_interval(hours => pg_temp.r(p_seed, i, 'back', 60)), '2026-10-01 10:00:00+00'::timestamptz);
    if i = 1 or v_op < 2 then
      v_n := v_n + 1; v_kg := 6 + pg_temp.r(p_seed, i, 'kg', 9); v_st := (array['spoilage', 'other'])[1 + pg_temp.r(p_seed, i, 'why', 2)];
      v_id := pg_temp.waste(v_at, 'A', v_kg, v_st); insert into t_doc values (v_n, v_id, v_at, v_kg, v_st); v_log := v_log || format(' | %s waste#%s %s', to_char(v_now, 'MM-DD'), v_n, v_kg);
    elsif i = 2 or v_op < 4 then
      v_n := v_n + 1; v_kg := 4 + pg_temp.r(p_seed, i, 'kg', 9); v_st := (array['complete', 'complete', 'canceled'])[1 + pg_temp.r(p_seed, i, 'st', 3)];
      perform pg_temp.sell('ord-' || v_n, v_at, jsonb_build_object('A', v_kg), 1, v_st); insert into t_ord values (v_n, v_at, v_kg, v_st, 1); v_log := v_log || format(' | %s order#%s %s %s', to_char(v_now, 'MM-DD'), v_n, v_kg, v_st);
    elsif v_op < 7 then
      v_kg := 1 + pg_temp.r(p_seed, i, 'kg', 6); v_amt := v_kg * (3 + pg_temp.r(p_seed, i, 'price', 60)); v_at := case when pg_temp.r(p_seed, i, 'late', 3) = 0 then v_at else v_now end;
      perform pg_temp.buy(v_at, jsonb_build_object('A', jsonb_build_array(v_kg, v_amt))); v_in := v_in + v_amt; v_q := v_q + v_kg; v_log := v_log || format(' | %s buy %s/%s at %s', to_char(v_now, 'MM-DD'), v_kg, v_amt, to_char(v_at, 'MM-DD'));
    elsif v_op < 10 and exists (select 1 from t_ord) then
      select * into v_o from t_ord order by md5(p_seed || ':' || i || ':' || n) limit 1;
      v_new := case pg_temp.r(p_seed, i, 'how', 4) when 0 then greatest(1, v_o.qty - 1 - pg_temp.r(p_seed, i, 'cut', 5)) when 1 then v_o.qty + 1 + pg_temp.r(p_seed, i, 'add', 3) else v_o.qty end;
      v_st := (array['complete', 'canceled', 'active', v_o.status])[1 + pg_temp.r(p_seed, i, 'st', 4)];
      if pg_temp.r(p_seed, i, 'move', 3) <> 0 then v_at := v_o.at; end if;
      perform pg_temp.sell('ord-' || v_o.n, v_at, jsonb_build_object('A', v_new), v_o.rev + 1, v_st); update t_ord set at = v_at, qty = v_new, status = v_st, rev = rev + 1 where n = v_o.n;
      v_log := v_log || format(' | %s order#%s -> %s %s at %s', to_char(v_now, 'MM-DD'), v_o.n, v_new, v_st, to_char(v_at, 'MM-DD'));
    else
      select * into v_d from t_doc order by md5(p_seed || ':' || i || ':' || n) limit 1;
      if found then
        v_new := case pg_temp.r(p_seed, i, 'how', 3) when 0 then greatest(1, v_d.qty - 1 - pg_temp.r(p_seed, i, 'cut', 5)) when 1 then v_d.qty + 1 + pg_temp.r(p_seed, i, 'add', 3) else v_d.qty end;
        v_st := (array['spoilage', 'other'])[1 + pg_temp.r(p_seed, i, 'why', 2)];
        if v_new = v_d.qty and v_st = v_d.reason then continue; end if;
        v_id := pg_temp.correct(v_d.doc, v_d.at, jsonb_build_object('A', v_new), v_st); update t_doc set doc = v_id, qty = v_new, reason = v_st where n = v_d.n;
        v_log := v_log || format(' | %s waste#%s -> %s %s', to_char(v_now, 'MM-DD'), v_d.n, v_new, v_st);
      end if;
    end if;
    -- Every pound that came in is on the shelf, in cost of goods or in waste.
    select b.on_hand_qty, b.on_hand_value into v_bal from app.item_balances b where b.item_id = pg_temp.id('A');
    if v_mid = '-' and v_bal.on_hand_value + pg_temp.line('cogs') + pg_temp.line('waste') <> v_in then v_mid := format('money lost after step %s', i); end if;
    if v_mid = '-' and not exists (select 1 from t_ord where status in ('complete', 'canceled')) and not exists (select 1 from t_ord where status = 'active' and rev > 1) and pg_temp.line('cogs') <> 0 then v_mid := format('cogs %s without a sale after step %s', pg_temp.line('cogs'), i); end if;
    if v_mid = '-' and (select count(*) from app.audit_accounting_state()) <> 0 then v_mid := format('audit after step %s: %s', i, (select string_agg(a.check_name || ' ' || a.expected || '/' || a.found, ';') from app.audit_accounting_state() a)); end if;
  end loop;
  v_s0 := pg_temp.snap();
  begin
    perform set_config('app.t_change_chosen', '', true); perform app.replay_execute (array[pg_temp.id('A')], '[]'::jsonb, gen_random_uuid (), true);
    v_s1 := pg_temp.snap();
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason) select cp.id, 'mix_full' from app.replay_checkpoints cp where cp.item_id = pg_temp.id('A') and not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id); perform set_config('app.t_change_chosen', '', true); perform app.replay_execute (array[pg_temp.id('A')], '[]'::jsonb, gen_random_uuid (), true);
    v_s2 := pg_temp.snap();
    raise exception using errcode = 'ZZ002';
  exception when sqlstate 'ZZ002' then null; end;
  if v_mid = '-' and (v_s1 <> v_s0 or v_s2 <> v_s0) then v_mid := format('replay differs: from checkpoint %s, full %s', v_s1 = v_s0, v_s2 = v_s0); end if;
  for v_o in select * from t_ord where status <> 'active' order by n loop
    v_now := v_now + interval '1 hour'; perform pg_temp.at(v_now); perform pg_temp.sell('ord-' || v_o.n, v_o.at, jsonb_build_object('A', v_o.qty), v_o.rev + 1, 'active');
  end loop;
  for v_d in select * from t_doc order by n loop
    v_now := v_now + interval '1 hour'; perform pg_temp.at(v_now); perform pg_temp.take_back(v_d.doc);
  end loop;
  select b.on_hand_qty, b.on_hand_value into v_bal from app.item_balances b where b.item_id = pg_temp.id('A');
  v_cogs := pg_temp.line('cogs'); v_waste := pg_temp.line('waste'); select count(*) into v_audit from app.audit_accounting_state();
  if v_cogs = 0 and v_waste = 0 and v_bal.on_hand_qty = v_q and v_bal.on_hand_value = v_in and v_audit = 0 and v_mid = '-' then v_told := 'ok';
  else v_told := format('BAD cogs=%s waste=%s stock=%s/%s want %s/%s audit=%s mid=[%s]%s', v_cogs, v_waste, v_bal.on_hand_qty::numeric(10,2), v_bal.on_hand_value, v_q, v_in, v_audit, v_mid, v_log);
  end if;
  raise exception using errcode = 'P0R01', message = 'undo';
 exception when sqlstate 'P0R01' then
  return v_told;
 end;
end;
$$;

select
  is (
    pg_temp.program (k.seed),
    'ok',
    format('[story] %s', k.seed)
  )
from
  unnest(
    array[
      4,
      9,
      10,
      11,
      13,
      14,
      16,
      17,
      18,
      19,
      21,
      25,
      28,
      29,
      30,
      31,
      32,
      34,
      35,
      36,
      37,
      38,
      40,
      41
    ]
  ) as k (seed)
order by
  k.seed;

select
  *
from
  finish ();

rollback;
