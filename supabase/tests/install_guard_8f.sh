#!/usr/bin/env bash
# PR 63, round 8f, F1: the install guard of 20261108090000_replay_checkpoint.sql,
# tested on a database that stands exactly before that migration.
#
# pgTAP cannot do this: the migration is already applied in the test database.
# This script works inside the LOCAL Supabase database container of this
# checkout (supabase_db_<project_id>), never anywhere else:
#   1. a template database "f1_pre_template" holds the state after every
#      migration with a lower version than the checkpoint migration (built with
#      "supabase db reset --version <last lower version>" when it is missing or
#      stale; that reset empties the main database, so run "pnpm db:reset"
#      afterwards);
#   2. every case clones the template into "f1_case", loads data, applies the
#      migration file with psql (one transaction, ON_ERROR_STOP) and checks the
#      result;
#   3. the clones are dropped on exit. The template is dropped too, unless
#      INSTALL_GUARD_KEEP_TEMPLATE=1.
# Data is synthetic. Run it with: bash supabase/tests/install_guard_8f.sh
set -euo pipefail
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
mig_dir=$repo/supabase/migrations
this=20261108090000_replay_checkpoint.sql
mig=$mig_dir/$this
this_version=${this%%_*}
template=f1_pre_template
case_db=f1_case
project_id=$(sed -n 's/^project_id[ ]*=[ ]*"\([A-Za-z0-9._-]*\)".*/\1/p' "$repo/supabase/config.toml" | head -n 1)
container=supabase_db_$project_id
[ -n "$project_id" ] || { echo "install guard: project_id not found" >&2; exit 2; }
[ "${INSTALL_GUARD_DB_CONTAINER:-$container}" = "$container" ] ||
  { echo "install guard: refusing to use a container other than $container" >&2; exit 2; }

# psql inside the container. pg: as postgres in database $1. pga: as the
# platform admin, on template1 (to create and drop databases).
pg() {
  local db=$1
  shift
  docker exec -i "$container" psql -U postgres -d "$db" -X -q -A -t -v ON_ERROR_STOP=1 "$@"
}
pga() {
  docker exec -i "$container" psql -U supabase_admin -d template1 -X -q -A -t -v ON_ERROR_STOP=1 "$@"
}

planned=0
passed=0
failed=0
ok() {
  planned=$((planned + 1))
  passed=$((passed + 1))
  echo "ok $planned - $1"
}
not_ok() {
  planned=$((planned + 1))
  failed=$((failed + 1))
  echo "not ok $planned - $1"
  [ -z "${2:-}" ] || echo "# $2"
}

cleanup() {
  pga -c "drop database if exists $case_db with (force)" >/dev/null 2>&1 || true
  if [ "${INSTALL_GUARD_KEEP_TEMPLATE:-0}" != 1 ]; then
    pga -c "drop database if exists $template with (force)" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# The three lists, read from the migration itself.
# ---------------------------------------------------------------------------
list_of() {
  awk -v name="$1" -v q="'" '
    index($0, "v_" name " text[] := array[") { on = 1; next }
    on && $0 ~ /^[ \t]*\];/ { on = 0 }
    on {
      line = $0
      sub(/--.*$/, "", line)
      while (match(line, q "[a-z_]+\\.[a-z_]+" q)) {
        print substr(line, RSTART + 1, RLENGTH - 2)
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "$mig"
}
refused=$(list_of refused)
conditional=$(list_of conditional)
allowed=$(list_of allowed)
optional=$(list_of optional_allowed)
later_mig=20261216090000_pos_sync_period.sql

# ---------------------------------------------------------------------------
# The template: the state exactly before this migration.
# ---------------------------------------------------------------------------
want_versions=$(ls "$mig_dir" | sed -n 's/^\([0-9]*\)_.*\.sql$/\1/p' | awk -v v="$this_version" '$1 < v' | sort | tr '\n' ' ')
last_lower=${want_versions% }
last_lower=${last_lower##* }

template_versions() {
  pg "$template" -c "select string_agg(version, ' ' order by version) || ' ' from supabase_migrations.schema_migrations" 2>/dev/null || true
}

build_template() {
  echo "# building $template with supabase db reset --version $last_lower"
  (cd "$repo" && pnpm exec supabase --yes db reset --version "$last_lower" >/dev/null 2>&1) ||
    { echo "install guard: supabase db reset --version failed" >&2; exit 2; }
  pga -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = 'postgres' and pid <> pg_backend_pid()" >/dev/null
  pga -c "drop database if exists $template with (force)" -c "create database $template template postgres owner postgres" >/dev/null
  REBUILT=1
}

REBUILT=0
if [ "$(template_versions)" != "$want_versions" ]; then
  build_template
  [ "$(template_versions)" = "$want_versions" ] ||
    { echo "install guard: the template does not hold exactly the migrations below $this_version" >&2; exit 2; }
fi
if [ "$(pg "$template" -c "select count(*) from pg_tables where tablename = 'replay_checkpoints'")" != 0 ]; then
  echo "install guard: the template already holds this migration" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# Helpers for the cases.
# ---------------------------------------------------------------------------
new_case() {
  pga -c "drop database if exists $case_db with (force)" -c "create database $case_db template $template owner postgres" >/dev/null
}

fingerprint() {
  docker exec "$container" pg_dump -U postgres -d "$case_db" --schema-only --no-owner | grep -Ev '^[\\](un)?restrict ' | sha256sum | cut -d ' ' -f 1
}

install_out=$(mktemp)
run_install() {
  pg "$case_db" -f - <"$mig" >"$install_out" 2>&1
}

expect_installed() {
  local label=$1 ready problems
  if ! run_install; then
    not_ok "$label" "the install was refused: $(grep -m 1 'ERROR' "$install_out")"
    return
  fi
  ready=$(pg "$case_db" -c "select app.accounting_scaling_ready()")
  problems=$(pg "$case_db" -c "select count(*) from app.audit_accounting_state()")
  if [ "$ready" = t ] && [ "$problems" = 0 ]; then
    ok "$label"
  else
    not_ok "$label" "ready=$ready audit problems=$problems"
  fi
}

# expect_refused <label> <text the error must hold>
expect_refused() {
  local label=$1 needle=$2 before after
  before=$(fingerprint)
  if run_install; then
    not_ok "$label" "the install succeeded but must be refused"
    return
  fi
  if ! grep -Fq -- "$needle" "$install_out" || ! grep -Fq 'install guard:' "$install_out"; then
    not_ok "$label" "the error does not name '$needle': $(grep -m 1 'ERROR' "$install_out")"
    return
  fi
  after=$(fingerprint)
  if [ "$before" != "$after" ]; then
    not_ok "$label" "the refused install changed the schema"
    return
  fi
  if [ "$(pg "$case_db" -c "select count(*) from pg_tables where schemaname = 'app' and tablename = 'replay_checkpoints'")" != 0 ]; then
    not_ok "$label" "a table of the migration exists after the refusal"
    return
  fi
  ok "$label"
}

# One row in table $1, whatever its columns: foreign keys and triggers are off
# (replica role), checks are dropped, every NOT NULL column without a default
# gets a value of its type.
insert_row() {
  pg "$case_db" -v tbl="$1" -f - <<'SQL'
set session_replication_role = replica;
select format('alter table %s drop constraint %I', conrelid::regclass, conname)
  from pg_constraint where conrelid = :'tbl'::regclass and contype = 'c' \gexec
select case
  when count(*) = 0 then format('insert into %s default values', :'tbl'::regclass)
  else format('insert into %s (%s) values (%s)', :'tbl'::regclass,
    string_agg(quote_ident(a.attname), ', ' order by a.attnum),
    string_agg(case
      when t.typtype = 'e' then format('%L::%s', (select e.enumlabel from pg_enum e where e.enumtypid = t.oid order by e.enumsortorder limit 1), format_type(a.atttypid, a.atttypmod))
      when t.typcategory = 'A' then format('%L::%s', '{}', format_type(a.atttypid, a.atttypmod))
      when t.typname = 'uuid' then 'gen_random_uuid()'
      when t.typname in ('json', 'jsonb') then format('%L::%s', '{}', t.typname)
      when t.typcategory = 'N' then format('1::%s', format_type(a.atttypid, a.atttypmod))
      when t.typcategory = 'S' then format('%L::%s', 'x', format_type(a.atttypid, a.atttypmod))
      when t.typcategory = 'B' then 'false'
      when t.typcategory = 'D' then format('now()::%s', format_type(a.atttypid, a.atttypmod))
      else 'null' end, ', ' order by a.attnum))
  end
  from pg_attribute a join pg_type t on t.oid = a.atttypid
 where a.attrelid = :'tbl'::regclass and a.attnum > 0 and not a.attisdropped
   and a.attnotnull and not a.atthasdef and a.attidentity = '' and a.attgenerated = '' \gexec
SQL
}

# ---------------------------------------------------------------------------
# 0. The lists against the catalog of the template.
# ---------------------------------------------------------------------------
listed=$(printf '%s\n%s\n%s\n' "$refused" "$conditional" "$allowed" | sed '/^$/d' | sort)
in_catalog=$(pg "$template" -c "select schemaname || '.' || tablename from pg_tables where schemaname in ('app', 'ledger_scratch') order by 1" | sort)
dups=$(printf '%s\n' "$listed" | uniq -d)
if [ -z "$dups" ]; then ok "no table is on two lists"; else not_ok "no table is on two lists" "twice: $dups"; fi
missing=$(comm -13 <(printf '%s\n' "$listed") <(printf '%s\n' "$in_catalog") | tr '\n' ' ')
if [ -z "$missing" ]; then ok "every table that exists before the migration is on a list"; else not_ok "every table that exists before the migration is on a list" "on no list: $missing"; fi
stale=$(comm -23 <(printf '%s\n' "$listed") <(printf '%s\n' "$in_catalog") | tr '\n' ' ')
if [ -z "$stale" ]; then ok "every listed table exists before the migration"; else not_ok "every listed table exists before the migration" "not in the catalog: $stale"; fi

# The names that the pgTAP file classifies under category $1. The file is
# formatted by prettier, so an entry spans lines: ( 'schema.table', 'category', ...
tap_names() {
  tr '\n' ' ' <"$tap" |
    grep -o "( *'[a-z_]*\.[a-z_]*', *'$1'" |
    sed "s/^( *'\([a-z_]*\.[a-z_]*\)'.*/\1/" | sort
}
# The pgTAP catalog test (install_guard_8f.test.sql) keeps its own copy of the
# classification for the tables of the finished database. Its three "pre_"
# categories must be the lists of the migration.
tap=$here/install_guard_8f.test.sql
for pair in "pre_refused:$refused" "pre_conditional:$conditional" "pre_allowed:$allowed"; do
  cat=${pair%%:*}
  mine=$(printf '%s\n' "${pair#*:}" | sed '/^$/d' | sort)
  theirs=$(tap_names "$cat")
  if [ "$mine" = "$theirs" ]; then
    ok "the pgTAP classification of $cat is the migration list"
  else
    not_ok "the pgTAP classification of $cat is the migration list" "differs: $(comm -3 <(printf '%s\n' "$mine") <(printf '%s\n' "$theirs") | tr '\n\t' '  ')"
  fi
done

# The optional list holds the tables of the later migration, no more and no
# fewer, and the pgTAP catalog calls them "created_after".
later_tables=$(sed -n 's/^create table \(app\.[a-z_]*\) (.*/\1/p' "$mig_dir/$later_mig" | sort)
mine=$(printf '%s\n' "$optional" | sed '/^$/d' | sort)
theirs=$(tap_names created_after_20261108090000)
if [ -n "$mine" ] && [ "$mine" = "$later_tables" ]; then
  ok "the optional list is the set of tables that $later_mig creates"
else
  not_ok "the optional list is the set of tables that $later_mig creates" "optional: $(printf '%s' "$mine" | tr '\n' ' ') later: $(printf '%s' "$later_tables" | tr '\n' ' ')"
fi
if [ "$mine" = "$theirs" ]; then
  ok "the pgTAP classification of created_after is the optional list"
else
  not_ok "the pgTAP classification of created_after is the optional list" "differs: $(comm -3 <(printf '%s\n' "$mine") <(printf '%s\n' "$theirs") | tr '\n\t' '  ')"
fi
if printf '%s\n' "$optional" | sed '/^$/d' | grep -Fxq -f <(printf '%s\n' "$listed"); then
  not_ok "no optional table is also on a required list" "overlap"
else
  ok "no optional table is also on a required list"
fi

n_refused=$(printf '%s\n' "$refused" | sed '/^$/d' | wc -l | tr -d ' ')
if [ "$n_refused" -ge 6 ]; then ok "the refused list holds $n_refused tables"; else not_ok "the refused list holds at least 6 tables" "$n_refused"; fi

# ---------------------------------------------------------------------------
# 1. A table on no list is refused by name (catalog drift stops the install).
# ---------------------------------------------------------------------------
new_case
pg "$case_db" -c "create table app.f1_unlisted_probe (id int)"
expect_refused "a table on no list stops the install, with its name" "app.f1_unlisted_probe"
new_case
pg "$case_db" -c "create table ledger_scratch.f1_unlisted_probe (id int)"
expect_refused "a scratch table on no list stops the install, with its name" "ledger_scratch.f1_unlisted_probe"

# ---------------------------------------------------------------------------
# 2. Empty ledger installs, and so does a fresh project that holds what the
#    owner legitimately has before activation.
# ---------------------------------------------------------------------------
new_case
expect_installed "an empty ledger installs"

new_case
pg "$case_db" -f - >/dev/null <<'SQL'
insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, confirmation_token, recovery_token, email_change_token_new, email_change)
values ('00000000-0000-0000-0000-000000000000', 'a8f00000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'owner-f1@theshark.test', '', now(), '', '', '', '');
insert into app.owner (user_id) values ('a8f00000-0000-4000-8000-000000000001');
select set_config('request.jwt.claims', '{"sub":"a8f00000-0000-4000-8000-000000000001","role":"authenticated"}', false) \gset
insert into app.stock_items (id, name, kind, base_unit, count_frequency) values
  ('a8f00000-0000-4000-8000-0000000000a1', 'f1 fish', 'seafood', 'kg', 'daily'),
  ('a8f00000-0000-4000-8000-0000000000a2', 'f1 rice', 'ingredient', 'kg', 'weekly');
select app.set_item_opening_price('a8f00000-0000-4000-8000-0000000000b1', 'a8f00000-0000-4000-8000-0000000000a1', 55.5, null, null, 'kg|seafood||');
select app.set_item_loss('a8f00000-0000-4000-8000-0000000000b2', 'a8f00000-0000-4000-8000-0000000000a1', 0.05, '2026-01-01 00:00:00+00', null, md5('kg|seafood||'), 'f1');
select app.create_recipe('a8f00000-0000-4000-8000-0000000000b3', 'f1 dish', 'dish');
select app.set_recipe_version('a8f00000-0000-4000-8000-0000000000b4', (select id from app.recipes where name = 'f1 dish'), null, null, null, null,
  '[{"stock_item_id":"a8f00000-0000-4000-8000-0000000000a2","quantity":0.2,"unit":"kg"}]'::jsonb, null, md5('dish|'));
select app.set_pos_base_mapping('a8f00000-0000-4000-8000-0000000000b5', 'pos-f1', '["none"]'::jsonb, '2026-01-01 00:00:00+00', null,
  jsonb_build_object('stock_item_id', 'a8f00000-0000-4000-8000-0000000000a1', 'quantity_per_basis', 90, 'unit', 'g'),
  app.pos_base_schedule('pos-f1', '["none"]'::jsonb) ->> 'token', 'f1');
select app.add_expense_entry(
  (select id from app.expense_categories where kind = 'fixed_monthly' order by name limit 1), 100, '2026-10-01', null, null, false, 'f1 expense', null, null,
  null, 'a8f00000-0000-4000-8000-0000000000b6');
select app.start_pos_sync_run('recent') as run \gset
select app.ingest_pos_batch(:run,
  '[{"id":"f1-shift","opened_at":"2026-10-01T08:00:00Z","closed_at":"2026-10-01T20:00:00Z","is_active":false,"pos_update_time":"2026-10-01T20:00:00Z","transactions":[]}]'::jsonb,
  '[{"id":"f1-order","shift_id":"f1-shift","status":"complete","ordered_at":"2026-10-01T12:00:00Z","subtotal":"10","discount":"0","tax":"0","service_tax":"0","delivery_fee":"0","total":"10","pos_update_time":"2026-10-01T12:05:00Z","content_hash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","lines":[{"line_id":"l1","item_id":"pos-f1","item_name":"x","quantity":1,"unit_price":10}]}]'::jsonb,
  '{"shift_ids":["f1-shift"]}'::jsonb);
select app.finish_pos_sync_run(:run, 'ok', null, null);
SQL
legit_rows=$(pg "$case_db" -c "select (select count(*) from app.stock_items) || ',' || (select count(*) from app.recipe_versions) || ',' || (select count(*) from app.pos_map_versions) || ',' || (select count(*) from app.pos_orders) || ',' || (select count(*) from app.accounting_work_events where processed_at is null and work_generation is null) || ',' || (select count(*) from app.accounting_rederive_spans) || ',' || (select count(*) from app.owner)")
if [ "$legit_rows" = "2,1,1,1,1,3,1" ]; then
  ok "the fixture holds the owner, items, a price, a loss, a recipe, a mapping, a POS order, its work event and three trigger spans"
else
  not_ok "the fixture holds the legitimate pre-activation data" "got $legit_rows"
fi
# A zero balance row is allowed (an item that was given a balance row and
# never moved).
pg "$case_db" -c "set session_replication_role = replica; insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, last_occurred_at, has_uncovered_deficit) values ('a8f00000-0000-4000-8000-0000000000a2', 0, 0, 0, null, false)"
expect_installed "catalog, price, loss, recipe, mapping, expense, POS order with its unclaimed work event, trigger spans and a zero balance install"

# A project that already applied the later migration holds its three tables
# (and the objects it replaced). They are optional: accepted when present.
new_case
if ! pg "$case_db" -f - <"$mig_dir/$later_mig" >"$install_out" 2>&1; then
  not_ok "the later migration $later_mig applies before this one" "$(grep -m 1 ERROR "$install_out")"
else
  held=$(pg "$case_db" -c "select count(*) from pg_tables where schemaname = 'app' and tablename in ('pos_sync_clock', 'pos_sync_complete_runs', 'pos_sync_settled_shifts')")
  if [ "$held" = 3 ]; then ok "the later migration holds its three tables before this one installs"; else not_ok "the later migration holds its three tables before this one installs" "got $held"; fi
  expect_installed "an empty ledger installs on top of the later migration (its three tables are optional)"
fi
new_case
pg "$case_db" -f - >/dev/null <"$mig_dir/$later_mig"
insert_row app.purchases
expect_refused "a refused table still refuses when the later migration is applied" "table app.purchases holds rows"

# ---------------------------------------------------------------------------
# 3. Conditional tables: the nonzero or started shape is refused.
# ---------------------------------------------------------------------------
balance_case() {
  local label=$1 values=$2 needle=$3
  new_case
  pg "$case_db" -c "set session_replication_role = replica; insert into app.item_balances (item_id, on_hand_qty, on_hand_value, avg_cost, last_occurred_at, has_uncovered_deficit) values ('a8f00000-0000-4000-8000-0000000000a2', $values)"
  expect_refused "$label" "$needle"
}
balance_case "a nonzero quantity is refused" "1, 0, 0, null, false" "app.item_balances"
balance_case "a nonzero value is refused" "0, 5, 0, null, false" "app.item_balances"
balance_case "a recorded deficit flag is refused" "0, 0, 0, null, true" "app.item_balances"
balance_case "a recorded average cost is refused" "0, 0, 5, null, false" "app.item_balances"
balance_case "a recorded movement time is refused" "0, 0, 0, now(), false" "app.item_balances"

span_case() {
  local label=$1 change=$2
  new_case
  insert_row app.accounting_rederive_spans
  pg "$case_db" -c "set session_replication_role = replica; update app.accounting_rederive_spans set $change"
  expect_refused "$label" "app.accounting_rederive_spans"
}
span_case "a completed span is refused" "completed_at = now()"
span_case "a span that enqueued orders is refused" "orders_enqueued = 1"
span_case "a span with a cursor is refused" "cursor_ordered_at = now(), cursor_order_id = 'o'"

event_case() {
  local label=$1 change=$2
  new_case
  insert_row app.accounting_work_events
  # The row is a POS input event first, so that only $change makes it refused.
  pg "$case_db" -c "set session_replication_role = replica; update app.accounting_work_events set cause = 'pos_input'; update app.accounting_work_events set $change"
  expect_refused "$label" "app.accounting_work_events"
}
event_case "a processed work event is refused" "processed_at = now()"
event_case "a claimed work event is refused" "work_generation = 1"
event_case "a span work event is refused" "span_id = 1"
event_case "a work event of another cause is refused" "cause = 'decision'"

# ---------------------------------------------------------------------------
# 4. Every refused table: one row in that table alone is refused, and the
#    refusal names it and changes nothing.
# ---------------------------------------------------------------------------
for tbl in $refused; do
  new_case
  if ! insert_row "$tbl" 2>"$install_out"; then
    not_ok "one row in $tbl is refused" "the test could not insert the row: $(grep -m 1 ERROR "$install_out")"
    continue
  fi
  expect_refused "one row in $tbl is refused, by name, and the schema is unchanged" "table $tbl holds rows"
done

# ---------------------------------------------------------------------------
# 5. A real writer leaves old state: an opening stock written through the
#    real RPC is refused.
# ---------------------------------------------------------------------------
new_case
pg "$case_db" -f - >/dev/null <<'SQL'
insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, confirmation_token, recovery_token, email_change_token_new, email_change)
values ('00000000-0000-0000-0000-000000000000', 'a8f00000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'owner-f1@theshark.test', '', now(), '', '', '', '');
insert into app.owner (user_id) values ('a8f00000-0000-4000-8000-000000000001');
select set_config('request.jwt.claims', '{"sub":"a8f00000-0000-4000-8000-000000000001","role":"authenticated"}', false) \gset
insert into app.stock_items (id, name, kind, base_unit, count_frequency) values
  ('a8f00000-0000-4000-8000-0000000000a1', 'f1 fish', 'seafood', 'kg', 'daily');
select app.record_opening_stock(
  date_trunc('day', now()) - interval '3 days',
  jsonb_build_array(jsonb_build_object('item_id', 'a8f00000-0000-4000-8000-0000000000a1', 'quantity', '4', 'unit', 'kg',
    'unit_cost', '10', 'expected_base_unit', 'kg', 'expected_factor', '1')),
  'a8f00000-0000-4000-8000-0000000000c1');
SQL
expect_refused "a real opening stock is refused" "holds rows"
if grep -Fq 'app.stock_movements' "$install_out"; then ok "the refusal of a real opening stock names the ledger"; else not_ok "the refusal of a real opening stock names the ledger" "$(grep -m 1 ERROR "$install_out")"; fi

# ---------------------------------------------------------------------------
echo "1..$planned"
echo "# passed $passed, failed $failed"
if [ "$REBUILT" = 1 ]; then
  echo "# the main database was reset to the state before $this_version: run pnpm db:reset"
fi
[ "$failed" -eq 0 ]
