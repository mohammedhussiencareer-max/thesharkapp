-- Release 1, unit 1 (database part): the POS sync by period.
--
-- The server chooses the period. A run has a lease, a client start id, the
-- `from` the server chose (expected_from) and a scan end. A run that finishes
-- well and meets every condition of "Complete since start" gets one row in
-- app.pos_sync_complete_runs, in the same transaction as its finish.
--
-- What this file does not do (it follows after the branch that replaces
-- ingest_pos_batch, record_count and list_shift_accounting_status has merged):
--   * it does not replace ingest_pos_batch, record_count, the count coverage
--     helpers or list_shift_accounting_status;
--   * nothing reads the complete mark yet;
--   * it does not revoke the grants of the old functions;
--   * it does not add the activation rule about a stock start inside a shift.
-- Of the old functions it replaces only start_pos_sync_run (text).
--
-- Lock order. Every write of a run first locks the run row (FOR UPDATE) and
-- checks its status. start_pos_sync_period and start_pos_sync_run take the sync
-- advisory lock first, as the old start did, then the run rows. None of them
-- takes the ledger posting lock.
do $lock_tables$
begin
  lock table app.pos_sync_runs in access exclusive mode nowait;
end;
$lock_tables$;

-- ============================================================================
-- 1. Run columns.
-- ============================================================================
alter table app.pos_sync_runs
drop constraint pos_sync_runs_mode_check;

alter table app.pos_sync_runs
add constraint pos_sync_runs_mode_check check (
  mode in (
    'recent',
    'window35',
    'full',
    'period',
    'period_full'
  )
),
add column client_start_id uuid null,
add column lease_until timestamptz null,
add column expected_from timestamptz null,
add column scan_end timestamptz null,
add column scope_confirmed_missing text[] null,
add column scope_missing_shifts text[] null,
add column scope_result jsonb null,
add constraint pos_sync_runs_client_start_id_key unique (client_start_id),
add constraint pos_sync_runs_lease_finite_chk check (
  lease_until is null
  or pg_catalog.isfinite (lease_until)
),
add constraint pos_sync_runs_expected_from_finite_chk check (
  expected_from is null
  or pg_catalog.isfinite (expected_from)
),
add constraint pos_sync_runs_scan_end_finite_chk check (
  scan_end is null
  or pg_catalog.isfinite (scan_end)
),
add constraint pos_sync_runs_period_fields_chk check (
  (
    mode in ('period', 'period_full')
    and client_start_id is not null
    and lease_until is not null
    and expected_from is not null
    and scan_end is not null
  )
  or (
    mode not in ('period', 'period_full')
    and client_start_id is null
    and lease_until is null
    and expected_from is null
    and scan_end is null
    and scope_confirmed_missing is null
    and scope_missing_shifts is null
    and scope_result is null
  )
);

comment on column app.pos_sync_runs.client_start_id is 'Chosen by the program for one start. The same id returns the same run with its present status. Null on a run of the old kind.';

comment on column app.pos_sync_runs.lease_until is 'A running period run is alive until this time. Every accepted page and every heartbeat moves it to the server clock plus 60 seconds. A start abandons a running run whose lease has passed. Null on a run of the old kind, which keeps the 30 minute rule.';

comment on column app.pos_sync_runs.expected_from is 'The from that the server chose for this period run. The order scope is applied with this value. Null on a run of the old kind.';

comment on column app.pos_sync_runs.scan_end is 'The end of the order read the server asked for: the server clock at the start plus two days. Null on a run of the old kind.';

comment on column app.pos_sync_runs.scope_confirmed_missing is 'Sorted, distinct order ids that apply_pos_sync_scope marked missing. Null until that function applied the scope. A run whose scope was applied some other way keeps null here and never gets the complete mark.';

comment on column app.pos_sync_runs.scope_missing_shifts is 'Sorted, distinct ids of shifts that the POS answered not found for in this run. Such a shift does not block the complete mark when the mirror holds no live order and no transaction of it.';

comment on column app.pos_sync_runs.scope_result is 'What apply_pos_sync_scope returned, so that a second call with the same set returns the same value.';

-- ============================================================================
-- 2. The clock. Every time that decides something in this file comes from
-- app.pos_sync_now (). It is the transaction time unless the singleton row of
-- app.pos_sync_clock pins it. Only the database owner can write that row, the
-- way the tests move rows directly; no API role has any privilege on it.
-- ============================================================================
create table app.pos_sync_clock (
  id boolean primary key default true check (id),
  pinned_at timestamptz null check (
    pinned_at is null
    or pg_catalog.isfinite (pinned_at)
  )
);

comment on table app.pos_sync_clock is 'One row. pinned_at is null in every real database. Only a test of the database owner sets it. No API role has a privilege on this table.';

insert into
  app.pos_sync_clock (id)
values
  (true);

alter table app.pos_sync_clock enable row level security;

revoke all on table app.pos_sync_clock
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_now () returns timestamptz language sql security definer
set
  search_path = '' as $$
  select
    coalesce(
      (
        select
          clock.pinned_at
        from
          app.pos_sync_clock clock
        where
          clock.id
      ),
      pg_catalog.now()
    );
$$;

comment on function app.pos_sync_now () is 'Private. The one clock of the period sync: the transaction time, or the pinned time of app.pos_sync_clock in a test.';

revoke all on function app.pos_sync_now ()
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- 3. The complete mark. Append-only, one row per run, written by
-- finish_pos_sync_period in the transaction of a good finish. No foreign key to
-- pos_sync_runs: the history must survive a delete of run rows, as the other
-- accounting inputs do.
-- ============================================================================
create table app.pos_sync_complete_runs (
  run_id bigint primary key,
  from_at timestamptz not null check (pg_catalog.isfinite (from_at)),
  started_at timestamptz not null check (pg_catalog.isfinite (started_at)),
  finished_at timestamptz not null check (pg_catalog.isfinite (finished_at)),
  history_start timestamptz null check (
    history_start is null
    or pg_catalog.isfinite (history_start)
  ),
  based_on_run_id bigint null,
  constraint pos_sync_complete_runs_finish_chk check (finished_at >= started_at),
  constraint pos_sync_complete_runs_stands_chk check (
    based_on_run_id is not null
    or (
      history_start is not null
      and from_at <= history_start
    )
  ),
  constraint pos_sync_complete_runs_based_on_chk check (
    based_on_run_id is null
    or based_on_run_id <> run_id
  )
);

comment on table app.pos_sync_complete_runs is 'One row per POS sync run that read its whole period: it finished well, applied its scope with the confirmed missing orders, presented every shift it had to, and its from reaches the history start or overlaps an earlier complete run by a day. based_on_run_id is that earlier run, or null when from is at or before history_start. No API role can read or write it.';

comment on column app.pos_sync_complete_runs.from_at is 'The from this run read.';

comment on column app.pos_sync_complete_runs.history_start is 'The history start at the time of the mark (the stock start minus two days). Null when there was no activation.';

comment on column app.pos_sync_complete_runs.based_on_run_id is 'The earlier complete run with from_at <= its started_at minus one day. Null when from_at is at or before history_start.';

create index pos_sync_complete_runs_started_idx on app.pos_sync_complete_runs (started_at desc, run_id desc);

create trigger trg_pos_sync_complete_runs_no_update_delete
before update or delete on app.pos_sync_complete_runs for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_pos_sync_complete_runs_no_truncate
before truncate on app.pos_sync_complete_runs for each statement
execute function app.prevent_append_only_mutation ();

alter table app.pos_sync_complete_runs enable row level security;

revoke all on table app.pos_sync_complete_runs
from
  public,
  anon,
  authenticated,
  service_role;

-- A closed shift does not change in the POS. So the first complete run that
-- read a shift while it was closed settles it for good: no later run that stops
-- in the middle can make it incomplete again. No foreign keys, as above.
create table app.pos_sync_settled_shifts (
  shift_id text primary key,
  run_id bigint not null,
  deleted_in_pos boolean not null
);

comment on table app.pos_sync_settled_shifts is 'Shifts that a complete POS sync run settled. deleted_in_pos is false when the run presented the shift and it was closed; true when the POS no longer had the shift and the mirror held no live order and no transaction of it. A row of the second kind counts only while that is still so. No API role can read or write it.';

alter table app.pos_sync_settled_shifts enable row level security;

revoke all on table app.pos_sync_settled_shifts
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- 4. Private helpers. Revoked from every API role.
-- ============================================================================
create function app.pos_sync_history_start () returns timestamptz language sql stable security definer
set
  search_path = '' as $$
  select
    activation.stock_started_at - interval '2 days'
  from
    app.inventory_activation activation
  where
    activation.id = 1;
$$;

comment on function app.pos_sync_history_start () is 'Private. The stock start minus two days. Null before activation, and it never changes after.';

revoke all on function app.pos_sync_history_start ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_open_shift_ids () returns text[] language sql security definer
set
  search_path = '' as $$
  select
    coalesce(
      pg_catalog.array_agg(
        shift.id
        order by
          shift.id
      ),
      '{}'::text[]
    )
  from
    app.pos_shifts shift
  where
    shift.is_active
    or shift.closed_at is null;
$$;

comment on function app.pos_sync_open_shift_ids () is 'Private. Shifts that are open in the mirror: is_active is true or closed_at is null. The real POS fills the close time of an open shift with its opening time, so is_active decides.';

revoke all on function app.pos_sync_open_shift_ids ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_shift_is_empty (p_shift_id text) returns boolean language sql stable security definer
set
  search_path = '' as $$
  select
    not exists (
      select
        1
      from
        app.pos_orders live
      where
        live.shift_id = p_shift_id
        and not live.missing_from_pos
    )
    and not exists (
      select
        1
      from
        app.pos_shift_transactions tx
      where
        tx.shift_id = p_shift_id
    );
$$;

comment on function app.pos_sync_shift_is_empty (text) is 'Private. The mirror holds no live order and no transaction of the shift.';

revoke all on function app.pos_sync_shift_is_empty (text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_shift_is_settled (p_shift_id text) returns boolean language sql stable security definer
set
  search_path = '' as $$
  select
    exists (
      select
        1
      from
        app.pos_sync_settled_shifts settled
        join app.pos_shifts shift on shift.id = settled.shift_id
      where
        settled.shift_id = p_shift_id
        and case
          when settled.deleted_in_pos then app.pos_sync_shift_is_empty (p_shift_id)
          else not shift.is_active
          and shift.closed_at is not null
        end
    );
$$;

comment on function app.pos_sync_shift_is_settled (text) is 'Private. A complete run read the shift while it was closed, or found it deleted in the POS while the mirror has nothing of it.';

revoke all on function app.pos_sync_shift_is_settled (text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_unsettled_shift_ids () returns text[] language sql stable security definer
set
  search_path = '' as $$
  select
    coalesce(
      pg_catalog.array_agg(
        shift.id
        order by
          shift.id
      ),
      '{}'::text[]
    )
  from
    app.pos_shifts shift
  where
    shift.opened_at >= app.pos_sync_history_start ()
    and not shift.is_active
    and shift.closed_at is not null
    and not app.pos_sync_shift_is_settled (shift.id);
$$;

comment on function app.pos_sync_unsettled_shift_ids () is 'Private. Closed shifts from the history start on that no complete run has read as closed. The run that wrote the close may have stopped before the orders of the shift. The next run must read them again, however old they are. Empty before activation.';

revoke all on function app.pos_sync_unsettled_shift_ids ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_pick_from (p_full boolean, p_now timestamptz) returns timestamptz language plpgsql security definer
set
  search_path = '' as $$
declare
  v_history timestamptz;
  v_last timestamptz;
begin
  v_history := app.pos_sync_history_start ();

  -- No history start before activation: every run reads 35 days.
  if v_history is null then
    return p_now - interval '35 days';
  end if;

  if p_full then
    return v_history;
  end if;

  select
    mark.started_at
  into v_last
  from
    app.pos_sync_complete_runs mark
  order by
    mark.started_at desc,
    mark.run_id desc
  limit
    1;

  if v_last is null then
    return v_history;
  end if;

  return greatest(
    v_history,
    least(
      p_now - interval '35 days',
      v_last - interval '1 day'
    )
  );
end;
$$;

comment on function app.pos_sync_pick_from (boolean, timestamptz) is 'Private. The from of a new period run. Before activation: 35 days before p_now. After: the history start for a full run and when no run is complete; otherwise the earlier of 35 days before p_now and one day before the start of the newest complete run, never before the history start.';

revoke all on function app.pos_sync_pick_from (boolean, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_start_reply (p_run_id bigint) returns jsonb language sql security definer
set
  search_path = '' as $$
  select
    pg_catalog.jsonb_build_object(
      'run_id',
      run.id,
      'status',
      run.status,
      'from',
      run.expected_from,
      'scan_end',
      run.scan_end,
      'full',
      run.mode = 'period_full',
      'lease_until',
      run.lease_until,
      'open_shift_ids',
      (
      select
        coalesce(
          pg_catalog.jsonb_agg(
            distinct again.id
            order by
              again.id
          ),
          '[]'::jsonb
        )
      from
        pg_catalog.unnest(
          app.pos_sync_open_shift_ids () || app.pos_sync_unsettled_shift_ids ()
        ) as again (id)
    )
    )
  from
    app.pos_sync_runs run
  where
    run.id = p_run_id;
$$;

comment on function app.pos_sync_start_reply (bigint) is 'Private. The reply of start_pos_sync_period: run_id, status, from, scan_end, full, lease_until and open_shift_ids: the shifts to read by id, open in the mirror or not settled.';

revoke all on function app.pos_sync_start_reply (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

-- Locks the run row and refuses before anything else is looked at. With
-- p_must_run the status must be running; the mode must be a period mode.
create function app.pos_sync_lock_run (p_run_id bigint, p_must_run boolean) returns app.pos_sync_runs language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
begin
  if p_run_id is null then
    raise exception 'p_run_id is required'
      using errcode = '22023';
  end if;

  select
    *
  into v_run
  from
    app.pos_sync_runs run
  where
    run.id = p_run_id
  for update;

  if not found then
    raise exception 'unknown pos_sync_run id'
      using errcode = '22023';
  end if;

  if p_must_run
  and v_run.status <> 'running' then
    raise exception 'pos_sync_run is not running'
      using errcode = '22023';
  end if;

  if v_run.mode not in ('period', 'period_full') then
    raise exception 'pos_sync_run is not a period run'
      using errcode = '22023';
  end if;

  return v_run;
end;
$$;

comment on function app.pos_sync_lock_run (bigint, boolean) is 'Private. Locks one period run row FOR UPDATE and refuses an unknown run, a run that is not running (when p_must_run) and a run of the old kind. Every write of a run calls this before anything else.';

revoke all on function app.pos_sync_lock_run (bigint, boolean)
from
  public,
  anon,
  authenticated,
  service_role;

-- Orders in the mirror at or after the run's from that this run did not
-- present and that are not marked missing already.
create function app.pos_sync_disappeared (p_run_id bigint) returns text[] language sql security definer
set
  search_path = '' as $$
  select
    coalesce(
      pg_catalog.array_agg(
        o.id
        order by
          o.id
      ),
      '{}'::text[]
    )
  from
    app.pos_orders o
    join app.pos_sync_runs run on run.id = p_run_id
  where
    o.ordered_at >= run.expected_from
    and not o.missing_from_pos
    and not exists (
      select
        1
      from
        app.pos_sync_run_orders seen
      where
        seen.run_id = p_run_id
        and seen.order_id = o.id
    );
$$;

comment on function app.pos_sync_disappeared (bigint) is 'Private. Order ids in the mirror with ordered_at at or after the run''s expected_from that this run has not presented and that are not marked missing already.';

revoke all on function app.pos_sync_disappeared (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

-- The three conditions of the complete mark. Each one is its own function so
-- that a test can weaken exactly one of them.
create function app.pos_sync_scope_ok (p_run_id bigint) returns boolean language sql security definer
set
  search_path = '' as $$
  select
    coalesce(
      (
        select
          run.scope_applied
          and run.scope_kind = 'from'
          and run.scope_from is not null
          and run.expected_from is not null
          and run.scope_from <= run.expected_from
          and run.scope_confirmed_missing is not null
        from
          app.pos_sync_runs run
        where
          run.id = p_run_id
      ),
      false
    );
$$;

comment on function app.pos_sync_scope_ok (bigint) is 'Private. The order scope was applied by apply_pos_sync_scope (with the confirmed missing orders) and its from is at or before the from the server chose.';

revoke all on function app.pos_sync_scope_ok (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_shifts_ok (p_run_id bigint) returns boolean language sql security definer
set
  search_path = '' as $$
  select
    coalesce(
      (
        select
          not exists (
            select
              1
            from
              (
                select
                  shift.id
                from
                  app.pos_shifts shift
                where
                  shift.opened_at >= run.scope_from
                  or shift.is_active
                  or shift.closed_at is null
                union
                select
                  o.shift_id
                from
                  app.pos_orders o
                where
                  o.ordered_at >= run.scope_from
                  and not o.missing_from_pos
                union
                select
                  unsettled.id
                from
                  pg_catalog.unnest(app.pos_sync_unsettled_shift_ids ()) as unsettled (id)
              ) as required (id)
            where
              required.id <> all (run.presented_shift_ids)
              -- A shift that was deleted in the POS can never be presented. It
              -- is let go only when nothing in the mirror depends on it.
              and not (
                required.id = any (
                  coalesce(run.scope_missing_shifts, '{}'::text[])
                )
                and app.pos_sync_shift_is_empty (required.id)
              )
          )
        from
          app.pos_sync_runs run
        where
          run.id = p_run_id
          and run.scope_from is not null
      ),
      false
    );
$$;

comment on function app.pos_sync_shifts_ok (bigint) is 'Private. Every shift that must be presented was presented by this run: opened at or after the scope from, named by an order that is in scope and not missing, open in the mirror (is_active or no close time), or closed and not settled. A shift that the POS no longer has is let go when the mirror holds no live order and no transaction of it.';

revoke all on function app.pos_sync_shifts_ok (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.pos_sync_stands_on (p_run_id bigint) returns table (ok boolean, based_on_run_id bigint) language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
  v_history timestamptz;
  v_earlier bigint;
begin
  select
    *
  into v_run
  from
    app.pos_sync_runs run
  where
    run.id = p_run_id;

  if not found
  or v_run.scope_from is null then
    return query
    select
      false,
      null::bigint;

    return;
  end if;

  v_history := app.pos_sync_history_start ();

  if v_history is not null
  and v_run.scope_from <= v_history then
    return query
    select
      true,
      null::bigint;

    return;
  end if;

  select
    mark.run_id
  into v_earlier
  from
    app.pos_sync_complete_runs mark
  where
    mark.run_id <> v_run.id
    and mark.started_at <= v_run.started_at
    and v_run.scope_from <= mark.started_at - interval '1 day'
  order by
    mark.started_at desc,
    mark.run_id desc
  limit
    1;

  return query
  select
    v_earlier is not null,
    v_earlier;
end;
$$;

comment on function app.pos_sync_stands_on (bigint) is 'Private. ok is true when the run''s from is at or before the history start (based_on_run_id null), or an earlier complete run started at least one day after that from (based_on_run_id is that run).';

revoke all on function app.pos_sync_stands_on (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

-- Writes the mark when every condition holds. Called only by
-- finish_pos_sync_period, after a good finish, in the same transaction.
create function app.pos_sync_try_mark (p_run_id bigint) returns boolean language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
  v_stand record;
begin
  select
    *
  into v_run
  from
    app.pos_sync_runs run
  where
    run.id = p_run_id;

  if not found
  or v_run.status <> 'ok'
  or v_run.finished_at is null
  -- The server clock went back during the run. The run ends well, without a mark.
  or v_run.finished_at < v_run.started_at
  or v_run.mode not in ('period', 'period_full') then
    return false;
  end if;

  if not app.pos_sync_scope_ok (p_run_id) then
    return false;
  end if;

  if not app.pos_sync_shifts_ok (p_run_id) then
    return false;
  end if;

  select
    *
  into v_stand
  from
    app.pos_sync_stands_on (p_run_id);

  if v_stand.ok is not true then
    return false;
  end if;

  insert into
    app.pos_sync_complete_runs (
      run_id,
      from_at,
      started_at,
      finished_at,
      history_start,
      based_on_run_id
    )
  values
    (
      v_run.id,
      v_run.scope_from,
      v_run.started_at,
      v_run.finished_at,
      app.pos_sync_history_start (),
      v_stand.based_on_run_id
    );

  insert into
    app.pos_sync_settled_shifts (shift_id, run_id, deleted_in_pos)
  select
    shift.id,
    v_run.id,
    false
  from
    app.pos_shifts shift
  where
    shift.id = any (v_run.presented_shift_ids)
    and not shift.is_active
    and shift.closed_at is not null
  on conflict (shift_id) do update
  set
    run_id = excluded.run_id,
    deleted_in_pos = false
  where
    pos_sync_settled_shifts.deleted_in_pos;

  insert into
    app.pos_sync_settled_shifts (shift_id, run_id, deleted_in_pos)
  select
    missing.id,
    v_run.id,
    true
  from
    pg_catalog.unnest(v_run.scope_missing_shifts) as missing (id)
  where
    app.pos_sync_shift_is_empty (missing.id)
  on conflict (shift_id) do update
  set
    run_id = excluded.run_id,
    deleted_in_pos = true
  where
    not pos_sync_settled_shifts.deleted_in_pos;

  return true;
end;
$$;

comment on function app.pos_sync_try_mark (bigint) is 'Private. Appends the complete mark of a run that finished ok when the scope condition, the shift condition and the chain condition hold. Returns whether the run has the mark now.';

revoke all on function app.pos_sync_try_mark (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

-- The two helpers for the readers that follow. Nothing uses them yet.
create function app.pos_sync_newest_complete_run (p_started_after timestamptz) returns table (
  run_id bigint,
  from_at timestamptz,
  started_at timestamptz,
  finished_at timestamptz
) language sql security definer
set
  search_path = '' as $$
  select
    mark.run_id,
    mark.from_at,
    mark.started_at,
    mark.finished_at
  from
    app.pos_sync_complete_runs mark
  where
    p_started_after is null
    or mark.started_at > p_started_after
  order by
    mark.started_at desc,
    mark.run_id desc
  limit
    1;
$$;

comment on function app.pos_sync_newest_complete_run (timestamptz) is 'Private. The newest complete run that started after p_started_after (any run when null). No row when there is none. Not used yet.';

revoke all on function app.pos_sync_newest_complete_run (timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

-- Never compares the opening time of a shift with the time of a run: the first
-- comes from the POS device and the second from this server.
create function app.pos_sync_shift_covered (p_shift_id text) returns table (covered boolean, fresh_since timestamptz) language sql stable security definer
set
  search_path = '' as $$
  with
    newest as (
      select
        mark.run_id,
        mark.finished_at
      from
        app.pos_sync_complete_runs mark
      order by
        mark.run_id desc
      limit
        1
    ),
    answer as (
      select
        exists (
          select
            1
          from
            app.pos_shifts shift
            cross join newest
            join app.pos_sync_runs run on run.id = newest.run_id
          where
            shift.id = p_shift_id
            and shift.opened_at >= app.pos_sync_history_start ()
            and (
              app.pos_sync_shift_is_settled (shift.id)
              -- Still open when the newest complete run read it, and not
              -- written since: a later run may have stopped before its orders.
              or (
                run.presented_shift_ids @> array[shift.id]
                and not exists (
                  select
                    1
                  from
                    app.pos_sync_runs later
                  where
                    later.id > newest.run_id
                    and later.presented_shift_ids @> array[shift.id]
                )
              )
            )
        ) as covered
    )
  select
    answer.covered,
    case
      when answer.covered then (
        select
          newest.finished_at
        from
          newest
      )
    end
  from
    answer;
$$;

comment on function app.pos_sync_shift_covered (text) is 'Private. covered is true when the shift opened at or after the history start and is settled, or when it was open, the newest complete run presented it and no later run did. fresh_since is the finish time of the newest complete run, the freshness of every shift that is covered; null when not covered. Not used yet.';

revoke all on function app.pos_sync_shift_covered (text)
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- 5. start_pos_sync_run (text): the old start, with the lease rule. It never
-- abandons a run that has a lease which is still alive. It abandons one whose
-- lease has passed. A run without a lease keeps the 30 minute rule.
-- Latest definition before this file: 20261016040000_pos_sales.sql.
-- ============================================================================
create or replace function app.start_pos_sync_run (p_mode text) returns bigint language plpgsql security definer
set
  search_path = '' as $$
declare
  v_id bigint;
  v_now timestamptz;
begin
  perform app.assert_pos_write_allowed ();

  -- Not the ledger posting lock. Holds starters in one line so the abandon
  -- and the single running row cannot race. The partial unique index is the
  -- backstop if a row is inserted outside this function.
  perform pg_catalog.pg_advisory_xact_lock(8742130000000000002);

  v_now := app.pos_sync_now ();

  with
    abandoned as (
      update app.pos_sync_runs
      set
        status = 'failed',
        finished_at = v_now,
        error = 'abandoned'
      where
        status = 'running'
        and (
          (
            lease_until is not null
            and lease_until < v_now
          )
          or (
            lease_until is null
            and started_at < v_now - interval '30 minutes'
          )
        )
      returning
        id
    )
  delete from app.pos_sync_run_orders
  where
    run_id in (
      select
        id
      from
        abandoned
    );

  if exists (
    select
      1
    from
      app.pos_sync_runs
    where
      status = 'running'
  ) then
    raise exception 'another POS sync is running'
      using errcode = '55P03';
  end if;

  begin
    insert into
      app.pos_sync_runs (mode, status, started_at)
    values
      (p_mode, 'running', v_now)
    returning
      id into v_id;
  exception
    when unique_violation then
      raise exception 'another POS sync is running'
        using errcode = '55P03';
  end;

  return v_id;
end;
$$;

comment on function app.start_pos_sync_run (text) is 'Opens a POS sync run of the old kind (no lease). Refuses with 55P03 while another run is running. Abandons a running run whose lease has passed, and a running run without a lease that is older than 30 minutes; a run whose lease is alive is never abandoned. mode is recent, window35, or full. The period sync uses start_pos_sync_period instead.';

-- ============================================================================
-- 6. start_pos_sync_period.
-- ============================================================================
create function app.start_pos_sync_period (
  p_client_start_id uuid,
  p_full boolean default false
) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_now timestamptz;
  v_existing bigint;
  v_id bigint;
  v_from timestamptz;
begin
  perform app.assert_pos_write_allowed ();

  if p_client_start_id is null then
    raise exception 'p_client_start_id is required'
      using errcode = '22023';
  end if;

  -- The same advisory lock as the old start: one starter at a time.
  perform pg_catalog.pg_advisory_xact_lock(8742130000000000002);

  -- A lost start reply: the same id returns the same run, whatever its status.
  -- Nothing changes, not even the lease.
  select
    run.id
  into v_existing
  from
    app.pos_sync_runs run
  where
    run.client_start_id = p_client_start_id;

  if found then
    return app.pos_sync_start_reply (v_existing);
  end if;

  v_now := app.pos_sync_now ();

  with
    abandoned as (
      update app.pos_sync_runs
      set
        status = 'failed',
        finished_at = v_now,
        error = 'abandoned'
      where
        status = 'running'
        and (
          (
            lease_until is not null
            and lease_until < v_now
          )
          or (
            lease_until is null
            and started_at < v_now - interval '30 minutes'
          )
        )
      returning
        id
    )
  delete from app.pos_sync_run_orders
  where
    run_id in (
      select
        id
      from
        abandoned
    );

  if exists (
    select
      1
    from
      app.pos_sync_runs
    where
      status = 'running'
  ) then
    raise exception 'another POS sync is running'
      using errcode = '55P03';
  end if;

  v_from := app.pos_sync_pick_from (coalesce(p_full, false), v_now);

  begin
    insert into
      app.pos_sync_runs (
        mode,
        status,
        started_at,
        client_start_id,
        lease_until,
        expected_from,
        scan_end
      )
    values
      (
        case
          when coalesce(p_full, false) then 'period_full'
          else 'period'
        end,
        'running',
        v_now,
        p_client_start_id,
        v_now + interval '60 seconds',
        v_from,
        v_now + interval '2 days'
      )
    returning
      id into v_id;
  exception
    when unique_violation then
      raise exception 'another POS sync is running'
        using errcode = '55P03';
  end;

  return app.pos_sync_start_reply (v_id);
end;
$$;

comment on function app.start_pos_sync_period (uuid, boolean) is 'Starts a period sync run. The server chooses from (see pos_sync_pick_from) and scan_end (server time plus two days); the client sends neither. Returns {run_id, status, from, scan_end, full, lease_until, open_shift_ids}; open_shift_ids are the shifts to read by id: open in the mirror, or closed and not settled. The same p_client_start_id returns the same run with its present status and changes nothing. A running run whose lease has passed is marked failed with error abandoned first; a running run whose lease is alive refuses with 55P03; a running run without a lease keeps the 30 minute rule. p_full reads from the history start.';

revoke all on function app.start_pos_sync_period (uuid, boolean)
from
  public,
  anon;

grant
execute on function app.start_pos_sync_period (uuid, boolean) to authenticated,
service_role;

-- ============================================================================
-- 7. heartbeat_pos_sync_run.
-- ============================================================================
create function app.heartbeat_pos_sync_run (p_run_id bigint) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
  v_lease timestamptz;
begin
  perform app.assert_pos_write_allowed ();

  v_run := app.pos_sync_lock_run (p_run_id, true);
  v_lease := app.pos_sync_now () + interval '60 seconds';

  update app.pos_sync_runs
  set
    lease_until = v_lease
  where
    id = v_run.id;

  return pg_catalog.jsonb_build_object(
    'run_id',
    v_run.id,
    'status',
    'running',
    'lease_until',
    v_lease
  );
end;
$$;

comment on function app.heartbeat_pos_sync_run (bigint) is 'Moves the lease of a running period run to the server clock plus 60 seconds. Refuses with 22023 when the run is not running (also an abandoned one) or is not a period run.';

revoke all on function app.heartbeat_pos_sync_run (bigint)
from
  public,
  anon;

grant
execute on function app.heartbeat_pos_sync_run (bigint) to authenticated,
service_role;

-- ============================================================================
-- 8. ingest_pos_sync_page. Calls ingest_pos_batch without a scope.
-- ============================================================================
create function app.ingest_pos_sync_page (p_run_id bigint, p_shifts jsonb, p_orders jsonb) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
  v_result jsonb;
  v_lease timestamptz;
begin
  perform app.assert_pos_write_allowed ();

  -- The run row first. A late page of an abandoned run stops here and
  -- writes nothing.
  v_run := app.pos_sync_lock_run (p_run_id, true);

  v_result := app.ingest_pos_batch (v_run.id, p_shifts, p_orders, null);

  v_lease := app.pos_sync_now () + interval '60 seconds';

  update app.pos_sync_runs
  set
    lease_until = v_lease
  where
    id = v_run.id;

  return v_result || pg_catalog.jsonb_build_object('lease_until', v_lease);
end;
$$;

comment on function app.ingest_pos_sync_page (bigint, jsonb, jsonb) is 'One page of a period run. Locks the run row and refuses when the run is not running, then calls ingest_pos_batch without a scope and moves the lease to the server clock plus 60 seconds. Sending the same page again changes nothing. Returns the counts of ingest_pos_batch plus lease_until.';

revoke all on function app.ingest_pos_sync_page (bigint, jsonb, jsonb)
from
  public,
  anon;

grant
execute on function app.ingest_pos_sync_page (bigint, jsonb, jsonb) to authenticated,
service_role;

-- ============================================================================
-- 9. pos_sync_unknown_orders and pos_sync_disappeared_orders.
-- ============================================================================
create function app.pos_sync_unknown_orders (p_run_id bigint, p_ids text[]) returns text[] language plpgsql security definer
set
  search_path = '' as $$
begin
  perform app.assert_pos_write_allowed ();

  perform app.pos_sync_lock_run (p_run_id, true);

  if p_ids is null then
    raise exception 'p_ids is required'
      using errcode = '22023';
  end if;

  if pg_catalog.cardinality(p_ids) > 20000 then
    raise exception 'at most 20000 ids at once'
      using errcode = '22023';
  end if;

  return coalesce(
    (
      select
        pg_catalog.array_agg(
          distinct wanted.id
          order by
            wanted.id
        )
      from
        pg_catalog.unnest(p_ids) as wanted (id)
      where
        wanted.id is not null
        and length(pg_catalog.btrim(wanted.id)) > 0
        and not exists (
          select
            1
          from
            app.pos_orders o
          where
            o.id = wanted.id
        )
    ),
    '{}'::text[]
  );
end;
$$;

comment on function app.pos_sync_unknown_orders (bigint, text[]) is 'Of the given order ids, the sorted distinct ones that the mirror does not have (an order marked missing is still in the mirror). For a refund that names an order the mirror lacks. Refuses when the run is not running.';

revoke all on function app.pos_sync_unknown_orders (bigint, text[])
from
  public,
  anon;

grant
execute on function app.pos_sync_unknown_orders (bigint, text[]) to authenticated,
service_role;

create function app.pos_sync_disappeared_orders (p_run_id bigint) returns text[] language plpgsql security definer
set
  search_path = '' as $$
begin
  perform app.assert_pos_write_allowed ();

  perform app.pos_sync_lock_run (p_run_id, true);

  return app.pos_sync_disappeared (p_run_id);
end;
$$;

comment on function app.pos_sync_disappeared_orders (bigint) is 'Sorted ids of orders in the mirror with ordered_at at or after the run''s from that this run has not presented and that are not marked missing already. The program reads each one by id: one that still exists is sent as an ordinary page, one that the POS reports as not found goes into confirmed_missing of apply_pos_sync_scope. Refuses when the run is not running.';

revoke all on function app.pos_sync_disappeared_orders (bigint)
from
  public,
  anon;

grant
execute on function app.pos_sync_disappeared_orders (bigint) to authenticated,
service_role;

-- ============================================================================
-- 10. apply_pos_sync_scope.
-- ============================================================================
create function app.apply_pos_sync_scope (
  p_run_id bigint,
  p_confirmed_missing text[],
  p_missing_shifts text[] default '{}'::text[]
) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
  v_confirmed text[];
  v_missing_shifts text[];
  v_candidates text[];
  v_result jsonb;
  v_lease timestamptz;
begin
  perform app.assert_pos_write_allowed ();

  v_run := app.pos_sync_lock_run (p_run_id, true);

  if exists (
    select
      1
    from
      pg_catalog.unnest(
        coalesce(p_confirmed_missing, '{}'::text[]) || coalesce(p_missing_shifts, '{}'::text[])
      ) as c (id)
    where
      c.id is null
      or length(pg_catalog.btrim(c.id)) = 0
  ) then
    raise exception 'confirmed_missing and missing_shifts must hold non-empty ids'
      using errcode = '22023';
  end if;

  select
    coalesce(
      pg_catalog.array_agg(
        distinct c.id
        order by
          c.id
      ),
      '{}'::text[]
    )
  into v_confirmed
  from
    pg_catalog.unnest(coalesce(p_confirmed_missing, '{}'::text[])) as c (id);

  select
    coalesce(
      pg_catalog.array_agg(
        distinct c.id
        order by
          c.id
      ),
      '{}'::text[]
    )
  into v_missing_shifts
  from
    pg_catalog.unnest(coalesce(p_missing_shifts, '{}'::text[])) as c (id);

  -- A lost reply: the same set returns the same result and changes nothing.
  if v_run.scope_applied then
    if v_run.scope_confirmed_missing is null then
      raise exception 'scope was applied outside apply_pos_sync_scope'
        using errcode = '22023';
    end if;

    if v_run.scope_confirmed_missing = v_confirmed
    and v_run.scope_missing_shifts = v_missing_shifts then
      return v_run.scope_result;
    end if;

    raise exception 'scope already applied with a different confirmed_missing'
      using errcode = '22023';
  end if;

  if v_missing_shifts && v_run.presented_shift_ids then
    raise exception 'a missing shift was presented by this run'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      pg_catalog.unnest(v_confirmed) as c (id)
      join app.pos_sync_run_orders seen on seen.run_id = v_run.id
      and seen.order_id = c.id
  ) then
    raise exception 'a confirmed missing order was presented by this run'
      using errcode = '22023';
  end if;

  v_candidates := app.pos_sync_disappeared (v_run.id);

  if exists (
    select
      1
    from
      pg_catalog.unnest(v_confirmed) as c (id)
    where
      c.id <> all (v_candidates)
  ) then
    raise exception 'a confirmed missing order is not in the list of disappeared orders'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      pg_catalog.unnest(v_candidates) as d (id)
    where
      d.id <> all (v_confirmed)
  ) then
    raise exception 'a disappeared order is neither presented nor confirmed missing'
      using errcode = '22023';
  end if;

  v_result := app.ingest_pos_batch (
    v_run.id,
    '[]'::jsonb,
    '[]'::jsonb,
    pg_catalog.jsonb_build_object('from', v_run.expected_from)
  );

  -- ingest_pos_batch marks an order only when its last_synced_at is earlier
  -- than the start of the run. An order that was written after this run
  -- started (a page of an abandoned run that was already in flight when this
  -- run began) is skipped without an error. Refuse then: the whole call rolls
  -- back, and the next run starts later and marks it.
  if (v_result ->> 'missing')::int <> pg_catalog.cardinality(v_confirmed)
  or exists (
    select
      1
    from
      pg_catalog.unnest(v_confirmed) as c (id)
      join app.pos_orders o on o.id = c.id
    where
      not o.missing_from_pos
  ) then
    raise exception 'a confirmed missing order could not be marked; start a new run'
      using errcode = '55000';
  end if;

  v_lease := app.pos_sync_now () + interval '60 seconds';

  update app.pos_sync_runs
  set
    scope_confirmed_missing = v_confirmed,
    scope_missing_shifts = v_missing_shifts,
    scope_result = v_result,
    lease_until = v_lease
  where
    id = v_run.id;

  return v_result;
end;
$$;

comment on function app.apply_pos_sync_scope (bigint, text[], text[]) is 'Applies the order scope {from: expected_from} of a period run through ingest_pos_batch. Refused with 22023 when a confirmed id was presented by this run, when a confirmed id is not in the list of pos_sync_disappeared_orders, or when an order of that list is not confirmed. Afterwards exactly the confirmed orders are newly marked missing; if one cannot be marked (its last_synced_at is not earlier than the start of the run) the call fails with 55000 and changes nothing. A second call with the same set returns the same result and changes nothing; another set is refused with 22023. p_missing_shifts names shifts that the POS answered not found for; it is refused when this run presented one of them, and it belongs to the set that a second call must repeat. Returns the counts of ingest_pos_batch.';

revoke all on function app.apply_pos_sync_scope (bigint, text[], text[])
from
  public,
  anon;

grant
execute on function app.apply_pos_sync_scope (bigint, text[], text[]) to authenticated,
service_role;

-- ============================================================================
-- 11. finish_pos_sync_period.
-- ============================================================================
create function app.finish_pos_sync_period (
  p_run_id bigint,
  p_status text,
  p_counts jsonb,
  p_error text
) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_run app.pos_sync_runs;
  v_now timestamptz;
begin
  perform app.assert_pos_write_allowed ();

  v_run := app.pos_sync_lock_run (p_run_id, false);

  if v_run.status <> 'running' then
    -- A lost finish reply: the same status returns without a change. Any
    -- other status, also the late finish of an abandoned run, is refused.
    if p_status is not distinct from v_run.status then
      return pg_catalog.jsonb_build_object(
        'run_id',
        v_run.id,
        'status',
        v_run.status,
        'complete',
        exists (
          select
            1
          from
            app.pos_sync_complete_runs mark
          where
            mark.run_id = v_run.id
        )
      );
    end if;

    raise exception 'pos_sync_run is not running'
      using errcode = '22023';
  end if;

  perform app.finish_pos_sync_run (v_run.id, p_status, p_counts, p_error);

  v_now := app.pos_sync_now ();

  update app.pos_sync_runs
  set
    finished_at = v_now
  where
    id = v_run.id;

  if p_status = 'ok' then
    perform app.pos_sync_try_mark (v_run.id);
  end if;

  return pg_catalog.jsonb_build_object(
    'run_id',
    v_run.id,
    'status',
    p_status,
    'complete',
    exists (
      select
        1
      from
        app.pos_sync_complete_runs mark
      where
        mark.run_id = v_run.id
    )
  );
end;
$$;

comment on function app.finish_pos_sync_period (bigint, text, jsonb, text) is 'Finishes a period run through finish_pos_sync_run. A good finish also appends the complete mark in the same transaction when the scope was applied by apply_pos_sync_scope with a from at or before the one the server chose, every shift that had to be presented was presented, and the from reaches the history start or overlaps an earlier complete run by a day. Finishing again with the same status returns without a change; another status is refused with 22023. Returns {run_id, status, complete}.';

revoke all on function app.finish_pos_sync_period (bigint, text, jsonb, text)
from
  public,
  anon;

grant
execute on function app.finish_pos_sync_period (bigint, text, jsonb, text) to authenticated,
service_role;
