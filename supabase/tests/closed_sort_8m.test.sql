-- PR 63 round 8m, finding 2, invariant S0: a sort creates and destroys nothing,
-- also when it was entered after its day closed and a later entry changes what
-- it takes from the source. G0: over all items together, what came in is stock
-- plus cost of goods, waste and count differences.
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
    'f2000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-closed-sort@theshark.test',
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
  ('f2000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"f2000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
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
    'f2000000-0000-4000-8000-000000000001',
    'closed-sort-mixed',
    'fish_mixed',
    'kg',
    'daily',
    0,
    null
  ),
  (
    'f2000000-0000-4000-8000-000000000002',
    'closed-sort-large',
    'fish_size',
    'kg',
    'daily',
    0,
    'f2000000-0000-4000-8000-000000000001'
  ),
  (
    'f2000000-0000-4000-8000-000000000003',
    'closed-sort-small',
    'fish_size',
    'kg',
    'daily',
    0,
    'f2000000-0000-4000-8000-000000000001'
  );

select
  app.set_item_opening_price (
    gen_random_uuid(),
    'f2000000-0000-4000-8000-000000000002',
    10,
    null,
    null,
    'kg|fish_size|f2000000-0000-4000-8000-000000000001|'
  );

select
  app.set_item_opening_price (
    gen_random_uuid(),
    'f2000000-0000-4000-8000-000000000003',
    10,
    null,
    null,
    'kg|fish_size|f2000000-0000-4000-8000-000000000001|'
  );

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f2000000-0000-4000-8000-000000000001',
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
      'f2000000-0000-4000-8000-000000000002'::uuid,
      'f2000000-0000-4000-8000-000000000003'::uuid
    ]
  );

create function pg_temp.item_of (p_n text) returns uuid language sql immutable as $$
  select ('f2000000-0000-4000-8000-00000000000' || case p_n when 'M' then '1' when 'L' then '2' else '3' end)::uuid;
$$;

-- One entry of the owner: [kind, clock, occurred at, item or outputs, quantity, paid].
create function pg_temp.enter (p_step jsonb) returns void language plpgsql as $$
declare
  v_payload jsonb;
  v_result jsonb;
  v_run bigint;
begin
  perform set_config('app.test_clock', p_step ->> 1, true);
  perform set_config('app.t_change_chosen', '', true);

  if p_step ->> 0 = 'purchase' then
    perform app.record_purchase (jsonb_build_object(
      'request_id', gen_random_uuid (), 'purchased_at', p_step ->> 2,
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', pg_temp.item_of (p_step ->> 3), 'quantity', p_step ->> 4, 'unit', 'kg',
        'amount_paid', p_step ->> 5, 'expected_base_unit', 'kg', 'expected_factor', '1'))
    ));
  elsif p_step ->> 0 = 'waste' then
    perform app.record_waste (gen_random_uuid (), jsonb_build_object(
      'occurred_at', p_step ->> 2, 'reason_code', 'spoilage',
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', pg_temp.item_of (p_step ->> 3), 'quantity', p_step ->> 4, 'unit', 'kg'))
    ));
  elsif p_step ->> 0 = 'count' then
    v_payload := jsonb_build_object(
      'request_id', gen_random_uuid (), 'frequency', 'daily', 'counted_at', p_step ->> 2,
      'lines', jsonb_build_array(jsonb_build_object(
        'item_id', pg_temp.item_of (p_step ->> 3), 'counted_qty', p_step ->> 4, 'expected_base_unit', 'kg'))
    );
    perform app.record_count (v_payload);
    v_run := app.start_pos_sync_run ('window35');
    perform app.ingest_pos_batch (v_run, '[]'::jsonb, '[]'::jsonb, jsonb_build_object('from', '2026-08-01T00:00:00Z'));
    perform app.finish_pos_sync_run (v_run, 'ok', '{}'::jsonb, '');
    update app.pos_sync_runs r
    set
      started_at = greatest(r.started_at, clock_timestamp(), (select max(prepared_at) from app.stock_count_requests) + interval '1 second'),
      finished_at = greatest(r.finished_at, clock_timestamp(), (select max(prepared_at) from app.stock_count_requests) + interval '2 seconds')
    where r.id = v_run;
    v_result := app.record_count (v_payload);
    if v_result ->> 'status' is distinct from 'posted' then
      raise exception 'count was not posted: %', v_result;
    end if;
  else
    -- What the outputs do not hold is the loss.
    perform app.record_sort (jsonb_build_object(
      'request_id', gen_random_uuid (), 'mixed_item_id', pg_temp.item_of ('M'),
      'occurred_at', p_step ->> 2, 'qty_taken', p_step ->> 4,
      'lines', (
        select jsonb_agg(jsonb_build_object('item_id', pg_temp.item_of (o.key), 'quantity', o.value) order by o.key)
        from jsonb_each_text(p_step -> 3) o
      )
    ));
  end if;
end;
$$;

create function pg_temp.balances () returns text language sql as $$
  select string_agg(format('%s=%s/%s', n, coalesce(b.on_hand_qty, 0)::numeric(20, 2), coalesce(b.on_hand_value, 0)::numeric(14, 2)), ' ' order by o)
  from (values ('M', 1), ('L', 2), ('S', 3)) i (n, o)
  left join app.item_balances b on b.item_id = pg_temp.item_of (n);
$$;

create function pg_temp.ledger_digest () returns text language sql as $$
  select md5(string_agg(concat_ws('|', sm.id, sm.quantity, sm.total_cost, sm.movement_type, sm.occurred_at), ',' order by sm.id)) || pg_temp.balances ()
  from app.stock_movements sm;
$$;

-- Null when sound, else what is wrong.
create function pg_temp.fault () returns text language plpgsql as $$
declare
  v_found text;
  v_in numeric;
  v_stock numeric;
  v_cost numeric;
  v_before text;
  v_resumed text;
  v_full text;
begin
  select string_agg(a.check_name || ' ' || a.subject || ' ' || a.expected || '<>' || a.found, '; ')
  into v_found from app.audit_accounting_state () a;
  if v_found is not null then
    return 'audit: ' || v_found;
  end if;

  select
    coalesce(sum(sm.total_cost) filter (where sm.movement_type in ('opening', 'purchase') or (sm.movement_type = 'closed_period' and sm.closed_economic_kind = 'purchase')), 0),
    coalesce(-sum(sm.total_cost) filter (
      where coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket (coalesce(target.movement_type, sm.movement_type))) in ('cogs', 'waste', 'count')
    ), 0)
  into v_in, v_cost
  from app.stock_movements sm
  left join app.stock_movements target on target.id = sm.adjusts_movement_id;
  select sum(on_hand_value) into v_stock from app.item_balances;
  if v_in <> v_stock + v_cost then
    return format('G0: in %s, stock %s, cost %s', v_in, v_stock, v_cost);
  end if;

  -- A replay of the sound state changes nothing, resumed or from the start.
  v_before := pg_temp.ledger_digest ();
  begin
    perform app.replay_component (array[pg_temp.item_of ('M')], '[]'::jsonb, gen_random_uuid (), true);
    v_resumed := pg_temp.ledger_digest ();
    insert into app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select cp.id, 'closed_sort_8m_full' from app.replay_checkpoints cp
    where not exists (select 1 from app.replay_checkpoint_invalidations inv where inv.checkpoint_id = cp.id);
    perform app.replay_component (array[pg_temp.item_of ('M')], '[]'::jsonb, gen_random_uuid (), true);
    v_full := pg_temp.ledger_digest ();
    raise exception 'undo' using errcode = 'ZZ001';
  exception when sqlstate 'ZZ001' then null;
  end;
  if v_resumed <> v_before then
    return 'R0 resumed: ' || v_before || ' -> ' || v_resumed;
  elsif v_full <> v_before then
    return 'R0 full: ' || v_before || ' -> ' || v_full;
  end if;
  return null;
end;
$$;

create function pg_temp.play (p_steps jsonb) returns text language plpgsql as $$
declare
  v_step jsonb;
  v_state text;
begin
  begin
    for v_step in select value from jsonb_array_elements(p_steps) loop
      perform pg_temp.enter (v_step);
    end loop;
    v_state := pg_temp.balances () || ' waste=' || (
      select coalesce(-sum(sm.total_cost), 0)::numeric(14, 2) from app.stock_movements sm
      left join app.stock_movements target on target.id = sm.adjusts_movement_id
      where coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket (coalesce(target.movement_type, sm.movement_type))) = 'waste'
    ) || ' ' || coalesce(pg_temp.fault (), 'sound');
    raise exception 'undo' using errcode = 'ZZ001';
  exception when sqlstate 'ZZ001' then null;
  end;
  return v_state;
end;
$$;

select
  is (
    pg_temp.play (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "10"}, "10"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-08T10:00:00Z", "M", "10", "300"],
    ["waste", "2026-11-10 12:05:00+00", "2026-11-08T11:00:00Z", "M", "10"]
  ]'
    ),
    'M=0.00/0.00 L=10.00/200.00 S=0.00/0.00 waste=200.00 sound',
    '[S0] the review example: the size receives the 200 that the source gives'
  );

select
  is (
    pg_temp.play (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "6", "S": "3"}, "10"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-08T10:00:00Z", "M", "10", "300"],
    ["waste", "2026-11-10 12:05:00+00", "2026-11-08T11:00:00Z", "M", "10"]
  ]'
    ),
    'M=0.00/0.00 L=6.00/120.00 S=3.00/60.00 waste=220.00 sound',
    '[S0] two sizes and the loss share the new value by quantity'
  );

select
  is (
    pg_temp.play (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "10"}, "10"],
    ["waste", "2026-11-09 18:00:00+00", "2026-11-09T17:00:00Z", "L", "4"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-08T10:00:00Z", "M", "10", "300"],
    ["waste", "2026-11-10 12:05:00+00", "2026-11-08T11:00:00Z", "M", "10"]
  ]'
    ),
    'M=0.00/0.00 L=6.00/120.00 S=0.00/0.00 waste=280.00 sound',
    '[S0] what was already used from the size is corrected too'
  );

select
  is (
    pg_temp.play (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "10"}, "10"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-08T10:00:00Z", "M", "10", "300"]
  ]'
    ),
    'M=10.00/300.00 L=10.00/100.00 S=0.00/0.00 waste=0.00 sound',
    '[S0] a purchase that leaves stock does not change the closed sort'
  );

select
  is (
    pg_temp.play (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "5"}, "5"],
    ["waste", "2026-11-09 21:00:00+00", "2026-11-08T23:39:00Z", "M", "7.5"],
    ["purchase", "2026-11-10 06:00:00+00", "2026-11-10T01:56:00Z", "M", "7", "195.79"]
  ]'
    ),
    'M=4.50/125.86 L=5.00/50.00 S=0.00/0.00 waste=75.00 sound',
    '[S0] a purchase that covers the shortage of a closed sort leaves the size at its price: the difference is cost of goods'
  );

select
  is (
    pg_temp.play (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "5"}, "5"],
    ["waste", "2026-11-09 21:00:00+00", "2026-11-08T23:39:00Z", "M", "7.5"],
    ["waste", "2026-12-20 09:00:00+00", "2026-12-20T08:00:00Z", "L", "3"],
    ["purchase", "2026-12-20 12:00:00+00", "2026-12-20T10:00:00Z", "M", "7", "195.79"]
  ]'
    ),
    'M=4.50/125.86 L=2.00/20.00 S=0.00/0.00 waste=105.00 sound',
    '[S0, C0] the same after the day of the sort entry closed'
  );

-- The same shortage taken by other closed entries: the difference of the later
-- purchase stays in the class of the entry. Only a closed sort gives it to the cost of goods.
create function pg_temp.play_costs (p_steps jsonb) returns text language plpgsql as $$
declare
  v_step jsonb;
  v_state text;
begin
  begin
    for v_step in select value from jsonb_array_elements(p_steps) loop
      perform pg_temp.enter (v_step);
    end loop;
    select pg_temp.balances () || ' ' || string_agg(k || '=' || coalesce((
      select -sum(sm.total_cost) from app.stock_movements sm
      left join app.stock_movements target on target.id = sm.adjusts_movement_id
      where coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket (coalesce(target.movement_type, sm.movement_type))) = k
    ), 0)::numeric(14, 2), ' ' order by k) || ' ' || coalesce(pg_temp.fault (), 'sound')
    into v_state
    from unnest(array['cogs', 'waste', 'count']) k;
    raise exception 'undo' using errcode = 'ZZ001';
  exception when sqlstate 'ZZ001' then null;
  end;
  return v_state;
end;
$$;

select
  is (
    pg_temp.play_costs (
      '[
    ["sort", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", {"L": "5"}, "5"],
    ["waste", "2026-11-09 13:00:00+00", "2026-11-08T10:00:00Z", "M", "10"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-10T10:00:00Z", "M", "5", "150"]
  ]'
    ),
    'M=0.00/0.00 L=5.00/50.00 S=0.00/0.00 cogs=100.00 count=0.00 waste=100.00 sound',
    '[S0] the closed sort was short of 5: 150 - 50 is cost of goods'
  );

select
  is (
    pg_temp.play_costs (
      '[
    ["waste", "2026-11-09 12:00:00+00", "2026-10-02T10:00:00Z", "M", "15"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-10T10:00:00Z", "M", "5", "150"]
  ]'
    ),
    'M=0.00/0.00 L=0.00/0.00 S=0.00/0.00 cogs=0.00 count=0.00 waste=250.00 sound',
    '[S0] a closed waste that was short of 5 stays waste: 100 + 150'
  );

select
  is (
    pg_temp.play_costs (
      '[
    ["waste", "2026-11-09 12:00:00+00", "2026-11-08T10:00:00Z", "M", "8"],
    ["count", "2026-11-09 13:00:00+00", "2026-10-02T10:00:00Z", "M", "3"],
    ["purchase", "2026-11-10 12:00:00+00", "2026-11-10T10:00:00Z", "M", "5", "150"]
  ]'
    ),
    'M=0.00/0.00 L=0.00/0.00 S=0.00/0.00 cogs=0.00 count=170.00 waste=80.00 sound',
    '[S0] a closed count that was short of 5 stays a count difference: 20 + 150'
  );

-- Any mix of entries around closed and open sorts. A refused entry is skipped.
create temp table shape (
  kind text primary key,
  seen integer not null default 0
) on
commit
drop;

create function pg_temp.run_seed (p_seed integer) returns text language plpgsql as $$
declare
  v_b bytea;
  v_i integer;
  v_step jsonb;
  v_clock timestamptz;
  v_at timestamptz;
  v_kind text;
  v_item text;
  v_out jsonb;
  v_taken numeric;
  v_log text := '';
  v_fault text;
  v_shapes text[] := '{}';
  v_moved boolean;
begin
  begin
    for v_i in 0..9 loop
      v_b := decode(md5(p_seed::text || ':' || v_i::text), 'hex');
      v_clock := '2026-11-09 12:00:00+00'::timestamptz + v_i * interval '3 hours';
      -- Entries of the window lie on both sides of the closed sorts.
      v_at := v_clock - (1 + get_byte(v_b, 0) % 40) * interval '61 minutes';
      v_item := (array['M', 'M', 'L', 'S'])[1 + get_byte(v_b, 1) % 4];
      v_kind := case when v_i = 0 then 'closed_sort' else
        (array['purchase', 'purchase', 'waste', 'waste', 'waste', 'closed_sort', 'open_sort', 'count'])[1 + get_byte(v_b, 2) % 8] end;

      if v_kind = 'purchase' then
        v_step := jsonb_build_array('purchase', v_clock, v_at, v_item, (1 + get_byte(v_b, 3) % 9)::text, (5 + get_byte(v_b, 4))::text || '.' || (10 + get_byte(v_b, 5) % 90)::text);
      elsif v_kind = 'count' then
        v_step := jsonb_build_array('count', v_clock, v_at, v_item, (get_byte(v_b, 3) % 9)::text);
      elsif v_kind = 'waste' then
        v_step := jsonb_build_array('waste', v_clock, v_at, v_item, (0.5 + get_byte(v_b, 3) % 8)::text);
      else
        v_taken := 2 + get_byte(v_b, 3) % 6;
        v_out := case get_byte(v_b, 4) % 3
          when 0 then jsonb_build_object('L', v_taken::text)
          when 1 then jsonb_build_object('L', (v_taken - 1.3)::text, 'S', '0.7')
          else jsonb_build_object('S', (v_taken - 0.4)::text)
        end;
        v_step := jsonb_build_array('sort', v_clock,
          case when v_kind = 'closed_sort' then '2026-10-02 10:00:00+00'::timestamptz + v_i * interval '1 hour' else v_at end, v_out, v_taken::text);
      end if;

      begin
        perform pg_temp.enter (v_step);
        v_log := v_log || E'\n  ' || v_step::text || ' -> ' || pg_temp.balances ();
        v_shapes := array_append(v_shapes, v_kind);
      exception
        when others then
          v_log := v_log || E'\n  ' || v_step::text || ' refused ' || sqlerrm;
          if sqlerrm not like 'not enough stock to sort%' then
            v_fault := 'unexpected refusal ' || sqlstate || ' ' || sqlerrm;
          end if;
      end;

      v_fault := coalesce(v_fault, pg_temp.fault ());
      exit when v_fault is not null;
    end loop;

    select exists (
      select 1 from app.stock_movements ca join app.stock_movements leg on leg.id = ca.adjusts_movement_id
      where leg.movement_type = 'closed_period' and leg.closed_economic_kind = 'sort_in'
    ) into v_moved;
    if v_moved then
      v_shapes := array_append(v_shapes, 'closed_sort_revalued');
    end if;
    if exists (
      select 1 from app.stock_movements ca join app.stock_movements leg on leg.id = ca.adjusts_movement_id
      where leg.closed_economic_kind = 'sort_out' and ca.settlement_event_id is not null
    ) then
      v_shapes := array_append(v_shapes, 'closed_sort_covered');
    end if;
    if exists (select 1 from app.stock_movements where closed_economic_kind = 'sort_loss') then
      v_shapes := array_append(v_shapes, 'closed_loss');
    end if;
    raise exception 'undo' using errcode = 'ZZ001';
  exception when sqlstate 'ZZ001' then null;
  end;

  insert into shape (kind, seen) select s, count(*) from unnest(v_shapes) s group by s
  on conflict (kind) do update set seen = shape.seen + excluded.seen;

  return case when v_fault is not null then format('seed %s: %s%s', p_seed, v_fault, v_log) end;
end;
$$;

select
  is (
    (
      select
        string_agg(r, E'\n')
      from
        (
          select
            pg_temp.run_seed (s) as r
          from
            generate_series(1, 60) s
        ) x
      where
        r is not null
    ),
    null,
    '[S0, G0, R0] 60 random programs of entries around closed sorts stay sound'
  );

select
  is (
    (
      select
        string_agg(k, ', ')
      from
        unnest(
          array[
            'purchase',
            'waste',
            'closed_sort',
            'open_sort',
            'count',
            'closed_loss',
            'closed_sort_revalued',
            'closed_sort_covered'
          ]
        ) k
      where
        coalesce(
          (
            select
              seen
            from
              shape
            where
              kind = k
          ),
          0
        ) < 5
    ),
    null,
    'every shape of entry occurred'
  );

select
  diag (
    (
      select
        string_agg(
          kind || '=' || seen,
          ' '
          order by
            kind
        )
      from
        shape
    )
  );

select
  *
from
  finish ();

rollback;
