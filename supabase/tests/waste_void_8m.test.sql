-- PR 63 round 8m, finding 3, invariant D0: a void leaves nothing. A correction
-- covers every item that the chain still charges, through a live movement or
-- through a closed-period row alone.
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
    'f3000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-f3@theshark.test',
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
  ('f3000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"f3000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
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
values
  (
    'f3000000-0000-4000-8000-000000000001',
    'f3-item-a',
    'seafood',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f3000000-0000-4000-8000-000000000002',
    'f3-item-b',
    'seafood',
    'kg',
    'daily',
    0,
    null
  );

-- Day 1: open A and B with 10/100 each
select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000001',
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
      ),
      jsonb_build_object(
        'item_id',
        'f3000000-0000-4000-8000-000000000002',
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
    array[]::uuid[]
  );

select
  set_config('app.test_clock', '2026-11-09 12:00:00+00', true);

-- The window starts on 2026-10-05 at 12:00. p_a and p_b are quantities, null = absent.
create function pg_temp.save_waste (
  p_pred text,
  p_at text,
  p_a text,
  p_b text,
  p_reason text default 'spoilage'
) returns text language plpgsql as $$
declare
  v_lines jsonb := '[]'::jsonb;
  v_doc jsonb;
begin
  perform set_config('app.t_change_chosen', '', true);
  if p_a is not null then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('item_id', 'f3000000-0000-4000-8000-000000000001', 'quantity', p_a, 'unit', 'kg'));
  end if;
  if p_b is not null then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('item_id', 'f3000000-0000-4000-8000-000000000002', 'quantity', p_b, 'unit', 'kg'));
  end if;
  v_doc := jsonb_build_object('lines', v_lines);
  if p_at is not null then
    v_doc := v_doc || jsonb_build_object('occurred_at', p_at, 'reason_code', p_reason);
  end if;
  if p_pred is not null then
    v_doc := v_doc || jsonb_build_object('predecessor_id', p_pred);
  end if;
  return app.record_waste (gen_random_uuid (), v_doc) ->> 'document_id';
end;
$$;

-- Balances, what the chain still charges per item, and the audit.
create function pg_temp.state () returns text language sql as $$
  select format(
    'A=%s/%s B=%s/%s charged=%s audit=%s',
    (select on_hand_qty from app.item_balances where item_id = 'f3000000-0000-4000-8000-000000000001'),
    (select on_hand_value from app.item_balances where item_id = 'f3000000-0000-4000-8000-000000000001'),
    (select on_hand_qty from app.item_balances where item_id = 'f3000000-0000-4000-8000-000000000002'),
    (select on_hand_value from app.item_balances where item_id = 'f3000000-0000-4000-8000-000000000002'),
    (select coalesce(string_agg(format('%s:%s:%s', right(item_id::text, 1), q, a), ',' order by item_id), 'none')
     from (select item_id, sum(quantity) as q, sum(amount) as a from app.recognized_contribution
           where source_kind = 'waste' group by item_id having sum(quantity) <> 0 or sum(amount) <> 0) c),
    (select count(*) from app.audit_accounting_state ())
  );
$$;

-- Plays a chain of corrections [at, a, b, reason]; a null time is a void.
create function pg_temp.play (p_steps jsonb) returns text language plpgsql as $$
declare
  v_step jsonb;
  v_pred text;
  v_state text;
begin
  begin
    for v_step in select value from jsonb_array_elements(p_steps) loop
      v_pred := pg_temp.save_waste (v_pred, v_step ->> 0, v_step ->> 1, v_step ->> 2, coalesce(v_step ->> 3, 'spoilage'));
    end loop;
    v_state := pg_temp.state ();
    raise exception 'undo' using errcode = 'ZZ001';
  exception when sqlstate 'ZZ001' then null;
  end;
  return v_state;
end;
$$;

select
  is (
    pg_temp.play (
      '[["2026-11-08T10:00:00Z","2",null],["2026-10-02T10:00:00Z","2",null],["2026-11-08T10:00:00Z","2","1"],[null,null,null]]'
    ),
    'A=10.000000/100.00 B=10.000000/100.00 charged=none audit=0',
    '[D0] the void of the review example returns A and B'
  );

select
  is (
    pg_temp.play (
      '[["2026-11-08T10:00:00Z","2",null],["2026-10-02T10:00:00Z","2",null],["2026-11-08T10:00:00Z","2","1"],["2026-11-07T10:00:00Z","2","1"]]'
    ),
    'A=8.000000/80.00 B=9.000000/90.00 charged=1:2.000000:20.00,2:1.000000:10.00 audit=0',
    '[D0] a new time does not charge the closed item twice'
  );

select
  is (
    pg_temp.play (
      '[["2026-11-08T10:00:00Z","2",null],["2026-10-02T10:00:00Z","2",null],["2026-11-08T10:00:00Z","2","1"],["2026-11-07T10:00:00Z","2",null]]'
    ),
    'A=8.000000/80.00 B=10.000000/100.00 charged=1:2.000000:20.00 audit=0',
    '[D0] a new time that drops the closed item returns it'
  );

select
  is (
    pg_temp.play (
      '[["2026-11-08T10:00:00Z","2",null],["2026-10-02T10:00:00Z","2",null],["2026-11-08T10:00:00Z","2","1"],["2026-11-07T10:00:00Z","3","4","staff_meal"],[null,null,null]]'
    ),
    'A=10.000000/100.00 B=10.000000/100.00 charged=none audit=0',
    '[D0] a new time, quantity and reason, then a void, leave nothing'
  );

-- Any chain: the live document is what is charged, and a void leaves nothing.
create temp table chain_result (
  seed integer,
  steps jsonb,
  live text,
  expected text,
  voided text
) on
commit
drop;

insert into
  chain_result
select
  s,
  chain.steps,
  pg_temp.play (chain.steps),
  format(
    'A=%s/%s B=%s/%s',
    (10 - a.qty)::numeric(20, 6),
    (100 - 10 * a.qty)::numeric(14, 2),
    (10 - b.qty)::numeric(20, 6),
    (100 - 10 * b.qty)::numeric(14, 2)
  ),
  pg_temp.play (chain.steps || '[[null,null,null]]'::jsonb)
from
  generate_series(1, 120) s
  cross join lateral (
    select
      jsonb_agg(
        jsonb_build_array(
          (
            array[
              '2026-10-02T10:00:00Z',
              '2026-10-03T10:00:00Z',
              '2026-11-07T10:00:00Z',
              '2026-11-08T10:00:00Z',
              '2026-11-08T10:00:00Z'
            ]
          ) [1 + h.x[1] % 5],
          case
            when h.x[2] % 4 = 0
            and h.x[3] % 4 <> 0 then null
            else (1 + h.x[2] % 3)::text
          end,
          case
            when h.x[3] % 4 = 0 then null
            else (1 + h.x[3] % 3)::text
          end,
          (array['spoilage', 'staff_meal']) [1 + h.x[4] % 2]
        )
        order by
          k
      ) as steps
    from
      generate_series(1, 2 + s % 4) k
      cross join lateral (
        select
          array[
            get_byte(m.d, 0),
            get_byte(m.d, 1),
            get_byte(m.d, 2),
            get_byte(m.d, 3)
          ] as x
        from
          (
            select
              decode(md5(s::text || ':' || k::text), 'hex') as d
          ) m
      ) h
  ) chain
  cross join lateral (
    select
      coalesce((chain.steps -> -1 ->> 1)::numeric(20, 6), 0) as qty
  ) a
  cross join lateral (
    select
      coalesce((chain.steps -> -1 ->> 2)::numeric(20, 6), 0) as qty
  ) b;

select
  is (
    (
      select
        string_agg(format('%s %s -> %s', seed, steps, live), E'\n')
      from
        chain_result
      where
        live not like expected || ' %audit=0'
    ),
    null,
    '[D0] 120 chains charge exactly the live document'
  );

select
  is (
    (
      select
        string_agg(format('%s %s -> %s', seed, steps, voided), E'\n')
      from
        chain_result
      where
        voided <> 'A=10.000000/100.00 B=10.000000/100.00 charged=none audit=0'
    ),
    null,
    '[D0] the void of 120 chains leaves nothing'
  );

select
  *
from
  finish ();

rollback;
