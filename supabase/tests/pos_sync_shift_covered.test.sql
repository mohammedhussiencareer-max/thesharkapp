begin;

select
  no_plan ();

-- app.pos_sync_shift_covered: which shifts the readers may treat as complete.
-- It must not trust the opening time of a shift against the time of a run,
-- because the POS device has its own clock. Synthetic ids only. Virtual time is
-- in 2040, as in the other period tests.
select
  set_config(
    'request.jwt.claims',
    '{"role":"service_role"}',
    true
  );

insert into
  app.inventory_activation (
    stock_started_at,
    request_id,
    opening_manifest_hash
  )
values
  (
    '2040-06-04T00:00:00Z',
    gen_random_uuid(),
    repeat('a', 32)
  );

create function pg_temp.pin (p timestamptz) returns void language sql as $$
  update app.pos_sync_clock set pinned_at = p;
$$;

create function pg_temp.sh (
  p_id text,
  p_opened timestamptz,
  p_closed timestamptz,
  p_active boolean,
  p_txs jsonb default '[]'::jsonb,
  p_upd timestamptz default null
) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', p_id,
      'opened_at', p_opened,
      'closed_at', p_closed,
      'is_active', p_active,
      'pos_update_time', coalesce(p_upd, p_closed, p_opened),
      'transactions', p_txs
    );
$$;

create function pg_temp.tx (
  p_id text,
  p_order text,
  p_amount numeric,
  p_at timestamptz
) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'tx_id', p_id,
      'order_id', p_order,
      'tx_type', 3,
      'amount', p_amount,
      'occurred_at', p_at
    );
$$;

create function pg_temp.od (
  p_id text,
  p_shift text,
  p_at timestamptz,
  p_v int default 1,
  p_total numeric default 10
) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', p_id,
      'order_number', 1,
      'shift_id', p_shift,
      'status', 'complete',
      'order_type', 'takeaway',
      'payment_type', 'cash',
      'ordered_at', p_at,
      'subtotal', p_total,
      'discount', 0,
      'tax', 0,
      'service_tax', 0,
      'delivery_fee', 0,
      'total', p_total,
      'pos_update_time', timestamptz '2040-01-01T00:00:00Z' + make_interval(mins => p_v),
      'content_hash', md5(p_id || ':' || p_v::text || ':' || p_total::text) || md5(p_v::text || p_id),
      'lines', jsonb_build_array(
        jsonb_build_object(
          'line_id', 'l1',
          'item_id', 'item-sync-a',
          'quantity', 1,
          'unit_price', p_total,
          'options', '[]'::jsonb
        )
      )
    );
$$;

-- One run that starts at p_at. It finishes ok, or stops after its page.
create function pg_temp.run (
  p_at timestamptz,
  p_shifts jsonb,
  p_orders jsonb,
  p_finish boolean default true,
  p_missing_orders text[] default '{}',
  p_missing_shifts text[] default '{}',
  p_end timestamptz default null
) returns boolean language plpgsql as $$
declare
  v_run bigint;
begin
  perform pg_temp.pin (p_at);
  v_run := (app.start_pos_sync_period (gen_random_uuid ()) ->> 'run_id')::bigint;
  perform app.ingest_pos_sync_page (v_run, p_shifts, p_orders);

  if not p_finish then
    return false;
  end if;

  perform app.apply_pos_sync_scope (v_run, p_missing_orders, p_missing_shifts);
  perform pg_temp.pin (coalesce(p_end, p_at + interval '10 seconds'));

  return (app.finish_pos_sync_period (v_run, 'ok', '{}'::jsonb, null) ->> 'complete')::boolean;
end;
$$;

create function pg_temp.covered (p_id text) returns text language sql as $$
  select covered::text || ' ' || coalesce(to_char(fresh_since at time zone 'UTC', 'DD HH24:MI:SS'), '-')
  from app.pos_sync_shift_covered (p_id);
$$;

-- Day 10: one closed shift with an order, one whose device clock is an hour
-- ahead, so it opens after the run by its own time, and an old shift.
select
  ok (
    pg_temp.run (
      '2040-06-10T12:00:00Z',
      jsonb_build_array(
        pg_temp.sh (
          'old',
          '2040-06-01T10:00:00Z',
          '2040-06-01T20:00:00Z',
          false
        ),
        pg_temp.sh (
          'day',
          '2040-06-10T08:00:00Z',
          '2040-06-10T09:00:00Z',
          false
        ),
        pg_temp.sh (
          'ahead',
          '2040-06-10T12:30:00Z',
          '2040-06-10T12:50:00Z',
          false
        )
      ),
      jsonb_build_array(
        pg_temp.od ('o-day', 'day', '2040-06-10T08:30:00Z'),
        pg_temp.od ('o-ahead', 'ahead', '2040-06-10T12:40:00Z')
      )
    ),
    'the first run is complete'
  );

select
  is (
    pg_temp.covered ('day'),
    'true 10 12:00:10',
    'a shift that a complete run read is covered'
  );

select
  is (
    pg_temp.covered ('ahead'),
    'true 10 12:00:10',
    'a device clock that is ahead does not hide a shift that was read'
  );

select
  is (
    pg_temp.covered ('old'),
    'false -',
    'a shift from before the history start is not covered'
  );

select
  is (
    pg_temp.covered ('nobody'),
    'false -',
    'an unknown shift is not covered'
  );

-- A run stops after its first page. "late" opened before the complete run by
-- the device clock, but that run never saw it. "day" comes again, too.
select
  ok (
    not pg_temp.run (
      '2040-06-10T13:00:00Z',
      jsonb_build_array(
        pg_temp.sh (
          'late',
          '2040-06-10T11:05:00Z',
          '2040-06-10T11:50:00Z',
          false
        ),
        pg_temp.sh (
          'day',
          '2040-06-10T08:00:00Z',
          '2040-06-10T09:00:00Z',
          false
        )
      ),
      '[]'::jsonb,
      false
    ),
    'the second run stops after a page'
  );

select
  is (
    pg_temp.covered ('late'),
    'false -',
    'a shift that only a stopped run wrote is not covered'
  );

select
  is (
    pg_temp.covered ('day'),
    'true 10 12:00:10',
    'a closed shift that was read once stays covered when a stopped run writes it again'
  );

select
  is (
    pg_temp.covered ('ahead'),
    'true 10 12:00:10',
    'a shift that the stopped run did not touch stays covered'
  );

-- The next complete run reads everything.
create temp table t_all as
select
  jsonb_build_array(
    pg_temp.sh (
      'day',
      '2040-06-10T08:00:00Z',
      '2040-06-10T09:00:00Z',
      false
    ),
    pg_temp.sh (
      'ahead',
      '2040-06-10T12:30:00Z',
      '2040-06-10T12:50:00Z',
      false
    ),
    pg_temp.sh (
      'late',
      '2040-06-10T11:05:00Z',
      '2040-06-10T11:50:00Z',
      false
    )
  ) as shifts,
  jsonb_build_array(
    pg_temp.od ('o-day', 'day', '2040-06-10T08:30:00Z'),
    pg_temp.od ('o-ahead', 'ahead', '2040-06-10T12:40:00Z')
  ) as orders;

select
  ok (
    pg_temp.run (
      '2040-06-10T14:00:00Z',
      (
        select
          shifts
        from
          t_all
      ),
      (
        select
          orders
        from
          t_all
      )
    ),
    'the third run is complete'
  );

select
  is (
    pg_temp.covered ('late') || ', ' || pg_temp.covered ('day'),
    'true 10 14:00:10, true 10 14:00:10',
    'both shifts are covered after a complete run'
  );

-- A clock that goes back during a run must not break the finish.
select
  ok (
    not pg_temp.run (
      '2040-06-10T15:00:00Z',
      (
        select
          shifts
        from
          t_all
      ),
      (
        select
          orders
        from
          t_all
      ),
      p_end => '2040-06-10T14:59:50Z'
    ),
    'a run whose clock went back finishes without the mark'
  );

select
  is (
    (
      select
        status
      from
        app.pos_sync_runs
      order by
        id desc
      limit
        1
    ),
    'ok',
    'and its status is ok'
  );

-- An open shift that the POS no longer has: a live order keeps the block, an
-- order that is marked as missing does not. The shift is open only by its
-- empty close time; it is not active.
select
  ok (
    pg_temp.run (
      '2040-06-10T16:00:00Z',
      (
        select
          shifts
        from
          t_all
      ) || jsonb_build_array(
        pg_temp.sh ('gone', '2040-06-10T15:10:00Z', null, false)
      ),
      (
        select
          orders
        from
          t_all
      ) || jsonb_build_array(
        pg_temp.od ('o-gone', 'gone', '2040-06-10T15:20:00Z')
      )
    ),
    'a run reads an open shift with an order'
  );

select
  ok (
    not pg_temp.run (
      '2040-06-10T17:00:00Z',
      (
        select
          shifts
        from
          t_all
      ),
      (
        select
          orders
        from
          t_all
      ) || jsonb_build_array(
        pg_temp.od ('o-gone', 'gone', '2040-06-10T15:20:00Z')
      ),
      p_missing_shifts => array['gone']
    ),
    'a missing shift with a live order blocks the mark'
  );

select
  ok (
    not pg_temp.run (
      '2040-06-10T18:00:00Z',
      (
        select
          shifts
        from
          t_all
      ),
      (
        select
          orders
        from
          t_all
      ),
      p_missing_orders => array['o-gone']
    ),
    'a shift with an empty close time must be read or reported missing'
  );

select
  ok (
    pg_temp.run (
      '2040-06-10T19:00:00Z',
      (
        select
          shifts
        from
          t_all
      ),
      (
        select
          orders
        from
          t_all
      ),
      p_missing_shifts => array['gone']
    ),
    'a missing shift whose only order is missing too is let go'
  );

-- An open shift. A stopped run brings its close, maybe without its orders. The
-- next run must read it again, also 40 days later when it is outside the
-- period. "gone" is still open in the mirror, so every run reports it.
select
  ok (
    pg_temp.run (
      '2040-06-10T20:00:00Z',
      (
        select
          shifts
        from
          t_all
      ) || jsonb_build_array(
        pg_temp.sh ('night', '2040-06-10T19:30:00Z', null, true)
      ),
      (
        select
          orders
        from
          t_all
      ),
      p_missing_shifts => array['gone']
    ),
    'a run reads an open shift'
  );

select
  is (
    pg_temp.covered ('night') || ', ' || pg_temp.covered ('gone'),
    'true 10 20:00:10, true 10 20:00:10',
    'an open shift that was read, and a deleted one without money, are covered'
  );

select
  ok (
    not pg_temp.run (
      '2040-06-10T23:00:00Z',
      jsonb_build_array(
        pg_temp.sh (
          'night',
          '2040-06-10T19:30:00Z',
          '2040-06-10T22:00:00Z',
          false
        ),
        pg_temp.sh (
          'empty',
          '2040-06-10T22:30:00Z',
          '2040-06-10T22:31:00Z',
          false
        ),
        pg_temp.sh (
          'day',
          '2040-06-10T08:00:00Z',
          '2040-06-10T09:00:00Z',
          false
        )
      ),
      '[]'::jsonb,
      false
    ),
    'a run brings the close of it and stops'
  );

select
  is (
    pg_temp.covered ('night'),
    'false -',
    'the shift is not covered before a complete run read its close'
  );

select
  pg_temp.pin ('2040-07-20T14:00:00Z');

select
  is (
    app.start_pos_sync_period ('5c000000-0000-4000-8000-000000000001') -> 'open_shift_ids',
    '["empty", "gone", "night"]'::jsonb,
    'the next run is told to read both again, and not the shift that was settled'
  );

-- All shifts of day 10 are in the period of the first run after the pause.
create temp table t_night as
select
  (
    select
      shifts
    from
      t_all
  ) || jsonb_build_array(
    pg_temp.sh (
      'night',
      '2040-06-10T19:30:00Z',
      '2040-06-10T22:00:00Z',
      false
    )
  ) as shifts;

select
  ok (
    not pg_temp.run (
      '2040-07-20T15:00:00Z',
      (
        select
          shifts
        from
          t_all
      ),
      (
        select
          orders
        from
          t_all
      ),
      p_missing_shifts => array['gone', 'empty']
    ),
    'without the shift there is no mark'
  );

select
  ok (
    pg_temp.run (
      '2040-07-20T16:00:00Z',
      (
        select
          shifts
        from
          t_night
      ),
      (
        select
          orders
        from
          t_all
      ),
      p_missing_shifts => array['gone', 'empty']
    ),
    'with it the run is complete'
  );

select
  is (
    (
      select
        string_agg(
          id || ' ' || pg_temp.covered (id),
          ', '
          order by
            id
        )
      from
        unnest(array['day', 'empty', 'late', 'night']) as t (id)
    ),
    'day true 20 16:00:10, empty true 20 16:00:10, late true 20 16:00:10, night true 20 16:00:10',
    'every shift is covered, the deleted empty one too, and the old ones stay fresh'
  );

select
  pg_temp.pin ('2040-07-20T17:00:00Z');

select
  is (
    app.start_pos_sync_period ('5c000000-0000-4000-8000-000000000002') -> 'open_shift_ids',
    '["gone"]'::jsonb,
    'nothing but the open shift is left to read by id'
  );

-- A full check that stops takes nothing away.
select
  ok (
    not pg_temp.run (
      '2040-07-20T18:00:00Z',
      (
        select
          shifts
        from
          t_night
      ),
      '[]'::jsonb,
      false
    ),
    'a run writes every shift again and stops'
  );

select
  is (
    (
      select
        string_agg(distinct pg_temp.covered (id), ', ')
      from
        unnest(array['day', 'late', 'night', 'ahead']) as t (id)
    ),
    'true 20 16:00:10',
    'the settled shifts stay covered'
  );

-- A shift that was deleted comes back with money: it counts as deleted no more.
select
  ok (
    not pg_temp.run (
      '2040-07-20T19:00:00Z',
      jsonb_build_array(
        pg_temp.sh (
          'empty',
          '2040-06-10T22:30:00Z',
          '2040-06-10T22:31:00Z',
          false,
          jsonb_build_array(
            pg_temp.tx ('tx-back', 'o-day', 5, '2040-06-10T22:30:30Z')
          )
        )
      ),
      '[]'::jsonb,
      false
    ),
    'a stopped run brings the deleted shift back with a transaction'
  );

select
  is (
    pg_temp.covered ('empty'),
    'false -',
    'it is not covered until a complete run reads it'
  );

-- The marks are append-only.
select
  throws_ok (
    'update app.pos_sync_complete_runs set started_at = started_at',
    null::char(5),
    null::text,
    'a mark cannot be changed'
  );

select
  throws_ok (
    'delete from app.pos_sync_complete_runs',
    null::char(5),
    null::text,
    'a mark cannot be deleted'
  );

select
  is (
    (
      select
        string_agg(
          to_char(n.started_at at time zone 'UTC', 'HH24'),
          ','
        )
      from
        app.pos_sync_newest_complete_run ('2040-06-10T14:00:00Z') n
    ) || ' ' || (
      select
        count(*)
      from
        app.pos_sync_newest_complete_run ('2040-07-20T16:00:00Z')
    ),
    '16 0',
    'the newest complete run is found, and only one that began later'
  );

select
  *
from
  finish ();

rollback;
