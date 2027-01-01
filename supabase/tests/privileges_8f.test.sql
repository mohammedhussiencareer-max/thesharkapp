-- PR 63 Round 8f F5: privileges of everything migration 20261108090000 creates.
-- The objects are read from the statements stored for that migration, then checked
-- in the catalog, so a table or function added later to the migration is covered
-- without a list to update. Synthetic only; nothing is written to the ledger.
--   1. every created table: RLS on, no policy, no API-role privilege, no sequence
--      privilege, and a real select as anon / authenticated / service_role is refused
--   2. every function the migration creates for the first time: not executable by
--      anon, authenticated, service_role or PUBLIC, except the three reviewed readers
--   3. backup_reader (provision script grants applied here): reads every created
--      table, writes none, executes no function in app or ledger_scratch
--   4. nothing an API role can reach writes a checkpoint
begin;

select
  plan (25);

create temp table f5_tables on
commit
drop as
select distinct
  lower(m[1]) as fq
from
  supabase_migrations.schema_migrations s,
  regexp_matches(
    array_to_string(s.statements, E'\n'),
    '^\s*create\s+(?:unlogged\s+)?table\s+(?:if\s+not\s+exists\s+)?((?:app|ledger_scratch)\.[a-z_0-9]+)',
    'gim'
  ) m
where
  s.version = '20261108090000';

create temp table f5_new_fns on
commit
drop as
with
  this as (
    select distinct
      lower(m[1]) as fq
    from
      supabase_migrations.schema_migrations s,
      regexp_matches(
        array_to_string(s.statements, E'\n'),
        'create\s+(?:or\s+replace\s+)?function\s+((?:app|ledger_scratch|public)\.[a-z_0-9]+)',
        'gi'
      ) m
    where
      s.version = '20261108090000'
  ),
  lower_fns as (
    select distinct
      lower(m[1]) as fq
    from
      supabase_migrations.schema_migrations s,
      regexp_matches(
        array_to_string(s.statements, E'\n'),
        'create\s+(?:or\s+replace\s+)?function\s+((?:app|ledger_scratch|public)\.[a-z_0-9]+)',
        'gi'
      ) m
    where
      s.version < '20261108090000'
  )
select
  p.oid,
  t.fq
from
  this t
  join pg_namespace n on n.nspname = split_part(t.fq, '.', 1)
  join pg_proc p on p.pronamespace = n.oid
  and p.proname = split_part(t.fq, '.', 2)
where
  t.fq not in (
    select
      fq
    from
      lower_fns
  );

create role f5_probe nologin;

-- 1. Tables ------------------------------------------------------------------
select
  cmp_ok (
    (
      select
        count(*)
      from
        f5_tables
    ),
    '>=',
    40::bigint,
    'the migration creates its tables (read from the stored statements)'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables
      where
        to_regclass(fq) is null
    ),
    0::bigint,
    'every table the migration creates exists'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables t
        join pg_class c on c.oid = to_regclass(t.fq)
      where
        not c.relrowsecurity
    ),
    0::bigint,
    'row level security is on for every created table'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables t
        join pg_policy p on p.polrelid = to_regclass(t.fq)
    ),
    0::bigint,
    'no created table has a policy'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables t,
        unnest(
          array[
            'anon',
            'authenticated',
            'service_role',
            'f5_probe'
          ]
        ) as r (role_name)
      where
        has_table_privilege(
          r.role_name,
          to_regclass(t.fq),
          'select,insert,update,delete,truncate,references,trigger'
        )
    ),
    0::bigint,
    'no API role (and no fresh role through PUBLIC) holds any privilege on a created table'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables t
        join pg_class c on c.oid = to_regclass(t.fq)
      where
        c.relacl is not null
        and exists (
          select
            1
          from
            aclexplode(c.relacl) a
          where
            a.grantee = 0
        )
    ),
    0::bigint,
    'no created table is granted to PUBLIC'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables t
        join pg_depend d on d.refobjid = to_regclass(t.fq)
        and d.deptype in ('a', 'i')
        join pg_class sq on sq.oid = d.objid
        and sq.relkind = 'S',
        unnest(
          array[
            'anon',
            'authenticated',
            'service_role',
            'f5_probe'
          ]
        ) as r (role_name)
      where
        has_sequence_privilege(r.role_name, sq.oid, 'usage,select,update')
    ),
    0::bigint,
    'no API role holds a sequence privilege on a created table'
  );

-- A real select as each API role is refused with 42501, for every created table.
create function pg_temp.f5_denied (p_role text) returns bigint language plpgsql as $f$
declare
  r record;
  v_allowed bigint := 0;
begin
  execute format('set local role %I', p_role);
  for r in select fq from f5_tables loop
    begin
      execute format('select 1 from %s limit 1', r.fq);
      v_allowed := v_allowed + 1;
    exception when insufficient_privilege then
      null;
    end;
  end loop;
  reset role;
  return v_allowed;
end
$f$;

grant all on table f5_tables to public;

select
  is (
    pg_temp.f5_denied ('anon'),
    0::bigint,
    'anon is refused (42501) on every created table'
  );

select
  is (
    pg_temp.f5_denied ('authenticated'),
    0::bigint,
    'authenticated is refused (42501) on every created table'
  );

select
  is (
    pg_temp.f5_denied ('service_role'),
    0::bigint,
    'service_role is refused (42501) on every created table'
  );

-- 2. Functions ---------------------------------------------------------------
select
  cmp_ok (
    (
      select
        count(*)
      from
        f5_new_fns
    ),
    '>=',
    100::bigint,
    'the migration creates its functions for the first time (read from the stored statements)'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_new_fns
      where
        has_function_privilege('anon', oid, 'execute')
        or has_function_privilege('f5_probe', oid, 'execute')
    ),
    0::bigint,
    'no new function is executable by anon or by PUBLIC'
  );

select
  is (
    (
      select
        string_agg(
          distinct fq,
          ', '
          order by
            fq
        )
      from
        f5_new_fns
      where
        has_function_privilege('authenticated', oid, 'execute')
        or has_function_privilege('service_role', oid, 'execute')
    ),
    'app.current_decision_basis, app.owner_reversal_settlement_splits, app.owner_waste_chain_value, app.recover_accounting_attempt, app.revision_entry',
    'only the five reviewed readers are executable by authenticated or service_role'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_new_fns
      where
        fq in (
          'app.owner_reversal_settlement_splits',
          'app.recover_accounting_attempt'
        )
        and not has_function_privilege('authenticated', oid, 'execute')
    ),
    0::bigint,
    'the two reviewed functions are executable by authenticated'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_new_fns f
        join pg_proc p on p.oid = f.oid
      where
        p.prosecdef
        and not exists (
          select
            1
          from
            unnest(coalesce(p.proconfig, '{}')) c
          where
            c like 'search_path=%'
        )
    ),
    0::bigint,
    'every new security definer function pins its search_path'
  );

-- 3. backup_reader, with the provision script's grants applied --------------------
create role backup_reader nologin;

grant usage on schema app to backup_reader;

grant usage on schema ledger_scratch to backup_reader;

grant
select
  on all tables in schema app to backup_reader;

grant
select
  on all tables in schema ledger_scratch to backup_reader;

grant
select
  on all sequences in schema app to backup_reader;

grant
select
  on all sequences in schema ledger_scratch to backup_reader;

revoke
execute on all routines in schema app
from
  backup_reader;

revoke
execute on all routines in schema ledger_scratch
from
  backup_reader;

select
  is (
    (
      select
        count(*)
      from
        f5_tables
      where
        not has_table_privilege('backup_reader', to_regclass(fq), 'select')
    ),
    0::bigint,
    'backup_reader reads every created table'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables
      where
        has_table_privilege(
          'backup_reader',
          to_regclass(fq),
          'insert,update,delete,truncate,references,trigger'
        )
    ),
    0::bigint,
    'backup_reader writes no created table'
  );

select
  is (
    (
      select
        count(*)
      from
        pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
      where
        n.nspname in ('app', 'ledger_scratch')
        and p.prokind in ('f', 'p')
        and has_function_privilege('backup_reader', p.oid, 'execute')
    ),
    0::bigint,
    'backup_reader executes no function in app or ledger_scratch (new or old)'
  );

select
  is (
    (
      select
        count(*)
      from
        f5_tables
      where
        has_table_privilege('backup_reader', to_regclass(fq), 'select')
        and to_regclass(fq) is not null
        and not exists (
          select
            1
          from
            pg_class c
          where
            c.oid = to_regclass(fq)
            and c.relkind in ('r', 'p')
        )
    ),
    0::bigint,
    'every created table is an ordinary table the dump can lock'
  );

-- 4. Checkpoints cannot be written by an API role ----------------------------------
select
  is (
    (
      select
        count(*)
      from
        pg_class c
        join pg_namespace n on n.oid = c.relnamespace
        and n.nspname = 'app'
      where
        c.relname like 'replay_checkpoint%'
        and c.relkind = 'r'
        and (
          has_table_privilege(
            'authenticated',
            c.oid,
            'insert,update,delete,truncate'
          )
          or has_table_privilege(
            'service_role',
            c.oid,
            'insert,update,delete,truncate'
          )
          or has_table_privilege('anon', c.oid, 'insert,update,delete,truncate')
        )
    ),
    0::bigint,
    'no API role can write a checkpoint table'
  );

select
  is (
    (
      select
        count(*)
      from
        pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        and n.nspname in ('app', 'ledger_scratch')
      where
        p.proname ~ '(write|save|store|record|invalidate|rebuild|capture)_(replay_)?checkpoint'
        and (
          has_function_privilege('anon', p.oid, 'execute')
          or has_function_privilege('authenticated', p.oid, 'execute')
          or has_function_privilege('service_role', p.oid, 'execute')
        )
    ),
    0::bigint,
    'no API role can execute a checkpoint writer'
  );

set
  local role authenticated;

select
  throws_ok (
    $$ delete from app.replay_checkpoints $$,
    '42501',
    null,
    'authenticated cannot write replay_checkpoints'
  );

reset role;

set
  local role service_role;

select
  throws_ok (
    $$ delete from app.replay_checkpoint_anchors $$,
    '42501',
    null,
    'service_role cannot delete from replay_checkpoint_anchors'
  );

reset role;

set
  local role anon;

select
  throws_ok (
    $$ update app.accounting_window_watermark set window_start = now() $$,
    '42501',
    null,
    'anon cannot move the accounting window watermark'
  );

reset role;

-- 5. Every table has exactly one creating migration --------------------------------
select
  is (
    (
      select
        count(*)
      from
        f5_tables t
      where
        (
          select
            count(*)
          from
            supabase_migrations.schema_migrations s
          where
            array_to_string(s.statements, E'\n') ~* (
              '(^|\n)\s*create\s+(unlogged\s+)?table\s+(if\s+not\s+exists\s+)?' || t.fq || '\s*\('
            )
        ) <> 1
    ),
    0::bigint,
    'each created table is created by this migration and by no other'
  );

select
  *
from
  finish ();

rollback;
