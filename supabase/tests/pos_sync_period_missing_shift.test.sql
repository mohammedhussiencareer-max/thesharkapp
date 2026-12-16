begin;

select
  no_plan ();

-- A shift that was deleted in the POS can never be presented again. It must
-- not block the complete mark for ever, and it must block it while the mirror
-- still holds money of it. Synthetic ids only. Virtual time is in 2040, as in
-- the other period tests.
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

create function pg_temp.shift_doc (p_id text, p_opened timestamptz, p_txs jsonb) returns jsonb language sql as $$
  select
    jsonb_build_object(
      'id', p_id,
      'opened_at', p_opened,
      'closed_at', null,
      'is_active', true,
      'pos_update_time', p_opened,
      'transactions', p_txs
    );
$$;

-- One run on day p_n. Presents the shifts given and names the missing ones.
create function pg_temp.run (p_n int, p_shifts jsonb, p_missing text[]) returns boolean language plpgsql as $$
declare
  v_run bigint;
begin
  update app.pos_sync_clock
  set
    pinned_at = timestamptz '2040-06-04T00:00:00Z' + p_n * interval '1 day';

  v_run := (app.start_pos_sync_period (gen_random_uuid ()) ->> 'run_id')::bigint;
  perform app.ingest_pos_sync_page (v_run, p_shifts, '[]'::jsonb);
  perform app.apply_pos_sync_scope (v_run, '{}'::text[], p_missing);

  return (app.finish_pos_sync_period (v_run, 'ok', '{}'::jsonb, null) ->> 'complete')::boolean;
end;
$$;

select
  ok (
    pg_temp.run (
      1,
      jsonb_build_array(
        pg_temp.shift_doc ('empty', '2040-06-04T10:00:00Z', '[]'::jsonb)
      ),
      '{}'
    ),
    'an open shift that was presented does not block the mark'
  );

select
  ok (
    not pg_temp.run (2, '[]'::jsonb, '{}'),
    'an open shift that was neither presented nor reported missing blocks the mark'
  );

select
  ok (
    pg_temp.run (3, '[]'::jsonb, array['empty']),
    'an empty shift that the POS no longer has is let go'
  );

select
  ok (
    not pg_temp.run (
      4,
      jsonb_build_array(
        pg_temp.shift_doc (
          'paid',
          '2040-06-07T10:00:00Z',
          jsonb_build_array(
            jsonb_build_object(
              'tx_id',
              't1',
              'order_id',
              null,
              'tx_type',
              0,
              'amount',
              10,
              'occurred_at',
              '2040-06-07T11:00:00Z'
            )
          )
        )
      ),
      '{}'
    ),
    'the empty shift blocks again when a run does not report it'
  );

select
  ok (
    not pg_temp.run (5, '[]'::jsonb, array['empty', 'paid']),
    'a missing shift with a transaction in the mirror still blocks the mark'
  );

-- Refusals and a repeated call.
create temp table t_run as
select
  (
    app.start_pos_sync_period (gen_random_uuid()) ->> 'run_id'
  )::bigint as id;

select
  lives_ok (
    $$select app.ingest_pos_sync_page(
      (select id from t_run),
      jsonb_build_array(pg_temp.shift_doc('paid', '2040-06-07T10:00:00Z', '[]'::jsonb)),
      '[]'::jsonb)$$,
    'the shift is presented'
  );

select
  throws_ok (
    $$select app.apply_pos_sync_scope((select id from t_run), '{}', array['paid'])$$,
    '22023',
    'a missing shift was presented by this run',
    'a presented shift cannot be missing'
  );

select
  throws_ok (
    $$select app.apply_pos_sync_scope((select id from t_run), '{}', array[' '])$$,
    '22023',
    'confirmed_missing and missing_shifts must hold non-empty ids',
    'an empty shift id is refused'
  );

select
  is (
    app.apply_pos_sync_scope (
      (
        select
          id
        from
          t_run
      ),
      '{}',
      array['empty', 'empty']
    ),
    app.apply_pos_sync_scope (
      (
        select
          id
        from
          t_run
      ),
      '{}',
      array['empty']
    ),
    'the same set again returns the same result'
  );

select
  throws_ok (
    $$select app.apply_pos_sync_scope((select id from t_run), '{}', '{}')$$,
    '22023',
    'scope already applied with a different confirmed_missing',
    'another set of missing shifts is refused'
  );

select
  *
from
  finish ();

rollback;
