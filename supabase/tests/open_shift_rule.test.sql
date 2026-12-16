begin;

select
  no_plan ();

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
    '00000000-0000-0000-0000-000000000000',
    '84000000-0000-4000-8000-000000000001',
    'authenticated',
    'authenticated',
    'owner@theshark.test',
    '',
    '2020-01-01T00:00:00Z',
    '',
    '',
    '',
    ''
  );

insert into
  app.owner (user_id)
values
  ('84000000-0000-4000-8000-000000000001');

-- An empty shift that the POS never closed, then a real shift.
insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'forgotten',
    '2026-10-18T10:00:00Z',
    null,
    true,
    '2026-10-18T10:00:00Z'
  );

select
  is (
    app.resolve_shift_id ('2026-10-18T12:00:00Z'),
    'forgotten',
    'an empty open shift is the current shift while no newer shift exists'
  );

select
  is (
    app.pos_shift_is_abandoned ('forgotten'),
    false,
    'an empty open shift without a newer shift is not abandoned'
  );

insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'worked',
    '2026-12-01T10:00:00Z',
    '2026-12-01T22:00:00Z',
    false,
    '2026-12-01T22:00:00Z'
  );

select
  is (
    app.resolve_shift_id ('2026-12-01T12:00:00Z'),
    'worked',
    'a time inside a closed shift belongs to it'
  );

select
  is (
    app.resolve_shift_id ('2026-12-01T23:00:00Z'),
    'worked',
    'a time after the close belongs to the last closed shift, not to the forgotten one'
  );

select
  is (
    app.resolve_shift_id ('2026-10-18T12:00:00Z'),
    'forgotten',
    'a time before the newer shift opened keeps its shift'
  );

select
  is (
    app.pos_shift_is_abandoned ('worked'),
    false,
    'a closed shift is never abandoned'
  );

select
  set_config(
    'request.jwt.claims',
    '{"sub":"84000000-0000-4000-8000-000000000001","role":"authenticated"}',
    true
  );

set
  local role authenticated;

select
  is (
    app.current_shift_start (),
    null::timestamptz,
    'a forgotten shift is not the current shift'
  );

select
  throws_ok (
    $$select app.pos_shift_is_abandoned('forgotten')$$,
    '42501',
    null::text,
    'the rule is private'
  );

reset role;

insert into
  app.pos_shifts (
    id,
    opened_at,
    closed_at,
    is_active,
    pos_update_time
  )
values
  (
    'running',
    '2026-12-02T10:00:00Z',
    null,
    true,
    '2026-12-02T10:00:00Z'
  );

select
  is (
    app.resolve_shift_id ('2026-12-02T12:00:00Z'),
    'running',
    'a time inside the running shift belongs to it'
  );

set
  local role authenticated;

select
  is (
    app.current_shift_start (),
    '2026-12-02T10:00:00Z'::timestamptz,
    'the running shift is the current shift although it is still empty'
  );

reset role;

-- Work in the old shift makes it a real open shift again.
insert into
  app.pos_shift_transactions (shift_id, tx_id, tx_type, amount, occurred_at)
values
  (
    'forgotten',
    'tx-1',
    0,
    10,
    '2026-10-18T11:00:00Z'
  );

select
  is (
    app.pos_shift_is_abandoned ('forgotten'),
    false,
    'an open shift with a transaction is not abandoned'
  );

select
  is (
    app.resolve_shift_id ('2026-12-01T23:00:00Z'),
    'forgotten',
    'an open shift with work still owns a time between later shifts'
  );

select
  *
from
  finish ();

rollback;
