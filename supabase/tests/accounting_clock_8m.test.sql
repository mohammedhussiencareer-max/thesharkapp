-- PR 63 round 8m: a server clock that runs ahead must not close days for good.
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
    'f6000000-0000-4000-8000-0000000000a1',
    'authenticated',
    'authenticated',
    'owner-clock@theshark.test',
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
  ('f6000000-0000-4000-8000-0000000000a1');

select
  set_config(
    'request.jwt.claims',
    '{"sub":"f6000000-0000-4000-8000-0000000000a1","role":"authenticated"}',
    true
  );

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
    'f6000000-0000-4000-8000-000000000001',
    'clock-oil',
    'ingredient',
    'kg',
    'daily',
    0
  );

select
  app.record_opening_stock (
    '2026-10-01T08:00:00Z',
    jsonb_build_array(
      jsonb_build_object(
        'item_id',
        'f6000000-0000-4000-8000-000000000001',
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
    '{}'::uuid[]
  );

create function pg_temp.buy (p_clock text) returns void language plpgsql as $$
begin
  perform set_config('app.test_clock', p_clock, true);
  perform set_config('app.t_change_chosen', '', true);
  perform app.record_purchase (jsonb_build_object(
    'request_id', gen_random_uuid (), 'purchased_at', p_clock,
    'lines', jsonb_build_array(jsonb_build_object(
      'item_id', 'f6000000-0000-4000-8000-000000000001', 'quantity', '1', 'unit', 'kg',
      'amount_paid', '10', 'expected_base_unit', 'kg', 'expected_factor', '1'))
  ));
end;
$$;

create function pg_temp.boundary () returns timestamptz language sql as $$
  select window_start from app.accounting_window_watermark where id = 1;
$$;

select
  pg_temp.buy ('2026-10-02 12:00:00+00');

create temp table seen on
commit
drop as
select
  pg_temp.boundary () as at;

select
  throws_ok (
    $$select pg_temp.buy ('2027-01-15 12:00:00+00')$$,
    '55000',
    null,
    'a clock that jumped 105 days ahead posts nothing'
  );

select
  is (
    pg_temp.boundary (),
    (
      select
        at
      from
        seen
    ),
    'the refused posting leaves the boundary where it was'
  );

select
  is (
    (
      select
        on_hand_qty::numeric(20, 2)
      from
        app.item_balances
      where
        item_id = 'f6000000-0000-4000-8000-000000000001'
    ),
    11.00,
    'the refused posting leaves the stock'
  );

select
  lives_ok (
    $$select pg_temp.buy ('2026-10-03 12:00:00+00')$$,
    'with the clock corrected, work goes on without another step'
  );

select
  lives_ok (
    $$select pg_temp.buy ('2026-11-27 12:00:00+00')$$,
    'a break of 55 days needs no step by hand'
  );

-- The documented step after a real break of more than 60 days.
select
  throws_ok (
    $$select pg_temp.buy ('2027-03-01 12:00:00+00')$$,
    '55000',
    null,
    'a longer break asks for the documented step'
  );

update app.accounting_window_watermark
set
  window_start = app.restatement_window_start ('2027-03-01 12:00:00+00'),
  updated_at = now()
where
  id = 1
  and window_start < app.restatement_window_start ('2027-03-01 12:00:00+00');

select
  lives_ok (
    $$select pg_temp.buy ('2027-03-01 12:00:00+00')$$,
    'after the documented step the restaurant goes on'
  );

select
  throws_ok (
    $$select pg_temp.buy ('2027-02-20 12:00:00+00')$$,
    '55000',
    null,
    'the boundary still never moves back'
  );

select
  is_empty (
    $$select * from app.audit_accounting_state ()$$,
    'the books stay sound'
  );

select
  *
from
  finish ();

rollback;
