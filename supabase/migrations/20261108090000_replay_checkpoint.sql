-- Checkpoint resume, the closed-period cause, and the accounting queue.
--
-- The enum value closed_period was committed in
-- 20261108085000_closed_period_kind.sql. This file replaces the latest body
-- of each function it changes. The last statement makes
-- app.accounting_scaling_ready() return true.
--
-- Install lock order, held for this whole transaction: the ledger advisory
-- lock, then an exclusive lock on pos_sync_runs, then a share lock on
-- pos_shifts. The queue-stats lock is taken after that table exists and
-- before the producer functions are replaced.
-- The local migrator applies each statement on its own, so this file opens
-- the transaction that holds the install locks until the last statement.
begin;

select
  pg_catalog.pg_advisory_xact_lock (7342750000000000001::bigint);

lock table app.pos_sync_runs in exclusive mode;

lock table app.pos_shifts in share mode;

-- ============================================================================
-- Closed-period columns. A cover pair is both null or both set. Quantity 0
-- is a value-only row. Other movement kinds keep the old shape.
-- ============================================================================
alter table app.stock_movements
add column closed_bucket text null,
add column closed_cause_id uuid null,
add column closed_economic_kind text null,
add column cover_inflow_movement_id bigint null references app.stock_movements (id) on delete restrict,
add column cover_deficit_movement_id bigint null references app.stock_movements (id) on delete restrict;

alter table app.stock_movements
drop constraint stock_movements_cost_adj_chk;

alter table app.stock_movements
add constraint stock_movements_cost_adj_chk check (
  (
    movement_type = 'cost_adjustment'::app.movement_type
    and quantity = 0
    and adjusts_movement_id is not null
    and closed_bucket is null
    and closed_cause_id is null
    and closed_economic_kind is null
    and cover_inflow_movement_id is null
    and cover_deficit_movement_id is null
  )
  or (
    movement_type = 'closed_period'::app.movement_type
    and adjusts_movement_id is null
    and reverses_movement_id is null
    and closed_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
    and closed_cause_id is not null
    and (
      (
        cover_inflow_movement_id is null
        and cover_deficit_movement_id is null
      )
      or (
        cover_inflow_movement_id is not null
        and cover_deficit_movement_id is not null
      )
    )
  )
  or (
    movement_type <> 'cost_adjustment'::app.movement_type
    and movement_type <> 'closed_period'::app.movement_type
    and quantity <> 0
    and adjusts_movement_id is null
    and closed_bucket is null
    and closed_cause_id is null
    and closed_economic_kind is null
    and cover_inflow_movement_id is null
    and cover_deficit_movement_id is null
  )
);

comment on column app.stock_movements.closed_bucket is 'Profit or transfer bucket of a closed_period row: inventory, cogs, waste, count, or sort_transfer. Null on every other movement kind.';

comment on column app.stock_movements.closed_cause_id is 'The one closed-period cause these rows belong to. Null on every other movement kind.';

comment on column app.stock_movements.closed_economic_kind is 'Economic kind used by the replay average rule for a closed receipt (purchase, opening, sort_in). The stored movement_type stays closed_period.';

comment on column app.stock_movements.cover_inflow_movement_id is 'With cover_deficit_movement_id, this closed_period row is the ledger carrier of one cover. The walker applies that value through the cover loop, not as a fixed closed row.';

alter table ledger_scratch.recompute_effect
add column opened_deficit_qty numeric(20, 6) null,
add column opened_deficit_value numeric(14, 2) null;

alter table ledger_scratch.recompute_def
add column dirty boolean not null default false;

create index recompute_def_open_fifo_idx on ledger_scratch.recompute_def (
  item_id,
  occurred_at,
  ord_class,
  event_position,
  piece_position,
  movement_id
)
where
  qty_uncovered > 0;

create index stock_movements_item_id_idx on app.stock_movements (item_id, id);

create index stock_movements_item_ca_id_idx on app.stock_movements (item_id, id)
where
  movement_type = 'cost_adjustment'::app.movement_type;

create index stock_movements_adjusts_ca_idx on app.stock_movements (adjusts_movement_id, id)
where
  adjusts_movement_id is not null
  and movement_type = 'cost_adjustment'::app.movement_type;

create index stock_movements_sort_edge_idx on app.stock_movements (item_id, batch_id)
where
  movement_type in (
    'sort_out'::app.movement_type,
    'sort_in'::app.movement_type,
    'sort_loss'::app.movement_type
  )
  and batch_id is not null;

-- Range scans of one item's sort rows after a certified cut. A batch_id
-- null check is redundant and can disappear before partial index matching.
create index stock_movements_sort_time_idx on app.stock_movements (item_id, occurred_at, id)
where
  movement_type in (
    'sort_out'::app.movement_type,
    'sort_in'::app.movement_type,
    'sort_loss'::app.movement_type
  );

create index stock_movements_cover_pair_idx on app.stock_movements (
  cover_inflow_movement_id,
  cover_deficit_movement_id
)
where
  cover_inflow_movement_id is not null;

create index stock_movements_cover_deficit_idx on app.stock_movements (
  cover_deficit_movement_id,
  cover_inflow_movement_id
)
where
  cover_deficit_movement_id is not null;

create index stock_movements_opening_idx on app.stock_movements (item_id, occurred_at)
where
  movement_type = 'opening'::app.movement_type;

create index stock_movements_item_reversal_time_idx on app.stock_movements (item_id, occurred_at, id)
where
  reverses_movement_id is not null;

create index stock_movements_item_reversal_id_idx on app.stock_movements (item_id, id)
where
  reverses_movement_id is not null;

alter table app.period_revisions
drop constraint period_revisions_bucket_check;

alter table app.period_revisions
add constraint period_revisions_bucket_check check (
  bucket in (
    'cogs',
    'waste',
    'count',
    'sort_transfer',
    'inventory'
  )
);

alter table app.stock_count_lines
drop constraint stock_count_lines_movement_chk;

alter table app.stock_count_lines
add constraint stock_count_lines_movement_chk check (
  (
    delta_qty = 0
    and movement_id is null
    and delta_value = 0
  )
  or delta_qty <> 0
);

comment on table app.stock_count_lines is 'Append-only lines of a stock count, in payload order. delta_qty is actual minus expected. movement_id is null when the delta is zero, and when a pre-window observation posts its variance as a closed_period row instead of a count_adjustment.';

create index stock_count_lines_movement_id_idx on app.stock_count_lines (movement_id)
where
  movement_id is not null;

alter table app.stock_count_anchors
add column economic boolean not null default true;

create index stock_count_anchors_item_econ_at_idx on app.stock_count_anchors (item_id, counted_at, count_id, line_no)
where
  economic;

-- Scoped index-only anchor helpers so empty-table relpages=0 stats after
-- autovacuum cannot cache a Seq Scan plan on stock_count_anchors.
create function app.replay_anchor_count (
  p_item_id uuid,
  p_after_at timestamptz,
  p_upto_at timestamptz,
  p_before_at timestamptz
) returns bigint language plpgsql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_cnt bigint;
begin
  if p_upto_at is not null then
    select count(*) into v_cnt
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
      and anchor.economic
      and anchor.counted_at <= p_upto_at;
  elsif p_after_at is not null then
    select count(*) into v_cnt
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
      and anchor.economic
      and anchor.counted_at > p_after_at
      and (p_before_at is null or anchor.counted_at < p_before_at);
  else
    select count(*) into v_cnt
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
      and anchor.economic
      and (p_before_at is null or anchor.counted_at < p_before_at);
  end if;
  return coalesce(v_cnt, 0);
end;
$$;

create function app.replay_anchor_bound_at (
  p_item_id uuid,
  p_after_at timestamptz,
  p_economic_only boolean
) returns timestamptz language plpgsql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_at timestamptz;
begin
  if p_after_at is not null then
    select anchor.counted_at into v_at
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
      and anchor.economic
      and anchor.counted_at > p_after_at
    order by anchor.item_id asc, anchor.counted_at asc
    limit 1;
  elsif p_economic_only then
    select anchor.counted_at into v_at
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
      and anchor.economic
    order by anchor.item_id desc, anchor.counted_at desc
    limit 1;
  else
    select anchor.counted_at into v_at
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
    order by anchor.item_id desc, anchor.counted_at desc
    limit 1;
  end if;
  return v_at;
end;
$$;

revoke all on function app.replay_anchor_count (uuid, timestamptz, timestamptz, timestamptz),
app.replay_anchor_bound_at (uuid, timestamptz, boolean)
from
  public,
  anon,
  authenticated,
  service_role;

comment on column app.stock_count_anchors.economic is 'True when replay applies this observation as an on-hand reset. False for a pre-window observation kept for coverage only. Persisted at insert so an aged-out in-window zero-delta count stays economic.';

create or replace function app.trg_stock_count_lines_anchor () returns trigger language plpgsql security definer
set
  search_path = '' as $$
declare
  v_at timestamptz;
  v_shift text;
  v_economic boolean;
begin
  select
    counted.counted_at
  into v_at
  from
    app.stock_counts counted
  where
    counted.id = new.count_id;

  if not found or v_at is null then
    raise exception 'count anchor is missing its count'
      using errcode = '23503';
  end if;

  if new.movement_id is not null then
    select
      sm.shift_id
    into v_shift
    from
      app.stock_movements sm
    where
      sm.id = new.movement_id;
  end if;

  if v_shift is null then
    v_shift := app.resolve_shift_id (v_at);
  end if;

  v_economic := v_at >= app.restatement_window_start ();

  if new.delta_qty <> 0
  and new.movement_id is null
  and v_economic is true then
    raise exception 'count line delta requires a movement'
      using errcode = '23514';
  end if;

  insert into
    app.stock_count_anchors (
      count_id,
      line_no,
      item_id,
      counted_at,
      actual_qty,
      base_unit,
      shift_id,
      economic
    )
  values
    (
      new.count_id,
      new.line_no,
      new.item_id,
      v_at,
      new.counted_qty,
      new.expected_base_unit,
      v_shift,
      v_economic
    );

  if new.movement_id is not null then
    insert into
      app.stock_count_postings (movement_id, count_id, line_no, posting_role)
    values
      (new.movement_id, new.count_id, new.line_no, 'original');
  end if;

  return new;
end;
$$;

comment on function app.trg_stock_count_lines_anchor () is 'Copies a new count line into stock_count_anchors and, when the line posted a movement, into stock_count_postings. economic is false when counted_at is before the restatement window so replay keeps the observation for coverage only. An in-window nonzero delta with a null movement_id raises 23514 count line delta requires a movement. The shift is the movement shift or resolve_shift_id(counted_at) at insert.';

-- ============================================================================
-- Checkpoints. One usable cut per item. Invalidation is append-only.
-- Anchor identity is the count of anchors at or before the cut, plus the
-- anchors applied on this walk. A new anchor in the prefix changes the count,
-- so the cut is not resumed. Copying every historical anchor key on every
-- publish would walk the prefix the checkpoint exists to avoid.
-- ============================================================================
create table app.replay_checkpoints (
  id bigint generated always as identity primary key,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  cut_occurred_at timestamptz not null,
  max_movement_id bigint not null references app.stock_movements (id) on delete restrict,
  on_hand_qty numeric(20, 6) not null,
  on_hand_value numeric(14, 2) not null,
  avg_cost numeric(20, 6) not null,
  cost_known boolean not null,
  has_uncovered_deficit boolean not null,
  anchor_count bigint not null,
  digest text not null,
  published_at timestamptz not null default pg_catalog.clock_timestamp (),
  constraint replay_checkpoints_finite_chk check (
    pg_catalog.isfinite (cut_occurred_at)
    and on_hand_qty <> 'NaN'::numeric
    and on_hand_value <> 'NaN'::numeric
    and avg_cost <> 'NaN'::numeric
    and avg_cost >= 0
  )
);

comment on table app.replay_checkpoints is 'A resume point for one item. The prefix is every live movement at or before cut_occurred_at with id at most max_movement_id, and every anchor counted at or before the cut. Usable only while no invalidation row exists.';

create index replay_checkpoints_item_cut_idx on app.replay_checkpoints (item_id, cut_occurred_at desc, id desc);

create table app.replay_checkpoint_deficits (
  checkpoint_id bigint not null references app.replay_checkpoints (id) on delete restrict,
  movement_id bigint not null references app.stock_movements (id) on delete restrict,
  item_id uuid not null,
  qty_uncovered numeric(20, 6) not null,
  value_uncovered numeric(14, 2) not null,
  provisional_unit_cost numeric(20, 6) not null,
  occurred_at timestamptz not null,
  ord_class integer not null,
  event_position bigint not null,
  piece_position integer not null,
  primary key (checkpoint_id, movement_id)
);

comment on table app.replay_checkpoint_deficits is 'Deficits still open at the cut. A resume restores these rows before the walk. A fully covered deficit is not stored, so completed settlements do not grow the restore set.';

create index replay_checkpoint_deficits_item_idx on app.replay_checkpoint_deficits (item_id, checkpoint_id);

create table app.replay_checkpoint_anchors (
  checkpoint_id bigint not null references app.replay_checkpoints (id) on delete restrict,
  count_id uuid not null,
  line_no integer not null,
  primary key (checkpoint_id, count_id, line_no)
);

comment on table app.replay_checkpoint_anchors is 'Anchors applied on the walk that published the cut. The prefix set is checked by anchor_count, not by copying every older key.';

create table app.replay_checkpoint_invalidations (
  checkpoint_id bigint primary key references app.replay_checkpoints (id) on delete restrict,
  reason text not null,
  invalidated_at timestamptz not null default pg_catalog.clock_timestamp ()
);

comment on table app.replay_checkpoint_invalidations is 'Append-only. A checkpoint with a row here is not a resume point. Publishing a later cut the same Cairo day supersedes the earlier one. A closed cause invalidates cuts at or after the change. An in-window cost adjustment invalidates cuts at or after the deficit.';

create trigger trg_replay_checkpoint_invalidations_no_update
before update or delete on app.replay_checkpoint_invalidations for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_replay_checkpoint_invalidations_no_truncate
before truncate on app.replay_checkpoint_invalidations for each statement
execute function app.prevent_append_only_mutation ();

-- Written only while the privileged replay probe is active. Production replays do not explain themselves.
create table app.replay_read_probe (
  id bigint generated always as identity primary key,
  captured_at timestamptz not null default pg_catalog.clock_timestamp (),
  time_arm_rows bigint not null,
  id_arm_rows bigint not null,
  deficit_rows bigint not null,
  time_arm_plan text not null,
  id_arm_plan text not null,
  deficit_plan text not null,
  time_arm_index boolean not null,
  id_arm_index boolean not null,
  deficit_index boolean not null,
  prefix_rows bigint not null default 0,
  deficit_buffers bigint not null default 0,
  replay_ms numeric(14, 3) not null default 0,
  resume_detail jsonb not null default '[]'::jsonb,
  replace_plan text not null default '',
  balance_plan text not null default '',
  balance_buffers bigint not null default 0,
  component_plan text not null default '',
  is_confirming boolean not null default true,
  override_mode text not null default 'none' check (
    override_mode in ('none', 'forced_full', 'forced_cut')
  ),
  selected_cuts jsonb not null default '[]'::jsonb,
  processed_pieces jsonb not null default '[]'::jsonb
);

comment on table app.replay_read_probe is 'One probed replay. Suffix plans are EXPLAIN text. The deficit plan and buffers are the restore insert that just ran. prefix_rows counts frozen history loaded into the walk, including every row of an item that did not resume. resume_detail is the cut and the rows loaded for each item. replace_plan is the collection of recomputed movement ids plus the delete of those deficits. balance_plan is the resumed quantity and value check, which adds the checkpoint prefix to the suffix instead of reading the whole item. component_plan is skipped when there is no pending boundary, otherwise the indexed sort-edge expansion. is_confirming, override_mode, selected_cuts, and processed_pieces record the confirming flag, active fixture cut override mode, exact selected cut per item, and pieces processed by the confirming walk.';

alter table app.replay_read_probe enable row level security;

revoke all on app.replay_read_probe
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Closed-period sources and the contribution already posted for a source.
-- ============================================================================
create table app.closed_period_sources (
  movement_id bigint primary key references app.stock_movements (id) on delete restrict,
  closed_cause_id uuid not null,
  source_kind text not null,
  source_id text not null,
  waste_chain_id uuid null,
  reason_code text null,
  report_class text null,
  unwinds_movement_id bigint null references app.stock_movements (id) on delete restrict
);

comment on table app.closed_period_sources is 'Where a closed_period row came from. Waste rows are not inserted into waste_line_movements. waste_chain_id is the predecessor root so two corrections of one document stay together.';

create index closed_period_sources_cause_idx on app.closed_period_sources (closed_cause_id);

create index closed_period_sources_source_idx on app.closed_period_sources (source_kind, source_id, movement_id);

create index closed_period_sources_unwinds_idx on app.closed_period_sources (unwinds_movement_id)
where
  unwinds_movement_id is not null;

create table app.recognized_contribution (
  source_kind text not null,
  source_id text not null,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  bucket text not null,
  quantity numeric(20, 6) not null default 0,
  amount numeric(14, 2) not null,
  primary key (source_kind, source_id, item_id, bucket),
  constraint recognized_contribution_finite_chk check (
    quantity <> 'NaN'::numeric
    and amount <> 'NaN'::numeric
  )
);

comment on table app.recognized_contribution is 'Quantity and value already posted for one source, item, and bucket. The next posting of that source writes required minus this contribution.';

-- ============================================================================
-- Queue. One row per order. eligible_count is maintained per order, not by
-- scanning every open event.
-- ============================================================================
create table app.accounting_queue_stats (
  id smallint primary key default 1 check (id = 1),
  eligible_count bigint not null check (eligible_count >= 0)
);

comment on table app.accounting_queue_stats is 'Singleton. eligible_count is the number of orders the worker may claim. It changes when one order becomes eligible or stops being eligible.';

insert into
  app.accounting_queue_stats (id, eligible_count)
values
  (1, 0);

create table app.accounting_work_queue (
  order_id text primary key,
  occurrence_at timestamptz null,
  has_new boolean not null,
  eff_generation integer not null,
  eligible boolean not null
);

comment on table app.accounting_work_queue is 'One row per order that has unprocessed work. occurrence_at is the least of the latest input time and the owner application time. The worker reads this table, not a scan of every event.';

create index accounting_work_queue_eligible_idx on app.accounting_work_queue (occurrence_at, order_id)
where
  eligible;

-- ============================================================================
-- Activation history. The bound is the set of inputs that existed when
-- activation was inserted. The loaded marker is written once that bound
-- exists and every frozen input has a durable posting proof. An empty bound
-- completes immediately. A bound row that was never inserted does not.
-- ============================================================================
create table app.activation_history_bound (
  id smallint primary key default 1 check (id = 1),
  bound_at timestamptz not null,
  stock_started_at timestamptz not null
);

comment on table app.activation_history_bound is 'The instant activation was inserted and the stock start it fixed. Written by the activation insert trigger.';

create table app.activation_history_input (
  order_id text primary key,
  bound_at timestamptz not null,
  cost_input_id bigint not null references app.pos_cost_inputs (id) on delete restrict,
  ordered_at timestamptz not null
);

comment on table app.activation_history_input is 'The latest cost input of each order whose work event existed at the activation bound. The worker posts that input, not a newer one, until the loaded marker exists.';

create table app.activation_history_loaded (
  id smallint primary key default 1 check (id = 1),
  loaded_at timestamptz not null
);

comment on table app.activation_history_loaded is 'Written once the activation bound exists and every frozen input has a posting proof. An empty bound sets it. After it exists, a newly discovered order before the window is a closed cause.';

create table app.activation_history_posted (
  order_id text primary key,
  cost_input_id bigint not null,
  application_id bigint not null,
  posted_at timestamptz not null default pg_catalog.clock_timestamp ()
);

comment on table app.activation_history_posted is 'Durable proof that a frozen input was posted. The current owner can move to a later edit; this row stays, and that edit is no longer held back.';

alter table app.activation_history_posted enable row level security;

revoke all on app.activation_history_posted
from
  public,
  anon,
  authenticated,
  service_role;

create table app.closed_span_orders (
  span_id bigint not null references app.accounting_rederive_spans (id) on delete restrict,
  order_id text not null,
  ordered_at timestamptz not null,
  cause_id uuid null,
  primary key (span_id, order_id)
);

comment on table app.closed_span_orders is 'Orders of one configuration span that fall before the restatement window. Each committed slice publishes its own orders and records the cause. In-window orders are not stored here.';

create table app.accounting_attempt_progress (
  attempt_id uuid primary key,
  status text not null,
  recorded_at timestamptz not null default pg_catalog.clock_timestamp ()
);

comment on table app.accounting_attempt_progress is 'A slice of one worker attempt. A failure report treats a row here the same as a completion: the call committed and the reply was lost.';

create table app.accounting_accrual_versions (
  id bigint generated always as identity primary key,
  span_id bigint null,
  change_id bigint null,
  window_start timestamptz not null,
  cost_input_id bigint null,
  disposition_event_id bigint null,
  source_kind text not null,
  source_id text not null,
  item_id uuid not null,
  recognized_qty numeric(20, 6) not null,
  recognized_value numeric(14, 2) not null,
  voided_at timestamptz null
);

comment on table app.accounting_accrual_versions is 'One stored accrual for a closed span. A later publish posts the delta from the recognized contribution. A mismatch voids the row instead of posting a second copy.';

-- ============================================================================
-- Scratch used by one replay. Truncated with the other replay tables.
-- ============================================================================
create table ledger_scratch.replay_resume (
  item_id uuid primary key,
  checkpoint_id bigint null,
  cut_occurred_at timestamptz null,
  max_movement_id bigint null,
  on_hand_qty numeric(20, 6) not null default 0,
  on_hand_value numeric(14, 2) not null default 0,
  avg_cost numeric(20, 6) not null default 0,
  cost_known boolean not null default false,
  has_uncovered_deficit boolean not null default false,
  digest text null
);

create table ledger_scratch.recompute_cover_pair (
  inflow_movement_id bigint not null,
  deficit_movement_id bigint not null,
  covered_qty numeric(20, 6) not null,
  value_adj numeric(14, 2) not null,
  settlement_kind text null check (
    settlement_kind in ('fifo', 'own_source', 'inactive')
  ),
  provisional_value numeric(14, 2),
  inflow_value numeric(14, 2),
  primary key (inflow_movement_id, deficit_movement_id)
);

comment on table ledger_scratch.recompute_cover_pair is 'Cover of a deficit that occurred before the window, recorded by the ordinary cover loop. The write phase posts the delta as one closed_period carrier row.';

-- The restore insert's own plan, kept until the probe row is written.
create table ledger_scratch.replay_restore_plan (
  checkpoint_id bigint primary key,
  plan text not null,
  buffers bigint not null
);

alter table ledger_scratch.replay_resume enable row level security;

alter table ledger_scratch.recompute_cover_pair enable row level security;

alter table ledger_scratch.replay_restore_plan enable row level security;

revoke all on ledger_scratch.replay_resume,
ledger_scratch.recompute_cover_pair,
ledger_scratch.replay_restore_plan
from
  public,
  anon,
  authenticated,
  service_role;

-- Round 8c scratch tables for chronological dependent valuation carry-through.
alter table ledger_scratch.recompute_row
add column dependent_operation_id bigint null,
add column dependent_role text null,
add column dependent_mode text null;

create table ledger_scratch.recompute_source_diff (
  source_kind text not null,
  source_id text not null,
  item_id uuid not null,
  bucket text not null,
  waste_reason text null,
  report_class text null,
  delta_amount numeric(14, 2) not null default 0,
  -- Set only on the difference that an unwound cover event adds. Every other
  -- difference has no event, so it keeps one row per class as before. The
  -- event is kept apart so that a walk can leave out one that a write walk of
  -- this run already published into the saved basis of the operation.
  event_id bigint null,
  unique nulls not distinct (
    source_kind,
    source_id,
    item_id,
    bucket,
    waste_reason,
    report_class,
    event_id
  )
);

create table ledger_scratch.recompute_dep_target (
  operation_id bigint primary key,
  operation_kind text not null check (operation_kind in ('return', 'reclassification')),
  item_id uuid not null,
  source_kind text not null,
  source_id text not null,
  economic_at timestamptz not null,
  event_position bigint not null,
  piece_position integer not null,
  receipt_movement_id bigint null,
  is_mutable boolean not null,
  new_basis_qty numeric(20, 6) not null,
  new_effective_receipt numeric(14, 2) null,
  new_signed_source numeric(14, 2) null,
  new_held_effect numeric(14, 2) null,
  new_cap_allocation numeric(14, 2) null,
  new_reclass_value numeric(14, 2) null,
  post_at_t_change boolean not null default false,
  -- The unwound cover events whose difference this walk put into the basis of
  -- the operation. The publication records them as used, once it has written
  -- that basis.
  consumed_events bigint[] not null default '{}'::bigint[]
);

create table ledger_scratch.recompute_dep_class_target (
  operation_id bigint not null,
  bucket text not null,
  waste_reason text null,
  report_class text null,
  new_basis_amount numeric(14, 2) not null default 0,
  new_required_amount numeric(14, 2) not null default 0,
  new_receipt_target numeric(14, 2) not null default 0,
  new_orig_source_target numeric(14, 2) not null default 0,
  new_current_source_target numeric(14, 2) not null default 0,
  new_reclass_target numeric(14, 2) not null default 0,
  unique nulls not distinct (operation_id, bucket, waste_reason, report_class)
);

alter table ledger_scratch.recompute_source_diff enable row level security;

alter table ledger_scratch.recompute_dep_target enable row level security;

alter table ledger_scratch.recompute_dep_class_target enable row level security;

revoke all on ledger_scratch.recompute_source_diff,
ledger_scratch.recompute_dep_target,
ledger_scratch.recompute_dep_class_target
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Round 8a foundation: settlement-identity schema (Design §2 & §8),
-- transient run-state and privileged-probe scratch tables (Design §3 & §8),
-- nullable stock_movements posting links (dormant in 8a), and RLS/grants.
-- ============================================================================
create table ledger_scratch.accounting_run_context (
  backend_pid integer not null,
  xact_id xid8 not null,
  run_token uuid not null,
  entry_point text not null check (
    pg_catalog.length (pg_catalog.btrim (entry_point)) > 0
  ),
  phase text not null check (
    phase in (
      'authorize',
      'stage',
      'materialize',
      'confirm',
      'publish'
    )
  ),
  t_change timestamptz not null,
  window_start timestamptz not null,
  historical_authorized boolean not null default false,
  posting_run_id bigint null,
  active boolean not null default true,
  source_kind text null,
  source_id text null,
  waste_reason text null,
  report_class text null,
  starting_balances jsonb not null default '{}'::jsonb,
  -- Pairs (event, dependent operation) whose unwound-cover difference a write
  -- walk of this run has already published into the operation's saved basis.
  -- The two arrays are parallel. They live exactly as long as the run: both
  -- accounting_run_enter and finish_accounting_posting empty them, and a
  -- rollback to a savepoint takes back what was added after it.
  unwind_used_events bigint[] not null default '{}'::bigint[],
  unwind_used_ops bigint[] not null default '{}'::bigint[],
  work_t_change timestamptz null,
  entered_at timestamptz not null default pg_catalog.clock_timestamp (),
  primary key (backend_pid, xact_id)
);

comment on table ledger_scratch.accounting_run_context is 'Transient backend- and transaction-bound accounting run state. Never holds durable provenance and never conveys authority across transactions.';

create table ledger_scratch.replay_probe_control (
  backend_pid integer not null,
  xact_id xid8 not null,
  probe_enabled boolean not null default true,
  override_mode text not null default 'none' check (
    override_mode in ('none', 'forced_full', 'forced_cut')
  ),
  forced_cuts jsonb not null default '{}'::jsonb check (pg_catalog.jsonb_typeof (forced_cuts) = 'object'),
  armed_at timestamptz not null default pg_catalog.clock_timestamp (),
  primary key (backend_pid, xact_id)
);

comment on table ledger_scratch.replay_probe_control is 'Transaction-bound privileged fixture control for replay probing and forced-cut / forced-full equivalence testing. Cannot authorize writes or historical replay and cannot leak across transactions.';

create table ledger_scratch.replay_probe_pieces (
  piece_seq integer generated always as identity primary key,
  item_id uuid not null,
  piece_kind text not null check (
    piece_kind in ('movement', 'count_anchor', 'reclassification')
  ),
  movement_id bigint null,
  count_id uuid null,
  count_line_no integer null check (
    count_line_no is null
    or count_line_no > 0
  ),
  dependent_operation_id bigint null,
  movement_type app.movement_type null,
  occurred_at timestamptz not null,
  is_pending boolean not null default false,
  constraint replay_probe_pieces_origin_chk check (
    (
      piece_kind = 'movement'
      and movement_id is not null
      and count_id is null
      and count_line_no is null
      and dependent_operation_id is null
    )
    or (
      piece_kind = 'count_anchor'
      and movement_id is null
      and count_id is not null
      and count_line_no is not null
      and dependent_operation_id is null
    )
    or (
      piece_kind = 'reclassification'
      and movement_id is null
      and count_id is null
      and count_line_no is null
      and dependent_operation_id is not null
    )
  )
);

comment on table ledger_scratch.replay_probe_pieces is 'Per-walk scratch buffer capturing the exact pieces processed by a probed confirming replay.';

create table app.accounting_runs (
  id bigint generated always as identity primary key,
  cause_id uuid not null,
  entry_point text not null check (
    pg_catalog.length (pg_catalog.btrim (entry_point)) > 0
  ),
  t_change timestamptz not null,
  window_start timestamptz not null,
  historical_authorized boolean not null default false,
  created_at timestamptz not null default pg_catalog.clock_timestamp ()
);

comment on table app.accounting_runs is 'Append-only durable provenance for committed accounting runs. Separate from transient transaction-local run state in ledger_scratch.accounting_run_context.';

create trigger trg_accounting_runs_no_update
before update or delete on app.accounting_runs for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_accounting_runs_no_truncate
before truncate on app.accounting_runs for each statement
execute function app.prevent_append_only_mutation ();

alter table app.stock_count_lines
add unique (count_id, line_no, item_id);

create table app.accounting_piece_keys (
  id bigint generated always as identity primary key,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  origin_kind text not null check (origin_kind in ('movement', 'count_anchor')),
  movement_id bigint null unique,
  count_id uuid null,
  count_line_no integer null check (
    count_line_no is null
    or count_line_no > 0
  ),
  occurred_at timestamptz not null,
  ord_class smallint not null check (ord_class in (0, 1)),
  event_position bigint not null,
  piece_position integer not null,
  tie_breaker bigint not null,
  source_kind text not null check (
    pg_catalog.length (pg_catalog.btrim (source_kind)) > 0
  ),
  source_id text not null check (
    pg_catalog.length (pg_catalog.btrim (source_id)) > 0
  ),
  initial_bucket text not null check (
    initial_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  initial_waste_reason text null,
  initial_report_class text null,
  created_at timestamptz not null default pg_catalog.clock_timestamp (),
  unique (id, item_id),
  unique (count_id, count_line_no),
  unique (
    item_id,
    occurred_at,
    ord_class,
    event_position,
    piece_position,
    tie_breaker
  ),
  constraint accounting_piece_keys_origin_chk check (
    (
      origin_kind = 'movement'
      and movement_id is not null
      and count_id is null
      and count_line_no is null
    )
    or (
      origin_kind = 'count_anchor'
      and movement_id is null
      and count_id is not null
      and count_line_no is not null
    )
  ),
  constraint accounting_piece_keys_movement_fk foreign key (movement_id) references app.stock_movements (id) on delete restrict,
  constraint accounting_piece_keys_count_line_fk foreign key (count_id, count_line_no, item_id) references app.stock_count_lines (count_id, line_no, item_id) on delete restrict
  deferrable initially deferred
);

comment on table app.accounting_piece_keys is 'Append-only canonical piece identity for movements and stock-count anchors. The count-line FK is deferrable initially deferred so count posting may reserve the anchor key before inserting the line in the same transaction.';

-- The movement and its item are immutable. Validate the item when a piece
-- is registered, reusing the stock_movements primary key for the lookup.
create function app.trg_accounting_piece_keys_item_chk () returns trigger language plpgsql security definer
set
  search_path = '' as $$
begin
  if not exists (
    select
      1
    from
      app.stock_movements movement
    where
      movement.id = new.movement_id
      and movement.item_id = new.item_id
  ) then
    raise exception 'accounting piece must reference a movement for the same item'
      using errcode = '23503', constraint = 'accounting_piece_keys_movement_fk';
  end if;

  return new;
end;
$$;

create trigger trg_accounting_piece_keys_item_ins
after insert on app.accounting_piece_keys for each row when (new.movement_id is not null)
execute function app.trg_accounting_piece_keys_item_chk ();

create trigger trg_accounting_piece_keys_no_update
before update or delete on app.accounting_piece_keys for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_accounting_piece_keys_no_truncate
before truncate on app.accounting_piece_keys for each statement
execute function app.prevent_append_only_mutation ();

create table app.deficit_settlements (
  id bigint generated always as identity primary key,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  deficit_piece_id bigint not null,
  inflow_piece_id bigint not null,
  settlement_kind text not null check (
    settlement_kind in ('fifo', 'own_source', 'count_drop', 'inactive')
  ),
  settled_qty numeric(20, 6) not null check (
    settled_qty >= 0
    and settled_qty <> 'NaN'::numeric
  ),
  provisional_value numeric(14, 2) not null check (
    provisional_value >= 0
    and provisional_value <> 'NaN'::numeric
  ),
  inflow_value numeric(14, 2) not null check (
    inflow_value >= 0
    and inflow_value <> 'NaN'::numeric
  ),
  required_bucket text null check (
    required_bucket is null
    or required_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  required_waste_reason text null,
  required_report_class text null,
  carrier_shift_id text null,
  carrier_shift_resolved boolean not null default false,
  event_no integer not null default 0 check (event_no >= 0),
  last_run_id bigint null references app.accounting_runs (id) on delete restrict,
  updated_at timestamptz not null default pg_catalog.clock_timestamp (),
  unique (deficit_piece_id, inflow_piece_id),
  constraint deficit_settlements_not_self_chk check (deficit_piece_id <> inflow_piece_id),
  constraint deficit_settlements_deficit_fk foreign key (deficit_piece_id, item_id) references app.accounting_piece_keys (id, item_id) on delete restrict,
  constraint deficit_settlements_inflow_fk foreign key (inflow_piece_id, item_id) references app.accounting_piece_keys (id, item_id) on delete restrict,
  constraint deficit_settlements_state_chk check (
    (
      settlement_kind = 'inactive'
      and settled_qty = 0
      and provisional_value = 0
      and inflow_value = 0
      and required_bucket is null
      and required_waste_reason is null
      and required_report_class is null
    )
    or (
      settlement_kind in ('fifo', 'own_source', 'count_drop')
      and settled_qty > 0
      and required_bucket is not null
    )
  ),
  constraint deficit_settlements_shift_chk check (
    carrier_shift_resolved
    or carrier_shift_id is null
  )
);

comment on table app.deficit_settlements is 'Canonical current head for each (deficit_piece_id, inflow_piece_id) settlement pair. Retained as inactive rows rather than deleted; carrier_shift_id is immutable once carrier_shift_resolved is true.';

create index deficit_settlements_inflow_piece_idx on app.deficit_settlements (inflow_piece_id);

create index deficit_settlements_active_inflow_idx on app.deficit_settlements (inflow_piece_id)
where
  settled_qty > 0;

create index deficit_settlements_active_deficit_idx on app.deficit_settlements (deficit_piece_id)
where
  settled_qty > 0;

create function app.trg_deficit_settlements_guard () returns trigger language plpgsql security definer
set
  search_path = '' as $$
declare
  v_def record;
  v_inf record;
begin
  if tg_op in ('DELETE', 'TRUNCATE') then
    raise exception 'app.deficit_settlements retains inactive keys; % is not allowed', tg_op
      using errcode = '55000';
  end if;

  if tg_op = 'INSERT' then
    select
      p.occurred_at,
      p.ord_class,
      p.event_position,
      p.piece_position,
      p.tie_breaker
    into v_def
    from
      app.accounting_piece_keys p
    where
      p.id = new.deficit_piece_id;

    select
      p.occurred_at,
      p.ord_class,
      p.event_position,
      p.piece_position,
      p.tie_breaker
    into v_inf
    from
      app.accounting_piece_keys p
    where
      p.id = new.inflow_piece_id;

    if v_def is null
    or v_inf is null
    or not (
      (
        v_def.occurred_at,
        v_def.ord_class,
        v_def.event_position,
        v_def.piece_position,
        v_def.tie_breaker
      ) < (
        v_inf.occurred_at,
        v_inf.ord_class,
        v_inf.event_position,
        v_inf.piece_position,
        v_inf.tie_breaker
      )
    ) then
      raise exception 'deficit_settlements requires economic order deficit_piece < inflow_piece'
        using errcode = '23514';
    end if;

    return new;
  end if;

  if new.id is distinct from old.id
  or new.item_id is distinct from old.item_id
  or new.deficit_piece_id is distinct from old.deficit_piece_id
  or new.inflow_piece_id is distinct from old.inflow_piece_id then
    raise exception 'deficit_settlements endpoints and item_id are immutable'
      using errcode = '55000';
  end if;

  if new.event_no < old.event_no then
    raise exception 'deficit_settlements event_no must be monotonic'
      using errcode = '55000';
  end if;

  if old.carrier_shift_resolved
  and (
    not new.carrier_shift_resolved
    or new.carrier_shift_id is distinct from old.carrier_shift_id
  ) then
    raise exception 'deficit_settlements carrier_shift_id is pinned once resolved'
      using errcode = '55000';
  end if;

  return new;
end;
$$;

create trigger trg_deficit_settlements_guard_row
before insert or update or delete on app.deficit_settlements for each row
execute function app.trg_deficit_settlements_guard ();

create trigger trg_deficit_settlements_guard_truncate
before truncate on app.deficit_settlements for each statement
execute function app.trg_deficit_settlements_guard ();

create table app.deficit_settlement_effects (
  id bigint generated always as identity primary key,
  settlement_id bigint not null references app.deficit_settlements (id) on delete restrict,
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  posted_b numeric(14, 2) not null default 0 check (posted_b <> 'NaN'::numeric),
  posted_c numeric(14, 2) not null default 0 check (posted_c <> 'NaN'::numeric),
  constraint deficit_settlement_effects_nonzero_chk check (
    posted_b <> 0
    or posted_c <> 0
  ),
  constraint deficit_settlement_effects_class_uidx unique nulls not distinct (settlement_id, bucket, waste_reason, report_class)
);

comment on table app.deficit_settlement_effects is 'Sparse per-class posted B (deficit-locus) and C (inflow-locus) balances for a settlement pair. All-zero rows are pruned; offsetting B/C rows remain.';

create table app.deficit_settlement_events (
  id bigint generated always as identity primary key,
  settlement_id bigint not null references app.deficit_settlements (id) on delete restrict,
  event_no integer not null check (event_no > 0),
  run_id bigint not null references app.accounting_runs (id) on delete restrict,
  cause_id uuid not null,
  economic_at timestamptz not null,
  posting_at timestamptz not null,
  operation text not null check (
    operation in (
      'create',
      'update',
      'remove',
      'reclassify',
      'seal'
    )
  ),
  old_kind text not null check (
    old_kind in ('fifo', 'own_source', 'count_drop', 'inactive')
  ),
  old_qty numeric(20, 6) not null check (
    old_qty >= 0
    and old_qty <> 'NaN'::numeric
  ),
  old_provisional_value numeric(14, 2) not null check (
    old_provisional_value >= 0
    and old_provisional_value <> 'NaN'::numeric
  ),
  old_inflow_value numeric(14, 2) not null check (
    old_inflow_value >= 0
    and old_inflow_value <> 'NaN'::numeric
  ),
  old_bucket text null check (
    old_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  old_waste_reason text null,
  old_report_class text null,
  new_kind text not null check (
    new_kind in ('fifo', 'own_source', 'count_drop', 'inactive')
  ),
  new_qty numeric(20, 6) not null check (
    new_qty >= 0
    and new_qty <> 'NaN'::numeric
  ),
  new_provisional_value numeric(14, 2) not null check (
    new_provisional_value >= 0
    and new_provisional_value <> 'NaN'::numeric
  ),
  new_inflow_value numeric(14, 2) not null check (
    new_inflow_value >= 0
    and new_inflow_value <> 'NaN'::numeric
  ),
  new_bucket text null check (
    new_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  new_waste_reason text null,
  new_report_class text null,
  delta_b_total numeric(14, 2) not null default 0 check (delta_b_total <> 'NaN'::numeric),
  delta_c_total numeric(14, 2) not null default 0 check (delta_c_total <> 'NaN'::numeric),
  created_at timestamptz not null default pg_catalog.clock_timestamp (),
  constraint deficit_settlement_events_old_class_chk check (
    case
      when old_kind = 'inactive' then old_bucket is null
      and old_waste_reason is null
      and old_report_class is null
      else old_bucket is not null
    end
  ),
  constraint deficit_settlement_events_new_class_chk check (
    case
      when new_kind = 'inactive' then new_bucket is null
      and new_waste_reason is null
      and new_report_class is null
      else new_bucket is not null
    end
  ),
  unique (settlement_id, event_no),
  unique (settlement_id, run_id)
);

create index deficit_settlement_events_run_idx on app.deficit_settlement_events (run_id, settlement_id);

comment on table app.deficit_settlement_events is 'Append-only settlement lifecycle history. Records old and new economic and report-class state, including changes with no monetary deltas.';

create trigger trg_deficit_settlement_events_no_update
before update or delete on app.deficit_settlement_events for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_deficit_settlement_events_no_truncate
before truncate on app.deficit_settlement_events for each statement
execute function app.prevent_append_only_mutation ();

create table app.deficit_settlement_event_deltas (
  event_id bigint not null references app.deficit_settlement_events (id) on delete restrict,
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  locus text not null check (locus in ('deficit', 'inflow')),
  delta_amount numeric(14, 2) not null check (
    delta_amount <> 0
    and delta_amount <> 'NaN'::numeric
  ),
  constraint deficit_settlement_event_deltas_uidx unique nulls not distinct (
    event_id,
    bucket,
    waste_reason,
    report_class,
    locus
  )
);

comment on table app.deficit_settlement_event_deltas is 'Append-only per-class, per-locus money deltas emitted by a deficit settlement event.';

create trigger trg_deficit_settlement_event_deltas_no_update
before update or delete on app.deficit_settlement_event_deltas for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_deficit_settlement_event_deltas_no_truncate
before truncate on app.deficit_settlement_event_deltas for each statement
execute function app.prevent_append_only_mutation ();

create table app.movement_value_heads (
  piece_id bigint primary key,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  base_qty numeric(20, 6) not null check (base_qty <> 'NaN'::numeric),
  base_total numeric(14, 2) not null default 0 check (base_total <> 'NaN'::numeric),
  base_unit_cost numeric(20, 6) not null default 0 check (
    base_unit_cost >= 0
    and base_unit_cost <> 'NaN'::numeric
  ),
  opened_deficit_qty numeric(20, 6) not null default 0 check (
    opened_deficit_qty >= 0
    and opened_deficit_qty <> 'NaN'::numeric
  ),
  opened_deficit_value numeric(14, 2) not null default 0 check (
    opened_deficit_value >= 0
    and opened_deficit_value <> 'NaN'::numeric
  ),
  base_adjustment_total numeric(14, 2) not null default 0 check (base_adjustment_total <> 'NaN'::numeric),
  settlement_adjustment_total numeric(14, 2) not null default 0 check (settlement_adjustment_total <> 'NaN'::numeric),
  last_run_id bigint null references app.accounting_runs (id) on delete restrict,
  updated_at timestamptz not null default pg_catalog.clock_timestamp (),
  constraint movement_value_heads_piece_fk foreign key (piece_id, item_id) references app.accounting_piece_keys (id, item_id) on delete restrict
);

comment on table app.movement_value_heads is 'Per-piece valuation head separating base valuation adjustments from settlement adjustments.';

create table app.dependent_operation_heads (
  id bigint generated always as identity primary key,
  operation_kind text not null check (operation_kind in ('return', 'reclassification')),
  item_id uuid not null references app.stock_items (id) on delete restrict,
  source_kind text not null check (
    pg_catalog.length (pg_catalog.btrim (source_kind)) > 0
  ),
  source_id text not null check (
    pg_catalog.length (pg_catalog.btrim (source_id)) > 0
  ),
  economic_at timestamptz not null,
  event_position bigint not null,
  piece_position integer not null default 0,
  pinned_shift_id text null,
  pinned_shift_resolved boolean not null default false,
  quantity_intent numeric(20, 6) not null check (
    quantity_intent > 0
    and quantity_intent <> 'NaN'::numeric
  ),
  basis_qty numeric(20, 6) not null default 0 check (
    basis_qty >= 0
    and basis_qty <> 'NaN'::numeric
  ),
  retained_qty numeric(20, 6) null check (
    retained_qty is null
    or (
      retained_qty >= 0
      and retained_qty <> 'NaN'::numeric
    )
  ),
  effective_receipt_credit numeric(14, 2) null check (
    effective_receipt_credit is null
    or (
      effective_receipt_credit >= 0
      and effective_receipt_credit <> 'NaN'::numeric
    )
  ),
  original_signed_source_credit numeric(14, 2) null check (
    original_signed_source_credit is null
    or (
      original_signed_source_credit <= 0
      and original_signed_source_credit <> 'NaN'::numeric
    )
  ),
  certified_held_effect numeric(14, 2) null check (
    certified_held_effect is null
    or certified_held_effect <> 'NaN'::numeric
  ),
  cap_allocation numeric(14, 2) null check (
    cap_allocation is null
    or (
      cap_allocation >= 0
      and cap_allocation <> 'NaN'::numeric
    )
  ),
  old_bucket text null check (
    old_bucket is null
    or old_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  old_waste_reason text null,
  old_report_class text null,
  new_bucket text null check (
    new_bucket is null
    or new_bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  new_waste_reason text null,
  new_report_class text null,
  reclass_value numeric(14, 2) null check (
    reclass_value is null
    or reclass_value <> 'NaN'::numeric
  ),
  last_run_id bigint null references app.accounting_runs (id) on delete restrict,
  cancelled_at timestamptz null,
  cancelled_run_id bigint null references app.accounting_runs (id) on delete restrict,
  created_at timestamptz not null default pg_catalog.clock_timestamp (),
  updated_at timestamptz not null default pg_catalog.clock_timestamp (),
  constraint dependent_operation_heads_cancel_chk check (
    (cancelled_at is null) = (cancelled_run_id is null)
  ),
  constraint dependent_operation_heads_shift_chk check (
    pinned_shift_resolved
    or pinned_shift_id is null
  ),
  constraint dependent_operation_heads_kind_chk check (
    (
      operation_kind = 'return'
      and effective_receipt_credit is not null
      and original_signed_source_credit is not null
      and certified_held_effect is not null
      and cap_allocation is not null
      and certified_held_effect = original_signed_source_credit + cap_allocation
      and old_bucket is null
      and old_waste_reason is null
      and old_report_class is null
      and new_bucket is null
      and new_waste_reason is null
      and new_report_class is null
      and reclass_value is null
    )
    or (
      operation_kind = 'reclassification'
      and retained_qty is not null
      and old_bucket is not null
      and new_bucket is not null
      and (
        old_bucket is distinct from new_bucket
        or old_waste_reason is distinct from new_waste_reason
        or old_report_class is distinct from new_report_class
      )
      and effective_receipt_credit is null
      and original_signed_source_credit is null
      and certified_held_effect is null
      and cap_allocation is null
    )
  )
);

comment on table app.dependent_operation_heads is 'Canonical heads for source-dependent return (H = F + K) and reclassification operations. Identity, quantity_intent, class endpoints, and resolved pinned_shift_id are immutable.';

create index dependent_operation_heads_source_key_idx on app.dependent_operation_heads (
  source_kind,
  source_id,
  item_id,
  economic_at,
  event_position,
  piece_position,
  id
);

create index dependent_operation_heads_item_key_idx on app.dependent_operation_heads (
  item_id,
  economic_at,
  event_position,
  piece_position,
  id
);

create function app.trg_dependent_operation_heads_guard () returns trigger language plpgsql security definer
set
  search_path = '' as $$
begin
  if tg_op in ('DELETE', 'TRUNCATE') then
    raise exception 'app.dependent_operation_heads retains operation heads; % is not allowed', tg_op
      using errcode = '55000';
  end if;

  if new.id is distinct from old.id
  or new.operation_kind is distinct from old.operation_kind
  or new.item_id is distinct from old.item_id
  or new.source_kind is distinct from old.source_kind
  or new.source_id is distinct from old.source_id
  or new.economic_at is distinct from old.economic_at
  or new.event_position is distinct from old.event_position
  or new.piece_position is distinct from old.piece_position
  or new.quantity_intent is distinct from old.quantity_intent
  or new.old_bucket is distinct from old.old_bucket
  or new.old_waste_reason is distinct from old.old_waste_reason
  or new.old_report_class is distinct from old.old_report_class
  or new.new_bucket is distinct from old.new_bucket
  or new.new_waste_reason is distinct from old.new_waste_reason
  or new.new_report_class is distinct from old.new_report_class then
    raise exception 'dependent_operation_heads immutable fields cannot be modified'
      using errcode = '55000';
  end if;

  if old.pinned_shift_resolved
  and (
    not new.pinned_shift_resolved
    or new.pinned_shift_id is distinct from old.pinned_shift_id
  ) then
    raise exception 'dependent_operation_heads pinned_shift_id is immutable once resolved'
      using errcode = '55000';
  end if;

  if old.cancelled_at is not null
  and (
    new.cancelled_at is distinct from old.cancelled_at
    or new.cancelled_run_id is distinct from old.cancelled_run_id
    or new.basis_qty <> 0
    or coalesce(new.retained_qty, 0) <> 0
    or coalesce(new.reclass_value, 0) <> 0
  ) then
    raise exception 'dependent_operation_heads cancellation is immutable once cancelled'
      using errcode = '55000';
  end if;

  return new;
end;
$$;

create trigger trg_dependent_operation_heads_guard_row
before update or delete on app.dependent_operation_heads for each row
execute function app.trg_dependent_operation_heads_guard ();

create trigger trg_dependent_operation_heads_guard_truncate
before truncate on app.dependent_operation_heads for each statement
execute function app.trg_dependent_operation_heads_guard ();

create table app.dependent_operation_class_amounts (
  operation_id bigint not null references app.dependent_operation_heads (id) on delete restrict,
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  booked_amount numeric(14, 2) not null default 0 check (booked_amount <> 'NaN'::numeric),
  basis_amount numeric(14, 2) not null default 0 check (basis_amount <> 'NaN'::numeric),
  required_amount numeric(14, 2) not null default 0 check (required_amount <> 'NaN'::numeric),
  posted_receipt_amount numeric(14, 2) not null default 0 check (posted_receipt_amount <> 'NaN'::numeric),
  posted_original_source_amount numeric(14, 2) not null default 0 check (posted_original_source_amount <> 'NaN'::numeric),
  posted_current_date_source_amount numeric(14, 2) not null default 0 check (
    posted_current_date_source_amount <> 'NaN'::numeric
  ),
  posted_original_reclass_amount numeric(14, 2) not null default 0 check (posted_original_reclass_amount <> 'NaN'::numeric),
  posted_current_date_reclass_amount numeric(14, 2) not null default 0 check (
    posted_current_date_reclass_amount <> 'NaN'::numeric
  ),
  posted_cap_amount numeric(14, 2) not null default 0 check (posted_cap_amount <> 'NaN'::numeric),
  posted_current_date_cap_amount numeric(14, 2) not null default 0 check (posted_current_date_cap_amount <> 'NaN'::numeric),
  unique nulls not distinct (operation_id, bucket, waste_reason, report_class)
);

comment on table app.dependent_operation_class_amounts is 'Booked amounts, certified pre-operation basis, required results, and posted totals by class and posting method.';

create table app.source_classification_intervals (
  id bigint generated always as identity primary key,
  source_kind text not null check (
    pg_catalog.length (pg_catalog.btrim (source_kind)) > 0
  ),
  source_id text not null check (
    pg_catalog.length (pg_catalog.btrim (source_id)) > 0
  ),
  item_id uuid not null references app.stock_items (id) on delete restrict,
  effective_from_at timestamptz not null,
  effective_from_pos bigint not null default 0,
  effective_to_at timestamptz null,
  effective_to_pos bigint null,
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  operation_id bigint null references app.dependent_operation_heads (id) on delete restrict,
  constraint source_classification_intervals_range_chk check (
    (
      effective_to_at is null
      and effective_to_pos is null
    )
    or (
      effective_to_at is not null
      and effective_to_pos is not null
      and (
        effective_from_at < effective_to_at
        or (
          effective_from_at = effective_to_at
          and effective_from_pos < effective_to_pos
        )
      )
    )
  )
);

comment on table app.source_classification_intervals is 'Time-and-position classification intervals for an accounting source and item.';

create index source_classification_intervals_scope_idx on app.source_classification_intervals (
  source_kind,
  source_id,
  item_id,
  effective_from_at,
  effective_from_pos
);

create table app.recognized_class_amounts (
  id bigint generated always as identity primary key,
  source_kind text not null check (
    pg_catalog.length (pg_catalog.btrim (source_kind)) > 0
  ),
  source_id text not null check (
    pg_catalog.length (pg_catalog.btrim (source_id)) > 0
  ),
  item_id uuid not null references app.stock_items (id) on delete restrict,
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  amount numeric(14, 2) not null default 0 check (amount <> 'NaN'::numeric),
  last_run_id bigint null references app.accounting_runs (id) on delete restrict,
  updated_at timestamptz not null default pg_catalog.clock_timestamp (),
  constraint recognized_class_amounts_class_uidx unique nulls not distinct (
    source_kind,
    source_id,
    item_id,
    bucket,
    waste_reason,
    report_class
  )
);

comment on table app.recognized_class_amounts is 'Per-class recognized amount ledger for each accounting source and item.';

create table app.reversal_settlement_splits (
  reversal_movement_id bigint not null references app.stock_movements (id) on delete restrict,
  line_no integer not null check (line_no > 0),
  split_kind text not null check (split_kind in ('base', 'settlement_b')),
  settlement_id bigint null references app.deficit_settlements (id) on delete restrict,
  settlement_event_id bigint null references app.deficit_settlement_events (id) on delete restrict,
  quantity numeric(20, 6) not null check (quantity <> 'NaN'::numeric),
  amount numeric(14, 2) not null check (amount <> 'NaN'::numeric),
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  created_at timestamptz not null default pg_catalog.clock_timestamp (),
  primary key (reversal_movement_id, line_no),
  constraint reversal_settlement_splits_kind_chk check (
    (
      split_kind = 'base'
      and settlement_id is null
      and settlement_event_id is null
    )
    or (
      split_kind = 'settlement_b'
      and settlement_id is not null
      and settlement_event_id is not null
      and quantity = 0
    )
  )
);

comment on table app.reversal_settlement_splits is 'Append-only breakdown of a reversal movement into base quantity/amount and absorbed deficit-locus settlement B components.';

create index reversal_settlement_splits_event_idx on app.reversal_settlement_splits (settlement_event_id)
where
  settlement_event_id is not null;

create function app.trg_reversal_settlement_splits_shape () returns trigger language plpgsql security definer
set
  search_path = '' as $$
declare
  v_rev record;
begin
  select
    sm.movement_type,
    sm.reverses_movement_id,
    sm.accounting_run_id
  into v_rev
  from
    app.stock_movements sm
  where
    sm.id = new.reversal_movement_id;

  if v_rev is null
  or v_rev.reverses_movement_id is null
  or v_rev.movement_type not in (
    'sale_reversal'::app.movement_type,
    'waste_reversal'::app.movement_type
  ) then
    raise exception 'reversal_settlement_splits requires a sale_reversal or waste_reversal movement'
      using errcode = '23514';
  end if;

  if new.split_kind = 'settlement_b'
  and new.settlement_event_id is not null
  and not exists (
    select
      1
    from
      app.deficit_settlement_events event
      join app.deficit_settlements pair on pair.id = event.settlement_id
      join app.accounting_piece_keys deficit on deficit.id = pair.deficit_piece_id
    where
      event.id = new.settlement_event_id
      and event.settlement_id = new.settlement_id
      and deficit.movement_id = v_rev.reverses_movement_id
      and event.run_id = v_rev.accounting_run_id
      and event.operation = 'remove'
      and exists (
        select 1 from app.deficit_settlement_event_deltas delta
        where delta.event_id = event.id and delta.locus = 'deficit'
          and delta.bucket = new.bucket
          and delta.waste_reason is not distinct from new.waste_reason
          and delta.report_class is not distinct from new.report_class
          and delta.delta_amount = new.amount
      )
      and event.new_kind = 'inactive'
      and event.new_qty = 0
      and event.new_provisional_value = 0
      and event.new_inflow_value = 0
  ) then
    raise exception 'reversal_settlement_splits requires the reversed deficit settlement removal in the reversal run'
      using errcode = '23514';
  end if;

  return new;
end;
$$;

create trigger trg_reversal_settlement_splits_shape_ins
before insert on app.reversal_settlement_splits for each row
execute function app.trg_reversal_settlement_splits_shape ();

create trigger trg_reversal_settlement_splits_no_update
before update or delete on app.reversal_settlement_splits for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_reversal_settlement_splits_no_truncate
before truncate on app.reversal_settlement_splits for each statement
execute function app.prevent_append_only_mutation ();

create table app.legacy_certification_groups (
  id bigint generated always as identity primary key,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  group_kind text not null check (group_kind in ('live', 'retired')),
  certified_qty numeric(20, 6) not null check (certified_qty <> 'NaN'::numeric),
  certified_value numeric(14, 2) not null check (certified_value <> 'NaN'::numeric),
  certified_at timestamptz not null default pg_catalog.clock_timestamp (),
  unique (id, item_id),
  constraint legacy_certification_groups_retired_chk check (
    group_kind <> 'retired'
    or (
      certified_qty = 0
      and certified_value = 0
    )
  )
);

comment on table app.legacy_certification_groups is 'Append-only certification groups for pre-cutover legacy movement families.';

create trigger trg_legacy_certification_groups_no_update
before update or delete on app.legacy_certification_groups for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_legacy_certification_groups_no_truncate
before truncate on app.legacy_certification_groups for each statement
execute function app.prevent_append_only_mutation ();

create table app.legacy_certification_members (
  movement_id bigint primary key references app.stock_movements (id) on delete restrict,
  group_id bigint not null,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  member_role text not null check (
    member_role in (
      'target',
      'reversal',
      'cost_adjustment',
      'closed_carrier'
    )
  ),
  constraint legacy_certification_members_group_fk foreign key (group_id, item_id) references app.legacy_certification_groups (id, item_id) on delete restrict
);

comment on table app.legacy_certification_members is 'Append-only membership mapping legacy stock_movements rows to their same-item certification group.';

create function app.trg_legacy_certification_members_item_chk () returns trigger language plpgsql security definer
set
  search_path = '' as $$
declare
  v_item_id uuid;
begin
  select
    sm.item_id
  into v_item_id
  from
    app.stock_movements sm
  where
    sm.id = new.movement_id;

  if v_item_id is distinct from new.item_id then
    raise exception 'legacy_certification_members movement item_id must match group item_id'
      using errcode = '23514';
  end if;

  return new;
end;
$$;

create trigger trg_legacy_certification_members_item_ins
before insert on app.legacy_certification_members for each row
execute function app.trg_legacy_certification_members_item_chk ();

create trigger trg_legacy_certification_members_no_update
before update or delete on app.legacy_certification_members for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_legacy_certification_members_no_truncate
before truncate on app.legacy_certification_members for each statement
execute function app.prevent_append_only_mutation ();

create table app.legacy_certification_splits (
  group_id bigint not null references app.legacy_certification_groups (id) on delete restrict,
  line_no integer not null check (line_no > 0),
  locus text not null check (locus in ('base', 'deficit', 'inflow')),
  bucket text not null check (
    bucket in (
      'inventory',
      'cogs',
      'waste',
      'count',
      'sort_transfer'
    )
  ),
  waste_reason text null,
  report_class text null,
  amount numeric(14, 2) not null check (
    amount <> 0
    and amount <> 'NaN'::numeric
  ),
  primary key (group_id, line_no),
  constraint legacy_certification_splits_class_uidx unique nulls not distinct (
    group_id,
    bucket,
    waste_reason,
    report_class,
    locus
  )
);

comment on table app.legacy_certification_splits is 'Append-only per-class amount splits for certified legacy groups.';

create trigger trg_legacy_certification_splits_no_update
before update or delete on app.legacy_certification_splits for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_legacy_certification_splits_no_truncate
before truncate on app.legacy_certification_splits for each statement
execute function app.prevent_append_only_mutation ();

create table app.open_deficit_queue (
  piece_id bigint primary key,
  item_id uuid not null references app.stock_items (id) on delete restrict,
  occurred_at timestamptz not null,
  ord_class smallint not null check (ord_class in (0, 1)),
  event_position bigint not null,
  piece_position integer not null,
  tie_breaker bigint not null,
  source_kind text not null check (
    pg_catalog.length (pg_catalog.btrim (source_kind)) > 0
  ),
  source_id text not null check (
    pg_catalog.length (pg_catalog.btrim (source_id)) > 0
  ),
  qty_uncovered numeric(20, 6) not null check (
    qty_uncovered > 0
    and qty_uncovered <> 'NaN'::numeric
  ),
  value_uncovered numeric(14, 2) not null check (
    value_uncovered >= 0
    and value_uncovered <> 'NaN'::numeric
  ),
  provisional_unit_cost numeric(20, 6) not null check (
    provisional_unit_cost >= 0
    and provisional_unit_cost <> 'NaN'::numeric
  ),
  constraint open_deficit_queue_piece_fk foreign key (piece_id, item_id) references app.accounting_piece_keys (id, item_id) on delete restrict
);

comment on table app.open_deficit_queue is 'Current FIFO open-deficit queue keyed by piece_id. Exhausted entries (qty_uncovered = 0) are deleted rather than retained.';

create index open_deficit_queue_fifo_idx on app.open_deficit_queue (
  item_id,
  occurred_at,
  ord_class,
  event_position,
  piece_position,
  tie_breaker
);

create index open_deficit_queue_source_idx on app.open_deficit_queue (
  item_id,
  source_kind,
  source_id,
  occurred_at,
  ord_class,
  event_position,
  piece_position,
  tie_breaker
);

create table app.sort_group_items (
  item_id uuid not null references app.stock_items (id) on delete restrict,
  batch_id uuid not null,
  occurred_at timestamptz not null,
  primary key (item_id, batch_id)
);

comment on table app.sort_group_items is 'Append-only indexed sort-batch item membership for bounded sort-group coordination.';

create index sort_group_items_item_at_batch_idx on app.sort_group_items (item_id, occurred_at, batch_id);

create index sort_group_items_batch_item_idx on app.sort_group_items (batch_id, item_id);

create trigger trg_sort_group_items_no_update
before update or delete on app.sort_group_items for each row
execute function app.prevent_append_only_mutation ();

create trigger trg_sort_group_items_no_truncate
before truncate on app.sort_group_items for each statement
execute function app.prevent_append_only_mutation ();

create function app.trg_stock_movements_sort_group_items () returns trigger language plpgsql security definer
set
  search_path = '' as $$
begin
  if new.batch_id is not null then
    insert into app.sort_group_items (item_id, batch_id, occurred_at)
    values (new.item_id, new.batch_id, new.occurred_at)
    on conflict (item_id, batch_id) do nothing;
  end if;
  return null;
end;
$$;

revoke all on function app.trg_stock_movements_sort_group_items ()
from
  public,
  anon,
  authenticated,
  service_role;

create trigger trg_stock_movements_sort_group_items
after insert on app.stock_movements for each row when (
  new.movement_type in (
    'sort_out'::app.movement_type,
    'sort_in'::app.movement_type,
    'sort_loss'::app.movement_type
  )
)
execute function app.trg_stock_movements_sort_group_items ();

insert into
  app.sort_group_items (item_id, batch_id, occurred_at)
select
  sm.item_id,
  sm.batch_id,
  min(sm.occurred_at)
from
  app.stock_movements sm
where
  sm.batch_id is not null
  and sm.movement_type in (
    'sort_out'::app.movement_type,
    'sort_in'::app.movement_type,
    'sort_loss'::app.movement_type
  )
group by
  sm.item_id,
  sm.batch_id
on conflict (item_id, batch_id) do nothing;

-- Nullable settlement & dependent-operation posting links on stock_movements.
-- Dormant in 8a: existing writers leave all 9 columns NULL.
alter table app.stock_movements
add column accounting_run_id bigint null references app.accounting_runs (id) on delete restrict,
add column settlement_event_id bigint null references app.deficit_settlement_events (id) on delete restrict,
add column settlement_locus text null check (
  settlement_locus is null
  or settlement_locus in ('deficit', 'inflow')
),
add column dependent_operation_id bigint null references app.dependent_operation_heads (id) on delete restrict,
add column dependent_role text null check (
  dependent_role is null
  or dependent_role in (
    'effective_receipt',
    'signed_source',
    'cap_allocation',
    'reclass_out',
    'reclass_in'
  )
),
add column dependent_mode text null check (
  dependent_mode is null
  or dependent_mode in (
    'original_key',
    'current_date_source',
    'current_date_reclass',
    'cap_offset',
    'current_date_cap_offset'
  )
),
add column posting_bucket text null check (
  posting_bucket is null
  or posting_bucket in (
    'inventory',
    'cogs',
    'waste',
    'count',
    'sort_transfer'
  )
),
add column posting_waste_reason text null,
add column posting_report_class text null;

alter table app.stock_movements
add constraint stock_movements_posting_links_chk check (
  (
    settlement_event_id is null
    and settlement_locus is null
    and dependent_operation_id is null
    and dependent_role is null
    and dependent_mode is null
  )
  or (
    settlement_event_id is not null
    and settlement_locus is not null
    and accounting_run_id is not null
    and posting_bucket is not null
    and dependent_operation_id is null
    and dependent_role is null
    and dependent_mode is null
  )
  or (
    dependent_operation_id is not null
    and dependent_role is not null
    and dependent_mode is not null
    and accounting_run_id is not null
    and posting_bucket is not null
    and settlement_event_id is null
    and settlement_locus is null
  )
),
add constraint stock_movements_dependent_method_chk check (
  dependent_role is null
  or case dependent_role
    when 'effective_receipt' then dependent_mode = 'original_key'
    when 'signed_source' then dependent_mode in ('original_key', 'current_date_source')
    when 'cap_allocation' then dependent_mode in ('cap_offset', 'current_date_cap_offset')
    else dependent_mode in ('original_key', 'current_date_reclass')
  end
),
add constraint stock_movements_cap_offset_no_pair_chk check (
  dependent_mode is null
  or dependent_mode not in ('cap_offset', 'current_date_cap_offset')
  or (
    cover_inflow_movement_id is null
    and cover_deficit_movement_id is null
  )
);

create index stock_movements_accounting_run_item_idx on app.stock_movements (accounting_run_id, item_id) include (quantity, total_cost)
where
  accounting_run_id is not null;

create index stock_movements_item_legacy_inflow_idx on app.stock_movements (item_id, occurred_at, id)
where
  accounting_run_id is null
  and quantity > 0
  and reverses_movement_id is null
  and movement_type not in (
    'cost_adjustment'::app.movement_type,
    'sale_reversal'::app.movement_type,
    'waste_reversal'::app.movement_type
  );

create index stock_movements_settlement_event_idx on app.stock_movements (settlement_event_id)
where
  settlement_event_id is not null;

create index stock_movements_dependent_op_idx on app.stock_movements (dependent_operation_id)
where
  dependent_operation_id is not null;

create unique index stock_movements_dependent_run_delta_uidx on app.stock_movements (
  accounting_run_id,
  dependent_operation_id,
  posting_bucket,
  posting_waste_reason,
  posting_report_class,
  dependent_role,
  dependent_mode
) nulls not distinct
where
  dependent_operation_id is not null;

-- RLS (enabled, zero API policies) and explicit revokes on the new tables,
-- their identity sequences, and trigger functions.
alter table ledger_scratch.accounting_run_context enable row level security;

alter table ledger_scratch.replay_probe_control enable row level security;

alter table ledger_scratch.replay_probe_pieces enable row level security;

alter table app.accounting_runs enable row level security;

alter table app.accounting_piece_keys enable row level security;

alter table app.deficit_settlements enable row level security;

alter table app.deficit_settlement_effects enable row level security;

alter table app.deficit_settlement_events enable row level security;

alter table app.deficit_settlement_event_deltas enable row level security;

alter table app.movement_value_heads enable row level security;

alter table app.dependent_operation_heads enable row level security;

alter table app.dependent_operation_class_amounts enable row level security;

alter table app.source_classification_intervals enable row level security;

alter table app.recognized_class_amounts enable row level security;

alter table app.reversal_settlement_splits enable row level security;

alter table app.legacy_certification_groups enable row level security;

alter table app.legacy_certification_members enable row level security;

alter table app.legacy_certification_splits enable row level security;

alter table app.open_deficit_queue enable row level security;

alter table app.sort_group_items enable row level security;

revoke all on ledger_scratch.accounting_run_context,
ledger_scratch.replay_probe_control,
ledger_scratch.replay_probe_pieces,
app.accounting_runs,
app.accounting_piece_keys,
app.deficit_settlements,
app.deficit_settlement_effects,
app.deficit_settlement_events,
app.deficit_settlement_event_deltas,
app.movement_value_heads,
app.dependent_operation_heads,
app.dependent_operation_class_amounts,
app.source_classification_intervals,
app.recognized_class_amounts,
app.reversal_settlement_splits,
app.legacy_certification_groups,
app.legacy_certification_members,
app.legacy_certification_splits,
app.open_deficit_queue,
app.sort_group_items
from
  public,
  anon,
  authenticated,
  service_role;

do $$
declare
  v_seq text;
  v_pair record;
begin
  for v_pair in
    select *
    from (
      values
        ('app.accounting_runs', 'id'),
        ('app.accounting_piece_keys', 'id'),
        ('app.deficit_settlements', 'id'),
        ('app.deficit_settlement_effects', 'id'),
        ('app.deficit_settlement_events', 'id'),
        ('app.dependent_operation_heads', 'id'),
        ('app.source_classification_intervals', 'id'),
        ('app.recognized_class_amounts', 'id'),
        ('app.legacy_certification_groups', 'id'),
        ('ledger_scratch.replay_probe_pieces', 'piece_seq')
    ) as t (tbl, col)
  loop
    v_seq := pg_catalog.pg_get_serial_sequence(v_pair.tbl, v_pair.col);
    if v_seq is not null then
      execute pg_catalog.format(
        'revoke all on sequence %s from public, anon, authenticated, service_role',
        v_seq
      );
    end if;
  end loop;
end;
$$;

revoke all on function app.trg_accounting_piece_keys_item_chk (),
app.trg_deficit_settlements_guard (),
app.trg_dependent_operation_heads_guard (),
app.trg_reversal_settlement_splits_shape (),
app.trg_legacy_certification_members_item_chk ()
from
  public,
  anon,
  authenticated,
  service_role;

alter table app.replay_checkpoints enable row level security;

alter table app.replay_checkpoint_deficits enable row level security;

alter table app.replay_checkpoint_anchors enable row level security;

alter table app.replay_checkpoint_invalidations enable row level security;

alter table app.closed_period_sources enable row level security;

alter table app.recognized_contribution enable row level security;

alter table app.accounting_queue_stats enable row level security;

alter table app.accounting_work_queue enable row level security;

alter table app.activation_history_bound enable row level security;

alter table app.activation_history_input enable row level security;

alter table app.activation_history_loaded enable row level security;

alter table app.closed_span_orders enable row level security;

alter table app.accounting_attempt_progress enable row level security;

alter table app.accounting_accrual_versions enable row level security;

revoke all on app.replay_checkpoints,
app.replay_checkpoint_deficits,
app.replay_checkpoint_anchors,
app.replay_checkpoint_invalidations,
app.closed_period_sources,
app.recognized_contribution,
app.accounting_queue_stats,
app.accounting_work_queue,
app.activation_history_bound,
app.activation_history_input,
app.activation_history_loaded,
app.closed_span_orders,
app.accounting_attempt_progress,
app.accounting_accrual_versions
from
  public,
  anon,
  authenticated,
  service_role;

lock table app.accounting_queue_stats in exclusive mode;

-- ============================================================================
-- Window, change instant, and the owner lock helper.
-- ============================================================================
-- app.test_clock is a transaction-local pin. A production owner or superuser
-- session can set it: the pin is privileged, not test-only by construction.
-- test_clock_pin returns it only for that session user. No application role
-- (anon, authenticated, service_role) can execute the reader, and a value
-- they set is ignored because their session user is authenticator. No other
-- function reads the pin directly.
create function app.test_clock_pin () returns timestamptz language plpgsql stable security invoker
set
  search_path = '' as $$
declare
  v_raw text;
begin
  v_raw := coalesce(pg_catalog.current_setting('app.test_clock', true), '');

  if v_raw = '' then
    return null::timestamptz;
  end if;

  if exists (
    select
      1
    from
      pg_catalog.pg_roles role
      join pg_catalog.pg_database db on db.datdba = role.oid
    where
      db.datname = pg_catalog.current_database ()
      and role.rolname = session_user::text
  )
  or exists (
    select
      1
    from
      pg_catalog.pg_roles role
    where
      role.rolname = session_user::text
      and role.rolsuper
  ) then
    return v_raw::timestamptz;
  end if;

  return null::timestamptz;
end;
$$;

comment on function app.test_clock_pin () is 'The app.test_clock pin when the connected session user owns this database or is a superuser. A production owner session can set the pin; it is privileged, not test-only by construction. No application role can execute this reader, and a value they set is ignored.';

revoke all on function app.test_clock_pin ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.restatement_window_start (p_at timestamptz default null) returns timestamptz language plpgsql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_at timestamptz := p_at;
  v_window timestamptz;
begin
  if v_at is null then
    select
      case
        when ctx.active then ctx.window_start
      end,
      ctx.work_t_change
    into
      v_window,
      v_at
    from
      ledger_scratch.accounting_run_context ctx
    where
      ctx.backend_pid = pg_catalog.pg_backend_pid()
      and ctx.xact_id = pg_catalog.pg_current_xact_id_if_assigned()
      and (
        ctx.active
        or ctx.work_t_change is not null
      );

    if v_window is not null then
      return v_window;
    end if;

    if v_at is null then
      v_at := coalesce(app.test_clock_pin (), pg_catalog.statement_timestamp());
    end if;
  end if;

  return (((v_at at time zone 'Africa/Cairo')::date - 34)::timestamp) at time zone 'Africa/Cairo';
end;
$$;

comment on function app.restatement_window_start (timestamptz) is 'Cairo midnight 34 days before the Cairo date of p_at (or the active accounting run window_start when p_at is null). Caller-settable GUCs are ignored; app.test_clock_pin is the only privileged override.';

revoke all on function app.restatement_window_start (timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.note_change_instant () returns timestamptz language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_at timestamptz;
begin
  select
    case
      when ctx.active then ctx.t_change
      else ctx.work_t_change
    end
  into v_at
  from
    ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = pg_catalog.pg_backend_pid()
    and ctx.xact_id = pg_catalog.pg_current_xact_id_if_assigned()
    and (
      ctx.active
      or ctx.work_t_change is not null
    );

  if v_at is not null then
    return v_at;
  end if;

  -- Only the database owner (the test session) can pin the clock via app.test_clock.
  -- Outside an active run, match restatement_window_start(null) on statement_timestamp().
  return coalesce(app.test_clock_pin (), pg_catalog.statement_timestamp());
end;
$$;

comment on function app.note_change_instant () is 'Returns the single trusted change instant of the active accounting run (chosen once after locks), or the trusted server clock / app.test_clock_pin outside a run. Never reads or writes caller-settable session GUCs.';

revoke all on function app.note_change_instant ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.lock_owner_sync_shares () returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  -- The caller already holds the ledger advisory lock. These two share locks
  -- order the owner write against an in-flight sync. The session lock timeout
  -- is the bound. A timeout is the existing busy error, not a new refusal.
  begin
    lock table app.pos_sync_runs in share mode;

    lock table app.pos_shifts in share mode;
  exception
    when lock_not_available then
      raise exception 'busy'
        using errcode = '55P03';
  end;
end;
$$;

comment on function app.lock_owner_sync_shares () is 'Share-lock pos_sync_runs, then pos_shifts. Caller holds the ledger lock. A lock timeout raises 55P03 busy.';

revoke all on function app.lock_owner_sync_shares ()
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Round 8a foundation: private run-contract helpers (Design §3) and
-- privileged replay probe / cut-override helpers.
-- ============================================================================
create function app.is_trusted_fixture_caller () returns boolean language sql stable security invoker
set
  search_path = '' as $$
  select
    exists (
      select
        1
      from
        pg_catalog.pg_roles r
      where
        r.rolname = session_user
        and (
          r.rolsuper
          or r.oid = (
            select
              d.datdba
            from
              pg_catalog.pg_database d
            where
              d.datname = current_database()
          )
        )
    )
    and coalesce(nullif(pg_catalog.current_setting('role', true), ''), 'none') in (
      'none',
      session_user::text
    );
$$;

comment on function app.is_trusted_fixture_caller () is 'True only when the session user is a superuser or database owner and no SET ROLE is active. Rejects API roles and switched roles inside SECURITY DEFINER chains.';

create function app.accounting_run_assert_locks () returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pid integer := pg_catalog.pg_backend_pid();
  v_ledger_key constant bigint := 7342750000000000001;
begin
  if not exists (
    select
      1
    from
      pg_catalog.pg_locks l
    where
      l.pid = v_pid
      and l.locktype = 'advisory'
      and l.mode = 'ExclusiveLock'
      and l.granted
      and l.objsubid = 1
      and l.classid = (v_ledger_key >> 32)::oid
      and l.objid = (v_ledger_key & 4294967295::bigint)::oid
  ) then
    raise exception 'exclusive ledger lock is required for an accounting run'
      using errcode = '55000';
  end if;

  if not exists (
    select
      1
    from
      pg_catalog.pg_locks l
    where
      l.pid = v_pid
      and l.locktype = 'relation'
      and l.relation = 'app.pos_sync_runs'::regclass
      and l.granted
      and l.mode in (
        'ShareLock',
        'ShareRowExclusiveLock',
        'ExclusiveLock',
        'AccessExclusiveLock'
      )
  ) then
    raise exception 'pos_sync_runs share lock is required for an accounting run'
      using errcode = '55000';
  end if;

  if not exists (
    select
      1
    from
      pg_catalog.pg_locks l
    where
      l.pid = v_pid
      and l.locktype = 'relation'
      and l.relation = 'app.pos_shifts'::regclass
      and l.granted
      and l.mode in (
        'ShareLock',
        'ShareRowExclusiveLock',
        'ExclusiveLock',
        'AccessExclusiveLock'
      )
  ) then
    raise exception 'pos_shifts share lock is required for an accounting run'
      using errcode = '55000';
  end if;

end;
$$;

create function app.accounting_run_enter (p_entry_point text) returns uuid language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_pid integer := pg_catalog.pg_backend_pid();
  v_xid xid8 := pg_catalog.pg_current_xact_id();
  v_token uuid;
  v_work_t_change timestamptz;
  v_t_change timestamptz;
  v_window_start timestamptz;
begin
  if p_entry_point is null
  or pg_catalog.length(pg_catalog.btrim(p_entry_point)) = 0 then
    raise exception 'entry_point is required'
      using errcode = '22023';
  end if;

  perform app.accounting_run_assert_locks ();

  delete from ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id <> v_xid;

  if exists (
    select
      1
    from
      ledger_scratch.accounting_run_context ctx
    where
      ctx.backend_pid = v_pid
      and ctx.xact_id = v_xid
      and ctx.active
  ) then
    raise exception 'accounting run already active in this transaction'
      using errcode = '55000';
  end if;

  select
    ctx.work_t_change
  into v_work_t_change
  from
    ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid;

  v_t_change := coalesce(v_work_t_change, app.test_clock_pin (), pg_catalog.clock_timestamp());
  v_window_start := app.restatement_window_start (v_t_change);
  v_token := pg_catalog.gen_random_uuid();

  -- The ledger lock serializes all use of these slots. Reclaim at 128 KB when
  -- the current transaction itself has accumulated dead versions (an idle row
  -- already exists for this xact_id), and cap cross-transaction bloat at 2 MB
  -- so fresh single-run RPCs never hit TRUNCATE relcache churn during steady
  -- state while long multi-run transactions keep PK chains short.
  if (
    pg_catalog.pg_relation_size('ledger_scratch.accounting_run_context'::regclass) > 131072
    and exists (
      select
        1
      from
        ledger_scratch.accounting_run_context ctx
      where
        ctx.backend_pid = v_pid
        and ctx.xact_id = v_xid
        and not ctx.active
    )
  )
  or pg_catalog.pg_relation_size('ledger_scratch.accounting_run_context'::regclass) > 2097152 then
    begin
      lock table ledger_scratch.accounting_run_context in access exclusive mode nowait;
      truncate ledger_scratch.accounting_run_context;
    exception
      when lock_not_available then
        null;
    end;
  end if;

  -- A transaction may issue several owner statements. Reuse its idle
  -- context slot so active lookups do not traverse dead duplicate index keys.
  update ledger_scratch.accounting_run_context ctx set
    run_token = v_token, entry_point = p_entry_point, phase = 'authorize',
    t_change = v_t_change, window_start = v_window_start, historical_authorized = false,
    posting_run_id = null, source_kind = null, source_id = null, waste_reason = null,
    report_class = null, starting_balances = '{}'::jsonb, active = true,
    unwind_used_events = '{}'::bigint[], unwind_used_ops = '{}'::bigint[],
    entered_at = pg_catalog.clock_timestamp()
  where ctx.backend_pid = v_pid and ctx.xact_id = v_xid and not ctx.active;

  if found then
    return v_token;
  end if;

  insert into
    ledger_scratch.accounting_run_context (
      backend_pid,
      xact_id,
      run_token,
      entry_point,
      phase,
      t_change,
      window_start,
      historical_authorized,
      work_t_change
    )
  values
    (
      v_pid,
      v_xid,
      v_token,
      p_entry_point,
      'authorize',
      v_t_change,
      v_window_start,
      false,
      v_work_t_change
    );

  return v_token;
end;
$$;

comment on function app.accounting_run_enter (text) is 'Private §3 run entry. Requires the exclusive ledger lock and both sync/shift share locks before reading the server clock or authorized fixture pin.';

create function app.accounting_run_set_phase (p_run_token uuid, p_next_phase text) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pid integer := pg_catalog.pg_backend_pid();
  v_xid xid8 := pg_catalog.pg_current_xact_id();
  v_ctx record;
  v_expected text;
begin
  select
    ctx.run_token,
    ctx.phase
  into v_ctx
  from
    ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid and ctx.active;

  if not found
  or p_run_token is null
  or v_ctx.run_token is distinct from p_run_token then
    raise exception 'invalid or missing accounting run authority'
      using errcode = '42501';
  end if;

  perform app.accounting_run_assert_locks ();

  v_expected := case v_ctx.phase
    when 'authorize' then 'stage'
    when 'stage' then 'materialize'
    when 'materialize' then 'confirm'
    when 'confirm' then 'publish'
    else null
  end;

  if v_expected is null
  or p_next_phase is distinct from v_expected then
    raise exception 'invalid accounting run phase transition from % to %', v_ctx.phase, coalesce(p_next_phase, '<null>')
      using errcode = '55000';
  end if;

  update ledger_scratch.accounting_run_context ctx
  set
    phase = p_next_phase
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid and ctx.active;
end;
$$;

comment on function app.accounting_run_set_phase (uuid, text) is 'Private §3 linear phase transition check (authorize -> stage -> materialize -> confirm -> publish). Rejects wrong token (42501) and skipped or out-of-order phases (55000).';

create function app.accounting_run_assert (
  p_allowed_phases text[],
  p_require_historical boolean default false
) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pid integer := pg_catalog.pg_backend_pid();
  v_xid xid8 := pg_catalog.pg_current_xact_id();
  v_ctx record;
begin
  select
    ctx.run_token,
    ctx.phase,
    ctx.historical_authorized
  into v_ctx
  from
    ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid and ctx.active;

  if not found then
    raise exception 'missing accounting run authority'
      using errcode = '42501';
  end if;

  perform app.accounting_run_assert_locks ();

  if coalesce(p_require_historical, false)
  and not v_ctx.historical_authorized then
    raise exception 'missing historical replay authority'
      using errcode = '42501';
  end if;

  if (v_ctx.phase = any (p_allowed_phases)) is not true then
    raise exception 'accounting run phase % is not allowed here', v_ctx.phase
      using errcode = '55000';
  end if;

  return v_ctx.run_token;
end;
$$;

comment on function app.accounting_run_assert (text[], boolean) is 'Private §3 guard verifying active backend/transaction run authority, lock ownership, allowed phase, and optional historical authority. Ignores GUCs and stale transactions.';

create function app.accounting_run_close (p_run_token uuid, p_allowed_phases text[]) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pid integer := pg_catalog.pg_backend_pid();
  v_xid xid8 := pg_catalog.pg_current_xact_id();
  v_token uuid;
begin
  select
    ctx.run_token
  into v_token
  from
    ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid and ctx.active;

  if not found
  or p_run_token is null
  or v_token is distinct from p_run_token then
    raise exception 'invalid or missing accounting run authority'
      using errcode = '42501';
  end if;

  perform app.accounting_run_assert (p_allowed_phases);

  delete from ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid and ctx.active;
end;
$$;

create function app.accounting_run_exit (p_run_token uuid) returns void language sql security definer
set
  search_path = '' as $$
  select app.accounting_run_close (p_run_token, array['publish']);
$$;

comment on function app.accounting_run_exit (uuid) is 'Close a successfully published accounting run.';

create function app.accounting_run_cancel (p_run_token uuid) returns void language sql security definer
set
  search_path = '' as $$
  select app.accounting_run_close (p_run_token, array['authorize', 'stage', 'materialize', 'confirm']);
$$;

comment on function app.accounting_run_cancel (uuid) is 'Clear transient run authority before publication. The caller must roll back any staged writes.';

create function app.replay_probe_arm (
  p_probe_enabled boolean default true,
  p_override_mode text default 'none',
  p_forced_cuts jsonb default '{}'::jsonb
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pid integer := pg_catalog.pg_backend_pid();
  v_xid xid8 := pg_catalog.pg_current_xact_id();
  v_mode text := coalesce(p_override_mode, 'none');
  v_cuts jsonb := coalesce(p_forced_cuts, '{}'::jsonb);
  v_normalized_cuts jsonb := '{}'::jsonb;
  v_item_key text;
  v_entry record;
begin
  if not app.is_trusted_fixture_caller () then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  if v_mode not in ('none', 'forced_full', 'forced_cut') then
    raise exception 'invalid replay probe override_mode'
      using errcode = '22023';
  end if;

  if pg_catalog.jsonb_typeof(v_cuts) <> 'object' then
    raise exception 'forced_cuts must be a JSON object'
      using errcode = '22023';
  end if;

  if v_mode = 'forced_cut' then
    if not exists (
      select
        1
      from
        pg_catalog.jsonb_each(v_cuts)
    ) then
      raise exception 'forced_cut requires at least one item cut'
        using errcode = '22023';
    end if;

    for v_entry in
      select
        e.key,
        e.value
      from
        pg_catalog.jsonb_each(v_cuts) as e (key, value)
    loop
      begin
        v_item_key := v_entry.key::uuid::text;
      exception
        when invalid_text_representation then
          raise exception 'invalid item_id in forced_cuts'
            using errcode = '22023';
      end;

      if v_normalized_cuts ? v_item_key then
        raise exception 'duplicate item_id in forced_cuts'
          using errcode = '22023';
      end if;

      if pg_catalog.jsonb_typeof(v_entry.value) <> 'null' then
        if pg_catalog.jsonb_typeof(v_entry.value) <> 'number'
        or (v_entry.value #>> '{}') !~ '^[1-9][0-9]*$' then
          raise exception 'invalid checkpoint_id in forced_cuts'
            using errcode = '22023';
        end if;
      end if;

      v_normalized_cuts := v_normalized_cuts || pg_catalog.jsonb_build_object(v_item_key, v_entry.value);
    end loop;
  end if;

  delete from ledger_scratch.replay_probe_control ctrl
  where
    ctrl.backend_pid = v_pid
    and ctrl.xact_id <> v_xid;

  insert into
    ledger_scratch.replay_probe_control (
      backend_pid,
      xact_id,
      probe_enabled,
      override_mode,
      forced_cuts,
      armed_at
    )
  values
    (
      v_pid,
      v_xid,
      coalesce(p_probe_enabled, true),
      v_mode,
      v_normalized_cuts,
      pg_catalog.clock_timestamp()
    )
  on conflict (backend_pid, xact_id) do update
  set
    probe_enabled = excluded.probe_enabled,
    override_mode = excluded.override_mode,
    forced_cuts = excluded.forced_cuts,
    armed_at = excluded.armed_at;
end;
$$;

comment on function app.replay_probe_arm (boolean, text, jsonb) is 'Privileged transaction-local fixture helper to arm replay probing and optional forced_full or forced_cut equivalence overrides. Revoked from PUBLIC, anon, authenticated, service_role, and backup_reader.';

create function app.replay_probe_clear () returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  if not app.is_trusted_fixture_caller () then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  delete from ledger_scratch.replay_probe_control ctrl
  where
    ctrl.backend_pid = pg_catalog.pg_backend_pid()
    and ctrl.xact_id = pg_catalog.pg_current_xact_id();
end;
$$;

comment on function app.replay_probe_clear () is 'Clear transaction-local replay probe control for the current backend and transaction.';

create function app.replay_probe_is_enabled () returns boolean language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_enabled boolean;
begin
  if not app.is_trusted_fixture_caller () then
    return false;
  end if;

  select
    ctrl.probe_enabled
  into v_enabled
  from
    ledger_scratch.replay_probe_control ctrl
  where
    ctrl.backend_pid = pg_catalog.pg_backend_pid()
    and ctrl.xact_id = pg_catalog.pg_current_xact_id();

  if found then
    return v_enabled;
  end if;

  return coalesce(pg_catalog.current_setting('app.replay_probe', true), '') = '1';
end;
$$;

comment on function app.replay_probe_is_enabled () is 'True only for trusted fixture callers with an armed transaction-local probe row or legacy app.replay_probe=1 GUC. Always false for API or switched roles.';

create function app.replay_probe_active_override () returns table (mode text, forced_cuts jsonb) language plpgsql stable security definer
set
  search_path = '' as $$
begin
  if not app.is_trusted_fixture_caller () then
    return query
    select
      'none'::text,
      '{}'::jsonb;
    return;
  end if;

  return query
  select
    ctrl.override_mode,
    ctrl.forced_cuts
  from
    ledger_scratch.replay_probe_control ctrl
  where
    ctrl.backend_pid = pg_catalog.pg_backend_pid()
    and ctrl.xact_id = pg_catalog.pg_current_xact_id();

  if not found then
    return query
    select
      'none'::text,
      '{}'::jsonb;
  end if;
end;
$$;

comment on function app.replay_probe_active_override () is 'Return the active transaction-local cut override for trusted fixture callers. Never reads GUCs and never leaks across transactions.';

revoke all on function app.is_trusted_fixture_caller (),
app.accounting_run_assert_locks (),
app.accounting_run_enter (text),
app.accounting_run_set_phase (uuid, text),
app.accounting_run_assert (text[], boolean),
app.accounting_run_close (uuid, text[]),
app.accounting_run_exit (uuid),
app.accounting_run_cancel (uuid),
app.replay_probe_arm (boolean, text, jsonb),
app.replay_probe_clear (),
app.replay_probe_is_enabled (),
app.replay_probe_active_override ()
from
  public,
  anon,
  authenticated,
  service_role;

do $$
begin
  if exists (
    select
      1
    from
      pg_catalog.pg_roles
    where
      rolname = 'backup_reader'
  ) then
    revoke execute on function app.is_trusted_fixture_caller (),
    app.accounting_run_assert_locks (),
    app.accounting_run_enter (text),
    app.accounting_run_set_phase (uuid, text),
    app.accounting_run_assert (text[], boolean),
    app.accounting_run_close (uuid, text[]),
    app.accounting_run_exit (uuid),
    app.accounting_run_cancel (uuid),
    app.replay_probe_arm (boolean, text, jsonb),
    app.replay_probe_clear (),
    app.replay_probe_is_enabled (),
    app.replay_probe_active_override (),
    app.trg_accounting_piece_keys_item_chk (),
    app.trg_deficit_settlements_guard (),
    app.trg_dependent_operation_heads_guard (),
    app.trg_reversal_settlement_splits_shape (),
    app.trg_legacy_certification_members_item_chk ()
    from
      backup_reader;
  end if;
end;
$$;

create function app.closed_containing_shift (p_at timestamptz) returns text language sql stable security definer
set
  search_path = '' as $$
  select
    shift.id
  from
    app.pos_shifts shift
  where
    shift.opened_at <= p_at
    and (
      shift.closed_at is null
      or p_at < shift.closed_at
    )
  order by
    shift.opened_at desc
  limit
    1;
$$;

comment on function app.closed_containing_shift (timestamptz) is 'The shift whose span contains the instant, or null. Does not fall back to the last closed shift.';

revoke all on function app.closed_containing_shift (timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.invalidate_checkpoints_from (p_item_id uuid, p_at timestamptz, p_reason text) returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  insert into
    app.replay_checkpoint_invalidations (checkpoint_id, reason)
  select
    checkpoint.id,
    p_reason
  from
    app.replay_checkpoints checkpoint
  where
    checkpoint.item_id = p_item_id
    and checkpoint.cut_occurred_at >= p_at
    and not exists (
      select
        1
      from
        app.replay_checkpoint_invalidations invalidation
      where
        invalidation.checkpoint_id = checkpoint.id
    );
end;
$$;

comment on function app.invalidate_checkpoints_from (uuid, timestamptz, text) is 'Append an invalidation for every usable checkpoint of the item at or after the instant. A cut strictly before the instant stays valid.';

revoke all on function app.invalidate_checkpoints_from (uuid, timestamptz, text)
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Round 8c: Authoritative recognition, classification intervals, and
-- dependent return-vector helpers.
-- ============================================================================
create function app.piece_effective_source (
  p_source_kind text,
  p_source_id text,
  p_movement_id bigint
) returns table (source_kind text, source_id text) language sql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
  select
    case
      when p_source_kind in ('order', 'waste') then p_source_kind
      when ord.order_id is not null then 'order'
      else p_source_kind
    end,
    case
      when p_source_kind in ('order', 'waste') then p_source_id
      when ord.order_id is not null then ord.order_id
      else p_source_id
    end
  from (
    select l.order_id
    from app.order_cost_movement_links l
    where p_source_kind not in ('order', 'waste')
      and p_movement_id is not null
      and l.movement_id = p_movement_id
    limit 1
  ) ord
  right join (select 1) _one on true;
$$;

revoke all on function app.piece_effective_source (text, text, bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.adjust_recognized_class (
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_bucket text,
  p_waste_reason text,
  p_report_class text,
  p_qty_delta numeric,
  p_amount_delta numeric,
  p_run_id bigint default null,
  p_at timestamptz default null
) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_qty numeric(20, 6) := coalesce(p_qty_delta, 0);
  v_amt numeric(14, 2) := pg_catalog.round(coalesce(p_amount_delta, 0), 2);
  v_now timestamptz := coalesce(p_at, pg_catalog.clock_timestamp());
begin
  if p_source_kind is null
  or p_source_id is null
  or p_item_id is null
  or p_bucket is null then
    return;
  end if;

  if v_qty = 0 and v_amt = 0 then
    return;
  end if;

  insert into app.recognized_class_amounts (
    source_kind, source_id, item_id, bucket, waste_reason, report_class,
    amount, last_run_id, updated_at
  ) values (
    p_source_kind, p_source_id, p_item_id, p_bucket, p_waste_reason, p_report_class,
    v_amt, p_run_id, v_now
  )
  on conflict on constraint recognized_class_amounts_class_uidx do update set
    amount = pg_catalog.round(recognized_class_amounts.amount + excluded.amount, 2),
    last_run_id = coalesce(excluded.last_run_id, recognized_class_amounts.last_run_id),
    updated_at = excluded.updated_at;

  insert into app.recognized_contribution (
    source_kind, source_id, item_id, bucket, quantity, amount
  ) values (
    p_source_kind, p_source_id, p_item_id, p_bucket, v_qty, v_amt
  )
  on conflict (source_kind, source_id, item_id, bucket) do update set
    quantity = recognized_contribution.quantity + excluded.quantity,
    amount = pg_catalog.round(recognized_contribution.amount + excluded.amount, 2);
end;
$$;

create function app.ensure_source_class_interval (
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_at timestamptz,
  p_pos bigint,
  p_bucket text,
  p_waste_reason text,
  p_report_class text,
  p_operation_id bigint default null
) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_open app.source_classification_intervals;
  v_pos bigint := coalesce(p_pos, 0);
begin
  if p_source_kind not in ('order', 'waste')
  or p_source_id is null
  or p_item_id is null
  or p_at is null
  or p_bucket is null then
    return;
  end if;

  select i.* into v_open
  from app.source_classification_intervals i
  where i.source_kind = p_source_kind
    and i.source_id = p_source_id
    and i.item_id = p_item_id
    and i.effective_to_at is null
  order by i.effective_from_at desc, i.effective_from_pos desc, i.id desc
  limit 1;

  if not found then
    insert into app.source_classification_intervals (
      source_kind, source_id, item_id, effective_from_at, effective_from_pos,
      bucket, waste_reason, report_class, operation_id
    ) values (
      p_source_kind, p_source_id, p_item_id, p_at, v_pos,
      p_bucket, p_waste_reason, p_report_class, p_operation_id
    );
    return;
  end if;

  if row(v_open.bucket, v_open.waste_reason, v_open.report_class)
     is not distinct from row(p_bucket, p_waste_reason, p_report_class) then
    if v_open.operation_id is null
    and (p_at, v_pos) < (v_open.effective_from_at, v_open.effective_from_pos) then
      update app.source_classification_intervals
      set effective_from_at = p_at, effective_from_pos = v_pos
      where id = v_open.id;
    end if;
    return;
  end if;

  if (p_at, v_pos) > (v_open.effective_from_at, v_open.effective_from_pos) then
    update app.source_classification_intervals
    set effective_to_at = p_at, effective_to_pos = v_pos
    where id = v_open.id;

    insert into app.source_classification_intervals (
      source_kind, source_id, item_id, effective_from_at, effective_from_pos,
      bucket, waste_reason, report_class, operation_id
    ) values (
      p_source_kind, p_source_id, p_item_id, p_at, v_pos,
      p_bucket, p_waste_reason, p_report_class, p_operation_id
    );
  else
    update app.source_classification_intervals
    set
      bucket = p_bucket,
      waste_reason = p_waste_reason,
      report_class = p_report_class,
      operation_id = coalesce(p_operation_id, operation_id)
    where id = v_open.id;
  end if;
end;
$$;

create function app.resolve_source_class (
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_at timestamptz,
  p_pos bigint,
  p_fallback_bucket text,
  p_fallback_reason text,
  p_fallback_report text
) returns table (bucket text, waste_reason text, report_class text) language plpgsql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
begin
  if p_source_kind in ('order', 'waste') and p_source_id is not null and p_item_id is not null then
    return query
    select i.bucket, i.waste_reason, i.report_class
    from app.source_classification_intervals i
    where i.source_kind = p_source_kind
      and i.source_id = p_source_id
      and i.item_id = p_item_id
      and (
        p_at is null
        or (i.effective_from_at, i.effective_from_pos) <= (p_at, coalesce(p_pos, 9223372036854775807::bigint))
      )
    order by i.effective_from_at desc, i.effective_from_pos desc, i.id desc
    limit 1;

    if found then
      return;
    end if;
  end if;

  return query select p_fallback_bucket, p_fallback_reason, p_fallback_report;
end;
$$;

create function app.add_recompute_source_diff (
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_bucket text,
  p_waste_reason text,
  p_report_class text,
  p_delta_amount numeric
) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_delta numeric(14, 2) := pg_catalog.round(coalesce(p_delta_amount, 0), 2);
begin
  if p_source_kind not in ('order', 'waste')
  or p_source_id is null
  or p_item_id is null
  or p_bucket is null
  or v_delta = 0 then
    return;
  end if;

  insert into ledger_scratch.recompute_source_diff (
    source_kind, source_id, item_id, bucket, waste_reason, report_class, delta_amount
  ) values (
    p_source_kind, p_source_id, p_item_id, p_bucket, p_waste_reason, p_report_class, v_delta
  )
  on conflict (source_kind, source_id, item_id, bucket, waste_reason, report_class, event_id) do update set
    delta_amount = pg_catalog.round(recompute_source_diff.delta_amount + excluded.delta_amount, 2);
end;
$$;

create function app.compute_dependent_return_vector (
  p_basis_qty numeric,
  p_return_qty numeric,
  p_classes jsonb
) returns table (
  bucket text,
  waste_reason text,
  report_class text,
  basis_amount numeric(14, 2),
  required_amount numeric(14, 2)
) language plpgsql immutable security definer
set
  search_path = '' as $$
declare
  v_total_basis numeric(14, 2) := 0;
  v_total_req numeric(14, 2) := 0;
  v_acc numeric(14, 2) := 0;
  v_last integer := 0;
  v_i integer := 0;
  v_row record;
  v_req numeric(14, 2);
begin
  if p_basis_qty is null or p_basis_qty <= 0 or p_return_qty is null or p_return_qty <= 0 or p_return_qty > p_basis_qty then
    raise exception 'invalid dependent return quantity % against basis %', p_return_qty, p_basis_qty
      using errcode = '22023';
  end if;

  for v_row in
    select
      e.value ->> 'bucket' as b,
      e.value ->> 'waste_reason' as r,
      e.value ->> 'report_class' as c,
      coalesce((e.value ->> 'basis_amount')::numeric(14, 2), 0::numeric(14, 2)) as amt
    from pg_catalog.jsonb_array_elements(coalesce(p_classes, '[]'::jsonb)) e (value)
    order by
      e.value ->> 'bucket' asc,
      coalesce(e.value ->> 'waste_reason', '') asc,
      coalesce(e.value ->> 'report_class', '') asc
  loop
    v_i := v_i + 1;
    v_total_basis := v_total_basis + v_row.amt;
    if v_row.amt <> 0 then
      v_last := v_i;
    end if;
  end loop;

  if p_return_qty = p_basis_qty then
    return query
    select
      (e.value ->> 'bucket')::text,
      (e.value ->> 'waste_reason')::text,
      (e.value ->> 'report_class')::text,
      coalesce((e.value ->> 'basis_amount')::numeric(14, 2), 0::numeric(14, 2)),
      coalesce((e.value ->> 'basis_amount')::numeric(14, 2), 0::numeric(14, 2))
    from pg_catalog.jsonb_array_elements(coalesce(p_classes, '[]'::jsonb)) e (value)
    order by
      e.value ->> 'bucket' asc,
      coalesce(e.value ->> 'waste_reason', '') asc,
      coalesce(e.value ->> 'report_class', '') asc;
    return;
  end if;

  v_total_req := pg_catalog.round(v_total_basis * p_return_qty / p_basis_qty, 2);
  v_i := 0;

  for v_row in
    select
      e.value ->> 'bucket' as b,
      e.value ->> 'waste_reason' as r,
      e.value ->> 'report_class' as c,
      coalesce((e.value ->> 'basis_amount')::numeric(14, 2), 0::numeric(14, 2)) as amt
    from pg_catalog.jsonb_array_elements(coalesce(p_classes, '[]'::jsonb)) e (value)
    order by
      e.value ->> 'bucket' asc,
      coalesce(e.value ->> 'waste_reason', '') asc,
      coalesce(e.value ->> 'report_class', '') asc
  loop
    v_i := v_i + 1;
    if v_row.amt = 0 then
      v_req := 0;
    elsif v_i = v_last then
      v_req := pg_catalog.round(v_total_req - v_acc, 2);
    else
      v_req := pg_catalog.round(v_row.amt * p_return_qty / p_basis_qty, 2);
      v_acc := v_acc + v_req;
    end if;

    bucket := v_row.b;
    waste_reason := v_row.r;
    report_class := v_row.c;
    basis_amount := v_row.amt;
    required_amount := v_req;
    return next;
  end loop;
end;
$$;

revoke all on function app.adjust_recognized_class (
  text,
  text,
  uuid,
  text,
  text,
  text,
  numeric,
  numeric,
  bigint,
  timestamptz
),
app.ensure_source_class_interval (
  text,
  text,
  uuid,
  timestamptz,
  bigint,
  text,
  text,
  text,
  bigint
),
app.resolve_source_class (
  text,
  text,
  uuid,
  timestamptz,
  bigint,
  text,
  text,
  text
),
app.add_recompute_source_diff (text, text, uuid, text, text, text, numeric),
app.compute_dependent_return_vector (numeric, numeric, jsonb)
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Queue maintenance. The trigger is the safety net. Enqueue is the insert path.
-- ============================================================================
create function app.refresh_accounting_queue (p_order_id text) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_has_new boolean;
  v_eff integer;
  v_failed timestamptz;
  v_occurrence timestamptz;
  v_eligible boolean;
  v_was boolean;
begin
  if p_order_id is null then
    return;
  end if;

  perform 1
  from
    app.accounting_queue_stats stats
  where
    stats.id = 1
  for update;

  select
    pg_catalog.bool_or(event.work_generation is null),
    coalesce(max(state.work_generation), 0) + case
      when pg_catalog.bool_or(event.work_generation is null) then 1
      else 0
    end,
    max(state.failed_at)
  into
    v_has_new,
    v_eff,
    v_failed
  from
    app.accounting_work_events event
    left join app.accounting_work_state state on state.order_id = event.order_id
  where
    event.order_id = p_order_id
    and event.processed_at is null;

  v_eligible := v_has_new is not null
  and (
    v_failed is null
    or v_has_new
  );

  select
    queue.eligible
  into v_was
  from
    app.accounting_work_queue queue
  where
    queue.order_id = p_order_id
  for update;

  if not v_eligible then
    delete from app.accounting_work_queue queue
    where
      queue.order_id = p_order_id;

    if coalesce(v_was, false) then
      update app.accounting_queue_stats stats
      set
        eligible_count = stats.eligible_count - 1
      where
        stats.id = 1;
    end if;

    return;
  end if;

  select
    least(latest.ordered_at, owner_row.occurred_at)
  into v_occurrence
  from
    (
      select
        1
    ) as seed
    left join lateral (
      select
        snap.ordered_at
      from
        app.pos_cost_inputs input
        join app.pos_order_snapshots snap on snap.id = input.snapshot_id
      where
        input.order_id = p_order_id
      order by
        input.input_revision desc
      limit
        1
    ) as latest on true
    left join lateral (
      select
        application.occurred_at
      from
        app.order_cost_state head
        join app.order_cost_applications application on application.id = head.owner_application_id
      where
        head.order_id = p_order_id
    ) as owner_row on true;

  insert into
    app.accounting_work_queue (
      order_id,
      occurrence_at,
      has_new,
      eff_generation,
      eligible
    )
  values
    (
      p_order_id,
      v_occurrence,
      v_has_new,
      coalesce(v_eff, 1),
      true
    )
  on conflict (order_id) do update
  set
    occurrence_at = excluded.occurrence_at,
    has_new = excluded.has_new,
    eff_generation = excluded.eff_generation,
    eligible = true;

  if v_was is null then
    update app.accounting_queue_stats stats
    set
      eligible_count = stats.eligible_count + 1
    where
      stats.id = 1;
  end if;
end;
$$;

comment on function app.refresh_accounting_queue (text) is 'Recompute one order''s queue row and adjust eligible_count by one. Locks the stats row, then the queue row.';

revoke all on function app.refresh_accounting_queue (text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.enqueue_accounting_event (
  p_order_id text,
  p_cause text,
  p_source_key text,
  p_cost_input_id bigint,
  p_span_id bigint
) returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  insert into
    app.accounting_work_events (
      order_id,
      cause,
      source_key,
      cost_input_id,
      span_id
    )
  values
    (
      p_order_id,
      p_cause,
      p_source_key,
      p_cost_input_id,
      p_span_id
    )
  on conflict (source_key) do nothing;
end;
$$;

comment on function app.enqueue_accounting_event (text, text, text, bigint, bigint) is 'The insert path for a work event. A duplicate source_key does nothing. The queue refreshes from the event trigger.';

revoke all on function app.enqueue_accounting_event (text, text, text, bigint, bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.trg_refresh_accounting_queue () returns trigger language plpgsql security definer
set
  search_path = '' as $$
begin
  perform app.refresh_accounting_queue (coalesce(new.order_id, old.order_id));

  return null;
end;
$$;

comment on function app.trg_refresh_accounting_queue () is 'Keeps the queue row aligned with work events and work state. Does not insert events.';

revoke all on function app.trg_refresh_accounting_queue ()
from
  public,
  anon,
  authenticated,
  service_role;

create trigger trg_accounting_work_events_queue
after insert or update of processed_at,
work_generation on app.accounting_work_events for each row
execute function app.trg_refresh_accounting_queue ();

create trigger trg_accounting_work_state_queue
after insert or update of failed_at,
work_generation on app.accounting_work_state for each row
execute function app.trg_refresh_accounting_queue ();

create function app.rebuild_accounting_queue () returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_order text;
begin
  perform 1
  from
    app.accounting_queue_stats stats
  where
    stats.id = 1
  for update;

  delete from app.accounting_work_queue;

  update app.accounting_queue_stats stats
  set
    eligible_count = 0
  where
    stats.id = 1;

  for v_order in
    select distinct
      event.order_id
    from
      app.accounting_work_events event
    where
      event.processed_at is null
    order by
      event.order_id
  loop
    perform app.refresh_accounting_queue (v_order);
  end loop;
end;
$$;

comment on function app.rebuild_accounting_queue () is 'Rebuild the queue from unprocessed events. Used once, after the producers are replaced, while the install locks are held.';

revoke all on function app.rebuild_accounting_queue ()
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Replay resume, publish, and the closed-period walker branch.
-- ============================================================================
create function app.replay_note_window () returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  -- The active accounting run context carries the single trusted window_start
  -- chosen after locks; caller-settable session GUCs are no longer used.
  return;
end;
$$;

comment on function app.replay_note_window () is 'Retained no-op stub. The active accounting run context supplies the single trusted restatement window without session GUCs.';

revoke all on function app.replay_note_window ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_cap_waived (p_item_ids uuid[]) returns boolean language plpgsql stable security definer
set
  search_path = '' as $$
begin
  if coalesce(pg_catalog.current_setting('app.replay_frozen', true), '') <> '1' then
    return false;
  end if;

  return not exists (
    select
      1
    from
      ledger_scratch.replay_resume resume
    where
      resume.item_id = any (p_item_ids)
      and resume.checkpoint_id is not null
  );
end;
$$;

comment on function app.replay_cap_waived (uuid[]) is 'True only while a frozen historical input is walked and no usable checkpoint is strictly before that order. A missing checkpoint then does not raise recompute_limit.';

revoke all on function app.replay_cap_waived (uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

-- Literals, not a joined cut. A runtime cut makes the planner hash every
-- sort row; each arm below is an item_id plus occurred_at/id range.
create function app.replay_sort_edge_sql (
  p_item_id uuid,
  p_after_at timestamptz,
  p_after_id bigint,
  p_before_at timestamptz,
  p_before_id bigint,
  p_sibling_ids uuid[]
) returns text language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_siblings text;
  v_join text;
  v_bound text;
  v_where text;
  v_after_id bigint := coalesce(p_after_id, 0);
  v_before_id bigint := coalesce(p_before_id, 0);
begin
  if p_item_id is null
  or p_sibling_ids is null
  or coalesce(pg_catalog.cardinality(p_sibling_ids), 0) = 0 then
    return $none$select null::uuid, null::timestamptz, null::bigint where false$none$;
  end if;

  if p_after_at is not null
  and p_before_at is not null
  and (
    p_after_at > p_before_at
    or (
      p_after_at = p_before_at
      and v_after_id >= v_before_id
    )
  ) then
    return $none$select null::uuid, null::timestamptz, null::bigint where false$none$;
  end if;

  select
    'array[' || pg_catalog.string_agg(
      pg_catalog.quote_literal(sib.id::text) || '::uuid',
      ','
    ) || ']::uuid[]'
  into v_siblings
  from
    (
      select distinct
        sib.id
      from
        pg_catalog.unnest(p_sibling_ids) as sib (id)
      where
        sib.id is not null
        and sib.id <> p_item_id
    ) sib;

  if v_siblings is null then
    return $none$select null::uuid, null::timestamptz, null::bigint where false$none$;
  end if;

  v_bound := pg_catalog.format('%L::uuid as item_id', p_item_id);

  v_where := $w$
    edge.item_id = bound.item_id
    and edge.movement_type in (
      'sort_out'::app.movement_type,
      'sort_in'::app.movement_type,
      'sort_loss'::app.movement_type
    )
    $w$;

  -- Keep the sibling lookup dependent on a qualifying edge. Materializing
  -- the edge alone does not stop the planner from scanning the sibling first.
  v_join := pg_catalog.format(
    $j$
    cross join lateral (
      select sibling.item_id
      from app.stock_movements sibling
      where sibling.item_id = any (%s)
        and sibling.item_id <> edge.item_id
        and sibling.batch_id = edge.batch_id
        and sibling.movement_type in (
          'sort_out'::app.movement_type,
          'sort_in'::app.movement_type,
          'sort_loss'::app.movement_type
        )
      offset 0
    ) sibling
    $j$,
    v_siblings
  );

  -- Use the full chronological key as an index bound, including rows that
  -- share a timestamp with either cut. Materializing the single bound row
  -- drives a parameterized lookup on stock_movements_sort_time_idx even when
  -- table stats are sparse or dead tuples inflate the partial index pages.
  if p_after_at is not null then
    v_bound := v_bound || pg_catalog.format(
      ', %L::timestamptz as after_at, %L::bigint as after_id',
      p_after_at,
      v_after_id
    );
    v_where := v_where || ' and (edge.occurred_at, edge.id) > (bound.after_at, bound.after_id)';
  end if;

  if p_before_at is not null then
    v_bound := v_bound || pg_catalog.format(
      ', %L::timestamptz as before_at, %L::bigint as before_id',
      p_before_at,
      v_before_id
    );
    v_where := v_where || ' and (edge.occurred_at, edge.id) <= (bound.before_at, bound.before_id)';
  end if;

  return pg_catalog.format(
    $q$
    with bound as materialized (
      select %s
    ),
    edge as materialized (
      select edge.item_id, edge.batch_id, edge.occurred_at, edge.id
      from bound
      join app.stock_movements edge
        on %s
    )
    select sibling.item_id, edge.occurred_at, edge.id
    from edge %s
    $q$,
    v_bound,
    v_where,
    v_join
  );
end;
$$;

comment on function app.replay_sort_edge_sql (
  uuid,
  timestamptz,
  bigint,
  timestamptz,
  bigint,
  uuid[]
) is 'SQL for one item''s sort edges in (after key, before key], sibling item_id bound. Null after is no lower bound. Null before is no upper bound. Cuts are literals so the planner range-scans.';

revoke all on function app.replay_sort_edge_sql (
  uuid,
  timestamptz,
  bigint,
  timestamptz,
  bigint,
  uuid[]
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_bounded_sort_edges (
  p_item_id uuid,
  p_after_at timestamptz,
  p_after_id bigint,
  p_before_at timestamptz,
  p_before_id bigint,
  p_sibling_ids uuid[]
) returns table (
  sibling_id uuid,
  occurred_at timestamptz,
  edge_id bigint
) language plpgsql stable security definer
set
  search_path = '' as $$
begin
  sibling_id := null;
  occurred_at := null;
  edge_id := null;

  return query execute app.replay_sort_edge_sql (
    p_item_id,
    p_after_at,
    p_after_id,
    p_before_at,
    p_before_id,
    p_sibling_ids
  );
end;
$$;

comment on function app.replay_bounded_sort_edges (
  uuid,
  timestamptz,
  bigint,
  timestamptz,
  bigint,
  uuid[]
) is 'Sort siblings of one item inside the key window. Both sides are bound by item_id. A cut after every sort reads no frozen edge.';

revoke all on function app.replay_bounded_sort_edges (
  uuid,
  timestamptz,
  bigint,
  timestamptz,
  bigint,
  uuid[]
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.sort_family_ids (p_item_id uuid) returns uuid[] language sql stable security definer
set
  search_path = '' as $$
  -- Resolve the seed first. Sort only the bounded results, so the UUID
  -- order cannot make the planner walk the stock_items primary index.
  with
    seed as materialized (
      select
        item.parent_item_id
      from
        app.stock_items item
      where
        item.id = p_item_id
        and item.parent_item_id is not null
    ),
    family as materialized (
      select
        seed.parent_item_id as id
      from
        seed
      union
      select
        child.id
      from
        app.stock_items child
      where
        child.parent_item_id = p_item_id
      union
      select
        sibling.id
      from
        seed
        cross join lateral (
          select
            item.id
          from
            app.stock_items item
          where
            item.parent_item_id = seed.parent_item_id
            and item.id <> p_item_id
          offset 0
        ) sibling
    )
  select
    coalesce(pg_catalog.array_agg(family.id order by family.id), '{}'::uuid[])
  from
    family;
$$;

comment on function app.sort_family_ids (uuid) is 'Mixed parent and size siblings of one fish item. Posted sorts stay inside this family.';

revoke all on function app.sort_family_ids (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

-- Earliest other resume cut. Null means some partner has no cut, so the
-- lower bound is open. Infinity means there is no partner and nothing to read.
create function app.replay_sort_after_key (p_item_id uuid) returns table (after_at timestamptz, after_id bigint) language plpgsql volatile security definer
set
  search_path = '' as $$
declare
  v_family uuid[] := app.sort_family_ids (p_item_id);
begin
  if not exists (
    select
      1
    from
      ledger_scratch.replay_resume other
    where
      other.item_id = any (v_family)
  ) then
    after_at := 'infinity'::timestamptz;
    after_id := 0;
    return next;
    return;
  end if;

  if exists (
    select
      1
    from
      ledger_scratch.replay_resume other
    where
      other.item_id = any (v_family)
      and other.checkpoint_id is null
  ) then
    after_at := null;
    after_id := null;
    return next;
    return;
  end if;

  select
    other.cut_occurred_at,
    other.max_movement_id
  into
    after_at,
    after_id
  from
    ledger_scratch.replay_resume other
  where
    other.item_id = any (v_family)
    and other.checkpoint_id is not null
  order by
    other.cut_occurred_at,
    other.max_movement_id,
    other.item_id
  limit
    1;

  return next;
end;
$$;

comment on function app.replay_sort_after_key (uuid) is 'Lower key for sort edges that can still straddle a resume cut. Frozen edges before every partner cut are not read.';

revoke all on function app.replay_sort_after_key (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_cut_has_straddle (p_item_id uuid, p_cut_at timestamptz) returns boolean language plpgsql volatile security definer
set
  search_path = '' as $$
declare
  v_partners uuid[];
  v_after_at timestamptz;
begin
  if p_item_id is null or p_cut_at is null then
    return false;
  end if;

  select
    coalesce(
      pg_catalog.array_agg(other.item_id),
      '{}'::uuid[]
    )
  into v_partners
  from
    ledger_scratch.replay_resume other
  where
    other.item_id = any (app.sort_family_ids (p_item_id));

  if coalesce(pg_catalog.cardinality(v_partners), 0) = 0 then
    return false;
  end if;

  select
    bound.after_at
  into
    v_after_at
  from
    app.replay_sort_after_key (p_item_id) bound;

  if v_after_at = 'infinity'::timestamptz then
    return false;
  end if;

  -- A sort straddles on its timestamp: the same instant is inside every cut
  -- taken at that sort. Split the nullable lower bound into two clean range
  -- branches over app.sort_group_items_item_at_batch_idx + batch_item_idx.
  if v_after_at is null then
    return exists (
      select
        1
      from
        app.sort_group_items mine
        join app.sort_group_items partner
          on partner.batch_id = mine.batch_id
         and partner.item_id <> mine.item_id
        join ledger_scratch.replay_resume other
          on other.item_id = partner.item_id
      where
        mine.item_id = p_item_id
        and mine.occurred_at <= p_cut_at
        and partner.item_id = any (v_partners)
        and (
          other.checkpoint_id is null
          or mine.occurred_at > other.cut_occurred_at
        )
    );
  end if;

  return exists (
    select
      1
    from
      app.sort_group_items mine
      join app.sort_group_items partner
        on partner.batch_id = mine.batch_id
       and partner.item_id <> mine.item_id
      join ledger_scratch.replay_resume other
        on other.item_id = partner.item_id
    where
      mine.item_id = p_item_id
      and mine.occurred_at > v_after_at
      and mine.occurred_at <= p_cut_at
      and partner.item_id = any (v_partners)
      and (
        other.checkpoint_id is null
        or mine.occurred_at > other.cut_occurred_at
      )
  );
end;
$$;

comment on function app.replay_cut_has_straddle (uuid, timestamptz) is 'True when a sort on p_item_id is inside this cut and after a partner''s cut. Uses app.sort_group_items bounded by item_id and cut timestamp.';

revoke all on function app.replay_cut_has_straddle (uuid, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_untracked_sort_siblings (p_item_id uuid, p_cut_at timestamptz) returns uuid[] language plpgsql volatile security definer
set
  search_path = '' as $$
declare
  v_family uuid[] := app.sort_family_ids (p_item_id);
  v_missing uuid[];
  v_after_at timestamptz;
  v_found uuid[];
begin
  select
    coalesce(
      pg_catalog.array_agg(family.item_id),
      '{}'::uuid[]
    )
  into v_missing
  from
    pg_catalog.unnest(v_family) as family (item_id)
  where
    not exists (
      select
        1
      from
        ledger_scratch.replay_resume present
      where
        present.item_id = family.item_id
    );

  if coalesce(pg_catalog.cardinality(v_missing), 0) = 0
  or p_cut_at is null then
    return '{}'::uuid[];
  end if;

  select
    bound.after_at
  into
    v_after_at
  from
    app.replay_sort_after_key (p_item_id) bound;

  if v_after_at = 'infinity'::timestamptz then
    return '{}'::uuid[];
  end if;

  if v_after_at is null then
    select
      coalesce(
        pg_catalog.array_agg(distinct partner.item_id),
        '{}'::uuid[]
      )
    into v_found
    from
      app.sort_group_items mine
      join app.sort_group_items partner
        on partner.batch_id = mine.batch_id
       and partner.item_id <> mine.item_id
    where
      mine.item_id = p_item_id
      and mine.occurred_at <= p_cut_at
      and partner.item_id = any (v_missing)
      and exists (
        select
          1
        from
          ledger_scratch.replay_resume other
        where
          other.item_id = any (v_family)
          and (
            other.checkpoint_id is null
            or mine.occurred_at > other.cut_occurred_at
          )
      );
  else
    select
      coalesce(
        pg_catalog.array_agg(distinct partner.item_id),
        '{}'::uuid[]
      )
    into v_found
    from
      app.sort_group_items mine
      join app.sort_group_items partner
        on partner.batch_id = mine.batch_id
       and partner.item_id <> mine.item_id
    where
      mine.item_id = p_item_id
      and mine.occurred_at > v_after_at
      and mine.occurred_at <= p_cut_at
      and partner.item_id = any (v_missing)
      and exists (
        select
          1
        from
          ledger_scratch.replay_resume other
        where
          other.item_id = any (v_family)
          and (
            other.checkpoint_id is null
            or mine.occurred_at > other.cut_occurred_at
          )
      );
  end if;

  return coalesce(v_found, '{}'::uuid[]);
end;
$$;

comment on function app.replay_untracked_sort_siblings (uuid, timestamptz) is 'Family items on a sort that is exposed by a partner cut and are not in the resume set yet.';

revoke all on function app.replay_untracked_sort_siblings (uuid, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_posted_sort_siblings (p_members uuid[], p_pending_ids uuid[]) returns uuid[] language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_member uuid;
  v_cut_at timestamptz;
  v_cut_id bigint;
  v_targets uuid[];
  v_member_targets uuid[];
  v_found uuid[] := '{}'::uuid[];
  v_add uuid[];
begin
  if p_members is null or p_pending_ids is null then
    return '{}'::uuid[];
  end if;

  select
    coalesce(
      pg_catalog.array_agg(distinct t.item_id),
      '{}'::uuid[]
    )
  into v_targets
  from
    pg_catalog.unnest(p_pending_ids) as t (item_id)
  where
    t.item_id is not null
    and t.item_id <> all (p_members);

  if coalesce(pg_catalog.cardinality(v_targets), 0) = 0 then
    return '{}'::uuid[];
  end if;

  for v_member in
    select distinct
      t.item_id
    from
      pg_catalog.unnest(p_members) as t (item_id)
    where
      t.item_id is not null
  loop
    select
      coalesce(
        pg_catalog.array_agg(distinct t.item_id),
        '{}'::uuid[]
      )
    into v_member_targets
    from
      pg_catalog.unnest(v_targets) as t (item_id)
    where
      t.item_id = any (app.sort_family_ids (v_member));

    if coalesce(pg_catalog.cardinality(v_member_targets), 0) = 0 then
      continue;
    end if;

    v_cut_at := null;
    v_cut_id := null;

    select
      checkpoint.cut_occurred_at,
      checkpoint.max_movement_id
    into
      v_cut_at,
      v_cut_id
    from
      app.replay_checkpoints checkpoint
    where
      checkpoint.item_id = v_member
      and not exists (
        select
          1
        from
          app.replay_checkpoint_invalidations invalidation
        where
          invalidation.checkpoint_id = checkpoint.id
      )
    order by
      checkpoint.cut_occurred_at desc,
      checkpoint.id desc
    limit
      1;

    select
      coalesce(
        pg_catalog.array_agg(distinct edge.sibling_id),
        '{}'::uuid[]
      )
    into v_add
    from
      app.replay_bounded_sort_edges (
        v_member,
        v_cut_at,
        v_cut_id,
        null::timestamptz,
        null::bigint,
        v_member_targets
      ) edge
    where
      edge.sibling_id <> all (p_members);

    v_found := v_found || coalesce(v_add, '{}'::uuid[]);
  end loop;

  select
    coalesce(
      pg_catalog.array_agg(distinct t.item_id),
      '{}'::uuid[]
    )
  into v_found
  from
    pg_catalog.unnest(v_found) as t (item_id)
  where
    t.item_id is not null;

  return v_found;
end;
$$;

comment on function app.replay_posted_sort_siblings (uuid[], uuid[]) is 'Posted sort siblings of p_members that also appear in the pending set. Reads only sort edges after each member''s latest valid certified cut, bound by item_id.';

revoke all on function app.replay_posted_sort_siblings (uuid[], uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.recompute_item_set (p_item_ids uuid[]) returns uuid[] language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_set uuid[];
  v_next uuid[];
  v_guard integer := 0;
  v_seed uuid;
  v_family uuid[];
  v_cut_at timestamptz;
  v_cut_id bigint;
  v_sort_add uuid[];
begin
  select
    coalesce(
      pg_catalog.array_agg(
        distinct t.item_id
        order by
          t.item_id
      ),
      '{}'::uuid[]
    )
  into v_set
  from
    pg_catalog.unnest(p_item_ids) as t (item_id)
  where
    t.item_id is not null;

  loop
    v_guard := v_guard + 1;

    if v_guard > 1000 then
      raise exception 'recompute result is out of range'
        using errcode = '22023';
    end if;

    -- Materialize the catalog lookups before ordering the deduplicated
    -- result. Each child lookup stays bound to one parent.
    with
      seeds as materialized (
        select
          item.id,
          item.parent_item_id,
          item.kind
        from
          app.stock_items item
        where
          item.id = any (v_set)
      ),
      found as materialized (
        select
          seed.parent_item_id as item_id
        from
          seeds seed
        where
          seed.parent_item_id is not null
        union
        select
          child.id
        from
          seeds seed
          cross join lateral (
            select
              item.id
            from
              app.stock_items item
            where
              item.parent_item_id = coalesce(
                seed.parent_item_id,
                case
                  when seed.kind = 'fish_mixed' then seed.id
                  else null
                end
              )
            offset 0
          ) child
      )
    select
      coalesce(pg_catalog.array_agg(found.item_id order by found.item_id), '{}'::uuid[])
    into v_next
    from
      found;

    -- Sort partners after each seed's certified cut. The cut is a literal
    -- inside replay_bounded_sort_edges, so frozen edges are not scanned.
    for v_seed in
      select
        t.item_id
      from
        pg_catalog.unnest(v_set) as t (item_id)
    loop
      select
        coalesce(
          pg_catalog.array_agg(f.item_id),
          '{}'::uuid[]
        )
      into v_family
      from
        pg_catalog.unnest(app.sort_family_ids (v_seed)) as f (item_id)
      where
        f.item_id <> all (v_set)
        and f.item_id <> all (v_next);

      if coalesce(pg_catalog.cardinality(v_family), 0) = 0 then
        continue;
      end if;

      v_cut_at := null;
      v_cut_id := null;

      select
        checkpoint.cut_occurred_at,
        checkpoint.max_movement_id
      into
        v_cut_at,
        v_cut_id
      from
        app.replay_checkpoints checkpoint
      where
        checkpoint.item_id = v_seed
        and not exists (
          select
            1
          from
            app.replay_checkpoint_invalidations invalidation
          where
            invalidation.checkpoint_id = checkpoint.id
        )
      order by
        checkpoint.cut_occurred_at desc,
        checkpoint.id desc
      limit
        1;

      select
        coalesce(
          pg_catalog.array_agg(distinct edge.sibling_id),
          '{}'::uuid[]
        )
      into v_sort_add
      from
        app.replay_bounded_sort_edges (
          v_seed,
          v_cut_at,
          v_cut_id,
          null::timestamptz,
          null::bigint,
          v_family
        ) edge;

      v_next := v_next || coalesce(v_sort_add, '{}'::uuid[]);
    end loop;

    exit when v_next <@ v_set;

    select
      coalesce(
        pg_catalog.array_agg(
          distinct grown.item_id
          order by
            grown.item_id
        ),
        '{}'::uuid[]
      )
    into v_set
    from
      (
        select
          t.item_id
        from
          pg_catalog.unnest(v_set) as t (item_id)
        union
        select
          t.item_id
        from
          pg_catalog.unnest(v_next) as t (item_id)
      ) as grown;
  end loop;

  return v_set;
end;
$$;

comment on function app.recompute_item_set (uuid[]) is 'Catalog parent/child plus posted sort edges after each item''s latest valid certified cut. Sibling sorts are bound by item_id and the cut key, so frozen history is not scanned.';

revoke all on function app.recompute_item_set (uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_sort_members (p_item_id uuid, p_pending jsonb) returns uuid[] language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_members uuid[];
  v_pending_ids uuid[];
  v_add uuid[];
begin
  if p_item_id is null then
    return '{}'::uuid[];
  end if;

  -- No pending row means no effect boundary. Historical sort edges cannot
  -- change that, so they are not read.
  if p_pending is null
  or pg_catalog.jsonb_typeof(p_pending) <> 'array'
  or pg_catalog.jsonb_array_length(p_pending) = 0 then
    return array[p_item_id];
  end if;

  select
    coalesce(
      pg_catalog.array_agg(distinct (elem.value ->> 'item_id')::uuid),
      '{}'::uuid[]
    )
  into v_pending_ids
  from
    pg_catalog.jsonb_array_elements(p_pending) as elem (value)
  where
    (elem.value ->> 'item_id')::uuid is not null;

  v_members := array[p_item_id];

  -- Pending edges and posted edges must close together. Exhausting one
  -- kind first drops pending edges that are only reachable through a
  -- posted sibling.
  loop
    select
      pg_catalog.array_agg(distinct (other.value ->> 'item_id')::uuid)
    into v_add
    from
      pg_catalog.jsonb_array_elements(p_pending) as edge (value)
      join pg_catalog.jsonb_array_elements(p_pending) as other (value) on other.value ->> 'batch_id' = edge.value ->> 'batch_id'
      and (other.value ->> 'item_id')::uuid <> (edge.value ->> 'item_id')::uuid
    where
      coalesce(edge.value ->> 'batch_id', '') <> ''
      and edge.value ->> 'movement_type' in ('sort_out', 'sort_in', 'sort_loss')
      and other.value ->> 'movement_type' in ('sort_out', 'sort_in', 'sort_loss')
      and (edge.value ->> 'item_id')::uuid = any (v_members)
      and (other.value ->> 'item_id')::uuid <> all (v_members);

    v_add := coalesce(v_add, '{}'::uuid[]) || coalesce(
      app.replay_posted_sort_siblings (v_members, v_pending_ids),
      '{}'::uuid[]
    );

    exit when pg_catalog.cardinality(v_add) = 0;

    v_members := v_members || v_add;
  end loop;

  return v_members;
end;
$$;

comment on function app.replay_sort_members (uuid, jsonb) is 'The pending sort component of one item. Empty pending returns only that item. Otherwise pending sort edges and posted sort edges among pending items, using the sort-edge index.';

revoke all on function app.replay_sort_members (uuid, jsonb)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_bind_resume (
  p_item_ids uuid[],
  p_pending jsonb,
  p_apply_probe_override boolean default true
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_item uuid;
  v_pending_min timestamptz;
  v_order_at timestamptz;
  v_before_sort_at timestamptz;
  v_cut_before_at timestamptz;
  v_frozen boolean;
  v_probe_enabled boolean := app.replay_probe_is_enabled ();
  v_override_mode text := 'none';
  v_forced_cuts jsonb := '{}'::jsonb;
  v_forced_cp_id bigint;
  v_checkpoint record;
  v_suffix_min timestamptz;
  v_anchor_count bigint;
  v_restored_cnt bigint := 0;
  v_use boolean;
  v_plan text;
  v_line text;
  v_members uuid[];
  v_pending_ids uuid[];
  v_component_plan text := '';
  v_guard integer := 0;
  v_found boolean;
  v_cut_at timestamptz;
  v_cut_id bigint;
  v_edge_sql text;
begin
  v_frozen := coalesce(pg_catalog.current_setting('app.replay_frozen', true), '') = '1';

  if v_frozen
  and coalesce(pg_catalog.current_setting('app.replay_order_at', true), '') <> '' then
    v_order_at := pg_catalog.current_setting('app.replay_order_at', true)::timestamptz;
  end if;

  v_before_sort_at := nullif(
    coalesce(pg_catalog.current_setting('app.replay_before_sort_at', true), ''),
    ''
  )::timestamptz;

  v_cut_before_at := nullif(
    coalesce(pg_catalog.current_setting('app.replay_cut_before_at', true), ''),
    ''
  )::timestamptz;

  if p_apply_probe_override then
    select
      ov.mode,
      ov.forced_cuts
    into
      v_override_mode,
      v_forced_cuts
    from
      app.replay_probe_active_override () ov;
  end if;

  if p_pending is null
  or pg_catalog.jsonb_typeof(p_pending) <> 'array'
  or pg_catalog.jsonb_array_length(p_pending) = 0 then
    v_component_plan := 'skipped';
  elsif v_probe_enabled then
    select
      coalesce(
        pg_catalog.array_agg(distinct (elem.value ->> 'item_id')::uuid),
        '{}'::uuid[]
      )
    into v_pending_ids
    from
      pg_catalog.jsonb_array_elements(p_pending) as elem (value)
    where
      (elem.value ->> 'item_id')::uuid is not null;

    -- Explain the production sort-edge statement. The cut is a literal so
    -- the plan is the range scan replay_posted_sort_siblings runs.
    select
      t.item_id
    into v_item
    from
      pg_catalog.unnest(p_item_ids) as t (item_id)
    where
      t.item_id is not null
    order by
      t.item_id
    limit
      1;

    v_cut_at := null;
    v_cut_id := null;

    select
      checkpoint.cut_occurred_at,
      checkpoint.max_movement_id
    into
      v_cut_at,
      v_cut_id
    from
      app.replay_checkpoints checkpoint
    where
      checkpoint.item_id = v_item
      and not exists (
        select
          1
        from
          app.replay_checkpoint_invalidations invalidation
        where
          invalidation.checkpoint_id = checkpoint.id
      )
    order by
      checkpoint.cut_occurred_at desc,
      checkpoint.id desc
    limit
      1;

    v_edge_sql := app.replay_sort_edge_sql (
      v_item,
      v_cut_at,
      v_cut_id,
      null::timestamptz,
      null::bigint,
      v_pending_ids
    );

    for v_line in execute 'explain (analyze, buffers) ' || v_edge_sql
    loop
      v_component_plan := v_component_plan || v_line || e'\n';
    end loop;
  end if;

  if v_probe_enabled then
    perform pg_catalog.set_config('app.replay_component_plan', v_component_plan, true);
  end if;

  if v_override_mode = 'forced_full' then
    insert into
      ledger_scratch.replay_resume (item_id)
    select distinct
      t.item_id
    from
      pg_catalog.unnest(p_item_ids) as t (item_id)
    where
      t.item_id is not null
    order by
      t.item_id;
    return;
  end if;

  for v_item in
    select distinct
      t.item_id
    from
      pg_catalog.unnest(p_item_ids) as t (item_id)
    where
      t.item_id is not null
    order by
      t.item_id
  loop
    v_use := false;
    v_checkpoint := null;

    -- The effect boundary is the earliest pending row of this item's sort
    -- component. Empty pending has no boundary, so historical sort edges
    -- are not read. Posted sort edges are used only to join pending items.
    v_members := app.replay_sort_members (v_item, p_pending);

    select
      min((elem.value ->> 'occurred_at')::timestamptz)
    into v_pending_min
    from
      pg_catalog.jsonb_array_elements(coalesce(p_pending, '[]'::jsonb)) as elem (value)
    where
      (elem.value ->> 'item_id')::uuid = any (v_members);

    if v_override_mode = 'forced_cut'
    and v_forced_cuts ? v_item::text then
      if pg_catalog.jsonb_typeof(v_forced_cuts -> v_item::text) <> 'null' then
        v_forced_cp_id := (v_forced_cuts ->> v_item::text)::bigint;

        select
          checkpoint.*
        into v_checkpoint
        from
          app.replay_checkpoints checkpoint
        where
          checkpoint.id = v_forced_cp_id
          and checkpoint.item_id = v_item;

        if not found then
          raise exception 'forced cut checkpoint % not found for item %', v_forced_cp_id, v_item
            using errcode = '22023';
        end if;

        if exists (
          select
            1
          from
            app.replay_checkpoint_invalidations invalidation
          where
            invalidation.checkpoint_id = v_checkpoint.id
        ) then
          raise exception 'forced cut checkpoint % is invalidated', v_checkpoint.id
            using errcode = '22023';
        end if;

        if v_before_sort_at is not null
        and v_checkpoint.cut_occurred_at >= v_before_sort_at then
          raise exception 'forced cut checkpoint % is at or after before_sort_at', v_checkpoint.id
            using errcode = '22023';
        end if;

        if v_cut_before_at is not null
        and v_checkpoint.cut_occurred_at >= v_cut_before_at then
          raise exception 'forced cut checkpoint % is at or after cut_before_at', v_checkpoint.id
            using errcode = '22023';
        end if;

        if v_pending_min is not null
        and v_checkpoint.cut_occurred_at >= v_pending_min then
          raise exception 'forced cut checkpoint % is at or after pending movement', v_checkpoint.id
            using errcode = '22023';
        end if;

        if v_frozen
        and v_order_at is not null
        and v_checkpoint.cut_occurred_at >= v_order_at then
          raise exception 'forced cut checkpoint % is at or after frozen order instant', v_checkpoint.id
            using errcode = '22023';
        end if;

        v_anchor_count := app.replay_anchor_count (
          v_item,
          null,
          v_checkpoint.cut_occurred_at,
          null
        );

        if v_anchor_count is distinct from v_checkpoint.anchor_count then
          raise exception 'forced cut checkpoint % fails anchor count eligibility', v_checkpoint.id
            using errcode = '22023';
        end if;

        with cut as materialized (
          select
            v_item as item_id,
            v_checkpoint.cut_occurred_at as cut_at,
            v_checkpoint.max_movement_id as max_id
        )
        select
          least(
            (
              select min(sm.occurred_at)
              from cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            ),
            (
              select min(sm.occurred_at)
              from cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and sm.id > cut.max_id
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            ),
            app.replay_anchor_bound_at (v_item, v_checkpoint.cut_occurred_at, true)
          )
        into v_suffix_min;

        if v_suffix_min is not null
        and v_suffix_min <= v_checkpoint.cut_occurred_at then
          raise exception 'forced cut checkpoint % fails suffix watermark eligibility', v_checkpoint.id
            using errcode = '22023';
        end if;

        v_use := true;
      end if;
    else
      for v_checkpoint in
        select
          checkpoint.*
        from
          app.replay_checkpoints checkpoint
        where
          checkpoint.item_id = v_item
          and (v_before_sort_at is null or checkpoint.cut_occurred_at < v_before_sort_at)
          and (v_cut_before_at is null or checkpoint.cut_occurred_at < v_cut_before_at)
          and not exists (
            select
              1
            from
              app.replay_checkpoint_invalidations invalidation
            where
              invalidation.checkpoint_id = checkpoint.id
          )
        order by
          checkpoint.cut_occurred_at desc,
          checkpoint.id desc
      loop
        if v_pending_min is not null
        and v_checkpoint.cut_occurred_at >= v_pending_min then
          continue;
        end if;

        if v_frozen
        and v_order_at is not null
        and v_checkpoint.cut_occurred_at >= v_order_at then
          continue;
        end if;

        v_anchor_count := app.replay_anchor_count (
          v_item,
          null,
          v_checkpoint.cut_occurred_at,
          null
        );

        if v_anchor_count is distinct from v_checkpoint.anchor_count then
          continue;
        end if;

        with cut as materialized (
          select
            v_item as item_id,
            v_checkpoint.cut_occurred_at as cut_at,
            v_checkpoint.max_movement_id as max_id
        )
        select
          least(
            (
              select min(sm.occurred_at)
              from cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            ),
            (
              select min(sm.occurred_at)
              from cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and sm.id > cut.max_id
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            ),
            app.replay_anchor_bound_at (v_item, v_checkpoint.cut_occurred_at, true)
          )
        into v_suffix_min;

        if v_suffix_min is null
        or v_suffix_min > v_checkpoint.cut_occurred_at then
          v_use := true;
          exit;
        end if;
      end loop;
    end if;

    if v_use then
      insert into
        ledger_scratch.replay_resume (
          item_id,
          checkpoint_id,
          cut_occurred_at,
          max_movement_id,
          on_hand_qty,
          on_hand_value,
          avg_cost,
          cost_known,
          has_uncovered_deficit,
          digest
        )
      values
        (
          v_item,
          v_checkpoint.id,
          v_checkpoint.cut_occurred_at,
          v_checkpoint.max_movement_id,
          v_checkpoint.on_hand_qty,
          v_checkpoint.on_hand_value,
          v_checkpoint.avg_cost,
          v_checkpoint.cost_known,
          v_checkpoint.has_uncovered_deficit,
          v_checkpoint.digest
        );

      -- The probe records this insert, not a later EXPLAIN of a different
      -- query. ANALYZE runs the insert once and returns its plan and buffers.
      if v_probe_enabled then
        v_plan := '';

        for v_line in execute format(
          $explain$
          explain (analyze, buffers, format text)
          insert into ledger_scratch.recompute_def (
            movement_id,
            item_id,
            qty_uncovered,
            provisional_unit_cost,
            value_uncovered,
            occurred_at,
            ord_class,
            event_position,
            piece_position
          )
          select
            deficit.movement_id,
            deficit.item_id,
            deficit.qty_uncovered,
            deficit.provisional_unit_cost,
            deficit.value_uncovered,
            deficit.occurred_at,
            deficit.ord_class,
            deficit.event_position,
            deficit.piece_position
          from app.replay_checkpoint_deficits deficit
          where deficit.checkpoint_id = %s
          $explain$,
          v_checkpoint.id
        )
        loop
          v_plan := v_plan || v_line || e'\n';
        end loop;

        insert into
          ledger_scratch.replay_restore_plan (checkpoint_id, plan, buffers)
        values
          (
            v_checkpoint.id,
            v_plan,
            app.replay_plan_shared_buffers (v_plan)
          )
        on conflict (checkpoint_id) do update
        set
          plan = excluded.plan,
          buffers = excluded.buffers;
      else
        insert into
          ledger_scratch.recompute_def (
            movement_id,
            item_id,
            qty_uncovered,
            provisional_unit_cost,
            value_uncovered,
            occurred_at,
            ord_class,
            event_position,
            piece_position
          )
        select
          deficit.movement_id,
          deficit.item_id,
          deficit.qty_uncovered,
          deficit.provisional_unit_cost,
          deficit.value_uncovered,
          deficit.occurred_at,
          deficit.ord_class,
          deficit.event_position,
          deficit.piece_position
        from
          app.replay_checkpoint_deficits deficit
        where
          deficit.checkpoint_id = v_checkpoint.id;
      end if;
    else
      insert into
        ledger_scratch.replay_resume (item_id)
      values
        (v_item);
    end if;
  end loop;

  if v_override_mode = 'forced_cut' then
    if exists (
      select
        1
      from
        ledger_scratch.replay_resume resume
      where
        resume.checkpoint_id is not null
        and app.replay_cut_has_straddle (
          resume.item_id,
          resume.cut_occurred_at
        )
    ) then
      raise exception 'forced cut violates sort coherence'
        using errcode = '22023';
    end if;
    return;
  end if;

  -- A sort output can resume while its input cannot: the new purchase is on
  -- the input, before the sort, so the output's own suffix is empty. Walking
  -- only the input reprices the sort and leaves the output at the old value.
  -- Repeat demotion until no sort straddles any cut in the component. A newly
  -- exposed sort adds every item it touches to the candidates. Each fallback
  -- cut must pass the same suffix watermark as the bind loop.
  loop
    exit when not exists (
      select
        1
      from
        ledger_scratch.replay_resume a
        join ledger_scratch.replay_resume b
          on b.item_id = any (app.sort_family_ids (a.item_id))
      where
        a.checkpoint_id is not null
        and (
          b.checkpoint_id is null
          or a.cut_occurred_at > b.cut_occurred_at
        )
    );

    v_guard := v_guard + 1;

    if v_guard > 1000 then
      raise exception 'recompute result is out of range'
        using errcode = '22023';
    end if;

    insert into
      ledger_scratch.replay_resume (item_id)
    select distinct
      sibling.item_id
    from
      ledger_scratch.replay_resume resume
      cross join lateral pg_catalog.unnest(
        app.replay_untracked_sort_siblings (
          resume.item_id,
          resume.cut_occurred_at
        )
      ) as sibling (item_id)
    where
      resume.checkpoint_id is not null
    on conflict (item_id) do nothing;

    v_found := false;

    for v_item in
      select
        resume.item_id
      from
        ledger_scratch.replay_resume resume
      where
        resume.checkpoint_id is not null
        and app.replay_cut_has_straddle (
          resume.item_id,
          resume.cut_occurred_at
        )
    loop
      v_found := true;
      v_use := false;
      v_checkpoint := null;

      for v_checkpoint in
        select
          checkpoint.*
        from
          app.replay_checkpoints checkpoint
        where
          checkpoint.item_id = v_item
          and (v_before_sort_at is null or checkpoint.cut_occurred_at < v_before_sort_at)
          and (v_cut_before_at is null or checkpoint.cut_occurred_at < v_cut_before_at)
          and not exists (
            select
              1
            from
              app.replay_checkpoint_invalidations invalidation
            where
              invalidation.checkpoint_id = checkpoint.id
          )
          and not app.replay_cut_has_straddle (
            v_item,
            checkpoint.cut_occurred_at
          )
        order by
          checkpoint.cut_occurred_at desc,
          checkpoint.id desc
      loop
        v_members := app.replay_sort_members (v_item, p_pending);

        select
          min((elem.value ->> 'occurred_at')::timestamptz)
        into v_pending_min
        from
          pg_catalog.jsonb_array_elements(coalesce(p_pending, '[]'::jsonb)) as elem (value)
        where
          (elem.value ->> 'item_id')::uuid = any (v_members);

        if v_pending_min is not null
        and v_checkpoint.cut_occurred_at >= v_pending_min then
          continue;
        end if;

        if v_frozen
        and v_order_at is not null
        and v_checkpoint.cut_occurred_at >= v_order_at then
          continue;
        end if;

        v_anchor_count := app.replay_anchor_count (
          v_item,
          null,
          v_checkpoint.cut_occurred_at,
          null
        );

        if v_anchor_count is distinct from v_checkpoint.anchor_count then
          continue;
        end if;

        with cut as materialized (
          select
            v_item as item_id,
            v_checkpoint.cut_occurred_at as cut_at,
            v_checkpoint.max_movement_id as max_id
        )
        select
          least(
            (
              select min(sm.occurred_at)
              from cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            ),
            (
              select min(sm.occurred_at)
              from cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and sm.id > cut.max_id
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            ),
            app.replay_anchor_bound_at (v_item, v_checkpoint.cut_occurred_at, true)
          )
        into v_suffix_min;

        if v_suffix_min is not null
        and v_suffix_min <= v_checkpoint.cut_occurred_at then
          continue;
        end if;

        v_use := true;
        exit;
      end loop;

    delete from ledger_scratch.replay_restore_plan stored
    where
      stored.checkpoint_id = (
        select
          resume.checkpoint_id
        from
          ledger_scratch.replay_resume resume
        where
          resume.item_id = v_item
      );

    delete from ledger_scratch.recompute_def deficit
    where
      deficit.item_id = v_item;

    if v_use then
      update ledger_scratch.replay_resume
      set
        checkpoint_id = v_checkpoint.id,
        cut_occurred_at = v_checkpoint.cut_occurred_at,
        max_movement_id = v_checkpoint.max_movement_id,
        on_hand_qty = v_checkpoint.on_hand_qty,
        on_hand_value = v_checkpoint.on_hand_value,
        avg_cost = v_checkpoint.avg_cost,
        cost_known = v_checkpoint.cost_known,
        has_uncovered_deficit = v_checkpoint.has_uncovered_deficit,
        digest = v_checkpoint.digest
      where
        item_id = v_item;

      if v_probe_enabled then
        v_plan := '';

        for v_line in execute format(
          $explain$
          explain (analyze, buffers, format text)
          insert into ledger_scratch.recompute_def (
            movement_id,
            item_id,
            qty_uncovered,
            provisional_unit_cost,
            value_uncovered,
            occurred_at,
            ord_class,
            event_position,
            piece_position
          )
          select
            deficit.movement_id,
            deficit.item_id,
            deficit.qty_uncovered,
            deficit.provisional_unit_cost,
            deficit.value_uncovered,
            deficit.occurred_at,
            deficit.ord_class,
            deficit.event_position,
            deficit.piece_position
          from app.replay_checkpoint_deficits deficit
          where deficit.checkpoint_id = %s
          $explain$,
          v_checkpoint.id
        )
        loop
          v_plan := v_plan || v_line || e'\n';
        end loop;

        insert into
          ledger_scratch.replay_restore_plan (checkpoint_id, plan, buffers)
        values
          (
            v_checkpoint.id,
            v_plan,
            app.replay_plan_shared_buffers (v_plan)
          )
        on conflict (checkpoint_id) do update
        set
          plan = excluded.plan,
          buffers = excluded.buffers;
      else
        insert into
          ledger_scratch.recompute_def (
            movement_id,
            item_id,
            qty_uncovered,
            provisional_unit_cost,
            value_uncovered,
            occurred_at,
            ord_class,
            event_position,
            piece_position
          )
        select
          deficit.movement_id,
          deficit.item_id,
          deficit.qty_uncovered,
          deficit.provisional_unit_cost,
          deficit.value_uncovered,
          deficit.occurred_at,
          deficit.ord_class,
          deficit.event_position,
          deficit.piece_position
        from
          app.replay_checkpoint_deficits deficit
        where
          deficit.checkpoint_id = v_checkpoint.id;
      end if;
    else
      update ledger_scratch.replay_resume
      set
        checkpoint_id = null,
        cut_occurred_at = null,
        max_movement_id = null,
        on_hand_qty = 0,
        on_hand_value = 0,
        avg_cost = 0,
        cost_known = false,
        has_uncovered_deficit = false,
        digest = null
      where
        item_id = v_item;
    end if;
    end loop;

    exit when not v_found;
  end loop;

  select count(*)
  into v_restored_cnt
  from (
    select 1
    from ledger_scratch.recompute_def
    limit 256
  ) sample;

  if v_restored_cnt >= 256 then
    analyze ledger_scratch.recompute_def;
  end if;
end;
$$;

comment on function app.replay_bind_resume (uuid[], jsonb, boolean) is 'Choose one usable checkpoint per item whose cut is strictly before that item''s own effect. The effect is the earliest pending row in the item''s sort component. Empty pending skips historical sort edges. Posted sort edges join only pending items after each member''s certified cut, bound by item_id. A checkpoint that fails the anchor count or the suffix test is skipped. Demotion repeats until no sort straddles a cut in the component, reading only edges after the earliest partner cut. Each newly exposed sort adds its items to the candidates. Each fallback cut passes the same suffix watermark as the bind loop.';

revoke all on function app.replay_bind_resume (uuid[], jsonb, boolean)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_apply_closed_period (
  p_movement_id bigint,
  p_item_id uuid,
  p_occurred_at timestamptz,
  p_quantity numeric,
  p_unit_cost numeric,
  p_total_cost numeric,
  p_is_pending boolean,
  p_line_key integer,
  p_shift_id text,
  p_source_type text,
  p_source_id text,
  p_note text
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_qty numeric(20, 6);
  v_value numeric(14, 2);
  v_avg numeric(20, 6);
  v_out numeric(20, 6);
  v_normal_qty numeric(20, 6);
  v_prov_qty numeric(20, 6);
  v_normal_cost numeric(14, 2);
  v_prov_cost numeric(14, 2);
  v_prov_unit numeric(20, 6);
  v_ord integer;
  v_event bigint;
  v_piece integer;
begin
  if exists (
    select
      1
    from
      app.stock_movements sm
    where
      sm.id = p_movement_id
      and (sm.cover_inflow_movement_id is not null or sm.settlement_event_id is not null)
  ) then
    return;
  end if;

  if p_quantity > 0 then
    perform app.replay_inflow (
      p_movement_id,
      p_item_id,
      'closed_period'::app.movement_type,
      p_occurred_at,
      p_quantity,
      p_unit_cost,
      p_total_cost,
      p_is_pending,
      p_line_key,
      p_shift_id,
      p_source_type,
      p_source_id,
      p_note
    );
  elsif p_quantity < 0 then
    -- A stored total has to stay the effect base. The ordinary forced-total
    -- path would consume the whole quantity and skip the deficit.
    if p_is_pending then
      perform app.replay_outflow (
        p_movement_id,
        p_item_id,
        'closed_period'::app.movement_type,
        p_occurred_at,
        -p_quantity,
        null,
        p_is_pending,
        p_line_key,
        p_shift_id,
        p_source_type,
        p_source_id,
        p_note
      );
    else
      select
        b.on_hand_qty
      into v_qty
      from
        ledger_scratch.recompute_bal b
      where
        b.item_id = p_item_id;

      v_qty := coalesce(v_qty, 0);
      v_out := -p_quantity;
      v_normal_qty := least(v_out, greatest(v_qty, 0::numeric));
      v_prov_qty := v_out - v_normal_qty;

      if v_prov_qty > 0
      and v_out > 0 then
        v_prov_cost := pg_catalog.round(p_total_cost * v_prov_qty / v_out, 2);
      else
        v_prov_cost := 0;
      end if;

      v_normal_cost := p_total_cost - v_prov_cost;
      v_prov_cost := app.assert_recompute_range (v_prov_cost, 2, true);
      v_normal_cost := app.assert_recompute_range (v_normal_cost, 2, true);

      select
        coalesce(q.ord_class, 0),
        q.event_position,
        coalesce(q.piece_position, 0)
      into
        v_ord,
        v_event,
        v_piece
      from
        ledger_scratch.recompute_row q
      where
        q.movement_id = p_movement_id;

      v_ord := coalesce(v_ord, 0);
      v_event := coalesce(v_event, p_movement_id);
      v_piece := coalesce(v_piece, 0);

      insert into
        ledger_scratch.recompute_effect (
          movement_id,
          item_id,
          movement_type,
          base_total,
          unit_cost,
          cover_total,
          opened_deficit_qty,
          opened_deficit_value
        )
      values
        (
          p_movement_id,
          p_item_id,
          'closed_period'::app.movement_type,
          v_normal_cost + v_prov_cost,
          case
            when p_quantity = 0 then 0
            else app.assert_recompute_range (abs(pg_catalog.round(p_total_cost / p_quantity, 6)), 6, false)
          end,
          0,
          v_prov_qty,
          abs(v_prov_cost)
        );

      if v_prov_qty > 0 then
        v_prov_unit := app.assert_recompute_range (abs(v_prov_cost) / v_prov_qty, 6, false);

        insert into
          ledger_scratch.recompute_def (
            movement_id,
            item_id,
            qty_uncovered,
            provisional_unit_cost,
            value_uncovered,
            occurred_at,
            ord_class,
            event_position,
            piece_position,
            dirty
          )
        values
          (
            p_movement_id,
            p_item_id,
            v_prov_qty,
            v_prov_unit,
            abs(v_prov_cost),
            p_occurred_at,
            v_ord,
            v_event,
            v_piece,
            true
          );
      end if;

      update ledger_scratch.recompute_bal
      set
        on_hand_qty = on_hand_qty - v_out,
        on_hand_value = app.assert_recompute_range (on_hand_value + p_total_cost, 2, true)
      where
        item_id = p_item_id;

      perform app.replay_touch_deficit_flag (p_item_id);
    end if;
  else
    update ledger_scratch.recompute_bal balance
    set
      on_hand_value = app.assert_recompute_range (balance.on_hand_value + p_total_cost, 2, true),
      avg_cost = case
        when balance.on_hand_qty > 0 then app.assert_recompute_range (
          pg_catalog.round(
            (balance.on_hand_value + p_total_cost) / balance.on_hand_qty,
            6
          ),
          6,
          false
        )
        else balance.avg_cost
      end
    where
      balance.item_id = p_item_id
    returning
      balance.on_hand_qty,
      balance.on_hand_value,
      balance.avg_cost
    into
      v_qty,
      v_value,
      v_avg;

    if v_qty > 0
    and v_value < 0 then
      perform app.raise_recompute_failure ('critical');
    end if;

    if v_avg < 0 then
      perform app.raise_recompute_failure ('critical');
    end if;
  end if;
end;
$$;

comment on function app.replay_apply_closed_period (
  bigint,
  uuid,
  timestamptz,
  numeric,
  numeric,
  numeric,
  boolean,
  integer,
  text,
  text,
  text,
  text
) is 'Apply one closed_period row. A cover-pair carrier is skipped because the cover loop already added its value. A positive quantity uses the economic kind. A negative quantity keeps the stored total as the effect base and still opens a deficit for the uncovered quantity. A zero quantity adds the value only.';

revoke all on function app.replay_apply_closed_period (
  bigint,
  uuid,
  timestamptz,
  numeric,
  numeric,
  numeric,
  boolean,
  integer,
  text,
  text,
  text,
  text
)
from
  public,
  anon,
  authenticated,
  service_role;

-- The FROM leg owns the event. The original TO leg references that event
-- with the next piece position. Later compensation keeps the event position
-- and uses later piece positions, regardless of the direction of its delta.
create function app.cover_transfers (p_movement_id bigint) returns table (
  transfer_id bigint,
  occurred_at timestamptz,
  piece_position integer,
  from_bucket text,
  to_bucket text,
  order_id text
) language plpgsql stable security definer
set
  search_path = '' as $$
begin
  return query
  with deficit as (
    select
      sm.id,
      sm.item_id
    from
      app.stock_movements sm
    where
      sm.id = p_movement_id
  ),
  order_ids as materialized (
    select
      link.order_id
    from
      app.order_cost_movement_links link
    where
      link.movement_id = p_movement_id
    union
    select
      origin.source_id as order_id
    from
      app.closed_period_sources origin
    where
      origin.movement_id = p_movement_id
      and origin.source_kind = 'order'
  )
  select
    first_leg.id,
    first_leg.occurred_at,
    first_leg.piece_position,
    first_leg.closed_bucket,
    second_leg.closed_bucket,
    source.source_id
  from
    deficit
    join order_ids on true
    join app.closed_period_sources source
      on source.source_kind = 'order'
      and source.source_id = order_ids.order_id
    join app.stock_movements first_leg on first_leg.id = source.movement_id
    join app.closed_period_sources companion
      on companion.closed_cause_id = source.closed_cause_id
      and companion.source_kind = source.source_kind
      and companion.source_id = source.source_id
    join app.stock_movements second_leg on second_leg.id = companion.movement_id
  where
    first_leg.item_id = deficit.item_id
    and first_leg.quantity = 0
    and first_leg.event_position is null
    and first_leg.cover_inflow_movement_id is null
    and first_leg.settlement_event_id is null
    and second_leg.item_id = first_leg.item_id
    and second_leg.occurred_at = first_leg.occurred_at
    and second_leg.event_position = first_leg.id
    and second_leg.piece_position = first_leg.piece_position + 1
    and second_leg.quantity = 0
    and second_leg.closed_bucket <> first_leg.closed_bucket;
end;
$$;

revoke all on function app.cover_transfers (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.cover_profit_bucket (
  p_movement_id bigint,
  p_as_of timestamptz,
  p_event_position bigint default 9223372036854775807
) returns text language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_class text;
  v_xfer record;
begin
  select coalesce(sm.closed_bucket, app.profit_bucket (sm.movement_type), 'cogs')
  into v_class
  from app.stock_movements sm
  where sm.id = p_movement_id;

  for v_xfer in
    select transfer.*
    from app.cover_transfers (p_movement_id) transfer
    where p_as_of is null
      or (transfer.occurred_at, transfer.transfer_id) <= (p_as_of, p_event_position)
    order by transfer.occurred_at, transfer.transfer_id
  loop
    if v_class = v_xfer.from_bucket then
      v_class := v_xfer.to_bucket;
    end if;
  end loop;

  return coalesce(v_class, 'cogs');
end;
$$;

comment on function app.cover_profit_bucket (bigint, timestamptz, bigint) is 'Profit bucket of a cover at the inflow event key, or the current bucket when the instant is null. Follow the original transfer legs in replay order.';

revoke all on function app.cover_profit_bucket (bigint, timestamptz, bigint)
from
  public,
  anon,
  authenticated,
  service_role;

-- All pieces of this order contribute to its balance in the outgoing bucket.
-- Prior transfers and cover carriers retain their own bucket and replay key.
create function app.cover_transfer_value (
  p_order_id text,
  p_item_id uuid,
  p_bucket text,
  p_at timestamptz,
  p_transfer_id bigint
) returns numeric language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_value numeric;
begin
  with piece_ids as (
    select link.movement_id
    from app.order_cost_movement_links link
    where link.order_id = p_order_id and link.item_id = p_item_id
    union
    select source.movement_id
    from app.closed_period_sources source
    where source.source_kind = 'order' and source.source_id = p_order_id
  ),
  pieces as materialized (
    select
      sm.id,
      sm.occurred_at,
      sm.event_position,
      sm.total_cost,
      coalesce(sm.closed_bucket, app.profit_bucket (sm.movement_type)) as bucket
    from piece_ids
    join app.stock_movements sm on sm.id = piece_ids.movement_id
    where sm.item_id = p_item_id
      and (sm.occurred_at, coalesce(sm.event_position, sm.id)) < (p_at, p_transfer_id)
      and sm.movement_type <> 'cost_adjustment'::app.movement_type
      and not exists (
        select 1
        from app.stock_movements rev
        where rev.reverses_movement_id = sm.id
          and rev.reverses_movement_id is not null
          and (rev.occurred_at, coalesce(rev.event_position, rev.id)) < (p_at, p_transfer_id)
      )
  ),
  value_rows as (
    select piece.total_cost, piece.bucket
    from pieces piece
    union all
    select adjustment.total_cost, piece.bucket
    from pieces piece
    join lateral (
      select a.total_cost
      from app.stock_movements a
      where a.adjusts_movement_id = piece.id
        and a.adjusts_movement_id is not null
        and a.movement_type = 'cost_adjustment'::app.movement_type
        and (a.occurred_at, coalesce(a.event_position, a.id)) < (p_at, p_transfer_id)
      order by a.adjusts_movement_id, a.id
    ) adjustment on true
    union all
    select carrier.total_cost, carrier.closed_bucket
    from pieces piece
    join lateral (
      select c.total_cost, c.closed_bucket
      from app.stock_movements c
      where c.cover_deficit_movement_id = piece.id
        and c.cover_deficit_movement_id is not null
        and c.cover_inflow_movement_id is not null
        and c.settlement_event_id is null
        and c.movement_type = 'closed_period'::app.movement_type
        and (c.occurred_at, coalesce(c.event_position, c.id)) < (p_at, p_transfer_id)
      order by c.cover_deficit_movement_id, c.cover_inflow_movement_id
    ) carrier on true
    union all
    select carrier.total_cost, carrier.closed_bucket
    from pieces piece
    join lateral (
      select pk.id
      from app.accounting_piece_keys pk
      where pk.movement_id = piece.id
        and pk.movement_id is not null
      order by pk.movement_id
      limit 1
    ) pk on true
    join lateral (
      select pair.id
      from app.deficit_settlements pair
      where pair.deficit_piece_id = pk.id
      order by pair.deficit_piece_id, pair.inflow_piece_id
    ) pair on true
    join lateral (
      select ev.id
      from app.deficit_settlement_events ev
      where ev.settlement_id = pair.id
      order by ev.settlement_id, ev.event_no
    ) ev on true
    join lateral (
      select c.total_cost, c.closed_bucket
      from app.stock_movements c
      where c.settlement_event_id = ev.id
        and c.settlement_event_id is not null
        and c.settlement_locus = 'inflow'
        and c.movement_type = 'closed_period'::app.movement_type
        and (c.occurred_at, coalesce(c.event_position, c.id)) < (p_at, p_transfer_id)
      order by c.settlement_event_id
    ) carrier on true
  )
  select -coalesce(sum(total_cost), 0)
  into v_value
  from value_rows
  where bucket = p_bucket;

  return v_value;
end;
$$;

revoke all on function app.cover_transfer_value (text, uuid, text, timestamptz, bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.cover_profit_bucket (p_movement_id bigint) returns text language sql stable security definer
set
  search_path = '' as $$
  select
    app.cover_profit_bucket (p_movement_id, null::timestamptz);
$$;

comment on function app.cover_profit_bucket (bigint) is 'Profit bucket of a cover. A closed waste or sort loss stays waste. A closed count stays count. A piece whose recognized quantity now lives on another bucket follows that bucket, so a reclassification is not covered back into the old one.';

revoke all on function app.cover_profit_bucket (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.reconcile_cover_transfers (
  p_cause uuid,
  p_item uuid,
  p_deficit_id bigint,
  p_inflow_at timestamptz,
  p_inflow_event bigint
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_xfer record;
  v_required numeric(14, 2);
  v_posted_from numeric(14, 2);
  v_extra numeric(14, 2);
  v_xfer_shift text;
  v_xfer_piece integer;
begin
  -- Reconcile the ordered source balance against this exact transfer.
  for v_xfer in
    select transfer.*
    from app.cover_transfers (p_deficit_id) transfer
    where (transfer.occurred_at, transfer.transfer_id)
      > (p_inflow_at, p_inflow_event)
    order by transfer.occurred_at, transfer.transfer_id
  loop
    v_required := app.cover_transfer_value (
      v_xfer.order_id,
      p_item,
      v_xfer.from_bucket,
      v_xfer.occurred_at,
      v_xfer.transfer_id
    );

    select
      coalesce(sum(sm.total_cost), 0),
      coalesce(max(sm.piece_position), v_xfer.piece_position + 1)
    into v_posted_from, v_xfer_piece
    from
      app.stock_movements sm
      join app.closed_period_sources src on src.movement_id = sm.id
    where
      src.source_kind = 'order'
      and src.source_id = v_xfer.order_id
      and sm.item_id = p_item
      and sm.movement_type = 'closed_period'::app.movement_type
      and sm.closed_bucket = v_xfer.from_bucket
      and sm.occurred_at = v_xfer.occurred_at
      and (sm.id = v_xfer.transfer_id or sm.event_position = v_xfer.transfer_id)
      and sm.quantity = 0
      and sm.cover_inflow_movement_id is null
      and sm.settlement_event_id is null;

    v_extra := v_required - v_posted_from;

    if v_extra = 0 then
      continue;
    end if;

    v_xfer_shift := app.closed_containing_shift (v_xfer.occurred_at);

    perform app.insert_closed_movement (
      p_cause,
      p_item,
      v_xfer.occurred_at,
      0,
      v_extra,
      v_xfer.from_bucket,
      case
        when v_xfer.from_bucket = 'waste' then 'waste'
        when v_xfer.from_bucket = 'count' then 'count'
        else 'sale'
      end,
      v_xfer_shift,
      'order',
      v_xfer.order_id,
      null,
      null,
      null,
      null,
      null,
      v_xfer.transfer_id,
      v_xfer_piece + 2
    );

    perform app.insert_closed_movement (
      p_cause,
      p_item,
      v_xfer.occurred_at,
      0,
      -v_extra,
      v_xfer.to_bucket,
      case
        when v_xfer.to_bucket = 'waste' then 'waste'
        when v_xfer.to_bucket = 'count' then 'count'
        else 'sale'
      end,
      v_xfer_shift,
      'order',
      v_xfer.order_id,
      null,
      null,
      null,
      null,
      null,
      v_xfer.transfer_id,
      v_xfer_piece + 3
    );
  end loop;

end;
$$;

revoke all on function app.reconcile_cover_transfers (uuid, uuid, bigint, timestamptz, bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_write_cover_pairs (p_cause uuid) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pair record;
  v_inflow record;
  v_posted numeric(14, 2);
  v_delta numeric(14, 2);
  v_shift text;
  v_bucket text;
  v_cause uuid;
  v_deficit_id bigint;
  v_vals numeric[];
  v_inflows bigint[];
  v_adj numeric[];
  v_adj_i integer;
  v_i integer;
  v_k integer;
  v_n integer;
  v_sum numeric(14, 2);
  v_found boolean;
  v_walked_ids bigint[];
  v_resume_max_id bigint;
  v_def_meta record;
  v_eff record;
  v_cls record;
begin
  v_cause := coalesce(p_cause, pg_catalog.gen_random_uuid ());

  select
    coalesce(
      pg_catalog.array_agg(walked.movement_id),
      '{}'::bigint[]
    )
  into v_walked_ids
  from
    ledger_scratch.recompute_row walked
  where
    not walked.is_pending
    and walked.movement_id is not null;

  -- A pair this walk no longer requires posts its negation. P0 inserted
  -- before P1 leaves the old P1 cover at zero and posts the new cover at P0.
  if coalesce(pg_catalog.cardinality(v_walked_ids), 0) > 0 then
    insert into
      ledger_scratch.recompute_cover_pair (
        inflow_movement_id,
        deficit_movement_id,
        covered_qty,
        value_adj
      )
    select
      posted.cover_inflow_movement_id,
      posted.cover_deficit_movement_id,
      0,
      0
    from
      (
        select distinct
          sm.cover_inflow_movement_id,
          sm.cover_deficit_movement_id
        from
          app.stock_movements sm
        where
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.settlement_event_id is null
          and sm.cover_inflow_movement_id is not null
          and sm.cover_inflow_movement_id = any (v_walked_ids)
      ) as posted
    on conflict (inflow_movement_id, deficit_movement_id) do nothing;
  end if;

  -- A cover is the fact (deficit, inflow, quantity, value), not the age of
  -- the inflow. Posted cost adjustments are those facts in posting order.
  -- Match each one to a consecutive run of the pairs this walk derived, in
  -- inflow order. An adjustment that equals the run is already posted,
  -- including a run of opposite signs. A same-sign partial smaller than the
  -- current pair is the posted portion of that one cover. Only the remainder
  -- is a new carrier. A cover already posted in a frozen period is not
  -- posted again, reversed, or moved.
  for v_deficit_id in
    select distinct
      pair.deficit_movement_id
    from
      ledger_scratch.recompute_cover_pair pair
    where
      pair.settlement_kind is null
      and pair.value_adj <> 0
  loop
    -- Legacy uncertified fallback only (scheduled for 8f removal).
    -- On a resumed item, scope legacy cost adjustments strictly past the cut
    -- rather than skipping the resumed item wholesale.
    select
      resume.max_movement_id
    into v_resume_max_id
    from
      app.stock_movements deficit
      join ledger_scratch.replay_resume resume on resume.item_id = deficit.item_id
    where
      deficit.id = v_deficit_id;

    select
      coalesce(
        array_agg(
          adjustment.total_cost
          order by
            adjustment.id
        ),
        '{}'::numeric[]
      )
    into v_adj
    from
      app.stock_movements adjustment
    where
      adjustment.adjusts_movement_id = v_deficit_id
      and adjustment.movement_type = 'cost_adjustment'::app.movement_type
      and adjustment.settlement_event_id is null
      and (v_resume_max_id is null or adjustment.id > v_resume_max_id)
      and adjustment.total_cost <> 0;

    select
      coalesce(
        array_agg(
          open_pair.inflow_movement_id
          order by
            open_pair.occurred_at,
            open_pair.inflow_movement_id
        ),
        '{}'::bigint[]
      ),
      coalesce(
        array_agg(
          open_pair.open_value
          order by
            open_pair.occurred_at,
            open_pair.inflow_movement_id
        ),
        '{}'::numeric[]
      )
    into
      v_inflows,
      v_vals
    from
      (
        select
          pair.inflow_movement_id,
          inflow.occurred_at,
          pair.value_adj - coalesce(
            (
              select
                sum(carrier.total_cost)
              from
                app.stock_movements carrier
              where
                carrier.movement_type = 'closed_period'::app.movement_type
                and carrier.settlement_event_id is null
                and carrier.cover_inflow_movement_id = pair.inflow_movement_id
                and carrier.cover_deficit_movement_id = pair.deficit_movement_id
            ),
            0
          ) as open_value
        from
          ledger_scratch.recompute_cover_pair pair
          join app.stock_movements inflow on inflow.id = pair.inflow_movement_id
        where
          pair.deficit_movement_id = v_deficit_id
          and pair.settlement_kind is null
      ) open_pair
    where
      open_pair.open_value <> 0;

    v_n := coalesce(pg_catalog.cardinality(v_vals), 0);
    v_i := 1;
    v_adj_i := 1;

    while v_adj_i <= coalesce(pg_catalog.cardinality(v_adj), 0)
    and v_i <= v_n loop
      v_sum := 0;
      v_found := false;
      v_k := v_i;

      while v_k <= v_n loop
        v_sum := v_sum + v_vals[v_k];

        if v_sum = v_adj[v_adj_i] then
          v_found := true;
          exit;
        end if;

        v_k := v_k + 1;
      end loop;

      if v_found then
        for v_j in v_i..v_k loop
          update ledger_scratch.recompute_cover_pair pair
          set
            value_adj = pair.value_adj - v_vals[v_j]
          where
            pair.deficit_movement_id = v_deficit_id
          and pair.settlement_kind is null
            and pair.inflow_movement_id = v_inflows[v_j];
        end loop;

        v_i := v_k + 1;
        v_adj_i := v_adj_i + 1;
      elsif (
        (
          v_vals[v_i] < 0
          and v_adj[v_adj_i] < 0
        )
        or (
          v_vals[v_i] > 0
          and v_adj[v_adj_i] > 0
        )
      )
      and abs(v_adj[v_adj_i]) < abs(v_vals[v_i]) then
        update ledger_scratch.recompute_cover_pair pair
        set
          value_adj = pair.value_adj - v_adj[v_adj_i]
        where
          pair.deficit_movement_id = v_deficit_id
          and pair.settlement_kind is null
          and pair.inflow_movement_id = v_inflows[v_i];

        v_vals[v_i] := v_vals[v_i] - v_adj[v_adj_i];

        v_adj_i := v_adj_i + 1;
      else
        v_i := v_i + 1;
      end if;
    end loop;
  end loop;

  for v_pair in
    select
      pair.inflow_movement_id,
      pair.deficit_movement_id,
      pair.value_adj
    from
      ledger_scratch.recompute_cover_pair pair
    where pair.settlement_kind is null
    order by
      pair.inflow_movement_id,
      pair.deficit_movement_id
  loop
    select
      coalesce(sum(sm.total_cost), 0)
    into v_posted
    from
      app.stock_movements sm
    where
      sm.movement_type = 'closed_period'::app.movement_type
      and sm.settlement_event_id is null
      and sm.cover_inflow_movement_id = v_pair.inflow_movement_id
      and sm.cover_deficit_movement_id = v_pair.deficit_movement_id;

    v_delta := v_pair.value_adj - v_posted;

    if v_delta = 0 then
      continue;
    end if;

    select
      sm.item_id,
      sm.occurred_at,
      coalesce(sm.event_position, sm.id) as event_position,
      sm.piece_position,
      sm.movement_type
    into v_inflow
    from
      app.stock_movements sm
    where
      sm.id = v_pair.inflow_movement_id;

    select
      coalesce(pk.source_kind, src.source_kind, case when ord.order_id is not null then 'order' end, nullif(sm.source_type, ''), 'movement') as source_kind,
      coalesce(pk.source_id, src.source_id, ord.order_id, nullif(sm.source_id, ''), sm.id::text) as source_id,
      coalesce(pk.initial_bucket, sm.posting_bucket, sm.closed_bucket, app.profit_bucket(sm.movement_type), 'cogs') as init_bucket,
      coalesce(pk.initial_waste_reason, sm.posting_waste_reason, src.reason_code) as init_reason,
      coalesce(
        pk.initial_report_class,
        sm.posting_report_class,
        src.report_class,
        case
          when ord.order_id is not null and sm.movement_type = 'waste'::app.movement_type then 'prepared_waste'
        end
      ) as init_report
    into v_def_meta
    from app.stock_movements sm
    left join app.accounting_piece_keys pk on pk.movement_id = sm.id
    left join app.closed_period_sources src on src.movement_id = sm.id
    left join lateral (
      select link.order_id
      from app.order_cost_movement_links link
      where link.movement_id = sm.id
        and pk.movement_id is null
        and src.movement_id is null
      order by link.order_id
      limit 1
    ) ord on true
    where sm.id = v_pair.deficit_movement_id;

    select ef.source_kind, ef.source_id
    into strict v_eff
    from app.piece_effective_source (v_def_meta.source_kind, v_def_meta.source_id, v_pair.deficit_movement_id) ef;

    select rc.bucket, rc.waste_reason, rc.report_class
    into strict v_cls
    from app.resolve_source_class (
      v_eff.source_kind,
      v_eff.source_id,
      v_inflow.item_id,
      v_inflow.occurred_at,
      v_inflow.event_position,
      v_def_meta.init_bucket,
      v_def_meta.init_reason,
      v_def_meta.init_report
    ) rc;

    v_bucket := coalesce(v_cls.bucket, v_def_meta.init_bucket, 'cogs');

    v_shift := app.closed_containing_shift (v_inflow.occurred_at);

    perform app.insert_closed_movement (
      v_cause,
      v_inflow.item_id,
      v_inflow.occurred_at,
      0,
      v_delta,
      v_bucket,
      null,
      v_shift,
      'cover',
      v_pair.inflow_movement_id::text || ':' || v_pair.deficit_movement_id::text,
      v_cls.waste_reason,
      v_cls.report_class,
      null,
      v_pair.inflow_movement_id,
      v_pair.deficit_movement_id,
      v_inflow.event_position,
      coalesce(v_inflow.piece_position, 0) + 1
    );

    -- Update both recognized_class_amounts and recognized_contribution atomically
    -- using the stable source and active class at I's economic key.
    if v_eff.source_kind in ('order', 'waste') then
      perform app.adjust_recognized_class (
        v_eff.source_kind,
        v_eff.source_id,
        v_inflow.item_id,
        v_bucket,
        v_cls.waste_reason,
        v_cls.report_class,
        0,
        -v_delta,
        (app.current_accounting_posting ()).id,
        v_inflow.occurred_at
      );
    end if;

    perform app.invalidate_checkpoints_from (
      v_inflow.item_id,
      v_inflow.occurred_at,
      'cover'
    );
  end loop;
end;
$$;

comment on function app.replay_write_cover_pairs (uuid) is 'Post only the cover value that is not already a posted fact. A cost adjustment and a closed carrier are that fact, matched per deficit in posting order, independent of the inflow age and of the sign of the other covers. A second walk of the same pair posts nothing.';

revoke all on function app.replay_write_cover_pairs (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_checkpoint_digest (
  p_item_id uuid,
  p_cut_occurred_at timestamptz,
  p_max_movement_id bigint,
  p_anchor_count bigint,
  p_on_hand_qty numeric,
  p_on_hand_value numeric,
  p_avg_cost numeric,
  p_cost_known boolean,
  p_has_uncovered_deficit boolean
) returns text language sql stable security definer
set
  search_path = '' as $$
  select pg_catalog.md5(
    p_item_id::text
    || '|' || pg_catalog.to_char(p_cut_occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
    || '|' || p_max_movement_id::text
    || '|' || coalesce(p_anchor_count, 0)::text
    || '|' || p_on_hand_qty::text
    || '|' || p_on_hand_value::text
    || '|' || p_avg_cost::text
    || '|' || coalesce(p_cost_known, false)::text
    || '|' || coalesce(p_has_uncovered_deficit, false)::text
    || '|' || coalesce(
      (
        select pg_catalog.string_agg(
          deficit.movement_id::text
            || ':' || deficit.qty_uncovered::text
            || ':' || deficit.value_uncovered::text
            || ':' || deficit.provisional_unit_cost::text
            || ':' || pg_catalog.to_char(deficit.occurred_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
            || ':' || deficit.ord_class::text
            || ':' || deficit.event_position::text
            || ':' || deficit.piece_position::text,
          ','
          order by
            deficit.occurred_at asc,
            deficit.ord_class asc,
            deficit.event_position asc,
            deficit.piece_position asc,
            deficit.movement_id asc
        )
        from ledger_scratch.recompute_def deficit
        where deficit.item_id = p_item_id
          and (deficit.qty_uncovered > 0 or deficit.value_uncovered <> 0)
      ),
      ''
    )
  );
$$;

comment on function app.replay_checkpoint_digest (
  uuid,
  timestamptz,
  bigint,
  bigint,
  numeric,
  numeric,
  numeric,
  boolean,
  boolean
) is 'Private. Path-independent canonical digest of a cut''s certified economic state and FIFO open deficits.';

revoke all on function app.replay_checkpoint_digest (
  uuid,
  timestamptz,
  bigint,
  bigint,
  numeric,
  numeric,
  numeric,
  boolean,
  boolean
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_publish_checkpoints (p_item_ids uuid[]) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_item uuid;
  v_balance record;
  v_cut timestamptz;
  v_max bigint;
  v_anchor_at timestamptz;
  v_anchor_count bigint;
  v_digest text;
  v_id bigint;
  v_reuse_id bigint;
  v_cairo date;
begin
  for v_item in
    select distinct
      t.item_id
    from
      pg_catalog.unnest(p_item_ids) as t (item_id)
    where
      t.item_id is not null
    order by
      t.item_id
  loop
    if not exists (
      select
        1
      from
        ledger_scratch.recompute_row row
      where
        row.item_id = v_item
        and not row.is_pending
    )
    and not exists (
      select
        1
      from
        ledger_scratch.recompute_anchor anchor
      where
        anchor.item_id = v_item
    )
    and not exists (
      select
        1
      from
        ledger_scratch.replay_resume res
      where
        res.item_id = v_item
        and res.checkpoint_id is not null
    ) then
      continue;
    end if;

    select
      balance.on_hand_qty,
      balance.on_hand_value,
      balance.avg_cost,
      balance.cost_known,
      balance.has_uncovered_deficit
    into v_balance
    from
      ledger_scratch.recompute_bal balance
    where
      balance.item_id = v_item;

    select
      (
        select
          max(sm.id)
        from
          app.stock_movements sm
        where
          sm.item_id = v_item
          and sm.movement_type <> 'cost_adjustment'::app.movement_type
      ),
      (
        select
          max(sm.occurred_at)
        from
          app.stock_movements sm
        where
          sm.item_id = v_item
          and sm.movement_type <> 'cost_adjustment'::app.movement_type
      )
    into
      v_max,
      v_cut;

    v_anchor_at := app.replay_anchor_bound_at (v_item, null, true);
    v_cut := greatest(
      v_cut,
      v_anchor_at
    );

    if v_cut is null or v_max is null then
      continue;
    end if;

    if v_anchor_at is null then
      v_anchor_count := 0;
    else
      v_anchor_count := app.replay_anchor_count (v_item, null, v_cut, null);
    end if;

    v_digest := app.replay_checkpoint_digest (
      v_item,
      v_cut,
      v_max,
      v_anchor_count,
      v_balance.on_hand_qty,
      v_balance.on_hand_value,
      v_balance.avg_cost,
      coalesce(v_balance.cost_known, false),
      coalesce(v_balance.has_uncovered_deficit, false)
    );

    v_cairo := (v_cut at time zone 'Africa/Cairo')::date;

    -- Reuse an existing valid cut on the same Cairo day when it carries the
    -- exact same certified state and canonical digest. Only differing cuts are superseded.
    v_reuse_id := null;
    select
      checkpoint.id
    into v_reuse_id
    from
      app.replay_checkpoints checkpoint
    where
      checkpoint.item_id = v_item
      and (checkpoint.cut_occurred_at at time zone 'Africa/Cairo')::date = v_cairo
      and checkpoint.cut_occurred_at = v_cut
      and checkpoint.max_movement_id = v_max
      and checkpoint.anchor_count = v_anchor_count
      and checkpoint.on_hand_qty = v_balance.on_hand_qty
      and checkpoint.on_hand_value = v_balance.on_hand_value
      and checkpoint.avg_cost = v_balance.avg_cost
      and checkpoint.cost_known = coalesce(v_balance.cost_known, false)
      and checkpoint.has_uncovered_deficit = coalesce(v_balance.has_uncovered_deficit, false)
      and checkpoint.digest = v_digest
      and not exists (
        select 1
        from app.replay_checkpoint_invalidations invalidation
        where invalidation.checkpoint_id = checkpoint.id
      )
    order by
      checkpoint.id desc
    limit 1;

    if v_reuse_id is not null then
      insert into
        app.replay_checkpoint_invalidations (checkpoint_id, reason)
      select
        checkpoint.id,
        'superseded'
      from
        app.replay_checkpoints checkpoint
      where
        checkpoint.item_id = v_item
        and checkpoint.id <> v_reuse_id
        and (checkpoint.cut_occurred_at at time zone 'Africa/Cairo')::date = v_cairo
        and not exists (
          select
            1
          from
            app.replay_checkpoint_invalidations invalidation
          where
            invalidation.checkpoint_id = checkpoint.id
        );
      continue;
    end if;

    insert into
      app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select
      checkpoint.id,
      'superseded'
    from
      app.replay_checkpoints checkpoint
    where
      checkpoint.item_id = v_item
      and (checkpoint.cut_occurred_at at time zone 'Africa/Cairo')::date = v_cairo
      and not exists (
        select
          1
        from
          app.replay_checkpoint_invalidations invalidation
        where
          invalidation.checkpoint_id = checkpoint.id
      );

    insert into
      app.replay_checkpoints (
        item_id,
        cut_occurred_at,
        max_movement_id,
        on_hand_qty,
        on_hand_value,
        avg_cost,
        cost_known,
        has_uncovered_deficit,
        anchor_count,
        digest
      )
    values
      (
        v_item,
        v_cut,
        v_max,
        v_balance.on_hand_qty,
        v_balance.on_hand_value,
        v_balance.avg_cost,
        coalesce(v_balance.cost_known, false),
        coalesce(v_balance.has_uncovered_deficit, false),
        v_anchor_count,
        coalesce(v_digest, md5(v_item::text))
      )
    returning
      id into v_id;

    insert into
      app.replay_checkpoint_deficits (
        checkpoint_id,
        movement_id,
        item_id,
        qty_uncovered,
        value_uncovered,
        provisional_unit_cost,
        occurred_at,
        ord_class,
        event_position,
        piece_position
      )
    select
      v_id,
      deficit.movement_id,
      deficit.item_id,
      deficit.qty_uncovered,
      deficit.value_uncovered,
      deficit.provisional_unit_cost,
      deficit.occurred_at,
      deficit.ord_class,
      deficit.event_position,
      deficit.piece_position
    from
      ledger_scratch.recompute_def deficit
    where
      deficit.item_id = v_item
      and (
        deficit.qty_uncovered > 0
        or deficit.value_uncovered <> 0
      );

    insert into
      app.replay_checkpoint_anchors (checkpoint_id, count_id, line_no)
    select
      v_id,
      anchor.count_id,
      anchor.line_no
    from
      ledger_scratch.recompute_anchor anchor
    where
      anchor.item_id = v_item;
  end loop;
end;
$$;

comment on function app.replay_publish_checkpoints (uuid[]) is 'Publish one cut per item that the write walk touched, reusing an identical valid same-day cut when state and deficits match. A dry walk does not call this.';

revoke all on function app.replay_publish_checkpoints (uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_certify_cut_before (p_item_ids uuid[], p_before_at timestamptz) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_items uuid[];
  v_item uuid;
  v_prev_cut_before text;
  v_balance record;
  v_cut timestamptz;
  v_max bigint;
  v_anchor_at timestamptz;
  v_anchor_count bigint;
  v_digest text;
  v_id bigint;
  v_reuse_id bigint;
  v_cairo date;
begin
  perform app.assert_ledger_lock_held ();

  if p_before_at is null
  or p_item_ids is null
  or coalesce(pg_catalog.cardinality(p_item_ids), 0) = 0 then
    return;
  end if;

  v_items := app.recompute_item_set (p_item_ids);
  if coalesce(pg_catalog.cardinality(v_items), 0) = 0 then
    return;
  end if;

  perform app.prepare_balance_locks (v_items);

  v_prev_cut_before := coalesce(pg_catalog.current_setting('app.replay_cut_before_at', true), '');
  perform pg_catalog.set_config('app.replay_cut_before_at', p_before_at::text, true);

  begin
    perform app.replay_execute (v_items, '[]'::jsonb, null, false);
  exception
    when others then
      perform pg_catalog.set_config('app.replay_cut_before_at', v_prev_cut_before, true);
      raise;
  end;

  perform pg_catalog.set_config('app.replay_cut_before_at', v_prev_cut_before, true);

  for v_item in
    select distinct
      t.item_id
    from
      pg_catalog.unnest(v_items) as t (item_id)
    where
      t.item_id is not null
    order by
      t.item_id
  loop
    select
      balance.on_hand_qty,
      balance.on_hand_value,
      balance.avg_cost,
      balance.cost_known,
      balance.has_uncovered_deficit
    into v_balance
    from
      ledger_scratch.recompute_bal balance
    where
      balance.item_id = v_item;

    if not found then
      continue;
    end if;

    select
      max(sm.occurred_at)
    into v_cut
    from
      app.stock_movements sm
    where
      sm.item_id = v_item
      and sm.occurred_at < p_before_at
      and sm.movement_type <> 'cost_adjustment'::app.movement_type;

    select
      max(anchor.counted_at)
    into v_anchor_at
    from
      app.stock_count_anchors anchor
    where
      anchor.item_id = v_item
      and anchor.economic
      and anchor.counted_at < p_before_at;

    v_cut := greatest(v_cut, v_anchor_at);

    if v_cut is null then
      continue;
    end if;

    select
      max(sm.id)
    into v_max
    from
      app.stock_movements sm
    where
      sm.item_id = v_item
      and sm.occurred_at <= v_cut
      and sm.movement_type <> 'cost_adjustment'::app.movement_type;

    if v_max is null then
      continue;
    end if;

    if v_anchor_at is null then
      v_anchor_count := 0;
    else
      v_anchor_count := app.replay_anchor_count (v_item, null, v_cut, null);
    end if;

    v_digest := app.replay_checkpoint_digest (
      v_item,
      v_cut,
      v_max,
      v_anchor_count,
      v_balance.on_hand_qty,
      v_balance.on_hand_value,
      v_balance.avg_cost,
      coalesce(v_balance.cost_known, false),
      coalesce(v_balance.has_uncovered_deficit, false)
    );

    v_cairo := (v_cut at time zone 'Africa/Cairo')::date;

    v_reuse_id := null;
    select
      checkpoint.id
    into v_reuse_id
    from
      app.replay_checkpoints checkpoint
    where
      checkpoint.item_id = v_item
      and (checkpoint.cut_occurred_at at time zone 'Africa/Cairo')::date = v_cairo
      and checkpoint.cut_occurred_at = v_cut
      and checkpoint.max_movement_id = v_max
      and checkpoint.anchor_count = v_anchor_count
      and checkpoint.on_hand_qty = v_balance.on_hand_qty
      and checkpoint.on_hand_value = v_balance.on_hand_value
      and checkpoint.avg_cost = v_balance.avg_cost
      and checkpoint.cost_known = coalesce(v_balance.cost_known, false)
      and checkpoint.has_uncovered_deficit = coalesce(v_balance.has_uncovered_deficit, false)
      and checkpoint.digest = v_digest
      and not exists (
        select 1
        from app.replay_checkpoint_invalidations invalidation
        where invalidation.checkpoint_id = checkpoint.id
      )
    order by
      checkpoint.id desc
    limit 1;

    if v_reuse_id is not null then
      insert into
        app.replay_checkpoint_invalidations (checkpoint_id, reason)
      select
        checkpoint.id,
        'superseded'
      from
        app.replay_checkpoints checkpoint
      where
        checkpoint.item_id = v_item
        and checkpoint.id <> v_reuse_id
        and (checkpoint.cut_occurred_at at time zone 'Africa/Cairo')::date = v_cairo
        and not exists (
          select 1
          from app.replay_checkpoint_invalidations invalidation
          where invalidation.checkpoint_id = checkpoint.id
        );
      continue;
    end if;

    insert into
      app.replay_checkpoint_invalidations (checkpoint_id, reason)
    select
      checkpoint.id,
      'superseded'
    from
      app.replay_checkpoints checkpoint
    where
      checkpoint.item_id = v_item
      and (checkpoint.cut_occurred_at at time zone 'Africa/Cairo')::date = v_cairo
      and not exists (
        select 1
        from app.replay_checkpoint_invalidations invalidation
        where invalidation.checkpoint_id = checkpoint.id
      );

    insert into
      app.replay_checkpoints (
        item_id,
        cut_occurred_at,
        max_movement_id,
        on_hand_qty,
        on_hand_value,
        avg_cost,
        cost_known,
        has_uncovered_deficit,
        anchor_count,
        digest
      )
    values
      (
        v_item,
        v_cut,
        v_max,
        v_balance.on_hand_qty,
        v_balance.on_hand_value,
        v_balance.avg_cost,
        coalesce(v_balance.cost_known, false),
        coalesce(v_balance.has_uncovered_deficit, false),
        v_anchor_count,
        coalesce(v_digest, md5(v_item::text))
      )
    returning
      id into v_id;

    insert into
      app.replay_checkpoint_deficits (
        checkpoint_id,
        movement_id,
        item_id,
        qty_uncovered,
        value_uncovered,
        provisional_unit_cost,
        occurred_at,
        ord_class,
        event_position,
        piece_position
      )
    select
      v_id,
      deficit.movement_id,
      deficit.item_id,
      deficit.qty_uncovered,
      deficit.value_uncovered,
      deficit.provisional_unit_cost,
      deficit.occurred_at,
      deficit.ord_class,
      deficit.event_position,
      deficit.piece_position
    from
      ledger_scratch.recompute_def deficit
    where
      deficit.item_id = v_item
      and (
        deficit.qty_uncovered > 0
        or deficit.value_uncovered <> 0
      );

    insert into
      app.replay_checkpoint_anchors (checkpoint_id, count_id, line_no)
    select
      v_id,
      anchor.count_id,
      anchor.line_no
    from
      ledger_scratch.recompute_anchor anchor
    where
      anchor.item_id = v_item;
  end loop;
end;
$$;

comment on function app.replay_certify_cut_before (uuid[], timestamptz) is 'Private. Certify an economic checkpoint cut strictly before p_before_at using a dry walk so later-inflow settlement adjustments dated at a deficit do not pollute the economic cut state.';

revoke all on function app.replay_certify_cut_before (uuid[], timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Closed rows.
-- ============================================================================
create function app.insert_closed_movement (
  p_cause uuid,
  p_item_id uuid,
  p_at timestamptz,
  p_qty numeric,
  p_total numeric,
  p_bucket text,
  p_economic text,
  p_shift text,
  p_source_kind text,
  p_source_id text,
  p_reason_code text,
  p_report_class text,
  p_waste_chain uuid,
  p_cover_inflow bigint,
  p_cover_deficit bigint,
  p_event bigint,
  p_piece integer
) returns bigint language plpgsql security definer
set
  search_path = '' as $$
declare
  v_id bigint;
  v_unit numeric(20, 6);
begin
  if p_qty = 0 then
    v_unit := 0;
  else
    v_unit := abs(pg_catalog.round(p_total / p_qty, 6));
  end if;

  insert into
    app.stock_movements (
      batch_id,
      item_id,
      movement_type,
      occurred_at,
      quantity,
      unit_cost,
      total_cost,
      is_provisional,
      shift_id,
      source_type,
      source_id,
      closed_bucket,
      closed_cause_id,
      closed_economic_kind,
      cover_inflow_movement_id,
      cover_deficit_movement_id,
      event_position,
      piece_position,
      posting_bucket,
      posting_waste_reason,
      posting_report_class
    )
  values
    (
      p_cause,
      p_item_id,
      'closed_period'::app.movement_type,
      p_at,
      p_qty,
      v_unit,
      p_total,
      false,
      null,
      'closed_period',
      p_source_id,
      p_bucket,
      p_cause,
      p_economic,
      p_cover_inflow,
      p_cover_deficit,
      p_event,
      p_piece,
      case when p_bucket in ('inventory', 'cogs', 'waste', 'count', 'sort_transfer') then p_bucket end,
      p_reason_code,
      p_report_class
    )
  returning
    id into v_id;

  insert into
    app.closed_period_sources (
      movement_id,
      closed_cause_id,
      source_kind,
      source_id,
      waste_chain_id,
      reason_code,
      report_class
    )
  values
    (
      v_id,
      p_cause,
      p_source_kind,
      p_source_id,
      p_waste_chain,
      p_reason_code,
      p_report_class
    );

  insert into
    app.movement_attributions (movement_id, shift_id)
  values
    (v_id, p_shift);

  perform app.note_period_revision (
    v_id,
    p_shift,
    p_bucket,
    p_total,
    p_item_id,
    p_cause
  );

  return v_id;
end;
$$;

comment on function app.insert_closed_movement (
  uuid,
  uuid,
  timestamptz,
  numeric,
  numeric,
  text,
  text,
  text,
  text,
  text,
  text,
  text,
  uuid,
  bigint,
  bigint,
  bigint,
  integer
) is 'Insert one closed_period row, its source, a shift attribution even when the shift is null, and the period revision. The movement shift_id stays null.';

revoke all on function app.insert_closed_movement (
  uuid,
  uuid,
  timestamptz,
  numeric,
  numeric,
  text,
  text,
  text,
  text,
  text,
  text,
  text,
  uuid,
  bigint,
  bigint,
  bigint,
  integer
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.split_money (p_total numeric, p_weights numeric[]) returns numeric[] language plpgsql immutable security definer
set
  search_path = '' as $$
declare
  v_n integer := coalesce(pg_catalog.cardinality (p_weights), 0);
  v_sum numeric := 0;
  v_out numeric[] := '{}'::numeric[];
  v_acc numeric := 0;
  v_last integer := 0;
  v_piece numeric;
begin
  if v_n = 0 then
    return v_out;
  end if;

  for v_i in 1..v_n loop
    v_sum := v_sum + coalesce(p_weights[v_i], 0);

    if coalesce(p_weights[v_i], 0) <> 0 then
      v_last := v_i;
    end if;
  end loop;

  if v_sum = 0 then
    return pg_catalog.array_fill(0::numeric, array[v_n]);
  end if;

  for v_i in 1..v_n loop
    if v_i = v_last then
      v_piece := pg_catalog.round(p_total - v_acc, 2);
    elsif coalesce(p_weights[v_i], 0) = 0 then
      v_piece := 0;
    else
      v_piece := pg_catalog.round(p_total * p_weights[v_i] / v_sum, 2);
      v_acc := v_acc + v_piece;
    end if;

    v_out := v_out || v_piece;
  end loop;

  return v_out;
end;
$$;

comment on function app.split_money (numeric, numeric[]) is 'Split an amount by weights. The last non-zero weight takes the piaster remainder. A zero total weight returns zeros and does not divide.';

revoke all on function app.split_money (numeric, numeric[])
from
  public,
  anon,
  authenticated,
  service_role;

create function app.closed_layer_known (
  p_item_id uuid,
  p_document_id bigint,
  p_doc_at timestamptz,
  p_change timestamptz
) returns boolean language sql stable security definer
set
  search_path = '' as $$
  select
    coalesce(
      (
        select
          sum(sm.quantity)
        from
          app.stock_movements sm
        where
          sm.item_id = p_item_id
          and sm.occurred_at < p_doc_at
          and sm.movement_type <> 'cost_adjustment'::app.movement_type
          and sm.reverses_movement_id is null
          and not exists (
            select
              1
            from
              app.stock_movements rev
            where
              rev.reverses_movement_id = sm.id
          )
      ),
      0
    ) = 0
    and not exists (
      select
        1
      from
        app.stock_movements sm
      where
        sm.item_id = p_item_id
        and sm.id is distinct from p_document_id
        and sm.occurred_at > p_doc_at
        and sm.occurred_at <= p_change
        and sm.quantity > 0
        and (
          sm.movement_type in (
            'purchase'::app.movement_type,
            'opening'::app.movement_type,
            'sort_in'::app.movement_type
          )
          or (
            sm.movement_type = 'count_adjustment'::app.movement_type
          )
          or (
            sm.movement_type = 'closed_period'::app.movement_type
            and sm.closed_bucket = 'inventory'
          )
        )
    )
    and not exists (
      select
        1
      from
        app.stock_movements sm
      where
        sm.item_id = p_item_id
        and sm.occurred_at > p_doc_at
        and sm.occurred_at <= p_change
        and (
          sm.movement_type in (
            'sort_out'::app.movement_type,
            'sort_in'::app.movement_type,
            'sort_loss'::app.movement_type
          )
          or (
            sm.movement_type = 'closed_period'::app.movement_type
            and sm.closed_economic_kind in ('sort_out', 'sort_in', 'sort_loss')
          )
        )
    );
$$;

comment on function app.closed_layer_known (uuid, bigint, timestamptz, timestamptz) is 'True when the document was the only positive inflow up to its instant, nothing else came in later, and the item was not sorted. Later outflows do not by themselves make the layer unknown.';

revoke all on function app.closed_layer_known (uuid, bigint, timestamptz, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.closed_net_outflow_qty (
  p_item_id uuid,
  p_doc_at timestamptz,
  p_change timestamptz
) returns numeric language sql stable security definer
set
  search_path = '' as $$
  select
    greatest(
      coalesce(
        sum(
          case
            when sm.quantity < 0 then -sm.quantity
            when sm.quantity > 0
            and (
              sm.movement_type in (
                'sale_reversal'::app.movement_type,
                'waste_reversal'::app.movement_type
              )
              or (
                sm.movement_type = 'closed_period'::app.movement_type
                and sm.closed_bucket in ('cogs', 'waste', 'count')
              )
            ) then -sm.quantity
            else 0
          end
        ),
        0
      ),
      0
    )
  from
    app.stock_movements sm
  where
    sm.item_id = p_item_id
    and sm.occurred_at > p_doc_at
    and sm.occurred_at <= p_change
    and sm.movement_type <> 'cost_adjustment'::app.movement_type;
$$;

comment on function app.closed_net_outflow_qty (uuid, timestamptz, timestamptz) is 'Outflow quantity minus returns in the open interval after the document through the change. Returns are sale_reversal, waste_reversal, and a positive closed_period row in cogs, waste, or count. A positive inventory or sort_transfer row is an inflow, not a return. Quantity 0 adds nothing.';

revoke all on function app.closed_net_outflow_qty (uuid, timestamptz, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.closed_bucket_weights (
  p_item_id uuid,
  p_doc_at timestamptz,
  p_change timestamptz
) returns numeric[] language sql stable security definer
set
  search_path = '' as $$
  select
    array[
      coalesce(
        sum(-sm.quantity) filter (
          where
            sm.quantity < 0
            and (
              sm.movement_type = 'sale'::app.movement_type
              or (
                sm.movement_type = 'closed_period'::app.movement_type
                and sm.closed_bucket = 'cogs'
              )
            )
        ),
        0
      ),
      coalesce(
        sum(-sm.quantity) filter (
          where
            sm.quantity < 0
            and (
              sm.movement_type in (
                'waste'::app.movement_type,
                'sort_loss'::app.movement_type
              )
              or (
                sm.movement_type = 'closed_period'::app.movement_type
                and sm.closed_bucket = 'waste'
              )
            )
        ),
        0
      ),
      coalesce(
        sum(-sm.quantity) filter (
          where
            sm.quantity < 0
            and (
              sm.movement_type = 'count_adjustment'::app.movement_type
              or (
                sm.movement_type = 'closed_period'::app.movement_type
                and sm.closed_bucket = 'count'
              )
            )
        ),
        0
      ),
      coalesce(
        sum(-sm.quantity) filter (
          where
            sm.quantity < 0
            and (
              sm.movement_type = 'sort_out'::app.movement_type
              or (
                sm.movement_type = 'closed_period'::app.movement_type
                and (
                  sm.closed_bucket = 'sort_transfer'
                  or sm.closed_economic_kind = 'sort_out'
                )
              )
            )
        ),
        0
      )
    ]::numeric[]
  from
    app.stock_movements sm
  where
    sm.item_id = p_item_id
    and sm.occurred_at > p_doc_at
    and sm.occurred_at <= p_change
    and sm.movement_type <> 'cost_adjustment'::app.movement_type;
$$;

comment on function app.closed_bucket_weights (uuid, timestamptz, timestamptz) is 'Quantity weights for COGS, waste, count, and sort_transfer since the document. Quantity 0 rows have no weight.';

revoke all on function app.closed_bucket_weights (uuid, timestamptz, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.closed_allocation (
  p_item_id uuid,
  p_document_id bigint,
  p_value_delta numeric,
  p_qty_delta numeric,
  p_affected_qty numeric,
  p_doc_at timestamptz,
  p_change timestamptz
) returns jsonb language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_on_qty numeric(20, 6);
  v_on_value numeric(14, 2);
  v_on_now numeric(20, 6);
  v_out numeric(20, 6);
  v_den numeric(20, 6);
  v_known boolean;
  v_held_qty numeric(20, 6);
  v_raw numeric(14, 2);
  v_held numeric(14, 2);
  v_consumed numeric(14, 2);
  v_natural numeric(14, 2);
  v_overflow numeric(14, 2);
  v_weights numeric[];
  v_parts numeric[];
  v_natural_parts numeric[];
  v_overflow_parts numeric[];
  v_weight_sum numeric;
  v_consume_sum numeric;
begin
  select
    balance.on_hand_qty,
    balance.on_hand_value
  into
    v_on_qty,
    v_on_value
  from
    app.item_balances balance
  where
    balance.item_id = p_item_id;

  v_on_qty := coalesce(v_on_qty, 0);
  v_on_value := coalesce(v_on_value, 0);
  v_on_now := greatest(v_on_qty, 0);
  v_out := app.closed_net_outflow_qty (p_item_id, p_doc_at, p_change);
  v_den := v_on_now + v_out;
  v_known := p_document_id is not null
  and app.closed_layer_known (p_item_id, p_document_id, p_doc_at, p_change);

  if p_affected_qty = 0 then
    v_held_qty := 0;
    v_raw := p_value_delta;
  elsif v_known then
    v_held_qty := least(v_on_now, p_affected_qty);
    v_raw := pg_catalog.round(p_value_delta * v_held_qty / p_affected_qty, 2);
  elsif v_den = 0 then
    v_held_qty := 0;
    v_raw := 0;
  else
    v_held_qty := p_affected_qty * v_on_now / v_den;
    v_raw := pg_catalog.round(p_value_delta * v_held_qty / p_affected_qty, 2);
  end if;

  if v_on_qty > 0
  and v_raw < -v_on_value then
    v_held := -v_on_value;
    v_overflow := pg_catalog.round(v_raw - v_held, 2);
  else
    v_held := v_raw;
    v_overflow := 0;
  end if;

  -- The cap overflow is not a share of the original layer. It follows only
  -- this item's own consumption, never a sort that moved the layer onward.
  v_natural := pg_catalog.round(p_value_delta - v_raw, 2);
  v_consumed := pg_catalog.round(v_natural + v_overflow, 2);
  v_weights := app.closed_bucket_weights (p_item_id, p_doc_at, p_change);
  v_weight_sum := v_weights[1] + v_weights[2] + v_weights[3] + v_weights[4];
  v_consume_sum := v_weights[1] + v_weights[2] + v_weights[3];

  if v_natural = 0 then
    v_natural_parts := array[0, 0, 0, 0]::numeric[];
  elsif v_weight_sum = 0 then
    v_natural_parts := array[v_natural, 0, 0, 0]::numeric[];
  else
    v_natural_parts := app.split_money (v_natural, v_weights);
  end if;

  if v_overflow = 0 then
    v_overflow_parts := array[0, 0, 0]::numeric[];
  elsif v_consume_sum = 0 then
    v_overflow_parts := array[v_overflow, 0, 0]::numeric[];
  else
    v_overflow_parts := app.split_money (
      v_overflow,
      array[v_weights[1], v_weights[2], v_weights[3]]
    );
  end if;

  v_parts := array[
    v_natural_parts[1] + v_overflow_parts[1],
    v_natural_parts[2] + v_overflow_parts[2],
    v_natural_parts[3] + v_overflow_parts[3],
    v_natural_parts[4]
  ]::numeric[];

  return pg_catalog.jsonb_build_object(
    'known',
    v_known,
    'held_qty',
    v_held_qty,
    'raw_held',
    v_raw,
    'held',
    v_held,
    'consumed',
    v_consumed,
    'cogs',
    v_parts[1],
    'waste',
    v_parts[2],
    'count',
    v_parts[3],
    'sort_transfer',
    v_parts[4],
    'on_hand_qty',
    v_on_qty,
    'on_hand_value',
    v_on_value,
    'qty_delta',
    p_qty_delta
  );
end;
$$;

comment on function app.closed_allocation (
  uuid,
  bigint,
  numeric,
  numeric,
  numeric,
  timestamptz,
  timestamptz
) is 'Held and consumption shares of one closed correction. The cap binds only while on-hand quantity is positive. A zero affected quantity holds the whole value delta.';

revoke all on function app.closed_allocation (
  uuid,
  bigint,
  numeric,
  numeric,
  numeric,
  timestamptz,
  timestamptz
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_closed_item_rows (
  p_cause uuid,
  p_item_id uuid,
  p_at timestamptz,
  p_qty_delta numeric,
  p_value_delta numeric,
  p_allocation jsonb,
  p_economic text,
  p_source_kind text,
  p_source_id text,
  p_reason_code text,
  p_report_class text,
  p_waste_chain uuid,
  p_post_receipt boolean,
  p_depth integer,
  p_visited uuid[]
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_shift text;
  v_cogs numeric(14, 2);
  v_waste numeric(14, 2);
  v_count numeric(14, 2);
  v_sort numeric(14, 2);
  v_batch record;
  v_out record;
  v_group_value numeric(14, 2);
  v_group_qty numeric(20, 6);
  v_weights numeric[];
  v_i integer;
  v_share numeric(14, 2);
  v_child jsonb;
  v_j integer;
  v_piece numeric(14, 2);
  v_batch_shares numeric[];
  v_out_shares numeric[];
  v_doc_at timestamptz;
  v_doc_id bigint;
  v_visited_next uuid[];
  v_out_weights numeric[];
begin
  v_shift := app.closed_containing_shift (p_at);
  v_cogs := (p_allocation ->> 'cogs')::numeric;
  v_waste := (p_allocation ->> 'waste')::numeric;
  v_count := (p_allocation ->> 'count')::numeric;
  v_sort := (p_allocation ->> 'sort_transfer')::numeric;

  if p_post_receipt
  and (
    p_value_delta <> 0
    or p_qty_delta <> 0
  ) then
    perform app.insert_closed_movement (
      p_cause,
      p_item_id,
      p_at,
      p_qty_delta,
      p_value_delta,
      'inventory',
      p_economic,
      v_shift,
      p_source_kind,
      p_source_id,
      p_reason_code,
      p_report_class,
      p_waste_chain,
      null,
      null,
      0,
      case
        when p_value_delta < 0 then 8
        else 0
      end
    );
  end if;

  if v_cogs <> 0 then
    perform app.insert_closed_movement (
      p_cause,
      p_item_id,
      p_at,
      0,
      -v_cogs,
      'cogs',
      null,
      v_shift,
      p_source_kind,
      p_source_id,
      p_reason_code,
      p_report_class,
      p_waste_chain,
      null,
      null,
      0,
      case
        when -v_cogs < 0 then 9
        else 1
      end
    );
  end if;

  if v_waste <> 0 then
    perform app.insert_closed_movement (
      p_cause,
      p_item_id,
      p_at,
      0,
      -v_waste,
      'waste',
      null,
      v_shift,
      p_source_kind,
      p_source_id,
      p_reason_code,
      p_report_class,
      p_waste_chain,
      null,
      null,
      0,
      case
        when -v_waste < 0 then 10
        else 2
      end
    );
  end if;

  if v_count <> 0 then
    perform app.insert_closed_movement (
      p_cause,
      p_item_id,
      p_at,
      0,
      -v_count,
      'count',
      null,
      v_shift,
      p_source_kind,
      p_source_id,
      p_reason_code,
      p_report_class,
      p_waste_chain,
      null,
      null,
      0,
      case
        when -v_count < 0 then 11
        else 3
      end
    );
  end if;

  if v_sort = 0 then
    return;
  end if;

  -- Paired-leg guarantee: never post a sending sort_transfer leg unless every
  -- receiving leg can be posted atomically within depth limit 8 and without cycles.
  if p_depth >= 8 then
    raise exception 'sort_transfer propagation depth limit exceeded'
      using errcode = '54001';
  end if;

  if p_item_id = any (p_visited) then
    raise exception 'sort_transfer propagation cycle detected'
      using errcode = '54001';
  end if;

  v_visited_next := p_visited || p_item_id;

  if p_source_id is not null and p_source_id ~ '^[0-9]+$' then
    v_doc_id := p_source_id::bigint;
    select
      doc.occurred_at
    into v_doc_at
    from
      app.stock_movements doc
    where
      doc.id = v_doc_id;
  end if;

  v_doc_at := coalesce(v_doc_at, '-infinity'::timestamptz);
  v_group_value := 0;
  v_group_qty := 0;

  for v_batch in
    select
      sm.batch_id,
      coalesce(
        (
          select
            sum(
              incoming.total_cost + coalesce(
                (
                  select
                    sum(ca.total_cost)
                  from
                    app.stock_movements ca
                  where
                    ca.adjusts_movement_id = incoming.id
                    and ca.movement_type = 'cost_adjustment'::app.movement_type
                    and ca.settlement_event_id is null
                ),
                0
              )
            )
          from
            app.stock_movements incoming
          where
            incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as transferred,
      coalesce(
        (
          select
            sum(incoming.quantity)
          from
            app.stock_movements incoming
          where
            incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as qty
    from
      app.stock_movements sm
    where
      sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > v_doc_at
      and sm.occurred_at <= p_at
    group by
      sm.batch_id
    order by
      min(sm.id)
  loop
    v_group_value := v_group_value + v_batch.transferred;
    v_group_qty := v_group_qty + v_batch.qty;
  end loop;

  if v_group_value = 0
  and v_group_qty = 0 then
    raise exception 'sort_transfer propagation has no target sort outputs'
      using errcode = '54001';
  end if;

  -- The group total is known only after the loop. Split once, by effective
  -- transfer value when that total is not 0 and by quantity otherwise.
  v_weights := '{}'::numeric[];

  for v_batch in
    select
      sm.batch_id,
      coalesce(
        (
          select
            sum(
              incoming.total_cost + coalesce(
                (
                  select
                    sum(ca.total_cost)
                  from
                    app.stock_movements ca
                  where
                    ca.adjusts_movement_id = incoming.id
                    and ca.movement_type = 'cost_adjustment'::app.movement_type
                    and ca.settlement_event_id is null
                ),
                0
              )
            )
          from
            app.stock_movements incoming
          where
            incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as transferred,
      coalesce(
        (
          select
            sum(incoming.quantity)
          from
            app.stock_movements incoming
          where
            incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as qty
    from
      app.stock_movements sm
    where
      sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > v_doc_at
      and sm.occurred_at <= p_at
    group by
      sm.batch_id
    order by
      min(sm.id)
  loop
    if v_group_value <> 0 then
      v_weights := v_weights || v_batch.transferred;
    else
      v_weights := v_weights || v_batch.qty;
    end if;
  end loop;

  v_batch_shares := app.split_money (v_sort, v_weights);

  -- Pre-validate every batch with a non-zero share before posting the sending leg.
  v_i := 0;
  for v_batch in
    select
      sm.batch_id
    from
      app.stock_movements sm
    where
      sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > v_doc_at
      and sm.occurred_at <= p_at
    group by
      sm.batch_id
    order by
      min(sm.id)
  loop
    v_i := v_i + 1;
    v_share := v_batch_shares[v_i];
    if v_share = 0 then
      continue;
    end if;

    v_out_weights := '{}'::numeric[];
    v_group_value := 0;
    v_group_qty := 0;

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select
              sum(ca.total_cost)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from
        app.stock_movements incoming
      where
        incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by
        incoming.event_position,
        incoming.piece_position,
        incoming.id
    loop
      v_group_value := v_group_value + v_out.eff_value;
      v_group_qty := v_group_qty + v_out.quantity;
    end loop;

    if v_group_value = 0 and v_group_qty = 0 then
      raise exception 'sort_transfer propagation has no target sort outputs'
        using errcode = '54001';
    end if;

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select
              sum(ca.total_cost)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from
        app.stock_movements incoming
      where
        incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by
        incoming.event_position,
        incoming.piece_position,
        incoming.id
    loop
      if v_group_value <> 0 then
        v_out_weights := v_out_weights || v_out.eff_value;
      else
        v_out_weights := v_out_weights || v_out.quantity;
      end if;
    end loop;

    v_out_shares := app.split_money (v_share, v_out_weights);
    v_j := 0;
    for v_out in
      select
        incoming.item_id
      from
        app.stock_movements incoming
      where
        incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by
        incoming.event_position,
        incoming.piece_position,
        incoming.id
    loop
      v_j := v_j + 1;
      if v_out_shares[v_j] <> 0 and v_out.item_id = any (v_visited_next) then
        raise exception 'sort_transfer propagation cycle detected'
          using errcode = '54001';
      end if;
    end loop;
  end loop;

  perform app.insert_closed_movement (
    p_cause,
    p_item_id,
    p_at,
    0,
    -v_sort,
    'sort_transfer',
    null,
    v_shift,
    p_source_kind,
    p_source_id,
    p_reason_code,
    p_report_class,
    p_waste_chain,
    null,
    null,
    0,
    case
      when -v_sort < 0 then 12
      else 4
    end
  );

  v_i := 0;

  for v_batch in
    select
      sm.batch_id
    from
      app.stock_movements sm
    where
      sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > v_doc_at
      and sm.occurred_at <= p_at
    group by
      sm.batch_id
    order by
      min(sm.id)
  loop
    v_i := v_i + 1;
    v_share := v_batch_shares[v_i];

    if v_share = 0 then
      continue;
    end if;

    v_weights := '{}'::numeric[];
    v_group_value := 0;
    v_group_qty := 0;

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select
              sum(ca.total_cost)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from
        app.stock_movements incoming
      where
        incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by
        incoming.event_position,
        incoming.piece_position,
        incoming.id
    loop
      v_group_value := v_group_value + v_out.eff_value;
      v_group_qty := v_group_qty + v_out.quantity;
    end loop;

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select
              sum(ca.total_cost)
            from
              app.stock_movements ca
            where
              ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from
        app.stock_movements incoming
      where
        incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by
        incoming.event_position,
        incoming.piece_position,
        incoming.id
    loop
      if v_group_value <> 0 then
        v_weights := v_weights || v_out.eff_value;
      else
        v_weights := v_weights || v_out.quantity;
      end if;
    end loop;

    v_out_shares := app.split_money (v_share, v_weights);
    v_j := 0;

    for v_out in
      select
        incoming.id,
        incoming.item_id,
        incoming.quantity,
        incoming.occurred_at
      from
        app.stock_movements incoming
      where
        incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by
        incoming.event_position,
        incoming.piece_position,
        incoming.id
    loop
      v_j := v_j + 1;
      v_piece := v_out_shares[v_j];

      if v_piece = 0 then
        continue;
      end if;

      perform app.insert_closed_movement (
        p_cause,
        v_out.item_id,
        p_at,
        0,
        v_piece,
        'sort_transfer',
        null,
        v_shift,
        p_source_kind,
        p_source_id,
        p_reason_code,
        p_report_class,
        p_waste_chain,
        null,
        null,
        0,
        case
          when v_piece < 0 then 8
          else 0
        end
      );

      v_child := app.closed_allocation (
        v_out.item_id,
        v_out.id,
        v_piece,
        0,
        v_out.quantity,
        v_out.occurred_at,
        p_at
      );

      -- The receiving row is the output's receipt. Do not post an inventory row.
      -- Force the sort weight off the output's own allocation by posting only
      -- its consumption recognitions. A further sort is a nested call.
      perform app.post_closed_item_rows (
        p_cause,
        v_out.item_id,
        p_at,
        0,
        v_piece,
        v_child,
        null,
        p_source_kind,
        p_source_id,
        p_reason_code,
        p_report_class,
        p_waste_chain,
        false,
        p_depth + 1,
        v_visited_next
      );
    end loop;
  end loop;
end;
$$;

comment on function app.post_closed_item_rows (
  uuid,
  uuid,
  timestamptz,
  numeric,
  numeric,
  jsonb,
  text,
  text,
  text,
  text,
  text,
  uuid,
  boolean,
  integer,
  uuid[]
) is 'Write one item''s closed rows and, when value was sorted onward, one receiving row per output plus that output''s own recognition. sort_transfer is only the matched pair.';

revoke all on function app.post_closed_item_rows (
  uuid,
  uuid,
  timestamptz,
  numeric,
  numeric,
  jsonb,
  text,
  text,
  text,
  text,
  text,
  uuid,
  boolean,
  integer,
  uuid[]
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.wake_closed_cost_basis (p_cause uuid, p_item_id uuid) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_order text;
begin
  for v_order in
    select
      state.order_id
    from
      app.accounting_work_state state
    where
      state.last_outcome = 'blocked'
      and state.last_reason = 'missing_cost_basis'
      and state.blocked_item_ids @> array[p_item_id]
    order by
      state.order_id
  loop
    perform app.enqueue_accounting_event (
      v_order,
      'cost_basis',
      'closed:' || p_cause::text || ':' || v_order,
      null,
      null
    );
  end loop;
end;
$$;

comment on function app.wake_closed_cost_basis (uuid, uuid) is 'After a closed receipt establishes a cost basis, enqueue orders parked on missing_cost_basis for that item. The source key is stable.';

revoke all on function app.wake_closed_cost_basis (uuid, uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.finish_closed_cause (p_cause uuid, p_items uuid[]) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_item uuid;
  v_change timestamptz;
begin
  if (app.current_accounting_posting ()).id is null then
    perform app.assert_ledger_write_allowed ();
    perform app.lock_owner_sync_shares ();
    v_posting_token := app.open_accounting_posting('finish_closed_cause', p_cause);
  end if;

  v_change := app.note_change_instant ();

  foreach v_item in array p_items loop
    perform app.invalidate_checkpoints_from (v_item, v_change, 'closed_cause');
  end loop;

  perform app.prepare_balance_locks (p_items);

  perform app.replay_execute (
    app.recompute_item_set (p_items),
    '[]'::jsonb,
    p_cause,
    true
  );

  perform app.finish_accounting_posting(v_posting_token);
end;
$$;

comment on function app.finish_closed_cause (uuid, uuid[]) is 'Invalidate checkpoints at or after the change, then replay so balances come from the walk.';

revoke all on function app.finish_closed_cause (uuid, uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_closed_document_correction (
  p_cause uuid,
  p_item_id uuid,
  p_document_id bigint,
  p_value_delta numeric,
  p_qty_delta numeric,
  p_affected_qty numeric,
  p_source_kind text,
  p_source_id text,
  p_economic_kind text,
  p_reason_code text,
  p_report_class text,
  p_waste_chain uuid
) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_cause uuid;
  v_change timestamptz;
  v_doc_at timestamptz;
  v_allocation jsonb;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  v_cause := coalesce(p_cause, pg_catalog.gen_random_uuid ());
  v_posting_token := app.open_accounting_posting('post_closed_document_correction', v_cause);
  v_change := app.note_change_instant ();

  select
    sm.occurred_at
  into v_doc_at
  from
    app.stock_movements sm
  where
    sm.id = p_document_id;

  if v_doc_at is null then
    v_doc_at := v_change;
  end if;

  if p_qty_delta < 0
  and coalesce(
    (
      select
        balance.avg_cost
      from
        app.item_balances balance
      where
        balance.item_id = p_item_id
    ),
    0
  ) <= 0
  and not exists (
    select
      1
    from
      app.item_provisional_seeds seed
    where
      seed.item_id = p_item_id
  ) then
    perform app.ensure_provisional_seed (p_item_id);
  end if;

  v_allocation := app.closed_allocation (
    p_item_id,
    p_document_id,
    p_value_delta,
    p_qty_delta,
    p_affected_qty,
    v_doc_at,
    v_change
  );

  perform app.post_closed_item_rows (
    v_cause,
    p_item_id,
    v_change,
    p_qty_delta,
    p_value_delta,
    v_allocation,
    p_economic_kind,
    p_source_kind,
    coalesce(p_source_id, p_document_id::text),
    p_reason_code,
    p_report_class,
    p_waste_chain,
    true,
    0,
    '{}'::uuid[]
  );

  if p_economic_kind in ('purchase', 'opening', 'sort_in')
  and p_qty_delta >= 0 then
    perform app.wake_closed_cost_basis (v_cause, p_item_id);
  end if;

  perform app.finish_closed_cause (v_cause, array[p_item_id]);

  perform app.finish_accounting_posting(v_posting_token);
  return v_cause;
end;
$$;

comment on function app.post_closed_document_correction (
  uuid,
  uuid,
  bigint,
  numeric,
  numeric,
  numeric,
  text,
  text,
  text,
  text,
  text,
  uuid
) is 'Post one closed correction of a document and replay the item. A missing cost basis for an added outflow raises P0001 missing_cost_basis before any row is written.';

revoke all on function app.post_closed_document_correction (
  uuid,
  uuid,
  bigint,
  numeric,
  numeric,
  numeric,
  text,
  text,
  text,
  text,
  text,
  uuid
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_closed_legs (p_cause uuid, p_legs jsonb) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_cause uuid;
  v_change timestamptz;
  v_leg jsonb;
  v_items uuid[] := '{}'::uuid[];
  v_item uuid;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  v_cause := coalesce(p_cause, pg_catalog.gen_random_uuid ());
  v_posting_token := app.open_accounting_posting('post_closed_legs', v_cause);
  v_change := app.note_change_instant ();

  for v_leg in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(p_legs) as elem (value)
  loop
    v_item := (v_leg ->> 'item_id')::uuid;
    v_items := v_items || v_item;

    perform app.insert_closed_movement (
      v_cause,
      v_item,
      v_change,
      coalesce((v_leg ->> 'quantity')::numeric, 0),
      (v_leg ->> 'total_cost')::numeric,
      v_leg ->> 'bucket',
      v_leg ->> 'economic_kind',
      app.closed_containing_shift (v_change),
      coalesce(v_leg ->> 'source_kind', 'manual'),
      coalesce(v_leg ->> 'source_id', v_cause::text),
      v_leg ->> 'reason_code',
      v_leg ->> 'report_class',
      (v_leg ->> 'waste_chain_id')::uuid,
      null,
      null,
      null,
      coalesce((v_leg ->> 'piece')::integer, 0)
    );
  end loop;

  perform app.finish_closed_cause (v_cause, v_items);

  perform app.finish_accounting_posting(v_posting_token);
  return v_cause;
end;
$$;

comment on function app.post_closed_legs (uuid, jsonb) is 'Post an explicit list of closed rows for one cause, then replay. Used when the rows are the correction, including a reason move whose net is zero.';

revoke all on function app.post_closed_legs (uuid, jsonb)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.backdated_batch_is_closed (p_pending jsonb) returns boolean language plpgsql volatile security definer
set
  search_path = '' as $$
declare
  v_window timestamptz;
begin
  if p_pending is null
  or pg_catalog.jsonb_typeof(p_pending) <> 'array'
  or pg_catalog.jsonb_array_length(p_pending) = 0 then
    return false;
  end if;

  v_window := app.restatement_window_start (app.note_change_instant ());

  return (
    select
      bool_and((elem.value ->> 'occurred_at')::timestamptz < v_window)
    from
      pg_catalog.jsonb_array_elements(p_pending) as elem (value)
  );
end;
$$;

comment on function app.backdated_batch_is_closed (jsonb) is 'True when every row of the batch is strictly before the window. An in-window batch keeps today''s restatement. note_change_instant is read and not taken again when it is already set.';

revoke all on function app.backdated_batch_is_closed (jsonb)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_closed_backdated_batch (p_batch_id uuid, p_pending jsonb) returns bigint[] language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_elem jsonb;
  v_ids bigint[] := '{}'::bigint[];
  v_id bigint;
  v_items uuid[] := '{}'::uuid[];
  v_change timestamptz;
  v_type text;
  v_qty numeric;
  v_total numeric;
  v_unit numeric;
  v_bucket text;
  v_priced jsonb := '[]'::jsonb;
  v_mixed uuid;
  v_taken_qty numeric := 0;
  v_loss_qty numeric := 0;
  v_out_n integer := 0;
  v_out_i integer := 0;
  v_taken_value numeric := 0;
  v_loss_value numeric := 0;
  v_out_value numeric := 0;
  v_left_value numeric := 0;
  v_share numeric := 0;
  v_as_of record;
begin
  if (app.current_accounting_posting ()).id is null then
    perform app.assert_ledger_write_allowed ();
    perform app.lock_owner_sync_shares ();
    v_posting_token := app.open_accounting_posting ('post_closed_backdated_batch', p_batch_id);
  end if;

  v_change := app.note_change_instant ();

  -- A closed sort is one transition. Price the quantity taken from the
  -- current basis and allocate it across the outputs and the loss.
  select
    (
      array_agg(line.item_id) filter (
        where
          line.movement_type in ('sort_out', 'sort_loss')
      )
    )[1],
    coalesce(
      sum(abs(line.quantity)) filter (
        where
          line.movement_type in ('sort_out', 'sort_loss')
      ),
      0
    ),
    coalesce(
      sum(abs(line.quantity)) filter (
        where
          line.movement_type = 'sort_loss'
      ),
      0
    ),
    coalesce(
      count(*) filter (
        where
          line.movement_type = 'sort_in'
      ),
      0
    )
  into
    v_mixed,
    v_taken_qty,
    v_loss_qty,
    v_out_n
  from
    (
      select
        (elem.value ->> 'item_id')::uuid as item_id,
        elem.value ->> 'movement_type' as movement_type,
        (elem.value ->> 'quantity')::numeric as quantity
      from
        pg_catalog.jsonb_array_elements(p_pending) as elem (value)
    ) line;

  if v_taken_qty > 0 then
    select
      state.*
    into v_as_of
    from
      app.closed_sort_state (v_mixed, v_change) as state;

    if v_as_of.has_uncovered_deficit
    or v_as_of.on_hand_qty <= 0
    or v_taken_qty > v_as_of.on_hand_qty then
      raise exception 'not enough stock to sort: on_hand_qty %, requested %',
        v_as_of.on_hand_qty,
        v_taken_qty::numeric(20, 6)
        using errcode = '22023';
    end if;

    if v_taken_qty = v_as_of.on_hand_qty then
      v_taken_value := v_as_of.on_hand_value;
    else
      v_taken_value := pg_catalog.round(
        v_as_of.on_hand_value * v_taken_qty / v_as_of.on_hand_qty,
        2
      );
    end if;

    if v_loss_qty > 0 then
      v_loss_value := pg_catalog.round(v_taken_value * v_loss_qty / v_taken_qty, 2);

      if v_loss_value < 0 then
        v_loss_value := 0;
      elsif v_loss_value > v_taken_value then
        v_loss_value := v_taken_value;
      end if;
    end if;

    v_out_value := v_taken_value - v_loss_value;
    v_left_value := v_out_value;
  end if;

  -- Price every unpriced outflow before the first insert. A missing basis
  -- leaves the batch unposted.
  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(p_pending) as elem (value)
  loop
    v_type := v_elem ->> 'movement_type';
    v_qty := (v_elem ->> 'quantity')::numeric;
    v_total := coalesce((v_elem ->> 'total_cost')::numeric, 0);

    if v_qty < 0
    and v_type in ('sale', 'waste', 'count_adjustment')
    and v_total = 0
    and coalesce((v_elem ->> 'is_input_total')::boolean, false) = false then
      v_unit := app.closed_unit_cost ((v_elem ->> 'item_id')::uuid);

      if v_unit is null then
        raise exception 'missing_cost_basis'
          using errcode = 'P0001',
          detail = 'missing_cost_basis';
      end if;

      v_total := -pg_catalog.round(abs(v_qty) * v_unit, 2);
    end if;

    if v_type = 'sort_out' then
      v_total := -(v_taken_value - v_loss_value);
    elsif v_type = 'sort_loss' then
      v_total := -v_loss_value;
    elsif v_type = 'sort_in' then
      v_out_i := v_out_i + 1;

      if v_out_i = v_out_n then
        v_total := v_left_value;
      else
        v_share := pg_catalog.round(
          v_out_value * abs(v_qty) / nullif(v_taken_qty - v_loss_qty, 0),
          2
        );

        if v_share < 0 then
          v_share := 0;
        elsif v_share > v_left_value then
          v_share := v_left_value;
        end if;

        v_left_value := v_left_value - v_share;
        v_total := v_share;
      end if;
    end if;

    v_bucket := case
      when v_type in ('waste', 'sort_loss') then 'waste'
      when v_type = 'sale' then 'cogs'
      when v_type = 'count_adjustment' then 'count'
      else 'inventory'
    end;

    v_priced := v_priced || pg_catalog.jsonb_build_array(
      v_elem || pg_catalog.jsonb_build_object('total_cost', v_total, 'closed_bucket', v_bucket)
    );
  end loop;

  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(v_priced) as elem (value)
  loop
    v_type := v_elem ->> 'movement_type';
    v_qty := (v_elem ->> 'quantity')::numeric;
    v_total := (v_elem ->> 'total_cost')::numeric;
    v_bucket := v_elem ->> 'closed_bucket';
    v_items := v_items || (v_elem ->> 'item_id')::uuid;

    v_id := app.insert_closed_movement (
      p_batch_id,
      (v_elem ->> 'item_id')::uuid,
      v_change,
      v_qty,
      v_total,
      v_bucket,
      v_type,
      app.closed_containing_shift (v_change),
      v_type,
      coalesce(v_elem ->> 'source_id', p_batch_id::text),
      null,
      null,
      null,
      null,
      null,
      null,
      0
    );

    if v_type = 'purchase' then
      v_ids := v_ids || v_id;
    end if;

    if v_type in ('purchase', 'opening', 'sort_in') then
      perform app.wake_closed_cost_basis (p_batch_id, (v_elem ->> 'item_id')::uuid);
    end if;
  end loop;

  perform app.finish_closed_cause (p_batch_id, v_items);
  perform app.finish_accounting_posting (v_posting_token);

  return v_ids;
end;
$$;

comment on function app.post_closed_backdated_batch (uuid, jsonb) is 'A back-dated batch whose instants are all before the window. Added outflows are priced from the current basis before anything is inserted. Purchases keep their own totals. One returned id per purchase line.';

revoke all on function app.post_closed_backdated_batch (uuid, jsonb)
from
  public,
  anon,
  authenticated,
  service_role;

-- ============================================================================
-- Frozen input and the loaded marker.
-- ============================================================================
create function app.order_processing_input_id (p_order_id text) returns bigint language sql stable security definer
set
  search_path = '' as $$
  select
    case
      when exists (
        select
          1
        from
          app.activation_history_input frozen
        where
          frozen.order_id = p_order_id
          and not exists (
            select
              1
            from
              app.activation_history_posted posted
            where
              posted.order_id = frozen.order_id
              and posted.cost_input_id = frozen.cost_input_id
          )
      ) then (
        select
          frozen.cost_input_id
        from
          app.activation_history_input frozen
        where
          frozen.order_id = p_order_id
      )
      else (
        select
          input.id
        from
          app.pos_cost_inputs input
        where
          input.order_id = p_order_id
        order by
          input.input_revision desc
        limit
          1
      )
    end;
$$;

comment on function app.order_processing_input_id (text) is 'The frozen cost input until that input has a durable posting proof. After the proof, the latest input, including an edit that arrived while the input was frozen.';

revoke all on function app.order_processing_input_id (text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.maybe_mark_activation_loaded () returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  if exists (
    select
      1
    from
      app.activation_history_loaded
  ) then
    return;
  end if;

  if not exists (
    select
      1
    from
      app.activation_history_bound
  ) then
    return;
  end if;

  if exists (
    select
      1
    from
      app.activation_history_input frozen
    where
      not exists (
        select
          1
        from
          app.activation_history_posted posted
        where
          posted.order_id = frozen.order_id
          and posted.cost_input_id = frozen.cost_input_id
      )
  ) then
    return;
  end if;

  insert into
    app.activation_history_loaded (loaded_at)
  values
    (pg_catalog.clock_timestamp ());
end;
$$;

comment on function app.maybe_mark_activation_loaded () is 'Set the loaded marker once an activation bound exists and every frozen input has a posting receipt. A bound with no inputs completes. A bound that was never inserted leaves the marker unset. Blocked and disposition_pending do not count.';

revoke all on function app.maybe_mark_activation_loaded ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.trg_activation_history_bound () returns trigger language plpgsql security definer
set
  search_path = '' as $$
declare
  v_bound timestamptz := pg_catalog.clock_timestamp();
begin
  insert into
    app.activation_history_bound (bound_at, stock_started_at)
  values
    (v_bound, new.stock_started_at);

  insert into
    app.activation_history_input (order_id, bound_at, cost_input_id, ordered_at)
  select distinct
    on (event.order_id) event.order_id,
    v_bound,
    input.id,
    snap.ordered_at
  from
    app.accounting_work_events event
    join app.pos_cost_inputs input on input.id = event.cost_input_id
    join app.pos_order_snapshots snap on snap.id = input.snapshot_id
  where
    event.created_at <= v_bound
    and event.cause = 'pos_input'
  order by
    event.order_id,
    input.input_revision desc;

  if not exists (
    select
      1
    from
      app.activation_history_input
  ) then
    insert into
      app.activation_history_loaded (loaded_at)
    values
      (pg_catalog.clock_timestamp ());
  end if;

  return null;
end;
$$;

comment on function app.trg_activation_history_bound () is 'On activation insert, freeze the latest cost input of every order whose event already existed. An empty copy completes the bound. Later orders are not part of it.';

revoke all on function app.trg_activation_history_bound ()
from
  public,
  anon,
  authenticated,
  service_role;

create trigger trg_inventory_activation_history
after insert on app.inventory_activation for each row
execute function app.trg_activation_history_bound ();

create function app.note_activation_history_posted () returns trigger language plpgsql security definer
set
  search_path = '' as $$
begin
  if new.receipt_kind = 'posting' then
    insert into
      app.activation_history_posted (order_id, cost_input_id, application_id)
    select
      new.order_id,
      new.cost_input_id,
      new.id
    from
      app.activation_history_input frozen
    where
      frozen.order_id = new.order_id
      and frozen.cost_input_id = new.cost_input_id
    on conflict (order_id) do nothing;
  end if;

  return new;
end;
$$;

comment on function app.note_activation_history_posted () is 'Record the frozen input the first time a posting receipt is written for it. A later owner does not erase the proof.';

revoke all on function app.note_activation_history_posted ()
from
  public,
  anon,
  authenticated,
  service_role;

create trigger trg_activation_history_posted
after insert on app.order_cost_applications for each row
execute function app.note_activation_history_posted ();

create function app.post_closed_historical_order (
  p_order_id text,
  p_cost_input_id bigint,
  p_attempt_id uuid,
  p_work_generation integer
) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_res jsonb;
  v_elem jsonb;
  v_item uuid;
  v_qty numeric(20, 6);
  v_unit numeric(20, 6);
  v_total numeric(14, 2);
  v_cause uuid;
  v_change timestamptz;
  v_shift text;
  v_app bigint;
  v_items uuid[] := '{}'::uuid[];
  v_snap_id bigint;
  v_ordered timestamptz;
  v_requirements jsonb := '[]'::jsonb;
begin
  perform app.assert_ledger_lock_held ();

  v_res := app.resolve_order_requirements (p_order_id, null);

  if v_res ->> 'status' is distinct from 'ready' then
    return pg_catalog.jsonb_build_object(
      'outcome',
      'incomplete',
      'reason',
      coalesce(v_res ->> 'status', 'incomplete')
    );
  end if;

  select
    order_row.shift_id,
    snap.id,
    snap.ordered_at
  into
    v_shift,
    v_snap_id,
    v_ordered
  from
    app.pos_orders order_row
    join app.pos_cost_inputs input on input.order_id = order_row.id
    join app.pos_order_snapshots snap on snap.id = input.snapshot_id
  where
    order_row.id = p_order_id
    and input.id = p_cost_input_id;

  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(coalesce(v_res -> 'requirements', '[]'::jsonb)) as elem (value)
  loop
    v_item := (v_elem ->> 'stock_item_id')::uuid;
    v_qty := (v_elem ->> 'quantity')::numeric;

    if v_qty is null or v_qty = 0 then
      continue;
    end if;

    select
      balance.avg_cost
    into v_unit
    from
      app.item_balances balance
    where
      balance.item_id = v_item
      and balance.avg_cost > 0;

    if v_unit is null then
      select
        seed.unit_cost
      into v_unit
      from
        app.item_provisional_seeds seed
      where
        seed.item_id = v_item;
    end if;

    if v_unit is null then
      select
        price.unit_cost
      into v_unit
      from
        app.item_opening_prices price
      where
        price.item_id = v_item
        and price.superseded_change_id is null;
    end if;

    if v_unit is null then
      return pg_catalog.jsonb_build_object(
        'outcome',
        'blocked',
        'reason',
        'missing_cost_basis',
        'blocked_item_ids',
        pg_catalog.jsonb_build_array(v_item)
      );
    end if;
    v_total := -pg_catalog.round(v_qty * v_unit, 2);
    v_requirements := v_requirements || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'stock_item_id',
        v_item,
        'quantity',
        v_qty,
        'total',
        v_total
      )
    );
  end loop;

  v_cause := pg_catalog.gen_random_uuid ();
  v_posting_token := app.open_accounting_posting('post_closed_historical_order', v_cause, 'order', p_order_id);
  v_change := app.note_change_instant ();

  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(v_requirements) as elem (value)
  loop
    v_item := (v_elem ->> 'stock_item_id')::uuid;
    v_qty := (v_elem ->> 'quantity')::numeric;
    v_total := (v_elem ->> 'total')::numeric;
    v_items := v_items || v_item;

    declare
      v_hist_move bigint;
      v_hist_run app.accounting_runs := app.current_accounting_posting ();
    begin
      v_hist_move := app.insert_closed_movement (
        v_cause,
        v_item,
        v_change,
        -v_qty,
        v_total,
        'cogs',
        'sale',
        app.closed_containing_shift (v_change),
        'order',
        p_order_id,
        null,
        null,
        null,
        null,
        null,
        null,
        0
      );

      perform app.ensure_source_class_interval (
        'order', p_order_id, v_item, v_change, v_hist_move, 'cogs', null, null, null
      );
      perform app.adjust_recognized_class (
        'order', p_order_id, v_item, 'cogs', null, null, v_qty, -v_total, v_hist_run.id, v_change
      );
    end;
  end loop;

  v_app := pg_catalog.nextval(
    pg_catalog.pg_get_serial_sequence('app.order_cost_applications', 'id')
  );

  insert into
    app.order_cost_applications (
      id,
      order_id,
      cost_input_id,
      snapshot_id,
      receipt_kind,
      disposition,
      occurred_at,
      shift_id,
      signature,
      requirements,
      posting_batch,
      movement_owner_id,
      work_generation,
      attempt_id
    )
  values
    (
      v_app,
      p_order_id,
      p_cost_input_id,
      v_snap_id,
      'posting',
      case
        when v_shift is null then 'none'
        else 'sale'
      end,
      v_ordered,
      v_shift,
      md5('closed|' || p_order_id || '|' || p_cost_input_id::text),
      v_requirements,
      v_cause,
      v_app,
      p_work_generation,
      p_attempt_id
    );

  insert into
    app.order_cost_movement_links (movement_id, application_id, order_id, item_id)
  select
    sm.id,
    v_app,
    p_order_id,
    sm.item_id
  from
    app.stock_movements sm
  where
    sm.batch_id = v_cause;

  insert into
    app.order_cost_state (order_id)
  values
    (p_order_id)
  on conflict (order_id) do nothing;

  update app.order_cost_state head
  set
    latest_input_id = p_cost_input_id,
    latest_application_id = v_app,
    owner_application_id = v_app,
    disposition = 'sale',
    signature = md5('closed|' || p_order_id || '|' || p_cost_input_id::text),
    updated_at = pg_catalog.clock_timestamp ()
  where
    head.order_id = p_order_id;

  perform app.finish_closed_cause (v_cause, v_items);

  perform app.finish_accounting_posting(v_posting_token);
  return pg_catalog.jsonb_build_object(
    'outcome',
    'applied',
    'reason',
    null,
    'application_id',
    v_app,
    'receipt_kind',
    'posting'
  );
end;
$$;

comment on function app.post_closed_historical_order (text, bigint, uuid, integer) is 'First posting of an order discovered after the loaded marker, when the order is after the stock start and before the window. The rows are a closed cause at the change instant.';

revoke all on function app.post_closed_historical_order (text, bigint, uuid, integer)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.record_accrual_version (
  p_span_id bigint,
  p_change_id bigint,
  p_window_start timestamptz,
  p_cost_input_id bigint,
  p_disposition_event_id bigint,
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_qty numeric,
  p_value numeric
) returns bigint language plpgsql security definer
set
  search_path = '' as $$
declare
  v_id bigint;
begin
  insert into
    app.accounting_accrual_versions (
      span_id,
      change_id,
      window_start,
      cost_input_id,
      disposition_event_id,
      source_kind,
      source_id,
      item_id,
      recognized_qty,
      recognized_value
    )
  values
    (
      p_span_id,
      p_change_id,
      p_window_start,
      p_cost_input_id,
      p_disposition_event_id,
      p_source_kind,
      p_source_id,
      p_item_id,
      p_qty,
      p_value
    )
  returning
    id into v_id;

  return v_id;
end;
$$;

comment on function app.record_accrual_version (
  bigint,
  bigint,
  timestamptz,
  bigint,
  bigint,
  text,
  text,
  uuid,
  numeric,
  numeric
) is 'Store one accrual slice. Publish compares it with the recognized contribution and posts only the delta.';

revoke all on function app.record_accrual_version (
  bigint,
  bigint,
  timestamptz,
  bigint,
  bigint,
  text,
  text,
  uuid,
  numeric,
  numeric
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.publish_accrual_delta (
  p_attempt_id uuid,
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_bucket text,
  p_required numeric,
  p_cause uuid
) returns numeric language plpgsql security definer
set
  search_path = '' as $$
declare
  v_recognized numeric(14, 2);
  v_delta numeric(14, 2);
  v_change timestamptz;
  v_version record;
begin
  perform app.assert_ledger_lock_held ();

  v_change := app.note_change_instant ();

  select
    contribution.amount
  into v_recognized
  from
    app.recognized_contribution contribution
  where
    contribution.source_kind = p_source_kind
    and contribution.source_id = p_source_id
    and contribution.item_id = p_item_id
    and contribution.bucket = p_bucket
  for update;

  v_recognized := coalesce(v_recognized, 0);
  v_delta := pg_catalog.round(p_required - v_recognized, 2);

  select
    version.*
  into v_version
  from
    app.accounting_accrual_versions version
  where
    version.source_kind = p_source_kind
    and version.source_id = p_source_id
    and version.item_id = p_item_id
    and version.voided_at is null
  order by
    version.id desc
  limit
    1;

  if v_version.id is not null
  and v_version.recognized_value is distinct from v_recognized then
    update app.accounting_accrual_versions version
    set
      voided_at = v_change
    where
      version.id = v_version.id;

    v_version := null;
  end if;

  if v_delta <> 0 then
    perform app.insert_closed_movement (
      coalesce(p_cause, pg_catalog.gen_random_uuid ()),
      p_item_id,
      v_change,
      0,
      -v_delta,
      p_bucket,
      null,
      app.closed_containing_shift (v_change),
      p_source_kind,
      p_source_id,
      null,
      null,
      null,
      null,
      null,
      null,
      0
    );

    insert into
      app.recognized_contribution (source_kind, source_id, item_id, bucket, amount)
    values
      (
        p_source_kind,
        p_source_id,
        p_item_id,
        p_bucket,
        v_recognized + v_delta
      )
    on conflict (source_kind, source_id, item_id, bucket) do update
    set
      amount = excluded.amount;
  end if;

  insert into
    app.accounting_attempt_progress (attempt_id, status)
  values
    (p_attempt_id, 'processed')
  on conflict (attempt_id) do nothing;

  return v_delta;
end;
$$;

comment on function app.publish_accrual_delta (uuid, text, text, uuid, text, numeric, uuid) is 'Post required minus recognized for one source. A stored accrual that no longer matches the recognized value is voided. The attempt progress row marks the slice committed.';

revoke all on function app.publish_accrual_delta (uuid, text, text, uuid, text, numeric, uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.assert_ledger_write_allowed () returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_is_owner boolean;
  v_db_role text;
  v_jwt_role text;
begin
  v_is_owner := coalesce(app.is_owner (), false);
  v_db_role := coalesce(nullif(pg_catalog.current_setting('role', true), ''), '');
  v_jwt_role := coalesce(
    (
      select
        nullif(pg_catalog.current_setting('request.jwt.claims', true), '')::jsonb ->> 'role'
    ),
    nullif(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    ''
  );

  if not coalesce(
    v_is_owner is true
    or v_db_role = 'service_role'
    or v_jwt_role = 'service_role',
    false
  ) then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  -- Serialize all ledger writes with a single fixed transaction-level advisory lock key.
  perform pg_catalog.pg_advisory_xact_lock(7342750000000000001::bigint);
end;
$$;

create or replace function app.replay_prepare_tables () returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_bulk_truncated boolean := false;
begin
  -- Truncate recompute_row when a user BEFORE TRUNCATE trigger is attached or
  -- its heap grew past 32 KB; otherwise DELETE avoids relfilenode churn and
  -- relcache invalidation on short resumed walks. Opportunistic truncates use
  -- NOWAIT and fall back to predicate DELETE so an active autovacuum worker
  -- holding SHARE UPDATE EXCLUSIVE never trips run_accounting_work's 250ms
  -- lock_timeout. All DELETE branches use non-null scratch keys for safeupdate.
  if exists (
    select
      1
    from
      pg_catalog.pg_trigger trg
    where
      trg.tgrelid = 'ledger_scratch.recompute_row'::regclass
      and not trg.tgisinternal
  ) then
    truncate ledger_scratch.recompute_row;
  elsif pg_catalog.pg_relation_size('ledger_scratch.recompute_row'::regclass) > 32768 then
    begin
      lock table ledger_scratch.recompute_row in access exclusive mode nowait;
      truncate ledger_scratch.recompute_row;
    exception
      when lock_not_available then
        delete from ledger_scratch.recompute_row where movement_id is not null;
    end;
  elsif pg_catalog.pg_relation_size('ledger_scratch.recompute_row'::regclass) > 0 then
    delete from ledger_scratch.recompute_row where movement_id is not null;
  end if;

  if pg_catalog.pg_relation_size('ledger_scratch.recompute_def'::regclass) > 65536
  or pg_catalog.pg_relation_size('ledger_scratch.recompute_effect'::regclass) > 65536
  or pg_catalog.pg_relation_size('ledger_scratch.recompute_override'::regclass) > 65536
  or pg_catalog.pg_relation_size('ledger_scratch.recompute_anchor'::regclass) > 65536 then
    begin
      lock table
        ledger_scratch.recompute_bal,
        ledger_scratch.recompute_def,
        ledger_scratch.recompute_effect,
        ledger_scratch.recompute_piece,
        ledger_scratch.recompute_override,
        ledger_scratch.recompute_seq,
        ledger_scratch.recompute_anchor,
        ledger_scratch.replay_resume,
        ledger_scratch.recompute_cover_pair,
        ledger_scratch.replay_restore_plan,
        ledger_scratch.replay_probe_pieces,
        ledger_scratch.recompute_source_diff,
        ledger_scratch.recompute_dep_target,
        ledger_scratch.recompute_dep_class_target
        in access exclusive mode nowait;
      truncate ledger_scratch.recompute_bal,
      ledger_scratch.recompute_def,
      ledger_scratch.recompute_effect,
      ledger_scratch.recompute_piece,
      ledger_scratch.recompute_override,
      ledger_scratch.recompute_seq,
      ledger_scratch.recompute_anchor,
      ledger_scratch.replay_resume,
      ledger_scratch.recompute_cover_pair,
      ledger_scratch.replay_restore_plan,
      ledger_scratch.replay_probe_pieces,
      ledger_scratch.recompute_source_diff,
      ledger_scratch.recompute_dep_target,
      ledger_scratch.recompute_dep_class_target;
      v_bulk_truncated := true;
    exception
      when lock_not_available then
        v_bulk_truncated := false;
    end;
  end if;

  if not v_bulk_truncated then
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_bal'::regclass) > 524288 then
      begin
        lock table ledger_scratch.recompute_bal in access exclusive mode nowait;
        truncate ledger_scratch.recompute_bal;
      exception
        when lock_not_available then
          delete from ledger_scratch.recompute_bal where item_id is not null;
      end;
    elsif pg_catalog.pg_relation_size('ledger_scratch.recompute_bal'::regclass) > 0 then
      delete from ledger_scratch.recompute_bal where item_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_def'::regclass) > 0 then
      delete from ledger_scratch.recompute_def where movement_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_effect'::regclass) > 0 then
      delete from ledger_scratch.recompute_effect where movement_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_piece'::regclass) > 0 then
      delete from ledger_scratch.recompute_piece where line_key is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_override'::regclass) > 0 then
      delete from ledger_scratch.recompute_override where movement_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_seq'::regclass) > 0 then
      delete from ledger_scratch.recompute_seq where next_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_anchor'::regclass) > 0 then
      delete from ledger_scratch.recompute_anchor where anchor_ord is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.replay_resume'::regclass) > 0 then
      delete from ledger_scratch.replay_resume where item_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_cover_pair'::regclass) > 0 then
      delete from ledger_scratch.recompute_cover_pair where inflow_movement_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.replay_restore_plan'::regclass) > 0 then
      delete from ledger_scratch.replay_restore_plan where checkpoint_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.replay_probe_pieces'::regclass) > 262144 then
      begin
        lock table ledger_scratch.replay_probe_pieces in access exclusive mode nowait;
        truncate ledger_scratch.replay_probe_pieces;
      exception
        when lock_not_available then
          delete from ledger_scratch.replay_probe_pieces where piece_seq is not null;
      end;
    elsif pg_catalog.pg_relation_size('ledger_scratch.replay_probe_pieces'::regclass) > 0 then
      delete from ledger_scratch.replay_probe_pieces where piece_seq is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_source_diff'::regclass) > 0 then
      delete from ledger_scratch.recompute_source_diff where source_kind is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_dep_target'::regclass) > 0 then
      delete from ledger_scratch.recompute_dep_target where operation_id is not null;
    end if;
    if pg_catalog.pg_relation_size('ledger_scratch.recompute_dep_class_target'::regclass) > 0 then
      delete from ledger_scratch.recompute_dep_class_target where operation_id is not null;
    end if;
  end if;
end;
$$;

-- Preserve the outflow walk from order_dispositions with a guarded scratch sequence update.
create or replace function app.replay_outflow (
  p_movement_id bigint,
  p_item_id uuid,
  p_type app.movement_type,
  p_occurred_at timestamptz,
  p_out_qty numeric,
  p_forced_total numeric,
  p_is_pending boolean,
  p_line_key integer,
  p_shift_id text,
  p_source_type text,
  p_source_id text,
  p_note text
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_qty numeric(20, 6);
  v_value numeric(14, 2);
  v_avg numeric(20, 6);
  v_known boolean;
  v_engine boolean;
  v_prov_unit numeric(20, 6);
  v_unit numeric(20, 6);
  v_normal_qty numeric(20, 6);
  v_prov_qty numeric(20, 6);
  v_normal_cost numeric(14, 2);
  v_certified app.movement_value_heads;
  v_prov_cost numeric(14, 2);
  v_base numeric(14, 2);
  v_piece integer := 0;
  v_syn bigint;
  v_ord integer;
  v_event bigint;
  v_row_piece integer;
begin
  select
    b.on_hand_qty,
    b.on_hand_value,
    b.avg_cost,
    b.cost_known
  into
    v_qty,
    v_value,
    v_avg,
    v_known
  from
    ledger_scratch.recompute_bal b
  where
    b.item_id = p_item_id;

  select
    coalesce(q.engine_valued, false),
    coalesce(q.ord_class, 0),
    q.event_position,
    coalesce(q.piece_position, 0)
  into
    v_engine,
    v_ord,
    v_event,
    v_row_piece
  from
    ledger_scratch.recompute_row q
  where
    q.movement_id = p_movement_id;

  v_known := coalesce(v_known, false);
  v_engine := coalesce(v_engine, false);
  v_ord := coalesce(v_ord, 0);
  v_event := coalesce(v_event, p_movement_id);
  v_row_piece := coalesce(v_row_piece, 0);
  v_unit := app.assert_recompute_range (v_avg, 6, false);
  v_prov_unit := v_unit;

  if not p_is_pending and p_movement_id > 0 and p_forced_total is null
  and app.replay_keeps_certified_piece(p_item_id, p_occurred_at) then
    select h.* into v_certified
    from app.accounting_piece_keys k join app.movement_value_heads h on h.piece_id = k.id
    where k.movement_id = p_movement_id;
  end if;

  if v_certified.piece_id is not null then
    v_unit := v_certified.base_unit_cost;
    v_prov_qty := v_certified.opened_deficit_qty;
    v_prov_cost := -v_certified.opened_deficit_value;
    v_prov_unit := coalesce(
      (
        select pd.provisional_unit_cost
        from app.provisional_deficits pd
        where pd.movement_id = p_movement_id
      ),
      case when v_certified.base_unit_cost > 0 then v_certified.base_unit_cost end,
      pg_catalog.round(v_certified.opened_deficit_value / nullif(v_prov_qty, 0), 6),
      v_unit
    );
    v_normal_qty := p_out_qty - v_prov_qty;
    v_normal_cost := v_certified.base_total - v_prov_cost;
  elsif p_forced_total is not null then
    v_normal_qty := p_out_qty;
    v_prov_qty := 0;
    v_normal_cost := app.assert_recompute_range (p_forced_total, 2, true);
    v_prov_cost := 0;
  else
    v_normal_qty := least(p_out_qty, greatest(v_qty, 0::numeric));
    v_prov_qty := p_out_qty - v_normal_qty;

    if v_normal_qty > 0 then
      if v_normal_qty = v_qty then
        v_normal_cost := -v_value;
      else
        v_normal_cost := -pg_catalog.round(v_value * v_normal_qty / v_qty, 2);
      end if;
    else
      v_normal_cost := 0;
    end if;

    if v_prov_qty > 0
    and v_engine
    and not v_known then
      v_prov_unit := app.ensure_provisional_seed (p_item_id);
    end if;

    if v_prov_qty > 0 then
      v_prov_cost := -pg_catalog.round(v_prov_qty * v_prov_unit, 2);
    else
      v_prov_cost := 0;
    end if;

    v_normal_cost := app.assert_recompute_range (v_normal_cost, 2, true);
    v_prov_cost := app.assert_recompute_range (v_prov_cost, 2, true);
  end if;

  v_base := app.assert_recompute_range (v_normal_cost + v_prov_cost, 2, true);

  if p_is_pending then
    if v_normal_qty > 0 then
      v_piece := v_piece + 1;

      insert into
        ledger_scratch.recompute_piece (
          line_key,
          piece_no,
          item_id,
          movement_type,
          occurred_at,
          quantity,
          unit_cost,
          total_cost,
          is_provisional,
          shift_id,
          source_type,
          source_id,
          note
        )
      values
        (
          p_line_key,
          v_piece,
          p_item_id,
          p_type,
          p_occurred_at,
          -v_normal_qty,
          v_unit,
          v_normal_cost,
          false,
          p_shift_id,
          p_source_type,
          p_source_id,
          p_note
        );
    end if;

    if v_prov_qty > 0 then
      v_piece := v_piece + 1;

      insert into
        ledger_scratch.recompute_piece (
          line_key,
          piece_no,
          item_id,
          movement_type,
          occurred_at,
          quantity,
          unit_cost,
          total_cost,
          is_provisional,
          shift_id,
          source_type,
          source_id,
          note
        )
      values
        (
          p_line_key,
          v_piece,
          p_item_id,
          p_type,
          p_occurred_at,
          -v_prov_qty,
          v_prov_unit,
          v_prov_cost,
          true,
          p_shift_id,
          p_source_type,
          p_source_id,
          p_note
        );

      update ledger_scratch.recompute_seq
      set
        next_id = next_id + 1
      where
        next_id is not null
      returning
        next_id into v_syn;

      insert into
        ledger_scratch.recompute_def (
          movement_id,
          item_id,
          qty_uncovered,
          provisional_unit_cost,
          value_uncovered,
          occurred_at,
          ord_class,
          event_position,
          piece_position,
          dirty
        )
      values
        (
          v_syn,
          p_item_id,
          v_prov_qty,
          v_prov_unit,
          abs(v_prov_cost),
          p_occurred_at,
          v_ord,
          v_event,
          v_row_piece + v_piece,
          true
        );
    end if;
  else
    insert into
      ledger_scratch.recompute_effect (
        movement_id,
        item_id,
        movement_type,
        base_total,
        unit_cost,
        cover_total,
        opened_deficit_qty,
        opened_deficit_value
      )
    values
      (
        p_movement_id,
        p_item_id,
        p_type,
        v_base,
        v_unit,
        0,
        v_prov_qty,
        abs(v_prov_cost)
      );

    if p_movement_id > 0 and p_type in ('sale'::app.movement_type, 'waste'::app.movement_type) then
      declare
        v_pk app.accounting_piece_keys;
        v_eff record;
        v_old_base numeric(14, 2);
      begin
        select k.* into v_pk
        from app.accounting_piece_keys k
        where k.movement_id = p_movement_id;

        if found then
          select e.source_kind, e.source_id into strict v_eff
          from app.piece_effective_source (v_pk.source_kind, v_pk.source_id, v_pk.movement_id) e;

          if v_eff.source_kind in ('order', 'waste') then
            select h.base_total into v_old_base
            from app.movement_value_heads h
            where h.piece_id = v_pk.id;

            if not found then
              select sm.total_cost + coalesce((
                select sum(ca.total_cost)
                from app.stock_movements ca
                where ca.adjusts_movement_id = sm.id
                  and ca.movement_type = 'cost_adjustment'::app.movement_type
                  and ca.settlement_event_id is null
                  and coalesce(ca.source_type, '') <> 'recompute_cover'
                  and not (
                    sm.is_provisional
                    and ca.posting_bucket is null
                    and not exists (
                      select 1
                      from app.legacy_certification_members lcm
                      where lcm.movement_id = ca.id
                    )
                  )
              ), 0)
              into v_old_base
              from app.stock_movements sm
              where sm.id = p_movement_id;
            end if;

            if v_old_base is not null and v_base is distinct from v_old_base then
              perform app.add_recompute_source_diff (
                v_eff.source_kind, v_eff.source_id, v_pk.item_id,
                v_pk.initial_bucket, v_pk.initial_waste_reason, v_pk.initial_report_class,
                v_old_base - v_base
              );
            end if;
          end if;
        end if;
      end;
    end if;

    if v_prov_qty > 0 then
      insert into
        ledger_scratch.recompute_def (
          movement_id,
          item_id,
          qty_uncovered,
          provisional_unit_cost,
          value_uncovered,
          occurred_at,
          ord_class,
          event_position,
          piece_position,
          dirty
        )
      values
        (
          p_movement_id,
          p_item_id,
          v_prov_qty,
          v_prov_unit,
          abs(v_prov_cost),
          p_occurred_at,
          v_ord,
          v_event,
          v_row_piece,
          true
        );
    end if;
  end if;

  update ledger_scratch.recompute_bal
  set
    on_hand_qty = on_hand_qty - p_out_qty,
    on_hand_value = app.assert_recompute_range (on_hand_value + v_base, 2, true)
  where
    item_id = p_item_id;

  perform app.replay_touch_deficit_flag (p_item_id);
end;
$$;

create function app.replay_plan_uses_movement_index (p_plan text) returns boolean language sql immutable security definer
set
  search_path = '' as $$
  select
    (
      p_plan ~* 'Index (Only )?Scan using \S+ on stock_movements( |$)'
      or p_plan ~* 'Bitmap Index Scan on stock_movements'
    )
    and p_plan !~* 'Seq Scan on stock_movements( |$)';
$$;

comment on function app.replay_plan_uses_movement_index (text) is 'True when the plan reads stock_movements by an index range and does not sequence-scan that table.';

create function app.replay_plan_uses_deficit_index (p_plan text) returns boolean language sql immutable security definer
set
  search_path = '' as $$
  select
    (
      p_plan ~* 'Index (Only )?Scan using \S+ on replay_checkpoint_deficits( |$)'
      or p_plan ~* 'Bitmap Index Scan on replay_checkpoint_deficits'
    )
    and p_plan !~* 'Seq Scan on replay_checkpoint_deficits( |$)';
$$;

comment on function app.replay_plan_uses_deficit_index (text) is 'True when the plan reads replay_checkpoint_deficits by an index and does not sequence-scan that table. A sequence scan of a large share is a legitimate restore and is not required to be an index.';

create function app.replay_plan_shared_buffers (p_plan text) returns bigint language sql immutable security definer
set
  search_path = '' as $$
  select
    coalesce(sum((hit[1])::bigint), 0)
  from
    pg_catalog.regexp_matches(
      coalesce(p_plan, ''),
      'shared((?:\s+(?:hit|read|dirtied|written)=[0-9]+)+)',
      'g'
    ) as segment (match),
    lateral pg_catalog.regexp_matches(segment.match[1], '(?:hit|read)=([0-9]+)', 'g') as page (hit);
$$;

comment on function app.replay_plan_shared_buffers (text) is 'Shared hit and read pages on an EXPLAIN ANALYZE BUFFERS plan. Dirtied, written, local and temp pages are not counted.';

revoke all on function app.replay_plan_shared_buffers (text)
from
  public,
  anon,
  authenticated,
  service_role;

revoke all on function app.replay_plan_uses_deficit_index (text)
from
  public,
  anon,
  authenticated,
  service_role;

revoke all on function app.replay_plan_uses_movement_index (text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_capture_read (
  p_item_ids uuid[],
  p_is_confirming boolean default true
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_time_rows bigint := 0;
  v_id_rows bigint := 0;
  v_def_rows bigint := 0;
  v_time_plan text := '';
  v_id_plan text := '';
  v_def_plan text := '';
  v_def_buffers bigint := 0;
  v_prefix_rows bigint := 0;
  v_resume_detail jsonb := '[]'::jsonb;
  v_selected_cuts jsonb := '[]'::jsonb;
  v_override_mode text := 'none';
  v_component_plan text := '';
  v_line record;
  v_resume record;
  v_has_checkpoint boolean := false;
begin
  if not app.replay_probe_is_enabled () then
    return;
  end if;

  select
    ov.mode
  into v_override_mode
  from
    app.replay_probe_active_override () ov;

  select
    exists (
      select
        1
      from
        ledger_scratch.replay_resume resume
      where
        resume.item_id = any (p_item_ids)
        and resume.checkpoint_id is not null
    )
  into v_has_checkpoint;

  select
    count(*)
  into v_time_rows
  from
    ledger_scratch.recompute_row q
    join ledger_scratch.replay_resume resume on resume.item_id = q.item_id
  where
    not q.is_pending
    and q.item_id = any (p_item_ids)
    and resume.checkpoint_id is not null
    and q.occurred_at > resume.cut_occurred_at;

  select
    count(*)
  into v_id_rows
  from
    ledger_scratch.recompute_row q
    join ledger_scratch.replay_resume resume on resume.item_id = q.item_id
  where
    not q.is_pending
    and q.item_id = any (p_item_ids)
    and resume.checkpoint_id is not null
    and q.movement_id > resume.max_movement_id;

  select
    count(*)
  into v_def_rows
  from
    ledger_scratch.recompute_def d
  where
    d.item_id = any (p_item_ids);

  select
    count(*)
  into v_prefix_rows
  from
    ledger_scratch.recompute_row q
    join ledger_scratch.replay_resume resume on resume.item_id = q.item_id
  where
    not q.is_pending
    and q.item_id = any (p_item_ids)
    and (
      resume.checkpoint_id is null
      or (
        q.occurred_at <= resume.cut_occurred_at
        and q.movement_id <= resume.max_movement_id
      )
    );

  select
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_id',
          resume.item_id,
          'checkpoint_id',
          resume.checkpoint_id,
          'cut_occurred_at',
          resume.cut_occurred_at,
          'max_movement_id',
          resume.max_movement_id,
          'rows_loaded',
          (
            select
              count(*)
            from
              ledger_scratch.recompute_row q
            where
              q.item_id = resume.item_id
              and not q.is_pending
          ),
          'prefix_rows',
          (
            select
              count(*)
            from
              ledger_scratch.recompute_row q
            where
              q.item_id = resume.item_id
              and not q.is_pending
              and (
                resume.checkpoint_id is null
                or (
                  q.occurred_at <= resume.cut_occurred_at
                  and q.movement_id <= resume.max_movement_id
                )
              )
          )
        )
        order by
          resume.item_id
      ),
      '[]'::jsonb
    ),
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_id',
          resume.item_id,
          'checkpoint_id',
          resume.checkpoint_id,
          'cut_occurred_at',
          resume.cut_occurred_at,
          'max_movement_id',
          resume.max_movement_id
        )
        order by
          resume.item_id
      ),
      '[]'::jsonb
    )
  into
    v_resume_detail,
    v_selected_cuts
  from
    ledger_scratch.replay_resume resume
  where
    resume.item_id = any (p_item_ids);

  if v_has_checkpoint then
    select
      coalesce(string_agg(saved.plan, ''), ''),
      coalesce(sum(saved.buffers), 0)
    into
      v_def_plan,
      v_def_buffers
    from
      ledger_scratch.replay_restore_plan saved
      join ledger_scratch.replay_resume resume on resume.checkpoint_id = saved.checkpoint_id
    where
      resume.item_id = any (p_item_ids);

    for v_resume in
      select
        resume.item_id,
        resume.checkpoint_id,
        resume.cut_occurred_at,
        resume.max_movement_id
      from
        ledger_scratch.replay_resume resume
      where
        resume.item_id = any (p_item_ids)
        and resume.checkpoint_id is not null
    loop
      for v_line in execute format(
        $explain$
        explain (format text)
        with cut as materialized (
          select %1$L::uuid as item_id, %2$L::timestamptz as cut_at
        ),
        cand as materialized (
          select sm.*
          from cut
          join app.stock_movements sm
            on sm.item_id = cut.item_id
           and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
          where sm.movement_type <> 'cost_adjustment'
            and sm.reverses_movement_id is null
            and sm.movement_type not in ('sale_reversal', 'waste_reversal')
            and not (
              sm.dependent_operation_id is not null
              and (
                sm.dependent_role in ('reclass_out', 'reclass_in')
                or (
                  sm.dependent_mode in ('original_key', 'cap_offset')
                  and sm.quantity = 0
                )
              )
            )
        )
        select sm.id
        from cand sm
        left join lateral (
          select 1 as hit from app.stock_movements rev
          where rev.reverses_movement_id = sm.id
            and rev.reverses_movement_id is not null
          limit 1
        ) rev on true
        left join lateral (
          select 1 as hit from app.stock_count_lines linked
          where linked.movement_id = sm.id
            and linked.movement_id is not null
          limit 1
        ) linked on true
        left join lateral (
          select 1 as hit from app.stock_count_postings posting
          where posting.movement_id = sm.id
          limit 1
        ) posting on true
        where rev.hit is null
          and linked.hit is null
          and posting.hit is null
        $explain$,
        v_resume.item_id,
        v_resume.cut_occurred_at
      )
      loop
        v_time_plan := v_time_plan || v_line."QUERY PLAN" || e'\n';
      end loop;

      for v_line in execute format(
        $explain$
        explain (format text)
        with cut as materialized (
          select %1$L::uuid as item_id, %2$L::timestamptz as cut_at, %3$L::bigint as max_id
        ),
        cand as materialized (
          select sm.*
          from cut
          join app.stock_movements sm
            on sm.item_id = cut.item_id
           and sm.id > cut.max_id
          where (sm.occurred_at + interval '0 seconds') <= cut.cut_at
            and sm.movement_type <> 'cost_adjustment'
            and sm.reverses_movement_id is null
            and sm.movement_type not in ('sale_reversal', 'waste_reversal')
            and not (
              sm.dependent_operation_id is not null
              and (
                sm.dependent_role in ('reclass_out', 'reclass_in')
                or (
                  sm.dependent_mode in ('original_key', 'cap_offset')
                  and sm.quantity = 0
                )
              )
            )
        )
        select sm.id
        from cand sm
        left join lateral (
          select 1 as hit from app.stock_movements rev
          where rev.reverses_movement_id = sm.id
            and rev.reverses_movement_id is not null
          limit 1
        ) rev on true
        left join lateral (
          select 1 as hit from app.stock_count_lines linked
          where linked.movement_id = sm.id
            and linked.movement_id is not null
          limit 1
        ) linked on true
        left join lateral (
          select 1 as hit from app.stock_count_postings posting
          where posting.movement_id = sm.id
          limit 1
        ) posting on true
        where rev.hit is null
          and linked.hit is null
          and posting.hit is null
        $explain$,
        v_resume.item_id,
        v_resume.cut_occurred_at,
        v_resume.max_movement_id
      )
      loop
        v_id_plan := v_id_plan || v_line."QUERY PLAN" || e'\n';
      end loop;
    end loop;
  end if;

  v_component_plan := coalesce(
    pg_catalog.current_setting('app.replay_component_plan', true),
    ''
  );

  insert into
    app.replay_read_probe (
      time_arm_rows,
      id_arm_rows,
      deficit_rows,
      time_arm_plan,
      id_arm_plan,
      deficit_plan,
      time_arm_index,
      id_arm_index,
      deficit_index,
      prefix_rows,
      deficit_buffers,
      resume_detail,
      component_plan,
      is_confirming,
      override_mode,
      selected_cuts,
      processed_pieces
    )
  values
    (
      v_time_rows,
      v_id_rows,
      v_def_rows,
      v_time_plan,
      v_id_plan,
      v_def_plan,
      app.replay_plan_uses_movement_index (v_time_plan),
      app.replay_plan_uses_movement_index (v_id_plan),
      app.replay_plan_uses_deficit_index (v_def_plan),
      v_prefix_rows,
      v_def_buffers,
      v_resume_detail,
      v_component_plan,
      coalesce(p_is_confirming, true),
      v_override_mode,
      v_selected_cuts,
      '[]'::jsonb
    );
end;
$$;

comment on function app.replay_capture_read (uuid[], boolean) is 'While the privileged replay probe is active, record the suffix rows just loaded, the deficits restored before the walk, the suffix plans, the restore insert plan and buffers, the confirming flag, the active override mode, and the exact selected cut per item.';

revoke all on function app.replay_capture_read (uuid[], boolean)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_note_probe_ms () returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  if not app.replay_probe_is_enabled () then
    return;
  end if;

  if coalesce(pg_catalog.current_setting('app.replay_probe_t0', true), '') = '' then
    return;
  end if;

  update app.replay_read_probe probe
  set
    replay_ms = pg_catalog.round(
      extract(
        epoch
        from
          pg_catalog.clock_timestamp() - pg_catalog.current_setting('app.replay_probe_t0', true)::timestamptz
      ) * 1000,
      3
    )
  where
    probe.id = (
      select
        max(latest.id)
      from
        app.replay_read_probe latest
    );
end;
$$;

comment on function app.replay_note_probe_ms () is 'Stamp the latest probe row with the confirming replay''s elapsed milliseconds.';

revoke all on function app.replay_note_probe_ms ()
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_replace_movement_ids (p_item_ids uuid[]) returns bigint[] language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_resume record;
  v_ids bigint[] := '{}'::bigint[];
  v_part bigint[];
  v_closed_ids bigint[];
begin
  if p_item_ids is null
  or coalesce(pg_catalog.cardinality(p_item_ids), 0) = 0 then
    return '{}'::bigint[];
  end if;

  select
    coalesce(pg_catalog.array_agg(distinct touched.movement_id), '{}'::bigint[])
  into v_ids
  from (
    select walked.movement_id
    from ledger_scratch.recompute_row walked
    where walked.item_id = any (p_item_ids)
      and not walked.is_pending
      and walked.movement_id is not null
    union
    select rebuilt.movement_id
    from ledger_scratch.recompute_def rebuilt
    where rebuilt.item_id = any (p_item_ids)
      and rebuilt.dirty
      and rebuilt.movement_id is not null
  ) touched;

  for v_resume in
    select
      resume.item_id,
      resume.checkpoint_id,
      resume.cut_occurred_at,
      resume.max_movement_id
    from
      ledger_scratch.replay_resume resume
    where
      resume.item_id = any (p_item_ids)
    order by
      resume.item_id
  loop
    if v_resume.checkpoint_id is not null then
      with cut as materialized (
        select
          v_resume.item_id as item_id,
          v_resume.cut_occurred_at as cut_at,
          v_resume.max_movement_id as max_id
      ),
      cand_time as materialized (
        select sm.id, sm.reverses_movement_id, sm.movement_type, cut.item_id
        from cut
        join app.stock_movements sm
          on sm.item_id = cut.item_id
         and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
      ),
      cand_id as materialized (
        select sm.id, sm.reverses_movement_id, sm.movement_type, cut.item_id
        from cut
        join app.stock_movements sm
          on sm.item_id = cut.item_id
         and sm.id > cut.max_id
         and (sm.occurred_at + interval '0 seconds') <= cut.cut_at
      )
      select
        coalesce(
          (
            select pg_catalog.array_agg(distinct touched.movement_id)
            from (
              select sm.id as movement_id
              from cand_time sm
              where sm.reverses_movement_id is not null
              union all
              select sm.id as movement_id
              from cand_id sm
              where sm.reverses_movement_id is not null
              union all
              select sm.id as movement_id
              from cand_time sm
              join app.stock_movements rev on rev.reverses_movement_id = sm.id
              where rev.item_id = sm.item_id
                and rev.reverses_movement_id is not null
              union all
              select sm.id as movement_id
              from cand_id sm
              join app.stock_movements rev on rev.reverses_movement_id = sm.id
              where rev.item_id = sm.item_id
                and rev.reverses_movement_id is not null
            ) touched
          ),
          '{}'::bigint[]
        ),
        coalesce(
          (
            select pg_catalog.array_agg(distinct cl.id)
            from (
              select sm.id from cand_time sm where sm.movement_type = 'closed_period'::app.movement_type
              union all
              select sm.id from cand_id sm where sm.movement_type = 'closed_period'::app.movement_type
            ) cl
          ),
          '{}'::bigint[]
        )
      into v_part, v_closed_ids;

      if coalesce(pg_catalog.cardinality(v_closed_ids), 0) > 0 then
        select
          v_part || coalesce(pg_catalog.array_agg(distinct u.movement_id), '{}'::bigint[])
        into v_part
        from (
          select cps.unwinds_movement_id as movement_id
          from pg_catalog.unnest(v_closed_ids) as cl (id)
          join app.closed_period_sources cps on cps.movement_id = cl.id
          where cps.unwinds_movement_id is not null
          union all
          select cl.id as movement_id
          from pg_catalog.unnest(v_closed_ids) as cl (id)
          join app.closed_period_sources uw on uw.unwinds_movement_id = cl.id
          where uw.unwinds_movement_id is not null
        ) u;
      end if;
    else
      select
        coalesce(pg_catalog.array_agg(distinct touched.movement_id), '{}'::bigint[])
      into v_part
      from (
        select sm.id as movement_id
        from app.stock_movements sm
        where sm.item_id = v_resume.item_id
          and sm.reverses_movement_id is not null
        union all
        select sm.reverses_movement_id as movement_id
        from app.stock_movements sm
        where sm.item_id = v_resume.item_id
          and sm.reverses_movement_id is not null
      ) touched;

      with item_cl as materialized (
        select sm.id
        from app.stock_movements sm
        where sm.item_id = v_resume.item_id
          and sm.movement_type = 'closed_period'::app.movement_type
      )
      select
        v_part || coalesce(pg_catalog.array_agg(distinct cps.unwinds_movement_id), '{}'::bigint[])
      into v_part
      from item_cl cl
      join app.closed_period_sources cps on cps.movement_id = cl.id
      where cps.unwinds_movement_id is not null;
    end if;

    if coalesce(pg_catalog.cardinality(v_part), 0) > 0 then
      v_ids := v_ids || v_part;
    end if;
  end loop;

  select
    coalesce(pg_catalog.array_agg(distinct u.id), '{}'::bigint[])
  into v_ids
  from pg_catalog.unnest(v_ids) as u (id)
  where u.id is not null;

  return coalesce(v_ids, '{}'::bigint[]);
end;
$$;

comment on function app.replay_replace_movement_ids (uuid[]) is 'Movement ids whose deficits this walk recomputed. A resume uses the two suffix index ranges. A full walk reads that item''s reversals. The frozen prefix of a resumed item is not scanned.';

revoke all on function app.replay_replace_movement_ids (uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

-- Count compensation values only the effective base. Settlement effects
-- against an anchor reconcile through its own event, even on a member CA.
create or replace function app.settle_count_anchors (p_cause uuid, p_item_ids uuid[]) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  a record;
  v_posted_qty numeric(20, 6);
  v_posted_value numeric(14, 2);
  v_qty_diff numeric(20, 6);
  v_val_diff numeric(14, 2);
  v_new_id bigint;
  v_target_id bigint;
  v_target_type app.movement_type;
  v_line_qty numeric(20, 6);
  v_line_value numeric(14, 2);
  v_prev_id bigint;
  v_prev_qty numeric(20, 6);
  v_prev_value numeric(14, 2);
  v_compare_qty numeric(20, 6);
  v_compare_value numeric(14, 2);
begin
  for a in
    select
      anchor.anchor_ord,
      anchor.count_id,
      anchor.line_no,
      anchor.item_id,
      anchor.counted_at,
      anchor.shift_id,
      anchor.expected_qty,
      anchor.required_qty,
      anchor.required_value
    from
      ledger_scratch.recompute_anchor anchor
    where
      anchor.item_id = any (p_item_ids)
    order by
      anchor.anchor_ord
  loop
    if a.required_qty is null
    or a.required_value is null
    or a.expected_qty is null then
      perform app.raise_recompute_failure ('critical');
    end if;

    select
      coalesce(sum(sm.quantity), 0),
      coalesce(
        sum(
          sm.total_cost + coalesce(
            (
              select
                sum(ca.total_cost)
              from
                app.stock_movements ca
              where
                ca.adjusts_movement_id = sm.id
                and ca.movement_type = 'cost_adjustment'
                and ca.settlement_event_id is null
            ),
            0
          )
        ),
        0
      )
    into
      v_posted_qty,
      v_posted_value
    from
      app.stock_count_postings posting
      join app.stock_movements sm on sm.id = posting.movement_id
    where
      posting.count_id = a.count_id
      and posting.line_no = a.line_no
      and sm.movement_type in ('count_adjustment', 'count_compensation');

    v_qty_diff := app.assert_recompute_range (a.required_qty - v_posted_qty, 6, true);
    v_val_diff := app.assert_recompute_range (a.required_value - v_posted_value, 2, true);

    if v_qty_diff <> 0 then
      insert into
        app.stock_movements (
          batch_id,
          item_id,
          movement_type,
          occurred_at,
          quantity,
          unit_cost,
          total_cost,
          is_provisional,
          shift_id,
          source_type,
          source_id
        )
      values
        (
          p_cause,
          a.item_id,
          'count_compensation',
          a.counted_at,
          v_qty_diff,
          0,
          v_val_diff,
          false,
          a.shift_id,
          'recompute',
          p_cause::text
        )
      returning
        id into v_new_id;

      insert into
        app.stock_count_postings (movement_id, count_id, line_no, posting_role)
      values
        (v_new_id, a.count_id, a.line_no, 'compensation');

      perform app.note_period_revision (
        v_new_id,
        a.shift_id,
        'count',
        v_val_diff,
        a.item_id,
        p_cause
      );
    elsif v_val_diff <> 0 then
      select
        sm.id,
        sm.movement_type
      into
        v_target_id,
        v_target_type
      from
        app.stock_count_postings posting
        join app.stock_movements sm on sm.id = posting.movement_id
      where
        posting.count_id = a.count_id
        and posting.line_no = a.line_no
        and sm.movement_type in ('count_adjustment', 'count_compensation')
      order by
        sm.id
      limit
        1;

      if v_target_id is null then
        perform app.raise_recompute_failure ('critical');
      end if;

      insert into
        app.stock_movements (
          batch_id,
          item_id,
          movement_type,
          occurred_at,
          quantity,
          unit_cost,
          total_cost,
          is_provisional,
          adjusts_movement_id,
          shift_id,
          source_type,
          source_id,
          posting_bucket
        )
      values
        (
          p_cause,
          a.item_id,
          'cost_adjustment',
          a.counted_at,
          0,
          0,
          v_val_diff,
          false,
          v_target_id,
          a.shift_id,
          'recompute',
          p_cause::text,
          'count'
        )
      returning
        id into v_new_id;

      perform app.note_period_revision (
        v_new_id,
        a.shift_id,
        app.profit_bucket (v_target_type),
        v_val_diff,
        a.item_id,
        p_cause
      );
    end if;

    select
      line.delta_qty,
      line.delta_value
    into
      v_line_qty,
      v_line_value
    from
      app.stock_count_lines line
    where
      line.count_id = a.count_id
      and line.line_no = a.line_no;

    select
      deriv.id,
      deriv.required_qty,
      deriv.required_value
    into
      v_prev_id,
      v_prev_qty,
      v_prev_value
    from
      app.stock_count_derivations deriv
    where
      deriv.count_id = a.count_id
      and deriv.line_no = a.line_no
    order by
      deriv.id desc
    limit
      1;

    if found then
      v_compare_qty := v_prev_qty;
      v_compare_value := v_prev_value;
    else
      v_prev_id := null;
      v_compare_qty := v_line_qty;
      v_compare_value := v_line_value;
    end if;

    if a.required_qty is distinct from v_compare_qty
    or a.required_value is distinct from v_compare_value then
      if exists (
        select
          1
        from
          app.stock_count_derivations deriv
        where
          deriv.count_id = a.count_id
          and deriv.line_no = a.line_no
          and deriv.cause_batch_id = p_cause
      ) then
        perform app.raise_recompute_failure ('critical');
      end if;

      insert into
        app.stock_count_derivations (
          count_id,
          line_no,
          expected_qty,
          required_qty,
          required_value,
          cause_batch_id,
          predecessor_id
        )
      values
        (
          a.count_id,
          a.line_no,
          a.expected_qty,
          a.required_qty,
          a.required_value,
          p_cause,
          v_prev_id
        );

      perform app.invalidate_checkpoints_from (a.item_id, a.counted_at, 'count_anchor');
    elsif v_qty_diff <> 0 or v_val_diff <> 0 then
      perform app.invalidate_checkpoints_from (a.item_id, a.counted_at, 'count_anchor');
    end if;
  end loop;
end;
$$;

create or replace function app.replay_apply_anchor (p_anchor_ord bigint) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_item uuid;
  v_count_id uuid;
  v_line_no integer;
  v_at timestamptz;
  v_actual numeric(20, 6);
  v_expected numeric(20, 6);
  v_avg numeric(20, 6);
  v_required_qty numeric(20, 6);
  v_required_value numeric(14, 2);
  v_syn bigint;
  v_after numeric(20, 6);
  v_anchor_pk_id bigint;
  v_lost record;
begin
  select
    a.item_id,
    a.count_id,
    a.line_no,
    a.counted_at,
    a.actual_qty
  into
    v_item,
    v_count_id,
    v_line_no,
    v_at,
    v_actual
  from
    ledger_scratch.recompute_anchor a
  where
    a.anchor_ord = p_anchor_ord;

  if not found then
    perform app.raise_recompute_failure ('critical');
  end if;

  select
    b.on_hand_qty,
    b.avg_cost
  into
    v_expected,
    v_avg
  from
    ledger_scratch.recompute_bal b
  where
    b.item_id = v_item;

  if not found then
    perform app.raise_recompute_failure ('critical');
  end if;

  v_required_qty := app.assert_recompute_range (v_actual - v_expected, 6, true);

  if v_required_qty = 0 then
    v_required_value := 0;
  else
    -- Negative ids cannot collide with ledger ids or pending stand-ins.
    v_syn := -p_anchor_ord;

    if v_required_qty > 0 then
      perform app.replay_inflow (
        v_syn,
        v_item,
        'count_adjustment',
        v_at,
        v_required_qty,
        v_avg,
        0,
        false,
        0,
        null,
        null,
        null,
        null
      );
    else
      perform app.replay_outflow (
        v_syn,
        v_item,
        'count_adjustment',
        v_at,
        -v_required_qty,
        null,
        false,
        0,
        null,
        null,
        null,
        null
      );
    end if;

    select
      fx.base_total
    into v_required_value
    from
      ledger_scratch.recompute_effect fx
    where
      fx.movement_id = v_syn;

    if not found then
      perform app.raise_recompute_failure ('critical');
    end if;
  end if;

  -- If this anchor previously covered deficits as an inflow and no longer
  -- enters replay_inflow, negate its former FIFO recognition at its key.
  if v_required_qty <= 0 then
    select ik.id
    into v_anchor_pk_id
    from app.accounting_piece_keys ik
    where ik.count_id = v_count_id
      and ik.count_line_no = v_line_no;

    if v_anchor_pk_id is not null then
      for v_lost in
        select
          d.source_kind,
          d.source_id,
          d.item_id,
          pair.required_bucket as bucket,
          pair.required_waste_reason as waste_reason,
          pair.required_report_class as report_class,
          pair.inflow_value - pair.provisional_value as old_rec
        from
          app.deficit_settlements pair
          join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
        where
          pair.inflow_piece_id = v_anchor_pk_id
          and pair.settlement_kind = 'fifo'
          and pair.settled_qty > 0
          and d.source_kind in ('order', 'waste')
      loop
        perform app.add_recompute_source_diff (
          v_lost.source_kind,
          v_lost.source_id,
          v_lost.item_id,
          v_lost.bucket,
          v_lost.waste_reason,
          v_lost.report_class,
          -v_lost.old_rec
        );
      end loop;
    end if;
  end if;

  select
    b.on_hand_qty
  into v_after
  from
    ledger_scratch.recompute_bal b
  where
    b.item_id = v_item;

  if v_after is distinct from v_actual then
    perform app.raise_recompute_failure ('critical');
  end if;

  update ledger_scratch.recompute_anchor
  set
    expected_qty = v_expected,
    required_qty = v_required_qty,
    required_value = v_required_value
  where
    anchor_ord = p_anchor_ord;
end;
$$;

create or replace function app.replay_execute (
  p_item_ids uuid[],
  p_pending jsonb,
  p_cause uuid,
  p_write boolean
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  r record;
  s record;
  sz record;
  v_base bigint;
  v_done uuid[] := '{}'::uuid[];
  v_raw uuid;
  v_out_n bigint;
  v_loss_n bigint;
  v_size_n bigint;
  v_size_i bigint;
  v_qty_taken numeric(20, 6);
  v_on_qty numeric(20, 6);
  v_on_value numeric(14, 2);
  v_avg numeric(20, 6);
  v_has_def boolean;
  v_value_taken numeric(14, 2);
  v_loss_qty numeric(20, 6);
  v_loss_value numeric(14, 2);
  v_remaining_value numeric(14, 2);
  v_remaining_qty numeric(20, 6);
  v_size_value numeric(14, 2);
  v_size_unit numeric(20, 6);
  v_forced numeric(14, 2);
  v_unit numeric(20, 6);
  v_old numeric(14, 2);
  v_required numeric(14, 2);
  v_existing numeric(14, 2);
  v_diff numeric(14, 2);
  v_unit_diff numeric(20, 6);
  v_shift text;
  v_new_id bigint;
  e record;
  v_touch bigint[];
  v_probe_closed_ids bigint[];
  v_replace_plan text;
  v_line text;
  v_suffix_qty numeric;
  v_suffix_value numeric;
  v_suffix_bound bigint;
  v_balance_plan text := '';
  v_resume record;
  v_anchor_cnt bigint := 0;
  v_stored_total numeric(14, 2);
  v_stored_unit numeric(20, 6);
  v_fx_at timestamptz;
  v_fx_bucket text;
  v_fx_dep_op bigint;
  v_fx_prov boolean;
  v_fx_pk app.accounting_piece_keys;
  v_is_legacy_cover boolean;
  v_legacy_cover_path boolean;
  v_old_cover numeric(14, 2);
  v_cover_diff numeric(14, 2);
  v_fx_src_kind text;
  v_fx_src_id text;
  v_fx_cls_bucket text;
  v_fx_cls_reason text;
  v_fx_cls_report text;
  v_fx_leg record;
  v_walked_ids bigint[];
  v_uncut_ids uuid[];
  v_before_sort_at timestamptz;
  v_cut_before_at timestamptz;
  v_upper_anchor_at timestamptz;
  v_cap_waived boolean;
  v_bal_updated integer;
  v_has_parent_run boolean := false;
  v_walk_run_id bigint;
  v_uw_diff record;
  v_inv_run_id bigint;
  v_inv_rec record;
  v_sync_item uuid;
  v_sync_start jsonb;
  v_probe_enabled boolean := app.replay_probe_is_enabled ();
begin
  if p_pending is null then
    p_pending := '[]'::jsonb;
  end if;

  v_before_sort_at := nullif(
    coalesce(pg_catalog.current_setting('app.replay_before_sort_at', true), ''),
    ''
  )::timestamptz;

  v_cut_before_at := nullif(
    coalesce(pg_catalog.current_setting('app.replay_cut_before_at', true), ''),
    ''
  )::timestamptz;

  if v_probe_enabled then
    perform pg_catalog.set_config('app.replay_probe_t0', pg_catalog.clock_timestamp()::text, true);
  end if;

  perform app.replay_prepare_tables ();

  perform app.replay_note_window ();

  -- Only a frozen replay can qualify for a waiver. Measure eligibility
  -- against the normal coordinated selection, even when the fixture walks
  -- a different suffix.
  if pg_catalog.current_setting('app.replay_frozen', true) = '1'
  and exists (
    select
      1
    from
      app.replay_probe_active_override () probe
    where
      probe.mode <> 'none'
  ) then
    perform app.replay_bind_resume (p_item_ids, p_pending, false);
    v_cap_waived := app.replay_cap_waived (p_item_ids);
    perform app.replay_prepare_tables ();
  end if;

  perform app.replay_bind_resume (p_item_ids, p_pending);

  select
    coalesce(pg_catalog.array_agg(resume.item_id order by resume.item_id), '{}'::uuid[])
  into p_item_ids
  from
    ledger_scratch.replay_resume resume;

  insert into
    ledger_scratch.recompute_bal (
      item_id,
      on_hand_qty,
      on_hand_value,
      avg_cost,
      has_uncovered_deficit,
      cost_known
    )
  select distinct
    t.item_id,
    coalesce(resume.on_hand_qty, 0),
    coalesce(resume.on_hand_value, 0),
    coalesce(resume.avg_cost, 0),
    coalesce(resume.has_uncovered_deficit, false),
    coalesce(resume.cost_known, false)
  from
    pg_catalog.unnest(p_item_ids) as t (item_id)
    left join ledger_scratch.replay_resume resume on resume.item_id = t.item_id
  where
    t.item_id is not null;

  -- Query only the items without a checkpoint. Passing all of p_item_ids
  -- would scan frozen history for checkpointed items alongside a new item
  -- and then discard those rows on the join.
  select
    coalesce(pg_catalog.array_agg(resume.item_id), '{}'::uuid[])
  into v_uncut_ids
  from
    ledger_scratch.replay_resume resume
  where
    resume.checkpoint_id is null
    and resume.item_id = any (p_item_ids);

  if coalesce(pg_catalog.cardinality(v_uncut_ids), 0) > 0 then
    insert into
      ledger_scratch.recompute_row (
        movement_id,
        is_pending,
        batch_id,
        item_id,
        movement_type,
        occurred_at,
        quantity,
        unit_cost,
        total_cost,
        is_input_total,
        shift_id,
        source_type,
        source_id,
        note,
        ord_class,
        line_key,
        consumed,
        event_position,
        piece_position,
        engine_valued,
        dependent_operation_id,
        dependent_role,
        dependent_mode
      )
    select
      sm.id,
      false,
    sm.batch_id,
    sm.item_id,
    sm.movement_type,
    sm.occurred_at,
    sm.quantity,
    sm.unit_cost,
    sm.total_cost,
    sm.movement_type in ('purchase', 'opening'),
    sm.shift_id,
    sm.source_type,
    sm.source_id,
    sm.note,
    case
      when sm.movement_type = 'count_adjustment'
      and exists (
        select
          1
        from
          app.stock_count_lines scl
        where
          scl.movement_id = sm.id
      ) then 1
      else 0
    end,
    0,
    false,
    coalesce(sm.event_position, sm.id),
    coalesce(sm.piece_position, 0),
    coalesce(sm.engine_valued, false),
    sm.dependent_operation_id,
    sm.dependent_role,
    sm.dependent_mode
  from
    (
      select
        sm.*
      from
        app.stock_movements sm
      where
        sm.item_id = any (v_uncut_ids)
        and (v_before_sort_at is null or sm.occurred_at <= v_before_sort_at)
        and (v_cut_before_at is null or sm.occurred_at < v_cut_before_at)
        and sm.movement_type <> 'cost_adjustment'
        and sm.reverses_movement_id is null
        and sm.movement_type not in ('sale_reversal', 'waste_reversal')
        and not (
          sm.dependent_operation_id is not null
          and (
            sm.dependent_role in ('reclass_out', 'reclass_in')
            or (
              sm.dependent_mode in ('original_key', 'cap_offset')
              and sm.quantity = 0
            )
            or exists (
              select 1
              from app.dependent_operation_heads dh
              where dh.id = sm.dependent_operation_id
                and dh.cancelled_at is not null
            )
          )
        )
        and not (
          sm.movement_type = 'closed_period'::app.movement_type
          and (
            exists (
              select 1
              from app.closed_period_sources uw
              where uw.movement_id = sm.id
                and uw.unwinds_movement_id is not null
            )
            or exists (
              select 1
              from app.closed_period_sources uwt
              where uwt.unwinds_movement_id = sm.id
                and uwt.unwinds_movement_id is not null
            )
          )
        )
        and not exists (
          select
            1
          from
            app.stock_movements rev
          where
            rev.reverses_movement_id = sm.id
            and rev.reverses_movement_id is not null
        )
        and not exists (
          select
            1
          from
            app.stock_count_lines linked
          where
            linked.movement_id = sm.id
        )
        and not exists (
          select
            1
          from
            app.stock_count_postings posting
          where
            posting.movement_id = sm.id
        )
    ) sm;
  end if;

  -- Load each checkpointed item's suffix in two separate disjoint range branches
  -- (time range > cut_occurred_at, then id range > max_movement_id with
  -- occurred_at <= cut_occurred_at), using item-scoped indexes without
  -- touching stock_movements_pkey or session planner settings.
  for r in
    select
      resume.item_id,
      resume.cut_occurred_at,
      resume.max_movement_id
    from
      ledger_scratch.replay_resume resume
    where
      resume.checkpoint_id is not null
      and resume.item_id = any (p_item_ids)
  loop
    if v_before_sort_at is null and v_cut_before_at is null then
      -- Branch 1: time range strictly after cut_occurred_at.
      with cut as materialized (
        select r.item_id as item_id, r.cut_occurred_at as cut_at
      ),
      cand as materialized (
        select sm.*
        from cut
        join app.stock_movements sm
          on sm.item_id = cut.item_id
         and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
        where sm.movement_type <> 'cost_adjustment'
          and sm.reverses_movement_id is null
          and sm.movement_type not in ('sale_reversal', 'waste_reversal')
          and not (
            sm.dependent_operation_id is not null
            and (
              sm.dependent_role in ('reclass_out', 'reclass_in')
              or (
                sm.dependent_mode in ('original_key', 'cap_offset')
                and sm.quantity = 0
              )
            )
          )
      )
      insert into ledger_scratch.recompute_row (
        movement_id, is_pending, batch_id, item_id, movement_type, occurred_at,
        quantity, unit_cost, total_cost, is_input_total, shift_id, source_type,
        source_id, note, ord_class, line_key, consumed, event_position,
        piece_position, engine_valued, dependent_operation_id, dependent_role,
        dependent_mode
      )
      select
        sm.id, false, sm.batch_id, sm.item_id, sm.movement_type, sm.occurred_at,
        sm.quantity, sm.unit_cost, sm.total_cost, sm.movement_type in ('purchase', 'opening'),
        sm.shift_id, sm.source_type, sm.source_id, sm.note,
        0, 0, false, coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0),
        coalesce(sm.engine_valued, false), sm.dependent_operation_id, sm.dependent_role,
        sm.dependent_mode
      from cand sm
      left join lateral (
        select 1 as hit from app.stock_movements rev
        where rev.reverses_movement_id = sm.id
          and rev.reverses_movement_id is not null
        limit 1
      ) rev on true
      left join lateral (
        select 1 as hit from app.stock_count_lines linked
        where linked.movement_id = sm.id
          and linked.movement_id is not null
        limit 1
      ) linked on true
      left join lateral (
        select 1 as hit from app.stock_count_postings posting
        where posting.movement_id = sm.id
        limit 1
      ) posting on true
      where rev.hit is null
        and linked.hit is null
        and posting.hit is null;

      -- Branch 2: id range strictly after max_movement_id for late-inserted rows <= cut_occurred_at.
      with cut as materialized (
        select r.item_id as item_id, r.cut_occurred_at as cut_at, r.max_movement_id as max_id
      ),
      cand as materialized (
        select sm.*
        from cut
        join app.stock_movements sm
          on sm.item_id = cut.item_id
         and sm.id > cut.max_id
        where (sm.occurred_at + interval '0 seconds') <= cut.cut_at
          and sm.movement_type <> 'cost_adjustment'
          and sm.reverses_movement_id is null
          and sm.movement_type not in ('sale_reversal', 'waste_reversal')
          and not (
            sm.dependent_operation_id is not null
            and (
              sm.dependent_role in ('reclass_out', 'reclass_in')
              or (
                sm.dependent_mode in ('original_key', 'cap_offset')
                and sm.quantity = 0
              )
            )
          )
      )
      insert into ledger_scratch.recompute_row (
        movement_id, is_pending, batch_id, item_id, movement_type, occurred_at,
        quantity, unit_cost, total_cost, is_input_total, shift_id, source_type,
        source_id, note, ord_class, line_key, consumed, event_position,
        piece_position, engine_valued, dependent_operation_id, dependent_role,
        dependent_mode
      )
      select
        sm.id, false, sm.batch_id, sm.item_id, sm.movement_type, sm.occurred_at,
        sm.quantity, sm.unit_cost, sm.total_cost, sm.movement_type in ('purchase', 'opening'),
        sm.shift_id, sm.source_type, sm.source_id, sm.note,
        0, 0, false, coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0),
        coalesce(sm.engine_valued, false), sm.dependent_operation_id, sm.dependent_role,
        sm.dependent_mode
      from cand sm
      left join lateral (
        select 1 as hit from app.stock_movements rev
        where rev.reverses_movement_id = sm.id
          and rev.reverses_movement_id is not null
        limit 1
      ) rev on true
      left join lateral (
        select 1 as hit from app.stock_count_lines linked
        where linked.movement_id = sm.id
          and linked.movement_id is not null
        limit 1
      ) linked on true
      left join lateral (
        select 1 as hit from app.stock_count_postings posting
        where posting.movement_id = sm.id
        limit 1
      ) posting on true
      where rev.hit is null
        and linked.hit is null
        and posting.hit is null;
    else
      -- Branch 1 (bounded by v_before_sort_at / v_cut_before_at): time range strictly after cut_occurred_at.
      with cut as materialized (
        select
          r.item_id as item_id,
          r.cut_occurred_at as cut_at,
          v_before_sort_at as before_at,
          v_cut_before_at as cut_before_at
      ),
      cand as materialized (
        select sm.*
        from cut
        join app.stock_movements sm
          on sm.item_id = cut.item_id
         and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
         and (cut.before_at is null or sm.occurred_at <= cut.before_at)
         and (cut.cut_before_at is null or sm.occurred_at < cut.cut_before_at)
        where sm.movement_type <> 'cost_adjustment'
          and sm.reverses_movement_id is null
          and sm.movement_type not in ('sale_reversal', 'waste_reversal')
          and not (
            sm.dependent_operation_id is not null
            and (
              sm.dependent_role in ('reclass_out', 'reclass_in')
              or (
                sm.dependent_mode in ('original_key', 'cap_offset')
                and sm.quantity = 0
              )
            )
          )
      )
      insert into ledger_scratch.recompute_row (
        movement_id, is_pending, batch_id, item_id, movement_type, occurred_at,
        quantity, unit_cost, total_cost, is_input_total, shift_id, source_type,
        source_id, note, ord_class, line_key, consumed, event_position,
        piece_position, engine_valued, dependent_operation_id, dependent_role,
        dependent_mode
      )
      select
        sm.id, false, sm.batch_id, sm.item_id, sm.movement_type, sm.occurred_at,
        sm.quantity, sm.unit_cost, sm.total_cost, sm.movement_type in ('purchase', 'opening'),
        sm.shift_id, sm.source_type, sm.source_id, sm.note,
        0, 0, false, coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0),
        coalesce(sm.engine_valued, false), sm.dependent_operation_id, sm.dependent_role,
        sm.dependent_mode
      from cand sm
      left join lateral (
        select 1 as hit from app.stock_movements rev
        where rev.reverses_movement_id = sm.id
          and rev.reverses_movement_id is not null
        limit 1
      ) rev on true
      left join lateral (
        select 1 as hit from app.stock_count_lines linked
        where linked.movement_id = sm.id
          and linked.movement_id is not null
        limit 1
      ) linked on true
      left join lateral (
        select 1 as hit from app.stock_count_postings posting
        where posting.movement_id = sm.id
        limit 1
      ) posting on true
      where rev.hit is null
        and linked.hit is null
        and posting.hit is null;

      -- Branch 2 (bounded by v_before_sort_at / v_cut_before_at): id range strictly after max_movement_id <= cut_occurred_at.
      with cut as materialized (
        select
          r.item_id as item_id,
          r.cut_occurred_at as cut_at,
          r.max_movement_id as max_id,
          v_before_sort_at as before_at,
          v_cut_before_at as cut_before_at
      ),
      cand as materialized (
        select sm.*
        from cut
        join app.stock_movements sm
          on sm.item_id = cut.item_id
         and sm.id > cut.max_id
        where (sm.occurred_at + interval '0 seconds') <= cut.cut_at
          and (cut.before_at is null or (sm.occurred_at + interval '0 seconds') <= cut.before_at)
          and (cut.cut_before_at is null or (sm.occurred_at + interval '0 seconds') < cut.cut_before_at)
          and sm.movement_type <> 'cost_adjustment'
          and sm.reverses_movement_id is null
          and sm.movement_type not in ('sale_reversal', 'waste_reversal')
          and not (
            sm.dependent_operation_id is not null
            and (
              sm.dependent_role in ('reclass_out', 'reclass_in')
              or (
                sm.dependent_mode in ('original_key', 'cap_offset')
                and sm.quantity = 0
              )
            )
          )
      )
      insert into ledger_scratch.recompute_row (
        movement_id, is_pending, batch_id, item_id, movement_type, occurred_at,
        quantity, unit_cost, total_cost, is_input_total, shift_id, source_type,
        source_id, note, ord_class, line_key, consumed, event_position,
        piece_position, engine_valued, dependent_operation_id, dependent_role,
        dependent_mode
      )
      select
        sm.id, false, sm.batch_id, sm.item_id, sm.movement_type, sm.occurred_at,
        sm.quantity, sm.unit_cost, sm.total_cost, sm.movement_type in ('purchase', 'opening'),
        sm.shift_id, sm.source_type, sm.source_id, sm.note,
        0, 0, false, coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0),
        coalesce(sm.engine_valued, false), sm.dependent_operation_id, sm.dependent_role,
        sm.dependent_mode
      from cand sm
      left join lateral (
        select 1 as hit from app.stock_movements rev
        where rev.reverses_movement_id = sm.id
          and rev.reverses_movement_id is not null
        limit 1
      ) rev on true
      left join lateral (
        select 1 as hit from app.stock_count_lines linked
        where linked.movement_id = sm.id
          and linked.movement_id is not null
        limit 1
      ) linked on true
      left join lateral (
        select 1 as hit from app.stock_count_postings posting
        where posting.movement_id = sm.id
        limit 1
      ) posting on true
      where rev.hit is null
        and linked.hit is null
        and posting.hit is null;
    end if;
  end loop;

  if exists (
    select 1
    from ledger_scratch.recompute_row q
    where q.dependent_operation_id is not null
    limit 1
  ) then
    delete from ledger_scratch.recompute_row q
    where q.movement_id is not null
      and q.dependent_operation_id is not null
      and exists (
        select 1
        from app.dependent_operation_heads dh
        where dh.id = q.dependent_operation_id
          and dh.cancelled_at is not null
      );
  end if;

  if exists (
    select 1
    from ledger_scratch.recompute_row q
    where q.movement_type = 'closed_period'::app.movement_type
    limit 1
  ) then
    delete from ledger_scratch.recompute_row q
    where q.movement_id is not null
      and q.movement_type = 'closed_period'::app.movement_type
      and (
        exists (
          select 1
          from app.closed_period_sources uw
          where uw.movement_id = q.movement_id
            and uw.unwinds_movement_id is not null
        )
        or exists (
          select 1
          from app.closed_period_sources uwt
          where uwt.unwinds_movement_id = q.movement_id
            and uwt.unwinds_movement_id is not null
        )
      );
  end if;

  if pg_catalog.jsonb_array_length(p_pending) > 0 then
    select
      greatest(
        coalesce((select max(q.movement_id) from ledger_scratch.recompute_row q), 0),
        coalesce((select max(resume.max_movement_id) from ledger_scratch.replay_resume resume where resume.item_id = any (p_item_ids)), 0),
        coalesce(
          (
            select max(last_sm.id)
            from pg_catalog.unnest(p_item_ids) as u (item_id)
            cross join lateral (
              select sm.id
              from app.stock_movements sm
              where sm.item_id = u.item_id
              order by sm.id desc
              limit 1
            ) last_sm
          ),
          0
        )
      )
    into v_base;

    insert into
      ledger_scratch.recompute_row (
        movement_id,
        is_pending,
        batch_id,
        item_id,
        movement_type,
        occurred_at,
        quantity,
        unit_cost,
        total_cost,
        is_input_total,
        shift_id,
        source_type,
        source_id,
        note,
        ord_class,
        line_key,
        consumed,
        event_position,
        piece_position,
        engine_valued
      )
    select
      v_base + (elem.value ->> 'line_key')::integer,
      true,
      (elem.value ->> 'batch_id')::uuid,
      (elem.value ->> 'item_id')::uuid,
      (elem.value ->> 'movement_type')::app.movement_type,
      (elem.value ->> 'occurred_at')::timestamptz,
      (elem.value ->> 'quantity')::numeric,
      coalesce((elem.value ->> 'unit_cost')::numeric, 0),
      coalesce((elem.value ->> 'total_cost')::numeric, 0),
      coalesce((elem.value ->> 'is_input_total')::boolean, false),
      elem.value ->> 'shift_id',
      elem.value ->> 'source_type',
      elem.value ->> 'source_id',
      elem.value ->> 'note',
      0,
      (elem.value ->> 'line_key')::integer,
      false,
      coalesce(
        (elem.value ->> 'event_position')::bigint,
        v_base + (elem.value ->> 'line_key')::integer
      ),
      coalesce((elem.value ->> 'piece_position')::integer, 0),
      coalesce((elem.value ->> 'engine_valued')::boolean, false)
    from
      pg_catalog.jsonb_array_elements(p_pending) as elem (value);
  end if;

  insert into
    ledger_scratch.recompute_seq (next_id)
  select
    coalesce(max(q.movement_id), 0)
  from
    ledger_scratch.recompute_row q;

  -- The cap is the suffix this call loads. Anchors already inside the
  -- checkpoint are not read and do not count.
  v_upper_anchor_at := least(v_before_sort_at, v_cut_before_at);
  v_anchor_cnt := 0;
  for r in
    select
      resume.item_id,
      resume.checkpoint_id,
      resume.cut_occurred_at
    from
      ledger_scratch.replay_resume resume
    where
      resume.item_id = any (p_item_ids)
  loop
    v_anchor_cnt := v_anchor_cnt + app.replay_anchor_count (
      r.item_id,
      case when r.checkpoint_id is not null then r.cut_occurred_at end,
      null,
      v_upper_anchor_at
    );
  end loop;

  if (
    select
      count(*)
    from
      ledger_scratch.recompute_row
  ) + v_anchor_cnt > 100000
  and not coalesce(v_cap_waived, app.replay_cap_waived (p_item_ids)) then
    perform app.raise_recompute_failure ('recompute_limit');
  end if;

  if v_anchor_cnt > 0 then
    if v_upper_anchor_at is null then
      insert into
        ledger_scratch.recompute_anchor (
          anchor_ord,
          count_id,
          line_no,
          item_id,
          counted_at,
          actual_qty,
          shift_id
        )
      select
        pg_catalog.row_number() over (
          order by
            a.counted_at,
            a.count_id,
            a.line_no
        ),
        a.count_id,
        a.line_no,
        a.item_id,
        a.counted_at,
        a.actual_qty,
        a.shift_id
      from (
        select
          anchor.count_id,
          anchor.line_no,
          anchor.item_id,
          anchor.counted_at,
          anchor.actual_qty,
          anchor.shift_id
        from (
          select resume.item_id, resume.cut_occurred_at
          from ledger_scratch.replay_resume resume
          where resume.item_id = any (p_item_ids)
            and resume.checkpoint_id is not null
          offset 0
        ) resume
        join lateral (
          select
            anchor.count_id,
            anchor.line_no,
            anchor.item_id,
            anchor.counted_at,
            anchor.actual_qty,
            anchor.shift_id
          from app.stock_count_anchors anchor
          where anchor.item_id = resume.item_id
            and anchor.economic
            and anchor.counted_at > resume.cut_occurred_at
        ) anchor on true
        union all
        select
          anchor.count_id,
          anchor.line_no,
          anchor.item_id,
          anchor.counted_at,
          anchor.actual_qty,
          anchor.shift_id
        from (
          select resume.item_id
          from ledger_scratch.replay_resume resume
          where resume.item_id = any (p_item_ids)
            and resume.checkpoint_id is null
          offset 0
        ) resume
        join lateral (
          select
            anchor.count_id,
            anchor.line_no,
            anchor.item_id,
            anchor.counted_at,
            anchor.actual_qty,
            anchor.shift_id
          from app.stock_count_anchors anchor
          where anchor.item_id = resume.item_id
            and anchor.economic
        ) anchor on true
      ) a;
    else
      insert into
        ledger_scratch.recompute_anchor (
          anchor_ord,
          count_id,
          line_no,
          item_id,
          counted_at,
          actual_qty,
          shift_id
        )
      select
        pg_catalog.row_number() over (
          order by
            a.counted_at,
            a.count_id,
            a.line_no
        ),
        a.count_id,
        a.line_no,
        a.item_id,
        a.counted_at,
        a.actual_qty,
        a.shift_id
      from (
        select
          anchor.count_id,
          anchor.line_no,
          anchor.item_id,
          anchor.counted_at,
          anchor.actual_qty,
          anchor.shift_id
        from (
          select resume.item_id, resume.cut_occurred_at
          from ledger_scratch.replay_resume resume
          where resume.item_id = any (p_item_ids)
            and resume.checkpoint_id is not null
          offset 0
        ) resume
        join lateral (
          select
            anchor.count_id,
            anchor.line_no,
            anchor.item_id,
            anchor.counted_at,
            anchor.actual_qty,
            anchor.shift_id
          from app.stock_count_anchors anchor
          where anchor.item_id = resume.item_id
            and anchor.economic
            and anchor.counted_at > resume.cut_occurred_at
            and anchor.counted_at < v_upper_anchor_at
        ) anchor on true
        union all
        select
          anchor.count_id,
          anchor.line_no,
          anchor.item_id,
          anchor.counted_at,
          anchor.actual_qty,
          anchor.shift_id
        from (
          select resume.item_id
          from ledger_scratch.replay_resume resume
          where resume.item_id = any (p_item_ids)
            and resume.checkpoint_id is null
          offset 0
        ) resume
        join lateral (
          select
            anchor.count_id,
            anchor.line_no,
            anchor.item_id,
            anchor.counted_at,
            anchor.actual_qty,
            anchor.shift_id
          from app.stock_count_anchors anchor
          where anchor.item_id = resume.item_id
            and anchor.economic
            and anchor.counted_at < v_upper_anchor_at
        ) anchor on true
      ) a;
    end if;
  end if;

  if v_probe_enabled then
    perform app.replay_capture_read (p_item_ids, p_write);
  end if;

  v_walk_run_id := (app.current_accounting_posting ()).id;

  for r in
    select
      merged.*
    from
      (
        select
          q.movement_id,
          q.is_pending,
          q.batch_id,
          q.item_id,
          q.movement_type,
          q.occurred_at,
          q.quantity,
          q.unit_cost,
          q.total_cost,
          q.is_input_total,
          q.shift_id,
          q.source_type,
          q.source_id,
          q.note,
          q.ord_class,
          q.line_key,
          q.consumed,
          q.event_position,
          q.piece_position,
          q.engine_valued,
          false as is_anchor,
          null::integer as count_line_no,
          q.dependent_operation_id,
          q.dependent_role,
          q.dependent_mode,
          false as is_reclass,
          false as is_unwound_cover
        from
          ledger_scratch.recompute_row q
        union all
        select
          anchor.anchor_ord,
          false,
          anchor.count_id,
          anchor.item_id,
          'count_adjustment'::app.movement_type,
          anchor.counted_at,
          anchor.actual_qty,
          0::numeric,
          0::numeric,
          false,
          anchor.shift_id,
          null::text,
          null::text,
          null::text,
          1,
          0,
          false,
          0::bigint,
          0,
          false,
          true,
          anchor.line_no,
          null::bigint,
          null::text,
          null::text,
          false,
          false
        from
          ledger_scratch.recompute_anchor anchor
        union all
        select
          h.id,
          false,
          null::uuid,
          h.item_id,
          'closed_period'::app.movement_type,
          h.economic_at,
          0::numeric,
          0::numeric,
          0::numeric,
          false,
          h.pinned_shift_id,
          h.source_kind,
          h.source_id,
          null::text,
          0,
          0,
          false,
          h.event_position,
          h.piece_position,
          false,
          false,
          null::integer,
          h.id,
          'reclass_out'::text,
          'original_key'::text,
          true,
          false
        from
          app.dependent_operation_heads h
          join ledger_scratch.replay_resume resume on resume.item_id = h.item_id
        where
          h.operation_kind = 'reclassification'
          and h.cancelled_at is null
          and h.item_id = any (p_item_ids)
          and (v_before_sort_at is null or h.economic_at <= v_before_sort_at)
          and (v_cut_before_at is null or h.economic_at < v_cut_before_at)
          and (
            resume.checkpoint_id is null
            or h.economic_at > resume.cut_occurred_at
          )
        union all
        select
          ev.id,
          false,
          null::uuid,
          dk.item_id,
          'closed_period'::app.movement_type,
          ik.occurred_at,
          0::numeric,
          0::numeric,
          0::numeric,
          false,
          null::text,
          de.source_kind,
          de.source_id,
          null::text,
          ik.ord_class,
          0,
          false,
          ik.event_position,
          ik.piece_position,
          false,
          false,
          null::integer,
          null::bigint,
          null::text,
          null::text,
          false,
          true
        from
          app.deficit_settlement_events ev
          join app.deficit_settlements pair on pair.id = ev.settlement_id
          join app.accounting_piece_keys ik on ik.id = pair.inflow_piece_id
          join app.accounting_piece_keys dk on dk.id = pair.deficit_piece_id
          cross join lateral app.piece_effective_source (dk.source_kind, dk.source_id, dk.movement_id) de
          join ledger_scratch.replay_resume resume on resume.item_id = dk.item_id
        where
          v_walk_run_id is not null
          and ev.run_id = v_walk_run_id
          and ev.old_kind = 'fifo'
          and ev.new_kind = 'inactive'
          and ev.old_qty > 0
          and ev.new_qty = 0
          and ik.origin_kind = 'movement'
          and ik.movement_id is not null
          and de.source_kind in ('order', 'waste')
          and dk.item_id = any (p_item_ids)
          and (v_before_sort_at is null or ik.occurred_at <= v_before_sort_at)
          and (v_cut_before_at is null or ik.occurred_at < v_cut_before_at)
          and (
            resume.checkpoint_id is null
            or ik.occurred_at > resume.cut_occurred_at
          )
          and not exists (
            select 1
            from ledger_scratch.recompute_row q
            where q.movement_id = ik.movement_id
          )
          and not exists (
            select 1
            from app.reversal_settlement_splits rs
            where rs.settlement_event_id = ev.id
              and rs.settlement_event_id is not null
          )
      ) as merged
    order by
      merged.occurred_at asc,
      merged.ord_class asc,
      merged.event_position asc,
      merged.piece_position asc,
      merged.movement_id asc
  loop
    if r.is_unwound_cover then
      for v_uw_diff in
        select
          ed.bucket,
          ed.waste_reason,
          ed.report_class,
          sum(-ed.delta_amount) as rec_diff
        from app.deficit_settlement_event_deltas ed
        where ed.event_id = r.movement_id
        group by ed.bucket, ed.waste_reason, ed.report_class
        having sum(-ed.delta_amount) <> 0
      loop
        -- Keep the event on the row. One event can add a difference to
        -- several classes; the operation that uses it takes all of them or,
        -- once a write walk has published them, none.
        if v_uw_diff.bucket is not null
        and pg_catalog.round(v_uw_diff.rec_diff, 2) <> 0 then
          insert into ledger_scratch.recompute_source_diff (
            source_kind, source_id, item_id, bucket, waste_reason, report_class,
            event_id, delta_amount
          ) values (
            r.source_type, r.source_id, r.item_id,
            v_uw_diff.bucket, v_uw_diff.waste_reason, v_uw_diff.report_class,
            r.movement_id, pg_catalog.round(v_uw_diff.rec_diff, 2)
          )
          on conflict (source_kind, source_id, item_id, bucket, waste_reason, report_class, event_id) do update set
            delta_amount = pg_catalog.round(recompute_source_diff.delta_amount + excluded.delta_amount, 2);
        end if;
      end loop;
      continue;
    end if;

    if v_probe_enabled
    and p_write then
      insert into
        ledger_scratch.replay_probe_pieces (
          item_id,
          piece_kind,
          movement_id,
          count_id,
          count_line_no,
          dependent_operation_id,
          movement_type,
          occurred_at,
          is_pending
        )
      values
        (
          r.item_id,
          case
            when r.is_reclass then 'reclassification'
            when r.is_anchor then 'count_anchor'
            else 'movement'
          end,
          case
            when r.is_reclass or r.is_anchor then null
            else r.movement_id
          end,
          case
            when r.is_anchor then r.batch_id
            else null
          end,
          case
            when r.is_anchor then r.count_line_no
            else null
          end,
          case
            when r.is_reclass then r.dependent_operation_id
            else null
          end,
          r.movement_type,
          r.occurred_at,
          r.is_pending
        );
    end if;

    if r.is_reclass then
      perform app.replay_apply_dependent_reclass (r.dependent_operation_id);
      continue;
    end if;

    if r.is_anchor then
      perform app.replay_apply_anchor (r.movement_id);
      continue;
    end if;

    if r.dependent_operation_id is not null
    and r.dependent_role = 'effective_receipt'
    and r.dependent_mode = 'original_key' then
      perform app.replay_apply_dependent_return (
        r.dependent_operation_id,
        r.movement_id,
        r.is_pending
      );
      continue;
    end if;

    if r.movement_type = 'closed_period'::app.movement_type then
      perform app.replay_apply_closed_period (
        r.movement_id,
        r.item_id,
        r.occurred_at,
        r.quantity,
        r.unit_cost,
        r.total_cost,
        r.is_pending,
        r.line_key,
        r.shift_id,
        r.source_type,
        r.source_id,
        r.note
      );
      continue;
    end if;

    if r.movement_type in ('sale_reversal', 'waste_reversal') then
      continue;
    end if;

    if r.movement_type in ('sort_out', 'sort_in', 'sort_loss')
    and r.batch_id = any (v_done) then
      continue;
    end if;

    if r.movement_type in ('sort_out', 'sort_in', 'sort_loss') then
      select
        count(*) filter (
          where
            q.movement_type = 'sort_out'
        ),
        count(*) filter (
          where
            q.movement_type = 'sort_loss'
        ),
        count(*) filter (
          where
            q.movement_type = 'sort_in'
        )
      into
        v_out_n,
        v_loss_n,
        v_size_n
      from
        ledger_scratch.recompute_row q
      where
        q.batch_id = r.batch_id
        and q.movement_type in ('sort_out', 'sort_in', 'sort_loss');

      if v_out_n <> 1 or v_loss_n > 1 then
        perform app.raise_recompute_failure ('critical');
      end if;

      select
        q.item_id
      into v_raw
      from
        ledger_scratch.recompute_row q
      where
        q.batch_id = r.batch_id
        and q.movement_type = 'sort_out';

      select
        coalesce(sum(-q.quantity), 0)
      into v_qty_taken
      from
        ledger_scratch.recompute_row q
      where
        q.batch_id = r.batch_id
        and q.movement_type in ('sort_out', 'sort_loss')
        and q.item_id = v_raw;

      select
        b.on_hand_qty,
        b.on_hand_value,
        b.avg_cost,
        b.has_uncovered_deficit
      into
        v_on_qty,
        v_on_value,
        v_avg,
        v_has_def
      from
        ledger_scratch.recompute_bal b
      where
        b.item_id = v_raw;

      if v_has_def
      or v_on_qty <= 0
      or v_qty_taken > v_on_qty then
        raise exception 'not enough stock to sort: on_hand_qty %, requested %',
          v_on_qty,
          v_qty_taken
          using errcode = '22023';
      end if;

      if v_qty_taken = v_on_qty then
        v_value_taken := v_on_value;
      else
        v_value_taken := pg_catalog.round(v_on_value * v_qty_taken / v_on_qty, 2);
      end if;

      v_value_taken := app.assert_recompute_range (v_value_taken, 2, true);
      v_avg := app.assert_recompute_range (v_avg, 6, false);

      select
        coalesce(sum(-q.quantity), 0)
      into v_loss_qty
      from
        ledger_scratch.recompute_row q
      where
        q.batch_id = r.batch_id
        and q.movement_type = 'sort_loss';

      v_remaining_value := v_value_taken;
      v_remaining_qty := v_qty_taken;

      if v_loss_qty > 0 then
        v_loss_value := pg_catalog.round(
          v_remaining_value * v_loss_qty / v_remaining_qty,
          2
        );

        if v_loss_value < 0 then
          v_loss_value := 0;
        elsif v_loss_value > v_remaining_value then
          v_loss_value := v_remaining_value;
        end if;

        v_remaining_value := v_remaining_value - v_loss_value;
        v_remaining_qty := v_remaining_qty - v_loss_qty;
      else
        v_loss_value := 0;
      end if;

      insert into
        ledger_scratch.recompute_override (movement_id, unit_cost, total_cost)
      select
        q.movement_id,
        v_avg,
        -v_remaining_value
      from
        ledger_scratch.recompute_row q
      where
        q.batch_id = r.batch_id
        and q.movement_type = 'sort_out';

      if v_loss_qty > 0 then
        insert into
          ledger_scratch.recompute_override (movement_id, unit_cost, total_cost)
        select
          q.movement_id,
          v_avg,
          -v_loss_value
        from
          ledger_scratch.recompute_row q
        where
          q.batch_id = r.batch_id
          and q.movement_type = 'sort_loss';
      end if;

      v_size_i := 0;

      for sz in
        select
          q.*
        from
          ledger_scratch.recompute_row q
        where
          q.batch_id = r.batch_id
          and q.movement_type = 'sort_in'
        order by
          q.event_position asc,
          q.piece_position asc,
          q.movement_id asc
      loop
        v_size_i := v_size_i + 1;

        if v_size_i = v_size_n then
          v_size_value := v_remaining_value;
        else
          v_size_value := pg_catalog.round(
            v_remaining_value * sz.quantity / v_remaining_qty,
            2
          );

          if v_size_value < 0 then
            v_size_value := 0;
          elsif v_size_value > v_remaining_value then
            v_size_value := v_remaining_value;
          end if;
        end if;

        v_remaining_value := v_remaining_value - v_size_value;
        v_remaining_qty := v_remaining_qty - sz.quantity;
        v_size_unit := app.assert_recompute_range (
          pg_catalog.round(v_size_value / sz.quantity, 6),
          6,
          false
        );
        v_size_value := app.assert_recompute_range (v_size_value, 2, false);

        insert into
          ledger_scratch.recompute_override (movement_id, unit_cost, total_cost)
        values
          (sz.movement_id, v_size_unit, v_size_value);
      end loop;

      for s in
        select
          q.*
        from
          ledger_scratch.recompute_row q
        where
          q.batch_id = r.batch_id
          and q.movement_type in ('sort_out', 'sort_in', 'sort_loss')
        order by
          q.event_position asc,
          q.piece_position asc,
          q.movement_id asc
      loop
        select
          o.unit_cost,
          o.total_cost
        into
          v_unit,
          v_forced
        from
          ledger_scratch.recompute_override o
        where
          o.movement_id = s.movement_id;

        if s.movement_type = 'sort_in' then
          perform app.replay_inflow (
            s.movement_id,
            s.item_id,
            s.movement_type,
            s.occurred_at,
            s.quantity,
            v_unit,
            v_forced,
            s.is_pending,
            s.line_key,
            s.shift_id,
            s.source_type,
            s.source_id,
            s.note
          );
        else
          perform app.replay_outflow (
            s.movement_id,
            s.item_id,
            s.movement_type,
            s.occurred_at,
            -s.quantity,
            v_forced,
            s.is_pending,
            s.line_key,
            s.shift_id,
            s.source_type,
            s.source_id,
            s.note
          );
        end if;
      end loop;

      v_done := v_done || r.batch_id;
    elsif r.quantity < 0 then
      perform app.replay_outflow (
        r.movement_id,
        r.item_id,
        r.movement_type,
        r.occurred_at,
        -r.quantity,
        null,
        r.is_pending,
        r.line_key,
        r.shift_id,
        r.source_type,
        r.source_id,
        r.note
      );
    elsif r.quantity > 0 then
      perform app.replay_inflow (
        r.movement_id,
        r.item_id,
        r.movement_type,
        r.occurred_at,
        r.quantity,
        r.unit_cost,
        r.total_cost,
        r.is_pending,
        r.line_key,
        r.shift_id,
        r.source_type,
        r.source_id,
        r.note
      );
    else
      perform app.raise_recompute_failure ('critical');
    end if;
  end loop;

  if not p_write then
    return;
  end if;

  v_has_parent_run := (
    (app.current_accounting_posting ()).id is not null
    and coalesce((app.current_accounting_posting ()).entry_point, '') <> 'finish_closed_cause'
  );

  if v_has_parent_run then
    -- Ensure every item whose balance this replay updates is enrolled in
    -- accounting_run_context.starting_balances before any replay write so
    -- finish_accounting_posting verifies run-local conservation in O(run).
    for v_sync_item in
      select distinct u.item_id
      from pg_catalog.unnest(p_item_ids) as u (item_id)
      where u.item_id is not null
        and not exists (
          select 1
          from ledger_scratch.accounting_run_context ctx
          where ctx.backend_pid = pg_catalog.pg_backend_pid()
            and ctx.xact_id = pg_catalog.pg_current_xact_id()
            and ctx.active
            and ctx.starting_balances ? u.item_id::text
        )
      order by u.item_id
    loop
      select pg_catalog.jsonb_build_array(b.on_hand_qty, b.on_hand_value)
      into v_sync_start
      from app.item_balances b
      where b.item_id = v_sync_item;

      update ledger_scratch.accounting_run_context ctx
      set starting_balances = ctx.starting_balances
        || pg_catalog.jsonb_build_object(v_sync_item::text, coalesce(v_sync_start, '[0,0]'::jsonb))
      where ctx.backend_pid = pg_catalog.pg_backend_pid()
        and ctx.xact_id = pg_catalog.pg_current_xact_id()
        and ctx.active
        and not (ctx.starting_balances ? v_sync_item::text);
    end loop;
  end if;

  if not v_has_parent_run
  and (
    exists (select 1 from ledger_scratch.recompute_cover_pair p where p.settlement_kind is not null)
    or exists (select 1 from ledger_scratch.recompute_dep_target)
    or exists (
      with fx as materialized (
        select fx.movement_id
        from ledger_scratch.recompute_effect fx
        where fx.opened_deficit_qty is not null
      ),
      pieces as materialized (
        select k.id
        from fx
        join lateral (
          select k.id
          from app.accounting_piece_keys k
          where k.movement_id = fx.movement_id
          limit 1
        ) k on true
      )
      select 1
      from pieces p
      where not exists (
        select 1
        from app.movement_value_heads h
        where h.piece_id = p.id
      )
    )
  ) then
    v_posting_token := app.open_accounting_posting('replay_execute', p_cause);
  end if;

  if v_probe_enabled then
    update app.replay_read_probe probe
    set
      processed_pieces = coalesce(
        (
          select
            pg_catalog.jsonb_agg(
              pg_catalog.jsonb_build_object(
                'piece_seq',
                pp.piece_seq,
                'item_id',
                pp.item_id,
                'piece_kind',
                pp.piece_kind,
                'movement_id',
                pp.movement_id,
                'count_id',
                pp.count_id,
                'count_line_no',
                pp.count_line_no,
                'dependent_operation_id',
                pp.dependent_operation_id,
                'movement_type',
                pp.movement_type,
                'occurred_at',
                pp.occurred_at,
                'is_pending',
                pp.is_pending
              )
              order by
                pp.piece_seq
            )
          from
            ledger_scratch.replay_probe_pieces pp
        ),
        '[]'::jsonb
      )
    where
      probe.id = (
        select
          max(latest.id)
        from
          app.replay_read_probe latest
      );
  end if;

  for e in
    select
      fx.movement_id,
      fx.item_id,
      fx.movement_type,
      fx.base_total,
      fx.unit_cost as replay_unit,
      fx.cover_total
    from
      ledger_scratch.recompute_effect fx
  loop
    select
      sm.total_cost,
      sm.unit_cost,
      sm.occurred_at,
      sm.closed_bucket,
      sm.dependent_operation_id,
      sm.is_provisional
    into
      v_stored_total,
      v_stored_unit,
      v_fx_at,
      v_fx_bucket,
      v_fx_dep_op,
      v_fx_prov
    from
      app.stock_movements sm
    where
      sm.id = e.movement_id;

    if not found or v_fx_dep_op is not null then
      continue;
    end if;

    select k.* into v_fx_pk
    from app.accounting_piece_keys k
    where k.movement_id = e.movement_id;

    v_is_legacy_cover := coalesce(v_fx_prov, false) and exists (
      select 1
      from app.stock_movements ca
      where ca.adjusts_movement_id = e.movement_id
        and ca.movement_type = 'cost_adjustment'::app.movement_type
        and ca.settlement_event_id is null
        and (
          ca.source_type = 'recompute_cover'
          or ca.posting_bucket is null
        )
        and not exists (
          select 1
          from app.legacy_certification_members lcm
          where lcm.movement_id = ca.id
        )
    );
    v_legacy_cover_path := (v_fx_pk.id is null or v_is_legacy_cover);

    select
      coalesce(
        sum(ca.total_cost) filter (
          where
            coalesce(ca.source_type, '') <> 'recompute_cover'
            and not (
              v_legacy_cover_path
              and coalesce(v_fx_prov, false)
              and ca.posting_bucket is null
              and not exists (
                select 1
                from app.legacy_certification_members lcm
                where lcm.movement_id = ca.id
              )
            )
        ),
        0
      ),
      coalesce(
        sum(ca.total_cost) filter (
          where
            ca.source_type = 'recompute_cover'
            or (
              v_legacy_cover_path
              and coalesce(v_fx_prov, false)
              and ca.posting_bucket is null
              and not exists (
                select 1
                from app.legacy_certification_members lcm
                where lcm.movement_id = ca.id
              )
            )
        ),
        0
      )
    into v_old, v_old_cover
    from
      app.stock_movements ca
    where
      ca.adjusts_movement_id = e.movement_id
      and ca.movement_type = 'cost_adjustment'
      and ca.settlement_event_id is null;

    -- Base CA is strictly separated from cover reconciliation.
    -- Movements without uncertified legacy covers reconcile covers exclusively
    -- through publish_replayed_settlements; movements with uncertified legacy
    -- covers stay on the legacy cover path until certified in legacy_certification_members.
    v_required := e.base_total;
    v_existing := v_stored_total + v_old;
    v_diff := v_required - v_existing;

    if v_legacy_cover_path then
      v_cover_diff := e.cover_total - v_old_cover;
    else
      v_cover_diff := 0;
    end if;

    if v_diff <> 0 or v_cover_diff <> 0 then
      v_shift := app.shift_for_target (e.movement_id);

      if v_fx_pk.id is not null then
        select ef.source_kind, ef.source_id
        into strict v_fx_src_kind, v_fx_src_id
        from app.piece_effective_source (v_fx_pk.source_kind, v_fx_pk.source_id, v_fx_pk.movement_id) ef;
        v_fx_cls_bucket := coalesce(v_fx_pk.initial_bucket, app.profit_bucket(e.movement_type), v_fx_bucket, 'inventory');
        v_fx_cls_reason := v_fx_pk.initial_waste_reason;
        v_fx_cls_report := v_fx_pk.initial_report_class;
      else
        select
          coalesce(
            src.source_kind,
            case
              when ord.order_id is not null then 'order'
            end,
            nullif(sm.source_type, ''),
            'movement'
          ) as source_kind,
          coalesce(
            src.source_id,
            ord.order_id,
            nullif(sm.source_id, ''),
            sm.id::text
          ) as source_id,
          coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(e.movement_type), v_fx_bucket, 'inventory') as bucket,
          coalesce(sm.posting_waste_reason, src.reason_code) as waste_reason,
          coalesce(
            sm.posting_report_class,
            src.report_class,
            case
              when ord.order_id is not null and sm.movement_type = 'waste'::app.movement_type then 'prepared_waste'
            end
          ) as report_class
        into v_fx_leg
        from app.stock_movements sm
        left join app.closed_period_sources src on src.movement_id = sm.id
        left join lateral (
          select link.order_id
          from app.order_cost_movement_links link
          where link.movement_id = sm.id
          order by link.order_id
          limit 1
        ) ord on true
        where sm.id = e.movement_id;

        v_fx_src_kind := v_fx_leg.source_kind;
        v_fx_src_id := v_fx_leg.source_id;
        v_fx_cls_bucket := v_fx_leg.bucket;
        v_fx_cls_reason := v_fx_leg.waste_reason;
        v_fx_cls_report := v_fx_leg.report_class;
      end if;

      if v_diff <> 0 then
        v_diff := app.assert_recompute_range (v_diff, 2, true);
        v_unit_diff := app.assert_recompute_range (e.replay_unit - v_stored_unit, 6, true);

        insert into
          app.stock_movements (
            batch_id,
            item_id,
            movement_type,
            occurred_at,
            quantity,
            unit_cost,
            total_cost,
            is_provisional,
            adjusts_movement_id,
            shift_id,
            source_type,
            source_id,
            posting_bucket,
            posting_waste_reason,
            posting_report_class
          )
        values
          (
            p_cause,
            e.item_id,
            'cost_adjustment',
            v_fx_at,
            0,
            v_unit_diff,
            v_diff,
            false,
            e.movement_id,
            v_shift,
            'recompute',
            p_cause::text,
            v_fx_cls_bucket,
            v_fx_cls_reason,
            v_fx_cls_report
          )
        returning
          id into v_new_id;

        perform app.note_period_revision (
          v_new_id,
          v_shift,
          v_fx_cls_bucket,
          v_diff,
          e.item_id,
          p_cause
        );

        if v_fx_src_kind in ('order', 'waste') then
          perform app.adjust_recognized_class (
            v_fx_src_kind,
            v_fx_src_id,
            e.item_id,
            v_fx_cls_bucket,
            v_fx_cls_reason,
            v_fx_cls_report,
            0,
            -v_diff,
            (app.current_accounting_posting ()).id,
            app.note_change_instant ()
          );
        end if;

        -- Keep the piece head current before dependents publish and before a
        -- later walk in this run reads base_total to diff outflows.
        if v_fx_pk.id is not null then
          update app.movement_value_heads h
          set
            base_total = e.base_total,
            base_adjustment_total = v_old + v_diff,
            base_unit_cost = coalesce(
              abs(pg_catalog.round(e.base_total / nullif(h.base_qty, 0), 6)),
              0
            )
          where
            h.piece_id = v_fx_pk.id;
        end if;
      end if;

      if v_cover_diff <> 0 then
        v_cover_diff := app.assert_recompute_range (v_cover_diff, 2, true);

        insert into
          app.stock_movements (
            batch_id,
            item_id,
            movement_type,
            occurred_at,
            quantity,
            unit_cost,
            total_cost,
            is_provisional,
            adjusts_movement_id,
            shift_id,
            source_type,
            source_id,
            posting_bucket,
            posting_waste_reason,
            posting_report_class
          )
        values
          (
            p_cause,
            e.item_id,
            'cost_adjustment',
            v_fx_at,
            0,
            0,
            v_cover_diff,
            false,
            e.movement_id,
            v_shift,
            'recompute_cover',
            p_cause::text,
            v_fx_cls_bucket,
            v_fx_cls_reason,
            v_fx_cls_report
          )
        returning
          id into v_new_id;

        perform app.note_period_revision (
          v_new_id,
          v_shift,
          v_fx_cls_bucket,
          v_cover_diff,
          e.item_id,
          p_cause
        );

        if v_fx_src_kind in ('order', 'waste') then
          perform app.adjust_recognized_class (
            v_fx_src_kind,
            v_fx_src_id,
            e.item_id,
            v_fx_cls_bucket,
            v_fx_cls_reason,
            v_fx_cls_report,
            0,
            -v_cover_diff,
            (app.current_accounting_posting ()).id,
            app.note_change_instant ()
          );
        end if;
      end if;

      perform app.invalidate_checkpoints_from (e.item_id, v_fx_at, 'cost_adjustment');
    end if;
  end loop;

  if exists (
    select
      1
    from
      ledger_scratch.recompute_anchor
  ) then
    perform app.settle_count_anchors (p_cause, p_item_ids);
  end if;

  -- A deficit from before the window is carried by a closed_period row at the
  -- inflow. The walk already added that adjustment once. Post the delta here,
  -- before the ledger-sum check, so the carrier is part of the same cut.
  select
    coalesce(
      pg_catalog.array_agg(walked.movement_id),
      '{}'::bigint[]
    )
  into v_walked_ids
  from
    ledger_scratch.recompute_row walked
  where
    not walked.is_pending
    and walked.movement_id is not null;

  if exists (
    select
      1
    from
      ledger_scratch.recompute_cover_pair
    where
      settlement_kind is null
  )
  or (
    coalesce(pg_catalog.cardinality(v_walked_ids), 0) > 0
    and exists (
      select
        1
      from
        app.stock_movements sm
      where
        sm.movement_type = 'closed_period'::app.movement_type
        and sm.settlement_event_id is null
        and sm.cover_inflow_movement_id is not null
        and sm.cover_inflow_movement_id = any (v_walked_ids)
    )
  ) then
    perform app.replay_write_cover_pairs (p_cause);
  end if;

  perform app.publish_replayed_settlements(p_cause, v_walked_ids);
  perform app.publish_replayed_dependents(p_cause);

  -- Replace only the deficits this walk recomputed. The frozen prefix is
  -- not in the suffix and not in the rebuilt set, so those settled rows are
  -- neither read nor deleted. A reversed movement is not re-walked; its
  -- deficit is dropped by primary key when this walk is responsible for it.
  -- Resume collection uses the two suffix index ranges. A full walk is a
  -- separate arm, so the OR with checkpoint_id IS NULL cannot seq-scan.
  v_touch := app.replay_replace_movement_ids (p_item_ids);

  if v_probe_enabled then
    v_replace_plan := '';

    -- SECURITY DEFINER SQL is not inlined. Explain the exact queries executed
    -- by replay_replace_movement_ids under the default planner, then the delete.
    for v_line in execute pg_catalog.format(
      $explain$
      explain (analyze, buffers)
      select
        coalesce(pg_catalog.array_agg(distinct touched.movement_id), '{}'::bigint[])
      from (
        select walked.movement_id
        from ledger_scratch.recompute_row walked
        where walked.item_id = any (%1$L::uuid[])
          and not walked.is_pending
          and walked.movement_id is not null
        union
        select rebuilt.movement_id
        from ledger_scratch.recompute_def rebuilt
        where rebuilt.item_id = any (%1$L::uuid[])
          and rebuilt.dirty
          and rebuilt.movement_id is not null
      ) touched
      $explain$,
      p_item_ids
    )
    loop
      v_replace_plan := v_replace_plan || v_line || e'\n';
    end loop;

    for v_resume in
      select
        resume.item_id,
        resume.checkpoint_id,
        resume.cut_occurred_at,
        resume.max_movement_id
      from ledger_scratch.replay_resume resume
      where resume.item_id = any (p_item_ids)
      order by resume.item_id
    loop
      if v_resume.checkpoint_id is not null then
        for v_line in execute pg_catalog.format(
          $explain$
          explain (analyze, buffers)
          with cut as materialized (
            select
              %1$L::uuid as item_id,
              %2$L::timestamptz as cut_at,
              %3$L::bigint as max_id
          ),
          cand_time as materialized (
            select sm.id, sm.reverses_movement_id, sm.movement_type, cut.item_id
            from cut
            join app.stock_movements sm
              on sm.item_id = cut.item_id
             and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
          ),
          cand_id as materialized (
            select sm.id, sm.reverses_movement_id, sm.movement_type, cut.item_id
            from cut
            join app.stock_movements sm
              on sm.item_id = cut.item_id
             and sm.id > cut.max_id
             and (sm.occurred_at + interval '0 seconds') <= cut.cut_at
          )
          select
            coalesce(
              (
                select pg_catalog.array_agg(distinct touched.movement_id)
                from (
                  select sm.id as movement_id
                  from cand_time sm
                  where sm.reverses_movement_id is not null
                  union all
                  select sm.id as movement_id
                  from cand_id sm
                  where sm.reverses_movement_id is not null
                  union all
                  select sm.id as movement_id
                  from cand_time sm
                  join app.stock_movements rev on rev.reverses_movement_id = sm.id
                  where rev.item_id = sm.item_id
                    and rev.reverses_movement_id is not null
                  union all
                  select sm.id as movement_id
                  from cand_id sm
                  join app.stock_movements rev on rev.reverses_movement_id = sm.id
                  where rev.item_id = sm.item_id
                    and rev.reverses_movement_id is not null
                ) touched
              ),
              '{}'::bigint[]
            ),
            coalesce(
              (
                select pg_catalog.array_agg(distinct cl.id)
                from (
                  select sm.id from cand_time sm where sm.movement_type = 'closed_period'::app.movement_type
                  union all
                  select sm.id from cand_id sm where sm.movement_type = 'closed_period'::app.movement_type
                ) cl
              ),
              '{}'::bigint[]
            )
          $explain$,
          v_resume.item_id,
          v_resume.cut_occurred_at,
          v_resume.max_movement_id
        )
        loop
          v_replace_plan := v_replace_plan || v_line || e'\n';
        end loop;

        with cut as materialized (
          select
            v_resume.item_id as item_id,
            v_resume.cut_occurred_at as cut_at,
            v_resume.max_movement_id as max_id
        ),
        cand_time as materialized (
          select sm.id, sm.movement_type
          from cut
          join app.stock_movements sm
            on sm.item_id = cut.item_id
           and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
        ),
        cand_id as materialized (
          select sm.id, sm.movement_type
          from cut
          join app.stock_movements sm
            on sm.item_id = cut.item_id
           and sm.id > cut.max_id
           and (sm.occurred_at + interval '0 seconds') <= cut.cut_at
        )
        select
          coalesce(pg_catalog.array_agg(distinct cl.id), '{}'::bigint[])
        into v_probe_closed_ids
        from (
          select sm.id from cand_time sm where sm.movement_type = 'closed_period'::app.movement_type
          union all
          select sm.id from cand_id sm where sm.movement_type = 'closed_period'::app.movement_type
        ) cl;

        if coalesce(pg_catalog.cardinality(v_probe_closed_ids), 0) > 0 then
          for v_line in execute pg_catalog.format(
            $explain$
            explain (analyze, buffers)
            select
              coalesce(pg_catalog.array_agg(distinct u.movement_id), '{}'::bigint[])
            from (
              select cps.unwinds_movement_id as movement_id
              from pg_catalog.unnest(%1$L::bigint[]) as cl (id)
              join app.closed_period_sources cps on cps.movement_id = cl.id
              where cps.unwinds_movement_id is not null
              union all
              select cl.id as movement_id
              from pg_catalog.unnest(%1$L::bigint[]) as cl (id)
              join app.closed_period_sources uw on uw.unwinds_movement_id = cl.id
              where uw.unwinds_movement_id is not null
            ) u
            $explain$,
            v_probe_closed_ids
          )
          loop
            v_replace_plan := v_replace_plan || v_line || e'\n';
          end loop;
        end if;
      else
        for v_line in execute pg_catalog.format(
          $explain$
          explain (analyze, buffers)
          select
            coalesce(pg_catalog.array_agg(distinct touched.movement_id), '{}'::bigint[])
          from (
            select sm.id as movement_id
            from app.stock_movements sm
            where sm.item_id = %1$L::uuid
              and sm.reverses_movement_id is not null
            union all
            select sm.reverses_movement_id as movement_id
            from app.stock_movements sm
            where sm.item_id = %1$L::uuid
              and sm.reverses_movement_id is not null
          ) touched
          $explain$,
          v_resume.item_id
        )
        loop
          v_replace_plan := v_replace_plan || v_line || e'\n';
        end loop;

        for v_line in execute pg_catalog.format(
          $explain$
          explain (analyze, buffers)
          with item_cl as materialized (
            select sm.id
            from app.stock_movements sm
            where sm.item_id = %1$L::uuid
              and sm.movement_type = 'closed_period'::app.movement_type
          )
          select
            coalesce(pg_catalog.array_agg(distinct cps.unwinds_movement_id), '{}'::bigint[])
          from item_cl cl
          join app.closed_period_sources cps on cps.movement_id = cl.id
          where cps.unwinds_movement_id is not null
          $explain$,
          v_resume.item_id
        )
        loop
          v_replace_plan := v_replace_plan || v_line || e'\n';
        end loop;
      end if;
    end loop;

    for v_line in execute pg_catalog.format(
      $explain$
      explain (analyze, buffers)
      delete from app.provisional_deficits deficit
      using pg_catalog.unnest(%L::bigint[]) as touch (movement_id)
      where deficit.movement_id = touch.movement_id
      $explain$,
      v_touch
    )
    loop
      v_replace_plan := v_replace_plan || v_line || e'\n';
    end loop;

    update app.replay_read_probe probe
    set
      replace_plan = v_replace_plan
    where
      probe.id = (
        select
          max(latest.id)
        from
          app.replay_read_probe latest
      );
  else
    delete from app.provisional_deficits deficit
    using pg_catalog.unnest(v_touch) as touch (movement_id)
    where
      deficit.movement_id = touch.movement_id;
  end if;

  insert into
    app.provisional_deficits (
      movement_id,
      item_id,
      qty_uncovered,
      provisional_unit_cost,
      value_uncovered
    )
  select
    d.movement_id,
    d.item_id,
    d.qty_uncovered,
    d.provisional_unit_cost,
    d.value_uncovered
  from
    ledger_scratch.recompute_def d
  where
    d.item_id = any (p_item_ids)
    and d.dirty;

  if coalesce(pg_catalog.cardinality(v_touch), 0) > 0 then
    with touched as materialized (
      select k.id as piece_id, k.movement_id
      from pg_catalog.unnest(v_touch) as t (movement_id)
      join lateral (
        select k.id, k.movement_id
        from app.accounting_piece_keys k
        where k.movement_id = t.movement_id
        limit 1
      ) k on true
      where not exists (
        select 1
        from app.provisional_deficits d
        where d.movement_id = k.movement_id
          and d.qty_uncovered > 0
      )
    )
    delete from app.open_deficit_queue q
    using touched t
    where q.piece_id = t.piece_id;
  end if;

  if exists (
    select 1
    from ledger_scratch.recompute_def d
    where d.item_id = any (p_item_ids)
      and d.dirty
      and d.qty_uncovered > 0
    limit 1
  ) then
    insert into app.open_deficit_queue (
      piece_id,
      item_id,
      occurred_at,
      ord_class,
      event_position,
      piece_position,
      tie_breaker,
      source_kind,
      source_id,
      qty_uncovered,
      value_uncovered,
      provisional_unit_cost
    )
    select
      k.id,
      k.item_id,
      k.occurred_at,
      k.ord_class,
      k.event_position,
      k.piece_position,
      k.tie_breaker,
      k.source_kind,
      k.source_id,
      d.qty_uncovered,
      d.value_uncovered,
      d.provisional_unit_cost
    from ledger_scratch.recompute_def d
    cross join lateral app.settlement_movement_piece (d.movement_id) k
    where d.item_id = any (p_item_ids)
      and d.dirty
      and d.qty_uncovered > 0
    on conflict (piece_id) do update set
      qty_uncovered = excluded.qty_uncovered,
      value_uncovered = excluded.value_uncovered,
      provisional_unit_cost = excluded.provisional_unit_cost
    where row(open_deficit_queue.qty_uncovered, open_deficit_queue.value_uncovered, open_deficit_queue.provisional_unit_cost)
      is distinct from row(excluded.qty_uncovered, excluded.value_uncovered, excluded.provisional_unit_cost);
  end if;

  if exists (
    select 1
    from ledger_scratch.recompute_effect fx
    where fx.item_id = any (p_item_ids)
      and fx.opened_deficit_qty is not null
    limit 1
  ) then
    with fx as materialized (
      select fx.movement_id, fx.opened_deficit_qty, fx.opened_deficit_value
      from ledger_scratch.recompute_effect fx
      where fx.item_id = any (p_item_ids)
        and fx.opened_deficit_qty is not null
    ),
    targets as materialized (
      select k.id as piece_id, fx.opened_deficit_qty, fx.opened_deficit_value
      from fx
      join lateral (
        select k.id
        from app.accounting_piece_keys k
        where k.movement_id = fx.movement_id
        limit 1
      ) k on true
    )
    update app.movement_value_heads h
    set
      opened_deficit_qty = t.opened_deficit_qty,
      opened_deficit_value = t.opened_deficit_value
    from targets t
    where h.piece_id = t.piece_id
      and (
        h.opened_deficit_qty is distinct from t.opened_deficit_qty
        or h.opened_deficit_value is distinct from t.opened_deficit_value
      );
  end if;

  update app.item_balances ib
  set
    on_hand_qty = b.on_hand_qty,
    on_hand_value = b.on_hand_value,
    avg_cost = b.avg_cost,
    has_uncovered_deficit = exists (
      select
        1
      from
        app.provisional_deficits pd
      where
        pd.item_id = ib.item_id
        and pd.qty_uncovered > 0
    ),
    last_occurred_at = greatest(
      ib.last_occurred_at,
      (
        select
          max(sm.occurred_at)
        from
          app.stock_movements sm
        where
          sm.item_id = ib.item_id
          and sm.movement_type <> 'cost_adjustment'
      ),
      app.replay_anchor_bound_at (ib.item_id, null, false) + interval '1 microsecond'
    )
  from
    ledger_scratch.recompute_bal b
  where
    ib.item_id = b.item_id
    and ib.item_id = any (p_item_ids);

  get diagnostics v_bal_updated = row_count;

  if pg_catalog.jsonb_array_length(p_pending) = 0
  and v_bal_updated < (
    select
      count(*)
    from
      ledger_scratch.recompute_bal b
    where
      b.item_id = any (p_item_ids)
  ) then
    insert into
      app.item_balances (
        item_id,
        on_hand_qty,
        on_hand_value,
        avg_cost,
        has_uncovered_deficit,
        last_occurred_at
      )
    select
      b.item_id,
      b.on_hand_qty,
      b.on_hand_value,
      b.avg_cost,
      exists (
        select
          1
        from
          app.provisional_deficits pd
        where
          pd.item_id = b.item_id
          and pd.qty_uncovered > 0
      ),
      greatest(
        (
          select
            max(sm.occurred_at)
          from
            app.stock_movements sm
          where
            sm.item_id = b.item_id
            and sm.movement_type <> 'cost_adjustment'
        ),
        app.replay_anchor_bound_at (b.item_id, null, false) + interval '1 microsecond'
      )
    from
      ledger_scratch.recompute_bal b
    where
      b.item_id = any (p_item_ids)
      and not exists (
        select
          1
        from
          app.item_balances existing
        where
          existing.item_id = b.item_id
      )
    on conflict (item_id) do nothing;
  end if;

  -- Production posting runs enforce O(run) balance conservation via
  -- finish_accounting_posting (starting_balances + run deltas == item_balances).
  -- Only standalone replay_execute calls without an enclosing posting run
  -- execute the bounded reversal / suffix conservation check here.
  if not v_has_parent_run then
    for r in
      select
        ib.item_id,
        ib.on_hand_qty,
        ib.on_hand_value
      from
        app.item_balances ib
      where
        ib.item_id = any (p_item_ids)
    loop
      select
        resume.*
      into v_resume
      from
        ledger_scratch.replay_resume resume
      where
        resume.item_id = r.item_id;

      if found
      and v_resume.checkpoint_id is not null then
        -- The cut's max id ignores cost adjustments posted in that same walk.
        -- Those are already in the checkpoint totals. A later adjustment is
        -- posted after the first movement that itself sits past the cut.
        -- Materializing the single checkpoint cut row drives parameterized
        -- nested-loop index scans per item without planning probes on
        -- stock_movements_pkey or session planner settings.
        if exists (
          with cut as materialized (
            select
              r.item_id as item_id,
              v_resume.cut_occurred_at as cut_at,
              v_resume.max_movement_id as max_id
          )
          select
            1
          from
            (
              select
                rev.id,
                rev.reverses_movement_id,
                rev.quantity,
                rev.total_cost
              from
                cut
                join app.stock_movements rev
                  on rev.item_id = cut.item_id
                 and (rev.occurred_at, rev.id) > (cut.cut_at, 9223372036854775807::bigint)
                 and rev.reverses_movement_id is not null
              union all
              select
                rev.id,
                rev.reverses_movement_id,
                rev.quantity,
                rev.total_cost
              from
                cut
                join app.stock_movements rev
                  on rev.item_id = cut.item_id
                 and rev.id > cut.max_id
                 and (rev.occurred_at + interval '0 seconds') <= cut.cut_at
                 and rev.reverses_movement_id is not null
              union all
              select
                rev.id,
                rev.reverses_movement_id,
                rev.quantity,
                rev.total_cost
              from
                cut
                join app.stock_movements ca
                  on ca.item_id = cut.item_id
                 and ca.id > cut.max_id
                 and ca.movement_type = 'cost_adjustment'::app.movement_type
                 and ca.adjusts_movement_id is not null
                cross join lateral (
                  select
                    r1.id,
                    r1.reverses_movement_id,
                    r1.quantity,
                    r1.total_cost
                  from
                    app.stock_movements r1
                  where
                    r1.id = ca.adjusts_movement_id
                    and r1.reverses_movement_id is not null
                  union all
                  select
                    r2.id,
                    r2.reverses_movement_id,
                    r2.quantity,
                    r2.total_cost
                  from
                    app.stock_movements r2
                  where
                    r2.reverses_movement_id = ca.adjusts_movement_id
                    and r2.reverses_movement_id is not null
                ) rev
            ) rev
            join app.stock_movements target on target.id = rev.reverses_movement_id
          where
            target.quantity + rev.quantity <> 0
            or target.total_cost + rev.total_cost + coalesce(
              (
                select
                  sum(ca.total_cost)
                from
                  app.stock_movements ca
                where
                  ca.movement_type = 'cost_adjustment'
                  and ca.adjusts_movement_id is not null
                  and ca.adjusts_movement_id in (target.id, rev.id)
              ),
              0
            ) <> 0
        ) then
          perform app.raise_recompute_failure ('critical');
        end if;

        with cut as materialized (
          select r.item_id as item_id, v_resume.max_movement_id as max_id
        )
        select
          min(sm.id)
        into v_suffix_bound
        from
          cut
          join app.stock_movements sm
            on sm.item_id = cut.item_id
           and sm.id > cut.max_id
           and sm.movement_type <> 'cost_adjustment'::app.movement_type;

        with cut as materialized (
          select
            r.item_id as item_id,
            v_resume.cut_occurred_at as cut_at,
            v_resume.max_movement_id as max_id,
            v_suffix_bound as suffix_bound
        )
        select
          coalesce(sum(suffix.quantity), 0),
          coalesce(sum(suffix.total_cost), 0)
        into
          v_suffix_qty,
          v_suffix_value
        from
          (
            select
              sm.quantity,
              sm.total_cost
            from
              cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            union all
            select
              sm.quantity,
              sm.total_cost
            from
              cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and sm.id > cut.max_id
               and (sm.occurred_at + interval '0 seconds') <= cut.cut_at
               and sm.movement_type <> 'cost_adjustment'::app.movement_type
            union all
            select
              sm.quantity,
              sm.total_cost
            from
              cut
              join app.stock_movements sm
                on sm.item_id = cut.item_id
               and sm.movement_type = 'cost_adjustment'::app.movement_type
               and cut.suffix_bound is not null
               and sm.id > cut.suffix_bound
          ) suffix;

        if r.on_hand_qty is distinct from v_resume.on_hand_qty + v_suffix_qty
        or r.on_hand_value is distinct from v_resume.on_hand_value + v_suffix_value then
          perform app.raise_recompute_failure ('critical');
        end if;

        if v_probe_enabled then
          for v_line in execute pg_catalog.format(
            $explain$
            explain (analyze, buffers)
            with cut as materialized (
              select
                %1$L::uuid as item_id,
                %2$L::timestamptz as cut_at,
                %3$L::bigint as max_id,
                %4$L::bigint as suffix_bound
            )
            select
              coalesce(sum(suffix.quantity), 0),
              coalesce(sum(suffix.total_cost), 0)
            from
              (
                select
                  sm.quantity,
                  sm.total_cost
                from
                  cut
                  join app.stock_movements sm
                    on sm.item_id = cut.item_id
                   and (sm.occurred_at, sm.id) > (cut.cut_at, 9223372036854775807::bigint)
                   and sm.movement_type <> 'cost_adjustment'::app.movement_type
                union all
                select
                  sm.quantity,
                  sm.total_cost
                from
                  cut
                  join app.stock_movements sm
                    on sm.item_id = cut.item_id
                   and sm.id > cut.max_id
                   and (sm.occurred_at + interval '0 seconds') <= cut.cut_at
                   and sm.movement_type <> 'cost_adjustment'::app.movement_type
                union all
                select
                  sm.quantity,
                  sm.total_cost
                from
                  cut
                  join app.stock_movements sm
                    on sm.item_id = cut.item_id
                   and sm.movement_type = 'cost_adjustment'::app.movement_type
                   and cut.suffix_bound is not null
                   and sm.id > cut.suffix_bound
              ) suffix
            $explain$,
            r.item_id,
            v_resume.cut_occurred_at,
            v_resume.max_movement_id,
            v_suffix_bound
          )
          loop
            v_balance_plan := v_balance_plan || v_line || e'\n';
          end loop;
        end if;
      else
        select coalesce(sum(sm.quantity), 0), coalesce(sum(sm.total_cost), 0)
        into v_suffix_qty, v_suffix_value
        from app.stock_movements sm
        where sm.item_id = r.item_id;

        if r.on_hand_qty is distinct from v_suffix_qty
        or r.on_hand_value is distinct from v_suffix_value then
          perform app.raise_recompute_failure ('critical');
        end if;

        if exists (
          select
            1
          from
            app.stock_movements rev
            join app.stock_movements target on target.id = rev.reverses_movement_id
          where
            rev.item_id = r.item_id
            and rev.reverses_movement_id is not null
            and (
              target.quantity + rev.quantity <> 0
              or target.total_cost + rev.total_cost + coalesce(
                (
                  select
                    sum(ca.total_cost)
                  from
                    app.stock_movements ca
                  where
                    ca.movement_type = 'cost_adjustment'
                    and ca.adjusts_movement_id is not null
                    and ca.adjusts_movement_id in (target.id, rev.id)
                ),
                0
              ) <> 0
            )
        ) then
          perform app.raise_recompute_failure ('critical');
        end if;
      end if;
    end loop;
  end if;

  if v_balance_plan <> '' then
    update app.replay_read_probe probe
    set
      balance_plan = v_balance_plan,
      balance_buffers = app.replay_plan_shared_buffers (v_balance_plan)
    where
      probe.id = (
        select
          max(latest.id)
        from
          app.replay_read_probe latest
      );
  end if;

  v_inv_run_id := (app.current_accounting_posting ()).id;
  if v_inv_run_id is not null then
    for v_inv_rec in
      select
        sm.item_id,
        min(sm.occurred_at) as min_at
      from app.stock_movements sm
      where sm.accounting_run_id = v_inv_run_id
        and sm.accounting_run_id is not null
        and sm.movement_type <> 'cost_adjustment'::app.movement_type
      group by sm.item_id
      order by sm.item_id
    loop
      perform app.invalidate_checkpoints_from (v_inv_rec.item_id, v_inv_rec.min_at, 'movement');
    end loop;
  end if;

  perform app.replay_publish_checkpoints (p_item_ids);
  perform app.finish_accounting_posting(v_posting_token);

  if v_probe_enabled then
    perform app.replay_note_probe_ms ();
  end if;

  -- Reclaim large scratch heaps at the end of a write walk so the next short
  -- resumed walk does not pay to clean up a prior full walk. Keep recompute_row
  -- intact when a user trigger is inspecting it. Use NOWAIT so an active
  -- autovacuum worker never trips run_accounting_work's 250ms lock_timeout.
  if pg_catalog.pg_relation_size('ledger_scratch.recompute_row'::regclass) > 32768
  and not exists (
    select
      1
    from
      pg_catalog.pg_trigger trg
    where
      trg.tgrelid = 'ledger_scratch.recompute_row'::regclass
      and not trg.tgisinternal
  ) then
    begin
      lock table ledger_scratch.recompute_row in access exclusive mode nowait;
      truncate ledger_scratch.recompute_row;
    exception
      when lock_not_available then
        null;
    end;
  end if;

  if pg_catalog.pg_relation_size('ledger_scratch.recompute_def'::regclass) > 32768
  or pg_catalog.pg_relation_size('ledger_scratch.recompute_effect'::regclass) > 32768
  or pg_catalog.pg_relation_size('ledger_scratch.recompute_override'::regclass) > 32768
  or pg_catalog.pg_relation_size('ledger_scratch.recompute_anchor'::regclass) > 32768 then
    begin
      lock table
        ledger_scratch.recompute_def,
        ledger_scratch.recompute_effect,
        ledger_scratch.recompute_override,
        ledger_scratch.recompute_anchor
        in access exclusive mode nowait;
      truncate ledger_scratch.recompute_def,
      ledger_scratch.recompute_effect,
      ledger_scratch.recompute_override,
      ledger_scratch.recompute_anchor;
    exception
      when lock_not_available then
        null;
    end;
  end if;
exception
  when numeric_value_out_of_range then
    perform app.raise_recompute_failure ('critical');
end;
$$;

create or replace function app.replay_inflow (
  p_movement_id bigint,
  p_item_id uuid,
  p_type app.movement_type,
  p_occurred_at timestamptz,
  p_in_qty numeric,
  p_unit_cost numeric,
  p_total_cost numeric,
  p_is_pending boolean,
  p_line_key integer,
  p_shift_id text,
  p_source_type text,
  p_source_id text,
  p_note text
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_pre_qty numeric(20, 6);
  v_pre_value numeric(14, 2);
  v_pre_avg numeric(20, 6);
  v_known boolean;
  v_unit numeric(20, 6);
  v_total numeric(14, 2);
  v_delta numeric(14, 2);
  v_remaining_qty numeric(20, 6);
  v_remaining_value numeric(14, 2);
  v_covered_qty numeric(20, 6);
  v_covered_inflow numeric(14, 2);
  v_covered_prov numeric(14, 2);
  v_adj numeric(14, 2);
  v_prior_pos numeric(20, 6);
  v_value_after numeric(14, 2);
  v_new_avg numeric(20, 6);
  r_def record;
  v_own bigint;
  v_own_kind text;
  v_own_source text;
  v_dep_op_id bigint;
  v_inflow_event_pos bigint;
  v_inflow_pk_id bigint;
  v_diff_row record;
  v_certified_inflow bigint;
  v_certified record;
  v_closed_receipt boolean := false;
  v_window timestamptz;
begin
  if p_movement_id > 0 and not p_is_pending then
    select sm.dependent_operation_id
    into v_dep_op_id
    from app.stock_movements sm
    where sm.id = p_movement_id;
  end if;

  if p_type = 'closed_period'::app.movement_type then
    declare
      v_kind app.movement_type;
    begin
      select
        (
          case coalesce(sm.closed_economic_kind, 'purchase')
            when 'count' then 'count_adjustment'
            else coalesce(sm.closed_economic_kind, 'purchase')
          end
        )::app.movement_type
      into v_kind
      from
        app.stock_movements sm
      where
        sm.id = p_movement_id;

      if found
      and v_kind is not null then
        p_type := v_kind;
        v_closed_receipt := true;
      end if;
    end;
  end if;

  select
    b.on_hand_qty,
    b.on_hand_value,
    b.avg_cost,
    b.cost_known
  into
    v_pre_qty,
    v_pre_value,
    v_pre_avg,
    v_known
  from
    ledger_scratch.recompute_bal b
  where
    b.item_id = p_item_id;

  v_known := coalesce(v_known, false);

  -- A closed surplus is a valued receipt at its stored total. Mapping
  -- 'count' onto count_adjustment only avoids the enum cast; repricing at
  -- replay average would drop a stored +20 to 0 when live average is 0.
  if p_type = 'count_adjustment'
  and not v_closed_receipt then
    v_unit := app.assert_recompute_range (v_pre_avg, 6, false);
    v_total := app.assert_recompute_range (pg_catalog.round(p_in_qty * v_unit, 2), 2, false);
  else
    v_unit := app.assert_recompute_range (p_unit_cost, 6, false);
    v_total := app.assert_recompute_range (p_total_cost, 2, false);
  end if;

  -- A closed receipt with explicit settlements carries its certified amount
  -- and allocations in an ordinary full walk. Activation's historical
  -- publication continues through its existing worker route until round 8e.
  if not p_is_pending and p_movement_id > 0
  and app.replay_keeps_certified_piece(p_item_id, p_occurred_at) then
    select k.id, h.base_total, h.base_unit_cost
    into v_certified
    from app.accounting_piece_keys k
    join app.movement_value_heads h on h.piece_id = k.id
    where k.movement_id = p_movement_id and exists (
      select 1 from app.deficit_settlements pair
      where pair.inflow_piece_id = k.id and pair.settled_qty > 0
    );

    if found then
      v_certified_inflow := v_certified.id;
      if v_dep_op_id is null then
        v_total := v_certified.base_total;
        v_unit := v_certified.base_unit_cost;
      end if;
    end if;
  end if;

  v_delta := v_total;
  v_remaining_qty := p_in_qty;
  v_remaining_value := v_total;

  if v_certified_inflow is not null then
    for v_certified in
      select pair.settlement_kind, pair.settled_qty, pair.provisional_value, pair.inflow_value,
        coalesce(d.movement_id, -a.anchor_ord) as deficit_movement_id
      from app.deficit_settlements pair
      join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
      left join ledger_scratch.recompute_anchor a on a.count_id = d.count_id and a.line_no = d.count_line_no
      where pair.inflow_piece_id = v_certified_inflow and pair.settled_qty > 0
      order by d.occurred_at, d.ord_class, d.event_position, d.piece_position, d.tie_breaker
    loop
      update ledger_scratch.recompute_def d set
        qty_uncovered = d.qty_uncovered - v_certified.settled_qty,
        value_uncovered = d.value_uncovered - v_certified.provisional_value,
        dirty = true
      where d.movement_id = v_certified.deficit_movement_id
        and d.qty_uncovered >= v_certified.settled_qty
        and d.value_uncovered >= v_certified.provisional_value;

      if not found then
        perform app.raise_recompute_failure('critical');
      end if;

      v_adj := case when v_certified.settlement_kind = 'fifo'
        then v_certified.provisional_value - v_certified.inflow_value else 0 end;
      v_remaining_qty := v_remaining_qty - v_certified.settled_qty;
      v_remaining_value := v_remaining_value - v_certified.inflow_value;
      v_delta := app.assert_recompute_range(v_delta + v_adj, 2, true);

      insert into ledger_scratch.recompute_cover_pair (
        deficit_movement_id, inflow_movement_id, settlement_kind, covered_qty, value_adj,
        provisional_value, inflow_value
      ) values (
        v_certified.deficit_movement_id, p_movement_id, v_certified.settlement_kind,
        v_certified.settled_qty, v_adj, v_certified.provisional_value, v_certified.inflow_value
      );
    end loop;
  else
    -- Q6. A return cancels every outstanding deficit of the returned source
    -- before FIFO, keyed by stable (source_kind, source_id) with zero
    -- cover-time waste-chain walks. Only the remaining quantity enters FIFO.
    if v_dep_op_id is not null then
      select h.source_kind, h.source_id
      into v_own_kind, v_own_source
      from app.dependent_operation_heads h
      where h.id = v_dep_op_id
        and h.operation_kind = 'return';
    end if;

    if v_own_kind is null and p_movement_id > 0 then
      select
        src.source_id::bigint
      into v_own
      from
        app.closed_period_sources src
      where
        src.movement_id = p_movement_id
        and src.source_kind = 'return'
        and src.source_id ~ '^[0-9]+$';

      if v_own is not null then
        select e.source_kind, e.source_id
        into v_own_kind, v_own_source
        from app.accounting_piece_keys k
        cross join lateral app.piece_effective_source (k.source_kind, k.source_id, k.movement_id) e
        where k.movement_id = v_own;

        if v_own_kind is null then
          select 'order', l.order_id
          into v_own_kind, v_own_source
          from app.order_cost_movement_links l
          where l.movement_id = v_own
          limit 1;
        end if;
      end if;
    end if;

    if (v_own_kind is not null or v_own is not null)
    and v_remaining_qty > 0 then
      for r_def in
        select
          d.movement_id,
          d.qty_uncovered,
          d.value_uncovered,
          d.provisional_unit_cost,
          d.occurred_at
        from
          ledger_scratch.recompute_def d
          left join app.accounting_piece_keys dk on dk.movement_id = d.movement_id
          left join lateral app.piece_effective_source (dk.source_kind, dk.source_id, d.movement_id) de on dk.id is not null
        where
          d.item_id = p_item_id
          and d.qty_uncovered > 0
          and (
            (
              v_own_kind is not null
              and de.source_kind = v_own_kind
              and de.source_id = v_own_source
            )
            or (
              v_own_kind = 'order'
              and exists (
                select 1
                from app.order_cost_movement_links l
                where l.movement_id = d.movement_id
                  and l.order_id = v_own_source
              )
            )
            or (
              v_own is not null
              and d.movement_id = v_own
            )
          )
        order by
          d.occurred_at asc,
          d.ord_class asc,
          d.event_position asc,
          d.piece_position asc,
          d.movement_id asc
      loop
        exit when v_remaining_qty <= 0;

        select s.quantity, s.provisional_value, s.inflow_value
        into strict v_covered_qty, v_covered_prov, v_covered_inflow
        from app.settlement_slice(v_remaining_qty, v_remaining_value,
          r_def.qty_uncovered, r_def.value_uncovered) s;

        v_covered_inflow := app.assert_recompute_range (v_covered_inflow, 2, true);
        v_covered_prov := app.assert_recompute_range (v_covered_prov, 2, true);

        update ledger_scratch.recompute_def
        set
          qty_uncovered = qty_uncovered - v_covered_qty,
          value_uncovered = value_uncovered - v_covered_prov,
          dirty = true
        where
          movement_id = r_def.movement_id;

        if not p_is_pending and p_movement_id > 0 and r_def.movement_id > 0 then
          insert into ledger_scratch.recompute_cover_pair
            (deficit_movement_id, inflow_movement_id, settlement_kind, covered_qty, value_adj, provisional_value, inflow_value)
          values (r_def.movement_id, p_movement_id, 'own_source',
            v_covered_qty, 0, v_covered_prov, v_covered_inflow);
        end if;

        v_remaining_qty := v_remaining_qty - v_covered_qty;
        v_remaining_value := v_remaining_value - v_covered_inflow;
      end loop;
    end if;

    -- Indexed FIFO settlement via recompute_def_open_fifo_idx (LIMIT 1 per slice)
    -- so covering against 20,000+ open deficits touches only the head rows.
    loop
      exit when v_remaining_qty <= 0;

      select
        d.movement_id,
        d.qty_uncovered,
        d.value_uncovered,
        d.provisional_unit_cost,
        d.occurred_at
      into r_def
      from
        ledger_scratch.recompute_def d
      where
        d.item_id = p_item_id
        and d.qty_uncovered > 0
      order by
        d.occurred_at asc,
        d.ord_class asc,
        d.event_position asc,
        d.piece_position asc,
        d.movement_id asc
      limit 1;

      exit when not found;

      select s.quantity, s.provisional_value, s.inflow_value
      into strict v_covered_qty, v_covered_prov, v_covered_inflow
      from app.settlement_slice(v_remaining_qty, v_remaining_value,
        r_def.qty_uncovered, r_def.value_uncovered) s;

      exit when v_covered_qty <= 0;

      v_covered_inflow := app.assert_recompute_range (v_covered_inflow, 2, true);
      v_covered_prov := app.assert_recompute_range (v_covered_prov, 2, true);
      v_adj := app.assert_recompute_range (-(v_covered_inflow - v_covered_prov), 2, true);

      update ledger_scratch.recompute_def
      set
        qty_uncovered = qty_uncovered - v_covered_qty,
        value_uncovered = value_uncovered - v_covered_prov,
        dirty = true
      where
        movement_id = r_def.movement_id;

      if not p_is_pending
      and (r_def.movement_id > 0 or exists (
        select 1 from ledger_scratch.recompute_anchor a
        join app.accounting_piece_keys k on k.count_id = a.count_id and k.count_line_no = a.line_no
        where a.anchor_ord = -r_def.movement_id
      ))
      and (p_movement_id > 0 or exists (
        select 1 from ledger_scratch.recompute_anchor a
        join app.accounting_piece_keys k on k.count_id = a.count_id and k.count_line_no = a.line_no
        where a.anchor_ord = -p_movement_id
      ))
      and app.settlement_replay_has_exact_identity(r_def.movement_id, p_movement_id) then
        insert into ledger_scratch.recompute_cover_pair
          (deficit_movement_id, inflow_movement_id, settlement_kind, covered_qty, value_adj, provisional_value, inflow_value)
        values (r_def.movement_id, p_movement_id, 'fifo',
          v_covered_qty, v_adj, v_covered_prov, v_covered_inflow);
      elsif r_def.occurred_at < coalesce(v_window, app.restatement_window_start ()) then
        v_window := coalesce(v_window, app.restatement_window_start ());
        insert into
          ledger_scratch.recompute_cover_pair (
            inflow_movement_id,
            deficit_movement_id,
            covered_qty,
            value_adj
          )
        values
          (
            p_movement_id,
            r_def.movement_id,
            v_covered_qty,
            v_adj
          )
        on conflict (inflow_movement_id, deficit_movement_id) do update
        set
          covered_qty = ledger_scratch.recompute_cover_pair.covered_qty + excluded.covered_qty,
          value_adj = ledger_scratch.recompute_cover_pair.value_adj + excluded.value_adj;

        -- The carrier holds the new cover. Covers already in the frozen prefix
        -- stay on the deficit, the same way an in-window resume seeds them, so
        -- this write does not reverse a legitimate earlier adjustment.
        insert into
          ledger_scratch.recompute_effect (
            movement_id,
            item_id,
            movement_type,
            base_total,
            unit_cost,
            cover_total
          )
        select
          sm.id,
          sm.item_id,
          sm.movement_type,
          sm.total_cost + coalesce(
            (
              select
                sum(adjustment.total_cost)
              from
                app.stock_movements adjustment
              where
                adjustment.adjusts_movement_id = sm.id
                and adjustment.movement_type = 'cost_adjustment'::app.movement_type
                and adjustment.settlement_event_id is null
                and coalesce(adjustment.source_type, '') <> 'recompute_cover'
                and adjustment.posting_bucket is not null
            ),
            0
          ),
          coalesce(sm.unit_cost, 0),
          coalesce(
            (
              select
                sum(adjustment.total_cost)
              from
                app.stock_movements adjustment
              where
                adjustment.adjusts_movement_id = sm.id
                and adjustment.movement_type = 'cost_adjustment'::app.movement_type
                and adjustment.settlement_event_id is null
                and (
                  adjustment.source_type = 'recompute_cover'
                  or adjustment.posting_bucket is null
                )
            ),
            0
          )
        from
          app.stock_movements sm
        where
          sm.id = r_def.movement_id
          and not exists (
            select
              1
            from
              ledger_scratch.recompute_effect existing
            where
              existing.movement_id = sm.id
          );

        -- replay_outflow seeds cover_total at 0, and a full walk already has
        -- that row, so the insert above does not run. Preserve prior legacy cover CAs.
        update ledger_scratch.recompute_effect effect
        set
          cover_total = coalesce(
            (
              select
                sum(adjustment.total_cost)
              from
                app.stock_movements adjustment
              where
                adjustment.adjusts_movement_id = effect.movement_id
                and adjustment.movement_type = 'cost_adjustment'::app.movement_type
                and adjustment.settlement_event_id is null
                and (
                  adjustment.source_type = 'recompute_cover'
                  or adjustment.posting_bucket is null
                )
            ),
            0
          )
        where
          effect.movement_id = r_def.movement_id;
      else
        -- A resume does not re-walk the deficit, so its effect row is absent.
        -- Separate existing base CAs from legacy cover CAs so this walk adds only the new cover.
        insert into
          ledger_scratch.recompute_effect (
            movement_id,
            item_id,
            movement_type,
            base_total,
            unit_cost,
            cover_total
          )
        select
          sm.id,
          sm.item_id,
          sm.movement_type,
          sm.total_cost + coalesce(
            (
              select
                sum(adjustment.total_cost)
              from
                app.stock_movements adjustment
              where
                adjustment.adjusts_movement_id = sm.id
                and adjustment.movement_type = 'cost_adjustment'::app.movement_type
                and adjustment.settlement_event_id is null
                and coalesce(adjustment.source_type, '') <> 'recompute_cover'
                and adjustment.posting_bucket is not null
            ),
            0
          ),
          coalesce(sm.unit_cost, 0),
          coalesce(
            (
              select
                sum(adjustment.total_cost)
              from
                app.stock_movements adjustment
              where
                adjustment.adjusts_movement_id = sm.id
                and adjustment.movement_type = 'cost_adjustment'::app.movement_type
                and adjustment.settlement_event_id is null
                and (
                  adjustment.source_type = 'recompute_cover'
                  or adjustment.posting_bucket is null
                )
            ),
            0
          )
        from
          app.stock_movements sm
        where
          sm.id = r_def.movement_id
          and not exists (
            select
              1
            from
              ledger_scratch.recompute_effect existing
            where
              existing.movement_id = sm.id
          );

        update ledger_scratch.recompute_effect
        set
          cover_total = app.assert_recompute_range (cover_total + v_adj, 2, true)
        where
          movement_id = r_def.movement_id;
      end if;

      v_remaining_qty := v_remaining_qty - v_covered_qty;
      v_remaining_value := v_remaining_value - v_covered_inflow;
      v_delta := app.assert_recompute_range (v_delta + v_adj, 2, true);

      if p_is_pending and r_def.movement_id > 0 and v_adj <> 0 then
        declare
          v_pend_d app.accounting_piece_keys;
          v_pend_eff record;
          v_pend_cls record;
        begin
          select k.* into v_pend_d
          from app.accounting_piece_keys k
          where k.movement_id = r_def.movement_id;

          if found then
            select e.source_kind, e.source_id into strict v_pend_eff
            from app.piece_effective_source (v_pend_d.source_kind, v_pend_d.source_id, v_pend_d.movement_id) e;

            if v_pend_eff.source_kind in ('order', 'waste') then
              select coalesce(q.event_position, p_movement_id)
              into v_inflow_event_pos
              from ledger_scratch.recompute_row q
              where q.movement_id = p_movement_id;

              select c.bucket, c.waste_reason, c.report_class
              into v_pend_cls
              from app.resolve_source_class (
                v_pend_eff.source_kind, v_pend_eff.source_id, v_pend_d.item_id,
                p_occurred_at, coalesce(v_inflow_event_pos, p_movement_id),
                v_pend_d.initial_bucket, v_pend_d.initial_waste_reason, v_pend_d.initial_report_class
              ) c;

              perform app.add_recompute_source_diff (
                v_pend_eff.source_kind, v_pend_eff.source_id, v_pend_d.item_id,
                v_pend_cls.bucket, v_pend_cls.waste_reason, v_pend_cls.report_class,
                -v_adj
              );
            end if;
          end if;
        end;
      end if;
    end loop;

  end if;

  -- Feed pair-effect variance at I's economic key into the scratch diff map.
  if not p_is_pending then
    if p_movement_id > 0 then
      select k.id into v_inflow_pk_id
      from app.accounting_piece_keys k
      where k.movement_id = p_movement_id;

      select coalesce(q.event_position, p_movement_id)
      into v_inflow_event_pos
      from ledger_scratch.recompute_row q
      where q.movement_id = p_movement_id;
    else
      select k.id into v_inflow_pk_id
      from ledger_scratch.recompute_anchor a
      join app.accounting_piece_keys k on k.count_id = a.count_id and k.count_line_no = a.line_no
      where a.anchor_ord = -p_movement_id;
      v_inflow_event_pos := 0;
    end if;

    if v_inflow_pk_id is not null then
      for v_diff_row in
        select
          de.source_kind,
          de.source_id,
          d.item_id,
          pair.required_bucket as bucket,
          pair.required_waste_reason as waste_reason,
          pair.required_report_class as report_class,
          pair.inflow_value - pair.provisional_value as old_rec
        from app.deficit_settlements pair
        join app.accounting_piece_keys d on d.id = pair.deficit_piece_id
        cross join lateral app.piece_effective_source (d.source_kind, d.source_id, d.movement_id) de
        where pair.inflow_piece_id = v_inflow_pk_id
          and pair.settlement_kind = 'fifo'
          and pair.settled_qty > 0
          and de.source_kind in ('order', 'waste')
      loop
        perform app.add_recompute_source_diff (
          v_diff_row.source_kind, v_diff_row.source_id, v_diff_row.item_id,
          v_diff_row.bucket, v_diff_row.waste_reason, v_diff_row.report_class,
          -v_diff_row.old_rec
        );
      end loop;
    end if;

    for v_diff_row in
      select
        de.source_kind,
        de.source_id,
        d.item_id,
        cls.bucket,
        cls.waste_reason,
        cls.report_class,
        cp.inflow_value - cp.provisional_value as new_rec
      from ledger_scratch.recompute_cover_pair cp
      join app.accounting_piece_keys d on d.movement_id = cp.deficit_movement_id
      cross join lateral app.piece_effective_source (d.source_kind, d.source_id, d.movement_id) de
      cross join lateral app.resolve_source_class (
        de.source_kind, de.source_id, d.item_id,
        p_occurred_at, coalesce(v_inflow_event_pos, p_movement_id),
        d.initial_bucket, d.initial_waste_reason, d.initial_report_class
      ) cls
      where cp.inflow_movement_id = p_movement_id
        and cp.settlement_kind = 'fifo'
        and cp.deficit_movement_id > 0
        and de.source_kind in ('order', 'waste')
    loop
      perform app.add_recompute_source_diff (
        v_diff_row.source_kind, v_diff_row.source_id, v_diff_row.item_id,
        v_diff_row.bucket, v_diff_row.waste_reason, v_diff_row.report_class,
        v_diff_row.new_rec
      );
    end loop;
  end if;

  v_prior_pos := greatest(v_pre_qty, 0::numeric);
  v_value_after := case
    when v_pre_qty > 0 then greatest(v_pre_value, 0::numeric)
    else 0::numeric
  end;

  if v_prior_pos + v_remaining_qty > 0 then
    v_new_avg := pg_catalog.round(
      (v_value_after + v_remaining_value) / (v_prior_pos + v_remaining_qty),
      6
    );
  elsif p_type in ('purchase', 'sort_in')
  or (
    p_type = 'opening'
    and v_unit > 0
  ) then
    v_new_avg := v_unit;
  else
    v_new_avg := v_pre_avg;
  end if;

  v_new_avg := app.assert_recompute_range (v_new_avg, 6, false);

  if p_type in ('purchase', 'sort_in', 'opening') then
    v_known := true;
  end if;

  if p_is_pending then
    insert into
      ledger_scratch.recompute_piece (
        line_key,
        piece_no,
        item_id,
        movement_type,
        occurred_at,
        quantity,
        unit_cost,
        total_cost,
        is_provisional,
        shift_id,
        source_type,
        source_id,
        note
      )
    values
      (
        p_line_key,
        1,
        p_item_id,
        p_type,
        p_occurred_at,
        p_in_qty,
        v_unit,
        v_total,
        false,
        p_shift_id,
        p_source_type,
        p_source_id,
        p_note
      );
  else
    insert into
      ledger_scratch.recompute_effect (
        movement_id,
        item_id,
        movement_type,
        base_total,
        unit_cost,
        cover_total
      )
    values
      (
        p_movement_id,
        p_item_id,
        p_type,
        v_total,
        v_unit,
        0
      );
  end if;

  update ledger_scratch.recompute_bal
  set
    on_hand_qty = on_hand_qty + p_in_qty,
    on_hand_value = app.assert_recompute_range (v_pre_value + v_delta, 2, true),
    avg_cost = v_new_avg,
    cost_known = v_known
  where
    item_id = p_item_id;

  perform app.replay_touch_deficit_flag (p_item_id);
end;
$$;

create function app.closed_sort_state (p_item_id uuid, p_at timestamptz) returns table (
  on_hand_qty numeric,
  on_hand_value numeric,
  has_uncovered_deficit boolean
) language plpgsql volatile security definer
set
  search_path = '' as $$
declare
  v_live app.item_balances;
  v_items uuid[];
  v_prev_before text;
begin
  v_items := app.recompute_item_set (array[p_item_id]);
  perform app.prepare_balance_locks (v_items);

  select balance.*
  into v_live
  from app.item_balances balance
  where balance.item_id = p_item_id;

  -- A newly posted sort follows the existing class-0 events at its instant
  -- and precedes the class-1 economic anchors, even for a zero-delta count.
  if (v_live.last_occurred_at is null or v_live.last_occurred_at <= p_at)
  and not exists (
    select 1
    from app.stock_count_anchors anchor
    where anchor.item_id = p_item_id
      and anchor.economic
      and anchor.counted_at >= p_at
  ) then
    return query select v_live.on_hand_qty, v_live.on_hand_value, v_live.has_uncovered_deficit;
    return;
  end if;

  v_prev_before := coalesce(pg_catalog.current_setting('app.replay_before_sort_at', true), '');
  perform pg_catalog.set_config('app.replay_before_sort_at', p_at::text, true);

  begin
    perform app.replay_execute (v_items, '[]'::jsonb, null, false);
  exception
    when others then
      perform pg_catalog.set_config('app.replay_before_sort_at', v_prev_before, true);
      raise;
  end;

  perform pg_catalog.set_config('app.replay_before_sort_at', v_prev_before, true);

  return query
  select balance.on_hand_qty, balance.on_hand_value, balance.has_uncovered_deficit
  from ledger_scratch.recompute_bal balance
  where balance.item_id = p_item_id;
end;
$$;

comment on function app.closed_sort_state (uuid, timestamptz) is 'Locked mixed stock just before an appended sort at t_change. Use the live state when it is at that key, or stop a certified replay before same-instant anchors and later events.';

revoke all on function app.closed_sort_state (uuid, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.closed_unit_cost (p_item_id uuid) returns numeric language sql stable security definer
set
  search_path = '' as $$
  select
    coalesce(
      (
        select
          balance.avg_cost
        from
          app.item_balances balance
        where
          balance.item_id = p_item_id
          and balance.avg_cost > 0
      ),
      (
        select
          seed.unit_cost
        from
          app.item_provisional_seeds seed
        where
          seed.item_id = p_item_id
      ),
      (
        select
          price.unit_cost
        from
          app.item_opening_prices price
        where
          price.item_id = p_item_id
          and price.superseded_change_id is null
      )
    );
$$;

comment on function app.closed_unit_cost (uuid) is 'Average when it is positive, otherwise the provisional seed, otherwise the opening price. Null when this item has no cost basis.';

-- Kept here so the three closed posters share one rule. Retained quantity
-- keeps the value already recognized. Only added quantity uses today's unit.
-- A reduction returns its share of the posted value, not today's price.
create function app.closed_required_value (
  p_recognized_qty numeric,
  p_recognized_amount numeric,
  p_required_qty numeric,
  p_unit numeric
) returns numeric language plpgsql immutable
set
  search_path = '' as $$
declare
  v_recognized_qty numeric := coalesce(p_recognized_qty, 0);
  v_recognized_amount numeric := coalesce(p_recognized_amount, 0);
  v_required_qty numeric := coalesce(p_required_qty, 0);
  v_removed numeric;
begin
  if v_required_qty >= v_recognized_qty then
    if v_required_qty = v_recognized_qty then
      return pg_catalog.round(v_recognized_amount, 2);
    end if;

    if p_unit is null then
      return null;
    end if;

    return pg_catalog.round(
      v_recognized_amount + pg_catalog.round((v_required_qty - v_recognized_qty) * p_unit, 2),
      2
    );
  end if;

  if v_recognized_qty = 0 then
    return 0;
  end if;

  v_removed := v_recognized_qty - v_required_qty;

  return pg_catalog.round(
    v_recognized_amount - pg_catalog.round(v_recognized_amount * v_removed / v_recognized_qty, 2),
    2
  );
end;
$$;

comment on function app.closed_required_value (numeric, numeric, numeric, numeric) is 'Required value of a closed contribution. Retained quantity keeps its posted value. Additions use today''s unit. Reductions return the posted share. Null when an addition has no unit.';

revoke all on function app.closed_required_value (numeric, numeric, numeric, numeric)
from
  public,
  anon,
  authenticated,
  service_role;

revoke all on function app.closed_unit_cost (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_recognized_delta (
  p_cause uuid,
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_bucket text,
  p_economic text,
  p_required_qty numeric,
  p_required_value numeric,
  p_reason text,
  p_report text,
  p_waste_chain uuid,
  p_return_movement bigint,
  p_span_id bigint,
  p_piece integer
) returns bigint language plpgsql security definer
set
  search_path = '' as $$
declare
  v_qty numeric(20, 6);
  v_amount numeric(14, 2);
  v_delta_qty numeric(20, 6);
  v_delta_value numeric(14, 2);
  v_change timestamptz;
  v_kind text;
  v_source text;
  v_id bigint;
begin
  v_change := app.note_change_instant ();

  select
    contribution.quantity,
    contribution.amount
  into
    v_qty,
    v_amount
  from
    app.recognized_contribution contribution
  where
    contribution.source_kind = p_source_kind
    and contribution.source_id = p_source_id
    and contribution.item_id = p_item_id
    and contribution.bucket = p_bucket
  for update;

  v_qty := coalesce(v_qty, 0);
  v_amount := coalesce(v_amount, 0);
  v_delta_qty := p_required_qty - v_qty;
  v_delta_value := pg_catalog.round(p_required_value - v_amount, 2);

  if v_delta_qty <> 0
  or v_delta_value <> 0 then
    if v_delta_qty < 0
    and p_return_movement is not null then
      v_kind := 'return';
      v_source := p_return_movement::text;
    else
      v_kind := p_source_kind;
      v_source := p_source_id;
    end if;

    v_id := app.insert_closed_movement (
      p_cause,
      p_item_id,
      v_change,
      -v_delta_qty,
      -v_delta_value,
      p_bucket,
      p_economic,
      app.closed_containing_shift (v_change),
      v_kind,
      v_source,
      p_reason,
      p_report,
      p_waste_chain,
      null,
      null,
      0,
      coalesce(p_piece, 0)
    );
  end if;

  insert into
    app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  values
    (
      p_source_kind,
      p_source_id,
      p_item_id,
      p_bucket,
      p_required_qty,
      pg_catalog.round(p_required_value, 2)
    )
  on conflict (source_kind, source_id, item_id, bucket) do update
  set
    quantity = excluded.quantity,
    amount = excluded.amount;

  perform app.record_accrual_version (
    p_span_id,
    null,
    app.restatement_window_start (),
    null,
    null,
    p_source_kind,
    p_source_id,
    p_item_id,
    p_required_qty,
    pg_catalog.round(p_required_value, 2)
  );

  return v_id;
end;
$$;

comment on function app.post_recognized_delta (
  uuid,
  text,
  text,
  uuid,
  text,
  text,
  numeric,
  numeric,
  text,
  text,
  uuid,
  bigint,
  bigint,
  integer
) is 'Post required minus the recognized quantity and value, then store both. A reduction is a return so that source''s own deficits are cancelled before FIFO. The shift is the one that contains t_change, or null.';

revoke all on function app.post_recognized_delta (
  uuid,
  text,
  text,
  uuid,
  text,
  text,
  numeric,
  numeric,
  text,
  text,
  uuid,
  bigint,
  bigint,
  integer
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.waste_document_root (p_document_id bigint) returns bigint language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_id bigint := p_document_id;
  v_next bigint;
  v_seen bigint[] := '{}'::bigint[];
begin
  if v_id is null then
    return null;
  end if;

  loop
    if v_id = any (v_seen) then
      return v_seen[1];
    end if;

    v_seen := v_seen || v_id;

    select
      document.predecessor_id
    into v_next
    from
      app.waste_documents document
    where
      document.id = v_id;

    exit when v_next is null;

    v_id := v_next;
  end loop;

  return v_id;
end;
$$;

comment on function app.waste_document_root (bigint) is 'The waste document with no predecessor. The walk has no depth cap. A cycle returns the first document seen in that cycle.';

revoke all on function app.waste_document_root (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.waste_piece_root (p_movement_id bigint) returns bigint language sql stable security definer
set
  search_path = '' as $$
  select
    app.waste_document_root (found.document_id)
  from
    (
      select
        link.document_id
      from
        app.waste_line_movements link
      where
        link.movement_id = p_movement_id
      union all
      select
        src.source_id::bigint as document_id
      from
        app.closed_period_sources src
      where
        src.movement_id = p_movement_id
        and src.source_kind = 'waste'
        and src.source_id ~ '^[0-9]+$'
    ) found
  limit
    1;
$$;

comment on function app.waste_piece_root (bigint) is 'The waste document root of one piece, whether the piece is an ordinary waste movement or a closed addition of that document. Null when the movement is not waste.';

revoke all on function app.waste_piece_root (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.note_recognized_cover (p_movement_id bigint, p_consumption_delta numeric) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_item uuid;
  v_bucket text;
begin
  if coalesce(p_consumption_delta, 0) = 0 then
    return;
  end if;

  select
    sm.item_id
  into v_item
  from
    app.stock_movements sm
  where
    sm.id = p_movement_id;

  if not found then
    return;
  end if;

  v_bucket := app.cover_profit_bucket (p_movement_id);

  with
    sources as materialized (
      select
        'order'::text as source_kind,
        link.order_id as source_id
      from
        app.order_cost_movement_links link
      where
        link.movement_id = p_movement_id
      union
      select
        src.source_kind,
        src.source_id
      from
        app.closed_period_sources src
      where
        src.movement_id = p_movement_id
        and src.source_kind in ('order', 'waste', 'count')
      union
      select
        'waste'::text as source_kind,
        app.waste_document_root (line.document_id)::text as source_id
      from
        app.waste_line_movements line
      where
        line.movement_id = p_movement_id
    )
  update app.recognized_contribution contribution
  set
    amount = pg_catalog.round(contribution.amount + p_consumption_delta, 2)
  from
    sources
  where
    contribution.source_kind = sources.source_kind
    and contribution.source_id = sources.source_id
    and contribution.item_id = v_item
    and contribution.bucket = v_bucket;
end;
$$;

comment on function app.note_recognized_cover (bigint, numeric) is 'Add a cover or restatement adjustment to the recognized value of the pieces it changes, in the same transaction. Ordinary waste resolves through its document root. Quantity stays. A later return then restores the covered value.';

revoke all on function app.note_recognized_cover (bigint, numeric)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.seed_order_recognized (p_order_id text) returns void language plpgsql security definer
set
  search_path = '' as $$
begin
  insert into
    app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
  select
    'order',
    p_order_id,
    priced.item_id,
    priced.bucket,
    priced.quantity,
    priced.amount
  from
    (
      select
        priced.item_id,
        priced.bucket,
        coalesce(sum(-priced.quantity), 0) as quantity,
        coalesce(sum(-priced.total_cost), 0) as amount
      from
        (
          select
            sm.item_id,
            case
              when sm.movement_type = 'waste'::app.movement_type
              or sm.closed_bucket = 'waste' then 'waste'
              else 'cogs'
            end as bucket,
            sm.quantity,
            sm.total_cost
          from
            app.order_cost_movement_links link
            join app.order_cost_state head on head.order_id = link.order_id
            and head.owner_application_id = link.application_id
            join app.stock_movements sm on sm.id = link.movement_id
          where
            link.order_id = p_order_id
            and sm.movement_type <> 'cost_adjustment'::app.movement_type
          union all
          select
            sm.item_id,
            case
              when sm.movement_type = 'waste'::app.movement_type
              or sm.closed_bucket = 'waste' then 'waste'
              else 'cogs'
            end as bucket,
            0,
            adjustment.total_cost
          from
            app.order_cost_movement_links link
            join app.order_cost_state head on head.order_id = link.order_id
            and head.owner_application_id = link.application_id
            join app.stock_movements sm on sm.id = link.movement_id
            join app.stock_movements adjustment on adjustment.adjusts_movement_id = sm.id
            and adjustment.movement_type = 'cost_adjustment'::app.movement_type
          where
            link.order_id = p_order_id
            and sm.movement_type <> 'cost_adjustment'::app.movement_type
          union all
          select
            sm.item_id,
            case
              when sm.movement_type = 'waste'::app.movement_type
              or sm.closed_bucket = 'waste' then 'waste'
              else 'cogs'
            end as bucket,
            0,
            carrier.total_cost
          from
            app.order_cost_movement_links link
            join app.order_cost_state head on head.order_id = link.order_id
            and head.owner_application_id = link.application_id
            join app.stock_movements sm on sm.id = link.movement_id
            join app.stock_movements carrier on carrier.cover_deficit_movement_id = sm.id
            and carrier.movement_type = 'closed_period'::app.movement_type
            and carrier.cover_inflow_movement_id is not null
            and carrier.settlement_event_id is null
          where
            link.order_id = p_order_id
            and sm.movement_type <> 'cost_adjustment'::app.movement_type
          union all
          select
            sm.item_id,
            case
              when sm.movement_type = 'waste'::app.movement_type
              or sm.closed_bucket = 'waste' then 'waste'
              else 'cogs'
            end as bucket,
            0,
            carrier.total_cost
          from
            app.order_cost_movement_links link
            join app.order_cost_state head on head.order_id = link.order_id
            and head.owner_application_id = link.application_id
            join app.stock_movements sm on sm.id = link.movement_id
            join app.accounting_piece_keys pk on pk.movement_id = sm.id
            join app.deficit_settlements pair on pair.deficit_piece_id = pk.id
            join app.deficit_settlement_events ev on ev.settlement_id = pair.id
            join app.stock_movements carrier on carrier.settlement_event_id = ev.id
            and carrier.settlement_locus = 'inflow'
            and carrier.movement_type = 'closed_period'::app.movement_type
          where
            link.order_id = p_order_id
            and sm.movement_type <> 'cost_adjustment'::app.movement_type
        ) priced
      group by
        priced.item_id,
        priced.bucket
    ) priced
  on conflict (source_kind, source_id, item_id, bucket) do nothing;

  insert into app.recognized_class_amounts (
    source_kind, source_id, item_id, bucket, waste_reason, report_class, amount
  )
  select
    c.source_kind,
    c.source_id,
    c.item_id,
    c.bucket,
    null,
    case when c.bucket = 'waste' then 'prepared_waste' end,
    c.amount
  from app.recognized_contribution c
  where c.source_kind = 'order'
    and c.source_id = p_order_id
  on conflict on constraint recognized_class_amounts_class_uidx do nothing;
end;
$$;

comment on function app.seed_order_recognized (text) is 'The live owner posting, including cost adjustments and closed cover carriers already attached to those pieces, is the recognized contribution when this order has no row yet. A later edit posts only the difference.';

revoke all on function app.seed_order_recognized (text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.apply_dependent_source_change (
  p_cause uuid,
  p_source_kind text,
  p_source_id text,
  p_item_id uuid,
  p_target_qty numeric,
  p_target_bucket text,
  p_target_economic text,
  p_target_reason text,
  p_target_report text,
  p_waste_chain uuid,
  p_return_movement bigint,
  p_piece_base integer
) returns table (posted boolean, next_piece integer) language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_run app.accounting_runs;
  v_change timestamptz;
  v_shift text;
  v_piece integer := coalesce(p_piece_base, 0);
  v_posted boolean := false;
  v_target_qty numeric(20, 6) := coalesce(p_target_qty, 0);
  v_rec_qty numeric(20, 6) := 0;
  v_basis_json jsonb := '[]'::jsonb;
  v_cut numeric(20, 6);
  v_req_total numeric(14, 2);
  v_eff_receipt numeric(14, 2);
  v_orig_signed numeric(14, 2);
  v_op_event bigint;
  v_op_id bigint;
  v_vec jsonb;
  v_primary record;
  v_cls record;
  v_move bigint;
  v_unit numeric(20, 6);
  v_src_kind text;
  v_src_id text;
  v_rem_cut numeric(20, 6);
  v_sub_qty numeric(20, 6);
  v_bkt record;
  v_reclass_total numeric(14, 2);
  v_old_bucket text;
  v_old_reason text;
  v_old_report text;
  v_first_out boolean;
  v_add_qty numeric(20, 6);
  v_add_val numeric(14, 2);
  v_final_amt numeric(14, 2);
  v_first_out_id bigint;
  v_reclass_event bigint := null;
  v_add_event bigint := 0;
  v_pre_cls record;
  v_gap record;
  v_gap_reason text;
  v_gap_report text;
begin
  v_run := app.current_accounting_posting ();
  if v_run.id is null then
    raise exception 'apply_dependent_source_change requires an active accounting run'
      using errcode = '55000';
  end if;

  v_change := app.note_change_instant ();
  v_shift := app.closed_containing_shift (v_change);

  select coalesce(sum(c.quantity), 0)
  into v_rec_qty
  from app.recognized_contribution c
  where c.source_kind = p_source_kind
    and c.source_id = p_source_id
    and c.item_id = p_item_id;

  select rc.bucket, rc.waste_reason, rc.report_class
  into v_pre_cls
  from app.resolve_source_class (
    p_source_kind,
    p_source_id,
    p_item_id,
    v_change,
    null,
    null,
    null,
    null
  ) rc;

  -- Reconcile any stored gap between recognized_contribution and recognized_class_amounts
  -- BEFORE Phase 1 (return) and Phase 2 (reclassification transfer). Only assign a gap when
  -- its certified class is deterministically known; if unknown, fail closed without guessing.
  for v_gap in
    select
      c.bucket,
      pg_catalog.round(
        c.amount - coalesce(
          (
            select sum(r.amount)
            from app.recognized_class_amounts r
            where r.source_kind = c.source_kind
              and r.source_id = c.source_id
              and r.item_id = c.item_id
              and r.bucket = c.bucket
          ),
          0
        ),
        2
      ) as gap_amount
    from app.recognized_contribution c
    where c.source_kind = p_source_kind
      and c.source_id = p_source_id
      and c.item_id = p_item_id
  loop
    if v_gap.gap_amount = 0 then
      continue;
    end if;

    if v_pre_cls.bucket = v_gap.bucket
    and (p_source_kind <> 'waste' or v_pre_cls.waste_reason is not null) then
      v_gap_reason := v_pre_cls.waste_reason;
      v_gap_report := v_pre_cls.report_class;
    elsif p_source_kind = 'order' and v_gap.bucket in ('cogs', 'waste') then
      v_gap_reason := null;
      v_gap_report := case when v_gap.bucket = 'waste' then 'prepared_waste' end;
    else
      raise exception 'unclassified_recognized_balance: cannot determine certified class for % % item % bucket % (gap %)',
        p_source_kind,
        p_source_id,
        p_item_id,
        v_gap.bucket,
        v_gap.gap_amount
        using errcode = '22023',
        detail = 'unclassified_recognized_balance';
    end if;

    insert into app.recognized_class_amounts (
      source_kind, source_id, item_id, bucket, waste_reason, report_class, amount, last_run_id, updated_at
    ) values (
      p_source_kind, p_source_id, p_item_id, v_gap.bucket, v_gap_reason, v_gap_report,
      v_gap.gap_amount, v_run.id, v_change
    )
    on conflict on constraint recognized_class_amounts_class_uidx do update set
      amount = pg_catalog.round(app.recognized_class_amounts.amount + excluded.amount, 2),
      last_run_id = excluded.last_run_id,
      updated_at = excluded.updated_at;
  end loop;

  select coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'bucket', agg.bucket,
        'waste_reason', agg.waste_reason,
        'report_class', agg.report_class,
        'basis_amount', agg.amount
      )
      order by agg.bucket, coalesce(agg.waste_reason, ''), coalesce(agg.report_class, '')
    ),
    '[]'::jsonb
  )
  into v_basis_json
  from (
    select r.bucket, r.waste_reason, r.report_class, pg_catalog.round(r.amount, 2) as amount
    from app.recognized_class_amounts r
    where r.source_kind = p_source_kind
      and r.source_id = p_source_id
      and r.item_id = p_item_id
      and pg_catalog.round(r.amount, 2) <> 0
  ) agg;

  -- Phase 1: True reduction first under the return rule.
  if v_target_qty < v_rec_qty and v_rec_qty > 0 then
    v_cut := v_rec_qty - v_target_qty;

    select coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'bucket', v.bucket,
          'waste_reason', v.waste_reason,
          'report_class', v.report_class,
          'basis_amount', v.basis_amount,
          'required_amount', v.required_amount
        )
        order by v.bucket, coalesce(v.waste_reason, ''), coalesce(v.report_class, '')
      ),
      '[]'::jsonb
    ),
    coalesce(sum(v.required_amount), 0)
    into v_vec, v_req_total
    from app.compute_dependent_return_vector (v_rec_qty, v_cut, v_basis_json) v;

    if pg_catalog.jsonb_array_length(v_vec) = 0 then
      v_vec := pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'bucket', p_target_bucket,
          'waste_reason', p_target_reason,
          'report_class', p_target_report,
          'basis_amount', 0::numeric(14, 2),
          'required_amount', 0::numeric(14, 2)
        )
      );
      v_req_total := 0;
    end if;

    v_eff_receipt := greatest(v_req_total, 0::numeric(14, 2));
    v_orig_signed := least(v_req_total, 0::numeric(14, 2));
    v_piece := v_piece + 1;
    v_op_event := pg_catalog.nextval(pg_catalog.pg_get_serial_sequence('app.stock_movements', 'id'));

    insert into app.dependent_operation_heads (
      operation_kind,
      item_id,
      source_kind,
      source_id,
      economic_at,
      event_position,
      piece_position,
      pinned_shift_id,
      pinned_shift_resolved,
      quantity_intent,
      basis_qty,
      effective_receipt_credit,
      original_signed_source_credit,
      certified_held_effect,
      cap_allocation,
      last_run_id,
      updated_at
    ) values (
      'return',
      p_item_id,
      p_source_kind,
      p_source_id,
      v_change,
      v_op_event,
      v_piece,
      v_shift,
      true,
      v_cut,
      v_rec_qty,
      v_eff_receipt,
      v_orig_signed,
      v_orig_signed,
      0::numeric(14, 2),
      v_run.id,
      v_change
    ) returning id into v_op_id;

    select
      e.value ->> 'bucket' as bucket,
      e.value ->> 'waste_reason' as waste_reason,
      e.value ->> 'report_class' as report_class,
      (e.value ->> 'required_amount')::numeric(14, 2) as required_amount
    into v_primary
    from pg_catalog.jsonb_array_elements(v_vec) e (value)
    order by ((e.value ->> 'required_amount')::numeric = 0),
      (e.value ->> 'bucket'),
      coalesce(e.value ->> 'waste_reason', ''),
      coalesce(e.value ->> 'report_class', '')
    limit 1;

    if p_return_movement is not null then
      v_src_kind := 'return';
      v_src_id := p_return_movement::text;
    else
      v_src_kind := p_source_kind;
      v_src_id := p_source_id;
    end if;

    -- Physical effective_receipt row (+v_cut).
    if v_req_total >= 0 then
      v_unit := abs(pg_catalog.round(v_primary.required_amount / v_cut, 6));
    else
      v_unit := 0;
    end if;

    insert into app.stock_movements (
      id,
      batch_id,
      item_id,
      movement_type,
      occurred_at,
      quantity,
      unit_cost,
      total_cost,
      is_provisional,
      shift_id,
      source_type,
      source_id,
      closed_bucket,
      closed_cause_id,
      closed_economic_kind,
      event_position,
      piece_position,
      accounting_run_id,
      dependent_operation_id,
      dependent_role,
      dependent_mode,
      posting_bucket,
      posting_waste_reason,
      posting_report_class
    ) overriding system value values (
      v_op_event,
      p_cause,
      p_item_id,
      'closed_period'::app.movement_type,
      v_change,
      v_cut,
      v_unit,
      case when v_req_total >= 0 then v_primary.required_amount else 0::numeric(14, 2) end,
      false,
      null,
      'closed_period',
      v_src_id,
      v_primary.bucket,
      p_cause,
      case when v_primary.bucket = 'waste' then 'waste' else 'sale' end,
      v_op_event,
      v_piece,
      v_run.id,
      v_op_id,
      'effective_receipt',
      'original_key',
      v_primary.bucket,
      v_primary.waste_reason,
      v_primary.report_class
    ) returning id into v_move;

    insert into app.closed_period_sources (
      movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
    ) values (
      v_move, p_cause, v_src_kind, v_src_id, p_waste_chain, v_primary.waste_reason, v_primary.report_class
    );

    insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
    perform app.note_period_revision (
      v_move, v_shift, v_primary.bucket,
      case when v_req_total >= 0 then v_primary.required_amount else 0::numeric(14, 2) end,
      p_item_id, p_cause
    );

    insert into app.accounting_piece_keys (
      item_id, origin_kind, movement_id, occurred_at, ord_class,
      event_position, piece_position, tie_breaker, source_kind, source_id,
      initial_bucket, initial_waste_reason, initial_report_class
    ) values (
      p_item_id, 'movement', v_move, v_change, 0,
      v_op_event, v_piece, v_move, p_source_kind, p_source_id,
      v_primary.bucket, v_primary.waste_reason, v_primary.report_class
    ) on conflict (movement_id) do nothing;

    -- Sibling class receipt legs (when R >= 0 and multiple classes) OR signed_source legs (when R < 0).
    for v_cls in
      select
        e.value ->> 'bucket' as bucket,
        e.value ->> 'waste_reason' as waste_reason,
        e.value ->> 'report_class' as report_class,
        (e.value ->> 'basis_amount')::numeric(14, 2) as basis_amount,
        (e.value ->> 'required_amount')::numeric(14, 2) as required_amount
      from pg_catalog.jsonb_array_elements(v_vec) e (value)
      order by (e.value ->> 'bucket'),
        coalesce(e.value ->> 'waste_reason', ''),
        coalesce(e.value ->> 'report_class', '')
    loop
      insert into app.dependent_operation_class_amounts (
        operation_id, bucket, waste_reason, report_class,
        booked_amount, basis_amount, required_amount,
        posted_receipt_amount, posted_original_source_amount
      ) values (
        v_op_id, v_cls.bucket, v_cls.waste_reason, v_cls.report_class,
        v_cls.required_amount, v_cls.basis_amount, v_cls.required_amount,
        case when v_req_total >= 0 then v_cls.required_amount else 0::numeric(14, 2) end,
        case when v_req_total < 0 then v_cls.required_amount else 0::numeric(14, 2) end
      );

      if v_req_total >= 0 then
        if not (
          v_cls.bucket = v_primary.bucket
          and v_cls.waste_reason is not distinct from v_primary.waste_reason
          and v_cls.report_class is not distinct from v_primary.report_class
        ) and v_cls.required_amount <> 0 then
          v_piece := v_piece + 1;
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, 0, 0, v_cls.required_amount,
            false, null, 'closed_period', p_source_id, v_cls.bucket, p_cause,
            case when v_cls.bucket = 'waste' then 'waste' else 'sale' end,
            v_op_event, v_piece, v_run.id,
            v_op_id, 'effective_receipt', 'original_key',
            v_cls.bucket, v_cls.waste_reason, v_cls.report_class
          ) returning id into v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_move, p_cause, p_source_kind, p_source_id, p_waste_chain, v_cls.waste_reason, v_cls.report_class
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
          perform app.note_period_revision (v_move, v_shift, v_cls.bucket, v_cls.required_amount, p_item_id, p_cause);
        end if;
      elsif v_cls.required_amount <> 0 then
        v_piece := v_piece + 1;
        insert into app.stock_movements (
          batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
          is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
          closed_economic_kind, event_position, piece_position, accounting_run_id,
          dependent_operation_id, dependent_role, dependent_mode,
          posting_bucket, posting_waste_reason, posting_report_class
        ) values (
          p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, 0, 0, v_cls.required_amount,
          false, null, 'closed_period', p_source_id, v_cls.bucket, p_cause,
          case when v_cls.bucket = 'waste' then 'waste' else 'sale' end,
          v_op_event, v_piece, v_run.id,
          v_op_id, 'signed_source', 'original_key',
          v_cls.bucket, v_cls.waste_reason, v_cls.report_class
        ) returning id into v_move;

        insert into app.closed_period_sources (
          movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
        ) values (
          v_move, p_cause, p_source_kind, p_source_id, p_waste_chain, v_cls.waste_reason, v_cls.report_class
        );
        insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
        perform app.note_period_revision (v_move, v_shift, v_cls.bucket, v_cls.required_amount, p_item_id, p_cause);
      end if;

      -- Subtract required signed credit from recognized_class_amounts and recognized_contribution.
      if v_cls.required_amount <> 0 then
        perform app.adjust_recognized_class (
          p_source_kind, p_source_id, p_item_id,
          v_cls.bucket, v_cls.waste_reason, v_cls.report_class,
          0, -v_cls.required_amount, v_run.id, v_change
        );
      end if;
    end loop;

    -- Subtract returned quantity from recognized_contribution buckets (non-target first).
    v_rem_cut := v_cut;
    for v_bkt in
      select c.bucket, c.quantity
      from app.recognized_contribution c
      where c.source_kind = p_source_kind
        and c.source_id = p_source_id
        and c.item_id = p_item_id
        and c.quantity > 0
      order by (c.bucket = p_target_bucket), c.bucket
    loop
      exit when v_rem_cut <= 0;
      v_sub_qty := least(v_rem_cut, v_bkt.quantity);
      update app.recognized_contribution c
      set quantity = c.quantity - v_sub_qty
      where c.source_kind = p_source_kind
        and c.source_id = p_source_id
        and c.item_id = p_item_id
        and c.bucket = v_bkt.bucket;
      v_rem_cut := v_rem_cut - v_sub_qty;
    end loop;

    -- Ensure recognized_class_amounts matches any zeroed compatibility rows.
    if v_target_qty = 0 then
      update app.recognized_class_amounts r
      set amount = 0, last_run_id = v_run.id, updated_at = v_change
      where r.source_kind = p_source_kind
        and r.source_id = p_source_id
        and r.item_id = p_item_id
        and r.amount <> 0;

      update app.recognized_contribution c
      set quantity = 0, amount = 0
      where c.source_kind = p_source_kind
        and c.source_id = p_source_id
        and c.item_id = p_item_id
        and (c.quantity <> 0 or c.amount <> 0);
    end if;

    v_rec_qty := v_target_qty;
    v_posted := true;
  end if;

  -- Phase 2: Retained reclassification from ONE signed retained basis after true reduction.
  if v_rec_qty > 0 and v_target_qty > 0 then
    select coalesce(sum(r.amount), 0)
    into v_reclass_total
    from app.recognized_class_amounts r
    where r.source_kind = p_source_kind
      and r.source_id = p_source_id
      and r.item_id = p_item_id
      and (
        r.bucket is distinct from p_target_bucket
        or r.waste_reason is distinct from p_target_reason
        or r.report_class is distinct from p_target_report
      );

    select r.bucket, r.waste_reason, r.report_class
    into v_old_bucket, v_old_reason, v_old_report
    from app.recognized_class_amounts r
    where r.source_kind = p_source_kind
      and r.source_id = p_source_id
      and r.item_id = p_item_id
      and (
        r.bucket is distinct from p_target_bucket
        or r.waste_reason is distinct from p_target_reason
        or r.report_class is distinct from p_target_report
      )
    order by (r.amount = 0), r.bucket, coalesce(r.waste_reason, ''), coalesce(r.report_class, '')
    limit 1;

    if v_old_bucket is null then
      select i.bucket, i.waste_reason, i.report_class
      into v_old_bucket, v_old_reason, v_old_report
      from app.source_classification_intervals i
      where i.source_kind = p_source_kind
        and i.source_id = p_source_id
        and i.item_id = p_item_id
        and i.effective_to_at is null
      order by i.effective_from_at desc, i.effective_from_pos desc, i.id desc
      limit 1;
    end if;

    if v_old_bucket is null and p_source_kind = 'order' then
      select c.bucket,
        null::text,
        case when c.bucket = 'waste' then 'prepared_waste' end
      into v_old_bucket, v_old_reason, v_old_report
      from app.recognized_contribution c
      where c.source_kind = p_source_kind
        and c.source_id = p_source_id
        and c.item_id = p_item_id
        and c.bucket is distinct from p_target_bucket
        and (c.quantity <> 0 or c.amount <> 0)
      limit 1;

      if v_old_bucket is not null then
        select coalesce(sum(c.amount), 0)
        into v_reclass_total
        from app.recognized_contribution c
        where c.source_kind = p_source_kind
          and c.source_id = p_source_id
          and c.item_id = p_item_id
          and c.bucket is distinct from p_target_bucket;

        if v_reclass_total <> 0 then
          insert into app.recognized_class_amounts (
            source_kind, source_id, item_id, bucket, waste_reason, report_class, amount, last_run_id, updated_at
          ) values (
            p_source_kind, p_source_id, p_item_id, v_old_bucket, v_old_reason, v_old_report, v_reclass_total, v_run.id, v_change
          ) on conflict on constraint recognized_class_amounts_class_uidx do nothing;
        end if;
      end if;
    end if;

    if v_old_bucket is not null and (
      v_old_bucket is distinct from p_target_bucket
      or v_old_reason is distinct from p_target_reason
      or v_old_report is distinct from p_target_report
    ) then
      v_piece := v_piece + 1;
      v_op_event := pg_catalog.nextval(pg_catalog.pg_get_serial_sequence('app.stock_movements', 'id'));

      insert into app.dependent_operation_heads (
        operation_kind,
        item_id,
        source_kind,
        source_id,
        economic_at,
        event_position,
        piece_position,
        pinned_shift_id,
        pinned_shift_resolved,
        quantity_intent,
        basis_qty,
        retained_qty,
        old_bucket,
        old_waste_reason,
        old_report_class,
        new_bucket,
        new_waste_reason,
        new_report_class,
        reclass_value,
        last_run_id,
        updated_at
      ) values (
        'reclassification',
        p_item_id,
        p_source_kind,
        p_source_id,
        v_change,
        v_op_event,
        v_piece,
        v_shift,
        true,
        v_rec_qty,
        v_rec_qty,
        v_rec_qty,
        v_old_bucket,
        v_old_reason,
        v_old_report,
        p_target_bucket,
        p_target_reason,
        p_target_report,
        v_reclass_total,
        v_run.id,
        v_change
      ) returning id into v_op_id;

      perform app.ensure_source_class_interval (
        p_source_kind, p_source_id, p_item_id,
        v_change, v_op_event,
        p_target_bucket, p_target_reason, p_target_report, v_op_id
      );

      v_reclass_event := v_op_event;
      v_first_out := true;
      v_first_out_id := null;

      for v_cls in
        select r.bucket, r.waste_reason, r.report_class, r.amount
        from app.recognized_class_amounts r
        where r.source_kind = p_source_kind
          and r.source_id = p_source_id
          and r.item_id = p_item_id
          and (
            r.bucket is distinct from p_target_bucket
            or r.waste_reason is distinct from p_target_reason
            or r.report_class is distinct from p_target_report
          )
          and r.amount <> 0
        order by r.bucket, coalesce(r.waste_reason, ''), coalesce(r.report_class, '')
      loop
        insert into app.dependent_operation_class_amounts (
          operation_id, bucket, waste_reason, report_class,
          booked_amount, basis_amount, required_amount, posted_original_reclass_amount
        ) values (
          v_op_id, v_cls.bucket, v_cls.waste_reason, v_cls.report_class,
          v_cls.amount, v_cls.amount, v_cls.amount, v_cls.amount
        );

        if v_first_out then
          insert into app.stock_movements (
            id, batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) overriding system value values (
            v_op_event, p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, 0, 0, v_cls.amount,
            false, null, 'closed_period', p_source_id, v_cls.bucket, p_cause,
            case when v_cls.bucket = 'waste' then 'waste' else 'sale' end,
            null, v_piece, v_run.id,
            v_op_id, 'reclass_out', 'original_key',
            v_cls.bucket, v_cls.waste_reason, v_cls.report_class
          ) returning id into v_move;
          v_first_out_id := v_move;
          v_first_out := false;
        else
          v_piece := v_piece + 1;
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, 0, 0, v_cls.amount,
            false, null, 'closed_period', p_source_id, v_cls.bucket, p_cause,
            case when v_cls.bucket = 'waste' then 'waste' else 'sale' end,
            v_op_event, v_piece, v_run.id,
            v_op_id, 'reclass_out', 'original_key',
            v_cls.bucket, v_cls.waste_reason, v_cls.report_class
          ) returning id into v_move;
        end if;

        insert into app.closed_period_sources (
          movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
        ) values (
          v_move, p_cause, p_source_kind, p_source_id, p_waste_chain, v_cls.waste_reason, v_cls.report_class
        );
        insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
        perform app.note_period_revision (v_move, v_shift, v_cls.bucket, v_cls.amount, p_item_id, p_cause);

        perform app.adjust_recognized_class (
          p_source_kind, p_source_id, p_item_id,
          v_cls.bucket, v_cls.waste_reason, v_cls.report_class,
          0, -v_cls.amount, v_run.id, v_change
        );

        v_posted := true;
      end loop;

      if v_first_out then
        -- Zero-value reclassification: record relinquishing class row so a later backdate reprices both legs.
        insert into app.dependent_operation_class_amounts (
          operation_id, bucket, waste_reason, report_class,
          booked_amount, basis_amount, required_amount, posted_original_reclass_amount
        ) values (
          v_op_id, v_old_bucket, v_old_reason, v_old_report, 0, 0, 0, 0
        ) on conflict (operation_id, bucket, waste_reason, report_class) do nothing;

        if (p_source_kind = 'order' and v_old_bucket is distinct from p_target_bucket)
        or (p_source_kind = 'waste' and v_old_reason is distinct from p_target_reason) then
          insert into app.stock_movements (
            id, batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) overriding system value values (
            v_op_event, p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, 0, 0, 0,
            false, null, 'closed_period', p_source_id, v_old_bucket, p_cause,
            case when v_old_bucket = 'waste' then 'waste' else 'sale' end,
            null, v_piece, v_run.id,
            v_op_id, 'reclass_out', 'original_key',
            v_old_bucket, v_old_reason, v_old_report
          ) returning id into v_move;
          v_first_out_id := v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_move, p_cause, p_source_kind, p_source_id, p_waste_chain, v_old_reason, v_old_report
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
          perform app.note_period_revision (v_move, v_shift, v_old_bucket, 0, p_item_id, p_cause);
          v_posted := true;
        end if;
      end if;

      insert into app.dependent_operation_class_amounts (
        operation_id, bucket, waste_reason, report_class,
        booked_amount, basis_amount, required_amount, posted_original_reclass_amount
      ) values (
        v_op_id, p_target_bucket, p_target_reason, p_target_report,
        -v_reclass_total, 0, -v_reclass_total, -v_reclass_total
      );

      if v_reclass_total <> 0
      or (p_source_kind = 'order' and v_old_bucket is distinct from p_target_bucket)
      or (p_source_kind = 'waste' and v_old_reason is distinct from p_target_reason) then
        v_piece := v_piece + 1;
        insert into app.stock_movements (
          batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
          is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
          closed_economic_kind, event_position, piece_position, accounting_run_id,
          dependent_operation_id, dependent_role, dependent_mode,
          posting_bucket, posting_waste_reason, posting_report_class
        ) values (
          p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, 0, 0, -v_reclass_total,
          false, null, 'closed_period', p_source_id, p_target_bucket, p_cause,
          p_target_economic,
          coalesce(v_first_out_id, v_op_event), v_piece, v_run.id,
          v_op_id, 'reclass_in', 'original_key',
          p_target_bucket, p_target_reason, p_target_report
        ) returning id into v_move;

        insert into app.closed_period_sources (
          movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
        ) values (
          v_move, p_cause, p_source_kind, p_source_id, p_waste_chain, p_target_reason, p_target_report
        );
        insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
        perform app.note_period_revision (v_move, v_shift, p_target_bucket, -v_reclass_total, p_item_id, p_cause);

        if v_reclass_total <> 0 then
          perform app.adjust_recognized_class (
            p_source_kind, p_source_id, p_item_id,
            p_target_bucket, p_target_reason, p_target_report,
            0, v_reclass_total, v_run.id, v_change
          );
        end if;

        v_posted := true;
      end if;

      -- Move retained quantity in recognized_contribution to p_target_bucket.
      update app.recognized_contribution c
      set quantity = 0
      where c.source_kind = p_source_kind
        and c.source_id = p_source_id
        and c.item_id = p_item_id
        and c.bucket is distinct from p_target_bucket
        and c.quantity <> 0;

      insert into app.recognized_contribution (source_kind, source_id, item_id, bucket, quantity, amount)
      values (p_source_kind, p_source_id, p_item_id, p_target_bucket, v_rec_qty, 0)
      on conflict (source_kind, source_id, item_id, bucket) do update
      set quantity = v_rec_qty;
    end if;
  end if;

  -- Phase 3: True addition priced only at closed_unit_cost.
  if v_target_qty > v_rec_qty then
    v_add_qty := v_target_qty - v_rec_qty;
    v_unit := app.closed_unit_cost (p_item_id);

    if v_unit is null then
      raise exception 'missing_cost_basis'
        using errcode = 'P0001',
        detail = 'missing_cost_basis';
    end if;

    v_add_val := pg_catalog.round(v_add_qty * v_unit, 2);
    v_piece := v_piece + 1;
    v_add_event := case
      when v_reclass_event is not null then
        pg_catalog.nextval(pg_catalog.pg_get_serial_sequence('app.stock_movements', 'id'))
      else 0
    end;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
      closed_economic_kind, event_position, piece_position, accounting_run_id,
      posting_bucket, posting_waste_reason, posting_report_class
    ) values (
      p_cause, p_item_id, 'closed_period'::app.movement_type, v_change, -v_add_qty, v_unit, -v_add_val,
      false, null, 'closed_period', p_source_id, p_target_bucket, p_cause,
      p_target_economic, v_add_event, v_piece, v_run.id,
      p_target_bucket, p_target_reason, p_target_report
    ) returning id into v_move;

    insert into app.closed_period_sources (
      movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
    ) values (
      v_move, p_cause, p_source_kind, p_source_id, p_waste_chain, p_target_reason, p_target_report
    );
    insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_shift);
    perform app.note_period_revision (v_move, v_shift, p_target_bucket, -v_add_val, p_item_id, p_cause);

    insert into app.accounting_piece_keys (
      item_id, origin_kind, movement_id, occurred_at, ord_class,
      event_position, piece_position, tie_breaker, source_kind, source_id,
      initial_bucket, initial_waste_reason, initial_report_class
    ) values (
      p_item_id, 'movement', v_move, v_change, 0,
      v_add_event, v_piece, v_move, p_source_kind, p_source_id,
      p_target_bucket, p_target_reason, p_target_report
    ) on conflict (movement_id) do nothing;

    perform app.ensure_source_class_interval (
      p_source_kind, p_source_id, p_item_id,
      v_change, v_add_event,
      p_target_bucket, p_target_reason, p_target_report, null
    );

    perform app.adjust_recognized_class (
      p_source_kind, p_source_id, p_item_id,
      p_target_bucket, p_target_reason, p_target_report,
      v_add_qty, v_add_val, v_run.id, v_change
    );

    v_rec_qty := v_target_qty;
    v_posted := true;
  end if;

  if v_posted then
    select coalesce(sum(c.amount), 0)
    into v_final_amt
    from app.recognized_contribution c
    where c.source_kind = p_source_kind
      and c.source_id = p_source_id
      and c.item_id = p_item_id;

    perform app.record_accrual_version (
      null,
      null,
      app.restatement_window_start (),
      null,
      null,
      p_source_kind,
      p_source_id,
      p_item_id,
      v_rec_qty,
      pg_catalog.round(v_final_amt, 2)
    );

    perform app.invalidate_checkpoints_from (p_item_id, v_change, 'dependent_change');
  end if;

  return query select v_posted, v_piece;
end;
$$;

revoke all on function app.apply_dependent_source_change (
  uuid,
  text,
  text,
  uuid,
  numeric,
  text,
  text,
  text,
  text,
  uuid,
  bigint,
  integer
)
from
  public,
  anon,
  authenticated,
  service_role;

-- Unwind every active source-owned dependent effect (reclassifications, returns,
-- and Phase-3 closed_period true additions) before re-posting or cancellation,
-- keeping all audit rows intact and resetting class intervals.
create function app.unwind_source_effects (
  p_source_kind text,
  p_source_id text,
  p_item_ids uuid[],
  p_retire_batch uuid,
  p_waste_chain uuid default null
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_uw_run app.accounting_runs;
  v_uw_head record;
  v_uw_cls record;
  v_uw_delta numeric(14, 2);
  v_uw_move bigint;
  v_uw_piece integer;
  v_uw_role text;
  v_rem_qty numeric(20, 6);
  v_rem_qty_posted boolean;
  v_row_qty numeric(20, 6);
  v_row_unit numeric(20, 6);
  v_primary_bucket text;
  v_phys_bucket text;
  v_is_cap_only boolean;
  v_pair record;
  v_def_pk app.accounting_piece_keys;
  v_inf_pk app.accounting_piece_keys;
  v_mode record;
  v_add record;
  v_add_net_val numeric(14, 2);
  v_add_shift text;
  v_add_bucket text;
begin
  if coalesce(pg_catalog.array_length(p_item_ids, 1), 0) = 0 then
    return;
  end if;

  v_uw_run := app.current_accounting_posting ();

  -- 1. Unwind active reclassification heads.
  for v_uw_head in
    select h.*
    from app.dependent_operation_heads h
    where h.source_kind = p_source_kind
      and h.source_id = p_source_id
      and h.item_id = any (p_item_ids)
      and h.operation_kind = 'reclassification'
      and h.cancelled_at is null
    order by h.id
  loop
    select coalesce(max(sm.piece_position), 0)
    into v_uw_piece
    from app.stock_movements sm
    where sm.dependent_operation_id = v_uw_head.id;

    for v_uw_cls in
      select c.*
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_uw_head.id
      order by
        (
          c.bucket = v_uw_head.new_bucket
          and c.waste_reason is not distinct from v_uw_head.new_waste_reason
          and c.report_class is not distinct from v_uw_head.new_report_class
        ),
        c.bucket,
        coalesce(c.waste_reason, ''),
        coalesce(c.report_class, '')
    loop
      v_uw_delta := -(
        coalesce(v_uw_cls.posted_original_reclass_amount, 0)
        + coalesce(v_uw_cls.posted_current_date_reclass_amount, 0)
      );
      if v_uw_delta <> 0 then
        v_uw_piece := v_uw_piece + 1;
        v_uw_role := case
          when v_uw_cls.bucket = v_uw_head.new_bucket
            and v_uw_cls.waste_reason is not distinct from v_uw_head.new_waste_reason
            and v_uw_cls.report_class is not distinct from v_uw_head.new_report_class
          then 'reclass_in'
          else 'reclass_out'
        end;

        insert into app.stock_movements (
          batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
          is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
          closed_economic_kind, event_position, piece_position, accounting_run_id,
          dependent_operation_id, dependent_role, dependent_mode,
          posting_bucket, posting_waste_reason, posting_report_class
        ) values (
          p_retire_batch, v_uw_head.item_id, 'closed_period'::app.movement_type, v_uw_head.economic_at,
          0, 0, v_uw_delta, false, null, 'closed_period', v_uw_head.source_id, v_uw_cls.bucket,
          p_retire_batch, case when v_uw_cls.bucket = 'waste' then 'waste' else 'sale' end,
          v_uw_head.event_position, v_uw_piece, v_uw_run.id,
          v_uw_head.id, v_uw_role, 'original_key',
          v_uw_cls.bucket, v_uw_cls.waste_reason, v_uw_cls.report_class
        ) returning id into v_uw_move;

        insert into app.closed_period_sources (
          movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
        ) values (
          v_uw_move, p_retire_batch, p_source_kind, v_uw_head.source_id, p_waste_chain,
          v_uw_cls.waste_reason, v_uw_cls.report_class
        );
        insert into app.movement_attributions (movement_id, shift_id)
        values (v_uw_move, v_uw_head.pinned_shift_id);
        perform app.note_period_revision (
          v_uw_move, v_uw_head.pinned_shift_id, v_uw_cls.bucket, v_uw_delta, v_uw_head.item_id, p_retire_batch
        );
        perform app.adjust_recognized_class (
          p_source_kind, v_uw_head.source_id, v_uw_head.item_id,
          v_uw_cls.bucket, v_uw_cls.waste_reason, v_uw_cls.report_class,
          0, -v_uw_delta, v_uw_run.id, v_uw_run.t_change
        );
      end if;

      update app.dependent_operation_class_amounts
      set
        basis_amount = 0,
        required_amount = 0,
        posted_original_reclass_amount = 0,
        posted_current_date_reclass_amount = 0
      where
        operation_id = v_uw_head.id
        and bucket = v_uw_cls.bucket
        and waste_reason is not distinct from v_uw_cls.waste_reason
        and report_class is not distinct from v_uw_cls.report_class;
    end loop;

    if coalesce(v_uw_head.retained_qty, 0) > 0
    and v_uw_head.old_bucket is not null
    and v_uw_head.new_bucket is not null
    and v_uw_head.old_bucket is distinct from v_uw_head.new_bucket then
      update app.recognized_contribution c
      set quantity = c.quantity - v_uw_head.retained_qty
      where c.source_kind = p_source_kind
        and c.source_id = v_uw_head.source_id
        and c.item_id = v_uw_head.item_id
        and c.bucket = v_uw_head.new_bucket;

      insert into app.recognized_contribution (
        source_kind, source_id, item_id, bucket, quantity, amount
      ) values (
        p_source_kind, v_uw_head.source_id, v_uw_head.item_id, v_uw_head.old_bucket, v_uw_head.retained_qty, 0
      )
      on conflict (source_kind, source_id, item_id, bucket) do update set
        quantity = app.recognized_contribution.quantity + excluded.quantity;
    end if;

    update app.dependent_operation_heads
    set
      basis_qty = 0,
      retained_qty = 0,
      reclass_value = 0,
      cancelled_at = v_uw_run.t_change,
      cancelled_run_id = v_uw_run.id,
      last_run_id = v_uw_run.id,
      updated_at = v_uw_run.t_change
    where
      id = v_uw_head.id;

    perform app.invalidate_checkpoints_from (v_uw_head.item_id, v_uw_head.economic_at, 'closed_period');
  end loop;

  -- 2. Unwind active return heads (effective_receipt quantity & value, signed_source, cap_allocation).
  for v_uw_head in
    select h.*
    from app.dependent_operation_heads h
    where h.source_kind = p_source_kind
      and h.source_id = p_source_id
      and h.item_id = any (p_item_ids)
      and h.operation_kind = 'return'
      and h.cancelled_at is null
    order by h.id
  loop
    for v_pair in
      select ds.deficit_piece_id, ds.inflow_piece_id
      from app.stock_movements sm
      join app.accounting_piece_keys ik on ik.movement_id = sm.id
      join app.deficit_settlements ds on ds.inflow_piece_id = ik.id
      where sm.dependent_operation_id = v_uw_head.id
        and ds.settled_qty > 0
      order by ds.id
    loop
      select k.* into strict v_def_pk from app.accounting_piece_keys k where k.id = v_pair.deficit_piece_id;
      select k.* into strict v_inf_pk from app.accounting_piece_keys k where k.id = v_pair.inflow_piece_id;
      perform app.publish_settlement_target (v_uw_run, v_def_pk, v_inf_pk, 'inactive', 0, 0, 0, 0);
    end loop;

    select
      coalesce(sum(sm.quantity), 0),
      coalesce(max(sm.piece_position), 0),
      (
        pg_catalog.array_agg(sm.posting_bucket order by sm.id)
          filter (where sm.dependent_role = 'effective_receipt' and sm.quantity > 0)
      )[1]
    into v_rem_qty, v_uw_piece, v_phys_bucket
    from app.stock_movements sm
    where sm.dependent_operation_id = v_uw_head.id;

    v_rem_qty_posted := (v_rem_qty = 0);
    v_primary_bucket := null;

    for v_uw_cls in
      select c.*
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_uw_head.id
      order by
        (
          coalesce(c.posted_receipt_amount, 0) = 0
          and coalesce(c.posted_original_source_amount, 0) = 0
          and coalesce(c.posted_current_date_source_amount, 0) = 0
          and (
            coalesce(c.posted_cap_amount, 0) <> 0
            or coalesce(c.posted_current_date_cap_amount, 0) <> 0
          )
        ),
        (v_phys_bucket is not null and c.bucket is distinct from v_phys_bucket),
        (
          coalesce(c.posted_receipt_amount, 0) = 0
          and coalesce(c.posted_original_source_amount, 0) = 0
          and coalesce(c.posted_current_date_source_amount, 0) = 0
        ),
        (coalesce(c.posted_receipt_amount, 0) = 0),
        c.bucket,
        coalesce(c.waste_reason, ''),
        coalesce(c.report_class, '')
    loop
      v_is_cap_only := (
        coalesce(v_uw_cls.posted_receipt_amount, 0) = 0
        and coalesce(v_uw_cls.posted_original_source_amount, 0) = 0
        and coalesce(v_uw_cls.posted_current_date_source_amount, 0) = 0
        and (
          coalesce(v_uw_cls.posted_cap_amount, 0) <> 0
          or coalesce(v_uw_cls.posted_current_date_cap_amount, 0) <> 0
        )
      );

      if v_primary_bucket is null and not v_is_cap_only then
        v_primary_bucket := v_uw_cls.bucket;
      end if;

      for v_mode in
        select
          m.role_name,
          m.mode_name,
          m.posted_amt,
          m.carries_qty
        from (
          values
            ('effective_receipt', 'original_key', coalesce(v_uw_cls.posted_receipt_amount, 0::numeric(14, 2)), true),
            ('signed_source', 'original_key', coalesce(v_uw_cls.posted_original_source_amount, 0::numeric(14, 2)), false),
            ('signed_source', 'current_date_source', coalesce(v_uw_cls.posted_current_date_source_amount, 0::numeric(14, 2)), false),
            ('cap_allocation', 'cap_offset', coalesce(v_uw_cls.posted_cap_amount, 0::numeric(14, 2)), false),
            ('cap_allocation', 'current_date_cap_offset', coalesce(v_uw_cls.posted_current_date_cap_amount, 0::numeric(14, 2)), false)
        ) as m (role_name, mode_name, posted_amt, carries_qty)
      loop
        v_uw_delta := -v_mode.posted_amt;
        v_row_qty := 0;
        if v_mode.carries_qty and not v_rem_qty_posted then
          v_row_qty := -v_rem_qty;
          v_rem_qty_posted := true;
        end if;

        if v_uw_delta <> 0 or v_row_qty <> 0 then
          v_uw_piece := v_uw_piece + 1;
          v_row_unit := case
            when v_row_qty <> 0 then pg_catalog.abs(pg_catalog.round(v_uw_delta / v_row_qty, 6))
            else 0::numeric(20, 6)
          end;

          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_retire_batch, v_uw_head.item_id, 'closed_period'::app.movement_type, v_uw_head.economic_at,
            v_row_qty, v_row_unit, v_uw_delta, false, null, 'closed_period', v_uw_head.source_id, v_uw_cls.bucket,
            p_retire_batch,
            case
              when v_mode.role_name = 'cap_allocation' then null
              when v_uw_cls.bucket = 'waste' then 'waste'
              else 'sale'
            end,
            v_uw_head.event_position, v_uw_piece, v_uw_run.id,
            v_uw_head.id, v_mode.role_name, v_mode.mode_name,
            v_uw_cls.bucket, v_uw_cls.waste_reason, v_uw_cls.report_class
          ) returning id into v_uw_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_uw_move, p_retire_batch, p_source_kind, v_uw_head.source_id, p_waste_chain,
            v_uw_cls.waste_reason, v_uw_cls.report_class
          );
          insert into app.movement_attributions (movement_id, shift_id)
          values (v_uw_move, v_uw_head.pinned_shift_id);
          perform app.note_period_revision (
            v_uw_move, v_uw_head.pinned_shift_id, v_uw_cls.bucket, v_uw_delta, v_uw_head.item_id, p_retire_batch
          );
          if v_uw_delta <> 0
          and v_mode.role_name <> 'cap_allocation'
          and v_mode.mode_name not in ('cap_offset', 'current_date_cap_offset') then
            perform app.adjust_recognized_class (
              p_source_kind, v_uw_head.source_id, v_uw_head.item_id,
              v_uw_cls.bucket, v_uw_cls.waste_reason, v_uw_cls.report_class,
              0, -v_uw_delta, v_uw_run.id, v_uw_run.t_change
            );
          end if;
        end if;
      end loop;

      update app.dependent_operation_class_amounts
      set
        basis_amount = 0,
        required_amount = 0,
        posted_receipt_amount = 0,
        posted_original_source_amount = 0,
        posted_current_date_source_amount = 0,
        posted_cap_amount = 0,
        posted_current_date_cap_amount = 0
      where
        operation_id = v_uw_head.id
        and bucket = v_uw_cls.bucket
        and waste_reason is not distinct from v_uw_cls.waste_reason
        and report_class is not distinct from v_uw_cls.report_class;
    end loop;

    v_primary_bucket := coalesce(v_primary_bucket, v_phys_bucket);

    if v_rem_qty <> 0 and v_primary_bucket is not null then
      insert into app.recognized_contribution (
        source_kind, source_id, item_id, bucket, quantity, amount
      ) values (
        p_source_kind, v_uw_head.source_id, v_uw_head.item_id, v_primary_bucket, v_rem_qty, 0
      )
      on conflict (source_kind, source_id, item_id, bucket) do update set
        quantity = app.recognized_contribution.quantity + excluded.quantity;
    end if;

    update app.dependent_operation_heads
    set
      basis_qty = 0,
      effective_receipt_credit = 0,
      original_signed_source_credit = 0,
      certified_held_effect = 0,
      cap_allocation = 0,
      cancelled_at = v_uw_run.t_change,
      cancelled_run_id = v_uw_run.id,
      last_run_id = v_uw_run.id,
      updated_at = v_uw_run.t_change
    where
      id = v_uw_head.id;

    perform app.invalidate_checkpoints_from (v_uw_head.item_id, v_uw_head.economic_at, 'closed_period');
  end loop;

  -- 3. Unwind active Phase-3 true-addition closed_period movements owned by this source.
  for v_add in
    select
      sm.id,
      sm.item_id,
      sm.occurred_at,
      sm.quantity,
      sm.unit_cost,
      sm.total_cost,
      sm.closed_bucket,
      sm.closed_economic_kind,
      sm.posting_bucket,
      sm.posting_waste_reason,
      sm.posting_report_class,
      cps.reason_code,
      cps.report_class
    from app.closed_period_sources cps
    join app.stock_movements sm on sm.id = cps.movement_id
    where cps.source_kind = p_source_kind
      and cps.source_id = p_source_id
      and cps.unwinds_movement_id is null
      and sm.item_id = any (p_item_ids)
      and sm.movement_type = 'closed_period'::app.movement_type
      and sm.dependent_operation_id is null
      and sm.cover_inflow_movement_id is null
      and sm.cover_deficit_movement_id is null
      and sm.quantity < 0
      and not exists (
        select 1
        from app.closed_period_sources u
        where u.unwinds_movement_id = sm.id
          and u.unwinds_movement_id is not null
      )
    order by sm.id
  loop
    for v_pair in
      select distinct u.id, u.deficit_piece_id, u.inflow_piece_id
      from (
        select ds.id, ds.deficit_piece_id, ds.inflow_piece_id
        from app.accounting_piece_keys pk
        join app.deficit_settlements ds on ds.deficit_piece_id = pk.id
        where pk.movement_id = v_add.id
          and ds.settled_qty > 0
        union all
        select ds.id, ds.deficit_piece_id, ds.inflow_piece_id
        from app.accounting_piece_keys pk
        join app.deficit_settlements ds on ds.inflow_piece_id = pk.id
        where pk.movement_id = v_add.id
          and ds.settled_qty > 0
      ) u
      order by u.id
    loop
      select k.* into strict v_def_pk from app.accounting_piece_keys k where k.id = v_pair.deficit_piece_id;
      select k.* into strict v_inf_pk from app.accounting_piece_keys k where k.id = v_pair.inflow_piece_id;
      perform app.publish_settlement_target (v_uw_run, v_def_pk, v_inf_pk, 'inactive', 0, 0, 0, 0);
    end loop;

    v_add_net_val := v_add.total_cost + coalesce(
      (
        select sum(ca.total_cost)
        from app.stock_movements ca
        where ca.adjusts_movement_id = v_add.id
          and ca.movement_type = 'cost_adjustment'::app.movement_type
          and ca.settlement_event_id is null
      ),
      0
    );
    v_add_bucket := coalesce(v_add.posting_bucket, v_add.closed_bucket);

    select ma.shift_id
    into v_add_shift
    from app.movement_attributions ma
    where ma.movement_id = v_add.id;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
      closed_economic_kind, accounting_run_id,
      posting_bucket, posting_waste_reason, posting_report_class
    ) values (
      p_retire_batch, v_add.item_id, 'closed_period'::app.movement_type, v_add.occurred_at,
      -v_add.quantity, v_add.unit_cost, -v_add_net_val, false, null, 'closed_period', p_source_id,
      v_add_bucket, p_retire_batch, v_add.closed_economic_kind, v_uw_run.id,
      v_add_bucket, coalesce(v_add.posting_waste_reason, v_add.reason_code),
      coalesce(v_add.posting_report_class, v_add.report_class)
    ) returning id into v_uw_move;

    insert into app.closed_period_sources (
      movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class,
      unwinds_movement_id
    ) values (
      v_uw_move, p_retire_batch, p_source_kind, p_source_id, p_waste_chain,
      coalesce(v_add.posting_waste_reason, v_add.reason_code),
      coalesce(v_add.posting_report_class, v_add.report_class),
      v_add.id
    );
    insert into app.movement_attributions (movement_id, shift_id)
    values (v_uw_move, v_add_shift);
    perform app.note_period_revision (
      v_uw_move, v_add_shift, v_add_bucket, -v_add_net_val, v_add.item_id, p_retire_batch
    );
    perform app.adjust_recognized_class (
      p_source_kind, p_source_id, v_add.item_id,
      v_add_bucket, coalesce(v_add.posting_waste_reason, v_add.reason_code),
      coalesce(v_add.posting_report_class, v_add.report_class),
      v_add.quantity, v_add_net_val, v_uw_run.id, v_uw_run.t_change
    );

    perform app.invalidate_checkpoints_from (v_add.item_id, v_add.occurred_at, 'closed_period');
  end loop;

  delete from app.source_classification_intervals sci
  where sci.source_kind = p_source_kind
    and sci.source_id = p_source_id
    and sci.item_id = any (p_item_ids);
end;
$$;

revoke all on function app.unwind_source_effects (text, text, uuid[], uuid, uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_closed_order_difference (
  p_order_id text,
  p_requirements jsonb,
  p_bucket text,
  p_economic text,
  p_cause uuid default null
) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_cause uuid;
  v_elem jsonb;
  v_item uuid;
  v_qty numeric(20, 6);
  v_rec_qty numeric(20, 6);
  v_needs jsonb := '[]'::jsonb;
  v_missing boolean := false;
  v_piece integer := 0;
  v_posted boolean := false;
  v_res record;
  v_prior bigint;
  v_row record;
  v_items uuid[] := '{}'::uuid[];
  v_report text := case when p_bucket = 'waste' then 'prepared_waste' end;
begin
  perform app.assert_ledger_lock_held ();

  v_cause := coalesce(p_cause, pg_catalog.gen_random_uuid ());
  if (app.current_accounting_posting ()).id is null then
    perform app.lock_owner_sync_shares ();
    v_posting_token := app.open_accounting_posting('post_closed_order_difference', v_cause, 'order', p_order_id, null, v_report);
  end if;

  -- Pre-validate cost basis for any true addition before posting any item.
  for v_elem in
    select elem.value
    from pg_catalog.jsonb_array_elements(coalesce(p_requirements, '[]'::jsonb)) as elem (value)
  loop
    v_item := (v_elem ->> 'stock_item_id')::uuid;
    v_qty := (v_elem ->> 'quantity')::numeric;

    if v_item is null or v_qty is null or v_qty = 0 then
      continue;
    end if;

    select coalesce(sum(contribution.quantity), 0)
    into v_rec_qty
    from app.recognized_contribution contribution
    where contribution.source_kind = 'order'
      and contribution.source_id = p_order_id
      and contribution.item_id = v_item;

    if v_qty > v_rec_qty and app.closed_unit_cost (v_item) is null then
      v_missing := true;
      exit;
    end if;

    v_needs := v_needs || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('item_id', v_item, 'qty', v_qty)
    );
  end loop;

  if v_missing then
    raise exception 'missing_cost_basis'
      using errcode = 'P0001',
      detail = 'missing_cost_basis';
  end if;

  for v_elem in
    select elem.value
    from pg_catalog.jsonb_array_elements(v_needs) as elem (value)
  loop
    v_item := (v_elem ->> 'item_id')::uuid;
    v_qty := (v_elem ->> 'qty')::numeric;

    select sm.id
    into v_prior
    from app.order_cost_movement_links link
    join app.stock_movements sm on sm.id = link.movement_id
    left join app.provisional_deficits deficit
      on deficit.movement_id = sm.id and deficit.qty_uncovered > 0
    where link.order_id = p_order_id
      and sm.item_id = v_item
      and sm.quantity < 0
    order by deficit.movement_id is null, sm.id
    limit 1;

    select r.posted, r.next_piece
    into strict v_res
    from app.apply_dependent_source_change (
      v_cause, 'order', p_order_id, v_item, v_qty,
      p_bucket, p_economic, null, v_report, null, v_prior, v_piece
    ) r;

    v_piece := v_res.next_piece;
    if v_res.posted then
      v_posted := true;
      v_items := v_items || v_item;
    end if;
  end loop;

  for v_row in
    select distinct contribution.item_id
    from app.recognized_contribution contribution
    where contribution.source_kind = 'order'
      and contribution.source_id = p_order_id
      and (contribution.quantity <> 0 or contribution.amount <> 0)
      and not exists (
        select 1
        from pg_catalog.jsonb_array_elements(v_needs) as need (value)
        where (need.value ->> 'item_id')::uuid = contribution.item_id
      )
    order by contribution.item_id
  loop
    select sm.id
    into v_prior
    from app.order_cost_movement_links link
    join app.stock_movements sm on sm.id = link.movement_id
    left join app.provisional_deficits deficit
      on deficit.movement_id = sm.id and deficit.qty_uncovered > 0
    where link.order_id = p_order_id
      and sm.item_id = v_row.item_id
      and sm.quantity < 0
    order by deficit.movement_id is null, sm.id
    limit 1;

    select r.posted, r.next_piece
    into strict v_res
    from app.apply_dependent_source_change (
      v_cause, 'order', p_order_id, v_row.item_id, 0,
      p_bucket, p_economic, null, v_report, null, v_prior, v_piece
    ) r;

    v_piece := v_res.next_piece;
    if v_res.posted then
      v_posted := true;
      v_items := v_items || v_row.item_id;
    end if;
  end loop;

  if v_posted and p_cause is null then
    perform app.finish_closed_cause (
      v_cause,
      (
        select coalesce(pg_catalog.array_agg(distinct item_id), '{}'::uuid[])
        from pg_catalog.unnest(v_items) as item (item_id)
      )
    );
  end if;

  if v_posted then
    perform app.finish_accounting_posting(v_posting_token);
    return v_cause;
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return null;
end;
$$;

comment on function app.post_closed_order_difference (text, jsonb, text, text, uuid) is 'Post the difference between an order''s required contribution and the contribution already recognized via canonical dependent operations. The original rows stay. A full return uses an empty requirement list.';

revoke all on function app.post_closed_order_difference (text, jsonb, text, text, uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.apply_closed_waste_delta (
  p_predecessor bigint,
  p_lines jsonb,
  p_void boolean,
  p_reason text
) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_root bigint;
  v_cause uuid := pg_catalog.gen_random_uuid ();
  v_elem jsonb;
  v_item uuid;
  v_qty numeric(20, 6);
  v_rec_qty numeric(20, 6);
  v_needs jsonb := '[]'::jsonb;
  v_piece integer := 0;
  v_posted boolean := false;
  v_res record;
  v_prior bigint;
  v_row record;
  v_items uuid[] := '{}'::uuid[];
  v_old_reason text;
  v_chain uuid;
  v_posting_token uuid;
begin
  perform app.assert_ledger_write_allowed ();

  v_root := app.waste_document_root (p_predecessor);

  if (app.current_accounting_posting ()).id is null then
    perform app.lock_owner_sync_shares ();
    v_posting_token := app.open_accounting_posting('apply_closed_waste_delta', v_cause, 'waste', v_root::text, p_reason, 'manual');
  end if;

  select document.reason_code, root.request_id
  into v_old_reason, v_chain
  from app.waste_documents document
  join app.waste_documents root on root.id = v_root
  where document.id = p_predecessor;

  if not p_void then
    for v_elem in
      select elem.value
      from pg_catalog.jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) as elem (value)
    loop
      v_item := (v_elem ->> 'item_id')::uuid;
      v_qty := (v_elem ->> 'base_quantity')::numeric;

      if v_item is null or v_qty is null or v_qty = 0 then
        continue;
      end if;

      select coalesce(sum(contribution.quantity), 0)
      into v_rec_qty
      from app.recognized_contribution contribution
      where contribution.source_kind = 'waste'
        and contribution.source_id = v_root::text
        and contribution.item_id = v_item;

      if v_qty > v_rec_qty and app.closed_unit_cost (v_item) is null then
        raise exception 'missing_cost_basis'
          using errcode = 'P0001',
          detail = 'missing_cost_basis';
      end if;

      v_needs := v_needs || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('item_id', v_item, 'qty', v_qty)
      );
    end loop;
  end if;

  for v_elem in
    select elem.value
    from pg_catalog.jsonb_array_elements(v_needs) as elem (value)
  loop
    v_item := (v_elem ->> 'item_id')::uuid;
    v_qty := (v_elem ->> 'qty')::numeric;

    select sm.id
    into v_prior
    from app.accounting_piece_keys pk
    join app.stock_movements sm on sm.id = pk.movement_id
    left join app.provisional_deficits deficit
      on deficit.movement_id = sm.id and deficit.qty_uncovered > 0
    where pk.source_kind = 'waste'
      and pk.source_id = v_root::text
      and pk.item_id = v_item
      and sm.quantity < 0
    order by deficit.movement_id is null, sm.id
    limit 1;

    select r.posted, r.next_piece
    into strict v_res
    from app.apply_dependent_source_change (
      v_cause, 'waste', v_root::text, v_item, v_qty,
      'waste', 'waste', p_reason, 'manual', v_chain, v_prior, v_piece
    ) r;

    v_piece := v_res.next_piece;
    if v_res.posted then
      v_posted := true;
      v_items := v_items || v_item;
    end if;
  end loop;

  for v_row in
    select distinct contribution.item_id
    from app.recognized_contribution contribution
    where contribution.source_kind = 'waste'
      and contribution.source_id = v_root::text
      and (contribution.quantity <> 0 or contribution.amount <> 0)
      and not exists (
        select 1
        from pg_catalog.jsonb_array_elements(v_needs) as need (value)
        where (need.value ->> 'item_id')::uuid = contribution.item_id
      )
    order by contribution.item_id
  loop
    select sm.id
    into v_prior
    from app.accounting_piece_keys pk
    join app.stock_movements sm on sm.id = pk.movement_id
    left join app.provisional_deficits deficit
      on deficit.movement_id = sm.id and deficit.qty_uncovered > 0
    where pk.source_kind = 'waste'
      and pk.source_id = v_root::text
      and pk.item_id = v_row.item_id
      and sm.quantity < 0
    order by deficit.movement_id is null, sm.id
    limit 1;

    select r.posted, r.next_piece
    into strict v_res
    from app.apply_dependent_source_change (
      v_cause, 'waste', v_root::text, v_row.item_id, 0,
      'waste', 'waste', coalesce(p_reason, v_old_reason), 'manual', v_chain, v_prior, v_piece
    ) r;

    v_piece := v_res.next_piece;
    if v_res.posted then
      v_posted := true;
      v_items := v_items || v_row.item_id;
    end if;
  end loop;

  if v_posted then
    perform app.finish_closed_cause (
      v_cause,
      (
        select coalesce(pg_catalog.array_agg(distinct item_id), '{}'::uuid[])
        from pg_catalog.unnest(v_items) as item (item_id)
      )
    );
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return v_cause;
end;
$$;

comment on function app.apply_closed_waste_delta (bigint, jsonb, boolean, text) is 'Correction or cancellation of a waste document dated before the window via canonical dependent operations. Original waste rows stay. A no-value correction still returns a batch id.';

revoke all on function app.apply_closed_waste_delta (bigint, jsonb, boolean, text)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.post_accumulated_closed_span (p_span_id bigint, p_order_ids text[] default null) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_order record;
  v_res jsonb;
  v_batch uuid;
  v_detail text;
  v_cause uuid := pg_catalog.gen_random_uuid ();
begin
  perform app.assert_ledger_lock_held ();

  if not exists (
    select
      1
    from
      app.closed_span_orders accumulated
    where
      accumulated.span_id = p_span_id
      and accumulated.cause_id is null
      and (
        p_order_ids is null
        or accumulated.order_id = any (p_order_ids)
      )
  ) then
    return;
  end if;

  v_posting_token := app.open_accounting_posting('post_accumulated_closed_span', v_cause);

  for v_order in
    select
      accumulated.order_id
    from
      app.closed_span_orders accumulated
    where
      accumulated.span_id = p_span_id
      and accumulated.cause_id is null
      and (
        p_order_ids is null
        or accumulated.order_id = any (p_order_ids)
      )
    order by
      accumulated.ordered_at,
      accumulated.order_id
  loop
    -- The order poster already nets confirmed returns, picks the bucket,
    -- and returns a removed item. A missing basis rolls that order back.
    begin
      perform pg_catalog.set_config('app.span_cause', v_cause::text, true);

      v_res := app.process_order_accounting (
        v_order.order_id,
        pg_catalog.gen_random_uuid (),
        1
      );
    exception
      when sqlstate 'P0001' then
        get stacked diagnostics v_detail = pg_exception_detail;

        if v_detail is distinct from 'missing_cost_basis' then
          raise;
        end if;

        v_res := pg_catalog.jsonb_build_object(
          'outcome',
          'blocked',
          'reason',
          'missing_cost_basis'
        );
    end;

    if v_res ->> 'outcome' in ('applied', 'unchanged', 'none')
    and v_res ->> 'reason' is distinct from 'no_input' then
      v_batch := null;

      if v_res ? 'application_id' then
        select
          posted.posting_batch
        into v_batch
        from
          app.order_cost_applications posted
        where
          posted.id = (v_res ->> 'application_id')::bigint;
      end if;

      update app.closed_span_orders accumulated
      set
        cause_id = coalesce(v_batch, pg_catalog.gen_random_uuid ())
      where
        accumulated.span_id = p_span_id
        and accumulated.order_id = v_order.order_id;
    else
      perform app.enqueue_accounting_event (
        v_order.order_id,
        'config_span',
        'span:' || p_span_id::text || ':' || v_order.order_id,
        null,
        p_span_id
      );
    end if;
  end loop;

  -- One finish for the shared cause. Settling the same cause twice is a
  -- critical recompute, so the orders post first and the walk runs once.
  if exists (
    select
      1
    from
      app.stock_movements posted
    where
      posted.closed_cause_id = v_cause
  ) then
    perform app.finish_closed_cause (
      v_cause,
      (
        select
          coalesce(pg_catalog.array_agg(distinct posted.item_id), '{}'::uuid[])
        from
          app.stock_movements posted
        where
          posted.closed_cause_id = v_cause
      )
    );
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  perform pg_catalog.set_config('app.span_cause', '', true);
end;
$$;

comment on function app.post_accumulated_closed_span (bigint, text[]) is 'Post one slice of a configuration span. Pass the slice''s order ids so a later slice does not evaluate orders an earlier committed slice already published. An order that is not ready stays on the ordinary queue and is not marked done.';

revoke all on function app.post_accumulated_closed_span (bigint, text[])
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.run_accounting_work (
  p_attempt_id uuid,
  p_limit integer,
  p_order_id text default null,
  p_work_generation integer default null
) returns jsonb language plpgsql volatile security definer
set
  search_path = ''
set
  statement_timeout = '6s'
set
  lock_timeout = '250ms' as $$
declare
  v_order text;
  v_h0 record;
  v_cur_new boolean;
  v_inserted integer;
  v_span record;
  v_span_orders text[];
  v_span_times timestamptz[];
  v_work_at timestamptz;
  v_work_window timestamptz;
  v_pid integer;
  v_xid xid8;
  v_n integer;
  v_result jsonb;
  v_gen integer;
  v_processed integer := 0;
  v_applied integer := 0;
  v_unchanged integer := 0;
  v_incomplete integer := 0;
  v_none integer := 0;
  v_blocked_count integer := 0;
  v_pending_count integer := 0;
  v_failed integer := 0;
  v_critical jsonb := null;
  v_sqlstate text;
  v_msg text;
  v_detail text;
  v_reason text;
  v_blocked uuid[];
  v_remaining integer;
  v_head record;
  v_status text;
  v_slice integer;
begin
  perform app.assert_pos_write_allowed ();

  if p_attempt_id is null then
    raise exception 'attempt id is required'
      using errcode = '22023';
  end if;

  if p_limit is null
  or p_limit < 1
  or p_limit > 10 then
    raise exception 'limit must be between 1 and 10'
      using errcode = '22023';
  end if;

  if (p_order_id is null) is distinct from (p_work_generation is null)
  or (
    p_order_id is not null
    and (
      pg_catalog.btrim (p_order_id) = ''
      or p_work_generation < 1
    )
  ) then
    raise exception 'order id and work generation are given together'
      using errcode = '22023';
  end if;

  if not exists (
    select
      1
    from
      app.inventory_activation
  ) then
    return pg_catalog.jsonb_build_object('status', 'not_activated');
  end if;

  if not pg_catalog.pg_try_advisory_xact_lock (7342750000000000001::bigint) then
    return pg_catalog.jsonb_build_object('status', 'busy');
  end if;

  begin
    lock table app.pos_sync_runs in share mode;
  exception
    when lock_not_available then
      return pg_catalog.jsonb_build_object('status', 'sync_running');
  end;

  if exists (
    select
      1
    from
      app.pos_sync_runs r
    where
      r.status = 'running'
  ) then
    return pg_catalog.jsonb_build_object('status', 'sync_running');
  end if;

  begin
    lock table app.pos_shifts in share mode;
  exception
    when lock_not_available then
      return pg_catalog.jsonb_build_object('status', 'busy');
  end;

  -- The one order this call may process is named before anything else runs.
  -- Work the slice below enqueues is left for the next call, so a failure of
  -- this call can only belong to the order the caller was told about.
  select
    p.order_id,
    p.eff_generation
  into v_h0
  from
    app.accounting_pending_orders (1) p;

  if p_order_id is not null
  and (
    v_h0.order_id is distinct from p_order_id
    or v_h0.eff_generation is distinct from p_work_generation
  ) then
    return pg_catalog.jsonb_build_object(
      'status',
      'stale',
      'head',
      case
        when v_h0.order_id is null then null
        else pg_catalog.jsonb_build_object(
          'order_id',
          v_h0.order_id,
          'work_generation',
          v_h0.eff_generation
        )
      end
    );
  end if;

  -- Only a call that names its order processes one. A call that names none is
  -- maintenance: it expands a span slice and returns the head, so every order
  -- that is processed has a caller who can report its failure.
  v_order := p_order_id;

  -- Capture one post-lock instant for the entire run_accounting_work call
  -- (both span slice classification/publication and queued order posting).
  v_pid := pg_catalog.pg_backend_pid ();
  v_xid := pg_catalog.pg_current_xact_id ();
  v_work_at := coalesce(app.test_clock_pin (), pg_catalog.clock_timestamp ());
  v_work_window := app.restatement_window_start (v_work_at);

  delete from ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id <> v_xid;

  update ledger_scratch.accounting_run_context ctx
  set
    work_t_change = v_work_at
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid
    and not ctx.active;

  if not found then
    insert into
      ledger_scratch.accounting_run_context (
        backend_pid,
        xact_id,
        run_token,
        entry_point,
        phase,
        t_change,
        window_start,
        historical_authorized,
        active,
        work_t_change
      )
    values
      (
        v_pid,
        v_xid,
        pg_catalog.gen_random_uuid (),
        'run_accounting_work',
        'authorize',
        v_work_at,
        v_work_window,
        false,
        false,
        v_work_at
      );
  end if;

  -- One bounded slice of one rederive span. Tests may lower the bound.
  v_slice := 100;

  if coalesce(
    pg_catalog.current_setting('app.span_slice_limit', true),
    ''
  ) ~ '^[0-9]+$' then
    v_slice := least(
      100,
      greatest(
        1,
        pg_catalog.current_setting('app.span_slice_limit', true)::integer
      )
    );
  end if;

  -- One bounded slice of one rederive span, by keyset.
  select
    sp.*
  into v_span
  from
    app.accounting_rederive_spans sp
  where
    sp.completed_at is null
  order by
    sp.id
  limit
    1
  for update;

  if found then
    select
      coalesce(
        pg_catalog.array_agg(
          b.order_id
          order by
            b.ordered_at,
            b.order_id
        ),
        '{}'::text[]
      ),
      coalesce(
        pg_catalog.array_agg(
          b.ordered_at
          order by
            b.ordered_at,
            b.order_id
        ),
        '{}'::timestamptz[]
      )
    into
      v_span_orders,
      v_span_times
    from
      (
        select
          s.ordered_at,
          s.order_id
        from
          app.pos_order_snapshots s
        where
          s.ordered_at >= v_span.effective_from
          and (
            v_span.effective_to is null
            or s.ordered_at < v_span.effective_to
          )
          and (
            v_span.cursor_ordered_at is null
            or (s.ordered_at, s.order_id) > (v_span.cursor_ordered_at, v_span.cursor_order_id)
          )
          and s.id = (
            select
              i.snapshot_id
            from
              app.pos_cost_inputs i
            where
              i.order_id = s.order_id
            order by
              i.input_revision desc
            limit
              1
          )
        order by
          s.ordered_at,
          s.order_id
        limit
          v_slice
      ) b;

    v_n := coalesce(pg_catalog.cardinality (v_span_orders), 0);

    insert into
      app.closed_span_orders (span_id, order_id, ordered_at)
    select
      v_span.id,
      v_span_orders[slice.idx],
      v_span_times[slice.idx]
    from
      pg_catalog.generate_subscripts(v_span_orders, 1) as slice (idx)
    where
      v_span_times[slice.idx] < v_work_window
    on conflict (span_id, order_id) do nothing;

    perform app.enqueue_accounting_event (
      v_span_orders[slice.idx],
      'config_span',
      'span:' || v_span.id::text || ':' || v_span_orders[slice.idx],
      null,
      v_span.id
    )
    from
      pg_catalog.generate_subscripts(v_span_orders, 1) as slice (idx)
    where
      v_span_times[slice.idx] >= v_work_window
    order by
      v_span_orders[slice.idx];

    -- Publish this slice before the cursor moves, in this same transaction.
    -- post_accumulated_closed_span opens a run only when closed rows exist,
    -- reusing v_work_at from accounting_run_context.
    perform app.post_accumulated_closed_span (v_span.id, v_span_orders);
    perform app.maybe_mark_activation_loaded ();

    update app.accounting_rederive_spans sp
    set
      orders_enqueued = sp.orders_enqueued + v_n,
      cursor_ordered_at = case
        when v_n > 0 then v_span_times[v_n]
        else sp.cursor_ordered_at
      end,
      cursor_order_id = case
        when v_n > 0 then v_span_orders[v_n]
        else sp.cursor_order_id
      end,
      completed_at = case
        when v_n < v_slice then pg_catalog.clock_timestamp ()
        else null
      end
    where
      sp.id = v_span.id;
  end if;

  if v_order is not null then
    insert into
      app.accounting_work_state (order_id)
    values
      (v_order)
    on conflict (order_id) do nothing;

    insert into
      app.order_cost_state (order_id)
    values
      (v_order)
    on conflict (order_id) do nothing;

    perform 1
    from
      app.accounting_work_state ws
    where
      ws.order_id = v_order
    for update;

    perform 1
    from
      app.order_cost_state h
    where
      h.order_id = v_order
    for update;

    -- The slice may have added an event to this order: take the generation
    -- as it is now.
    select
      pe.has_new,
      pe.eff_generation
    into
      v_cur_new,
      v_gen
    from
      app.accounting_order_pending (v_order) pe;
  end if;

  if v_gen is not null then
    if v_cur_new then
      update app.accounting_work_events e
      set
        work_generation = v_gen
      where
        e.order_id = v_order
        and e.work_generation is null
        and (
          exists (
            select
              1
            from
              app.activation_history_loaded
          )
          or exists (
            select
              1
            from
              app.activation_history_posted posted
            where
              posted.order_id = v_order
          )
          or not exists (
            select
              1
            from
              app.activation_history_input frozen
            where
              frozen.order_id = v_order
          )
          or e.cost_input_id = (
            select
              frozen.cost_input_id
            from
              app.activation_history_input frozen
            where
              frozen.order_id = v_order
          )
          or e.cost_input_id is null
        );

      update app.accounting_work_state ws
      set
        work_generation = v_gen,
        attempts = 0,
        failed_at = null,
        updated_at = pg_catalog.clock_timestamp ()
      where
        ws.order_id = v_order;
    end if;

    begin
      v_result := app.process_order_accounting (v_order, p_attempt_id, v_gen);

      select
        coalesce(
          pg_catalog.array_agg(b.value::uuid),
          '{}'::uuid[]
        )
      into v_blocked
      from
        pg_catalog.jsonb_array_elements_text(
          coalesce(v_result -> 'blocked_item_ids', '[]'::jsonb)
        ) as b (value);

      update app.accounting_work_state ws
      set
        attempts = 0,
        failed_at = null,
        last_outcome = v_result ->> 'outcome',
        last_reason = v_result ->> 'reason',
        blocked_item_ids = v_blocked,
        last_error_code = null,
        updated_at = pg_catalog.clock_timestamp ()
      where
        ws.order_id = v_order;

      update app.accounting_work_events e
      set
        processed_at = pg_catalog.clock_timestamp ()
      where
        e.order_id = v_order
        and e.work_generation is not null
        and e.work_generation <= v_gen
        and e.processed_at is null;

      -- Evidence that this call committed, for every outcome (blocked and
      -- disposition_pending leave no receipt).
      insert into
        app.accounting_work_completions (
          attempt_id,
          order_id,
          work_generation,
          outcome,
          application_id
        )
      values
        (
          p_attempt_id,
          v_order,
          v_gen,
          v_result ->> 'outcome',
          (v_result ->> 'application_id')::bigint
        )
      on conflict (attempt_id) do nothing;

      if v_result ->> 'outcome' = 'applied'
      and v_result ->> 'receipt_kind' = 'posting' then
        perform app.maybe_mark_activation_loaded ();
      end if;

      v_processed := v_processed + 1;

      case v_result ->> 'outcome'
        when 'applied' then v_applied := v_applied + 1;
        when 'unchanged' then v_unchanged := v_unchanged + 1;
        when 'incomplete' then v_incomplete := v_incomplete + 1;
        when 'none' then v_none := v_none + 1;
        when 'blocked' then v_blocked_count := v_blocked_count + 1;
        when 'disposition_pending' then v_pending_count := v_pending_count + 1;
        else null;
      end case;
    exception
      when others then
        get stacked diagnostics v_sqlstate = returned_sqlstate,
        v_msg = message_text,
        v_detail = pg_exception_detail;

        v_reason := case
          when v_sqlstate = '22023'
          and v_msg = 'recompute result is out of range'
          and v_detail = 'recompute_limit' then 'recompute_limit'
          when v_sqlstate = '22023'
          and v_msg = 'recompute result is out of range'
          and v_detail = 'critical' then 'critical'
          else 'error'
        end;

        insert into
          app.accounting_work_attempts (
            order_id,
            work_generation,
            attempt_id,
            kind,
            sqlstate,
            reason
          )
        values
          (
            v_order,
            v_gen,
            p_attempt_id,
            'caught',
            v_sqlstate,
            v_reason
          )
        on conflict do nothing;

        get diagnostics v_inserted = row_count;

        -- A repeated attempt id is charged once.
        if v_inserted = 1 then
          update app.accounting_work_state ws
          set
            attempts = ws.attempts + 1,
            failed_at = case
              when v_reason = 'recompute_limit' then pg_catalog.clock_timestamp ()
              when ws.attempts + 1 >= 5 then pg_catalog.clock_timestamp ()
              else ws.failed_at
            end,
            last_reason = v_reason,
            last_error_code = v_sqlstate,
            updated_at = pg_catalog.clock_timestamp ()
          where
            ws.order_id = v_order;
        end if;

        v_failed := v_failed + 1;

        if v_reason = 'critical' then
          v_critical := pg_catalog.jsonb_build_object(
            'order_id',
            v_order,
            'work_generation',
            v_gen
          );
        end if;
    end;
  end if;

  select
    p.order_id,
    p.eff_generation
  into v_head
  from
    app.accounting_pending_orders (1) p;

  select
    stats.eligible_count
  into v_remaining
  from
    app.accounting_queue_stats stats
  where
    stats.id = 1;

  v_status := case
    when v_critical is not null then 'critical'
    when v_processed = 0
    and v_failed = 0
    and v_head.order_id is null
    and not exists (
      select
        1
      from
        app.accounting_rederive_spans sp
      where
        sp.completed_at is null
    ) then 'empty'
    else 'processed'
  end;

  -- The attempt's progress is part of this transaction, including a
  -- maintenance call that names no order. A lost reply can still see it.
  insert into
    app.accounting_attempt_progress (attempt_id, status)
  values
    (p_attempt_id, v_status)
  on conflict (attempt_id) do nothing;

  update ledger_scratch.accounting_run_context ctx
  set
    work_t_change = null
  where
    ctx.backend_pid = v_pid
    and ctx.xact_id = v_xid;

  return pg_catalog.jsonb_build_object(
    'status',
    v_status,
    'processed',
    v_processed,
    'applied',
    v_applied,
    'unchanged',
    v_unchanged,
    'incomplete',
    v_incomplete,
    'none',
    v_none,
    'blocked',
    v_blocked_count,
    'disposition_pending',
    v_pending_count,
    'failed',
    v_failed,
    'remaining',
    v_remaining,
    'head',
    case
      when v_head.order_id is null then null
      else pg_catalog.jsonb_build_object(
        'order_id',
        v_head.order_id,
        'work_generation',
        v_head.eff_generation
      )
    end,
    'critical',
    v_critical
  );
end;
$$;

create function app.recover_accounting_attempt (p_attempt_id uuid) returns jsonb language plpgsql volatile security definer
set
  search_path = '' as $$
begin
  perform app.assert_pos_write_allowed ();

  if p_attempt_id is null then
    raise exception 'attempt id is required'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      app.accounting_attempt_progress progress
    where
      progress.attempt_id = p_attempt_id
  )
  or exists (
    select
      1
    from
      app.accounting_work_completions done
    where
      done.attempt_id = p_attempt_id
  ) then
    return pg_catalog.jsonb_build_object('status', 'committed');
  end if;

  return pg_catalog.jsonb_build_object('status', 'absent');
end;
$$;

comment on function app.recover_accounting_attempt (uuid) is 'Whether a worker attempt committed. A maintenance call names no order, so its progress row is the record a lost reply recovers.';

revoke all on function app.recover_accounting_attempt (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

grant
execute on function app.recover_accounting_attempt (uuid) to authenticated,
service_role;

create or replace function app.record_accounting_call_failure (
  p_attempt_id uuid,
  p_order_id text,
  p_work_generation integer
) returns jsonb language plpgsql volatile security definer
set
  search_path = ''
set
  lock_timeout = '250ms' as $$
declare
  v_pending record;
  v_inserted integer;
begin
  perform app.assert_pos_write_allowed ();

  if p_attempt_id is null
  or p_order_id is null
  or pg_catalog.btrim (p_order_id) = ''
  or p_work_generation is null
  or p_work_generation < 1 then
    raise exception 'attempt id, order id and work generation are required'
      using errcode = '22023';
  end if;

  if not pg_catalog.pg_try_advisory_xact_lock (7342750000000000001::bigint) then
    return pg_catalog.jsonb_build_object('status', 'busy');
  end if;

  -- A repeated report of the same call counts once.
  if exists (
    select
      1
    from
      app.accounting_work_attempts t
    where
      t.attempt_id = p_attempt_id
  ) then
    return pg_catalog.jsonb_build_object('status', 'duplicate');
  end if;

  -- The call committed and only its reply was lost.
  if exists (
    select
      1
    from
      app.accounting_work_completions c
    where
      c.attempt_id = p_attempt_id
  )
  or exists (
    select
      1
    from
      app.accounting_attempt_progress progress
    where
      progress.attempt_id = p_attempt_id
  ) then
    return pg_catalog.jsonb_build_object('status', 'committed');
  end if;

  select
    pe.has_new,
    pe.eff_generation
  into v_pending
  from
    app.accounting_order_pending (p_order_id) pe;

  if v_pending.eff_generation is null then
    return pg_catalog.jsonb_build_object('status', 'no_work');
  end if;

  if v_pending.eff_generation is distinct from p_work_generation then
    return pg_catalog.jsonb_build_object('status', 'stale');
  end if;

  insert into
    app.accounting_work_state (order_id)
  values
    (p_order_id)
  on conflict (order_id) do nothing;

  perform 1
  from
    app.accounting_work_state ws
  where
    ws.order_id = p_order_id
  for update;

  if v_pending.has_new then
    update app.accounting_work_events e
    set
      work_generation = v_pending.eff_generation
    where
      e.order_id = p_order_id
      and e.work_generation is null;

    update app.accounting_work_state ws
    set
      work_generation = v_pending.eff_generation,
      attempts = 0,
      failed_at = null
    where
      ws.order_id = p_order_id;
  end if;

  insert into
    app.accounting_work_attempts (
      order_id,
      work_generation,
      attempt_id,
      kind,
      sqlstate,
      reason
    )
  values
    (
      p_order_id,
      v_pending.eff_generation,
      p_attempt_id,
      'escaped',
      null,
      'escaped'
    )
  on conflict do nothing;

  get diagnostics v_inserted = row_count;

  if v_inserted = 1 then
    update app.accounting_work_state ws
    set
      attempts = ws.attempts + 1,
      failed_at = case
        when ws.attempts + 1 >= 5 then pg_catalog.clock_timestamp ()
        else ws.failed_at
      end,
      last_reason = 'escaped',
      last_error_code = null,
      updated_at = pg_catalog.clock_timestamp ()
    where
      ws.order_id = p_order_id;
  end if;

  return pg_catalog.jsonb_build_object(
    'status',
    case
      when v_inserted = 1 then 'recorded'
      else 'duplicate'
    end,
    'order_id',
    p_order_id,
    'work_generation',
    v_pending.eff_generation
  );
end;
$$;

create or replace function app.record_accounting_recompute_timeout (
  p_attempt_id uuid,
  p_order_id text,
  p_work_generation integer
) returns jsonb language plpgsql volatile security definer
set
  search_path = ''
set
  lock_timeout = '250ms' as $$
declare
  v_pending record;
  v_inserted integer;
begin
  perform app.assert_pos_write_allowed ();

  if p_attempt_id is null
  or p_order_id is null
  or pg_catalog.btrim (p_order_id) = ''
  or p_work_generation is null
  or p_work_generation < 1 then
    raise exception 'attempt id, order id and work generation are required'
      using errcode = '22023';
  end if;

  if not pg_catalog.pg_try_advisory_xact_lock (7342750000000000001::bigint) then
    return pg_catalog.jsonb_build_object('status', 'busy');
  end if;

  -- A repeated report of the same call counts once.
  if exists (
    select
      1
    from
      app.accounting_work_attempts t
    where
      t.attempt_id = p_attempt_id
  ) then
    return pg_catalog.jsonb_build_object('status', 'duplicate');
  end if;

  -- The call committed and only its reply was lost.
  if exists (
    select
      1
    from
      app.accounting_work_completions c
    where
      c.attempt_id = p_attempt_id
  )
  or exists (
    select
      1
    from
      app.accounting_attempt_progress progress
    where
      progress.attempt_id = p_attempt_id
  ) then
    return pg_catalog.jsonb_build_object('status', 'committed');
  end if;

  select
    pe.has_new,
    pe.eff_generation
  into v_pending
  from
    app.accounting_order_pending (p_order_id) pe;

  if v_pending.eff_generation is null then
    return pg_catalog.jsonb_build_object('status', 'no_work');
  end if;

  if v_pending.eff_generation is distinct from p_work_generation then
    return pg_catalog.jsonb_build_object('status', 'stale');
  end if;

  insert into
    app.accounting_work_state (order_id)
  values
    (p_order_id)
  on conflict (order_id) do nothing;

  perform 1
  from
    app.accounting_work_state ws
  where
    ws.order_id = p_order_id
  for update;

  if v_pending.has_new then
    update app.accounting_work_events e
    set
      work_generation = v_pending.eff_generation
    where
      e.order_id = p_order_id
      and e.work_generation is null;

    update app.accounting_work_state ws
    set
      work_generation = v_pending.eff_generation,
      attempts = 0,
      failed_at = null
    where
      ws.order_id = p_order_id;
  end if;

  insert into
    app.accounting_work_attempts (
      order_id,
      work_generation,
      attempt_id,
      kind,
      sqlstate,
      reason
    )
  values
    (
      p_order_id,
      v_pending.eff_generation,
      p_attempt_id,
      'escaped',
      '57014',
      'recompute_limit'
    )
  on conflict do nothing;

  get diagnostics v_inserted = row_count;

  if v_inserted = 1 then
    update app.accounting_work_state ws
    set
      attempts = ws.attempts + 1,
      failed_at = pg_catalog.clock_timestamp (),
      last_reason = 'recompute_limit',
      last_error_code = '57014',
      updated_at = pg_catalog.clock_timestamp ()
    where
      ws.order_id = p_order_id;
  end if;

  return pg_catalog.jsonb_build_object(
    'status',
    case
      when v_inserted = 1 then 'recorded'
      else 'duplicate'
    end,
    'order_id',
    p_order_id,
    'work_generation',
    v_pending.eff_generation
  );
end;
$$;

create or replace function app.process_order_accounting (
  p_order_id text,
  p_attempt_id uuid,
  p_work_generation integer
) returns jsonb language plpgsql volatile security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  c_algorithm constant integer := 1;
  v_start timestamptz;
  v_input record;
  v_snap record;
  v_head record;
  v_disposition text;
  v_reason text;
  v_causes jsonb := '[]'::jsonb;
  v_exact jsonb := null;
  v_res jsonb;
  v_reqs jsonb := null;
  v_sig text;
  v_id bigint;
  v_owner_id bigint;
  v_event bigint;
  v_retire_ids bigint[];
  v_reversal bigint[] := '{}'::bigint[];
  v_retire_batch uuid := null;
  v_batch uuid := null;
  v_lines jsonb;
  v_detail text;
  v_blocked uuid[];
  v_floor jsonb;
  v_linked integer;
  v_expected integer;
  v_kind text;
  v_now timestamptz;
  v_needs boolean;
  v_ds record;
  v_ev app.order_disposition_events%rowtype;
  v_ctx jsonb;
  v_path text := 'ordinary';
  v_target text := 'sale';
  v_open boolean := false;
  v_alloc boolean := false;
  v_confirmed boolean := false;
  v_basis_review text;
  v_prep_review text;
  v_hold text;
  v_closing boolean := false;
  v_review text;
  v_kept jsonb;
  v_over boolean;
  v_episode integer;
  v_eff record;
  v_move text;
  v_closed_post boolean := false;
  v_prev_app app.order_cost_applications%rowtype;
  v_live_phys_ids bigint[];
  v_any_live_closed boolean := false;
  v_dep_reqs jsonb := '[]'::jsonb;
  v_engine_reqs jsonb := '[]'::jsonb;
  v_dep_batch uuid := null;
  v_dep_items uuid[] := '{}'::uuid[];
  v_unwind_items uuid[] := '{}'::uuid[];
  v_phys_retire_items uuid[] := '{}'::uuid[];
  v_rem_retire_items uuid[] := '{}'::uuid[];
  v_class_changed boolean := false;
  v_piece_ord integer := 0;
  v_prior_ord bigint;
  v_dep_res record;
  v_item_row record;
  v_comp record;
  v_ord_bucket text;
  v_ord_econ text;
  v_ord_report text;
  v_elem_ord jsonb;
  v_rec_qty_ord numeric(20, 6);
  v_item_id_ord uuid;
  v_qty_ord numeric(20, 6);
begin
  perform app.assert_ledger_lock_held ();

  select
    a.stock_started_at
  into v_start
  from
    app.inventory_activation a
  where
    a.id = 1;

  if not found then
    return pg_catalog.jsonb_build_object('outcome', 'not_activated');
  end if;

  select
    i.*
  into v_input
  from
    app.pos_cost_inputs i
  where
    i.id = app.order_processing_input_id (p_order_id);

  if not found then
    return pg_catalog.jsonb_build_object('outcome', 'none', 'reason', 'no_input');
  end if;

  select
    s.*
  into v_snap
  from
    app.pos_order_snapshots s
  where
    s.id = v_input.snapshot_id;

  insert into
    app.order_cost_state (order_id)
  values
    (p_order_id)
  on conflict (order_id) do nothing;

  select
    h.*
  into v_head
  from
    app.order_cost_state h
  where
    h.order_id = p_order_id
  for update;

  v_now := pg_catalog.clock_timestamp ();

  if exists (
    select
      1
    from
      app.activation_history_input frozen
    where
      frozen.order_id = p_order_id
      and frozen.cost_input_id = v_input.id
      and not exists (
        select
          1
        from
          app.activation_history_posted posted
        where
          posted.order_id = frozen.order_id
          and posted.cost_input_id = frozen.cost_input_id
      )
  ) then
    perform pg_catalog.set_config('app.replay_frozen', '1', true);
    perform pg_catalog.set_config('app.replay_order_at', v_snap.ordered_at::text, true);
  else
    perform pg_catalog.set_config('app.replay_frozen', '', true);
  end if;

  -- Does this order take part in a decision episode?
  v_needs := v_input.missing_from_pos
  or v_snap.status = 'canceled'
  or coalesce(pg_catalog.cardinality (v_input.refund_revision_ids), 0) > 0;

  select
    ds.*
  into v_ds
  from
    app.order_disposition_state ds
  where
    ds.order_id = p_order_id;

  if v_snap.ordered_at < v_start then
    v_path := 'before_start';
  elsif v_needs
  or coalesce(v_ds.is_open, false) then
    insert into
      app.order_disposition_state (order_id)
    values
      (p_order_id)
    on conflict (order_id) do nothing;

    select
      ds.*
    into v_ds
    from
      app.order_disposition_state ds
    where
      ds.order_id = p_order_id
    for update;

    if v_ds.is_open then
      select
        e.*
      into v_ev
      from
        app.order_disposition_events e
      where
        e.id = v_ds.event_id;
    end if;

    v_ctx := app.disposition_effective_context (v_input.id, v_ev.id);

    if v_ev.id is not null then
      -- A confirmed set of returned quantities (zeros included) is any
      -- non-empty list on the current event. Whatever the decision, a change of
      -- its basis is reviewed, because the owner confirmed it against that basis.
      v_confirmed := coalesce(pg_catalog.jsonb_array_length(v_ev.returned) > 0, false);

      if v_confirmed then
        if v_ctx ->> 'q_status' is distinct from 'ready' then
          v_basis_review := 'items_changed';
        elsif v_ctx ->> 'q_signature' is distinct from v_ev.q_signature then
          v_basis_review := case
            when (
              select
                pg_catalog.array_agg(
                  e.value ->> 'stock_item_id'
                  order by
                    e.value ->> 'stock_item_id'
                )
              from
                pg_catalog.jsonb_array_elements(v_ctx -> 'q_items') as e (value)
            ) is distinct from (
              select
                pg_catalog.array_agg(
                  e.value ->> 'stock_item_id'
                  order by
                    e.value ->> 'stock_item_id'
                )
              from
                pg_catalog.jsonb_array_elements(v_ev.q_items) as e (value)
            ) then 'items_changed'
            else 'quantities_changed'
          end;
        end if;
      elsif v_ev.owner_reviewed
      and app.disposition_family (v_ev.class) = 'terminal'
      and v_ctx ->> 'prep_hash' is distinct from v_ev.prep_hash then
        -- A reviewed canceled, missing or fully refunded decision without a
        -- confirmed allocation was made on another preparation basis.
        v_prep_review := case
          when v_ctx ->> 'q_status' is distinct from 'ready'
          or (
            select
              pg_catalog.array_agg(
                e.value ->> 'stock_item_id'
                order by
                  e.value ->> 'stock_item_id'
              )
            from
              pg_catalog.jsonb_array_elements(v_ctx -> 'q_items') as e (value)
          ) is distinct from (
            select
              pg_catalog.array_agg(
                e.value ->> 'stock_item_id'
                order by
                  e.value ->> 'stock_item_id'
              )
            from
              pg_catalog.jsonb_array_elements(v_ev.q_items) as e (value)
          ) then 'items_changed'
          else 'quantities_changed'
        end;
      end if;

      -- It makes the posting the preparation quantities less the returned ones
      -- only where it applies: for a not-made partial refund the sale, for a
      -- made terminal order the waste.
      v_alloc := coalesce(
        v_confirmed
        and (
          (
            v_ev.decision = 'not_made'
            and app.disposition_family (v_ctx ->> 'class') = 'partial'
          )
          or (
            v_ev.decision = 'made'
            and app.disposition_family (v_ctx ->> 'class') = 'terminal'
          )
        ),
        false
      );

      -- A changed refund set is reviewed before anything else, so an order
      -- that looks ordinary again cannot replace a decision at once.
      if v_ctx ->> 'refund_signature' is distinct from v_ev.refund_signature then
        v_review := 'refund_changed';
      elsif v_basis_review is not null
      and (
        (
          v_ctx ->> 'class' is null
          and v_ev.class in ('canceled', 'missing', 'none')
        )
        or app.disposition_family (v_ctx ->> 'class') is not distinct from app.disposition_family (v_ev.class)
      ) then
        -- A confirmed allocation was made on another basis; this also holds
        -- back the automatic closure of an order that is ordinary again.
        v_review := v_basis_review;
      elsif v_ctx ->> 'class' is null
      and v_ev.class in ('canceled', 'missing', 'none') then
        -- The order is an ordinary sale again; the history stays. The episode
        -- closes only once its application is recorded (end of this function),
        -- so a blocked posting is retried with the same decision.
        v_closing := true;
        v_alloc := false;
      elsif app.disposition_family (v_ctx ->> 'class') is distinct from app.disposition_family (v_ev.class) then
        v_review := 'class_changed';
      end if;

      if v_review is not null then
        -- The application and the allocation stay in force.
        update app.order_disposition_state ds
        set
          class = v_ctx ->> 'class',
          review_reason = v_review,
          cost_input_id = v_input.id,
          context = v_ctx - 'exact' - 'res',
          token = app.disposition_token (v_ctx, v_ev.id),
          updated_at = v_now
        where
          ds.order_id = p_order_id;

        update app.order_cost_state h
        set
          latest_input_id = v_input.id,
          causes = pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'code',
              'disposition_pending',
              'reason',
              'needs_review',
              'detail',
              v_review
            )
          ),
          evaluated_at = v_now,
          updated_at = v_now
        where
          h.order_id = p_order_id;

        return pg_catalog.jsonb_build_object(
          'outcome',
          'disposition_pending',
          'reason',
          'needs_review',
          'review_reason',
          v_review
        );
      end if;

      if not v_closing then
        if v_prep_review is not null then
          -- The preparation basis changed under a reviewed terminal decision:
          -- the owner reviews again and the conservative made default applies
          -- meanwhile. A not-made decision gets a new unreviewed default event
          -- (the owner's event stays in the history); a made one already is it.
          v_hold := v_prep_review;

          if v_ev.decision = 'not_made' then
            insert into
              app.order_disposition_events (
                order_id,
                episode,
                decision,
                class,
                source,
                owner_reviewed,
                actor,
                reason,
                prior_event_id,
                cost_input_id,
                prep_snapshot_id,
                prep_hash,
                q_items,
                q_signature,
                refund_revision_ids,
                refund_signature,
                order_total,
                refund_total,
                returned
              )
            values
              (
                p_order_id,
                v_ds.episode,
                'made',
                v_ctx ->> 'class',
                'system_default',
                false,
                null,
                null,
                v_ev.id,
                v_input.id,
                (v_ctx ->> 'prep_snapshot_id')::bigint,
                v_ctx ->> 'prep_hash',
                v_ctx -> 'q_items',
                v_ctx ->> 'q_signature',
                v_input.refund_revision_ids,
                v_ctx ->> 'refund_signature',
                v_ev.order_total,
                (v_ctx ->> 'refund_total')::numeric,
                '[]'::jsonb
              )
            returning
              * into v_ev;

            update app.order_disposition_state ds
            set
              event_id = v_ev.id,
              class = v_ctx ->> 'class',
              review_reason = v_hold,
              cost_input_id = v_input.id,
              context = v_ctx - 'exact' - 'res',
              token = app.disposition_token (v_ctx, v_ev.id),
              updated_at = v_now
            where
              ds.order_id = p_order_id;
          end if;
        elsif not v_ev.owner_reviewed
        and v_ev.prior_event_id is not null
        and v_ds.review_reason in ('items_changed', 'quantities_changed') then
          -- The default that replaced a reviewed decision keeps the reason the
          -- owner is asked about until the owner decides.
          v_hold := v_ds.review_reason;
        end if;

        v_open := true;
        v_path := case
          when app.disposition_family (v_ev.class) = 'terminal'
          and v_ev.decision = 'made' then 'waste'
          when app.disposition_family (v_ev.class) = 'terminal' then 'not_made'
          else 'ordinary'
        end;
      end if;
    elsif v_ctx ->> 'class' is not null then
      v_episode := v_ds.episode + 1;

      insert into
        app.order_disposition_events (
          order_id,
          episode,
          decision,
          class,
          source,
          owner_reviewed,
          actor,
          reason,
          prior_event_id,
          cost_input_id,
          prep_snapshot_id,
          prep_hash,
          q_items,
          q_signature,
          refund_revision_ids,
          refund_signature,
          order_total,
          refund_total,
          returned
        )
      values
        (
          p_order_id,
          v_episode,
          'made',
          v_ctx ->> 'class',
          'system_default',
          false,
          null,
          null,
          null,
          v_input.id,
          (v_ctx ->> 'prep_snapshot_id')::bigint,
          v_ctx ->> 'prep_hash',
          v_ctx -> 'q_items',
          v_ctx ->> 'q_signature',
          v_input.refund_revision_ids,
          v_ctx ->> 'refund_signature',
          (v_ctx ->> 'order_total')::numeric,
          (v_ctx ->> 'refund_total')::numeric,
          '[]'::jsonb
        )
      returning
        * into v_ev;

      v_ctx := v_ctx || pg_catalog.jsonb_build_object('sig_same', true);

      -- The row is readable and decidable from the start, even when the
      -- posting below is blocked and returns early.
      update app.order_disposition_state ds
      set
        episode = v_episode,
        is_open = true,
        event_id = v_ev.id,
        class = v_ctx ->> 'class',
        review_reason = null,
        cost_input_id = v_input.id,
        context = v_ctx - 'exact' - 'res',
        token = app.disposition_token (v_ctx, v_ev.id),
        updated_at = v_now
      where
        ds.order_id = p_order_id;

      v_open := true;
      v_path := case
        when app.disposition_family (v_ev.class) = 'terminal' then 'waste'
        else 'ordinary'
      end;
    end if;
  end if;

  -- Desired state, in this order.
  if v_path = 'before_start' then
    v_disposition := 'none';
    v_reason := 'before_stock_start';
    v_causes := pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code', v_reason)
    );
  elsif v_path = 'not_made' then
    v_disposition := 'none';
    v_reason := 'not_made';
    v_causes := pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code', v_reason)
    );
  elsif v_path = 'waste' then
    v_target := 'prepared_waste';

    if v_ctx ->> 'q_status' = 'none' then
      v_disposition := 'incomplete';
      v_reason := 'missing_preparation_basis';
      v_causes := pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code', v_reason)
      );
    else
      v_exact := v_ctx -> 'exact';
      v_res := v_ctx -> 'res';
    end if;
  elsif v_snap.status = 'active' then
    v_disposition := 'none';
    v_reason := 'open';
    v_causes := pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code', v_reason)
    );
  elsif v_alloc then
    -- The returned quantities are relative to the retained preparation basis,
    -- not to whatever the current snapshot holds.
    v_exact := v_ctx -> 'exact';
    v_res := v_ctx -> 'res';
  else
    v_exact := app.resolve_order_snapshot_exact (v_snap.id, false, false);
    v_res := app.round_order_requirements (v_exact);
  end if;

  if v_disposition is null then
    if v_res ->> 'status' = 'ready' then
      v_reqs := v_res -> 'requirements';

      if pg_catalog.jsonb_array_length(v_reqs) = 0 then
        v_disposition := 'none';
        v_reason := 'no_stock';
        v_causes := pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('code', v_reason)
        );
      elsif not exists (
        select
          1
        from
          app.pos_shifts ps
        where
          ps.id = v_snap.shift_id
      ) then
        v_disposition := 'incomplete';
        v_reason := 'missing_shift';
        v_causes := pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('code', v_reason)
        );
      else
        select
          coalesce(
            pg_catalog.jsonb_agg(
              e.value ->> 'stock_item_id'
              order by
                e.value ->> 'stock_item_id'
            ),
            '[]'::jsonb
          )
        into v_floor
        from
          pg_catalog.jsonb_array_elements(v_reqs) as e (value)
        where
          (
            select
              min(sm.occurred_at)
            from
              app.stock_movements sm
            where
              sm.item_id = (e.value ->> 'stock_item_id')::uuid
              and sm.movement_type = 'opening'
          ) > v_snap.ordered_at;

        if pg_catalog.jsonb_array_length(v_floor) > 0 then
          v_disposition := 'incomplete';
          v_reason := 'before_item_opening';
          v_causes := pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('code', v_reason, 'item_ids', v_floor)
          );
        else
          v_disposition := v_target;
          v_reason := null;
        end if;
      end if;
    else
      v_disposition := 'incomplete';

      select
        coalesce(
          pg_catalog.jsonb_agg(
            distinct pg_catalog.jsonb_strip_nulls(
              pg_catalog.jsonb_build_object(
                'code',
                i.value ->> 'code',
                'role',
                i.value ->> 'role'
              )
            )
          ),
          '[]'::jsonb
        )
      into v_causes
      from
        pg_catalog.jsonb_array_elements(coalesce(v_res -> 'issues', '[]'::jsonb)) as i (value);

      if pg_catalog.jsonb_array_length(v_causes) = 0 then
        v_causes := pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('code', 'incomplete')
        );
      end if;

      v_reason := v_causes -> 0 ->> 'code';
    end if;
  end if;

  -- Returned quantities confirmed: the posted quantities are the preparation
  -- quantities less the returned ones, per stock item (the sale of a not-made
  -- partial refund, the prepared waste of a made full refund). Never a money
  -- ratio.
  if v_disposition in ('sale', 'prepared_waste')
  and v_alloc then
    if exists (
      select
        1
      from
        pg_catalog.jsonb_array_elements(v_ev.returned) as r (value)
      where
        not exists (
          select
            1
          from
            pg_catalog.jsonb_array_elements(v_reqs) as q (value)
          where
            q.value ->> 'stock_item_id' = r.value ->> 'stock_item_id'
        )
    ) then
      raise exception 'returned item is not in the preparation basis'
        using errcode = '55000';
    end if;

    select
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'stock_item_id',
          k.item,
          'base_unit',
          k.unit,
          'quantity',
          pg_catalog.trim_scale(k.kept)::text
        )
        order by
          k.item
      ) filter (
        where
          k.kept > 0
      ),
      coalesce(
        pg_catalog.bool_or(k.kept < 0),
        false
      )
    into
      v_kept,
      v_over
    from
      (
        select
          e.value ->> 'stock_item_id' as item,
          e.value ->> 'base_unit' as unit,
          (e.value ->> 'quantity')::numeric - coalesce(r.ret, 0) as kept
        from
          pg_catalog.jsonb_array_elements(v_reqs) as e (value)
          left join (
            select
              x.value ->> 'stock_item_id' as item,
              (x.value ->> 'returned')::numeric as ret
            from
              pg_catalog.jsonb_array_elements(v_ev.returned) as x (value)
          ) r on r.item = e.value ->> 'stock_item_id'
      ) k;

    if v_over then
      raise exception 'returned quantity exceeds the preparation basis'
        using errcode = '55000';
    end if;

    if v_kept is null then
      v_disposition := 'none';
      v_reason := 'returned_all';
      v_causes := pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code', v_reason)
      );
      v_reqs := null;
    else
      v_reqs := v_kept;
    end if;
  end if;

  if v_disposition in ('sale', 'prepared_waste') then
    v_sig := pg_catalog.md5(
      pg_catalog.concat_ws(
        '|',
        v_disposition,
        app.costing_timestamptz_text (v_snap.ordered_at),
        v_snap.shift_id,
        (
          select
            pg_catalog.string_agg(
              e.value ->> 'stock_item_id' || ':' || (e.value ->> 'quantity'),
              ','
              order by
                e.value ->> 'stock_item_id'
            )
          from
            pg_catalog.jsonb_array_elements(v_reqs) as e (value)
        ),
        c_algorithm::text
      )
    );
  else
    v_sig := pg_catalog.md5(pg_catalog.concat_ws('|', v_disposition, c_algorithm::text));
  end if;

  v_owner_id := v_head.owner_application_id;
  -- The order's own position, kept across incomplete and canceled spells.
  v_event := v_head.event_position;

  v_id := pg_catalog.nextval(
    pg_catalog.pg_get_serial_sequence('app.order_cost_applications', 'id')
  );

  if v_head.signature is not distinct from v_sig then
    v_kind := 'evaluation';
  else
    v_kind := 'posting';

    begin
      v_posting_token := app.open_accounting_posting(
        'process_order_accounting',
        pg_catalog.gen_random_uuid(),
        'order',
        p_order_id,
        null,
        case when v_disposition = 'prepared_waste' then 'prepared_waste' end
      );

      if v_owner_id is not null then
        select a.*
        into v_prev_app
        from app.order_cost_applications a
        where a.order_id = p_order_id
          and a.receipt_kind = 'posting'
        order by a.id desc
        limit 1;

        select
          pg_catalog.array_agg(sm.id order by sm.id),
          coalesce(bool_or(sm.occurred_at < app.restatement_window_start ()), false)
        into v_live_phys_ids, v_any_live_closed
        from app.order_cost_movement_links l
        join app.stock_movements sm on sm.id = l.movement_id
        where l.order_id = p_order_id
          and sm.movement_type in ('sale'::app.movement_type, 'waste'::app.movement_type)
          and not exists (
            select 1
            from app.stock_movements rev
            where rev.reverses_movement_id = sm.id
              and rev.reverses_movement_id is not null
          );
      end if;

      -- Separate zero-quantity financial reclassification transfer entries from
      -- the decision to treat the order as closed. Only pre-window instants or
      -- genuine closed postings (non-reclass closed_period rows with no live
      -- in-window physical movements) take the closed-period branch.
      v_closed_post := not exists (
        select
          1
        from
          app.activation_history_input frozen
        where
          frozen.order_id = p_order_id
          and not exists (
            select
              1
            from
              app.activation_history_posted posted
            where
              posted.order_id = frozen.order_id
              and posted.cost_input_id = frozen.cost_input_id
          )
      )
      and (
        (
          v_snap.ordered_at >= v_start
          and v_snap.ordered_at < app.restatement_window_start ()
        )
        or (
          v_owner_id is not null
          and (
            v_prev_app.occurred_at < app.restatement_window_start ()
            or v_any_live_closed
            or (
              coalesce(pg_catalog.array_length(v_live_phys_ids, 1), 0) = 0
              and exists (
                select
                  1
                from
                  app.order_cost_movement_links link
                  join app.stock_movements posted_move on posted_move.id = link.movement_id
                where
                  link.order_id = p_order_id
                  and posted_move.movement_type = 'closed_period'::app.movement_type
                  and (
                    posted_move.quantity <> 0
                    or coalesce(posted_move.dependent_role, '') not in ('reclass_out', 'reclass_in')
                  )
              )
            )
          )
        )
      );

      -- A configuration span passes one cause into the closed poster below.
      -- An unposted frozen activation input keeps the original-instant
      -- exception: v_closed_post stays false and the order posts on its own day.
      if v_closed_post then
        v_batch := app.post_closed_order_difference (
          p_order_id,
          case
            when v_disposition in ('sale', 'prepared_waste') then coalesce(v_reqs, '[]'::jsonb)
            else '[]'::jsonb
          end,
          case
            when v_disposition = 'prepared_waste' then 'waste'
            else 'cogs'
          end,
          case
            when v_disposition = 'prepared_waste' then 'waste'
            else 'sale'
          end,
          nullif(pg_catalog.current_setting('app.span_cause', true), '')::uuid
        );

        -- The original rows stay. The receipt still names the posting it
        -- replaced so the old shift can see the supersession.
        if v_owner_id is not null
        and v_batch is not null then
          v_retire_batch := v_batch;
        end if;
      else
        v_retire_ids := '{}'::bigint[];
        v_dep_reqs := '[]'::jsonb;
        v_engine_reqs := '[]'::jsonb;
        v_unwind_items := '{}'::uuid[];
        v_phys_retire_items := '{}'::uuid[];

        if v_owner_id is null then
          if v_disposition in ('sale', 'prepared_waste') then
            v_engine_reqs := coalesce(v_reqs, '[]'::jsonb);
          end if;
        elsif v_disposition not in ('sale', 'prepared_waste')
        or v_prev_app.occurred_at is distinct from v_snap.ordered_at
        or v_prev_app.shift_id is distinct from v_snap.shift_id then
          -- Full cancellation / not_made or in-window time/shift correction:
          -- retire live physical movements, unwind prior reclassification heads
          -- and reset class intervals before reposting at the new instant.
          for v_item_row in
            select
              sm.item_id,
              pg_catalog.array_agg(sm.id order by sm.id) as move_ids,
              exists (
                select 1
                from app.dependent_operation_heads h
                where h.source_kind = 'order'
                  and h.source_id = p_order_id
                  and h.item_id = sm.item_id
                  and h.operation_kind = 'return'
                  and h.cancelled_at is null
                  and h.quantity_intent > 0
              ) as has_return
            from app.stock_movements sm
            where sm.id = any (coalesce(v_live_phys_ids, '{}'::bigint[]))
            group by sm.item_id
            order by sm.item_id
          loop
            if v_disposition not in ('sale', 'prepared_waste') and v_item_row.has_return then
              v_dep_reqs := v_dep_reqs || pg_catalog.jsonb_build_array(
                pg_catalog.jsonb_build_object('stock_item_id', v_item_row.item_id::text, 'quantity', 0)
              );
            else
              v_retire_ids := v_retire_ids || v_item_row.move_ids;
              v_unwind_items := v_unwind_items || v_item_row.item_id;
              v_phys_retire_items := v_phys_retire_items || v_item_row.item_id;
            end if;
          end loop;

          if v_disposition in ('sale', 'prepared_waste') then
            v_engine_reqs := coalesce(v_reqs, '[]'::jsonb);
          end if;
        else
          -- In-window same-time edit: route per item so unchanged-quantity
          -- reclassifications preserve deficit identity & FIFO position via
          -- paired reclassification, unchanged same-class items stay untouched,
          -- and only real quantity changes replace their own movements.
          v_class_changed := (
            v_prev_app.disposition in ('sale', 'prepared_waste')
            and v_prev_app.disposition is distinct from v_disposition
          );

          for v_item_row in
            with old_r as (
              select
                (e.value ->> 'stock_item_id')::uuid as item_id,
                (e.value ->> 'quantity')::numeric as qty
              from pg_catalog.jsonb_array_elements(coalesce(v_prev_app.requirements, '[]'::jsonb)) as e (value)
            ),
            new_r as (
              select
                (e.value ->> 'stock_item_id')::uuid as item_id,
                (e.value ->> 'quantity')::numeric as qty,
                e.value as raw_elem
              from pg_catalog.jsonb_array_elements(coalesce(v_reqs, '[]'::jsonb)) as e (value)
            )
            select
              coalesce(old_r.item_id, new_r.item_id) as item_id,
              coalesce(old_r.qty, 0::numeric) as old_qty,
              coalesce(new_r.qty, 0::numeric) as new_qty,
              new_r.raw_elem,
              (
                select pg_catalog.array_agg(sm.id order by sm.id)
                from app.stock_movements sm
                where sm.id = any (coalesce(v_live_phys_ids, '{}'::bigint[]))
                  and sm.item_id = coalesce(old_r.item_id, new_r.item_id)
              ) as live_ids,
              exists (
                select 1
                from app.dependent_operation_heads h
                where h.source_kind = 'order'
                  and h.source_id = p_order_id
                  and h.item_id = coalesce(old_r.item_id, new_r.item_id)
                  and h.operation_kind = 'return'
                  and h.cancelled_at is null
                  and h.quantity_intent > 0
              ) as has_return
            from old_r
            full outer join new_r on new_r.item_id = old_r.item_id
            order by coalesce(old_r.item_id, new_r.item_id)
          loop
            if not v_class_changed and v_item_row.old_qty > 0 and v_item_row.new_qty = v_item_row.old_qty then
              continue;
            elsif (v_class_changed and v_item_row.old_qty > 0 and v_item_row.new_qty > 0)
            or v_item_row.has_return
            or (v_item_row.old_qty > 0 and coalesce(pg_catalog.array_length(v_item_row.live_ids, 1), 0) = 0) then
              v_dep_reqs := v_dep_reqs || pg_catalog.jsonb_build_array(
                pg_catalog.jsonb_build_object(
                  'stock_item_id', v_item_row.item_id::text,
                  'quantity', v_item_row.new_qty
                )
              );
            else
              if coalesce(pg_catalog.array_length(v_item_row.live_ids, 1), 0) > 0 then
                v_retire_ids := v_retire_ids || v_item_row.live_ids;
                v_unwind_items := v_unwind_items || v_item_row.item_id;
                v_phys_retire_items := v_phys_retire_items || v_item_row.item_id;
              end if;
              if v_item_row.new_qty > 0 then
                v_engine_reqs := v_engine_reqs || pg_catalog.jsonb_build_array(v_item_row.raw_elem);
              end if;
            end if;
          end loop;
        end if;

        -- Pre-validate cost basis for any dependent true addition before mutating.
        if pg_catalog.jsonb_array_length(v_dep_reqs) > 0 then
          for v_elem_ord in
            select e.value
            from pg_catalog.jsonb_array_elements(v_dep_reqs) as e (value)
          loop
            v_item_id_ord := (v_elem_ord ->> 'stock_item_id')::uuid;
            v_qty_ord := (v_elem_ord ->> 'quantity')::numeric;

            select coalesce(sum(c.quantity), 0)
            into v_rec_qty_ord
            from app.recognized_contribution c
            where c.source_kind = 'order'
              and c.source_id = p_order_id
              and c.item_id = v_item_id_ord;

            if v_qty_ord > v_rec_qty_ord and app.closed_unit_cost (v_item_id_ord) is null then
              raise exception 'missing_cost_basis'
                using errcode = 'P0001',
                detail = 'missing_cost_basis';
            end if;
          end loop;
        end if;

        if coalesce(pg_catalog.array_length(v_retire_ids, 1), 0) > 0 then
          v_retire_batch := pg_catalog.gen_random_uuid ();
          v_reversal := app.retire_movement_bases(v_retire_ids, v_retire_batch, false);

          -- Unwind every active source-owned dependent effect (reclassifications,
          -- returns, Phase-3 additions) and clear stale class intervals BEFORE
          -- replay or replacement posting.
          if coalesce(pg_catalog.array_length(v_unwind_items, 1), 0) > 0 then
            perform app.unwind_source_effects ('order', p_order_id, v_unwind_items, v_retire_batch, null);
          end if;
        end if;

        if pg_catalog.jsonb_array_length(v_dep_reqs) > 0 then
          v_dep_batch := coalesce(v_retire_batch, pg_catalog.gen_random_uuid ());
          v_ord_bucket := case when v_disposition = 'prepared_waste' then 'waste' else 'cogs' end;
          v_ord_econ := case when v_disposition = 'prepared_waste' then 'waste' else 'sale' end;
          v_ord_report := case when v_disposition = 'prepared_waste' then 'prepared_waste' end;
          v_piece_ord := 0;
          v_dep_items := '{}'::uuid[];

          for v_elem_ord in
            select e.value
            from pg_catalog.jsonb_array_elements(v_dep_reqs) as e (value)
          loop
            v_item_id_ord := (v_elem_ord ->> 'stock_item_id')::uuid;
            v_qty_ord := (v_elem_ord ->> 'quantity')::numeric;

            select sm.id
            into v_prior_ord
            from app.order_cost_movement_links link
            join app.stock_movements sm on sm.id = link.movement_id
            left join app.provisional_deficits deficit
              on deficit.movement_id = sm.id and deficit.qty_uncovered > 0
            where link.order_id = p_order_id
              and sm.item_id = v_item_id_ord
              and sm.quantity < 0
            order by deficit.movement_id is null, sm.id
            limit 1;

            select r.posted, r.next_piece
            into strict v_dep_res
            from app.apply_dependent_source_change (
              v_dep_batch, 'order', p_order_id, v_item_id_ord, v_qty_ord,
              v_ord_bucket, v_ord_econ, null, v_ord_report, null, v_prior_ord, v_piece_ord
            ) r;

            v_piece_ord := v_dep_res.next_piece;
            if v_dep_res.posted then
              v_dep_items := v_dep_items || v_item_id_ord;
            end if;
          end loop;

          if coalesce(pg_catalog.array_length(v_dep_items, 1), 0) = 0 then
            v_dep_batch := null;
          end if;
        end if;

        if v_disposition in ('sale', 'prepared_waste')
        and pg_catalog.jsonb_array_length(v_engine_reqs) > 0 then
          if v_event is null then
            v_event := pg_catalog.nextval(
              pg_catalog.pg_get_serial_sequence('app.stock_movements', 'id')
            );
          end if;

          v_move := case v_disposition
            when 'sale' then 'sale'
            else 'waste'
          end;

          -- Inside a decision episode, and when it closes, a repost of the same
          -- quantity keeps the previous movement pieces, one line per piece in the
          -- same order, so a reclassification never changes the per-piece rounding.
          v_lines := app.engine_outflow_lines (
            case
              when (
                v_open
                or v_closing
              )
              and coalesce(pg_catalog.array_length(v_retire_ids, 1), 0) > 0 then v_owner_id
            end,
            v_engine_reqs,
            v_move,
            v_snap.ordered_at,
            v_snap.shift_id,
            v_id::text,
            v_event
          );

          v_batch := app.post_engine_outflow_bases(v_lines, v_retire_batch);

          select coalesce(pg_catalog.array_agg(distinct u.item_id), '{}'::uuid[])
          into v_rem_retire_items
          from pg_catalog.unnest(v_phys_retire_items) as u (item_id)
          where not exists (
            select 1
            from pg_catalog.jsonb_array_elements(v_engine_reqs) as er (value)
            where (er.value ->> 'stock_item_id')::uuid = u.item_id
          );

          if coalesce(pg_catalog.array_length(v_rem_retire_items, 1), 0) > 0 then
            for v_comp in
              select c.member_ids
              from app.replay_components (v_rem_retire_items) c
            loop
              perform app.replay_component (v_comp.member_ids, '[]'::jsonb, v_retire_batch, true);
            end loop;
          end if;

          if v_dep_batch is not null then
            if v_retire_batch is null then
              v_retire_batch := v_dep_batch;
            end if;
            perform app.finish_closed_cause (
              v_dep_batch,
              (
                select coalesce(pg_catalog.array_agg(distinct item_id), '{}'::uuid[])
                from pg_catalog.unnest(v_dep_items) as item (item_id)
              )
            );
          end if;
        else
          if coalesce(pg_catalog.array_length(v_phys_retire_items, 1), 0) > 0 then
            for v_comp in
              select c.member_ids
              from app.replay_components (v_phys_retire_items) c
            loop
              perform app.replay_component (v_comp.member_ids, '[]'::jsonb, v_retire_batch, true);
            end loop;
          end if;

          if v_dep_batch is not null then
            perform app.finish_closed_cause (
              v_dep_batch,
              (
                select coalesce(pg_catalog.array_agg(distinct item_id), '{}'::uuid[])
                from pg_catalog.unnest(v_dep_items) as item (item_id)
              )
            );
            v_batch := v_dep_batch;
            if v_retire_batch is null then
              v_retire_batch := v_dep_batch;
            end if;
          end if;
        end if;
      end if;
    exception
      when sqlstate 'P0001' then
        get stacked diagnostics v_detail = pg_exception_detail;

        if v_detail is distinct from 'missing_cost_basis' then
          raise;
        end if;

        select
          coalesce(
            pg_catalog.array_agg(
              (e.value ->> 'stock_item_id')::uuid
              order by
                e.value ->> 'stock_item_id'
            ),
            '{}'::uuid[]
          )
        into v_blocked
        from
          pg_catalog.jsonb_array_elements(v_reqs) as e (value)
        where
          not exists (
            select
              1
            from
              app.item_provisional_seeds sd
            where
              sd.item_id = (e.value ->> 'stock_item_id')::uuid
          )
          and not exists (
            select
              1
            from
              app.item_opening_prices p
            where
              p.item_id = (e.value ->> 'stock_item_id')::uuid
              and p.superseded_change_id is null
          );

        if coalesce(pg_catalog.cardinality (v_blocked), 0) = 0 then
          select
            pg_catalog.array_agg(
              (e.value ->> 'stock_item_id')::uuid
              order by
                e.value ->> 'stock_item_id'
            )
          into v_blocked
          from
            pg_catalog.jsonb_array_elements(v_reqs) as e (value);
        end if;

        -- An open or closing episode keeps its current context and token, so
        -- the owner can read and decide the row while the posting is blocked.
        if v_open
        or v_closing then
          update app.order_disposition_state ds
          set
            class = v_ctx ->> 'class',
            review_reason = coalesce(
              v_hold,
              case
                when v_ctx ->> 'class' = 'unresolved_refund' then 'unresolved_refund'
              end
            ),
            cost_input_id = v_input.id,
            context = v_ctx - 'exact' - 'res',
            token = app.disposition_token (v_ctx, v_ev.id),
            updated_at = v_now
          where
            ds.order_id = p_order_id;
        end if;

        update app.order_cost_state h
        set
          latest_input_id = v_input.id,
          causes = pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'code',
              'missing_cost_basis',
              'item_ids',
              pg_catalog.to_jsonb(v_blocked)
            )
          ),
          evaluated_at = v_now,
          updated_at = v_now
        where
          h.order_id = p_order_id;

        return pg_catalog.jsonb_build_object(
          'outcome',
          'blocked',
          'reason',
          'missing_cost_basis',
          'blocked_item_ids',
          pg_catalog.to_jsonb(v_blocked)
        );
    end;
  end if;

  insert into
    app.order_cost_applications (
      id,
      order_id,
      cost_input_id,
      snapshot_id,
      receipt_kind,
      disposition,
      predecessor_id,
      retired_application_id,
      movement_owner_id,
      occurred_at,
      shift_id,
      event_position,
      signature,
      algorithm_version,
      requirements,
      exact_requirements,
      provenance,
      causes,
      retire_batch,
      posting_batch,
      reversal_movement_ids,
      work_generation,
      attempt_id
    )
  values
    (
      v_id,
      p_order_id,
      v_input.id,
      v_snap.id,
      v_kind,
      v_disposition,
      v_head.latest_application_id,
      case
        when v_kind = 'posting'
        and v_retire_batch is not null then v_owner_id
        else null
      end,
      case
        when v_kind = 'evaluation' then v_owner_id
        when v_disposition in ('sale', 'prepared_waste') then v_id
        else null
      end,
      case
        when v_disposition in ('sale', 'prepared_waste') then v_snap.ordered_at
        else null
      end,
      case
        when v_disposition in ('sale', 'prepared_waste') then v_snap.shift_id
        else null
      end,
      case
        when v_disposition in ('sale', 'prepared_waste') then v_event
        else null
      end,
      v_sig,
      c_algorithm,
      v_reqs,
      case
        when v_exact ->> 'status' = 'ready' then v_exact -> 'requirements'
        else null
      end,
      v_exact -> 'provenance',
      v_causes,
      v_retire_batch,
      v_batch,
      v_reversal,
      p_work_generation,
      p_attempt_id
    );

  v_linked := 0;
  if v_batch is not null or v_dep_batch is not null then
    insert into
      app.order_cost_movement_links (
        movement_id,
        application_id,
        order_id,
        item_id,
        event_position,
        piece_position
      )
    select
      sm.id,
      v_id,
      p_order_id,
      sm.item_id,
      sm.event_position,
      sm.piece_position
    from
      app.stock_movements sm
    where
      (
        (
          (v_closed_post or v_dep_batch is not null)
          and sm.batch_id = any (pg_catalog.array_remove(array[v_batch, v_dep_batch], null))
          and sm.movement_type = 'closed_period'
          and (
            sm.source_id = p_order_id
            or exists (
              select
                1
              from
                app.closed_period_sources src
                join app.stock_movements original on original.id::text = src.source_id
              where
                src.movement_id = sm.id
                and src.source_kind = 'return'
                and (
                  original.source_id = p_order_id
                  or exists (
                    select
                      1
                    from
                      app.order_cost_movement_links prior
                    where
                      prior.order_id = p_order_id
                      and prior.movement_id = original.id
                  )
                )
            )
          )
        )
        or (
          not v_closed_post
          and v_batch is not null
          and sm.batch_id = v_batch
          and sm.source_type = 'engine'
          and sm.source_id = v_id::text
          and sm.movement_type in ('sale', 'waste')
        )
      );

    get diagnostics v_linked = row_count;

    v_expected := coalesce(pg_catalog.jsonb_array_length(v_lines), 0);

    if v_linked < v_expected then
      raise exception 'engine posting did not link every requirement'
        using errcode = '55000';
    end if;
  end if;

  update app.order_cost_state h
  set
    latest_input_id = v_input.id,
    latest_application_id = v_id,
    owner_application_id = case
      when v_kind = 'evaluation' then v_owner_id
      when v_disposition in ('sale', 'prepared_waste') then
        case
          when v_linked > 0 or v_owner_id is null then v_id
          else v_owner_id
        end
      else null
    end,
    disposition = v_disposition,
    signature = v_sig,
    causes = v_causes,
    event_position = coalesce(h.event_position, v_event),
    evaluated_at = v_now,
    updated_at = v_now
  where
    h.order_id = p_order_id;

  -- The owner's closing decision (class none) is applied by closing the
  -- episode here, so its effect is still recorded against that decision.
  if v_open
  or (
    v_closing
    and v_ev.class = 'none'
  ) then
    -- A default that keeps the sale is the baseline, not a difference.
    if v_kind = 'posting'
    and not (
      v_ev.source = 'system_default'
      and v_disposition = 'sale'
    ) then
      select
        *
      into v_eff
      from
        app.disposition_effect (v_retire_batch, v_batch);

      insert into
        app.order_disposition_applications (
          application_id,
          event_id,
          order_id,
          stock_qty_delta,
          stock_value_delta,
          cogs_cost_delta,
          waste_cost_delta,
          profit_delta
        )
      values
        (
          v_id,
          v_ev.id,
          p_order_id,
          v_eff.stock_qty_delta,
          v_eff.stock_value_delta,
          v_eff.cogs_cost_delta,
          v_eff.waste_cost_delta,
          v_eff.profit_delta
        );
    end if;

    if v_open then
      update app.order_disposition_state ds
      set
        class = v_ctx ->> 'class',
        review_reason = coalesce(
          v_hold,
          case
            when v_ctx ->> 'class' = 'unresolved_refund' then 'unresolved_refund'
          end
        ),
        cost_input_id = v_input.id,
        context = v_ctx - 'exact' - 'res',
        token = app.disposition_token (v_ctx, v_ev.id),
        updated_at = v_now
      where
        ds.order_id = p_order_id;
    end if;
  end if;

  -- The episode of an order that is ordinary again closes only now that its
  -- application is recorded, with the closing decision's effect already linked.
  if v_closing then
    update app.order_disposition_state ds
    set
      is_open = false,
      class = null,
      review_reason = null,
      cost_input_id = v_input.id,
      context = v_ctx - 'exact' - 'res',
      token = null,
      updated_at = v_now
    where
      ds.order_id = p_order_id;
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return pg_catalog.jsonb_build_object(
    'outcome',
    case
      when v_disposition in ('sale', 'prepared_waste')
      and v_kind = 'posting' then 'applied'
      when v_disposition in ('sale', 'prepared_waste') then 'unchanged'
      else v_disposition
    end,
    'reason',
    v_reason,
    'application_id',
    v_id,
    'receipt_kind',
    v_kind
  );
end;
$$;

create or replace function app.ingest_pos_batch (
  p_run_id bigint,
  p_shifts jsonb,
  p_orders jsonb,
  p_scope jsonb
) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_status text;
  v_mode text;
  v_scope_applied boolean;
  v_started_at timestamptz;
  v_scope_key text;
  v_key_count int;
  v_from timestamptz;
  v_shift jsonb;
  v_order jsonb;
  v_lines jsonb;
  v_shift_wrote int;
  v_existing app.pos_orders;
  v_conflict boolean;
  v_missing_id text;
  v_order_id text;
  v_shift_id text;
  v_status_order text;
  v_ordered_at timestamptz;
  v_update_time timestamptz;
  v_hash text;
  v_attempts int;
  v_inserted int := 0;
  v_updated int := 0;
  v_unchanged int := 0;
  v_stale int := 0;
  v_missing int := 0;
  v_shifts_upserted int := 0;
  v_shifts_skipped int := 0;
  v_tx jsonb;
  v_clean jsonb;
  v_seen text[];
  v_drawer_cash numeric(14, 2);
  v_drawer_credit numeric(14, 2);
  v_tx_id text;
  v_tx_order text;
  v_tx_type integer;
  v_tx_amount numeric(14, 2);
  v_tx_at timestamptz;
  v_transactions integer := 0;
  v_old_txs jsonb;
  v_pending_shifts jsonb := '[]'::jsonb;
  v_cost_orders text[] := '{}'::text[];
  v_refund_orders text[];
  v_cost_order text;
begin
  perform app.assert_pos_write_allowed ();

  lock table app.pos_sync_runs in row exclusive mode;

  if p_run_id is null then
    raise exception 'p_run_id is required'
      using errcode = '22023';
  end if;

  if p_shifts is null or pg_catalog.jsonb_typeof(p_shifts) <> 'array' then
    raise exception 'p_shifts must be a jsonb array'
      using errcode = '22023';
  end if;

  if p_orders is null or pg_catalog.jsonb_typeof(p_orders) <> 'array' then
    raise exception 'p_orders must be a jsonb array'
      using errcode = '22023';
  end if;

  select
    r.status,
    r.mode,
    r.scope_applied,
    r.started_at
  into
    v_status,
    v_mode,
    v_scope_applied,
    v_started_at
  from
    app.pos_sync_runs r
  where
    r.id = p_run_id
  for update;

  if not found then
    raise exception 'unknown pos_sync_run id'
      using errcode = '22023';
  end if;

  if v_status <> 'running' then
    raise exception 'pos_sync_run is not running'
      using errcode = '22023';
  end if;

  v_scope_key := null;
  v_from := null;

  if p_scope is not null then
    if pg_catalog.jsonb_typeof(p_scope) <> 'object' then
      raise exception 'p_scope must be a jsonb object or null'
        using errcode = '22023';
    end if;

    if v_scope_applied then
      raise exception 'scope already applied for this run'
        using errcode = '22023';
    end if;

    select
      pg_catalog.count(*)
    into v_key_count
    from
      pg_catalog.jsonb_object_keys(p_scope) as k;

    if v_key_count <> 1 then
      raise exception 'p_scope must contain exactly one of shift_ids, from, or all'
        using errcode = '22023';
    end if;

    select
      k.key
    into v_scope_key
    from
      pg_catalog.jsonb_object_keys(p_scope) as k (key);

    if v_scope_key = 'shift_ids' then
      if pg_catalog.jsonb_typeof(p_scope -> 'shift_ids') <> 'array' then
        raise exception 'shift_ids must be a jsonb array'
          using errcode = '22023';
      end if;

      if exists (
        select
          1
        from
          pg_catalog.jsonb_array_elements(p_scope -> 'shift_ids') as e (value)
        where
          pg_catalog.jsonb_typeof(e.value) <> 'string'
          or coalesce(length(pg_catalog.btrim(e.value #>> '{}')), 0) = 0
      ) then
        raise exception 'shift_ids must be non-empty strings'
          using errcode = '22023';
      end if;
    elsif v_scope_key = 'from' then
      v_from := (p_scope ->> 'from')::timestamptz;

      if v_from is null or not pg_catalog.isfinite(v_from) then
        raise exception 'scope from must be a finite timestamp'
          using errcode = '22023';
      end if;
    elsif v_scope_key = 'all' then
      if p_scope -> 'all' is distinct from 'true'::jsonb then
        raise exception 'scope all must be true'
          using errcode = '22023';
      end if;
    else
      raise exception 'p_scope must contain exactly one of shift_ids, from, or all'
        using errcode = '22023';
    end if;

    if (
      v_mode = 'recent'
      and v_scope_key is distinct from 'shift_ids'
    )
    or (
      v_mode = 'window35'
      and v_scope_key is distinct from 'from'
    )
    or (
      v_mode = 'full'
      and v_scope_key is distinct from 'all'
    ) then
      raise exception 'p_scope does not match the sync run mode'
        using errcode = '22023';
    end if;
  end if;

  if exists (
    select
      1
    from
      pg_catalog.jsonb_array_elements(p_shifts) as e (value)
    where
      coalesce(e.value ->> 'id', '') = ''
  ) then
    raise exception 'shift id is required'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      pg_catalog.jsonb_array_elements(p_shifts) as e (value)
    group by
      e.value ->> 'id'
    having
      pg_catalog.count(*) > 1
  ) then
    raise exception 'duplicate shift id in batch'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      pg_catalog.jsonb_array_elements(p_orders) as e (value)
    where
      coalesce(e.value ->> 'id', '') = ''
  ) then
    raise exception 'order id is required'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      pg_catalog.jsonb_array_elements(p_orders) as e (value)
    group by
      e.value ->> 'id'
    having
      pg_catalog.count(*) > 1
  ) then
    raise exception 'duplicate order id in batch'
      using errcode = '22023';
  end if;

  for v_shift in
    select
      e.value
    from
      pg_catalog.jsonb_array_elements(p_shifts) as e (value)
    order by
      e.value ->> 'id'
  loop
    if pg_catalog.jsonb_typeof(v_shift) <> 'object' then
      raise exception 'each shift must be a jsonb object'
        using errcode = '22023';
    end if;

    if pg_catalog.jsonb_typeof(v_shift -> 'is_active') is distinct from 'boolean' then
      raise exception 'is_active must be a boolean'
        using errcode = '22023';
    end if;

    if (v_shift ->> 'opened_at')::timestamptz is null
    or not pg_catalog.isfinite((v_shift ->> 'opened_at')::timestamptz) then
      raise exception 'opened_at must be a finite timestamp'
        using errcode = '22023';
    end if;

    if v_shift -> 'closed_at' is not null
    and v_shift -> 'closed_at' <> 'null'::jsonb
    and (
      (v_shift ->> 'closed_at')::timestamptz is null
      or not pg_catalog.isfinite((v_shift ->> 'closed_at')::timestamptz)
    ) then
      raise exception 'closed_at must be a finite timestamp or null'
        using errcode = '22023';
    end if;

    if (v_shift ->> 'pos_update_time')::timestamptz is null
    or not pg_catalog.isfinite((v_shift ->> 'pos_update_time')::timestamptz) then
      raise exception 'pos_update_time must be a finite timestamp'
        using errcode = '22023';
    end if;

    v_drawer_cash := null;
    v_drawer_credit := null;

    if v_shift -> 'drawer_cash_net' is null
    or v_shift -> 'drawer_cash_net' = 'null'::jsonb then
      v_drawer_cash := null;
    elsif pg_catalog.jsonb_typeof(v_shift -> 'drawer_cash_net') not in ('number', 'string') then
      raise exception 'drawer_cash_net must be a finite number or null'
        using errcode = '22023';
    else
      begin
        v_drawer_cash := app.pos_money ((v_shift ->> 'drawer_cash_net')::numeric);
      exception
        when invalid_text_representation
        or numeric_value_out_of_range
        or invalid_parameter_value then
          raise exception 'drawer_cash_net must be a finite number or null'
            using errcode = '22023';
      end;
    end if;

    if v_shift -> 'drawer_credit' is null
    or v_shift -> 'drawer_credit' = 'null'::jsonb then
      v_drawer_credit := null;
    elsif pg_catalog.jsonb_typeof(v_shift -> 'drawer_credit') not in ('number', 'string') then
      raise exception 'drawer_credit must be a finite number or null'
        using errcode = '22023';
    else
      begin
        v_drawer_credit := app.pos_money ((v_shift ->> 'drawer_credit')::numeric);
      exception
        when invalid_text_representation
        or numeric_value_out_of_range
        or invalid_parameter_value then
          raise exception 'drawer_credit must be a finite number or null'
            using errcode = '22023';
      end;
    end if;

    if v_shift -> 'transactions' is null
    or pg_catalog.jsonb_typeof(v_shift -> 'transactions') is distinct from 'array' then
      raise exception 'transactions must be a jsonb array'
        using errcode = '22023';
    end if;

    v_clean := '[]'::jsonb;
    v_seen := '{}'::text[];

    for v_tx in
      select
        e.value
      from
        pg_catalog.jsonb_array_elements(v_shift -> 'transactions') as e (value)
    loop
      if pg_catalog.jsonb_typeof(v_tx) is distinct from 'object' then
        raise exception 'each transaction must be a jsonb object'
          using errcode = '22023';
      end if;

      v_tx_id := pg_catalog.btrim(v_tx ->> 'tx_id');

      if v_tx_id is null or length(v_tx_id) = 0 then
        raise exception 'tx_id is required'
          using errcode = '22023';
      end if;

      if v_tx_id = any (v_seen) then
        raise exception 'duplicate tx_id'
          using errcode = '22023';
      end if;

      v_seen := v_seen || v_tx_id;

      if v_tx -> 'order_id' is null
      or v_tx -> 'order_id' = 'null'::jsonb then
        v_tx_order := null;
      elsif pg_catalog.jsonb_typeof(v_tx -> 'order_id') is distinct from 'string' then
        raise exception 'order_id must be a string or null'
          using errcode = '22023';
      else
        v_tx_order := nullif(pg_catalog.btrim(v_tx ->> 'order_id'), '');
      end if;

      if pg_catalog.jsonb_typeof(v_tx -> 'tx_type') is distinct from 'number'
      or coalesce(v_tx ->> 'tx_type', '') !~ '^-?[0-9]+$' then
        raise exception 'tx_type must be an integer'
          using errcode = '22023';
      end if;

      begin
        v_tx_type := (v_tx ->> 'tx_type')::integer;
      exception
        when numeric_value_out_of_range then
          raise exception 'tx_type must be an integer'
            using errcode = '22023';
      end;

      if v_tx -> 'amount' is null
      or pg_catalog.jsonb_typeof(v_tx -> 'amount') not in ('number', 'string') then
        raise exception 'amount must be a finite number'
          using errcode = '22023';
      end if;

      begin
        v_tx_amount := app.pos_money ((v_tx ->> 'amount')::numeric);
      exception
        when invalid_text_representation
        or numeric_value_out_of_range
        or invalid_parameter_value then
          raise exception 'amount must be a finite number'
            using errcode = '22023';
      end;

      if pg_catalog.jsonb_typeof(v_tx -> 'occurred_at') is distinct from 'string' then
        raise exception 'occurred_at must be a finite timestamp'
          using errcode = '22023';
      end if;

      begin
        v_tx_at := (v_tx ->> 'occurred_at')::timestamptz;
      exception
        when invalid_datetime_format
        or datetime_field_overflow
        or invalid_text_representation then
          raise exception 'occurred_at must be a finite timestamp'
            using errcode = '22023';
      end;

      if v_tx_at is null or not pg_catalog.isfinite(v_tx_at) then
        raise exception 'occurred_at must be a finite timestamp'
          using errcode = '22023';
      end if;

      v_clean := v_clean || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'tx_id',
          v_tx_id,
          'order_id',
          v_tx_order,
          'tx_type',
          v_tx_type,
          'amount',
          v_tx_amount,
          'occurred_at',
          v_tx_at
        )
      );
    end loop;


    with
      upserted as (
        insert into
          app.pos_shifts (
            id,
            opened_at,
            closed_at,
            is_active,
            pos_update_time,
            drawer_cash_net,
            drawer_credit,
            synced_at
          )
        values
          (
            v_shift ->> 'id',
            (v_shift ->> 'opened_at')::timestamptz,
            case
              when v_shift -> 'closed_at' is null
              or v_shift -> 'closed_at' = 'null'::jsonb then null
              else (v_shift ->> 'closed_at')::timestamptz
            end,
            (v_shift ->> 'is_active')::boolean,
            (v_shift ->> 'pos_update_time')::timestamptz,
            v_drawer_cash,
            v_drawer_credit,
            pg_catalog.now()
          )
        on conflict (id) do update
        set
          opened_at = excluded.opened_at,
          closed_at = excluded.closed_at,
          is_active = excluded.is_active,
          pos_update_time = excluded.pos_update_time,
          drawer_cash_net = excluded.drawer_cash_net,
          drawer_credit = excluded.drawer_credit,
          synced_at = pg_catalog.now()
        where
          app.pos_shifts.pos_update_time <= excluded.pos_update_time
        returning
          id
      )
    select
      pg_catalog.count(*)::int
    into v_shift_wrote
    from
      upserted;

    if v_shift_wrote = 0 then
      v_shifts_skipped := v_shifts_skipped + 1;
    else
      v_shifts_upserted := v_shifts_upserted + 1;
    end if;

    -- Whenever presented, not only when the shift row is written. The
    -- subcollection can change while updateTime does not. One run is running
    -- at a time, this function locks that run, and the presented array is the
    -- complete subcollection read. Shifts are sent on the first chunk only.
    select
      coalesce(
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'tx_id',
            tx.tx_id,
            'order_id',
            tx.order_id,
            'tx_type',
            tx.tx_type,
            'amount',
            tx.amount,
            'occurred_at',
            tx.occurred_at
          )
          order by
            tx.tx_id
        ),
        '[]'::jsonb
      )
    into v_old_txs
    from
      app.pos_shift_transactions tx
    where
      tx.shift_id = v_shift ->> 'id';

    delete from app.pos_shift_transactions
    where
      shift_id = v_shift ->> 'id';

    insert into
      app.pos_shift_transactions (
        shift_id,
        tx_id,
        order_id,
        tx_type,
        amount,
        occurred_at
      )
    select
      v_shift ->> 'id',
      e.value ->> 'tx_id',
      e.value ->> 'order_id',
      (e.value ->> 'tx_type')::integer,
      (e.value ->> 'amount')::numeric(14, 2),
      (e.value ->> 'occurred_at')::timestamptz
    from
      pg_catalog.jsonb_array_elements(v_clean) as e (value)
    order by
      e.value ->> 'tx_id';

    v_transactions := v_transactions + coalesce(pg_catalog.jsonb_array_length(v_clean), 0);

    -- Remember the normalized sets. Revisions are appended after orders so a
    -- delete/insert with the same accounting fields does not become a revision
    -- by itself, and cost inputs see the new set.
    v_pending_shifts := v_pending_shifts || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'shift_id',
        v_shift ->> 'id',
        'before',
        v_old_txs,
        'after',
        v_clean
      )
    );

    update app.pos_sync_runs as run
    set
      presented_shift_ids = (
        select
          coalesce(
            pg_catalog.array_agg(distinct presented.shift_id order by presented.shift_id),
            '{}'::text[]
          )
        from
          pg_catalog.unnest(
            run.presented_shift_ids || array[v_shift ->> 'id']::text[]
          ) as presented (shift_id)
      )
    where
      run.id = p_run_id;
  end loop;

  for v_order in
    select
      e.value
    from
      pg_catalog.jsonb_array_elements(p_orders) as e (value)
    order by
      e.value ->> 'id'
  loop
    if pg_catalog.jsonb_typeof(v_order) <> 'object' then
      raise exception 'each order must be a jsonb object'
        using errcode = '22023';
    end if;

    v_order_id := v_order ->> 'id';
    v_shift_id := v_order ->> 'shift_id';
    v_status_order := v_order ->> 'status';
    v_hash := v_order ->> 'content_hash';
    v_ordered_at := (v_order ->> 'ordered_at')::timestamptz;
    v_update_time := (v_order ->> 'pos_update_time')::timestamptz;

    if v_shift_id is null or length(pg_catalog.btrim(v_shift_id)) = 0 then
      raise exception 'shift_id is required'
        using errcode = '22023';
    end if;

    if v_ordered_at is null or not pg_catalog.isfinite(v_ordered_at) then
      raise exception 'ordered_at must be a finite timestamp'
        using errcode = '22023';
    end if;

    if v_update_time is null or not pg_catalog.isfinite(v_update_time) then
      raise exception 'pos_update_time must be a finite timestamp'
        using errcode = '22023';
    end if;

    if v_hash is null or v_hash !~ '^[0-9a-f]{64}$' then
      raise exception 'content_hash must be a sha256 hex digest'
        using errcode = '22023';
    end if;

    v_lines := v_order -> 'lines';

    if v_lines is null or v_lines = 'null'::jsonb then
      v_lines := '[]'::jsonb;
    end if;

    insert into
      app.pos_sync_run_orders (run_id, order_id)
    values
      (p_run_id, v_order_id)
    on conflict (run_id, order_id) do nothing;

    v_attempts := 0;

    loop
      v_attempts := v_attempts + 1;

      if v_attempts > 3 then
        raise exception 'could not lock POS order'
          using errcode = '40001';
      end if;

      select
        o.*
      into v_existing
      from
        app.pos_orders o
      where
        o.id = v_order_id
      for update;

      if not found then
        v_conflict := false;

        begin
          insert into
            app.pos_orders (
              id,
              order_number,
              shift_id,
              status,
              order_type,
              payment_type,
              ordered_at,
              subtotal,
              discount,
              tax,
              service_tax,
              delivery_fee,
              total,
              financial_revision,
              last_financial_operation_key,
              pos_update_time,
              content_hash,
              version,
              missing_from_pos,
              first_synced_at,
              last_synced_at
            )
          values
            (
              v_order_id,
              case
                when v_order -> 'order_number' is null
                or v_order -> 'order_number' = 'null'::jsonb then null
                else (v_order ->> 'order_number')::int
              end,
              v_shift_id,
              v_status_order,
              nullif(pg_catalog.btrim(v_order ->> 'order_type'), ''),
              nullif(pg_catalog.btrim(v_order ->> 'payment_type'), ''),
              v_ordered_at,
              app.pos_money ((v_order ->> 'subtotal')::numeric),
              app.pos_money ((v_order ->> 'discount')::numeric),
              app.pos_money ((v_order ->> 'tax')::numeric),
              app.pos_money ((v_order ->> 'service_tax')::numeric),
              app.pos_money ((v_order ->> 'delivery_fee')::numeric),
              app.pos_money ((v_order ->> 'total')::numeric),
              case
                when v_order -> 'financial_revision' is null
                or v_order -> 'financial_revision' = 'null'::jsonb then null
                else (v_order ->> 'financial_revision')::int
              end,
              nullif(
                pg_catalog.btrim(v_order ->> 'last_financial_operation_key'),
                ''
              ),
              v_update_time,
              v_hash,
              1,
              false,
              pg_catalog.now(),
              pg_catalog.now()
            );
        exception
          when unique_violation then
            v_conflict := true;
        end;

        if v_conflict then
          continue;
        end if;

        perform app.replace_pos_order_lines (v_order_id, v_lines);

        -- Version is already stored. Capture the lines just written, not a trigger.
        perform app.capture_pos_order_snapshot (v_order_id, p_run_id, 'sync');

        v_cost_orders := v_cost_orders || v_order_id;
        v_inserted := v_inserted + 1;
        exit;
      elsif v_update_time < v_existing.pos_update_time then
        -- The payload is older than the stored document. Presence in this read
        -- still means the order is not missing.
        if v_existing.missing_from_pos then
          update app.pos_orders
          set
            missing_from_pos = false
          where
            id = v_order_id;

          v_cost_orders := v_cost_orders || v_order_id;
        end if;

        v_stale := v_stale + 1;
        exit;
      elsif v_update_time = v_existing.pos_update_time
      and v_hash = v_existing.content_hash then
        if v_existing.missing_from_pos then
          update app.pos_orders
          set
            missing_from_pos = false,
            last_synced_at = pg_catalog.now()
          where
            id = v_order_id;

          v_cost_orders := v_cost_orders || v_order_id;
          v_updated := v_updated + 1;
        else
          v_unchanged := v_unchanged + 1;
        end if;

        exit;
      else
        update app.pos_orders
        set
          order_number = case
            when v_order -> 'order_number' is null
            or v_order -> 'order_number' = 'null'::jsonb then null
            else (v_order ->> 'order_number')::int
          end,
          shift_id = v_shift_id,
          status = v_status_order,
          order_type = nullif(pg_catalog.btrim(v_order ->> 'order_type'), ''),
          payment_type = nullif(pg_catalog.btrim(v_order ->> 'payment_type'), ''),
          ordered_at = v_ordered_at,
          subtotal = app.pos_money ((v_order ->> 'subtotal')::numeric),
          discount = app.pos_money ((v_order ->> 'discount')::numeric),
          tax = app.pos_money ((v_order ->> 'tax')::numeric),
          service_tax = app.pos_money ((v_order ->> 'service_tax')::numeric),
          delivery_fee = app.pos_money ((v_order ->> 'delivery_fee')::numeric),
          total = app.pos_money ((v_order ->> 'total')::numeric),
          financial_revision = case
            when v_order -> 'financial_revision' is null
            or v_order -> 'financial_revision' = 'null'::jsonb then null
            else (v_order ->> 'financial_revision')::int
          end,
          last_financial_operation_key = nullif(
            pg_catalog.btrim(v_order ->> 'last_financial_operation_key'),
            ''
          ),
          pos_update_time = v_update_time,
          content_hash = v_hash,
          version = app.pos_orders.version + 1,
          missing_from_pos = false,
          last_synced_at = pg_catalog.now()
        where
          id = v_order_id;

        perform app.replace_pos_order_lines (v_order_id, v_lines);

        -- Version is already stored. Capture the lines just written, not a trigger.
        perform app.capture_pos_order_snapshot (v_order_id, p_run_id, 'sync');

        v_cost_orders := v_cost_orders || v_order_id;
        v_updated := v_updated + 1;
        exit;
      end if;
    end loop;
  end loop;

  if v_scope_key is not null then
    -- Update in id order, matching the per-order lock order above.
    for v_missing_id in
      select
        o.id
      from
        app.pos_orders o
      where
        o.missing_from_pos = false
        and o.last_synced_at < v_started_at
        and not exists (
          select
            1
          from
            app.pos_sync_run_orders s
          where
            s.run_id = p_run_id
            and s.order_id = o.id
        )
        and (
          v_scope_key = 'all'
          or (
            v_scope_key = 'from'
            and o.ordered_at >= v_from
          )
          or (
            v_scope_key = 'shift_ids'
            and o.shift_id in (
              select
                pg_catalog.jsonb_array_elements_text(p_scope -> 'shift_ids')
            )
          )
        )
      order by
        o.id
    loop
      update app.pos_orders
      set
        missing_from_pos = true
      where
        id = v_missing_id
        and missing_from_pos = false;

      if found then
        v_missing := v_missing + 1;
        v_cost_orders := v_cost_orders || v_missing_id;
      end if;
    end loop;

    update app.pos_sync_runs
    set
      scope_applied = true,
      scope_kind = v_scope_key,
      scope_from = case
        when v_scope_key = 'from' then v_from
        else null
      end,
      scope_shift_ids = case
        when v_scope_key = 'shift_ids' then coalesce(
          (
            select
              pg_catalog.array_agg(distinct scope_shift.value order by scope_shift.value)
            from
              pg_catalog.jsonb_array_elements_text(p_scope -> 'shift_ids') as scope_shift (value)
          ),
          '{}'::text[]
        )
        else '{}'::text[]
      end
    where
      id = p_run_id;
  end if;

  -- Refund revisions, then one cost input per affected order, after the
  -- mirror writes. Orders already locked above stay locked. Any other order
  -- is locked here in id order. This does not take the posting lock.
  v_refund_orders := app.capture_pos_refund_revisions (p_run_id, v_pending_shifts);
  v_cost_orders := v_cost_orders || coalesce(v_refund_orders, '{}'::text[]);

  for v_cost_order in
    select distinct
      candidate.order_id
    from
      pg_catalog.unnest(v_cost_orders) as candidate (order_id)
    where
      candidate.order_id is not null
      and exists (
        select
          1
        from
          app.pos_orders existing_order
        where
          existing_order.id = candidate.order_id
      )
    order by
      candidate.order_id
  loop
    perform app.append_pos_cost_input (v_cost_order, p_run_id, 'sync');
  end loop;

  return pg_catalog.jsonb_build_object(
    'inserted',
    v_inserted,
    'updated',
    v_updated,
    'unchanged',
    v_unchanged,
    'stale',
    v_stale,
    'missing',
    v_missing,
    'shifts_upserted',
    v_shifts_upserted,
    'shifts_skipped',
    v_shifts_skipped,
    'transactions',
    v_transactions
  );
end;
$$;

create or replace function app.post_backdated_batch (p_batch_id uuid, p_pending jsonb) returns bigint[] language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  e record;
  r record;
  v_seed uuid[] := '{}'::uuid[];
  v_times timestamptz[] := '{}'::timestamptz[];
  v_types text[] := '{}'::text[];
  v_set uuid[];
  v_ids bigint[] := '{}'::bigint[];
  v_id bigint;
  v_shift text;
  v_bucket text;
  v_at timestamptz;
  v_has_cover boolean := false;
  v_window timestamptz;
  v_closed_pending jsonb := '[]'::jsonb;
  v_open_pending jsonb := '[]'::jsonb;
  v_pure_purchase boolean := false;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_pending is null
  or pg_catalog.jsonb_typeof(p_pending) <> 'array' then
    raise exception 'recompute result is out of range'
      using errcode = '22023';
  end if;

  v_posting_token := app.open_accounting_posting('post_backdated_batch', p_batch_id);
  v_window := app.restatement_window_start (app.note_change_instant ());

  select
    coalesce(
      pg_catalog.jsonb_agg(elem.value) filter (
        where
          (elem.value ->> 'occurred_at')::timestamptz < v_window
      ),
      '[]'::jsonb
    ),
    coalesce(
      pg_catalog.jsonb_agg(elem.value) filter (
        where
          (elem.value ->> 'occurred_at')::timestamptz >= v_window
      ),
      '[]'::jsonb
    )
  into
    v_closed_pending,
    v_open_pending
  from
    pg_catalog.jsonb_array_elements(p_pending) as elem (value);

  if pg_catalog.jsonb_array_length(v_closed_pending) > 0 then
    v_ids := app.post_closed_backdated_batch (p_batch_id, v_closed_pending);
  end if;

  if pg_catalog.jsonb_array_length(v_open_pending) = 0 then
    perform app.finish_accounting_posting(v_posting_token);
    return v_ids;
  end if;

  p_pending := v_open_pending;

  lock table app.pos_shifts in share mode;

  if p_pending is null
  or pg_catalog.jsonb_typeof(p_pending) <> 'array' then
    raise exception 'recompute result is out of range'
      using errcode = '22023';
  end if;

  for e in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(p_pending) as elem (value)
  loop
    v_at := (e.value ->> 'occurred_at')::timestamptz;

    if v_at is null or not pg_catalog.isfinite(v_at) then
      raise exception 'occurred_at must be a finite timestamp'
        using errcode = '22023';
    end if;

    v_seed := v_seed || (e.value ->> 'item_id')::uuid;
    v_times := v_times || v_at;
    v_types := v_types || (e.value ->> 'movement_type');
  end loop;

  v_set := app.recompute_item_set (v_seed);

  perform app.prepare_balance_locks (v_set);

  perform app.assert_not_before_opening (v_seed, v_times, v_types);

  select
    coalesce(
      bool_and(
        elem.value ->> 'movement_type' = 'purchase'
        and coalesce((elem.value ->> 'quantity')::numeric, 0) > 0
        and coalesce((elem.value ->> 'is_input_total')::boolean, false)
        and (elem.value ->> 'unit_cost') is not null
        and (elem.value ->> 'total_cost') is not null
      ),
      false
    )
  into v_pure_purchase
  from
    pg_catalog.jsonb_array_elements(p_pending) as elem (value);

  -- A pure purchase batch has fixed input costs and never splits into pieces,
  -- so it inserts directly and runs one confirming walk instead of dry+write.
  if v_pure_purchase then
    for e in
      select
        elem.value
      from
        pg_catalog.jsonb_array_elements(p_pending) as elem (value)
      order by
        (elem.value ->> 'line_key')::integer asc
    loop
      insert into
        app.stock_movements (
          batch_id,
          item_id,
          movement_type,
          occurred_at,
          quantity,
          unit_cost,
          total_cost,
          is_provisional,
          shift_id,
          source_type,
          source_id,
          note
        )
      values
        (
          p_batch_id,
          (e.value ->> 'item_id')::uuid,
          'purchase'::app.movement_type,
          (e.value ->> 'occurred_at')::timestamptz,
          (e.value ->> 'quantity')::numeric,
          app.assert_recompute_range ((e.value ->> 'unit_cost')::numeric, 6, false),
          app.assert_recompute_range ((e.value ->> 'total_cost')::numeric, 2, false),
          false,
          e.value ->> 'shift_id',
          e.value ->> 'source_type',
          e.value ->> 'source_id',
          e.value ->> 'note'
        )
      returning
        id into v_id;

      v_ids := v_ids || v_id;
    end loop;

    perform app.replay_execute (v_set, '[]'::jsonb, p_batch_id, true);

    perform app.finish_accounting_posting(v_posting_token);
    return v_ids;
  end if;

  -- Count lines are anchors inside replay_execute. There is no count barrier.
  perform app.replay_execute (v_set, p_pending, p_batch_id, false);

  select
    exists (
      select
        1
      from
        ledger_scratch.recompute_cover_pair
    )
  into v_has_cover;

  for r in
    select
      p.*
    from
      ledger_scratch.recompute_piece p
    order by
      p.line_key asc,
      p.piece_no asc
  loop
    insert into
      app.stock_movements (
        batch_id,
        item_id,
        movement_type,
        occurred_at,
        quantity,
        unit_cost,
        total_cost,
        is_provisional,
        shift_id,
        source_type,
        source_id,
        note
      )
    values
      (
        p_batch_id,
        r.item_id,
        r.movement_type,
        r.occurred_at,
        r.quantity,
        r.unit_cost,
        r.total_cost,
        r.is_provisional,
        r.shift_id,
        r.source_type,
        r.source_id,
        r.note
      )
    returning
      id into v_id;

    if r.movement_type = 'purchase' then
      v_ids := v_ids || v_id;
    end if;

    v_bucket := app.profit_bucket (r.movement_type);

    if v_bucket is not null then
      v_shift := app.shift_for_target (v_id);

      perform app.note_period_revision (
        v_id,
        v_shift,
        v_bucket,
        r.total_cost,
        r.item_id,
        p_batch_id
      );
    end if;
  end loop;

  if v_has_cover then
    -- The dry walk valued the cover against synthetic ids. Replay the posted
    -- rows so the carrier and any later in-window sale land on the ledger.
    perform app.replay_execute (v_set, '[]'::jsonb, p_batch_id, true);
  else
    perform app.rebuild_derived_balances (v_seed, p_batch_id);
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return v_ids;
end;
$$;

create or replace function app.record_purchase (p_purchase jsonb) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_purchase_id uuid;
  v_batch_id uuid;
  v_purchased_at timestamptz;
  v_at_text text;
  v_supplier text;
  v_invoice_no text;
  v_note text;
  v_elem jsonb;
  v_item_text text;
  v_item_id uuid;
  v_name text;
  v_base_unit text;
  v_qty_text text;
  v_qty numeric;
  v_unit text;
  v_factor numeric;
  v_resolved_unit text;
  v_base_qty numeric;
  v_amount_text text;
  v_amount numeric;
  v_unit_cost numeric;
  v_total numeric := 0;
  v_n integer := 0;
  v_prev bigint;
  v_movement_id bigint;
  v_item_ids uuid[] := '{}'::uuid[];
  v_names text[] := '{}'::text[];
  v_qtys numeric[] := '{}'::numeric[];
  v_units text[] := '{}'::text[];
  v_base_qtys numeric[] := '{}'::numeric[];
  v_amounts numeric[] := '{}'::numeric[];
  v_unit_costs numeric[] := '{}'::numeric[];
  v_movement_ids bigint[] := '{}'::bigint[];
  v_factors numeric[] := '{}'::numeric[];
  v_base_units text[] := '{}'::text[];
  v_expected_bases text[] := '{}'::text[];
  v_expected_factors numeric[] := '{}'::numeric[];
  v_expected_base text;
  v_expected_factor_text text;
  v_expected_factor numeric;
  v_request_text text;
  v_request_id uuid;
  v_existing_id uuid;
  v_existing_at timestamptz;
  v_existing_supplier text;
  v_existing_invoice text;
  v_existing_note text;
  v_detail text;
  v_pending jsonb;
  v_times timestamptz[];
  v_type_fill text[];
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_purchase is null or pg_catalog.jsonb_typeof(p_purchase) <> 'object' then
    raise exception 'p_purchase must be a jsonb object'
      using errcode = '22023';
  end if;

  if p_purchase ? 'supplier'
  and pg_catalog.jsonb_typeof(p_purchase -> 'supplier') not in ('string', 'null') then
    raise exception 'supplier must be text'
      using errcode = '22023';
  end if;

  if p_purchase ? 'invoice_no'
  and pg_catalog.jsonb_typeof(p_purchase -> 'invoice_no') not in ('string', 'null') then
    raise exception 'invoice_no must be text'
      using errcode = '22023';
  end if;

  if p_purchase ? 'note'
  and pg_catalog.jsonb_typeof(p_purchase -> 'note') not in ('string', 'null') then
    raise exception 'note must be text'
      using errcode = '22023';
  end if;

  v_at_text := nullif(pg_catalog.btrim(p_purchase ->> 'purchased_at'), '');

  if v_at_text is null then
    raise exception 'purchased_at is required'
      using errcode = '22023';
  end if;

  begin
    v_purchased_at := v_at_text::timestamptz;
  exception
    when invalid_datetime_format or datetime_field_overflow then
      raise exception 'purchased_at must be a finite timestamp'
        using errcode = '22023';
  end;

  if v_purchased_at is null or not pg_catalog.isfinite(v_purchased_at) then
    raise exception 'purchased_at must be a finite timestamp'
      using errcode = '22023';
  end if;

  v_supplier := nullif(pg_catalog.btrim(p_purchase ->> 'supplier'), '');

  if v_supplier is not null and pg_catalog.char_length(v_supplier) > 120 then
    raise exception 'supplier must be at most 120 characters'
      using errcode = '22023';
  end if;

  v_invoice_no := nullif(pg_catalog.btrim(p_purchase ->> 'invoice_no'), '');

  if v_invoice_no is not null and pg_catalog.char_length(v_invoice_no) > 60 then
    raise exception 'invoice_no must be at most 60 characters'
      using errcode = '22023';
  end if;

  v_note := nullif(pg_catalog.btrim(p_purchase ->> 'note'), '');

  if v_note is not null and pg_catalog.char_length(v_note) > 500 then
    raise exception 'note must be at most 500 characters'
      using errcode = '22023';
  end if;

  if pg_catalog.jsonb_typeof(p_purchase -> 'lines') is distinct from 'array'
  or pg_catalog.jsonb_array_length(p_purchase -> 'lines') < 1
  or pg_catalog.jsonb_array_length(p_purchase -> 'lines') > 100 then
    raise exception 'lines must be a jsonb array of 1 to 100 purchase lines'
      using errcode = '22023';
  end if;

  for v_elem in
    select
      e.value
    from
      pg_catalog.jsonb_array_elements(p_purchase -> 'lines') as e (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each purchase line must be a jsonb object'
        using errcode = '22023';
    end if;

    v_item_text := nullif(pg_catalog.btrim(v_elem ->> 'item_id'), '');
    v_qty_text := nullif(pg_catalog.btrim(v_elem ->> 'quantity'), '');
    v_unit := nullif(pg_catalog.btrim(v_elem ->> 'unit'), '');
    v_amount_text := nullif(pg_catalog.btrim(v_elem ->> 'amount_paid'), '');

    if v_item_text is null
    or v_qty_text is null
    or v_unit is null
    or v_amount_text is null then
      raise exception 'item_id, quantity, unit, and amount_paid are required'
        using errcode = '22023';
    end if;

    if v_item_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'item_id must be a uuid'
        using errcode = '22023';
    end if;

    v_item_id := v_item_text::uuid;

    if v_qty_text !~ '^\d+(\.\d+)?$' then
      raise exception 'quantity must be a finite number > 0'
        using errcode = '22023';
    end if;

    v_qty := v_qty_text::numeric;

    if v_qty <> pg_catalog.round(v_qty, 6) then
      raise exception 'quantity must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    if v_qty <= 0 or v_qty >= 100000000000000 then
      raise exception 'quantity must be a finite number > 0'
        using errcode = '22023';
    end if;

    if v_amount_text !~ '^\d+(\.\d+)?$' then
      raise exception 'amount_paid must be a finite number >= 0'
        using errcode = '22023';
    end if;

    v_amount := v_amount_text::numeric;

    if v_amount <> pg_catalog.round(v_amount, 2) then
      raise exception 'amount_paid must be in piasters'
        using errcode = '22023';
    end if;

    if v_amount < 0 or v_amount >= 1000000000000 then
      raise exception 'amount_paid must be a finite number >= 0'
        using errcode = '22023';
    end if;

    -- Expected fields are syntax-checked here and compared with the catalog
    -- only after a replay miss. A missing value stays null so a saved draft
    -- can return before that check. array_append keeps a null element.
    v_expected_base := nullif(
      pg_catalog.btrim(v_elem ->> 'expected_base_unit'),
      ''
    );
    v_expected_factor_text := nullif(
      pg_catalog.btrim(v_elem ->> 'expected_factor'),
      ''
    );
    if v_expected_factor_text is null then
      v_expected_factor := null;
    elsif v_expected_factor_text !~ '^\d+(\.\d+)?$' then
      raise exception 'expected_factor is required'
        using errcode = '22023';
    else
      v_expected_factor := v_expected_factor_text::numeric;
    end if;

    v_item_ids := v_item_ids || v_item_id;
    v_qtys := v_qtys || v_qty;
    v_units := v_units || v_unit;
    v_amounts := v_amounts || v_amount;
    v_expected_bases := pg_catalog.array_append(v_expected_bases, v_expected_base);
    v_expected_factors := pg_catalog.array_append(
      v_expected_factors,
      v_expected_factor
    );
    v_n := v_n + 1;
  end loop;

  -- Replay uses the normalized payload only: trimmed text, timestamptz, uuid,
  -- and numerics already rejected when they would not fit the columns
  -- (quantity scale 6, amount_paid in piasters). No stock_items or conversion
  -- read has happened, so a deleted unit still returns the saved purchase.
  -- The advisory lock serializes this lookup with every other ledger write.
  -- purchases.request_id is unique as the final guard: a second insert that
  -- still raced fails and rolls its inflows back with this transaction.
  v_request_text := nullif(pg_catalog.btrim(p_purchase ->> 'request_id'), '');
  if v_request_text is not null then
    if v_request_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'request_id is required'
        using errcode = '22023';
    end if;
    v_request_id := v_request_text::uuid;
    select
      p.id,
      p.purchased_at,
      p.supplier,
      p.invoice_no,
      p.note
    into
      v_existing_id,
      v_existing_at,
      v_existing_supplier,
      v_existing_invoice,
      v_existing_note
    from
      app.purchases p
    where
      p.request_id = v_request_id;
    if found then
      if v_existing_at is distinct from v_purchased_at
      or v_existing_supplier is distinct from v_supplier
      or v_existing_invoice is distinct from v_invoice_no
      or v_existing_note is distinct from v_note
      or (
        select
          count(*)
        from
          app.purchase_lines pl
        where
          pl.purchase_id = v_existing_id
      ) is distinct from v_n
      or exists (
        select
          1
        from
          app.purchase_lines pl
          join rows from (pg_catalog.unnest(v_item_ids), pg_catalog.unnest(v_qtys), pg_catalog.unnest(v_units), pg_catalog.unnest(v_amounts)) with ordinality as u (item_id, quantity, unit, amount_paid, line_no) on u.line_no = pl.line_no
        where
          pl.purchase_id = v_existing_id
          and (
            pl.item_id is distinct from u.item_id
            or pl.quantity is distinct from u.quantity
            or pl.unit is distinct from u.unit
            or pl.amount_paid is distinct from u.amount_paid
          )
      ) then
        raise exception 'request_id already used for a different purchase'
          using errcode = '22023';
      end if;
      return v_existing_id;
    end if;
  end if;

  if v_request_id is null then
    raise exception 'request_id is required'
      using errcode = '22023';
  end if;

  -- First post for this request. Catalog reads stay under the posting lock.
  for v_i in 1..v_n loop
    v_item_id := v_item_ids[v_i];
    v_qty := v_qtys[v_i];
    v_unit := v_units[v_i];
    v_amount := v_amounts[v_i];

    select
      si.name,
      si.base_unit
    into
      v_name,
      v_base_unit
    from
      app.stock_items si
    where
      si.id = v_item_id;

    if not found then
      raise exception 'unknown stock_item id: %', v_item_id
        using errcode = '22023';
    end if;

    -- A reviewed base unit that no longer matches is refused before the unit
    -- name is resolved, so a stale unit name is not reported as unknown.
    if v_expected_bases[v_i] is not null
    and v_expected_bases[v_i] is distinct from v_base_unit then
      raise exception 'conversion changed'
        using errcode = '40001';
    end if;

    if v_unit = v_base_unit then
      v_factor := 1;
    else
      v_resolved_unit := app.resolve_unit_code(v_unit);

      if v_resolved_unit is null then
        raise exception 'unknown unit "%" for item %', v_unit, v_name
          using errcode = '22023';
      end if;

      v_factor := app.item_factor_at(v_item_id, v_resolved_unit, v_purchased_at);
    end if;

    v_base_qty := pg_catalog.round(v_qty * v_factor, 6);

    if v_base_qty <= 0 or v_base_qty >= 100000000000000 then
      raise exception 'purchase base quantity must be > 0'
        using errcode = '22023';
    end if;

    if v_amount = 0 then
      v_unit_cost := 0;
    else
      v_unit_cost := pg_catalog.round(v_amount / v_base_qty, 6);
    end if;

    if v_amount > 0 and v_unit_cost <= 0 then
      raise exception 'converted purchase unit_cost must be > 0'
        using errcode = '22023';
    end if;

    if v_unit_cost >= 100000000000000 then
      raise exception 'purchase unit_cost is out of range'
        using errcode = '22023';
    end if;

    v_total := v_total + v_amount;

    if v_total >= 1000000000000 then
      raise exception 'purchase total_paid is out of range'
        using errcode = '22023';
    end if;

    v_names := v_names || v_name;
    v_base_qtys := v_base_qtys || v_base_qty;
    v_unit_costs := v_unit_costs || v_unit_cost;
    v_factors := v_factors || v_factor;
    v_base_units := v_base_units || v_base_unit;
  end loop;

  for v_i in 1..v_n loop
    if v_expected_bases[v_i] is null or v_expected_factors[v_i] is null then
      raise exception 'expected_base_unit is required'
        using errcode = '22023';
    end if;

    if v_expected_bases[v_i] is distinct from v_base_units[v_i]
    or v_expected_factors[v_i] is distinct from v_factors[v_i] then
      raise exception 'conversion changed'
        using errcode = '40001';
    end if;
  end loop;

  v_purchase_id := pg_catalog.gen_random_uuid();
  v_batch_id := pg_catalog.gen_random_uuid();
  v_times := pg_catalog.array_fill(v_purchased_at, array[v_n]);
  v_type_fill := pg_catalog.array_fill('purchase'::text, array[v_n]);

  perform app.assert_not_before_opening (v_item_ids, v_times, v_type_fill);

  v_posting_token := app.open_accounting_posting('record_purchase', v_batch_id, 'purchase', v_purchase_id::text);

  -- A newest purchase that covers an open deficit still replays. The forward
  -- applicator would hide the checkpoint restore the cover has to walk.
  -- A purchase dated before the window is a closed receipt at the change,
  -- not a rewrite of the frozen day.
  if not app.batch_is_forward (v_item_ids, v_times)
  or v_purchased_at < app.restatement_window_start (app.note_change_instant ())
  or exists (
    select
      1
    from
      app.provisional_deficits open_deficit
    where
      open_deficit.item_id = any (v_item_ids)
      and open_deficit.qty_uncovered > 0
  ) then
    v_pending := '[]'::jsonb;

    for v_i in 1..v_n loop
      v_pending := v_pending || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'line_key',
          v_i,
          'batch_id',
          v_batch_id,
          'item_id',
          v_item_ids[v_i],
          'movement_type',
          'purchase',
          'occurred_at',
          v_purchased_at,
          'quantity',
          v_base_qtys[v_i],
          'unit_cost',
          v_unit_costs[v_i],
          'total_cost',
          v_amounts[v_i],
          'is_input_total',
          true,
          'shift_id',
          null,
          'source_type',
          'purchase',
          'source_id',
          v_purchase_id::text,
          'note',
          null
        )
      );
    end loop;

    begin
      v_movement_ids := app.post_backdated_batch (v_batch_id, v_pending);
    exception
      when sqlstate 'P0001' then
        get stacked diagnostics v_detail = pg_exception_detail;

        if sqlerrm in (
          'back-dated movement not supported yet',
          'movement is before opening stock'
        ) then
          raise exception using
            message = sqlerrm,
            errcode = 'P0001',
            detail = coalesce(nullif(v_detail, ''), v_names[1]);
        end if;

        raise;
    end;

    if coalesce(pg_catalog.cardinality(v_movement_ids), 0) <> v_n then
      raise exception 'purchase movement was not posted'
        using errcode = 'P0001';
    end if;
  else
  for v_i in 1..v_n loop
    v_name := v_names[v_i];
    v_prev := coalesce(
      (
        select
          max(sm.id)
        from
          app.stock_movements sm
        where
          sm.batch_id = v_batch_id
          and sm.item_id = v_item_ids[v_i]
          and sm.movement_type = 'purchase'
      ),
      0
    );

    begin
      perform app.apply_inflow_movement (
        v_batch_id,
        v_item_ids[v_i],
        'purchase'::app.movement_type,
        v_purchased_at,
        v_base_qtys[v_i],
        v_unit_costs[v_i],
        null,
        'purchase',
        v_purchase_id::text,
        null,
        v_amounts[v_i]
      );
    exception
      when sqlstate 'P0001' then
        get stacked diagnostics v_detail = pg_exception_detail;

        if sqlerrm in (
          'back-dated movement not supported yet',
          'movement is before opening stock'
        ) then
          raise exception using
            message = sqlerrm,
            errcode = 'P0001',
            detail = coalesce(nullif(v_detail, ''), v_name);
        end if;

        raise;
    end;

    select
      sm.id
    into v_movement_id
    from
      app.stock_movements sm
    where
      sm.batch_id = v_batch_id
      and sm.item_id = v_item_ids[v_i]
      and sm.movement_type = 'purchase'
      and sm.id > v_prev
    order by
      sm.id
    limit
      1;

    if v_movement_id is null then
      raise exception 'purchase movement was not posted'
        using errcode = 'P0001';
    end if;

    v_movement_ids := v_movement_ids || v_movement_id;
  end loop;

  end if;

  insert into
    app.purchases (
      id,
      request_id,
      purchased_at,
      supplier,
      invoice_no,
      note,
      total_paid,
      batch_id,
      created_by
    )
  values
    (
      v_purchase_id,
      v_request_id,
      v_purchased_at,
      v_supplier,
      v_invoice_no,
      v_note,
      v_total,
      v_batch_id,
      auth.uid ()
    );

  for v_i in 1..v_n loop
    insert into
      app.purchase_lines (
        purchase_id,
        line_no,
        item_id,
        quantity,
        unit,
        base_quantity,
        amount_paid,
        movement_id
      )
    values
      (
        v_purchase_id,
        v_i,
        v_item_ids[v_i],
        v_qtys[v_i],
        v_units[v_i],
        v_base_qtys[v_i],
        v_amounts[v_i],
        v_movement_ids[v_i]
      );
  end loop;

  perform app.finish_accounting_posting(v_posting_token);
  return v_purchase_id;
end;
$$;

create or replace function app.post_movements (p_movements jsonb) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_type text;
begin
  -- The ledger lock is taken before the activation read. A sale that
  -- waits while activation commits then sees the row and is refused.
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if pg_catalog.jsonb_typeof (p_movements) = 'array'
  and exists (
    select
      1
    from
      app.inventory_activation
  )
  and exists (
    select
      1
    from
      pg_catalog.jsonb_array_elements (p_movements) elem (value)
    where
      elem.value ->> 'movement_type' in ('sale', 'waste', 'count_adjustment')
  ) then
    select
      elem.value ->> 'movement_type'
    into v_type
    from
      pg_catalog.jsonb_array_elements (p_movements) elem (value)
    where
      elem.value ->> 'movement_type' in ('sale', 'waste', 'count_adjustment')
    limit
      1;

    raise exception 'disallowed movement_type in post_movements: %', v_type
      using errcode = '22023';
  end if;

  return app.post_movements_internal (p_movements);
end;
$$;

create function app.post_movements_with_batch (p_movements jsonb, p_batch_id uuid) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_batch_id uuid;
  v_elem jsonb;
  v_item_id uuid;
  v_type_text text;
  v_movement_type app.movement_type;
  v_occurred_at timestamptz;
  v_raw_qty numeric;
  v_unit text;
  v_raw_unit_cost numeric;
  v_shift_id text;
  v_source_type text;
  v_source_id text;
  v_note text;
  v_base_unit text;
  v_factor numeric(18, 9);
  v_resolved_unit text;
  v_qty numeric(20, 6);
  v_total_cost numeric(14, 2);
  v_unit_cost numeric(20, 6);
  v_item_ids uuid[] := '{}'::uuid[];
  v_types text[] := '{}'::text[];
  v_times timestamptz[] := '{}'::timestamptz[];
  v_qtys numeric[] := '{}'::numeric[];
  v_unit_costs numeric[] := '{}'::numeric[];
  v_totals numeric[] := '{}'::numeric[];
  v_shifts text[] := '{}'::text[];
  v_source_types text[] := '{}'::text[];
  v_source_ids text[] := '{}'::text[];
  v_notes text[] := '{}'::text[];
  v_n integer := 0;
  v_pending jsonb;
  v_signed numeric;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_movements is null
  or pg_catalog.jsonb_typeof(p_movements) <> 'array'
  or pg_catalog.jsonb_array_length(p_movements) = 0 then
    raise exception 'p_movements must be a non-empty jsonb array'
      using errcode = '22023';
  end if;

  v_batch_id := p_batch_id;

  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(p_movements) as elem (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each movement element must be a jsonb object'
        using errcode = '22023';
    end if;

    v_item_id := (v_elem ->> 'item_id')::uuid;
    v_type_text := v_elem ->> 'movement_type';
    v_occurred_at := (v_elem ->> 'occurred_at')::timestamptz;
    v_raw_qty := (v_elem ->> 'quantity')::numeric;
    v_unit := nullif(pg_catalog.btrim(v_elem ->> 'unit'), '');
    v_raw_unit_cost := (v_elem ->> 'unit_cost')::numeric;
    v_shift_id := v_elem ->> 'shift_id';
    v_source_type := v_elem ->> 'source_type';
    v_source_id := v_elem ->> 'source_id';
    v_note := v_elem ->> 'note';
    v_unit_cost := null;
    v_total_cost := null;

    if v_item_id is null or v_type_text is null or v_occurred_at is null or v_raw_qty is null then
      raise exception 'item_id, movement_type, occurred_at, and quantity are required'
        using errcode = '22023';
    end if;

    if v_raw_qty in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) then
      raise exception 'movement quantity must be a finite number'
        using errcode = '22023';
    end if;

    if v_raw_unit_cost is not null
    and v_raw_unit_cost in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) then
      raise exception 'movement unit_cost must be a finite number'
        using errcode = '22023';
    end if;

    if v_type_text in (
      'sale_reversal',
      'waste_reversal',
      'count_compensation'
    ) then
      raise exception 'disallowed movement_type in post_movements: %',
      v_type_text
        using errcode = '22023';
    end if;

    if v_type_text not in (
      'opening',
      'purchase',
      'sale',
      'waste',
      'count_adjustment'
    ) then
      raise exception 'disallowed movement_type in post_movements: %', v_type_text
        using errcode = '22023';
    end if;

    v_movement_type := v_type_text::app.movement_type;

    select
      si.base_unit
    into v_base_unit
    from
      app.stock_items si
    where
      si.id = v_item_id;

    if not found then
      raise exception 'unknown stock_item id: %', v_item_id
        using errcode = '22023';
    end if;

    if v_unit is null or v_unit = v_base_unit then
      v_factor := 1;
    else
      v_resolved_unit := app.resolve_unit_code(v_unit);

      if v_resolved_unit is null then
        raise exception 'unknown unit "%" for item %', v_unit, v_item_id
          using errcode = '22023';
      end if;

      v_factor := app.item_factor_at(v_item_id, v_resolved_unit, v_occurred_at);
    end if;

    v_qty := pg_catalog.round(v_raw_qty * v_factor, 6);

    if v_qty = 0 then
      raise exception 'movement quantity must not be zero'
        using errcode = '22023';
    end if;

    if v_movement_type = 'purchase' then
      if v_qty <= 0 then
        raise exception 'purchase quantity must be > 0'
          using errcode = '22023';
      end if;

      if v_raw_unit_cost is null or v_raw_unit_cost <= 0 then
        raise exception 'purchase unit_cost must be > 0'
          using errcode = '22023';
      end if;

      v_total_cost := pg_catalog.round(v_raw_qty * v_raw_unit_cost, 2);

      if v_total_cost <= 0 then
        raise exception 'purchase total_cost must be > 0'
          using errcode = '22023';
      end if;

      v_unit_cost := pg_catalog.round(v_total_cost / v_qty, 6);

      if v_unit_cost <= 0 then
        raise exception 'converted purchase unit_cost must be > 0'
          using errcode = '22023';
      end if;
    elsif v_movement_type = 'opening' then
      if v_qty <= 0 then
        raise exception 'opening quantity must be > 0'
          using errcode = '22023';
      end if;

      if v_raw_unit_cost is null or v_raw_unit_cost < 0 then
        raise exception 'opening unit_cost must be >= 0'
          using errcode = '22023';
      end if;

      v_total_cost := pg_catalog.round(v_raw_qty * v_raw_unit_cost, 2);
      v_unit_cost := pg_catalog.round(v_total_cost / v_qty, 6);
    elsif v_movement_type in ('sale', 'waste') then
      if v_qty <= 0 then
        raise exception '% quantity must be > 0', v_movement_type
          using errcode = '22023';
      end if;
    end if;

    v_n := v_n + 1;
    v_item_ids := v_item_ids || v_item_id;
    v_types := v_types || v_type_text;
    v_times := v_times || v_occurred_at;
    v_qtys := v_qtys || v_qty;
    v_unit_costs := pg_catalog.array_append(v_unit_costs, v_unit_cost);
    v_totals := pg_catalog.array_append(v_totals, v_total_cost);
    v_shifts := pg_catalog.array_append(v_shifts, v_shift_id);
    v_source_types := pg_catalog.array_append(v_source_types, v_source_type);
    v_source_ids := pg_catalog.array_append(v_source_ids, v_source_id);
    v_notes := pg_catalog.array_append(v_notes, v_note);
  end loop;

  for v_i in 1..v_n loop
    if not pg_catalog.isfinite(v_times[v_i]) then
      raise exception 'occurred_at must be a finite timestamp'
        using errcode = '22023';
    end if;
  end loop;

  perform app.assert_not_before_opening (v_item_ids, v_times, v_types);

  v_posting_token := app.open_accounting_posting('post_movements_with_batch', v_batch_id);

  -- A newest purchase that covers an open deficit still replays. The forward
  -- applicator would hide the checkpoint restore the cover has to walk.
  -- A line dated before the window takes the closed path, except an opening
  -- of an item that has no movements yet: that row is the floor, and the
  -- activation check requires it on its own day.
  if app.batch_is_forward (v_item_ids, v_times)
  and not exists (
    select
      1
    from
      pg_catalog.generate_subscripts(v_times, 1) as aged (idx)
    where
      v_times[aged.idx] < app.restatement_window_start (app.note_change_instant ())
      and (
        v_types[aged.idx] is distinct from 'opening'
        or exists (
          select
            1
          from
            app.stock_movements sm
          where
            sm.item_id = v_item_ids[aged.idx]
        )
      )
  )
  and not exists (
    select
      1
    from
      app.provisional_deficits open_deficit
    where
      open_deficit.item_id = any (v_item_ids)
      and open_deficit.qty_uncovered > 0
  ) then
    for v_i in 1..v_n loop
      if v_types[v_i] = 'purchase' then
        perform app.apply_inflow_movement (
          v_batch_id,
          v_item_ids[v_i],
          'purchase',
          v_times[v_i],
          v_qtys[v_i],
          v_unit_costs[v_i],
          v_shifts[v_i],
          v_source_types[v_i],
          v_source_ids[v_i],
          v_notes[v_i],
          v_totals[v_i]
        );
      elsif v_types[v_i] = 'opening' then
        perform app.apply_inflow_movement (
          v_batch_id,
          v_item_ids[v_i],
          'opening',
          v_times[v_i],
          v_qtys[v_i],
          v_unit_costs[v_i],
          v_shifts[v_i],
          v_source_types[v_i],
          v_source_ids[v_i],
          v_notes[v_i],
          v_totals[v_i]
        );
      elsif v_types[v_i] in ('sale', 'waste') then
        perform app.apply_outflow_movement (
          v_batch_id,
          v_item_ids[v_i],
          v_types[v_i]::app.movement_type,
          v_times[v_i],
          v_qtys[v_i],
          v_shifts[v_i],
          v_source_types[v_i],
          v_source_ids[v_i],
          v_notes[v_i]
        );
      elsif v_qtys[v_i] > 0 then
        perform app.apply_inflow_movement (
          v_batch_id,
          v_item_ids[v_i],
          'count_adjustment',
          v_times[v_i],
          v_qtys[v_i],
          null,
          v_shifts[v_i],
          v_source_types[v_i],
          v_source_ids[v_i],
          v_notes[v_i]
        );
      else
        perform app.apply_outflow_movement (
          v_batch_id,
          v_item_ids[v_i],
          'count_adjustment',
          v_times[v_i],
          -v_qtys[v_i],
          v_shifts[v_i],
          v_source_types[v_i],
          v_source_ids[v_i],
          v_notes[v_i]
        );
      end if;
    end loop;
  else
    v_pending := '[]'::jsonb;

    for v_i in 1..v_n loop
      if v_types[v_i] in ('sale', 'waste') then
        v_signed := -v_qtys[v_i];
      else
        v_signed := v_qtys[v_i];
      end if;

      v_pending := v_pending || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'line_key',
          v_i,
          'batch_id',
          v_batch_id,
          'item_id',
          v_item_ids[v_i],
          'movement_type',
          v_types[v_i],
          'occurred_at',
          v_times[v_i],
          'quantity',
          v_signed,
          'unit_cost',
          coalesce(v_unit_costs[v_i], 0),
          'total_cost',
          coalesce(v_totals[v_i], 0),
          'is_input_total',
          v_types[v_i] in ('purchase', 'opening'),
          'shift_id',
          v_shifts[v_i],
          'source_type',
          v_source_types[v_i],
          'source_id',
          v_source_ids[v_i],
          'note',
          v_notes[v_i]
        )
      );
    end loop;

    perform app.post_backdated_batch (v_batch_id, v_pending);
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return v_batch_id;
end;
$$;

revoke all on function app.post_movements_with_batch (jsonb, uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.post_movements_internal (p_movements jsonb) returns uuid language plpgsql security definer
set
  search_path = '' as $$
begin
  perform app.assert_ledger_write_allowed ();
  perform app.lock_owner_sync_shares ();
  return app.post_movements_with_batch(p_movements, pg_catalog.gen_random_uuid());
end;
$$;

create or replace function app.record_opening_stock (
  p_occurred_at timestamptz,
  p_lines jsonb,
  p_request_id uuid
) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_batch_id uuid;
  v_movements jsonb := '[]'::jsonb;
  v_elem jsonb;
  v_seen uuid[] := '{}'::uuid[];
  v_item_ids uuid[] := '{}'::uuid[];
  v_names text[] := '{}'::text[];
  v_qtys numeric[] := '{}'::numeric[];
  v_units text[] := '{}'::text[];
  v_costs numeric[] := '{}'::numeric[];
  v_factors numeric[] := '{}'::numeric[];
  v_base_units text[] := '{}'::text[];
  v_expected_bases text[] := '{}'::text[];
  v_expected_factors numeric[] := '{}'::numeric[];
  v_item_text text;
  v_item_id uuid;
  v_name text;
  v_base_unit text;
  v_qty_text text;
  v_qty numeric;
  v_cost_text text;
  v_unit_cost numeric;
  v_unit text;
  v_factor numeric;
  v_resolved_unit text;
  v_base_qty numeric;
  v_line_total numeric;
  v_count integer := 0;
  v_expected_base text;
  v_expected_factor_text text;
  v_expected_factor numeric;
  v_existing_id uuid;
  v_existing_at timestamptz;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_occurred_at is null then
    raise exception 'occurred_at is required'
      using errcode = '22023';
  end if;

  if not pg_catalog.isfinite(p_occurred_at) then
    raise exception 'occurred_at must be a finite timestamp'
      using errcode = '22023';
  end if;

  if p_lines is null or pg_catalog.jsonb_typeof(p_lines) <> 'array' then
    raise exception 'p_lines must be a jsonb array'
      using errcode = '22023';
  end if;

  for v_elem in
    select
      e.value
    from
      pg_catalog.jsonb_array_elements(p_lines) as e (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each opening line must be a jsonb object'
        using errcode = '22023';
    end if;

    v_item_text := nullif(pg_catalog.btrim(v_elem ->> 'item_id'), '');
    v_qty_text := nullif(pg_catalog.btrim(v_elem ->> 'quantity'), '');

    if v_item_text is null or v_qty_text is null then
      raise exception 'item_id and quantity are required'
        using errcode = '22023';
    end if;

    if v_item_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'item_id must be a uuid'
        using errcode = '22023';
    end if;

    v_item_id := v_item_text::uuid;

    if v_qty_text !~ '^\d+(\.\d+)?$' then
      raise exception 'quantity must be a finite number >= 0'
        using errcode = '22023';
    end if;

    v_qty := v_qty_text::numeric;

    if v_qty <> pg_catalog.round(v_qty, 6) then
      raise exception 'quantity must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    if v_qty < 0 or v_qty >= 100000000000000 then
      raise exception 'quantity must be a finite number >= 0'
        using errcode = '22023';
    end if;

    v_cost_text := nullif(pg_catalog.btrim(v_elem ->> 'unit_cost'), '');

    if v_qty = 0 and v_cost_text is null then
      continue;
    end if;

    if v_cost_text is null then
      raise exception 'unit_cost is required'
        using errcode = '22023';
    end if;

    if v_cost_text !~ '^\d+(\.\d+)?$' then
      raise exception 'opening unit_cost must be >= 0'
        using errcode = '22023';
    end if;

    v_unit_cost := v_cost_text::numeric;

    if v_unit_cost < 0 then
      raise exception 'opening unit_cost must be >= 0'
        using errcode = '22023';
    end if;

    -- numeric(20,6) would round a longer cost, and the retry would then look
    -- like a different payload. Refuse it before the line is stored.
    if v_unit_cost <> pg_catalog.round(v_unit_cost, 6) then
      raise exception 'unit_cost must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    if v_qty = 0 then
      continue;
    end if;

    v_unit := nullif(pg_catalog.btrim(v_elem ->> 'unit'), '');

    if v_unit is null then
      raise exception 'unit is required'
        using errcode = '22023';
    end if;

    v_expected_base := nullif(
      pg_catalog.btrim(v_elem ->> 'expected_base_unit'),
      ''
    );
    v_expected_factor_text := nullif(
      pg_catalog.btrim(v_elem ->> 'expected_factor'),
      ''
    );
    if v_expected_factor_text is null then
      v_expected_factor := null;
    elsif v_expected_factor_text !~ '^\d+(\.\d+)?$' then
      raise exception 'expected_factor is required'
        using errcode = '22023';
    else
      v_expected_factor := v_expected_factor_text::numeric;
    end if;

    v_item_ids := v_item_ids || v_item_id;
    v_qtys := v_qtys || v_qty;
    v_units := v_units || v_unit;
    v_costs := v_costs || v_unit_cost;
    v_expected_bases := pg_catalog.array_append(v_expected_bases, v_expected_base);
    v_expected_factors := pg_catalog.array_append(
      v_expected_factors,
      v_expected_factor
    );
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'at least one opening line is required'
      using errcode = '22023';
  end if;

  if p_request_id is null then
    raise exception 'request_id is required'
      using errcode = '22023';
  end if;

  -- Replay uses the normalized payload only: timestamptz, trimmed unit, uuid,
  -- and numerics that already fit the columns (quantity and unit_cost scale 6).
  -- No stock_items, conversion, or stock_movements read has happened, so a
  -- deleted unit still returns the saved batch. The advisory lock serializes
  -- this lookup. opening_stocks.request_id is unique as the final guard: a
  -- second insert fails and rolls this transaction back, so it cannot
  -- double-post. Quantity 0 lines were skipped above and are not compared.
  select
    o.id,
    o.occurred_at
  into
    v_existing_id,
    v_existing_at
  from
    app.opening_stocks o
  where
    o.request_id = p_request_id;

  if found then
    if v_existing_at is distinct from p_occurred_at
    or (
      select
        count(*)
      from
        app.opening_stock_lines ol
      where
        ol.opening_id = v_existing_id
    ) is distinct from v_count
    or exists (
      select
        1
      from
        app.opening_stock_lines ol
        join rows from (pg_catalog.unnest(v_item_ids), pg_catalog.unnest(v_qtys), pg_catalog.unnest(v_units), pg_catalog.unnest(v_costs)) with ordinality as u (item_id, quantity, unit, unit_cost, line_no) on u.line_no = ol.line_no
      where
        ol.opening_id = v_existing_id
        and (
          ol.item_id is distinct from u.item_id
          or ol.quantity is distinct from u.quantity
          or ol.unit is distinct from u.unit
          or ol.unit_cost is distinct from u.unit_cost
        )
    ) then
      raise exception 'request_id already used for a different opening'
        using errcode = '22023';
    end if;
    return v_existing_id;
  end if;

  for v_i in 1..v_count loop
    v_item_id := v_item_ids[v_i];
    v_qty := v_qtys[v_i];
    v_unit := v_units[v_i];
    v_unit_cost := v_costs[v_i];

    select
      si.name,
      si.base_unit
    into
      v_name,
      v_base_unit
    from
      app.stock_items si
    where
      si.id = v_item_id;

    if not found then
      raise exception 'unknown stock_item id: %', v_item_id
        using errcode = '22023';
    end if;

    if v_item_id = any (v_seen) then
      raise exception 'duplicate opening item: %', v_name
        using errcode = '22023';
    end if;

    v_seen := v_seen || v_item_id;
    v_names := v_names || v_name;

    -- A reviewed base unit that no longer matches is refused before the unit
    -- name is resolved, so a stale unit name is not reported as unknown.
    if v_expected_bases[v_i] is not null
    and v_expected_bases[v_i] is distinct from v_base_unit then
      raise exception 'conversion changed'
        using errcode = '40001';
    end if;

    if v_unit = v_base_unit then
      v_factor := 1;
    else
      v_resolved_unit := app.resolve_unit_code(v_unit);

      if v_resolved_unit is null then
        raise exception 'unknown unit "%" for item %', v_unit, v_name
          using errcode = '22023';
      end if;

      v_factor := app.item_factor_at(v_item_id, v_resolved_unit, p_occurred_at);
    end if;

    v_base_qty := pg_catalog.round(v_qty * v_factor, 6);

    if v_base_qty <= 0 or v_base_qty >= 100000000000000 then
      raise exception 'opening base quantity must be > 0'
        using errcode = '22023';
    end if;

    begin
      v_line_total := pg_catalog.round(v_qty * v_unit_cost, 2);
    exception
      when numeric_value_out_of_range then
        raise exception 'opening total_cost is out of range'
          using errcode = '22023';
    end;

    if v_line_total >= 1000000000000 then
      raise exception 'opening total_cost is out of range'
        using errcode = '22023';
    end if;

    v_factors := v_factors || v_factor;
    v_base_units := v_base_units || v_base_unit;
  end loop;

  for v_i in 1..v_count loop
    -- Still holding the posting advisory lock, so no concurrent post can
    -- insert a movement for this item until we commit or roll back.
    if exists (
      select
        1
      from
        app.stock_movements sm
      where
        sm.item_id = v_item_ids[v_i]
    ) then
      raise exception 'item already has movements: %', v_names[v_i]
        using errcode = '22023';
    end if;

    if v_expected_bases[v_i] is null or v_expected_factors[v_i] is null then
      raise exception 'expected_base_unit is required'
        using errcode = '22023';
    end if;

    if v_expected_bases[v_i] is distinct from v_base_units[v_i]
    or v_expected_factors[v_i] is distinct from v_factors[v_i] then
      raise exception 'conversion changed'
        using errcode = '40001';
    end if;

    v_movements := v_movements || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'item_id',
        v_item_ids[v_i],
        'movement_type',
        'opening',
        'occurred_at',
        p_occurred_at,
        'quantity',
        v_qtys[v_i],
        'unit',
        v_units[v_i],
        'unit_cost',
        v_costs[v_i],
        'source_type',
        'opening'
      )
    );
  end loop;

  v_batch_id := pg_catalog.gen_random_uuid();
  v_posting_token := app.open_accounting_posting('record_opening_stock', v_batch_id, 'opening', v_batch_id::text);

  perform app.post_movements_with_batch(v_movements, v_batch_id);

  insert into
    app.opening_stocks (id, request_id, occurred_at, created_by)
  values
    (v_batch_id, p_request_id, p_occurred_at, auth.uid ());

  for v_i in 1..v_count loop
    insert into
      app.opening_stock_lines (opening_id, line_no, item_id, quantity, unit, unit_cost)
    values
      (
        v_batch_id,
        v_i,
        v_item_ids[v_i],
        v_qtys[v_i],
        v_units[v_i],
        v_costs[v_i]
      );
  end loop;

  perform app.finish_accounting_posting(v_posting_token);
  return v_batch_id;
end;
$$;

create or replace function app.post_sort (
  p_mixed_item uuid,
  p_occurred_at timestamptz,
  p_qty_taken numeric,
  p_sizes jsonb,
  p_shift_id text default null
) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_batch_id uuid;
  v_mixed_kind text;
  v_mixed_unit text;
  v_mixed_bal app.item_balances;
  v_qty_taken numeric(20, 6);
  v_sum_sizes numeric(20, 6) := 0;
  v_loss_qty numeric(20, 6);
  v_value_taken numeric(14, 2);
  v_loss_value numeric(14, 2);
  v_sort_out_value numeric(14, 2);
  v_remaining_value numeric(14, 2);
  v_remaining_qty numeric(20, 6);
  v_size_value numeric(14, 2);
  v_size_unit_cost numeric(20, 6);
  v_num_sizes int;
  v_elem jsonb;
  v_ord bigint;
  v_size_id uuid;
  v_raw_size_qty numeric;
  v_size_qty numeric(20, 6);
  v_size_kind text;
  v_size_parent uuid;
  v_size_unit text;
  v_check_items uuid[] := '{}'::uuid[];
  v_check_times timestamptz[] := '{}'::timestamptz[];
  v_check_types text[] := '{}'::text[];
  v_pending jsonb := '[]'::jsonb;
  v_key integer := 0;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_mixed_item is null or p_occurred_at is null or p_qty_taken is null then
    raise exception 'p_mixed_item, p_occurred_at, and p_qty_taken are required'
      using errcode = '22023';
  end if;

  if p_qty_taken in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) then
    raise exception 'p_qty_taken must be a finite number'
      using errcode = '22023';
  end if;

  v_qty_taken := pg_catalog.round(p_qty_taken, 6);

  if v_qty_taken <= 0 then
    raise exception 'p_qty_taken must be > 0'
      using errcode = '22023';
  end if;

  select
    si.kind,
    si.base_unit
  into
    v_mixed_kind,
    v_mixed_unit
  from
    app.stock_items si
  where
    si.id = p_mixed_item;

  if not found or v_mixed_kind <> 'fish_mixed' or v_mixed_unit <> 'kg' then
    raise exception 'p_mixed_item must be a fish_mixed item in kg'
      using errcode = '22023';
  end if;

  if p_sizes is null
  or pg_catalog.jsonb_typeof(p_sizes) <> 'array'
  or pg_catalog.jsonb_array_length(p_sizes) = 0 then
    raise exception 'p_sizes must be a non-empty jsonb array'
      using errcode = '22023';
  end if;

  v_num_sizes := pg_catalog.jsonb_array_length(p_sizes);
  v_check_items := array[p_mixed_item];
  v_check_times := array[p_occurred_at];
  v_check_types := array['sort_out'::text];

  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(p_sizes) as elem (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each size element must be a jsonb object'
        using errcode = '22023';
    end if;

    v_size_id := (v_elem ->> 'item_id')::uuid;
    v_raw_size_qty := (v_elem ->> 'quantity')::numeric;

    if v_size_id is null or v_raw_size_qty is null then
      raise exception 'each size entry requires item_id and quantity > 0'
        using errcode = '22023';
    end if;

    if v_raw_size_qty in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) then
      raise exception 'size quantity must be a finite number'
        using errcode = '22023';
    end if;

    v_size_qty := pg_catalog.round(v_raw_size_qty, 6);

    if v_size_qty <= 0 then
      raise exception 'each size entry requires item_id and quantity > 0'
        using errcode = '22023';
    end if;

    select
      si.kind,
      si.parent_item_id,
      si.base_unit
    into
      v_size_kind,
      v_size_parent,
      v_size_unit
    from
      app.stock_items si
    where
      si.id = v_size_id;

    if not found
    or v_size_kind <> 'fish_size'
    or v_size_parent is distinct from p_mixed_item
    or v_size_unit <> 'kg' then
      raise exception 'size item % is not a valid fish_size child of mixed item %',
        v_size_id,
        p_mixed_item
        using errcode = '22023';
    end if;

    v_sum_sizes := v_sum_sizes + v_size_qty;
    v_check_items := v_check_items || v_size_id;
    v_check_times := v_check_times || p_occurred_at;
    -- text[] || unknown prefers the array||array cast and rejects a bare literal.
    v_check_types := pg_catalog.array_append(v_check_types, 'sort_in');
  end loop;

  if v_sum_sizes > v_qty_taken then
    raise exception 'sum of sorted sizes (%) exceeds p_qty_taken (%)',
      v_sum_sizes,
      v_qty_taken
      using errcode = '22023';
  end if;

  v_loss_qty := v_qty_taken - v_sum_sizes;

  if not pg_catalog.isfinite(p_occurred_at) then
    raise exception 'occurred_at must be a finite timestamp'
      using errcode = '22023';
  end if;

  perform app.assert_not_before_opening (v_check_items, v_check_times, v_check_types);

  v_batch_id := pg_catalog.gen_random_uuid();

  v_posting_token := app.open_accounting_posting('post_sort', v_batch_id);

  if app.batch_is_forward (v_check_items, v_check_times)
  and p_occurred_at >= app.restatement_window_start (app.note_change_instant ()) then
    v_mixed_bal := app.lock_and_validate_item_balance (p_mixed_item, p_occurred_at);

    if v_mixed_bal.has_uncovered_deficit
    or v_mixed_bal.on_hand_qty <= 0
    or v_qty_taken > v_mixed_bal.on_hand_qty then
      raise exception 'not enough stock to sort: on_hand_qty %, requested %',
        v_mixed_bal.on_hand_qty,
        v_qty_taken
        using errcode = '22023';
    end if;

    if v_qty_taken = v_mixed_bal.on_hand_qty then
      v_value_taken := v_mixed_bal.on_hand_value;
    else
      v_value_taken := pg_catalog.round(
        v_mixed_bal.on_hand_value * v_qty_taken / v_mixed_bal.on_hand_qty,
        2
      );
    end if;

    v_remaining_value := v_value_taken;
    v_remaining_qty := v_qty_taken;

    if v_loss_qty > 0 then
      v_loss_value := pg_catalog.round(
        v_remaining_value * v_loss_qty / v_remaining_qty,
        2
      );

      if v_loss_value < 0 then
        v_loss_value := 0;
      elsif v_loss_value > v_remaining_value then
        v_loss_value := v_remaining_value;
      end if;

      v_remaining_value := v_remaining_value - v_loss_value;
      v_remaining_qty := v_remaining_qty - v_loss_qty;
    else
      v_loss_value := 0;
    end if;

    v_sort_out_value := v_remaining_value;

    perform app.apply_outflow_movement (
      v_batch_id,
      p_mixed_item,
      'sort_out',
      p_occurred_at,
      v_sum_sizes,
      p_shift_id,
      'sort',
      v_batch_id::text,
      null,
      -v_sort_out_value
    );

    if v_loss_qty > 0 then
      perform app.apply_outflow_movement (
        v_batch_id,
        p_mixed_item,
        'sort_loss',
        p_occurred_at,
        v_loss_qty,
        p_shift_id,
        'sort',
        v_batch_id::text,
        null,
        -v_loss_value
      );
    end if;

    for v_elem, v_ord in
      select
        elem.value,
        elem.ord
      from
        pg_catalog.jsonb_array_elements(p_sizes) with ordinality as elem (value, ord)
    loop
      v_size_id := (v_elem ->> 'item_id')::uuid;
      v_size_qty := pg_catalog.round((v_elem ->> 'quantity')::numeric, 6);

      if v_ord = v_num_sizes then
        v_size_value := v_remaining_value;
      else
        v_size_value := pg_catalog.round(
          v_remaining_value * v_size_qty / v_remaining_qty,
          2
        );

        if v_size_value < 0 then
          v_size_value := 0;
        elsif v_size_value > v_remaining_value then
          v_size_value := v_remaining_value;
        end if;
      end if;

      v_remaining_value := v_remaining_value - v_size_value;
      v_remaining_qty := v_remaining_qty - v_size_qty;
      v_size_unit_cost := pg_catalog.round(v_size_value / v_size_qty, 6);

      perform app.apply_inflow_movement (
        v_batch_id,
        v_size_id,
        'sort_in',
        p_occurred_at,
        v_size_qty,
        v_size_unit_cost,
        p_shift_id,
        'sort',
        v_batch_id::text,
        null,
        v_size_value
      );
    end loop;
  else
    v_key := v_key + 1;
    v_pending := v_pending || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'line_key',
        v_key,
        'batch_id',
        v_batch_id,
        'item_id',
        p_mixed_item,
        'movement_type',
        'sort_out',
        'occurred_at',
        p_occurred_at,
        'quantity',
        -v_sum_sizes,
        'unit_cost',
        0,
        'total_cost',
        0,
        'is_input_total',
        false,
        'shift_id',
        p_shift_id,
        'source_type',
        'sort',
        'source_id',
        v_batch_id::text,
        'note',
        null
      )
    );

    if v_loss_qty > 0 then
      v_key := v_key + 1;
      v_pending := v_pending || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'line_key',
          v_key,
          'batch_id',
          v_batch_id,
          'item_id',
          p_mixed_item,
          'movement_type',
          'sort_loss',
          'occurred_at',
          p_occurred_at,
          'quantity',
          -v_loss_qty,
          'unit_cost',
          0,
          'total_cost',
          0,
          'is_input_total',
          false,
          'shift_id',
          p_shift_id,
          'source_type',
          'sort',
          'source_id',
          v_batch_id::text,
          'note',
          null
        )
      );
    end if;

    for v_elem in
      select
        elem.value
      from
        pg_catalog.jsonb_array_elements(p_sizes) as elem (value)
    loop
      v_key := v_key + 1;
      v_size_id := (v_elem ->> 'item_id')::uuid;
      v_size_qty := pg_catalog.round((v_elem ->> 'quantity')::numeric, 6);
      v_pending := v_pending || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'line_key',
          v_key,
          'batch_id',
          v_batch_id,
          'item_id',
          v_size_id,
          'movement_type',
          'sort_in',
          'occurred_at',
          p_occurred_at,
          'quantity',
          v_size_qty,
          'unit_cost',
          0,
          'total_cost',
          0,
          'is_input_total',
          false,
          'shift_id',
          p_shift_id,
          'source_type',
          'sort',
          'source_id',
          v_batch_id::text,
          'note',
          null
        )
      );
    end loop;

    perform app.post_backdated_batch (v_batch_id, v_pending);
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return v_batch_id;
end;
$$;

create or replace function app.record_sort (p_sort jsonb) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_request_text text;
  v_request_id uuid;
  v_mixed_text text;
  v_mixed_id uuid;
  v_at_text text;
  v_occurred_at timestamptz;
  v_qty_text text;
  v_raw numeric;
  v_whole text;
  v_qty_taken numeric(20, 6);
  v_note text;
  v_elem jsonb;
  v_item_text text;
  v_size_id uuid;
  v_line_qty_text text;
  v_line_raw numeric;
  v_line_whole text;
  v_line_qty numeric(20, 6);
  v_seen uuid[] := '{}'::uuid[];
  v_size_ids uuid[] := '{}'::uuid[];
  v_qtys numeric(20, 6) [] := '{}'::numeric(20, 6) [];
  v_n integer := 0;
  v_existing_id uuid;
  v_existing_mixed uuid;
  v_existing_at timestamptz;
  v_existing_qty numeric(20, 6);
  v_existing_note text;
  v_sizes jsonb;
  v_batch_id uuid;
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_sort is null or pg_catalog.jsonb_typeof(p_sort) <> 'object' then
    raise exception 'p_sort must be a jsonb object'
      using errcode = '22023';
  end if;

  if p_sort ? 'note'
  and pg_catalog.jsonb_typeof(p_sort -> 'note') not in ('string', 'null') then
    raise exception 'note must be text'
      using errcode = '22023';
  end if;

  v_request_text := nullif(pg_catalog.btrim(p_sort ->> 'request_id'), '');

  if v_request_text is null
  or v_request_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'request_id is required'
      using errcode = '22023';
  end if;

  v_request_id := v_request_text::uuid;
  v_mixed_text := nullif(pg_catalog.btrim(p_sort ->> 'mixed_item_id'), '');

  if v_mixed_text is null then
    raise exception 'mixed_item_id is required'
      using errcode = '22023';
  end if;

  if v_mixed_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'mixed_item_id must be a uuid'
      using errcode = '22023';
  end if;

  v_mixed_id := v_mixed_text::uuid;
  v_at_text := nullif(pg_catalog.btrim(p_sort ->> 'occurred_at'), '');

  if v_at_text is null then
    raise exception 'occurred_at is required'
      using errcode = '22023';
  end if;

  begin
    v_occurred_at := v_at_text::timestamptz;
  exception
    when invalid_datetime_format or datetime_field_overflow then
      raise exception 'occurred_at must be a finite timestamp'
        using errcode = '22023';
  end;

  if v_occurred_at is null or not pg_catalog.isfinite(v_occurred_at) then
    raise exception 'occurred_at must be a finite timestamp'
      using errcode = '22023';
  end if;

  v_qty_text := nullif(pg_catalog.btrim(p_sort ->> 'qty_taken'), '');

  if v_qty_text is null or v_qty_text !~ '^\d+(\.\d+)?$' then
    raise exception 'qty_taken must be a finite number > 0'
      using errcode = '22023';
  end if;

  if v_qty_text ~ '\.\d{7,}' then
    raise exception 'qty_taken must have at most 6 decimal places'
      using errcode = '22023';
  end if;

  v_whole := pg_catalog.ltrim(pg_catalog.split_part(v_qty_text, '.', 1), '0');

  if v_whole = '' then
    v_whole := '0';
  end if;

  if pg_catalog.char_length(v_whole) > 14 then
    raise exception 'qty_taken is out of range'
      using errcode = '22023';
  end if;

  begin
    v_raw := v_qty_text::numeric;
  exception
    when invalid_text_representation or numeric_value_out_of_range then
      raise exception 'qty_taken must be a finite number > 0'
        using errcode = '22023';
  end;

  if v_raw <> pg_catalog.round(v_raw, 6) then
    raise exception 'qty_taken must have at most 6 decimal places'
      using errcode = '22023';
  end if;

  if v_raw <= 0 or v_raw >= 100000000000000 then
    raise exception 'qty_taken must be a finite number > 0'
      using errcode = '22023';
  end if;

  v_qty_taken := v_raw;
  v_note := nullif(pg_catalog.btrim(p_sort ->> 'note'), '');

  if v_note is not null and pg_catalog.char_length(v_note) > 500 then
    raise exception 'note must be at most 500 characters'
      using errcode = '22023';
  end if;

  perform app.assert_no_phone_text (v_note);

  if pg_catalog.jsonb_typeof(p_sort -> 'lines') is distinct from 'array'
  or pg_catalog.jsonb_array_length(p_sort -> 'lines') < 1
  or pg_catalog.jsonb_array_length(p_sort -> 'lines') > 20 then
    raise exception 'lines must be a jsonb array of 1 to 20 size lines'
      using errcode = '22023';
  end if;

  for v_elem in
    select
      e.value
    from
      pg_catalog.jsonb_array_elements(p_sort -> 'lines') as e (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each size line must be a jsonb object'
        using errcode = '22023';
    end if;

    v_item_text := nullif(pg_catalog.btrim(v_elem ->> 'item_id'), '');
    v_line_qty_text := nullif(pg_catalog.btrim(v_elem ->> 'quantity'), '');

    if v_item_text is null or v_line_qty_text is null then
      raise exception 'item_id and quantity are required'
        using errcode = '22023';
    end if;

    if v_item_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'item_id must be a uuid'
        using errcode = '22023';
    end if;

    v_size_id := v_item_text::uuid;

    if v_size_id = any (v_seen) then
      raise exception 'duplicate size item'
        using errcode = '22023';
    end if;

    if v_line_qty_text !~ '^\d+(\.\d+)?$' then
      raise exception 'quantity must be a finite number > 0'
        using errcode = '22023';
    end if;

    if v_line_qty_text ~ '\.\d{7,}' then
      raise exception 'quantity must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    v_line_whole := pg_catalog.ltrim(
      pg_catalog.split_part(v_line_qty_text, '.', 1),
      '0'
    );

    if v_line_whole = '' then
      v_line_whole := '0';
    end if;

    if pg_catalog.char_length(v_line_whole) > 14 then
      raise exception 'quantity is out of range'
        using errcode = '22023';
    end if;

    begin
      v_line_raw := v_line_qty_text::numeric;
    exception
      when invalid_text_representation or numeric_value_out_of_range then
        raise exception 'quantity must be a finite number > 0'
          using errcode = '22023';
    end;

    if v_line_raw <> pg_catalog.round(v_line_raw, 6) then
      raise exception 'quantity must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    if v_line_raw <= 0 or v_line_raw >= 100000000000000 then
      raise exception 'quantity must be a finite number > 0'
        using errcode = '22023';
    end if;

    v_line_qty := v_line_raw;
    v_seen := v_seen || v_size_id;
    v_size_ids := v_size_ids || v_size_id;
    v_qtys := v_qtys || v_line_qty;
    v_n := v_n + 1;
  end loop;

  -- Replay compares the normalized payload only. The catalog is not read
  -- here, so a later rename still returns the saved batch. The advisory lock
  -- serializes this lookup with every other ledger write.
  select
    batch.id,
    batch.mixed_item_id,
    batch.occurred_at,
    batch.qty_taken,
    batch.note
  into
    v_existing_id,
    v_existing_mixed,
    v_existing_at,
    v_existing_qty,
    v_existing_note
  from
    app.sort_batches batch
  where
    batch.request_id = v_request_id;

  if found then
    if v_existing_mixed is distinct from v_mixed_id
    or v_existing_at is distinct from v_occurred_at
    or v_existing_qty is distinct from v_qty_taken
    or v_existing_note is distinct from v_note
    or (
      select
        count(*)
      from
        app.sort_batch_lines line
      where
        line.batch_id = v_existing_id
    ) is distinct from v_n::bigint
    or exists (
      select
        1
      from
        app.sort_batch_lines line
        join rows from (
          pg_catalog.unnest(v_size_ids),
          pg_catalog.unnest(v_qtys)
        ) with ordinality as u (size_item_id, quantity, line_no) on u.line_no = line.line_no
      where
        line.batch_id = v_existing_id
        and (
          line.size_item_id is distinct from u.size_item_id
          or line.quantity is distinct from u.quantity
        )
    ) then
      raise exception 'request_id already used for a different sort'
        using errcode = '22023';
    end if;

    return v_existing_id;
  end if;

  select
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_id',
          u.size_item_id,
          'quantity',
          u.quantity
        )
        order by
          u.line_no
      ),
      '[]'::jsonb
    )
  into v_sizes
  from
    rows from (
      pg_catalog.unnest(v_size_ids),
      pg_catalog.unnest(v_qtys)
    ) with ordinality as u (size_item_id, quantity, line_no);

  v_posting_token := app.open_accounting_posting('record_sort', v_request_id);

  begin
    v_batch_id := app.post_sort (
      v_mixed_id,
      v_occurred_at,
      v_qty_taken,
      v_sizes,
      null::text
    );
  exception
    when sqlstate '22023' then
      if pg_catalog.strpos(sqlerrm, 'not enough stock to sort:') = 1 then
        raise exception 'not enough stock to sort'
          using errcode = '22023';
      elsif pg_catalog.strpos(sqlerrm, 'sum of sorted sizes (') = 1
      and pg_catalog.strpos(sqlerrm, 'exceeds p_qty_taken (') > 0 then
        raise exception 'sum of sizes exceeds quantity taken'
          using errcode = '22023';
      elsif pg_catalog.strpos(sqlerrm, 'size item ') = 1
      and pg_catalog.strpos(
        sqlerrm,
        'is not a valid fish_size child of mixed item '
      ) > 0 then
        raise exception 'size item is not a child of the mixed item'
          using errcode = '22023';
      elsif sqlerrm = 'p_mixed_item must be a fish_mixed item in kg' then
        raise exception 'mixed item must be a fish_mixed item in kg'
          using errcode = '22023';
      else
        raise;
      end if;
    when sqlstate 'P0001' then
      if sqlerrm = 'back-dated movement not supported yet' then
        raise exception 'back-dated movement not supported yet'
          using errcode = 'P0001';
      end if;

      raise;
  end;

  insert into
    app.sort_batches (
      id,
      request_id,
      mixed_item_id,
      occurred_at,
      qty_taken,
      note,
      created_by
    )
  values
    (
      v_batch_id,
      v_request_id,
      v_mixed_id,
      v_occurred_at,
      v_qty_taken,
      v_note,
      auth.uid ()
    );

  for v_i in 1..v_n loop
    insert into
      app.sort_batch_lines (batch_id, line_no, size_item_id, quantity)
    values
      (v_batch_id, v_i, v_size_ids[v_i], v_qtys[v_i]);
  end loop;

  perform app.finish_accounting_posting(v_posting_token);
  return v_batch_id;
end;
$$;

create function app.economic_on_hand_as_of (p_item_id uuid, p_at timestamptz) returns numeric language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_anchor_at timestamptz;
  v_qty numeric(20, 6);
  v_moved numeric(20, 6);
begin
  select
    anchor.actual_qty,
    anchor.counted_at
  into
    v_qty,
    v_anchor_at
  from
    app.stock_count_anchors anchor
  where
    anchor.item_id = p_item_id
    and anchor.economic
    and anchor.counted_at <= p_at
  order by
    anchor.counted_at desc,
    anchor.count_id desc,
    anchor.line_no desc
  limit
    1;

  v_qty := coalesce(v_qty, 0);

  select
    coalesce(sum(sm.quantity), 0)
  into v_moved
  from
    app.stock_movements sm
  where
    sm.item_id = p_item_id
    and sm.occurred_at <= p_at
    and (
      v_anchor_at is null
      or sm.occurred_at > v_anchor_at
    )
    and sm.movement_type <> 'cost_adjustment'::app.movement_type
    and sm.reverses_movement_id is null
    and sm.movement_type not in (
      'sale_reversal'::app.movement_type,
      'waste_reversal'::app.movement_type
    )
    and not exists (
      select
        1
      from
        app.stock_movements rev
      where
        rev.reverses_movement_id = sm.id
    )
    and not exists (
      select
        1
      from
        app.stock_count_lines linked
      where
        linked.movement_id = sm.id
    )
    and not exists (
      select
        1
      from
        app.stock_count_postings posting
      where
        posting.movement_id = sm.id
    );

  return v_qty + coalesce(v_moved, 0);
end;
$$;

comment on function app.economic_on_hand_as_of (uuid, timestamptz) is 'Book quantity at p_at from economic anchors and the movement stream. Coverage-only observations are ignored. Count-linked movements are skipped because the matching economic anchor already reset on-hand.';

revoke all on function app.economic_on_hand_as_of (uuid, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.record_count (p_count jsonb) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_posting_token uuid;
  v_request_text text;
  v_request_id uuid;
  v_frequency text;
  v_at_text text;
  v_counted_at timestamptz;
  v_note text;
  v_elem jsonb;
  v_item_text text;
  v_item_id uuid;
  v_qty_text text;
  v_raw numeric;
  v_whole text;
  v_qty numeric(20, 6);
  v_seen uuid[] := '{}'::uuid[];
  v_item_ids uuid[] := '{}'::uuid[];
  v_counted numeric(20, 6) [] := '{}'::numeric(20, 6) [];
  v_counted_text text[] := '{}'::text[];
  v_expected_units text[] := '{}'::text[];
  v_unit_text text;
  v_base_unit text;
  v_n integer := 0;
  v_existing_id uuid;
  v_existing_frequency text;
  v_existing_at timestamptz;
  v_existing_note text;
  v_lines jsonb;
  v_payload jsonb;
  v_stored_payload jsonb;
  v_prepared timestamptz;
  v_sync_id bigint;
  v_sync_started timestamptz;
  v_sync_finished timestamptz;
  v_cov_applied boolean;
  v_cov_kind text;
  v_cov_from timestamptz;
  v_cov_shifts text[];
  v_cov_presented text[];
  v_cov_legacy boolean;
  v_close_recorded timestamptz;
  v_has_prior_shift boolean := false;
  v_active boolean;
  v_item_frequency text;
  v_bal app.item_balances;
  v_expected numeric(20, 6) [] := '{}'::numeric(20, 6) [];
  v_deltas numeric(20, 6) [] := '{}'::numeric(20, 6) [];
  v_movements jsonb := '[]'::jsonb;
  v_count_id uuid;
  v_movement_id bigint;
  v_delta_qty numeric(20, 6);
  v_delta_value numeric(14, 2);
  v_closed boolean;
  v_unit numeric(20, 6);
  v_hist numeric(20, 6);
  v_posted uuid[] := '{}'::uuid[];
begin
  perform app.assert_ledger_write_allowed ();

  perform app.lock_owner_sync_shares ();

  if p_count is null or pg_catalog.jsonb_typeof(p_count) <> 'object' then
    raise exception 'p_count must be a jsonb object'
      using errcode = '22023';
  end if;

  if p_count ? 'note'
  and pg_catalog.jsonb_typeof(p_count -> 'note') not in ('string', 'null') then
    raise exception 'note must be text'
      using errcode = '22023';
  end if;

  v_request_text := nullif(pg_catalog.btrim(p_count ->> 'request_id'), '');

  if v_request_text is null
  or v_request_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'request_id is required'
      using errcode = '22023';
  end if;

  v_request_id := v_request_text::uuid;

  if pg_catalog.jsonb_typeof(p_count -> 'frequency') is distinct from 'string' then
    raise exception 'frequency must be daily or weekly'
      using errcode = '22023';
  end if;

  v_frequency := pg_catalog.btrim(p_count ->> 'frequency');

  if v_frequency not in ('daily', 'weekly') then
    raise exception 'frequency must be daily or weekly'
      using errcode = '22023';
  end if;

  v_at_text := nullif(pg_catalog.btrim(p_count ->> 'counted_at'), '');

  if v_at_text is null then
    raise exception 'counted_at is required'
      using errcode = '22023';
  end if;

  begin
    v_counted_at := v_at_text::timestamptz;
  exception
    when invalid_datetime_format or datetime_field_overflow then
      raise exception 'counted_at must be a finite timestamp'
        using errcode = '22023';
  end;

  if v_counted_at is null or not pg_catalog.isfinite(v_counted_at) then
    raise exception 'counted_at must be a finite timestamp'
      using errcode = '22023';
  end if;

  v_note := nullif(pg_catalog.btrim(p_count ->> 'note'), '');

  if v_note is not null and pg_catalog.char_length(v_note) > 500 then
    raise exception 'note must be at most 500 characters'
      using errcode = '22023';
  end if;

  perform app.assert_no_phone_text (v_note);

  if pg_catalog.jsonb_typeof(p_count -> 'lines') is distinct from 'array'
  or pg_catalog.jsonb_array_length(p_count -> 'lines') < 1
  or pg_catalog.jsonb_array_length(p_count -> 'lines') > 200 then
    raise exception 'lines must be a jsonb array of 1 to 200 lines'
      using errcode = '22023';
  end if;

  for v_elem in
    select
      e.value
    from
      pg_catalog.jsonb_array_elements(p_count -> 'lines') as e (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each count line must be a jsonb object'
        using errcode = '22023';
    end if;

    v_item_text := nullif(pg_catalog.btrim(v_elem ->> 'item_id'), '');
    v_qty_text := nullif(pg_catalog.btrim(v_elem ->> 'counted_qty'), '');

    if v_item_text is null or v_qty_text is null then
      raise exception 'item_id and counted_qty are required'
        using errcode = '22023';
    end if;

    if v_item_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'item_id must be a uuid'
        using errcode = '22023';
    end if;

    v_item_id := v_item_text::uuid;

    if v_item_id = any (v_seen) then
      raise exception 'duplicate item'
        using errcode = '22023';
    end if;

    if v_qty_text !~ '^\d+(\.\d+)?$' then
      raise exception 'counted_qty must be a finite number >= 0'
        using errcode = '22023';
    end if;

    if v_qty_text ~ '\.\d{7,}' then
      raise exception 'counted_qty must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    v_whole := pg_catalog.ltrim(pg_catalog.split_part(v_qty_text, '.', 1), '0');

    if v_whole = '' then
      v_whole := '0';
    end if;

    if pg_catalog.char_length(v_whole) > 14 then
      raise exception 'counted_qty is out of range'
        using errcode = '22023';
    end if;

    begin
      v_raw := v_qty_text::numeric;
    exception
      when invalid_text_representation or numeric_value_out_of_range then
        raise exception 'counted_qty must be a finite number >= 0'
          using errcode = '22023';
    end;

    if v_raw <> pg_catalog.round(v_raw, 6) then
      raise exception 'counted_qty must have at most 6 decimal places'
        using errcode = '22023';
    end if;

    if v_raw >= 100000000000000 then
      raise exception 'counted_qty is out of range'
        using errcode = '22023';
    end if;

    v_qty := v_raw;
    v_unit_text := nullif(pg_catalog.btrim(v_elem ->> 'expected_base_unit'), '');

    if v_unit_text is null then
      raise exception 'expected_base_unit is required'
        using errcode = '22023';
    end if;

    v_seen := v_seen || v_item_id;
    v_item_ids := v_item_ids || v_item_id;
    v_counted := v_counted || v_qty;
    -- Exact decimal text. A JSON number would lose digits in JavaScript.
    v_counted_text := v_counted_text || v_qty::text;
    v_expected_units := v_expected_units || v_unit_text;
    v_n := v_n + 1;
  end loop;

  select
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'item_id',
        u.item_id,
        'counted_qty',
        u.counted_text,
        'expected_base_unit',
        u.expected_base_unit
      )
      order by
        u.line_no
    )
  into v_lines
  from
    rows from (
      pg_catalog.unnest(v_item_ids),
      pg_catalog.unnest(v_counted_text),
      pg_catalog.unnest(v_expected_units)
    ) with ordinality as u (item_id, counted_text, expected_base_unit, line_no);

  -- Built once from the normalized fields. counted_qty is numeric(20, 6)
  -- text and expected_base_unit is trimmed text, so the prepare replay and
  -- the posted replay compare one form. Key order stays stable, and a caller
  -- clock is not part of it.
  v_payload := pg_catalog.jsonb_build_object(
    'request_id',
    v_request_id,
    'frequency',
    v_frequency,
    'counted_at',
    v_counted_at,
    'note',
    v_note,
    'lines',
    v_lines
  );

  -- Replay compares the normalized payload only. No catalog, shift, sync,
  -- or balance read has happened yet. A posted replay returns before the
  -- watermark update.
  select
    counted.id,
    counted.frequency,
    counted.counted_at,
    counted.note
  into
    v_existing_id,
    v_existing_frequency,
    v_existing_at,
    v_existing_note
  from
    app.stock_counts counted
  where
    counted.request_id = v_request_id;

  if found then
    if v_existing_frequency is distinct from v_frequency
    or v_existing_at is distinct from v_counted_at
    or v_existing_note is distinct from v_note
    or (
      select
        count(*)
      from
        app.stock_count_lines line
      where
        line.count_id = v_existing_id
    ) is distinct from v_n::bigint
    or exists (
      select
        1
      from
        rows from (
          pg_catalog.unnest(v_item_ids),
          pg_catalog.unnest(v_counted_text),
          pg_catalog.unnest(v_expected_units)
        ) with ordinality as u (item_id, counted_text, expected_base_unit, line_no)
        join app.stock_count_lines line on line.count_id = v_existing_id
        and line.line_no = u.line_no
      where
        line.item_id is distinct from u.item_id
        or line.counted_qty::text is distinct from u.counted_text
        or line.expected_base_unit is distinct from u.expected_base_unit
    ) then
      raise exception 'request_id already used for a different count'
        using errcode = '22023';
    end if;

    return pg_catalog.jsonb_build_object(
      'status',
      'posted',
      'count_id',
      v_existing_id
    );
  end if;

  -- The coverage read and the shift guards must see one mirror state. POS
  -- ingest does not take the posting lock, so under read committed a close
  -- committed between those statements could pass the guards without its
  -- stamp in the coverage check. SHARE mode blocks shift inserts and updates
  -- until this transaction ends and waits for any in-flight ingest to commit
  -- first. Ingest never waits on the posting lock, so no lock cycle exists.
  lock table app.pos_shifts in share mode;

  select
    request.payload,
    request.prepared_at
  into
    v_stored_payload,
    v_prepared
  from
    app.stock_count_requests request
  where
    request.request_id = v_request_id;

  if not found then
    if exists (
      select
        1
      from
        app.pos_shifts shift
      where
        shift.closed_at is not null
        and shift.opened_at <= v_counted_at
        and v_counted_at < shift.closed_at
    ) then
      raise exception 'count time is inside a shift'
        using errcode = '22023';
    end if;

    if exists (
      select
        1
      from
        app.pos_shifts shift
      where
        shift.closed_at is null
        and shift.opened_at <= v_counted_at
    ) then
      raise exception 'a shift is still open'
        using errcode = '22023';
    end if;

    for v_i in 1..v_n loop
      select
        item.active,
        item.count_frequency,
        item.base_unit
      into
        v_active,
        v_item_frequency,
        v_base_unit
      from
        app.stock_items item
      where
        item.id = v_item_ids[v_i];

      if not found then
        raise exception 'unknown stock item'
          using errcode = '22023';
      end if;

      if v_active is not true then
        raise exception 'item is inactive'
          using errcode = '22023';
      end if;

      if v_item_frequency is distinct from v_frequency then
        raise exception 'item count frequency does not match'
          using errcode = '22023';
      end if;

      if v_expected_units[v_i] is distinct from v_base_unit then
        raise exception 'item base unit changed'
          using errcode = '22023';
      end if;
    end loop;

    insert into app.stock_count_requests (
      request_id,
      payload,
      prepared_at,
      created_by
    )
    values
      (
        v_request_id,
        v_payload,
        pg_catalog.clock_timestamp(),
        auth.uid()
      );

    return pg_catalog.jsonb_build_object('status', 'waiting_for_sync');
  end if;

  if v_stored_payload is distinct from v_payload then
    raise exception 'request_id already used for a different count'
      using errcode = '22023';
  end if;

  -- Overlapping shifts are possible, so take the latest close stamp of every
  -- shift opened at or before the count, not the stamp of the latest-opened
  -- one. The run must start after that stamp and after this submit. Both
  -- comparisons use the database clock. counted_at is not one of them.
  select
    pg_catalog.max(shift.close_recorded_at),
    pg_catalog.count(*) > 0
  into
    v_close_recorded,
    v_has_prior_shift
  from
    app.pos_shifts shift
  where
    shift.opened_at <= v_counted_at;

  select
    run.id,
    run.started_at,
    run.finished_at
  into
    v_sync_id,
    v_sync_started,
    v_sync_finished
  from
    app.pos_sync_runs run
  where
    run.status = 'ok'
  order by
    run.id desc
  limit
    1;

  if v_sync_finished is null
  or v_sync_started is null
  or v_sync_started <= v_prepared
  or (
    v_has_prior_shift
    and (
      v_close_recorded is null
      or v_sync_started <= v_close_recorded
    )
  ) then
    return pg_catalog.jsonb_build_object('status', 'waiting_for_sync');
  end if;

  -- The time check above is unchanged. Coverage then proves that this same
  -- newest ok run actually completed a read of the shifts opened by the count.
  -- legacy_direct is a finished ok row that was not closed by finish_pos_sync_run.
  -- Otherwise the run needs an applied order scope covering every shift opened
  -- at or before the count, and its transaction subcollection must have been
  -- replaced for each of those shifts. An unknown scope (null kind: applied
  -- before scope_kind existed) makes the helper return null, which is not
  -- covered.
  select
    cov.orders_scope_applied,
    cov.scope_kind,
    cov.scope_from,
    cov.scope_shift_ids,
    cov.presented_shift_ids,
    cov.legacy_direct
  into
    v_cov_applied,
    v_cov_kind,
    v_cov_from,
    v_cov_shifts,
    v_cov_presented,
    v_cov_legacy
  from
    app.pos_sync_coverage cov
  where
    cov.run_id = v_sync_id;

  if not found
  or v_cov_legacy is not true then
    if not found
    or v_cov_applied is not true
    or app.pos_sync_scope_covers_count (
      v_cov_applied,
      v_cov_kind,
      v_cov_from,
      v_cov_shifts,
      v_counted_at
    ) is not true
    or exists (
      select
        1
      from
        (
          select
            shift.id
          from
            app.pos_shifts shift
          where
            shift.opened_at <= v_counted_at
          union
          select
            o.shift_id
          from
            app.pos_orders o
          where
            o.ordered_at <= v_counted_at
            and o.shift_id is not null
        ) as required (id)
      where
        required.id <> all (coalesce(v_cov_presented, '{}'::text[]))
    ) then
      return pg_catalog.jsonb_build_object('status', 'waiting_for_sync');
    end if;
  end if;

  if exists (
    select
      1
    from
      app.pos_shifts shift
    where
      shift.closed_at is not null
      and shift.opened_at <= v_counted_at
      and v_counted_at < shift.closed_at
  ) then
    raise exception 'count time is inside a shift'
      using errcode = '22023';
  end if;

  if exists (
    select
      1
    from
      app.pos_shifts shift
    where
      shift.closed_at is null
      and shift.opened_at <= v_counted_at
  ) then
    raise exception 'a shift is still open'
      using errcode = '22023';
  end if;

  for v_i in 1..v_n loop
    select
      item.active,
      item.count_frequency,
      item.base_unit
    into
      v_active,
      v_item_frequency,
      v_base_unit
    from
      app.stock_items item
    where
      item.id = v_item_ids[v_i];

    if not found then
      raise exception 'unknown stock item'
        using errcode = '22023';
    end if;

    if v_active is not true then
      raise exception 'item is inactive'
        using errcode = '22023';
    end if;

    if v_item_frequency is distinct from v_frequency then
      raise exception 'item count frequency does not match'
        using errcode = '22023';
    end if;

    if v_expected_units[v_i] is distinct from v_base_unit then
      raise exception 'item base unit changed'
        using errcode = '22023';
    end if;
  end loop;

  perform app.assert_not_before_opening (
    v_item_ids,
    pg_catalog.array_fill(v_counted_at, array[v_n]),
    pg_catalog.array_fill('count_adjustment'::text, array[v_n])
  );

  v_count_id := pg_catalog.gen_random_uuid();
  v_posting_token := app.open_accounting_posting('record_count', v_count_id, 'count', v_count_id::text);
  v_closed := v_counted_at < app.restatement_window_start (app.note_change_instant ());

  insert into app.accounting_piece_keys (
    item_id, origin_kind, count_id, count_line_no, occurred_at, ord_class,
    event_position, piece_position, tie_breaker, source_kind, source_id, initial_bucket
  )
  select line.item_id, 'count_anchor', v_count_id, line.ordinal::integer, v_counted_at, 1,
    0, line.ordinal::integer,
    ('x' || pg_catalog.substr(pg_catalog.replace(v_count_id::text, '-', ''), 1, 15))::bit(60)::bigint,
    'count', v_count_id::text, 'count'
  from unnest(v_item_ids) with ordinality line(item_id, ordinal);

  if v_closed then
    perform app.prepare_balance_locks (v_item_ids);

    for v_i in 1..v_n loop
      v_hist := app.economic_on_hand_as_of (v_item_ids[v_i], v_counted_at);
      v_expected := v_expected || v_hist;
      v_deltas := v_deltas || (v_counted[v_i] - v_hist);
    end loop;
  else
    for v_i in 1..v_n loop
      v_bal := app.lock_and_validate_item_balance (v_item_ids[v_i], v_counted_at);
      v_expected := v_expected || v_bal.on_hand_qty;
      v_deltas := v_deltas || (v_counted[v_i] - v_bal.on_hand_qty);
    end loop;

    for v_i in 1..v_n loop
      if v_deltas[v_i] <> 0 then
        v_movements := v_movements || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object(
            'item_id',
            v_item_ids[v_i],
            'movement_type',
            'count_adjustment',
            'occurred_at',
            v_counted_at,
            'quantity',
            v_deltas[v_i]::text
          )
        );
      end if;
    end loop;

    if pg_catalog.jsonb_array_length(v_movements) > 0 then
      perform app.post_movements_with_batch(v_movements, v_count_id);
    end if;
  end if;

  insert into
    app.stock_counts (
      id,
      request_id,
      frequency,
      counted_at,
      note,
      created_by
    )
  values
    (
      v_count_id,
      v_request_id,
      v_frequency,
      v_counted_at,
      v_note,
      auth.uid ()
    );

  for v_i in 1..v_n loop
    if v_closed then
      v_delta_qty := v_deltas[v_i];
      v_delta_value := 0;

      if v_delta_qty <> 0 then
        v_unit := app.closed_unit_cost (v_item_ids[v_i]);

        if v_unit is null then
          raise exception 'missing_cost_basis'
            using errcode = 'P0001',
            detail = 'missing_cost_basis';
        end if;

        v_delta_value := pg_catalog.round(v_delta_qty * v_unit, 2);
      end if;

      insert into
        app.stock_count_lines (
          count_id,
          line_no,
          item_id,
          expected_base_unit,
          counted_qty,
          expected_qty,
          delta_qty,
          delta_value,
          movement_id
        )
      values
        (
          v_count_id,
          v_i,
          v_item_ids[v_i],
          v_expected_units[v_i],
          v_counted[v_i],
          v_expected[v_i],
          v_delta_qty,
          v_delta_value,
          null
        );

      if v_delta_qty <> 0 then
        perform app.post_recognized_delta (
          v_count_id,
          'count',
          v_count_id::text,
          v_item_ids[v_i],
          'count',
          'count',
          -v_delta_qty,
          -v_delta_value,
          null,
          null,
          null,
          null,
          null,
          v_i
        );
        v_posted := v_posted || v_item_ids[v_i];
      end if;
    elsif v_deltas[v_i] = 0 then
      insert into
        app.stock_count_lines (
          count_id,
          line_no,
          item_id,
          expected_base_unit,
          counted_qty,
          expected_qty,
          delta_qty,
          delta_value,
          movement_id
        )
      values
        (
          v_count_id,
          v_i,
          v_item_ids[v_i],
          v_expected_units[v_i],
          v_counted[v_i],
          v_expected[v_i],
          0,
          0,
          null
        );
    else
      begin
        select
          movement.id,
          movement.quantity,
          movement.total_cost
        into strict
          v_movement_id,
          v_delta_qty,
          v_delta_value
        from
          app.stock_movements movement
        where
          movement.batch_id = v_count_id
          and movement.item_id = v_item_ids[v_i]
          and movement.movement_type = 'count_adjustment';
      exception
        when no_data_found or too_many_rows then
          raise exception 'count adjustment was not posted'
            using errcode = 'P0001';
      end;

      if v_delta_qty is distinct from v_deltas[v_i] then
        raise exception 'count delta does not match the posted movement'
          using errcode = 'P0001';
      end if;

      insert into
        app.stock_count_lines (
          count_id,
          line_no,
          item_id,
          expected_base_unit,
          counted_qty,
          expected_qty,
          delta_qty,
          delta_value,
          movement_id
        )
      values
        (
          v_count_id,
          v_i,
          v_item_ids[v_i],
          v_expected_units[v_i],
          v_counted[v_i],
          v_expected[v_i],
          v_delta_qty,
          v_delta_value,
          v_movement_id
        );
    end if;
  end loop;

  if v_closed then
    if pg_catalog.cardinality(v_posted) > 0 then
      perform app.finish_closed_cause (v_count_id, v_posted);
    end if;
  else
    -- A count is an observation at counted_at. The ledger refuses only
    -- occurred_at < last_occurred_at, so a movement at exactly counted_at
    -- would still pass. One microsecond past the count makes any later
    -- movement at or before counted_at back-dated. Replay returns before
    -- this update. A zero delta is included. lock_and_validate_item_balance
    -- already inserted a zero balance row when the item had never moved.
    update app.item_balances as balance
    set
      last_occurred_at = greatest (
        coalesce(balance.last_occurred_at, v_counted_at),
        v_counted_at + interval '1 microsecond'
      )
    where
      balance.item_id = any (v_item_ids);

    for v_i in 1..v_n loop
      perform app.invalidate_checkpoints_from (v_item_ids[v_i], v_counted_at, 'count_anchor');
    end loop;
  end if;

  perform app.finish_accounting_posting(v_posting_token);
  return pg_catalog.jsonb_build_object(
    'status',
    'posted',
    'count_id',
    v_count_id
  );
end;
$$;

create or replace function app.set_item_opening_price (
  p_request_id uuid,
  p_item_id uuid,
  p_unit_cost numeric,
  p_zero_cost_reason text,
  p_expected_current_id uuid,
  p_expected_identity text
) returns jsonb language plpgsql security definer
set
  search_path = '' as $$
declare
  v_cost numeric(20, 6);
  v_reason text;
  v_base text;
  v_identity text;
  v_current_id uuid;
  v_new_id uuid;
  v_superseded uuid[] := '{}'::uuid[];
  v_inserted uuid[] := '{}'::uuid[];
  v_payload jsonb;
  v_replay jsonb;
  v_result jsonb;
  v_change_id bigint;
begin
  if coalesce(app.is_owner(), false) is not true then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  perform app.assert_ledger_write_allowed();

  perform app.lock_owner_sync_shares ();

  if p_request_id is null then
    raise exception 'request_id is required'
      using errcode = '22023';
  end if;

  if p_item_id is null then
    raise exception 'item_id is required'
      using errcode = '22023';
  end if;

  if p_unit_cost is null
  or p_unit_cost in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
  or p_unit_cost < 0 then
    raise exception 'unit_cost must be finite and greater than or equal to 0'
      using errcode = '22023';
  end if;

  v_cost := pg_catalog.round(p_unit_cost, 6);

  if v_cost < 0 then
    raise exception 'unit_cost must be finite and greater than or equal to 0'
      using errcode = '22023';
  end if;

  if p_zero_cost_reason is null
  or btrim(p_zero_cost_reason) = '' then
    v_reason := null;
  else
    v_reason := btrim(p_zero_cost_reason);
  end if;

  if v_reason is not null
  and length(v_reason) > 500 then
    raise exception 'zero_cost_reason must be at most 500 characters'
      using errcode = '22023';
  end if;

  if v_cost = 0
  and v_reason is null then
    raise exception 'zero_cost_reason is required when unit_cost is 0'
      using errcode = '22023';
  end if;

  if v_cost > 0
  and v_reason is not null then
    raise exception 'zero_cost_reason must be null when unit_cost is greater than 0'
      using errcode = '22023';
  end if;

  v_payload := jsonb_build_object(
    'fn',
    'set_item_opening_price',
    'item_id',
    p_item_id,
    'unit_cost',
    v_cost,
    'zero_cost_reason',
    v_reason,
    'expected_current_id',
    p_expected_current_id,
    'expected_identity',
    p_expected_identity
  );

  v_replay := app.costing_replay_result(p_request_id, v_payload);

  if v_replay is not null then
    return v_replay;
  end if;

  select
    si.base_unit,
    si.base_unit || '|' || si.kind || '|' || coalesce(si.parent_item_id::text, '') || '|'
  into v_base,
  v_identity
  from
    app.stock_items si
  where
    si.id = p_item_id
  for update;

  if not found then
    raise exception 'unknown stock_item id: %', p_item_id
      using errcode = '22023';
  end if;

  if v_identity is distinct from p_expected_identity then
    raise exception 'configuration changed'
      using errcode = '40001';
  end if;

  select
    p.id
  into v_current_id
  from
    app.item_opening_prices p
  where
    p.item_id = p_item_id
    and p.superseded_change_id is null
  for update;

  if v_current_id is distinct from p_expected_current_id then
    raise exception 'configuration changed'
      using errcode = '40001';
  end if;

  v_new_id := pg_catalog.gen_random_uuid();
  v_inserted := pg_catalog.array_append(v_inserted, v_new_id);

  if v_current_id is not null then
    v_superseded := pg_catalog.array_append(v_superseded, v_current_id);
  end if;

  v_result := app.insert_owner_costing_change(
    p_request_id,
    null,
    v_payload,
    jsonb_build_object(
      'superseded',
      pg_catalog.to_jsonb(v_superseded),
      'inserted',
      pg_catalog.to_jsonb(v_inserted),
      'current_id',
      v_new_id
    )
  );
  v_change_id := (v_result -> 'change_id')::bigint;

  if v_current_id is not null then
    update app.item_opening_prices
    set
      superseded_change_id = v_change_id
    where
      id = v_current_id;
  end if;

  insert into
    app.item_opening_prices (id, item_id, base_unit, unit_cost, zero_cost_reason, approved_by, created_change_id)
  values
    (
      v_new_id,
      p_item_id,
      v_base,
      v_cost,
      v_reason,
      auth.uid (),
      v_change_id
    );

  return v_result;
end;
$$;

create or replace function app.set_order_disposition (
  p_request_id uuid,
  p_order_id text,
  p_decision text,
  p_token text,
  p_reason text,
  p_returned jsonb
) returns jsonb language plpgsql volatile security definer
set
  search_path = ''
set
  lock_timeout = '2s'
set
  statement_timeout = '15s' as $$
declare
  v_reason text;
  v_ret jsonb := null;
  v_hash text;
  v_req record;
  v_ds record;
  v_ev app.order_disposition_events%rowtype;
  v_input record;
  v_ctx jsonb;
  v_class text;
  v_r jsonb;
  v_applicable boolean;
  v_total numeric;
  v_new bigint;
  v_work jsonb;
  v_diff record;
  v_result jsonb;
  v_elem jsonb;
  v_seen text[] := '{}'::text[];
begin
  if coalesce(app.is_owner (), false) is not true then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  if p_request_id is null
  or p_order_id is null
  or pg_catalog.btrim (p_order_id) = ''
  or p_decision is null
  or p_decision not in ('made', 'not_made')
  or p_token is null
  or pg_catalog.btrim (p_token) = '' then
    raise exception 'invalid decision request'
      using errcode = '22023';
  end if;

  v_reason := nullif(pg_catalog.btrim (p_reason), '');

  if v_reason is not null
  and length(v_reason) > 300 then
    raise exception 'reason is longer than 300 characters'
      using errcode = '22023';
  end if;

  if p_returned is not null then
    if pg_catalog.jsonb_typeof (p_returned) <> 'array' then
      raise exception 'returned quantities must be an array'
        using errcode = '22023';
    end if;

    for v_elem in
      select
        e.value
      from
        pg_catalog.jsonb_array_elements(p_returned) as e (value)
    loop
      if pg_catalog.jsonb_typeof (v_elem) <> 'object'
      or pg_catalog.jsonb_typeof (v_elem -> 'stock_item_id') is distinct from 'string'
      or pg_catalog.jsonb_typeof (v_elem -> 'returned') is distinct from 'string'
      or (
        select
          count(*)
        from
          pg_catalog.jsonb_object_keys(v_elem)
      ) <> 2
      or v_elem ->> 'stock_item_id' !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      or v_elem ->> 'returned' !~ '^[0-9]{1,14}(\.[0-9]{1,6})?$' then
        raise exception 'each returned quantity is {stock_item_id, returned} with decimal text'
          using errcode = '22023';
      end if;

      if (v_elem ->> 'stock_item_id') = any (v_seen) then
        raise exception 'a stock item is listed twice'
          using errcode = '22023';
      end if;

      v_seen := v_seen || (v_elem ->> 'stock_item_id');
    end loop;

    select
      coalesce(
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'stock_item_id',
            x.item,
            'returned',
            pg_catalog.trim_scale(x.ret)::text
          )
          order by
            x.item
        ),
        '[]'::jsonb
      )
    into v_ret
    from
      (
        select
          e.value ->> 'stock_item_id' as item,
          (e.value ->> 'returned')::numeric as ret
        from
          pg_catalog.jsonb_array_elements(p_returned) as e (value)
      ) x;
  end if;

  v_hash := pg_catalog.md5(
    pg_catalog.concat_ws(
      '|',
      p_order_id,
      p_decision,
      pg_catalog.btrim (p_token),
      coalesce(v_reason, ''),
      coalesce(v_ret::text, 'carry')
    )
  );

  -- Replay: the stored result, before any mutable state is read.
  select
    r.*
  into v_req
  from
    app.order_disposition_requests r
  where
    r.request_id = p_request_id;

  if found then
    if v_req.payload_hash <> v_hash then
      raise exception 'request id was used for a different decision'
        using errcode = '22023';
    end if;

    return v_req.result;
  end if;

  if not exists (
    select
      1
    from
      app.inventory_activation
  ) then
    return pg_catalog.jsonb_build_object('status', 'not_activated');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(7342750000000000001::bigint);

  select
    r.*
  into v_req
  from
    app.order_disposition_requests r
  where
    r.request_id = p_request_id;

  if found then
    if v_req.payload_hash <> v_hash then
      raise exception 'request id was used for a different decision'
        using errcode = '22023';
    end if;

    return v_req.result;
  end if;

  lock table app.pos_sync_runs in share mode;

  if exists (
    select
      1
    from
      app.pos_sync_runs r
    where
      r.status = 'running'
  ) then
    raise exception 'a POS sync is running'
      using errcode = '55P03';
  end if;

  lock table app.pos_shifts in share mode;

  select
    ds.*
  into v_ds
  from
    app.order_disposition_state ds
  where
    ds.order_id = p_order_id;

  if not found
  or not v_ds.is_open then
    raise exception 'the order has no open decision'
      using errcode = '22023';
  end if;

  insert into
    app.accounting_work_state (order_id)
  values
    (p_order_id)
  on conflict (order_id) do nothing;

  insert into
    app.order_cost_state (order_id)
  values
    (p_order_id)
  on conflict (order_id) do nothing;

  perform 1
  from
    app.accounting_work_state ws
  where
    ws.order_id = p_order_id
  for update;

  perform 1
  from
    app.order_cost_state h
  where
    h.order_id = p_order_id
  for update;

  select
    ds.*
  into v_ds
  from
    app.order_disposition_state ds
  where
    ds.order_id = p_order_id
  for update;

  select
    e.*
  into v_ev
  from
    app.order_disposition_events e
  where
    e.id = v_ds.event_id;

  select
    i.*
  into v_input
  from
    app.pos_cost_inputs i
  where
    i.order_id = p_order_id
  order by
    i.input_revision desc
  limit
    1;

  v_ctx := app.disposition_effective_context (v_input.id, v_ev.id);

  if app.disposition_token (v_ctx, v_ev.id) <> pg_catalog.btrim (p_token) then
    raise exception 'the order changed since it was loaded'
      using errcode = '40001';
  end if;

  v_class := v_ctx ->> 'class';

  if v_class = 'unresolved_refund' then
    raise exception 'a refund with a negative amount must be corrected first'
      using errcode = '22023';
  end if;

  if v_class is null
  and p_decision <> 'made' then
    raise exception 'an order with no cancel or refund can only be confirmed as made'
      using errcode = '22023';
  end if;

  if p_decision <> v_ev.decision
  and v_reason is null then
    raise exception 'a reason is required to change a decision'
      using errcode = '22023';
  end if;

  v_applicable := coalesce(
    (
      p_decision = 'not_made'
      and v_class = 'partial_refund'
    )
    or (
      p_decision = 'made'
      and app.disposition_family (v_class) = 'terminal'
    ),
    false
  );

  if v_ret is not null
  and pg_catalog.jsonb_array_length(v_ret) > 0
  and not v_applicable then
    raise exception 'returned quantities apply only to a not-made partial refund or a made canceled, missing or fully refunded order'
      using errcode = '22023';
  end if;

  v_r := coalesce(v_ret, v_ev.returned);

  -- A confirmed allocation is checked against the current basis whether or
  -- not it affects this posting: a retained one is stored on the new event, so
  -- it must fit, or the owner clears it.
  if pg_catalog.jsonb_array_length(v_r) > 0 then
    if v_ctx ->> 'q_status' <> 'ready' then
      raise exception '%',
      case
        when v_applicable then 'the preparation basis is not available'
        else 'the retained returned quantities need a preparation basis; clear them or choose the decision they apply to'
      end
        using errcode = '22023';
    end if;

    if exists (
      select
        1
      from
        pg_catalog.jsonb_array_elements(v_r) as r (value)
      where
        not exists (
          select
            1
          from
            pg_catalog.jsonb_array_elements(v_ctx -> 'q_items') as q (value)
          where
            q.value ->> 'stock_item_id' = r.value ->> 'stock_item_id'
            and (r.value ->> 'returned')::numeric <= (q.value ->> 'quantity')::numeric
        )
    ) then
      raise exception '%',
      case
        when v_applicable then 'returned quantities must be listed items and not exceed the prepared quantities'
        else 'the retained returned quantities no longer fit the preparation basis; clear them or choose the decision they apply to'
      end
        using errcode = '22023';
    end if;
  end if;

  v_total := case
    when (v_ctx ->> 'sig_same')::boolean then v_ev.order_total
    else (v_ctx ->> 'order_total')::numeric
  end;

  insert into
    app.order_disposition_events (
      order_id,
      episode,
      decision,
      class,
      source,
      owner_reviewed,
      actor,
      reason,
      prior_event_id,
      cost_input_id,
      prep_snapshot_id,
      prep_hash,
      q_items,
      q_signature,
      refund_revision_ids,
      refund_signature,
      order_total,
      refund_total,
      returned
    )
  values
    (
      p_order_id,
      v_ds.episode,
      p_decision,
      coalesce(v_class, 'none'),
      'owner',
      true,
      auth.uid (),
      v_reason,
      v_ev.id,
      v_input.id,
      (v_ctx ->> 'prep_snapshot_id')::bigint,
      v_ctx ->> 'prep_hash',
      v_ctx -> 'q_items',
      v_ctx ->> 'q_signature',
      v_input.refund_revision_ids,
      v_ctx ->> 'refund_signature',
      v_total,
      (v_ctx ->> 'refund_total')::numeric,
      v_r
    )
  returning
    id into v_new;

  update app.order_disposition_state ds
  set
    event_id = v_new,
    is_open = true,
    class = v_class,
    review_reason = null,
    cost_input_id = v_input.id,
    context = v_ctx - 'exact' - 'res',
    token = case
      when v_class is null then null
      else app.disposition_token (v_ctx, v_new)
    end,
    updated_at = pg_catalog.clock_timestamp ()
  where
    ds.order_id = p_order_id;

  perform app.enqueue_accounting_event (
    p_order_id,
    'decision',
    'decision:' || v_new::text,
    v_input.id,
    null
  );

  v_work := app.apply_decision_work (p_order_id);

  select
    coalesce(sum(a.stock_qty_delta), 0) as qty,
    coalesce(sum(a.stock_value_delta), 0)::numeric(14, 2) as val,
    coalesce(sum(a.cogs_cost_delta), 0)::numeric(14, 2) as cogs,
    coalesce(sum(a.waste_cost_delta), 0)::numeric(14, 2) as waste,
    coalesce(sum(a.profit_delta), 0)::numeric(14, 2) as profit
  into v_diff
  from
    app.order_disposition_applications a
  where
    a.event_id = v_new;

  v_result := pg_catalog.jsonb_build_object(
    'status',
    'ok',
    'order_id',
    p_order_id,
    'event_id',
    v_new,
    'decision',
    p_decision,
    'class',
    coalesce(v_class, 'none'),
    'outcome',
    v_work ->> 'outcome',
    'reason',
    v_work ->> 'reason',
    'differences',
    pg_catalog.jsonb_build_object(
      'stock_quantity',
      pg_catalog.trim_scale(v_diff.qty)::text,
      'stock_value',
      v_diff.val::text,
      'cogs',
      v_diff.cogs::text,
      'waste',
      v_diff.waste::text,
      'profit',
      v_diff.profit::text
    )
  );

  insert into
    app.order_disposition_requests (request_id, order_id, payload_hash, event_id, result)
  values
    (p_request_id, p_order_id, v_hash, v_new, v_result);

  return v_result;
end;
$$;

create or replace function app.trg_pos_cost_inputs_work_event () returns trigger language plpgsql security definer
set
  search_path = '' as $$
begin
  perform app.enqueue_accounting_event (
    new.order_id,
    'pos_input',
    'input:' || new.id::text,
    new.id,
    null
  );

  return null;
end;
$$;

create or replace function app.trg_wake_cost_basis_blockers () returns trigger language plpgsql security definer
set
  search_path = '' as $$
declare
  v_order text;
begin
  for v_order in
    select
      state.order_id
    from
      app.accounting_work_state state
    where
      state.last_outcome = 'blocked'
      and state.last_reason = 'missing_cost_basis'
      and state.blocked_item_ids @> pg_catalog.array_fill(new.item_id, array[1])
    order by
      state.order_id
  loop
    perform app.enqueue_accounting_event (
      v_order,
      'cost_basis',
      tg_argv[0] || ':' || new.id::text || ':' || v_order,
      null,
      null
    );
  end loop;

  return null;
end;
$$;

create or replace function app.accounting_pending_orders (p_limit integer) returns table (
  order_id text,
  has_new boolean,
  eff_generation integer
) language sql stable security definer
set
  search_path = '' as $$
  select
    queue.order_id,
    queue.has_new,
    queue.eff_generation
  from
    app.accounting_work_queue queue
  where
    queue.eligible
  order by
    queue.occurrence_at nulls last,
    queue.order_id
  limit
    p_limit;
$$;

create or replace function app.accounting_order_pending (p_order_id text) returns table (has_new boolean, eff_generation integer) language sql stable security definer
set
  search_path = '' as $$
  select
    queue.has_new,
    queue.eff_generation
  from
    app.accounting_work_queue queue
  where
    queue.order_id = p_order_id
    and queue.eligible;
$$;

create function app.owner_reversal_settlement_splits (p_movement_id bigint) returns table (bucket text, amount numeric) language sql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
  select
    split.bucket,
    split.amount
  from
    app.reversal_settlement_splits split
  where
    split.reversal_movement_id = p_movement_id
    and (
      coalesce(app.is_owner (), false) is true
      or pg_catalog.current_setting('role', true) = 'service_role'
      or (
        pg_catalog.current_setting('role', true) in ('', 'none')
        and exists (
          select
            1
          from
            pg_catalog.pg_roles r
          where
            r.rolname = session_user
            and r.rolsuper
        )
      )
    );
$$;

comment on function app.owner_reversal_settlement_splits (bigint) is 'Narrow owner-checked reader for app.reversal_settlement_splits behind the security_invoker view app.accounting_revision_differences. Keeps the base table private.';

revoke all on function app.owner_reversal_settlement_splits (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

grant
execute on function app.owner_reversal_settlement_splits (bigint) to authenticated,
service_role;

create or replace view app.accounting_revision_differences
with
  (security_invoker = true) as
with
  receipts as materialized (
    select distinct
      on (mapped.batch_id) mapped.batch_id,
      mapped.cause_kind,
      mapped.cause_id,
      mapped.cause_sort,
      mapped.captured_at,
      mapped.economic_at
    from
      (
        select
          application.retire_batch as batch_id,
          'application'::text as cause_kind,
          application.id::text as cause_id,
          application.id as cause_sort,
          application.created_at as captured_at,
          application.occurred_at as economic_at,
          0 as preference
        from
          app.order_cost_applications application
        where
          application.retire_batch is not null
        union all
        select
          application.posting_batch,
          'application'::text,
          application.id::text,
          application.id,
          application.created_at,
          application.occurred_at,
          0
        from
          app.order_cost_applications application
        where
          application.posting_batch is not null
        union all
        select
          document.retire_batch_id,
          'waste_document'::text,
          document.id::text,
          document.id,
          document.created_at,
          document.occurred_at,
          1
        from
          app.waste_documents document
        where
          document.retire_batch_id is not null
        union all
        select
          document.batch_id,
          'waste_document'::text,
          document.id::text,
          document.id,
          document.created_at,
          document.occurred_at,
          1
        from
          app.waste_documents document
        where
          document.batch_id is not null
      ) mapped
    order by
      mapped.batch_id,
      mapped.preference,
      mapped.cause_sort
  ),
  ledger as (
    select
      coalesce(receipt.cause_kind, 'ledger') as cause_kind,
      coalesce(receipt.cause_id, revision.cause_batch_id::text) as cause_id,
      receipt.cause_sort,
      revision.shift_id,
      min(
        coalesce(receipt.captured_at, revision.created_at)
      ) as captured_at,
      min(
        coalesce(receipt.economic_at, movement.occurred_at)
      ) as source_at,
      min(revision.created_at) as recorded_at,
      0::numeric(14, 2) as net_sales_difference,
      coalesce(
        - sum(entry.amount) filter (
          where
            entry.bucket = 'cogs'
        ),
        0
      )::numeric(14, 2) as cogs_difference,
      coalesce(
        - sum(entry.amount) filter (
          where
            entry.bucket = 'waste'
        ),
        0
      )::numeric(14, 2) as waste_difference,
      coalesce(
        - sum(entry.amount) filter (
          where
            entry.bucket = 'count'
        ),
        0
      )::numeric(14, 2) as count_difference,
      coalesce(
        sum(entry.amount) filter (
          where
            entry.is_closed
        ),
        0
      )::numeric(14, 2) as inventory_difference
    from
      app.period_revisions revision
      join app.stock_movements movement on movement.id = revision.source_movement_id
      left join app.stock_movements legacy_target on legacy_target.id = movement.adjusts_movement_id
      and movement.movement_type = 'cost_adjustment'::app.movement_type
      and movement.posting_bucket is null
      and movement.settlement_event_id is null
      and movement.dependent_operation_id is null
      left join lateral (
        select
          split.bucket,
          split.amount
        from
          app.owner_reversal_settlement_splits (movement.id) split
      ) split on true
      cross join lateral (
        select
          case
            when split.bucket is not null then case
              when split.bucket in ('cogs', 'waste', 'count', 'inventory') then split.bucket
            end
            when movement.posting_bucket is not null then case
              when movement.posting_bucket in ('cogs', 'waste', 'count', 'inventory') then movement.posting_bucket
            end
            when movement.movement_type = 'closed_period'::app.movement_type then case
              when movement.closed_bucket in ('cogs', 'waste', 'count', 'inventory') then movement.closed_bucket
            end
            when movement.movement_type in (
              'sale'::app.movement_type,
              'sale_reversal'::app.movement_type
            ) then 'cogs'
            when movement.movement_type in (
              'waste'::app.movement_type,
              'waste_reversal'::app.movement_type,
              'sort_loss'::app.movement_type
            ) then 'waste'
            when movement.movement_type in (
              'count_adjustment'::app.movement_type,
              'count_compensation'::app.movement_type
            ) then 'count'
            when legacy_target.id is not null then case legacy_target.movement_type
              when 'sale'::app.movement_type then 'cogs'
              when 'sale_reversal'::app.movement_type then 'cogs'
              when 'waste'::app.movement_type then 'waste'
              when 'waste_reversal'::app.movement_type then 'waste'
              when 'sort_loss'::app.movement_type then 'waste'
              when 'count_adjustment'::app.movement_type then 'count'
              when 'count_compensation'::app.movement_type then 'count'
              when 'closed_period'::app.movement_type then case
                when legacy_target.closed_bucket in ('cogs', 'waste', 'count', 'inventory') then legacy_target.closed_bucket
              end
              else null
            end
            else null
          end as bucket,
          coalesce(split.amount, movement.total_cost) as amount,
          (
            split.bucket is null
            and movement.movement_type = 'closed_period'::app.movement_type
          ) as is_closed
      ) entry
      left join receipts receipt on receipt.batch_id = revision.cause_batch_id
    where
      revision.shift_id is not null
    group by
      1,
      2,
      3,
      revision.shift_id
    having
      count(*) filter (
        where
          entry.bucket in ('cogs', 'waste', 'count', 'inventory')
      ) > 0
  ),
  events as (
    select
      ledger.cause_kind,
      ledger.cause_id,
      ledger.cause_sort,
      ledger.shift_id,
      ledger.captured_at,
      ledger.source_at,
      ledger.recorded_at,
      ledger.net_sales_difference,
      ledger.cogs_difference,
      ledger.waste_difference,
      ledger.count_difference,
      ledger.inventory_difference
    from
      ledger
    union all
    select
      fact.source_kind,
      fact.source_revision_id::text,
      fact.source_revision_id,
      fact.shift_id,
      fact.captured_at,
      fact.source_at,
      fact.recorded_at,
      fact.net_sales_difference,
      0::numeric(14, 2),
      0::numeric(14, 2),
      0::numeric(14, 2),
      0::numeric(14, 2)
    from
      app.sales_revision_facts fact
  ),
  rolled as (
    select
      events.cause_kind,
      events.cause_id,
      events.cause_sort,
      events.shift_id,
      events.captured_at,
      events.source_at,
      events.recorded_at,
      events.net_sales_difference,
      events.cogs_difference,
      events.waste_difference,
      events.count_difference,
      events.inventory_difference,
      (
        events.net_sales_difference - events.cogs_difference - events.waste_difference - events.count_difference
      )::numeric(14, 2) as profit_difference,
      sum(events.net_sales_difference) over shift_order as cumulative_net_sales_difference,
      sum(events.cogs_difference) over shift_order as cumulative_cogs_difference,
      sum(events.waste_difference) over shift_order as cumulative_waste_difference,
      sum(events.count_difference) over shift_order as cumulative_count_difference,
      sum(events.inventory_difference) over shift_order as cumulative_inventory_difference,
      (
        row_number() over (
          partition by
            events.shift_id
          order by
            events.captured_at desc,
            events.cause_sort desc nulls first,
            events.cause_kind desc,
            events.cause_id desc
        ) = 1
      ) as is_latest
    from
      events
    window
      shift_order as (
        partition by
          events.shift_id
        order by
          events.captured_at,
          events.cause_sort nulls last,
          events.cause_kind,
          events.cause_id rows between unbounded preceding
          and current row
      )
  )
select
  rolled.cause_kind,
  rolled.cause_id,
  rolled.cause_sort,
  rolled.shift_id,
  rolled.captured_at,
  rolled.source_at,
  rolled.recorded_at,
  rolled.is_latest,
  rolled.net_sales_difference::numeric(14, 2)::text as net_sales_difference,
  rolled.cogs_difference::numeric(14, 2)::text as cogs_difference,
  rolled.waste_difference::numeric(14, 2)::text as waste_difference,
  rolled.count_difference::numeric(14, 2)::text as count_difference,
  rolled.profit_difference::text as profit_difference,
  rolled.cumulative_net_sales_difference::numeric(14, 2)::text as cumulative_net_sales_difference,
  rolled.cumulative_cogs_difference::numeric(14, 2)::text as cumulative_cogs_difference,
  rolled.cumulative_waste_difference::numeric(14, 2)::text as cumulative_waste_difference,
  rolled.cumulative_count_difference::numeric(14, 2)::text as cumulative_count_difference,
  (
    rolled.cumulative_net_sales_difference - rolled.cumulative_cogs_difference - rolled.cumulative_waste_difference - rolled.cumulative_count_difference
  )::numeric(14, 2)::text as cumulative_profit_difference,
  rolled.inventory_difference::numeric(14, 2)::text as inventory_difference,
  rolled.cumulative_inventory_difference::numeric(14, 2)::text as cumulative_inventory_difference
from
  rolled;

create or replace function app.list_shift_accounting_status (
  p_after_opened_at timestamptz default null,
  p_after_id text default null,
  p_limit integer default null
) returns setof jsonb language plpgsql stable security definer
set
  search_path = '' as $$
declare
  v_limit integer;
  v_opening timestamptz;
  v_shift record;
  v_daily_required integer;
  v_daily_covered integer;
  v_weekly_required integer;
  v_weekly_covered integer;
  v_anchor_sync boolean;
  v_finished timestamptz;
  v_scope_covered boolean;
  v_fresh boolean;
  v_budget interval;
  v_open_orders integer;
  v_pending integer;
  v_blocked integer;
  v_stale integer;
  v_unreviewed integer;
  v_preparation integer;
  v_refunds integer;
  v_deficit_count integer;
  v_deficit_qty numeric;
  v_missing_cost integer;
  v_orders_denom integer;
  v_orders_covered integer;
  v_lines_denom integer;
  v_lines_covered integer;
  v_coverage jsonb;
  v_pack jsonb;
  v_tracking integer;
  v_incomplete integer;
  v_incomplete_codes text[];
  v_extra text[];
  v_expenses boolean;
  v_month date;
  v_causes text[];
  v_label text;
  v_revised boolean;
  v_latest jsonb;
  v_cumulative jsonb;
  v_history jsonb;
  v_page_ids text[];
  v_page_revisions jsonb;
  v_order_coverage jsonb;
  v_sync_by_shift jsonb;
  v_open_by_shift jsonb;
  v_pending_by_shift jsonb;
  v_blocked_by_shift jsonb;
  v_stale_by_shift jsonb;
  v_incomplete_by_shift jsonb;
  v_tracking_by_shift jsonb;
  v_unreviewed_by_shift jsonb;
  v_preparation_by_shift jsonb;
  v_refunds_by_shift jsonb;
  v_deficit_by_shift jsonb;
  v_missing_by_shift jsonb;
  v_expenses_by_month jsonb;
  v_daily jsonb;
  v_weekly jsonb;
  v_zero jsonb := pg_catalog.jsonb_build_object(
    'net_sales_difference',
    '0.00',
    'cogs_difference',
    '0.00',
    'waste_difference',
    '0.00',
    'count_difference',
    '0.00',
    'inventory_difference',
    '0.00',
    'profit_difference',
    '0.00'
  );
begin
  if coalesce(app.is_owner (), false) is not true then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  if (p_after_opened_at is null) is distinct from (p_after_id is null) then
    raise exception 'shift page cursor is incomplete'
      using errcode = '22023';
  end if;

  if p_after_opened_at is not null
  and not pg_catalog.isfinite (p_after_opened_at) then
    raise exception 'shift page cursor is incomplete'
      using errcode = '22023';
  end if;

  v_limit := coalesce(p_limit, 50);

  if v_limit < 1
  or v_limit > 100 then
    raise exception 'shift page limit is out of range'
      using errcode = '22023';
  end if;

  v_opening := app.coverage_stock_start ();

  select
    coalesce(
      pg_catalog.array_agg(
        page.id
        order by
          page.opened_at,
          page.id
      ),
      '{}'::text[]
    )
  into v_page_ids
  from
    (
      select
        shift.id,
        shift.opened_at
      from
        app.pos_shifts shift
      where
        p_after_opened_at is null
        or (shift.opened_at, shift.id) > (p_after_opened_at, p_after_id)
      order by
        shift.opened_at,
        shift.id
      limit
        v_limit
    ) page;

  -- Same rows as shift_count_coverage for this page. The view proves every
  -- count in the database before the shift filter applies, so a year of
  -- orders makes each proof scan the order table. Anchors are lagged once,
  -- and the scope proof runs only for a count that covers a shift on the page.
  select
    coalesce(
      pg_catalog.jsonb_object_agg(page.shift_id, page.payload),
      '{}'::jsonb
    )
  into v_coverage
  from
    (
      select
        coverage.shift_id,
        pg_catalog.jsonb_build_object(
          'daily_required',
          count(*) filter (
            where
              coverage.count_frequency = 'daily'
          ),
          'daily_covered',
          count(*) filter (
            where
              coverage.count_frequency = 'daily'
              and coverage.covered
          ),
          'weekly_required',
          count(*) filter (
            where
              coverage.count_frequency = 'weekly'
          ),
          'weekly_covered',
          count(*) filter (
            where
              coverage.count_frequency = 'weekly'
              and coverage.covered
          ),
          'anchor_sync',
          coalesce(
            bool_and(coverage.sync_scope_covered) filter (
              where
                coverage.covered
            ),
            true
          ),
          'daily',
          coalesce(
            pg_catalog.jsonb_agg(
              pg_catalog.jsonb_build_object(
                'item_id',
                coverage.item_id,
                'covered',
                coverage.covered,
                'anchor_count_id',
                coverage.anchor_count_id,
                'known_since',
                app.costing_timestamptz_text (coverage.known_since)
              )
              order by
                coverage.item_id
            ) filter (
              where
                coverage.count_frequency = 'daily'
            ),
            '[]'::jsonb
          ),
          'weekly',
          coalesce(
            pg_catalog.jsonb_agg(
              pg_catalog.jsonb_build_object(
                'item_id',
                coverage.item_id,
                'covered',
                coverage.covered,
                'anchor_count_id',
                coverage.anchor_count_id,
                'counted_at',
                app.costing_timestamptz_text (coverage.anchor_counted_at),
                'interval_start',
                app.costing_timestamptz_text (coverage.interval_start),
                'interval_end',
                app.costing_timestamptz_text (coverage.interval_end),
                'owning_shift_id',
                coverage.owning_shift_id,
                'interval_owning_shift_id',
                coverage.interval_owning_shift_id,
                'sync_scope_covered',
                coverage.sync_scope_covered,
                'known_since',
                app.costing_timestamptz_text (coverage.known_since)
              )
              order by
                coverage.item_id
            ) filter (
              where
                coverage.count_frequency = 'weekly'
            ),
            '[]'::jsonb
          )
        ) as payload
      from
        (
          with
            anchors as materialized (
              select
                anchor.count_id,
                anchor.line_no,
                anchor.item_id,
                anchor.counted_at,
                anchor.shift_id as owning_shift_id,
                counted.frequency,
                lag(anchor.counted_at) over (
                  partition by
                    anchor.item_id,
                    counted.frequency
                  order by
                    anchor.counted_at,
                    anchor.count_id,
                    anchor.line_no
                ) as interval_start
              from
                app.stock_count_anchors anchor
                join app.stock_counts counted on counted.id = anchor.count_id
            ),
            roster as (
              select
                shift.id as shift_id,
                shift.opened_at,
                hist.item_id,
                hist.count_frequency,
                hist.known_since
              from
                app.pos_shifts shift
                join lateral (
                  select distinct
                    on (row.item_id) row.item_id,
                    row.count_frequency,
                    row.known_since,
                    row.active
                  from
                    app.item_tracking_history row
                  where
                    row.known_since <= shift.opened_at
                  order by
                    row.item_id,
                    row.known_since desc,
                    row.id desc
                ) hist on hist.active
              where
                shift.id = any (v_page_ids)
            ),
            chosen as materialized (
              select
                roster.shift_id,
                roster.item_id,
                roster.count_frequency,
                roster.known_since,
                cover.count_id,
                cover.counted_at,
                cover.interval_start,
                cover.owning_shift_id
              from
                roster
                left join lateral (
                  select
                    anchor.count_id,
                    anchor.counted_at,
                    anchor.interval_start,
                    anchor.owning_shift_id
                  from
                    anchors anchor
                  where
                    anchor.item_id = roster.item_id
                    and anchor.frequency = roster.count_frequency
                    and (
                      (
                        roster.count_frequency = 'daily'
                        and anchor.owning_shift_id = roster.shift_id
                      )
                      or (
                        roster.count_frequency = 'weekly'
                        and roster.opened_at > coalesce(
                          anchor.interval_start,
                          '-infinity'::timestamptz
                        )
                        and roster.opened_at <= anchor.counted_at
                      )
                    )
                  order by
                    anchor.counted_at desc,
                    anchor.count_id desc,
                    anchor.line_no desc
                  limit
                    1
                ) cover on true
            ),
            scope as materialized (
              select
                times.counted_at,
                app.count_sync_scope_covered (times.counted_at) as sync_scope_covered,
                (
                  select
                    shift.id
                  from
                    app.pos_shifts shift
                  where
                    shift.opened_at <= times.counted_at
                  order by
                    shift.opened_at desc,
                    shift.id desc
                  limit
                    1
                ) as interval_owning_shift_id
              from
                (
                  select distinct
                    chosen.counted_at
                  from
                    chosen
                  where
                    chosen.count_id is not null
                ) times
            )
          select
            chosen.shift_id,
            chosen.item_id,
            chosen.count_frequency,
            chosen.known_since,
            chosen.count_id as anchor_count_id,
            chosen.counted_at as anchor_counted_at,
            chosen.interval_start,
            chosen.counted_at as interval_end,
            chosen.owning_shift_id,
            scope.interval_owning_shift_id,
            scope.sync_scope_covered,
            (chosen.count_id is not null) as covered
          from
            chosen
            left join scope on scope.counted_at = chosen.counted_at
        ) coverage
      group by
        coverage.shift_id
    ) page;

  -- One read of this page's revision rows. The difference view builds a
  -- receipt map for every batch before its shift filter can apply, so this
  -- copy keeps the same cause shape and only the shifts on the page.
  select
    coalesce(
      pg_catalog.jsonb_object_agg(grouped.shift_id, grouped.history),
      '{}'::jsonb
    )
  into v_page_revisions
  from
    (
      select
        diff.shift_id,
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'cause_kind',
            diff.cause_kind,
            'cause_id',
            diff.cause_id,
            'cause_sort',
            diff.cause_sort::text,
            'captured_at',
            app.costing_timestamptz_text (diff.captured_at),
            'source_at',
            app.costing_timestamptz_text (diff.source_at),
            'recorded_at',
            app.costing_timestamptz_text (diff.recorded_at),
            'is_latest',
            diff.is_latest,
            'net_sales_difference',
            diff.net_sales_difference,
            'cogs_difference',
            diff.cogs_difference,
            'waste_difference',
            diff.waste_difference,
            'count_difference',
            diff.count_difference,
            'inventory_difference',
            diff.inventory_difference,
            'profit_difference',
            diff.profit_difference,
            'cumulative_net_sales_difference',
            diff.cumulative_net_sales_difference,
            'cumulative_cogs_difference',
            diff.cumulative_cogs_difference,
            'cumulative_waste_difference',
            diff.cumulative_waste_difference,
            'cumulative_count_difference',
            diff.cumulative_count_difference,
            'cumulative_inventory_difference',
            diff.cumulative_inventory_difference,
            'cumulative_profit_difference',
            diff.cumulative_profit_difference
          )
          order by
            diff.captured_at,
            diff.cause_sort nulls last,
            diff.cause_kind,
            diff.cause_id
        ) as history
      from
        (
          with
            page_batches as (
              select distinct
                revision.cause_batch_id as batch_id
              from
                app.period_revisions revision
              where
                revision.shift_id = any (v_page_ids)
            ),
            receipts as materialized (
              select distinct
                on (mapped.batch_id) mapped.batch_id,
                mapped.cause_kind,
                mapped.cause_id,
                mapped.cause_sort,
                mapped.captured_at,
                mapped.economic_at
              from
                (
                  select
                    application.retire_batch as batch_id,
                    'application'::text as cause_kind,
                    application.id::text as cause_id,
                    application.id as cause_sort,
                    application.created_at as captured_at,
                    application.occurred_at as economic_at,
                    0 as preference
                  from
                    app.order_cost_applications application
                  where
                    application.retire_batch in (
                      select
                        page_batches.batch_id
                      from
                        page_batches
                    )
                  union all
                  select
                    application.posting_batch,
                    'application'::text,
                    application.id::text,
                    application.id,
                    application.created_at,
                    application.occurred_at,
                    0
                  from
                    app.order_cost_applications application
                  where
                    application.posting_batch in (
                      select
                        page_batches.batch_id
                      from
                        page_batches
                    )
                  union all
                  select
                    document.retire_batch_id,
                    'waste_document'::text,
                    document.id::text,
                    document.id,
                    document.created_at,
                    document.occurred_at,
                    1
                  from
                    app.waste_documents document
                  where
                    document.retire_batch_id in (
                      select
                        page_batches.batch_id
                      from
                        page_batches
                    )
                  union all
                  select
                    document.batch_id,
                    'waste_document'::text,
                    document.id::text,
                    document.id,
                    document.created_at,
                    document.occurred_at,
                    1
                  from
                    app.waste_documents document
                  where
                    document.batch_id in (
                      select
                        page_batches.batch_id
                      from
                        page_batches
                    )
                ) mapped
              order by
                mapped.batch_id,
                mapped.preference,
                mapped.cause_sort
            ),
            ledger as (
              select
                coalesce(receipt.cause_kind, 'ledger') as cause_kind,
                coalesce(receipt.cause_id, revision.cause_batch_id::text) as cause_id,
                receipt.cause_sort,
                revision.shift_id,
                min(coalesce(receipt.captured_at, revision.created_at)) as captured_at,
                min(coalesce(receipt.economic_at, movement.occurred_at)) as source_at,
                min(revision.created_at) as recorded_at,
                0::numeric(14, 2) as net_sales_difference,
                coalesce(
                  - sum(entry.amount) filter (
                    where
                      entry.bucket = 'cogs'
                  ),
                  0
                )::numeric(14, 2) as cogs_difference,
                coalesce(
                  - sum(entry.amount) filter (
                    where
                      entry.bucket = 'waste'
                  ),
                  0
                )::numeric(14, 2) as waste_difference,
                coalesce(
                  - sum(entry.amount) filter (
                    where
                      entry.bucket = 'count'
                  ),
                  0
                )::numeric(14, 2) as count_difference,
                coalesce(
                  sum(entry.amount) filter (
                    where
                      entry.is_closed
                  ),
                  0
                )::numeric(14, 2) as inventory_difference
              from
                app.period_revisions revision
                join app.stock_movements movement on movement.id = revision.source_movement_id
                left join app.stock_movements legacy_target
                  on legacy_target.id = movement.adjusts_movement_id
                  and movement.movement_type = 'cost_adjustment'::app.movement_type
                  and movement.posting_bucket is null
                  and movement.settlement_event_id is null
                  and movement.dependent_operation_id is null
                left join lateral (
                  select
                    split.bucket,
                    split.amount
                  from
                    app.reversal_settlement_splits split
                  where
                    split.reversal_movement_id = movement.id
                ) split on true
                cross join lateral (
                  select
                    case
                      when split.bucket is not null then
                        case when split.bucket in ('cogs', 'waste', 'count', 'inventory') then split.bucket end
                      when movement.posting_bucket is not null then
                        case when movement.posting_bucket in ('cogs', 'waste', 'count', 'inventory') then movement.posting_bucket end
                      when movement.movement_type = 'closed_period'::app.movement_type then
                        case when movement.closed_bucket in ('cogs', 'waste', 'count', 'inventory') then movement.closed_bucket end
                      when movement.movement_type in ('sale'::app.movement_type, 'sale_reversal'::app.movement_type) then 'cogs'
                      when movement.movement_type in ('waste'::app.movement_type, 'waste_reversal'::app.movement_type, 'sort_loss'::app.movement_type) then 'waste'
                      when movement.movement_type in ('count_adjustment'::app.movement_type, 'count_compensation'::app.movement_type) then 'count'
                      when legacy_target.id is not null then
                        case legacy_target.movement_type
                          when 'sale'::app.movement_type then 'cogs'
                          when 'sale_reversal'::app.movement_type then 'cogs'
                          when 'waste'::app.movement_type then 'waste'
                          when 'waste_reversal'::app.movement_type then 'waste'
                          when 'sort_loss'::app.movement_type then 'waste'
                          when 'count_adjustment'::app.movement_type then 'count'
                          when 'count_compensation'::app.movement_type then 'count'
                          when 'closed_period'::app.movement_type then
                            case when legacy_target.closed_bucket in ('cogs', 'waste', 'count', 'inventory') then legacy_target.closed_bucket end
                          else null
                        end
                      else null
                    end as bucket,
                    coalesce(split.amount, movement.total_cost) as amount,
                    (
                      split.bucket is null
                      and movement.movement_type = 'closed_period'::app.movement_type
                    ) as is_closed
                ) entry
                left join receipts receipt on receipt.batch_id = revision.cause_batch_id
              where
                revision.shift_id = any (v_page_ids)
              group by
                1,
                2,
                3,
                revision.shift_id
              having
                count(*) filter (
                  where
                    entry.bucket in ('cogs', 'waste', 'count', 'inventory')
                ) > 0
            ),
            events as (
              select
                ledger.cause_kind,
                ledger.cause_id,
                ledger.cause_sort,
                ledger.shift_id,
                ledger.captured_at,
                ledger.source_at,
                ledger.recorded_at,
                ledger.net_sales_difference,
                ledger.cogs_difference,
                ledger.waste_difference,
                ledger.count_difference,
              ledger.inventory_difference
              from
                ledger
              union all
              select
                fact.source_kind,
                fact.source_revision_id::text,
                fact.source_revision_id,
                fact.shift_id,
                fact.captured_at,
                fact.source_at,
                fact.recorded_at,
                fact.net_sales_difference,
                0::numeric(14, 2),
                0::numeric(14, 2),
                0::numeric(14, 2),
      0::numeric(14, 2)
              from
                app.sales_revision_facts fact
              where
                fact.shift_id = any (v_page_ids)
            ),
            rolled as (
              select
                events.cause_kind,
                events.cause_id,
                events.cause_sort,
                events.shift_id,
                events.captured_at,
                events.source_at,
                events.recorded_at,
                events.net_sales_difference,
                events.cogs_difference,
                events.waste_difference,
                events.count_difference,
                events.inventory_difference,
                (
                  events.net_sales_difference - events.cogs_difference - events.waste_difference - events.count_difference
                )::numeric(14, 2) as profit_difference,
                sum(events.net_sales_difference) over shift_order as cumulative_net_sales_difference,
                sum(events.cogs_difference) over shift_order as cumulative_cogs_difference,
                sum(events.waste_difference) over shift_order as cumulative_waste_difference,
                sum(events.count_difference) over shift_order as cumulative_count_difference,
      sum(events.inventory_difference) over shift_order as cumulative_inventory_difference,
                (
                  row_number() over (
                    partition by
                      events.shift_id
                    order by
                      events.captured_at desc,
                      events.cause_sort desc nulls first,
                      events.cause_kind desc,
                      events.cause_id desc
                  ) = 1
                ) as is_latest
              from
                events
              window
                shift_order as (
                  partition by
                    events.shift_id
                  order by
                    events.captured_at,
                    events.cause_sort nulls last,
                    events.cause_kind,
                    events.cause_id rows between unbounded preceding
                    and current row
                )
            )
          select
            rolled.cause_kind,
            rolled.cause_id,
            rolled.cause_sort,
            rolled.shift_id,
            rolled.captured_at,
            rolled.source_at,
            rolled.recorded_at,
            rolled.is_latest,
            rolled.net_sales_difference::numeric(14, 2)::text as net_sales_difference,
            rolled.cogs_difference::numeric(14, 2)::text as cogs_difference,
            rolled.waste_difference::numeric(14, 2)::text as waste_difference,
            rolled.count_difference::numeric(14, 2)::text as count_difference,
            rolled.profit_difference::text as profit_difference,
            rolled.cumulative_net_sales_difference::numeric(14, 2)::text as cumulative_net_sales_difference,
            rolled.cumulative_cogs_difference::numeric(14, 2)::text as cumulative_cogs_difference,
            rolled.cumulative_waste_difference::numeric(14, 2)::text as cumulative_waste_difference,
            rolled.cumulative_count_difference::numeric(14, 2)::text as cumulative_count_difference,
            (
              rolled.cumulative_net_sales_difference - rolled.cumulative_cogs_difference - rolled.cumulative_waste_difference - rolled.cumulative_count_difference
            )::numeric(14, 2)::text as cumulative_profit_difference,
            rolled.inventory_difference::numeric(14, 2)::text as inventory_difference,
            rolled.cumulative_inventory_difference::numeric(14, 2)::text as cumulative_inventory_difference
          from
            rolled
        ) diff
      group by
        diff.shift_id
    ) grouped;

  -- A receipt answers only when it proves the resolver's current result.
  -- Every other order on the page is resolved again.
  v_order_coverage := coalesce(
    app.shift_page_order_coverage (v_page_ids, v_opening),
    '{}'::jsonb
  );

  -- One pass over the page. The shift loop used to repeat each of these scans.
  select
    coalesce(
      pg_catalog.jsonb_object_agg(
        hit.shift_id,
        pg_catalog.jsonb_build_object('covered', hit.covered, 'finished', hit.finished)
      ),
      '{}'::jsonb
    )
  into v_sync_by_shift
  from
    (
      select
        shift.id as shift_id,
        coalesce(pg_catalog.bool_or(probe.covers), false) as covered,
        max(probe.finished_at) filter (
          where
            probe.covers
        ) as finished
      from
        app.pos_shifts shift
        left join lateral (
          select
            cov.finished_at,
            app.sync_coverage_covers_shift (
              cov.orders_scope_applied,
              cov.scope_kind,
              cov.scope_from,
              cov.scope_shift_ids,
              cov.presented_shift_ids,
              cov.legacy_direct,
              shift.id,
              shift.opened_at
            ) as covers
          from
            app.pos_sync_coverage cov
        ) probe on true
      where
        shift.id = any (v_page_ids)
      group by
        shift.id
    ) hit;

  select
    coalesce(
      pg_catalog.jsonb_object_agg(counted.shift_id, counted.n),
      '{}'::jsonb
    )
  into v_open_by_shift
  from
    (
      select
        o.shift_id,
        count(*) as n
      from
        app.pos_orders o
      where
        o.shift_id = any (v_page_ids)
        and o.status = 'active'
        and not o.missing_from_pos
      group by
        o.shift_id
    ) counted;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_pending_by_shift
  from
    (
      select
        settled.shift_id,
        count(distinct candidate.order_id) as n
      from
        (
          select
            event.order_id
          from
            app.accounting_work_events event
          where
            event.processed_at is null
          union
          select
            snap.order_id
          from
            app.accounting_rederive_spans span
            join app.pos_order_snapshots snap on snap.ordered_at >= span.effective_from
            and (
              span.effective_to is null
              or snap.ordered_at < span.effective_to
            )
            and (
              span.cursor_ordered_at is null
              or (snap.ordered_at, snap.order_id) > (span.cursor_ordered_at, span.cursor_order_id)
            )
            and snap.id = (
              select
                input.snapshot_id
              from
                app.pos_cost_inputs input
              where
                input.order_id = snap.order_id
              order by
                input.input_revision desc
              limit
                1
            )
          where
            span.completed_at is null
        ) candidate
        cross join lateral app.order_settlement_shifts (candidate.order_id) settled
      where
        settled.shift_id = any (v_page_ids)
      group by
        settled.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_blocked_by_shift
  from
    (
      select
        settled.shift_id,
        count(*) as n
      from
        app.accounting_work_state state
        cross join lateral app.order_settlement_shifts (state.order_id) settled
      where
        (
          state.last_outcome = 'blocked'
          or state.failed_at is not null
        )
        and settled.shift_id = any (v_page_ids)
      group by
        settled.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_stale_by_shift
  from
    (
      select
        settled.shift_id,
        count(*) as n
      from
        app.order_cost_state state
        join app.order_cost_applications application on application.id = state.latest_application_id
        cross join lateral app.order_settlement_shifts (state.order_id) settled
      where
        state.latest_input_id is not null
        and application.cost_input_id is distinct from state.latest_input_id
        and settled.shift_id = any (v_page_ids)
      group by
        settled.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.payload), '{}'::jsonb)
  into v_incomplete_by_shift
  from
    (
      select
        settled.shift_id,
        pg_catalog.jsonb_build_object(
          'n',
          count(distinct state.order_id),
          'codes',
          coalesce(
            pg_catalog.jsonb_agg(distinct cause.value ->> 'code') filter (
              where
                cause.value ->> 'code' is not null
            ),
            '[]'::jsonb
          )
        ) as payload
      from
        app.order_cost_state state
        join app.order_cost_applications application on application.id = state.latest_application_id
        cross join lateral app.order_settlement_shifts (state.order_id) settled
        left join lateral pg_catalog.jsonb_array_elements(application.causes) as cause (value) on true
      where
        application.disposition = 'incomplete'
        and settled.shift_id = any (v_page_ids)
      group by
        settled.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_tracking_by_shift
  from
    (
      select
        shift.id as shift_id,
        count(*) as n
      from
        app.pos_shifts shift
        join app.stock_items item on item.created_at <= shift.opened_at
      where
        shift.id = any (v_page_ids)
        and exists (
          select
            1
          from
            app.item_tracking_history backfill
          where
            backfill.item_id = item.id
            and backfill.basis = 'backfill'
            and backfill.known_since > shift.opened_at
        )
        and not exists (
          select
            1
          from
            app.item_tracking_history earlier
          where
            earlier.item_id = item.id
            and earlier.known_since <= shift.opened_at
        )
      group by
        shift.id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_unreviewed_by_shift
  from
    (
      select
        o.shift_id,
        count(*) as n
      from
        app.order_disposition_state state
        join app.pos_orders o on o.id = state.order_id
        left join app.order_disposition_events event on event.id = state.event_id
      where
        o.shift_id = any (v_page_ids)
        and state.is_open
        and (
          state.review_reason is not null
          or event.owner_reviewed is not true
        )
      group by
        o.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_preparation_by_shift
  from
    (
      select
        o.shift_id,
        count(*) as n
      from
        app.order_cost_state state
        join app.pos_orders o on o.id = state.order_id
      where
        o.shift_id = any (v_page_ids)
        and exists (
          select
            1
          from
            pg_catalog.jsonb_array_elements(state.causes) as cause (value)
          where
            cause.value ->> 'code' = 'missing_preparation_basis'
        )
      group by
        o.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_refunds_by_shift
  from
    (
      select
        counted.shift_id,
        count(*) as n
      from
        (
          select
            latest.shift_id
          from
            (
              select distinct
                on (revision.shift_id, revision.tx_id) revision.shift_id,
                revision.present,
                revision.tx_type,
                revision.order_id,
                revision.amount
              from
                app.pos_refund_revisions revision
              where
                revision.shift_id = any (v_page_ids)
              order by
                revision.shift_id,
                revision.tx_id,
                revision.id desc
            ) latest
          where
            latest.present
            and latest.tx_type = 3
            and (
              latest.order_id is null
              or latest.amount < 0
            )
          union all
          select
            o.shift_id
          from
            app.order_disposition_state state
            join app.pos_orders o on o.id = state.order_id
          where
            o.shift_id = any (v_page_ids)
            and (
              state.class = 'unresolved_refund'
              or state.review_reason = 'unresolved_refund'
            )
        ) counted
      group by
        counted.shift_id
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.payload), '{}'::jsonb)
  into v_deficit_by_shift
  from
    (
      select
        coalesce(movement.shift_id, attribution.shift_id) as shift_id,
        pg_catalog.jsonb_build_object(
          'n',
          count(*),
          'qty',
          coalesce(sum(deficit.qty_uncovered), 0)
        ) as payload
      from
        app.provisional_deficits deficit
        join app.stock_movements movement on movement.id = deficit.movement_id
        left join app.movement_attributions attribution on attribution.movement_id = movement.id
      where
        deficit.qty_uncovered > 0
        and coalesce(movement.shift_id, attribution.shift_id) = any (v_page_ids)
      group by
        coalesce(movement.shift_id, attribution.shift_id)
    ) hit;

  select
    coalesce(pg_catalog.jsonb_object_agg(hit.shift_id, hit.n), '{}'::jsonb)
  into v_missing_by_shift
  from
    (
      select
        o.shift_id,
        count(*) as n
      from
        app.pos_orders o
      where
        o.shift_id = any (v_page_ids)
        and (
          exists (
            select
              1
            from
              app.order_cost_state state
              cross join lateral pg_catalog.jsonb_array_elements(state.causes) as cause (value)
            where
              state.order_id = o.id
              and cause.value ->> 'code' = 'missing_cost_basis'
          )
          or exists (
            select
              1
            from
              app.accounting_work_state state
            where
              state.order_id = o.id
              and state.last_reason = 'missing_cost_basis'
          )
        )
      group by
        o.shift_id
    ) hit;

  select
    coalesce(
      pg_catalog.jsonb_object_agg(status.month::text, status.complete),
      '{}'::jsonb
    )
  into v_expenses_by_month
  from
    app.month_expense_status status;

  for v_shift in
    select
      shift.id,
      shift.opened_at,
      shift.closed_at,
      shift.is_active
    from
      app.pos_shifts shift
    where
      shift.id = any (v_page_ids)
    order by
      shift.opened_at,
      shift.id
  loop
    v_pack := v_coverage -> v_shift.id;
    v_daily_required := coalesce((v_pack ->> 'daily_required')::integer, 0);
    v_daily_covered := coalesce((v_pack ->> 'daily_covered')::integer, 0);
    v_weekly_required := coalesce((v_pack ->> 'weekly_required')::integer, 0);
    v_weekly_covered := coalesce((v_pack ->> 'weekly_covered')::integer, 0);
    v_anchor_sync := coalesce((v_pack ->> 'anchor_sync')::boolean, true);
    v_daily := coalesce(v_pack -> 'daily', '[]'::jsonb);
    v_weekly := coalesce(v_pack -> 'weekly', '[]'::jsonb);

    v_scope_covered := coalesce(
      (v_sync_by_shift -> v_shift.id ->> 'covered')::boolean,
      false
    );
    v_finished := (v_sync_by_shift -> v_shift.id ->> 'finished')::timestamptz;

    v_budget := case
      when v_shift.opened_at >= pg_catalog.now() - interval '35 days' then interval '1 day'
      else interval '7 days'
    end;

    v_fresh := v_finished is not null
    and v_finished >= pg_catalog.now() - v_budget;

    v_open_orders := coalesce((v_open_by_shift ->> v_shift.id)::integer, 0);

    v_pending := coalesce((v_pending_by_shift ->> v_shift.id)::integer, 0);

    v_blocked := coalesce((v_blocked_by_shift ->> v_shift.id)::integer, 0);
    v_stale := coalesce((v_stale_by_shift ->> v_shift.id)::integer, 0);
    v_incomplete := coalesce((v_incomplete_by_shift -> v_shift.id ->> 'n')::integer, 0);

    select
      coalesce(pg_catalog.array_agg(code.value), '{}'::text[])
    into v_incomplete_codes
    from
      pg_catalog.jsonb_array_elements_text(
        coalesce(v_incomplete_by_shift -> v_shift.id -> 'codes', '[]'::jsonb)
      ) as code (value);

    v_tracking := coalesce((v_tracking_by_shift ->> v_shift.id)::integer, 0);
    v_unreviewed := coalesce((v_unreviewed_by_shift ->> v_shift.id)::integer, 0);
    v_preparation := coalesce((v_preparation_by_shift ->> v_shift.id)::integer, 0);
    v_refunds := coalesce((v_refunds_by_shift ->> v_shift.id)::integer, 0);
    v_deficit_count := coalesce((v_deficit_by_shift -> v_shift.id ->> 'n')::integer, 0);
    v_deficit_qty := coalesce((v_deficit_by_shift -> v_shift.id ->> 'qty')::numeric, 0);
    v_missing_cost := coalesce((v_missing_by_shift ->> v_shift.id)::integer, 0);

    -- Line coverage follows each line's own ready or exception status.
    -- An unresolved order does not zero the lines that are already eligible.
    v_orders_denom := coalesce((v_order_coverage -> v_shift.id ->> 'orders_denom')::integer, 0);
    v_orders_covered := coalesce((v_order_coverage -> v_shift.id ->> 'orders_covered')::integer, 0);
    v_lines_denom := coalesce((v_order_coverage -> v_shift.id ->> 'lines_denom')::integer, 0);
    v_lines_covered := coalesce((v_order_coverage -> v_shift.id ->> 'lines_covered')::integer, 0);

    v_month := pg_catalog.date_trunc(
      'month',
      (v_shift.opened_at at time zone 'Africa/Cairo')
    )::date;

    v_expenses := coalesce(
      (v_expenses_by_month ->> v_month::text)::boolean,
      false
    );

    v_causes := '{}'::text[];

    if v_shift.closed_at is null
    or v_shift.is_active then
      v_causes := v_causes || array['shift_open']::text[];
    end if;

    if v_open_orders > 0 then
      v_causes := v_causes || array['open_orders']::text[];
    end if;

    if not v_scope_covered then
      v_causes := v_causes || array['sync_scope_not_covered']::text[];
    end if;

    if v_scope_covered
    and not v_fresh then
      v_causes := v_causes || array['sync_stale']::text[];
    end if;

    if v_pending > 0 then
      v_causes := v_causes || array['pending_applications']::text[];
    end if;

    if v_blocked > 0 then
      v_causes := v_causes || array['blocked_applications']::text[];
    end if;

    if v_stale > 0 then
      v_causes := v_causes || array['stale_applications']::text[];
    end if;

    if v_tracking > 0 then
      v_causes := v_causes || array['tracking_unknown']::text[];
    end if;

    if v_incomplete > 0 then
      v_causes := v_causes || array['incomplete_application']::text[];

      select
        coalesce(pg_catalog.array_agg(extra.code), '{}'::text[])
      into v_extra
      from
        (
          select distinct
            code
          from
            pg_catalog.unnest(coalesce(v_incomplete_codes, '{}'::text[])) as code
          where
            code is not null
            and code <> all (v_causes)
        ) extra;

      v_causes := v_causes || coalesce(v_extra, '{}'::text[]);
    end if;

    if v_unreviewed > 0 then
      v_causes := v_causes || array['unreviewed_decisions']::text[];
    end if;

    if v_preparation > 0 then
      v_causes := v_causes || array['unresolved_preparation']::text[];
    end if;

    if v_refunds > 0 then
      v_causes := v_causes || array['unresolved_refund_attribution']::text[];
    end if;

    if v_deficit_count > 0 then
      v_causes := v_causes || array['provisional_deficits']::text[];
    end if;

    if v_missing_cost > 0 then
      v_causes := v_causes || array['missing_cost_basis']::text[];
    end if;

    if v_orders_denom > v_orders_covered
    or v_lines_denom > v_lines_covered then
      v_causes := v_causes || array['order_coverage_incomplete']::text[];
    end if;

    if not v_anchor_sync then
      v_causes := v_causes || array['count_sync_scope_not_covered']::text[];
    end if;

    if pg_catalog.cardinality(v_causes) > 0 then
      v_label := 'ناقص';
    elsif v_daily_required > v_daily_covered then
      v_label := 'تقديري';
    elsif v_weekly_required > v_weekly_covered
    or not v_expenses then
      v_label := 'السمك مقفول';
    else
      v_label := 'مقفول نهائي';
    end if;

    v_history := coalesce(v_page_revisions -> v_shift.id, '[]'::jsonb);
    v_revised := pg_catalog.jsonb_typeof (v_history) = 'array'
    and pg_catalog.jsonb_array_length (v_history) > 0;
    v_latest := null;
    v_cumulative := null;

    select
      pg_catalog.jsonb_build_object(
        'net_sales_difference',
        picked.value ->> 'net_sales_difference',
        'cogs_difference',
        picked.value ->> 'cogs_difference',
        'waste_difference',
        picked.value ->> 'waste_difference',
        'count_difference',
        picked.value ->> 'count_difference',
        'inventory_difference',
        picked.value ->> 'inventory_difference',
        'profit_difference',
        picked.value ->> 'profit_difference'
      ),
      pg_catalog.jsonb_build_object(
        'net_sales_difference',
        picked.value ->> 'cumulative_net_sales_difference',
        'cogs_difference',
        picked.value ->> 'cumulative_cogs_difference',
        'waste_difference',
        picked.value ->> 'cumulative_waste_difference',
        'count_difference',
        picked.value ->> 'cumulative_count_difference',
        'inventory_difference',
        picked.value ->> 'cumulative_inventory_difference',
        'profit_difference',
        picked.value ->> 'cumulative_profit_difference'
      )
    into
      v_latest,
      v_cumulative
    from
      (
        select
          elem.value
        from
          pg_catalog.jsonb_array_elements(v_history) as elem (value)
        where
          (elem.value ->> 'is_latest')::boolean
        limit
          1
      ) picked;

    v_latest := coalesce(v_latest, v_zero);
    v_cumulative := coalesce(v_cumulative, v_zero);

    return next pg_catalog.jsonb_build_object(
      'shift_id',
      v_shift.id,
      'opened_at',
      app.costing_timestamptz_text (v_shift.opened_at),
      'closed_at',
      app.costing_timestamptz_text (v_shift.closed_at),
      'status_label',
      v_label,
      'revised',
      v_revised,
      'causes',
      to_jsonb(v_causes),
      'shift_open',
      v_shift.closed_at is null
      or v_shift.is_active,
      'open_order_count',
      v_open_orders,
      'completed_orders_covered',
      v_orders_covered::text,
      'completed_orders_denominator',
      v_orders_denom::text,
      'completed_lines_covered',
      v_lines_covered::text,
      'completed_lines_denominator',
      v_lines_denom::text,
      'pending_applications',
      v_pending,
      'incomplete_applications',
      v_incomplete,
      'tracking_unknown_items',
      v_tracking,
      'stale_applications',
      v_stale,
      'blocked_applications',
      v_blocked,
      'unreviewed_decisions',
      v_unreviewed,
      'unresolved_preparation',
      v_preparation,
      'unresolved_refund_attribution',
      v_refunds,
      'provisional_deficit_count',
      v_deficit_count,
      'provisional_deficit_qty',
      pg_catalog.trim_scale (v_deficit_qty)::text,
      'sync_scope_covered',
      v_scope_covered,
      'sync_fresh',
      v_fresh,
      'sync_due',
      (not v_scope_covered)
      or (not v_fresh),
      'count_sync_scope_covered',
      v_anchor_sync,
      'daily_required',
      v_daily_required,
      'daily_covered',
      v_daily_covered,
      'weekly_required',
      v_weekly_required,
      'weekly_covered',
      v_weekly_covered,
      'daily_due',
      v_daily_required > v_daily_covered,
      'weekly_due',
      v_weekly_required > v_weekly_covered,
      'expenses_confirmed',
      v_expenses,
      'expense_month',
      to_char(v_month, 'YYYY-MM-DD'),
      'daily_roster',
      v_daily,
      'weekly_roster',
      v_weekly,
      'latest_difference',
      v_latest,
      'cumulative_difference',
      v_cumulative,
      'revisions',
      v_history
    );
  end loop;

  return;
end;
$$;

select
  app.rebuild_accounting_queue ();

-- A deficit from before the window is carried by a closed_period row at the
-- inflow. An in-window deficit keeps the cost adjustment. Base:
-- 20261108010000_outflow_reversals.sql.
create function app.current_accounting_posting () returns app.accounting_runs language plpgsql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_run_id bigint;
  v_run app.accounting_runs;
begin
  select
    ctx.posting_run_id
  into v_run_id
  from
    ledger_scratch.accounting_run_context ctx
  where
    ctx.backend_pid = pg_catalog.pg_backend_pid()
    and ctx.xact_id = pg_catalog.pg_current_xact_id_if_assigned()
    and ctx.active;

  if v_run_id is null then
    return null;
  end if;

  select
    r.*
  into v_run
  from
    app.accounting_runs r
  where
    r.id = v_run_id;

  return v_run;
end;
$$;

-- The loaded marker protects certified history. The existing activation
-- backfill remains the compatibility path until its claim moves into the run.
create function app.replay_keeps_certified_piece (p_item uuid, p_at timestamptz) returns boolean language sql stable security definer
set
  search_path = '' as $$
  select p_at < app.restatement_window_start ()
    and not exists (select 1 from ledger_scratch.replay_resume r
      where r.item_id = p_item and r.checkpoint_id is not null)
    and (not exists (select 1 from app.inventory_activation)
      or exists (select 1 from app.activation_history_loaded));
$$;

revoke all on function app.replay_keeps_certified_piece (uuid, timestamptz)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.open_accounting_posting (
  p_entry text,
  p_cause uuid,
  p_source_kind text default null,
  p_source_id text default null,
  p_waste_reason text default null,
  p_report_class text default null
) returns uuid language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_token uuid;
  v_run_id bigint;
begin
  if (app.current_accounting_posting()).id is not null then
    return null;
  end if;

  if p_entry is distinct from 'replay_execute'
  and pg_catalog.pg_relation_size('ledger_scratch.recompute_effect'::regclass) > 0 then
    delete from ledger_scratch.recompute_effect where movement_id is not null;
  end if;

  v_token := app.accounting_run_enter(p_entry);
  update ledger_scratch.accounting_run_context ctx set phase = 'stage'
  where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id()
    and ctx.phase = 'authorize' and ctx.run_token = v_token;
  insert into app.accounting_runs (cause_id, entry_point, t_change, window_start)
  select coalesce(p_cause, gen_random_uuid()), ctx.entry_point, ctx.t_change, ctx.window_start
  from ledger_scratch.accounting_run_context ctx
  where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id()
  returning id into strict v_run_id;

  update ledger_scratch.accounting_run_context ctx
  set posting_run_id = v_run_id, source_kind = p_source_kind, source_id = p_source_id,
    waste_reason = p_waste_reason, report_class = p_report_class, phase = 'materialize'
  where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id()
    and ctx.phase = 'stage' and ctx.run_token = v_token;
  return v_token;
end;
$$;

create function app.confirm_accounting_posting () returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
begin
  update ledger_scratch.accounting_run_context ctx set phase = 'confirm'
  where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id_if_assigned()
    and ctx.posting_run_id is not null and ctx.phase = 'materialize';
end;
$$;

create function app.capture_accounting_posting () returns trigger language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_run_id bigint;
  v_already_captured boolean;
  v_start jsonb;
begin
  select ctx.posting_run_id, ctx.starting_balances ? new.item_id::text
  into v_run_id, v_already_captured
  from ledger_scratch.accounting_run_context ctx
  where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id_if_assigned() and ctx.active;

  if v_run_id is null then
    return new;
  end if;

  if new.accounting_run_id is not null and new.accounting_run_id <> v_run_id then
    raise exception 'movement does not belong to the current accounting run' using errcode = '23514';
  end if;
  new.accounting_run_id := v_run_id;

  if not v_already_captured then
    select jsonb_build_array(b.on_hand_qty, b.on_hand_value) into v_start
    from app.item_balances b where b.item_id = new.item_id;

    update ledger_scratch.accounting_run_context ctx
    set starting_balances = ctx.starting_balances || jsonb_build_object(new.item_id::text, coalesce(v_start, '[0,0]'::jsonb))
    where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id()
      and not (ctx.starting_balances ? new.item_id::text);
  end if;

  return new;
end;
$$;

create trigger trg_stock_movements_accounting_posting
before insert on app.stock_movements for each row
execute function app.capture_accounting_posting ();

create function app.validate_accounting_posting (p_run_id bigint) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
begin
  if exists (
    select 1 from app.deficit_settlement_events e where e.run_id = p_run_id
  ) and exists (
    with events as materialized (
      select e.id, e.delta_b_total, e.delta_c_total
      from app.deficit_settlement_events e where e.run_id = p_run_id
    ), booked as (
      select e.id as event_id, m.posting_bucket as bucket, m.posting_waste_reason as waste_reason,
        m.posting_report_class as report_class, m.settlement_locus as locus, m.total_cost as amount
      from events e
      join lateral (
        select m.posting_bucket, m.posting_waste_reason, m.posting_report_class, m.settlement_locus, m.total_cost
        from app.stock_movements m
        where m.settlement_event_id = e.id and m.settlement_event_id is not null
        offset 0
      ) m on true
      union all
      select e.id, s.bucket, s.waste_reason, s.report_class, 'deficit', s.amount
      from events e
      join lateral (
        select s.bucket, s.waste_reason, s.report_class, s.amount
        from app.reversal_settlement_splits s
        where s.settlement_event_id = e.id and s.settlement_event_id is not null
        offset 0
      ) s on true
    ), differences as (
      select b.*, b.amount as variance from booked b
      union all
      select e.id, d.bucket, d.waste_reason, d.report_class, d.locus, d.delta_amount, -d.delta_amount
      from events e
      join lateral (
        select d.bucket, d.waste_reason, d.report_class, d.locus, d.delta_amount
        from app.deficit_settlement_event_deltas d
        where d.event_id = e.id
        offset 0
      ) d on true
    )
    select 1
    from differences d
    group by d.event_id, d.bucket, d.waste_reason, d.report_class, d.locus
    having sum(d.variance) <> 0
    union all
    select 1
    from events e left join lateral (
      select d.locus, d.delta_amount
      from app.deficit_settlement_event_deltas d
      where d.event_id = e.id
      offset 0
    ) d on true
    group by e.id, e.delta_b_total, e.delta_c_total
    having coalesce(sum(d.delta_amount) filter (where d.locus = 'deficit'), 0) <> e.delta_b_total
      or coalesce(sum(d.delta_amount) filter (where d.locus = 'inflow'), 0) <> e.delta_c_total
  ) then
    raise exception 'settlement event deltas do not match postings and splits by class and locus'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from app.stock_movements rev
    where rev.accounting_run_id = p_run_id
      and rev.accounting_run_id is not null
      and rev.reverses_movement_id is not null
  ) and exists (
    select rev.id
    from app.stock_movements rev
    left join app.reversal_settlement_splits split on split.reversal_movement_id = rev.id
    where rev.accounting_run_id = p_run_id and rev.accounting_run_id is not null and rev.reverses_movement_id is not null
    group by rev.id, rev.quantity, rev.total_cost
    having count(*) filter (where split.split_kind = 'base') <> 1
      or sum(split.quantity) is distinct from rev.quantity
      or sum(split.amount) is distinct from rev.total_cost
  ) then
    raise exception 'reversal splits do not reconcile to the physical reversal'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from app.stock_movements sm
    where sm.accounting_run_id = p_run_id
      and sm.accounting_run_id is not null
      and (
        sm.reverses_movement_id is not null
        or (
          sm.movement_type = 'cost_adjustment'::app.movement_type
          and sm.adjusts_movement_id is not null
        )
      )
  ) and exists (
    with touched_revs as materialized (
      select distinct u.rev_id
      from (
        select rev.id as rev_id
        from app.stock_movements rev
        where rev.accounting_run_id = p_run_id
          and rev.accounting_run_id is not null
          and rev.reverses_movement_id is not null
        union all
        select r1.id as rev_id
        from app.stock_movements ca
        join app.stock_movements r1 on r1.id = ca.adjusts_movement_id
        where ca.accounting_run_id = p_run_id
          and ca.accounting_run_id is not null
          and ca.movement_type = 'cost_adjustment'::app.movement_type
          and ca.adjusts_movement_id is not null
          and r1.reverses_movement_id is not null
        union all
        select r2.id as rev_id
        from app.stock_movements ca
        join app.stock_movements r2 on r2.reverses_movement_id = ca.adjusts_movement_id
        where ca.accounting_run_id = p_run_id
          and ca.accounting_run_id is not null
          and ca.movement_type = 'cost_adjustment'::app.movement_type
          and ca.adjusts_movement_id is not null
          and r2.reverses_movement_id is not null
      ) u
    )
    select 1
    from touched_revs tr
    join app.stock_movements rev on rev.id = tr.rev_id
    join app.stock_movements target on target.id = rev.reverses_movement_id
    where target.quantity + rev.quantity <> 0
       or target.total_cost + rev.total_cost
          + coalesce(
            (
              select sum(ca.total_cost)
              from app.stock_movements ca
              where ca.movement_type = 'cost_adjustment'::app.movement_type
                and ca.adjusts_movement_id is not null
                and ca.adjusts_movement_id = target.id
            ),
            0
          )
          + coalesce(
            (
              select sum(ca.total_cost)
              from app.stock_movements ca
              where ca.movement_type = 'cost_adjustment'::app.movement_type
                and ca.adjusts_movement_id is not null
                and ca.adjusts_movement_id = rev.id
            ),
            0
          ) <> 0
  ) then
    raise exception 'reversal does not cancel its target movement and cost adjustments'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from app.stock_movements sm
    where sm.accounting_run_id = p_run_id
      and sm.accounting_run_id is not null
      and sm.dependent_operation_id is not null
  ) then
    if exists (
      with touched as materialized (
        select distinct sm.dependent_operation_id as op_id
        from app.stock_movements sm
        where sm.accounting_run_id = p_run_id
          and sm.accounting_run_id is not null
          and sm.dependent_operation_id is not null
      )
      select h.id
      from touched t
      join app.dependent_operation_heads h on h.id = t.op_id
      join lateral (
        select coalesce(sum(m.quantity), 0) as qty, coalesce(sum(m.total_cost), 0) as amt
        from app.stock_movements m
        where m.dependent_operation_id = h.id and m.dependent_operation_id is not null
        offset 0
      ) totals on true
      where h.operation_kind = 'reclassification'
        and (totals.qty <> 0 or totals.amt <> 0)
    ) then
      raise exception 'dependent reclassification postings do not conserve zero stock quantity and value'
        using errcode = '23514';
    end if;

    if exists (
      with touched as materialized (
        select distinct sm.dependent_operation_id as op_id
        from app.stock_movements sm
        where sm.accounting_run_id = p_run_id
          and sm.accounting_run_id is not null
          and sm.dependent_operation_id is not null
      ), booked as (
        select
          m.dependent_operation_id as op_id,
          m.posting_bucket as bucket,
          m.posting_waste_reason as waste_reason,
          m.posting_report_class as report_class,
          coalesce(sum(m.total_cost) filter (where m.dependent_role = 'effective_receipt'), 0) as receipt_amt,
          coalesce(sum(m.total_cost) filter (where m.dependent_role = 'signed_source' and m.dependent_mode = 'original_key'), 0) as orig_src_amt,
          coalesce(sum(m.total_cost) filter (where m.dependent_role = 'signed_source' and m.dependent_mode = 'current_date_source'), 0) as curr_src_amt,
          coalesce(sum(m.total_cost) filter (where m.dependent_role in ('reclass_out', 'reclass_in') and m.dependent_mode = 'original_key'), 0) as orig_reclass_amt,
          coalesce(sum(m.total_cost) filter (where m.dependent_role in ('reclass_out', 'reclass_in') and m.dependent_mode = 'current_date_reclass'), 0) as curr_reclass_amt,
          coalesce(sum(m.total_cost) filter (where m.dependent_role = 'cap_allocation' and m.dependent_mode = 'cap_offset'), 0) as cap_amt,
          coalesce(sum(m.total_cost) filter (where m.dependent_role = 'cap_allocation' and m.dependent_mode = 'current_date_cap_offset'), 0) as curr_cap_amt
        from touched t
        join lateral (
          select m.*
          from app.stock_movements m
          where m.dependent_operation_id = t.op_id and m.dependent_operation_id is not null
          offset 0
        ) m on true
        group by m.dependent_operation_id, m.posting_bucket, m.posting_waste_reason, m.posting_report_class
      ), stored as (
        select
          c.operation_id as op_id,
          c.bucket,
          c.waste_reason,
          c.report_class,
          c.posted_receipt_amount as receipt_amt,
          c.posted_original_source_amount as orig_src_amt,
          c.posted_current_date_source_amount as curr_src_amt,
          c.posted_original_reclass_amount as orig_reclass_amt,
          c.posted_current_date_reclass_amount as curr_reclass_amt,
          c.posted_cap_amount as cap_amt,
          c.posted_current_date_cap_amount as curr_cap_amt
        from touched t
        join app.dependent_operation_class_amounts c on c.operation_id = t.op_id
      )
      select 1
      from booked b
      full join stored s
        on b.op_id = s.op_id
       and b.bucket = s.bucket
       and b.waste_reason is not distinct from s.waste_reason
       and b.report_class is not distinct from s.report_class
      where coalesce(b.receipt_amt, 0) <> coalesce(s.receipt_amt, 0)
         or coalesce(b.orig_src_amt, 0) <> coalesce(s.orig_src_amt, 0)
         or coalesce(b.curr_src_amt, 0) <> coalesce(s.curr_src_amt, 0)
         or coalesce(b.orig_reclass_amt, 0) <> coalesce(s.orig_reclass_amt, 0)
         or coalesce(b.curr_reclass_amt, 0) <> coalesce(s.curr_reclass_amt, 0)
         or coalesce(b.cap_amt, 0) <> coalesce(s.cap_amt, 0)
         or coalesce(b.curr_cap_amt, 0) <> coalesce(s.curr_cap_amt, 0)
    ) then
      raise exception 'dependent operation class amounts do not match linked postings by mode'
        using errcode = '23514';
    end if;

    if exists (
      with touched as materialized (
        select distinct sm.dependent_operation_id as op_id
        from app.stock_movements sm
        where sm.accounting_run_id = p_run_id
          and sm.accounting_run_id is not null
          and sm.dependent_operation_id is not null
      )
      select h.id
      from touched t
      join app.dependent_operation_heads h on h.id = t.op_id
      left join app.dependent_operation_class_amounts c on c.operation_id = h.id
      where h.operation_kind = 'return'
      group by h.id, h.effective_receipt_credit, h.original_signed_source_credit, h.cap_allocation
      having coalesce(sum(c.posted_receipt_amount), 0) <> h.effective_receipt_credit
         or coalesce(sum(c.posted_original_source_amount), 0) <> h.original_signed_source_credit
         or coalesce(sum(c.posted_cap_amount), 0) <> h.cap_allocation
    ) then
      raise exception 'dependent return head totals do not match class amounts'
        using errcode = '23514';
    end if;
  end if;
end;
$$;

revoke all on function app.validate_accounting_posting (bigint)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.finish_accounting_posting (p_token uuid) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_context ledger_scratch.accounting_run_context;
  v_run app.accounting_runs;
  v_mismatch jsonb;
begin
  if p_token is null then
    return;
  end if;

  perform app.confirm_accounting_posting ();
  select ctx.* into strict v_context
  from ledger_scratch.accounting_run_context ctx
  where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id()
    and ctx.run_token = p_token;

  if v_context.entry_point not in ('replay_execute', 'finish_closed_cause') then
    select jsonb_build_array(start.item, start.balance, delta.quantity, delta.value,
      finish.on_hand_qty, finish.on_hand_value)
    into v_mismatch
    from jsonb_each(v_context.starting_balances) start(item, balance)
    left join lateral (
      select b.on_hand_qty, b.on_hand_value
      from app.item_balances b
      where b.item_id = start.item::uuid
      limit 1
    ) finish on true
    cross join lateral (
      select coalesce(sum(sm.quantity), 0) as quantity, coalesce(sum(sm.total_cost), 0) as value
      from app.stock_movements sm
      where sm.accounting_run_id = v_context.posting_run_id and sm.accounting_run_id is not null and sm.item_id = start.item::uuid
    ) delta
    where ((start.balance ->> 0)::numeric + delta.quantity) is distinct from finish.on_hand_qty
       or ((start.balance ->> 1)::numeric + delta.value) is distinct from finish.on_hand_value
    limit 1;

    if v_mismatch is not null then
      raise exception 'accounting run does not conserve starting balance and posted movements'
        using errcode = '23514', detail = v_mismatch::text;
    end if;
  end if;

  select r.* into strict v_run
  from app.accounting_runs r
  where r.id = v_context.posting_run_id;

  perform app.validate_accounting_posting(v_context.posting_run_id);
  perform app.refresh_accounting_posting_heads(
    v_run, array(
    select item::uuid from jsonb_object_keys(v_context.starting_balances) k(item)
  ));

  set constraints app.accounting_piece_keys_count_line_fk immediate;
  set constraints app.accounting_piece_keys_count_line_fk deferred;
  update ledger_scratch.accounting_run_context ctx set phase = 'publish'
  where ctx.backend_pid = v_context.backend_pid and ctx.xact_id = v_context.xact_id
    and ctx.phase = 'confirm' and ctx.run_token = p_token;

  if not found then
    raise exception 'accounting posting was not confirmed' using errcode = '55000';
  end if;

  update ledger_scratch.accounting_run_context ctx
  set active = false, posting_run_id = null, source_kind = null, source_id = null,
    waste_reason = null, report_class = null, starting_balances = '{}'::jsonb,
    unwind_used_events = '{}'::bigint[], unwind_used_ops = '{}'::bigint[]
  where ctx.backend_pid = v_context.backend_pid and ctx.xact_id = v_context.xact_id
    and ctx.phase = 'publish' and ctx.run_token = p_token;
end;
$$;

revoke all on function app.current_accounting_posting (),
app.open_accounting_posting (text, uuid, text, text, text, text),
app.confirm_accounting_posting (),
app.capture_accounting_posting (),
app.finish_accounting_posting (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.settlement_slice (
  p_available_qty numeric,
  p_available_value numeric,
  p_uncovered_qty numeric,
  p_uncovered_value numeric
) returns table (
  quantity numeric,
  provisional_value numeric,
  inflow_value numeric
) language sql immutable strict
set
  search_path = '' as $$
  select
    slice.quantity,
    case when slice.quantity = p_uncovered_qty then p_uncovered_value
      else pg_catalog.round(p_uncovered_value * slice.quantity / p_uncovered_qty, 2) end,
    case when slice.quantity = p_available_qty then p_available_value
      else pg_catalog.round(p_available_value * slice.quantity / p_available_qty, 2) end
  from (select least(p_available_qty, p_uncovered_qty) as quantity) slice;
$$;

create function app.settlement_movement_piece (p_movement_id bigint) returns app.accounting_piece_keys language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_piece app.accounting_piece_keys;
  v_count_id uuid;
  v_line_no integer;
  v_sm_item uuid;
  v_sm_batch uuid;
  v_sm_type app.movement_type;
begin
  if p_movement_id < 0 then
    select a.count_id, a.line_no into strict v_count_id, v_line_no
    from ledger_scratch.recompute_anchor a
    where a.anchor_ord = -p_movement_id;

    select k.* into strict v_piece
    from app.accounting_piece_keys k
    where k.count_id = v_count_id and k.count_line_no = v_line_no;
    return v_piece;
  end if;

  select p.* into v_piece
  from app.accounting_piece_keys p
  where p.movement_id = p_movement_id;

  if found then
    return v_piece;
  end if;

  select s.count_id, s.line_no into v_count_id, v_line_no
  from app.stock_count_postings s
  where s.movement_id = p_movement_id;

  if found then
    select k.* into v_piece
    from app.accounting_piece_keys k
    where k.count_id = v_count_id and k.count_line_no = v_line_no;

    if found then
      return v_piece;
    end if;
  end if;

  select sm.item_id, sm.batch_id, sm.movement_type
  into v_sm_item, v_sm_batch, v_sm_type
  from app.stock_movements sm
  where sm.id = p_movement_id;

  if v_sm_type = 'count_adjustment' and v_sm_batch is not null then
    select k.* into v_piece
    from app.accounting_piece_keys k
    where k.count_id = v_sm_batch and k.item_id = v_sm_item;

    if found then
      return v_piece;
    end if;
  end if;

  if v_sm_type in (
    'purchase'::app.movement_type,
    'opening'::app.movement_type,
    'sort_in'::app.movement_type,
    'sort_out'::app.movement_type,
    'sort_loss'::app.movement_type
  ) then
    insert into app.accounting_piece_keys (
      item_id, origin_kind, movement_id, occurred_at, ord_class,
      event_position, piece_position, tie_breaker, source_kind, source_id,
      initial_bucket, initial_waste_reason, initial_report_class
    )
    select
      sm.item_id, 'movement', sm.id, sm.occurred_at, 0,
      coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0), sm.id,
      coalesce(nullif(sm.source_type, ''), 'movement'),
      coalesce(nullif(sm.source_id, ''), sm.id::text),
      coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(sm.movement_type), 'inventory'),
      sm.posting_waste_reason,
      sm.posting_report_class
    from app.stock_movements sm
    where sm.id = p_movement_id
    returning * into strict v_piece;
  else
    insert into app.accounting_piece_keys (
      item_id, origin_kind, movement_id, occurred_at, ord_class,
      event_position, piece_position, tie_breaker, source_kind, source_id,
      initial_bucket, initial_waste_reason, initial_report_class
    )
    select
      sm.item_id, 'movement', sm.id, sm.occurred_at, 0,
      coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0), sm.id,
      coalesce(src.source_kind, ctx.source_kind, case when ord.order_id is not null then 'order'
        when waste.root_id is not null then 'waste' end, nullif(sm.source_type, ''), 'movement'),
      coalesce(src.source_id, ctx.source_id,
        ord.order_id, waste.root_id::text, nullif(sm.source_id, ''), sm.id::text),
      coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(sm.movement_type), 'inventory'),
      coalesce(sm.posting_waste_reason, src.reason_code, ctx.waste_reason, waste.reason_code),
      coalesce(
        sm.posting_report_class,
        src.report_class,
        ctx.report_class,
        case
          when waste.reason_code is not null then 'manual'
          when ord.order_id is not null and sm.movement_type = 'waste' then 'prepared_waste'
        end
      )
    from app.stock_movements sm
    left join app.closed_period_sources src on src.movement_id = sm.id
    left join lateral (
      select link.order_id
      from app.order_cost_movement_links link
      where link.movement_id = sm.id
      order by link.order_id
      limit 1
    ) ord on true
    left join ledger_scratch.accounting_run_context ctx on ctx.posting_run_id = sm.accounting_run_id
      and ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id_if_assigned()
      and sm.movement_type in ('sale', 'waste')
    left join lateral (
      select app.waste_document_root(member.document_id) as root_id, doc.reason_code
      from app.waste_line_movements member
      join app.waste_documents doc on doc.id = member.document_id
      where member.movement_id = sm.id
      limit 1
    ) waste on true
    where sm.id = p_movement_id
    returning * into strict v_piece;
  end if;
  return v_piece;
end;
$$;

create function app.refresh_accounting_posting_heads (p_run app.accounting_runs, p_items uuid[]) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_movement bigint;
  v_piece_id bigint;
  v_members bigint[];
  v_piece app.accounting_piece_keys;
  v_piece_ids bigint[] := '{}'::bigint[];
  v_extra bigint[];
  v_phys_qty numeric(20, 6);
  v_phys_val numeric(14, 2);
  v_has_prov boolean;
  v_has_null_run boolean;
  v_has_legacy_mem boolean;
  v_is_reversed boolean;
  v_base_adj numeric(14, 2);
  v_eff_val numeric(14, 2);
  v_eff_b numeric(14, 2);
  v_eff_c numeric(14, 2);
  v_res_qty numeric(20, 6);
  v_res_val numeric(14, 2);
  v_cov_qty numeric(20, 6);
  v_cov_val numeric(14, 2);
  v_walked_qty numeric(20, 6);
  v_walked_val numeric(14, 2);
  v_prev_qty numeric(20, 6);
  v_prev_val numeric(14, 2);
  v_has_uncertified boolean;
  v_open_qty numeric(20, 6);
  v_open_val numeric(14, 2);
begin
  if p_items is null then
    return;
  end if;

  for v_movement in
    select sm.id
    from app.stock_movements sm
    where sm.accounting_run_id = p_run.id and sm.accounting_run_id is not null
      and sm.quantity <> 0 and sm.reverses_movement_id is null
    union
    select sm.adjusts_movement_id
    from app.stock_movements sm
    where sm.accounting_run_id = p_run.id and sm.accounting_run_id is not null
      and sm.adjusts_movement_id is not null

  loop
    perform app.settlement_movement_piece(v_movement);
  end loop;

  -- Collect only the pieces touched by this posting run (O(touched), never
  -- scanning all open deficits on an item) and keep open_deficit_queue +
  -- movement_value_heads aligned for every touched piece.
  v_piece_ids := '{}'::bigint[];

  select coalesce(array_agg(distinct k.id), '{}'::bigint[])
  into v_extra
  from (
    select sm.id, sm.adjusts_movement_id, sm.reverses_movement_id
    from app.stock_movements sm
    where sm.accounting_run_id = p_run.id and sm.accounting_run_id is not null
  ) sm
  cross join lateral (
    select k.id from app.accounting_piece_keys k where k.movement_id = sm.id
    union all
    select k.id from app.accounting_piece_keys k where sm.adjusts_movement_id is not null and k.movement_id = sm.adjusts_movement_id
    union all
    select k.id from app.accounting_piece_keys k where sm.reverses_movement_id is not null and k.movement_id = sm.reverses_movement_id
  ) k;
  if coalesce(pg_catalog.cardinality(v_extra), 0) > 0 then
    v_piece_ids := v_piece_ids || v_extra;
  end if;

  if p_run.entry_point = 'record_count' then
    select coalesce(array_agg(k.id), '{}'::bigint[])
    into v_extra
    from app.accounting_piece_keys k
    where k.count_id = p_run.cause_id and k.count_id is not null;
    if coalesce(pg_catalog.cardinality(v_extra), 0) > 0 then
      v_piece_ids := v_piece_ids || v_extra;
    end if;
  end if;

  if exists (
    select 1
    from app.stock_movements sm
    join app.stock_count_postings member on member.movement_id = coalesce(sm.adjusts_movement_id, sm.id)
    where sm.accounting_run_id = p_run.id and sm.accounting_run_id is not null
    limit 1
  ) then
    select coalesce(array_agg(distinct k.id), '{}'::bigint[])
    into v_extra
    from app.stock_movements sm
    join app.stock_count_postings member on member.movement_id = coalesce(sm.adjusts_movement_id, sm.id)
    join app.accounting_piece_keys k
      on k.count_id = member.count_id and k.count_line_no = member.line_no
    where sm.accounting_run_id = p_run.id and sm.accounting_run_id is not null;
    if coalesce(pg_catalog.cardinality(v_extra), 0) > 0 then
      v_piece_ids := v_piece_ids || v_extra;
    end if;
  end if;

  if exists (
    select 1 from app.deficit_settlement_events e where e.run_id = p_run.id limit 1
  ) then
    select coalesce(array_agg(distinct key.piece_id), '{}'::bigint[])
    into v_extra
    from app.deficit_settlement_events e
    join app.deficit_settlements pair on pair.id = e.settlement_id
    cross join lateral (values (pair.deficit_piece_id), (pair.inflow_piece_id)) key (piece_id)
    where e.run_id = p_run.id;
    if coalesce(pg_catalog.cardinality(v_extra), 0) > 0 then
      v_piece_ids := v_piece_ids || v_extra;
    end if;
  end if;

  if exists (
    select 1 from ledger_scratch.recompute_effect fx where fx.opened_deficit_qty is not null limit 1
  ) then
    with fx as materialized (
      select fx.movement_id
      from ledger_scratch.recompute_effect fx
      where fx.opened_deficit_qty is not null
    ),
    pieces as materialized (
      select k.id
      from fx
      join lateral (
        select k.id
        from app.accounting_piece_keys k
        where k.movement_id = fx.movement_id
        limit 1
      ) k on true
    )
    select coalesce(array_agg(distinct p.id), '{}'::bigint[])
    into v_extra
    from pieces p
    where not exists (
      select 1
      from app.movement_value_heads h
      where h.piece_id = p.id
    );
    if coalesce(pg_catalog.cardinality(v_extra), 0) > 0 then
      v_piece_ids := v_piece_ids || v_extra;
    end if;
  end if;

  for v_piece_id in
    select distinct u.id
    from pg_catalog.unnest(v_piece_ids) as u (id)
    where u.id is not null
    order by u.id
  loop
    select k.* into strict v_piece
    from app.accounting_piece_keys k where k.id = v_piece_id;

    if v_piece.movement_id is not null then
      v_members := array[v_piece.movement_id];
    else
      select coalesce(array_agg(member.movement_id), '{}'::bigint[]) into v_members
      from app.stock_count_postings member
      where member.count_id = v_piece.count_id and member.line_no = v_piece.count_line_no;
    end if;

    select
      coalesce(sum(m.quantity), 0),
      coalesce(sum(m.total_cost), 0),
      coalesce(bool_or(m.is_provisional), false),
      coalesce(bool_or(m.accounting_run_id is null), false)
    into v_phys_qty, v_phys_val, v_has_prov, v_has_null_run
    from app.stock_movements m
    where m.id = any(v_members);

    if v_has_prov then
      select coalesce(sum(m.total_cost), 0)
      into v_base_adj
      from app.stock_movements m
      where m.settlement_event_id is null
        and m.adjusts_movement_id is not null
        and m.adjusts_movement_id = any(v_members)
        and coalesce(m.source_type, '') <> 'recompute_cover'
        and not (
          m.posting_bucket is null
          and not exists (
            select 1
            from app.legacy_certification_members lcm
            where lcm.movement_id = m.id
          )
        );
    else
      select coalesce(sum(m.total_cost), 0)
      into v_base_adj
      from app.stock_movements m
      where m.settlement_event_id is null
        and m.adjusts_movement_id is not null
        and m.adjusts_movement_id = any(v_members)
        and coalesce(m.source_type, '') <> 'recompute_cover';
    end if;

    v_eff_b := 0;
    v_eff_c := 0;
    if v_phys_qty <= 0 then
      select coalesce(sum(e.posted_b), 0)
      into v_eff_b
      from app.deficit_settlements pair
      join app.deficit_settlement_effects e on e.settlement_id = pair.id
      where pair.deficit_piece_id = v_piece_id
        and pair.settled_qty > 0;
    end if;
    if v_phys_qty >= 0 then
      select coalesce(sum(e.posted_c), 0)
      into v_eff_c
      from app.deficit_settlements pair
      join app.deficit_settlement_effects e on e.settlement_id = pair.id
      where pair.inflow_piece_id = v_piece_id
        and pair.settled_qty > 0;
    end if;
    v_eff_val := v_eff_b + v_eff_c;

    -- Keep open_deficit_queue synced for this touched piece in O(1).
    if v_phys_qty >= 0 then
      delete from app.open_deficit_queue q
      where q.piece_id = v_piece_id;
      v_open_qty := 0;
      v_open_val := 0;
    else
      v_is_reversed := (
        v_piece.movement_id is not null
        and exists (
          select 1
          from app.stock_movements rev
          where rev.reverses_movement_id = v_piece.movement_id
            and rev.reverses_movement_id is not null
          limit 1
        )
      );

      if v_is_reversed then
        delete from app.open_deficit_queue q
        where q.piece_id = v_piece_id;
        v_open_qty := 0;
        v_open_val := 0;
      else
        select coalesce(sum(d.qty_uncovered), 0), coalesce(sum(d.value_uncovered), 0)
        into v_res_qty, v_res_val
        from app.provisional_deficits d
        where d.movement_id = any(v_members);

        if v_res_qty > 0 then
          insert into app.open_deficit_queue (
            piece_id, item_id, occurred_at, ord_class, event_position, piece_position, tie_breaker,
            source_kind, source_id, qty_uncovered, value_uncovered, provisional_unit_cost
          )
          select
            v_piece.id, v_piece.item_id, v_piece.occurred_at, v_piece.ord_class,
            v_piece.event_position, v_piece.piece_position, v_piece.tie_breaker,
            v_piece.source_kind, v_piece.source_id,
            v_res_qty, v_res_val,
            coalesce(
              (select d.provisional_unit_cost from app.provisional_deficits d where d.movement_id = any(v_members) and d.qty_uncovered > 0 limit 1),
              round(v_res_val / v_res_qty, 6)
            )
          on conflict (piece_id) do update set
            qty_uncovered = excluded.qty_uncovered,
            value_uncovered = excluded.value_uncovered,
            provisional_unit_cost = excluded.provisional_unit_cost
          where row(open_deficit_queue.qty_uncovered, open_deficit_queue.value_uncovered, open_deficit_queue.provisional_unit_cost)
            is distinct from row(excluded.qty_uncovered, excluded.value_uncovered, excluded.provisional_unit_cost);
        else
          delete from app.open_deficit_queue q
          where q.piece_id = v_piece_id;
        end if;

        select coalesce(sum(pair.settled_qty), 0), coalesce(sum(pair.provisional_value), 0)
        into v_cov_qty, v_cov_val
        from app.deficit_settlements pair
        where pair.deficit_piece_id = v_piece_id
          and pair.settled_qty > 0
          and pair.settlement_kind <> 'inactive';

        if not (v_has_prov or v_res_qty > 0 or v_cov_qty > 0) then
          v_open_qty := 0;
          v_open_val := 0;
        else
          v_walked_qty := null;
          v_walked_val := null;
          if v_piece.movement_id is not null then
            select fx.opened_deficit_qty, fx.opened_deficit_value
            into v_walked_qty, v_walked_val
            from ledger_scratch.recompute_effect fx
            where fx.movement_id = v_piece.movement_id
              and fx.opened_deficit_qty is not null;
          end if;

          if v_walked_qty is not null then
            v_open_qty := v_walked_qty;
            v_open_val := v_walked_val;
          else
            v_has_legacy_mem := (
              v_has_null_run
              and exists (
                select 1
                from app.stock_movements m
                where m.id = any(v_members)
                  and m.accounting_run_id is null
                  and not exists (
                    select 1
                    from app.legacy_certification_members lcm
                    where lcm.movement_id = m.id
                  )
              )
            );

            v_has_uncertified := (
              exists (
                select 1
                from app.stock_movements m
                where m.adjusts_movement_id is not null
                  and m.adjusts_movement_id = any(v_members)
                  and m.movement_type = 'cost_adjustment'::app.movement_type
                  and m.settlement_event_id is null
                  and (
                    m.source_type = 'recompute_cover'
                    or (v_has_prov and m.posting_bucket is null)
                  )
                  and not exists (
                    select 1
                    from app.legacy_certification_members lcm
                    where lcm.movement_id = m.id
                  )
              )
              or exists (
                select 1
                from app.stock_movements carrier
                where carrier.cover_deficit_movement_id is not null
                  and carrier.cover_deficit_movement_id = any(v_members)
                  and carrier.settlement_event_id is null
                  and not exists (
                    select 1
                    from app.legacy_certification_members lcm
                    where lcm.movement_id = carrier.id
                  )
              )
              or (
                v_has_null_run
                and exists (
                  select 1
                  from app.stock_movements inf
                  where inf.item_id = v_piece.item_id
                    and (inf.occurred_at, inf.id) > (v_piece.occurred_at, coalesce(v_piece.movement_id, 0))
                    and inf.accounting_run_id is null
                    and inf.quantity > 0
                    and inf.reverses_movement_id is null
                    and inf.movement_type not in (
                      'cost_adjustment'::app.movement_type,
                      'sale_reversal'::app.movement_type,
                      'waste_reversal'::app.movement_type
                    )
                    and not exists (
                      select 1
                      from app.stock_movements rev
                      where rev.reverses_movement_id = inf.id
                        and rev.reverses_movement_id is not null
                    )
                    and not exists (
                      select 1
                      from app.legacy_certification_members lcm
                      where lcm.movement_id = inf.id
                    )
                    and not exists (
                      select 1
                      from app.accounting_piece_keys ik
                      join app.deficit_settlements ds
                        on ds.deficit_piece_id = v_piece_id
                       and ds.inflow_piece_id = ik.id
                       and ds.settled_qty > 0
                      where ik.movement_id = inf.id
                    )
                )
              )
            );

            if not v_has_uncertified and not v_has_legacy_mem then
              v_open_qty := v_res_qty + v_cov_qty;
              v_open_val := v_res_val + v_cov_val;
            else
              select h.opened_deficit_qty, h.opened_deficit_value
              into v_prev_qty, v_prev_val
              from app.movement_value_heads h
              where h.piece_id = v_piece_id;

              if v_prev_qty is not null and v_prev_qty >= v_res_qty + v_cov_qty then
                v_open_qty := v_prev_qty;
                v_open_val := v_prev_val;
              else
                -- Basis is unknown (uncertified legacy deficit/cover without
                -- a walked economic derivation or certified prior head):
                -- refuse certification rather than storing a guessed value.
                continue;
              end if;
            end if;
          end if;
        end if;
      end if;
    end if;

    insert into app.movement_value_heads (
      piece_id, item_id, base_qty, base_total, base_unit_cost,
      opened_deficit_qty, opened_deficit_value, base_adjustment_total,
      settlement_adjustment_total, last_run_id, updated_at
    ) values (
      v_piece_id,
      v_piece.item_id,
      v_phys_qty,
      v_phys_val + v_base_adj,
      coalesce(abs(round((v_phys_val + v_base_adj) / nullif(v_phys_qty, 0), 6)), 0),
      v_open_qty,
      v_open_val,
      v_base_adj,
      v_eff_val,
      p_run.id,
      p_run.t_change
    )
    on conflict (piece_id) do update set
      base_qty = excluded.base_qty, base_total = excluded.base_total,
      base_unit_cost = excluded.base_unit_cost, opened_deficit_qty = excluded.opened_deficit_qty,
      opened_deficit_value = excluded.opened_deficit_value,
      base_adjustment_total = excluded.base_adjustment_total,
      settlement_adjustment_total = excluded.settlement_adjustment_total,
      last_run_id = excluded.last_run_id, updated_at = excluded.updated_at;
  end loop;
end;
$$;

revoke all on function app.refresh_accounting_posting_heads (app.accounting_runs, uuid[])
from
  public,
  anon,
  authenticated,
  service_role;

create function app.publish_settlement_target (
  p_run app.accounting_runs,
  p_deficit app.accounting_piece_keys,
  p_inflow app.accounting_piece_keys,
  p_kind text,
  p_qty numeric,
  p_provisional numeric,
  p_inflow_value numeric,
  p_unit_difference numeric,
  p_reversal_id bigint default null,
  p_posting_batch uuid default null
) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_pair app.deficit_settlements;
  v_batch uuid := coalesce(p_posting_batch, p_run.cause_id);
  v_target numeric(14, 2);
  v_bucket text;
  v_reason text;
  v_class text;
  v_on_deficit boolean;
  v_posting_at timestamptz;
  v_shift text;
  v_pinned boolean;
  v_delta_b numeric(14, 2);
  v_delta_c numeric(14, 2);
  v_event bigint;
  v_adjustment bigint;
  v_deficit_posting bigint;
  v_def_src_kind text;
  v_def_src_id text;
  v_delta record;
begin
  if not exists (
    select 1 from ledger_scratch.accounting_run_context ctx
    where ctx.backend_pid = pg_backend_pid() and ctx.xact_id = pg_current_xact_id_if_assigned()
      and ctx.phase = 'confirm' and ctx.posting_run_id = p_run.id
  ) then
    raise exception 'settlement publication requires the active confirming accounting run'
      using errcode = '55000';
  end if;

  v_deficit_posting := p_deficit.movement_id;
  if v_deficit_posting is null then
    select s.movement_id into v_deficit_posting
    from app.stock_count_postings s
    where s.count_id = p_deficit.count_id and s.line_no = p_deficit.count_line_no
    order by s.movement_id
    limit 1;
  end if;

  select e.source_kind, e.source_id
  into strict v_def_src_kind, v_def_src_id
  from app.piece_effective_source (p_deficit.source_kind, p_deficit.source_id, p_deficit.movement_id) e;

  v_target := case when p_kind = 'fifo' then p_provisional - p_inflow_value else 0 end;
  if p_kind <> 'inactive' then
    if v_def_src_kind in ('order', 'waste') then
      select c.bucket, c.waste_reason, c.report_class
      into v_bucket, v_reason, v_class
      from app.resolve_source_class (
        v_def_src_kind, v_def_src_id, p_deficit.item_id,
        p_inflow.occurred_at, p_inflow.event_position,
        p_deficit.initial_bucket, p_deficit.initial_waste_reason, p_deficit.initial_report_class
      ) c;
    else
      v_bucket := p_deficit.initial_bucket;
      v_reason := p_deficit.initial_waste_reason;
      v_class := p_deficit.initial_report_class;
    end if;
  end if;

  select pair.* into v_pair
  from app.deficit_settlements pair
  where pair.deficit_piece_id = p_deficit.id and pair.inflow_piece_id = p_inflow.id;

  if not found then
    if p_kind = 'inactive' then
      return;
    end if;
    insert into app.deficit_settlements (
      item_id, deficit_piece_id, inflow_piece_id, settlement_kind,
      settled_qty, provisional_value, inflow_value
    )
    values (p_deficit.item_id, p_deficit.id, p_inflow.id, 'inactive', 0, 0, 0)
    returning * into v_pair;
  end if;

  v_on_deficit := p_reversal_id is null and (
    p_deficit.occurred_at >= p_run.window_start
    or (p_run.historical_authorized and p_inflow.occurred_at < p_run.window_start)
  );
  v_posting_at := case when v_on_deficit then p_deficit.occurred_at else p_inflow.occurred_at end;

  select case when v_on_deficit then variance else 0 end,
    case when v_on_deficit then 0 else variance end
  into v_delta_b, v_delta_c
  from (
    select v_target - coalesce(sum(e.posted_b + e.posted_c), 0) as variance
    from app.deficit_settlement_effects e where e.settlement_id = v_pair.id
  ) totals;

  if p_reversal_id is not null then
    select -coalesce(sum(e.posted_b), 0), -coalesce(sum(e.posted_c), 0)
    into v_delta_b, v_delta_c
    from app.deficit_settlement_effects e where e.settlement_id = v_pair.id;
    if v_delta_c = 0 then
      v_posting_at := p_deficit.occurred_at;
    end if;
  end if;

  if row(v_pair.settlement_kind, v_pair.settled_qty, v_pair.provisional_value,
      v_pair.inflow_value, v_pair.required_bucket, v_pair.required_waste_reason, v_pair.required_report_class)
     is not distinct from row(p_kind, p_qty, p_provisional, p_inflow_value, v_bucket, v_reason, v_class)
  and v_delta_b = 0 and v_delta_c = 0 then
    return;
  end if;

  insert into app.deficit_settlement_events (
    settlement_id, event_no, run_id, cause_id, economic_at, posting_at, operation,
    old_kind, old_qty, old_provisional_value, old_inflow_value,
    old_bucket, old_waste_reason, old_report_class,
    new_kind, new_qty, new_provisional_value, new_inflow_value,
    new_bucket, new_waste_reason, new_report_class, delta_b_total, delta_c_total
  ) values (
    v_pair.id, v_pair.event_no + 1, p_run.id, p_run.cause_id, p_inflow.occurred_at, v_posting_at,
    case when v_pair.settlement_kind = 'inactive' then 'create'
      when p_kind = 'inactive' then 'remove'
      when row(v_pair.required_bucket, v_pair.required_waste_reason, v_pair.required_report_class)
        is distinct from row(v_bucket, v_reason, v_class) then 'reclassify'
      else 'update' end,
    v_pair.settlement_kind, v_pair.settled_qty, v_pair.provisional_value, v_pair.inflow_value,
    v_pair.required_bucket, v_pair.required_waste_reason, v_pair.required_report_class,
    p_kind, p_qty, p_provisional, p_inflow_value, v_bucket, v_reason, v_class,
    v_delta_b, v_delta_c
  ) returning id into v_event;

  v_pinned := v_pair.carrier_shift_resolved;
  v_shift := v_pair.carrier_shift_id;

  for v_delta in
    select target.*, case when p_reversal_id is not null then -target.posted_c
      else target.amount - target.posted_b - target.posted_c end as delta
    from (
      select
        coalesce(existing.bucket, desired.bucket) as bucket,
        coalesce(existing.waste_reason, desired.waste_reason) as waste_reason,
        coalesce(existing.report_class, desired.report_class) as report_class,
        coalesce(existing.posted_b, 0) as posted_b,
        coalesce(existing.posted_c, 0) as posted_c,
        coalesce(desired.amount, 0) as amount
      from (select * from app.deficit_settlement_effects where settlement_id = v_pair.id) existing
      full join (select v_bucket as bucket, v_reason as waste_reason, v_class as report_class, v_target as amount
        where v_bucket is not null) desired
        on existing.bucket = desired.bucket
        and existing.waste_reason is not distinct from desired.waste_reason
        and existing.report_class is not distinct from desired.report_class
    ) target
    where target.amount <> target.posted_b + target.posted_c
      or (p_reversal_id is not null and (target.posted_b <> 0 or target.posted_c <> 0))
  loop
    if p_reversal_id is not null and v_delta.posted_b <> 0 then
      insert into app.deficit_settlement_event_deltas (
        event_id, bucket, waste_reason, report_class, locus, delta_amount
      ) values (v_event, v_delta.bucket, v_delta.waste_reason, v_delta.report_class,
        'deficit', -v_delta.posted_b);
      insert into app.reversal_settlement_splits (
        reversal_movement_id, line_no, split_kind, settlement_id, settlement_event_id,
        quantity, amount, bucket, waste_reason, report_class
      ) values (
        p_reversal_id, (select coalesce(max(s.line_no), 1) + 1
          from app.reversal_settlement_splits s where s.reversal_movement_id = p_reversal_id),
        'settlement_b', v_pair.id, v_event, 0, -v_delta.posted_b,
        v_delta.bucket, v_delta.waste_reason, v_delta.report_class
      );
      v_delta.posted_b := 0;
    end if;

    if v_delta.delta = 0 then
      delete from app.deficit_settlement_effects e
      where e.settlement_id = v_pair.id and e.bucket = v_delta.bucket
        and e.waste_reason is not distinct from v_delta.waste_reason
        and e.report_class is not distinct from v_delta.report_class;
      continue;
    end if;
    if v_on_deficit then
      v_shift := app.shift_for_target(v_deficit_posting);
    elsif not v_pinned then
      v_shift := app.closed_containing_shift(p_inflow.occurred_at);
      v_pinned := true;
    end if;

    insert into app.stock_movements (
      batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
      is_provisional, adjusts_movement_id, shift_id, source_type, source_id,
      closed_bucket, closed_cause_id, cover_inflow_movement_id, cover_deficit_movement_id,
      event_position, piece_position, accounting_run_id, settlement_event_id,
      settlement_locus, posting_bucket, posting_waste_reason, posting_report_class
    ) values (
      v_batch, p_deficit.item_id,
      case when v_on_deficit then 'cost_adjustment'::app.movement_type else 'closed_period'::app.movement_type end,
      v_posting_at, 0, case when v_on_deficit then p_unit_difference else 0 end, v_delta.delta, false,
      case when v_on_deficit then v_deficit_posting end,
      case when v_on_deficit then v_shift end,
      case when v_on_deficit then 'recompute' else 'closed_period' end, v_batch::text,
      case when not v_on_deficit then v_delta.bucket end,
      case when not v_on_deficit then v_batch end,
      case when not v_on_deficit and p_deficit.movement_id is not null then p_inflow.movement_id end,
      case when not v_on_deficit and p_inflow.movement_id is not null then p_deficit.movement_id end,
      case when not v_on_deficit then p_inflow.event_position end,
      case when not v_on_deficit then p_inflow.piece_position + 1 end,
      p_run.id, v_event, case when v_on_deficit then 'deficit' else 'inflow' end,
      v_delta.bucket, v_delta.waste_reason, v_delta.report_class
    ) returning id into v_adjustment;

    if not v_on_deficit then
      insert into app.closed_period_sources (movement_id, closed_cause_id, source_kind, source_id)
      values (
        v_adjustment,
        v_batch,
        'cover',
        coalesce(p_deficit.movement_id::text, p_deficit.count_id::text || ':' || p_deficit.count_line_no::text)
      );
      insert into app.movement_attributions (movement_id, shift_id)
      values (v_adjustment, v_shift);
    end if;

    perform app.note_period_revision(v_adjustment, v_shift, v_delta.bucket,
      v_delta.delta, p_deficit.item_id, v_batch);
    if v_def_src_kind in ('order', 'waste') then
      perform app.adjust_recognized_class (
        v_def_src_kind,
        v_def_src_id,
        p_deficit.item_id,
        v_delta.bucket,
        v_delta.waste_reason,
        v_delta.report_class,
        0,
        -v_delta.delta,
        p_run.id,
        p_run.t_change
      );
    end if;

    insert into app.deficit_settlement_event_deltas (
      event_id, bucket, waste_reason, report_class, locus, delta_amount
    ) values (v_event, v_delta.bucket, v_delta.waste_reason, v_delta.report_class,
      case when v_on_deficit then 'deficit' else 'inflow' end, v_delta.delta);

    if (v_on_deficit and v_delta.posted_c = 0 and v_delta.posted_b + v_delta.delta = 0)
    or (not v_on_deficit and v_delta.posted_b = 0 and v_delta.posted_c + v_delta.delta = 0) then
      delete from app.deficit_settlement_effects e
      where e.settlement_id = v_pair.id and e.bucket = v_delta.bucket
        and e.waste_reason is not distinct from v_delta.waste_reason
        and e.report_class is not distinct from v_delta.report_class;
    else
      insert into app.deficit_settlement_effects (
        settlement_id, bucket, waste_reason, report_class, posted_b, posted_c
      ) values (
        v_pair.id, v_delta.bucket, v_delta.waste_reason, v_delta.report_class,
        v_delta.posted_b + case when v_on_deficit then v_delta.delta else 0 end,
        v_delta.posted_c + case when v_on_deficit then 0 else v_delta.delta end
      )
      on conflict on constraint deficit_settlement_effects_class_uidx do update
      set posted_b = excluded.posted_b, posted_c = excluded.posted_c
      where row(deficit_settlement_effects.posted_b, deficit_settlement_effects.posted_c)
        is distinct from row(excluded.posted_b, excluded.posted_c);
    end if;
  end loop;

  update app.deficit_settlements pair set
    settlement_kind = p_kind, settled_qty = p_qty,
    provisional_value = p_provisional, inflow_value = p_inflow_value,
    required_bucket = v_bucket, required_waste_reason = v_reason, required_report_class = v_class,
    carrier_shift_id = case when v_pair.carrier_shift_resolved then v_pair.carrier_shift_id when v_pinned then v_shift end,
    carrier_shift_resolved = v_pinned,
    event_no = v_pair.event_no + 1, last_run_id = p_run.id, updated_at = p_run.t_change
  where pair.id = v_pair.id;

  perform app.invalidate_checkpoints_from(
    p_deficit.item_id,
    case
      when p_reversal_id is not null or v_delta_b <> 0 then p_deficit.occurred_at
      else p_inflow.occurred_at
    end,
    'cover'
  );
end;
$$;

revoke all on function app.settlement_slice (numeric, numeric, numeric, numeric),
app.settlement_movement_piece (bigint),
app.publish_settlement_target (
  app.accounting_runs,
  app.accounting_piece_keys,
  app.accounting_piece_keys,
  text,
  numeric,
  numeric,
  numeric,
  numeric,
  bigint,
  uuid
)
from
  public,
  anon,
  authenticated,
  service_role;

-- A pre-cutover cover with unlinked money still uses its legacy replay
-- reconciliation until the installation certification assigns identities.
create function app.settlement_replay_has_exact_identity (p_deficit bigint, p_inflow bigint) returns boolean language plpgsql stable security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_dk_id bigint;
  v_ik_id bigint;
  v_def_run_id bigint;
  v_inf_run_id bigint;
  v_inf_batch_id uuid;
begin
  if exists (
    select 1
    from (
      select carrier.id
      from app.stock_movements carrier
      where carrier.cover_deficit_movement_id = p_deficit
        and carrier.cover_deficit_movement_id is not null
        and carrier.cover_inflow_movement_id = p_inflow
        and carrier.settlement_event_id is null
      order by carrier.cover_deficit_movement_id, carrier.cover_inflow_movement_id
    ) carrier
    where not exists (
      select 1
      from app.legacy_certification_members lcm
      where lcm.movement_id = carrier.id
    )
  ) then
    return false;
  end if;

  if p_deficit > 0 then
    select dk.id into v_dk_id
    from app.accounting_piece_keys dk
    where dk.movement_id = p_deficit
      and dk.movement_id is not null
    order by dk.movement_id
    limit 1;
  end if;

  if p_deficit > 0 and p_inflow > 0 then
    if v_dk_id is not null then
      select ik.id into v_ik_id
      from app.accounting_piece_keys ik
      where ik.movement_id = p_inflow
        and ik.movement_id is not null
      order by ik.movement_id
      limit 1;

      if v_ik_id is not null and exists (
        select 1
        from app.deficit_settlements ds
        where ds.deficit_piece_id = v_dk_id
          and ds.inflow_piece_id = v_ik_id
        order by ds.deficit_piece_id, ds.inflow_piece_id
        limit 1
      ) then
        return true;
      end if;
    end if;
  else
    if exists (
      select 1
      from app.deficit_settlements ds
      join app.accounting_piece_keys dk on dk.id = ds.deficit_piece_id
      join app.accounting_piece_keys ik on ik.id = ds.inflow_piece_id
      where (
        (p_deficit > 0 and dk.movement_id = p_deficit)
        or (
          p_deficit < 0
          and exists (
            select 1
            from ledger_scratch.recompute_anchor da
            where da.anchor_ord = -p_deficit
              and dk.count_id = da.count_id
              and dk.count_line_no = da.line_no
          )
        )
      )
      and (
        (p_inflow > 0 and ik.movement_id = p_inflow)
        or (
          p_inflow < 0
          and exists (
            select 1
            from ledger_scratch.recompute_anchor ia
            where ia.anchor_ord = -p_inflow
              and ik.count_id = ia.count_id
              and ik.count_line_no = ia.line_no
          )
        )
      )
    ) then
      return true;
    end if;
  end if;

  if not exists (
    select 1
    from (
      select adjustment.id
      from app.stock_movements adjustment
      where adjustment.adjusts_movement_id = p_deficit
        and adjustment.adjusts_movement_id is not null
        and adjustment.movement_type = 'cost_adjustment'::app.movement_type
        and adjustment.settlement_event_id is null
        and (
          adjustment.source_type = 'recompute_cover'
          or adjustment.posting_bucket is null
        )
      order by adjustment.adjusts_movement_id, adjustment.id
    ) adjustment
    where not exists (
      select 1
      from app.legacy_certification_members lcm
      where lcm.movement_id = adjustment.id
    )
  ) then
    return true;
  end if;

  -- p_deficit has an uncertified legacy cover CA. Confine legacy compatibility
  -- strictly to the cover(s) it belongs to: keyless deficits, legacy inflows
  -- without an accounting_run_id, or inflows whose batch owns an uncertified
  -- legacy cover CA on p_deficit. New post-cutover inflows get explicit pairs.
  if p_deficit > 0 and v_dk_id is null then
    return false;
  end if;

  if p_deficit > 0 then
    select def.accounting_run_id
    into v_def_run_id
    from app.stock_movements def
    where def.id = p_deficit;

    if v_def_run_id is null and not exists (
      select 1
      from app.deficit_settlements ds
      where ds.deficit_piece_id = v_dk_id
      limit 1
    ) then
      return false;
    end if;
  end if;

  if p_inflow > 0 then
    select inf.accounting_run_id, inf.batch_id
    into v_inf_run_id, v_inf_batch_id
    from app.stock_movements inf
    where inf.id = p_inflow;

    if v_inf_run_id is null then
      return false;
    end if;

    if v_inf_batch_id is not null and exists (
      select 1
      from (
        select adjustment.id
        from app.stock_movements adjustment
        where adjustment.adjusts_movement_id = p_deficit
          and adjustment.adjusts_movement_id is not null
          and adjustment.movement_type = 'cost_adjustment'::app.movement_type
          and adjustment.settlement_event_id is null
          and adjustment.batch_id = v_inf_batch_id
          and (
            adjustment.source_type = 'recompute_cover'
            or adjustment.posting_bucket is null
          )
        order by adjustment.adjusts_movement_id, adjustment.id
      ) adjustment
      where not exists (
        select 1
        from app.legacy_certification_members lcm
        where lcm.movement_id = adjustment.id
      )
    ) then
      return false;
    end if;
  end if;

  return true;
end;
$$;

create function app.publish_replayed_settlements (p_cause uuid, p_walked_ids bigint[]) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_run_token uuid;
  v_run app.accounting_runs;
  v_target record;
  v_deficit app.accounting_piece_keys;
  v_inflow app.accounting_piece_keys;
begin
  -- A walked inflow can lose a settlement against a restored deficit.
  -- Retired deficits need their staged reversal before reconciliation.
  if coalesce(pg_catalog.cardinality(p_walked_ids), 0) > 0 then
    insert into ledger_scratch.recompute_cover_pair (
      deficit_movement_id, inflow_movement_id, settlement_kind, covered_qty, value_adj, provisional_value, inflow_value
    )
    with walked as materialized (
      select distinct w.movement_id
      from pg_catalog.unnest(p_walked_ids) w (movement_id)
      where w.movement_id is not null
    )
    select d.movement_id, i.movement_id, 'inactive', 0, 0, 0, 0
    from walked w
    join lateral (
      select k.id, k.movement_id from app.accounting_piece_keys k where k.movement_id = w.movement_id limit 1
    ) i on true
    join lateral (
      select pair.deficit_piece_id
      from app.deficit_settlements pair
      where pair.inflow_piece_id = i.id
        and pair.settled_qty > 0 and pair.settlement_kind <> 'inactive'
      offset 0
    ) pair on true
    join lateral (
      select d.movement_id from app.accounting_piece_keys d
      where d.id = pair.deficit_piece_id and d.movement_id is not null
      limit 1
    ) d on true
    where not exists (select 1 from app.stock_movements rev where rev.reverses_movement_id = d.movement_id and rev.reverses_movement_id is not null)
    on conflict (inflow_movement_id, deficit_movement_id) do nothing;
  end if;

  if exists (select 1 from ledger_scratch.recompute_anchor) then
    insert into ledger_scratch.recompute_cover_pair (
      deficit_movement_id, inflow_movement_id, settlement_kind, covered_qty,
      value_adj, provisional_value, inflow_value
    )
    with anchors as materialized (
      select a.anchor_ord, a.count_id, a.line_no
      from ledger_scratch.recompute_anchor a
    )
    select d.movement_id, -a.anchor_ord, 'inactive', 0, 0, 0, 0
    from anchors a
    join lateral (
      select k.id from app.accounting_piece_keys k
      where k.count_id = a.count_id and k.count_line_no = a.line_no
      limit 1
    ) i on true
    join lateral (
      select pair.deficit_piece_id
      from app.deficit_settlements pair
      where pair.inflow_piece_id = i.id
        and pair.settled_qty > 0 and pair.settlement_kind <> 'inactive'
      offset 0
    ) pair on true
    join lateral (
      select d.movement_id from app.accounting_piece_keys d
      where d.id = pair.deficit_piece_id and d.movement_id is not null
      limit 1
    ) d on true
    where not exists (select 1 from app.stock_movements rev where rev.reverses_movement_id = d.movement_id and rev.reverses_movement_id is not null)
    on conflict (inflow_movement_id, deficit_movement_id) do nothing;
  end if;

  if not exists (
    select 1 from ledger_scratch.recompute_cover_pair t where t.settlement_kind is not null
  ) then
    return;
  end if;

  v_run_token := app.open_accounting_posting('replay_execute', p_cause);
  v_run := app.current_accounting_posting();
  perform app.confirm_accounting_posting ();

  for v_target in
    select t.*
    from ledger_scratch.recompute_cover_pair t
    where t.settlement_kind is not null
    order by t.inflow_movement_id, t.deficit_movement_id
  loop
    v_deficit := app.settlement_movement_piece(v_target.deficit_movement_id);
    v_inflow := app.settlement_movement_piece(v_target.inflow_movement_id);
    perform app.publish_settlement_target(v_run, v_deficit, v_inflow,
      v_target.settlement_kind, v_target.covered_qty, v_target.provisional_value, v_target.inflow_value, 0, null, p_cause);
  end loop;

  perform app.finish_accounting_posting(v_run_token);
end;
$$;

revoke all on function app.settlement_replay_has_exact_identity (bigint, bigint),
app.publish_replayed_settlements (uuid, bigint[])
from
  public,
  anon,
  authenticated,
  service_role;

create function app.replay_apply_dependent_return (
  p_op_id bigint,
  p_receipt_movement_id bigint,
  p_is_pending boolean
) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_h app.dependent_operation_heads;
  v_window_start timestamptz;
  v_is_mutable boolean;
  v_new_basis_qty numeric(20, 6);
  v_basis_json jsonb := '[]'::jsonb;
  v_req_total numeric(14, 2) := 0;
  v_req_receipt numeric(14, 2) := 0;
  v_req_signed numeric(14, 2) := 0;
  v_unit numeric(20, 6);
  v_q_after numeric(20, 6);
  v_w_after numeric(14, 2);
  v_avg_after numeric(20, 6);
  v_signed_f numeric(14, 2) := 0;
  v_held_h numeric(14, 2) := 0;
  v_cap_k numeric(14, 2) := 0;
  v_post_at_t_change boolean := false;
  v_cls record;
  v_used_events bigint[] := '{}'::bigint[];
  v_consumed_events bigint[] := '{}'::bigint[];
begin
  select h.* into strict v_h
  from app.dependent_operation_heads h
  where h.id = p_op_id;

  if v_h.cancelled_at is not null then
    return;
  end if;

  v_window_start := app.restatement_window_start (app.note_change_instant ());
  v_is_mutable := (v_h.economic_at >= v_window_start);
  v_new_basis_qty := greatest(v_h.basis_qty, 0::numeric(20, 6));

  -- Unwound cover events whose difference an earlier write walk of this run
  -- has already put into the saved basis of this operation. Leave them out, so
  -- that one event changes the basis once, however many walks the run makes.
  select coalesce(pg_catalog.array_agg(u.event_id), '{}'::bigint[])
  into v_used_events
  from ledger_scratch.accounting_run_context ctx
  cross join lateral rows from (pg_catalog.unnest(ctx.unwind_used_events), pg_catalog.unnest(ctx.unwind_used_ops)) as u (event_id, op_id)
  where ctx.backend_pid = pg_catalog.pg_backend_pid()
    and ctx.xact_id = pg_catalog.pg_current_xact_id_if_assigned()
    and ctx.active
    and u.op_id = v_h.id;

  select coalesce(pg_catalog.array_agg(distinct d.event_id), '{}'::bigint[])
  into v_consumed_events
  from ledger_scratch.recompute_source_diff d
  where d.source_kind = v_h.source_kind
    and d.source_id = v_h.source_id
    and d.item_id = v_h.item_id
    and d.event_id is not null
    and d.event_id <> all (v_used_events);

  select coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'bucket', merged.bucket,
        'waste_reason', merged.waste_reason,
        'report_class', merged.report_class,
        'basis_amount', merged.basis_amount
      )
      order by merged.bucket, coalesce(merged.waste_reason, ''), coalesce(merged.report_class, '')
    ),
    '[]'::jsonb
  )
  into v_basis_json
  from (
    select
      coalesce(saved.bucket, diff.bucket) as bucket,
      coalesce(saved.waste_reason, diff.waste_reason) as waste_reason,
      coalesce(saved.report_class, diff.report_class) as report_class,
      pg_catalog.round(coalesce(saved.basis_amount, 0) + coalesce(diff.delta_amount, 0), 2) as basis_amount
    from (
      select c.bucket, c.waste_reason, c.report_class, c.basis_amount
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_h.id
    ) saved
    full join (
      select d.bucket, d.waste_reason, d.report_class, sum(d.delta_amount) as delta_amount
      from ledger_scratch.recompute_source_diff d
      where d.source_kind = v_h.source_kind
        and d.source_id = v_h.source_id
        and d.item_id = v_h.item_id
        and (d.event_id is null or d.event_id <> all (v_used_events))
      group by d.bucket, d.waste_reason, d.report_class
    ) diff
      on saved.bucket = diff.bucket
     and saved.waste_reason is not distinct from diff.waste_reason
     and saved.report_class is not distinct from diff.report_class
  ) merged;

  delete from ledger_scratch.recompute_dep_class_target t
  where t.operation_id = v_h.id;

  insert into ledger_scratch.recompute_dep_class_target (
    operation_id, bucket, waste_reason, report_class,
    new_basis_amount, new_required_amount
  )
  select
    v_h.id, v.bucket, v.waste_reason, v.report_class,
    v.basis_amount, v.required_amount
  from app.compute_dependent_return_vector (v_new_basis_qty, v_h.quantity_intent, v_basis_json) v;

  select coalesce(sum(t.new_required_amount), 0)
  into v_req_total
  from ledger_scratch.recompute_dep_class_target t
  where t.operation_id = v_h.id;

  v_req_receipt := greatest(v_req_total, 0::numeric(14, 2));
  v_req_signed := least(v_req_total, 0::numeric(14, 2));

  -- Feed this return's recognition variance (old_req - new_req) forward into scratch diff map.
  for v_cls in
    select
      coalesce(old_c.bucket, new_c.bucket) as bucket,
      coalesce(old_c.waste_reason, new_c.waste_reason) as waste_reason,
      coalesce(old_c.report_class, new_c.report_class) as report_class,
      coalesce(old_c.required_amount, 0) as old_req,
      coalesce(new_c.new_required_amount, 0) as new_req
    from (
      select c.bucket, c.waste_reason, c.report_class, c.required_amount
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_h.id
    ) old_c
    full join (
      select t.bucket, t.waste_reason, t.report_class, t.new_required_amount
      from ledger_scratch.recompute_dep_class_target t
      where t.operation_id = v_h.id
    ) new_c
      on old_c.bucket = new_c.bucket
     and old_c.waste_reason is not distinct from new_c.waste_reason
     and old_c.report_class is not distinct from new_c.report_class
    where coalesce(old_c.required_amount, 0) <> coalesce(new_c.new_required_amount, 0)
  loop
    perform app.add_recompute_source_diff (
      v_h.source_kind, v_h.source_id, v_h.item_id,
      v_cls.bucket, v_cls.waste_reason, v_cls.report_class,
      v_cls.old_req - v_cls.new_req
    );
  end loop;

  if v_is_mutable then
    v_unit := case when v_h.quantity_intent > 0 then pg_catalog.round(v_req_receipt / v_h.quantity_intent, 6) else 0 end;

    perform app.replay_inflow (
      p_receipt_movement_id,
      v_h.item_id,
      'closed_period'::app.movement_type,
      v_h.economic_at,
      v_h.quantity_intent,
      v_unit,
      v_req_receipt,
      p_is_pending,
      0,
      null,
      'closed_period',
      p_receipt_movement_id::text,
      null
    );

    select b.on_hand_qty, b.on_hand_value, b.avg_cost
    into v_q_after, v_w_after, v_avg_after
    from ledger_scratch.recompute_bal b
    where b.item_id = v_h.item_id;

    v_signed_f := v_req_signed;
    if v_q_after > 0 then
      v_held_h := greatest(v_signed_f, -v_w_after);
    else
      v_held_h := v_signed_f;
    end if;
    v_cap_k := pg_catalog.round(v_held_h - v_signed_f, 2);

    if v_held_h <> 0 then
      update ledger_scratch.recompute_bal b
      set
        on_hand_value = app.assert_recompute_range (b.on_hand_value + v_held_h, 2, true),
        avg_cost = case
          when b.on_hand_qty > 0 then app.assert_recompute_range (
            pg_catalog.round((b.on_hand_value + v_held_h) / b.on_hand_qty, 6),
            6,
            false
          )
          else b.avg_cost
        end
      where b.item_id = v_h.item_id
      returning b.on_hand_qty, b.on_hand_value, b.avg_cost
      into v_q_after, v_w_after, v_avg_after;
    end if;

    if v_q_after > 0 and (v_w_after < 0 or v_avg_after < 0) then
      perform app.raise_recompute_failure ('critical');
    end if;

    update ledger_scratch.recompute_dep_class_target t
    set
      new_receipt_target = case when v_req_total >= 0 then t.new_required_amount else 0::numeric(14, 2) end,
      new_orig_source_target = case when v_req_total < 0 then t.new_required_amount else 0::numeric(14, 2) end,
      new_current_source_target = 0::numeric(14, 2)
    where t.operation_id = v_h.id;

    insert into ledger_scratch.recompute_dep_target (
      operation_id, operation_kind, item_id, source_kind, source_id,
      economic_at, event_position, piece_position, receipt_movement_id,
      is_mutable, new_basis_qty, new_effective_receipt, new_signed_source,
      new_held_effect, new_cap_allocation, post_at_t_change, consumed_events
    ) values (
      v_h.id, 'return', v_h.item_id, v_h.source_kind, v_h.source_id,
      v_h.economic_at, v_h.event_position, v_h.piece_position, p_receipt_movement_id,
      true, v_new_basis_qty, v_req_receipt, v_signed_f, v_held_h, v_cap_k, false, v_consumed_events
    )
    on conflict (operation_id) do update set
      new_basis_qty = excluded.new_basis_qty,
      new_effective_receipt = excluded.new_effective_receipt,
      new_signed_source = excluded.new_signed_source,
      new_held_effect = excluded.new_held_effect,
      new_cap_allocation = excluded.new_cap_allocation,
      post_at_t_change = false,
      consumed_events = excluded.consumed_events;
  else
    -- Frozen return (ordinary non-R walk): preserve certified receipt, stored settlements, and certified held effect.
    v_unit := case when v_h.quantity_intent > 0 then pg_catalog.round(v_h.effective_receipt_credit / v_h.quantity_intent, 6) else 0 end;

    perform app.replay_inflow (
      p_receipt_movement_id,
      v_h.item_id,
      'closed_period'::app.movement_type,
      v_h.economic_at,
      v_h.quantity_intent,
      v_unit,
      v_h.effective_receipt_credit,
      p_is_pending,
      0,
      null,
      'closed_period',
      p_receipt_movement_id::text,
      null
    );

    if v_h.certified_held_effect <> 0 then
      update ledger_scratch.recompute_bal b
      set
        on_hand_value = app.assert_recompute_range (b.on_hand_value + v_h.certified_held_effect, 2, true),
        avg_cost = case
          when b.on_hand_qty > 0 then app.assert_recompute_range (
            pg_catalog.round((b.on_hand_value + v_h.certified_held_effect) / b.on_hand_qty, 6),
            6,
            false
          )
          else b.avg_cost
        end
      where b.item_id = v_h.item_id
      returning b.on_hand_qty, b.on_hand_value, b.avg_cost
      into v_q_after, v_w_after, v_avg_after;

      if v_q_after > 0 and (v_w_after < 0 or v_avg_after < 0) then
        perform app.raise_recompute_failure ('critical');
      end if;
    end if;

    update ledger_scratch.recompute_dep_class_target t
    set
      new_receipt_target = coalesce(c.posted_receipt_amount, 0),
      new_orig_source_target = coalesce(c.posted_original_source_amount, 0),
      new_current_source_target = t.new_required_amount
        - coalesce(c.posted_receipt_amount, 0)
        - coalesce(c.posted_original_source_amount, 0)
    from (
      select c.bucket, c.waste_reason, c.report_class,
        c.posted_receipt_amount, c.posted_original_source_amount
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_h.id
    ) c
    where t.operation_id = v_h.id
      and t.bucket = c.bucket
      and t.waste_reason is not distinct from c.waste_reason
      and t.report_class is not distinct from c.report_class;

    update ledger_scratch.recompute_dep_class_target t
    set new_current_source_target = t.new_required_amount
    where t.operation_id = v_h.id
      and not exists (
        select 1
        from app.dependent_operation_class_amounts c
        where c.operation_id = v_h.id
          and c.bucket = t.bucket
          and c.waste_reason is not distinct from t.waste_reason
          and c.report_class is not distinct from t.report_class
      );

    select exists (
      select 1
      from ledger_scratch.recompute_dep_class_target t
      left join app.dependent_operation_class_amounts c
        on c.operation_id = t.operation_id
       and c.bucket = t.bucket
       and c.waste_reason is not distinct from t.waste_reason
       and c.report_class is not distinct from t.report_class
      where t.operation_id = v_h.id
        and t.new_current_source_target <> coalesce(c.posted_current_date_source_amount, 0)
    ) into v_post_at_t_change;

    insert into ledger_scratch.recompute_dep_target (
      operation_id, operation_kind, item_id, source_kind, source_id,
      economic_at, event_position, piece_position, receipt_movement_id,
      is_mutable, new_basis_qty, new_effective_receipt, new_signed_source,
      new_held_effect, new_cap_allocation, post_at_t_change, consumed_events
    ) values (
      v_h.id, 'return', v_h.item_id, v_h.source_kind, v_h.source_id,
      v_h.economic_at, v_h.event_position, v_h.piece_position, p_receipt_movement_id,
      false, v_new_basis_qty, v_h.effective_receipt_credit, v_h.original_signed_source_credit,
      v_h.certified_held_effect, v_h.cap_allocation, v_post_at_t_change, v_consumed_events
    )
    on conflict (operation_id) do update set
      new_basis_qty = excluded.new_basis_qty,
      post_at_t_change = excluded.post_at_t_change,
      consumed_events = excluded.consumed_events;
  end if;
end;
$$;

create function app.replay_apply_dependent_reclass (p_op_id bigint) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_h app.dependent_operation_heads;
  v_window_start timestamptz;
  v_is_mutable boolean;
  v_new_basis_qty numeric(20, 6);
  v_reclass_total numeric(14, 2) := 0;
  v_post_at_t_change boolean := false;
  v_cls record;
  v_used_events bigint[] := '{}'::bigint[];
  v_consumed_events bigint[] := '{}'::bigint[];
begin
  select h.* into strict v_h
  from app.dependent_operation_heads h
  where h.id = p_op_id;

  if v_h.cancelled_at is not null then
    return;
  end if;

  v_window_start := app.restatement_window_start (app.note_change_instant ());
  v_is_mutable := (v_h.economic_at >= v_window_start);
  v_new_basis_qty := greatest(v_h.basis_qty, 0::numeric(20, 6));

  -- Same rule as the return: an unwound cover event that a write walk of this
  -- run has already published into this operation changes its basis once.
  select coalesce(pg_catalog.array_agg(u.event_id), '{}'::bigint[])
  into v_used_events
  from ledger_scratch.accounting_run_context ctx
  cross join lateral rows from (pg_catalog.unnest(ctx.unwind_used_events), pg_catalog.unnest(ctx.unwind_used_ops)) as u (event_id, op_id)
  where ctx.backend_pid = pg_catalog.pg_backend_pid()
    and ctx.xact_id = pg_catalog.pg_current_xact_id_if_assigned()
    and ctx.active
    and u.op_id = v_h.id;

  select coalesce(pg_catalog.array_agg(distinct d.event_id), '{}'::bigint[])
  into v_consumed_events
  from ledger_scratch.recompute_source_diff d
  where d.source_kind = v_h.source_kind
    and d.source_id = v_h.source_id
    and d.item_id = v_h.item_id
    and d.event_id is not null
    and d.event_id <> all (v_used_events)
    and (
      d.bucket is distinct from v_h.new_bucket
      or d.waste_reason is distinct from v_h.new_waste_reason
      or d.report_class is distinct from v_h.new_report_class
    );

  delete from ledger_scratch.recompute_dep_class_target t
  where t.operation_id = v_h.id;

  -- Relinquishing classes: every class distinct from destination class.
  insert into ledger_scratch.recompute_dep_class_target (
    operation_id, bucket, waste_reason, report_class,
    new_basis_amount, new_required_amount
  )
  select
    v_h.id,
    merged.bucket,
    merged.waste_reason,
    merged.report_class,
    merged.basis_amount,
    merged.basis_amount
  from (
    select
      coalesce(saved.bucket, diff.bucket) as bucket,
      coalesce(saved.waste_reason, diff.waste_reason) as waste_reason,
      coalesce(saved.report_class, diff.report_class) as report_class,
      pg_catalog.round(coalesce(saved.basis_amount, 0) + coalesce(diff.delta_amount, 0), 2) as basis_amount
    from (
      select c.bucket, c.waste_reason, c.report_class, c.basis_amount
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_h.id
        and (
          c.bucket is distinct from v_h.new_bucket
          or c.waste_reason is distinct from v_h.new_waste_reason
          or c.report_class is distinct from v_h.new_report_class
        )
    ) saved
    full join (
      select d.bucket, d.waste_reason, d.report_class, sum(d.delta_amount) as delta_amount
      from ledger_scratch.recompute_source_diff d
      where d.source_kind = v_h.source_kind
        and d.source_id = v_h.source_id
        and d.item_id = v_h.item_id
        and (d.event_id is null or d.event_id <> all (v_used_events))
        and (
          d.bucket is distinct from v_h.new_bucket
          or d.waste_reason is distinct from v_h.new_waste_reason
          or d.report_class is distinct from v_h.new_report_class
        )
      group by d.bucket, d.waste_reason, d.report_class
    ) diff
      on saved.bucket = diff.bucket
     and saved.waste_reason is not distinct from diff.waste_reason
     and saved.report_class is not distinct from diff.report_class
  ) merged;

  select coalesce(sum(t.new_basis_amount), 0)
  into v_reclass_total
  from ledger_scratch.recompute_dep_class_target t
  where t.operation_id = v_h.id;

  -- Destination class gets exact negation of one signed retained basis.
  insert into ledger_scratch.recompute_dep_class_target (
    operation_id, bucket, waste_reason, report_class,
    new_basis_amount, new_required_amount
  ) values (
    v_h.id, v_h.new_bucket, v_h.new_waste_reason, v_h.new_report_class,
    0::numeric(14, 2), -v_reclass_total
  );

  -- Feed revised class basis forward (old_req - new_req per class).
  for v_cls in
    select
      coalesce(old_c.bucket, new_c.bucket) as bucket,
      coalesce(old_c.waste_reason, new_c.waste_reason) as waste_reason,
      coalesce(old_c.report_class, new_c.report_class) as report_class,
      coalesce(old_c.required_amount, 0) as old_req,
      coalesce(new_c.new_required_amount, 0) as new_req
    from (
      select c.bucket, c.waste_reason, c.report_class, c.required_amount
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_h.id
    ) old_c
    full join (
      select t.bucket, t.waste_reason, t.report_class, t.new_required_amount
      from ledger_scratch.recompute_dep_class_target t
      where t.operation_id = v_h.id
    ) new_c
      on old_c.bucket = new_c.bucket
     and old_c.waste_reason is not distinct from new_c.waste_reason
     and old_c.report_class is not distinct from new_c.report_class
    where coalesce(old_c.required_amount, 0) <> coalesce(new_c.new_required_amount, 0)
  loop
    perform app.add_recompute_source_diff (
      v_h.source_kind, v_h.source_id, v_h.item_id,
      v_cls.bucket, v_cls.waste_reason, v_cls.report_class,
      v_cls.old_req - v_cls.new_req
    );
  end loop;

  if v_is_mutable then
    update ledger_scratch.recompute_dep_class_target t
    set new_reclass_target = t.new_required_amount
    where t.operation_id = v_h.id;
  else
    update ledger_scratch.recompute_dep_class_target t
    set new_reclass_target = t.new_required_amount - coalesce(c.posted_original_reclass_amount, 0)
    from (
      select c.bucket, c.waste_reason, c.report_class, c.posted_original_reclass_amount
      from app.dependent_operation_class_amounts c
      where c.operation_id = v_h.id
    ) c
    where t.operation_id = v_h.id
      and t.bucket = c.bucket
      and t.waste_reason is not distinct from c.waste_reason
      and t.report_class is not distinct from c.report_class;

    update ledger_scratch.recompute_dep_class_target t
    set new_reclass_target = t.new_required_amount
    where t.operation_id = v_h.id
      and not exists (
        select 1
        from app.dependent_operation_class_amounts c
        where c.operation_id = v_h.id
          and c.bucket = t.bucket
          and c.waste_reason is not distinct from t.waste_reason
          and c.report_class is not distinct from t.report_class
      );

    select exists (
      select 1
      from ledger_scratch.recompute_dep_class_target t
      left join app.dependent_operation_class_amounts c
        on c.operation_id = t.operation_id
       and c.bucket = t.bucket
       and c.waste_reason is not distinct from t.waste_reason
       and c.report_class is not distinct from t.report_class
      where t.operation_id = v_h.id
        and t.new_reclass_target <> coalesce(c.posted_current_date_reclass_amount, 0)
    ) into v_post_at_t_change;
  end if;

  insert into ledger_scratch.recompute_dep_target (
    operation_id, operation_kind, item_id, source_kind, source_id,
    economic_at, event_position, piece_position, receipt_movement_id,
    is_mutable, new_basis_qty, new_reclass_value, post_at_t_change, consumed_events
  ) values (
    v_h.id, 'reclassification', v_h.item_id, v_h.source_kind, v_h.source_id,
    v_h.economic_at, v_h.event_position, v_h.piece_position, null,
    v_is_mutable, v_new_basis_qty, v_reclass_total, v_post_at_t_change, v_consumed_events
  )
  on conflict (operation_id) do update set
    new_basis_qty = excluded.new_basis_qty,
    new_reclass_value = excluded.new_reclass_value,
    post_at_t_change = excluded.post_at_t_change,
    consumed_events = excluded.consumed_events;
end;
$$;

create function app.propagate_replayed_sort_share (
  p_cause uuid,
  p_run_id bigint,
  p_item_id uuid,
  p_doc_at timestamptz,
  p_change timestamptz,
  p_shift text,
  p_sort numeric,
  p_source_kind text,
  p_source_id text,
  p_depth integer,
  p_visited uuid[]
) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_batch record;
  v_out record;
  v_group_value numeric(14, 2);
  v_group_qty numeric(20, 6);
  v_weights numeric[];
  v_batch_shares numeric[];
  v_out_shares numeric[];
  v_i integer;
  v_j integer;
  v_share numeric(14, 2);
  v_piece numeric(14, 2);
  v_move bigint;
  v_cur_qty numeric(20, 6);
  v_cur_val numeric(14, 2);
  v_on_now numeric(20, 6);
  v_out_qty numeric(20, 6);
  v_den numeric(20, 6);
  v_known boolean;
  v_held_qty numeric(20, 6);
  v_raw numeric(14, 2);
  v_held numeric(14, 2);
  v_overflow numeric(14, 2);
  v_natural numeric(14, 2);
  v_child_weights numeric[];
  v_weight_sum numeric;
  v_consume_sum numeric;
  v_nat_parts numeric[];
  v_ovf_parts numeric[];
  v_parts numeric[];
  v_bucket_names text[] := array['cogs', 'waste', 'count'];
  v_amt numeric(14, 2);
  v_child_sort numeric(14, 2);
  v_visited_next uuid[];
  v_out_weights numeric[];
begin
  if p_sort = 0 then
    return;
  end if;

  -- Paired-leg guarantee: refuse atomically before posting a sending sort_transfer leg
  -- if depth limit 8 would be exceeded, a cycle exists, or no target outputs exist.
  if p_depth >= 8 then
    raise exception 'sort_transfer propagation depth limit exceeded'
      using errcode = '54001';
  end if;

  if p_item_id = any (p_visited) then
    raise exception 'sort_transfer propagation cycle detected'
      using errcode = '54001';
  end if;

  v_visited_next := p_visited || p_item_id;
  v_group_value := 0;
  v_group_qty := 0;

  for v_batch in
    select
      sm.batch_id,
      coalesce(
        (
          select sum(
            incoming.total_cost + coalesce(
              (
                select sum(ca.total_cost)
                from app.stock_movements ca
                where ca.adjusts_movement_id = incoming.id
                  and ca.movement_type = 'cost_adjustment'::app.movement_type
                  and ca.settlement_event_id is null
              ),
              0
            )
          )
          from app.stock_movements incoming
          where incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as transferred,
      coalesce(
        (
          select sum(incoming.quantity)
          from app.stock_movements incoming
          where incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as qty
    from app.stock_movements sm
    where sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > p_doc_at
      and sm.occurred_at <= p_change
    group by sm.batch_id
    order by min(sm.id)
  loop
    v_group_value := v_group_value + v_batch.transferred;
    v_group_qty := v_group_qty + v_batch.qty;
  end loop;

  if v_group_value = 0 and v_group_qty = 0 then
    raise exception 'sort_transfer propagation has no target sort outputs'
      using errcode = '54001';
  end if;

  v_weights := '{}'::numeric[];

  for v_batch in
    select
      sm.batch_id,
      coalesce(
        (
          select sum(
            incoming.total_cost + coalesce(
              (
                select sum(ca.total_cost)
                from app.stock_movements ca
                where ca.adjusts_movement_id = incoming.id
                  and ca.movement_type = 'cost_adjustment'::app.movement_type
                  and ca.settlement_event_id is null
              ),
              0
            )
          )
          from app.stock_movements incoming
          where incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as transferred,
      coalesce(
        (
          select sum(incoming.quantity)
          from app.stock_movements incoming
          where incoming.batch_id = sm.batch_id
            and (
              incoming.movement_type = 'sort_in'::app.movement_type
              or (
                incoming.movement_type = 'closed_period'::app.movement_type
                and incoming.closed_economic_kind = 'sort_in'
              )
            )
        ),
        0
      ) as qty
    from app.stock_movements sm
    where sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > p_doc_at
      and sm.occurred_at <= p_change
    group by sm.batch_id
    order by min(sm.id)
  loop
    if v_group_value <> 0 then
      v_weights := v_weights || v_batch.transferred;
    else
      v_weights := v_weights || v_batch.qty;
    end if;
  end loop;

  v_batch_shares := app.split_money (p_sort, v_weights);

  -- Pre-validate all target outputs before posting the sending leg on p_item_id.
  v_i := 0;
  for v_batch in
    select sm.batch_id
    from app.stock_movements sm
    where sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > p_doc_at
      and sm.occurred_at <= p_change
    group by sm.batch_id
    order by min(sm.id)
  loop
    v_i := v_i + 1;
    v_share := v_batch_shares[v_i];
    if v_share = 0 then
      continue;
    end if;

    v_group_value := 0;
    v_group_qty := 0;
    v_out_weights := '{}'::numeric[];

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select sum(ca.total_cost)
            from app.stock_movements ca
            where ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from app.stock_movements incoming
      where incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by incoming.event_position, incoming.piece_position, incoming.id
    loop
      v_group_value := v_group_value + v_out.eff_value;
      v_group_qty := v_group_qty + v_out.quantity;
    end loop;

    if v_group_value = 0 and v_group_qty = 0 then
      raise exception 'sort_transfer propagation has no target sort outputs'
        using errcode = '54001';
    end if;

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select sum(ca.total_cost)
            from app.stock_movements ca
            where ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from app.stock_movements incoming
      where incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by incoming.event_position, incoming.piece_position, incoming.id
    loop
      if v_group_value <> 0 then
        v_out_weights := v_out_weights || v_out.eff_value;
      else
        v_out_weights := v_out_weights || v_out.quantity;
      end if;
    end loop;

    v_out_shares := app.split_money (v_share, v_out_weights);
    v_j := 0;
    for v_out in
      select incoming.item_id
      from app.stock_movements incoming
      where incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by incoming.event_position, incoming.piece_position, incoming.id
    loop
      v_j := v_j + 1;
      if v_out_shares[v_j] <> 0 and v_out.item_id = any (v_visited_next) then
        raise exception 'sort_transfer propagation cycle detected'
          using errcode = '54001';
      end if;
    end loop;
  end loop;

  -- Post the sending leg on p_item_id now that every paired receiving leg is validated.
  insert into app.stock_movements (
    batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
    is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
    closed_economic_kind, event_position, piece_position, accounting_run_id,
    posting_bucket
  ) values (
    p_cause, p_item_id, 'closed_period'::app.movement_type, p_change, 0, 0, -p_sort,
    false, null, 'closed_period', p_source_id, 'sort_transfer', p_cause,
    null, 0, case when -p_sort < 0 then 12 else 4 end, p_run_id,
    'sort_transfer'
  ) returning id into v_move;

  insert into app.closed_period_sources (
    movement_id, closed_cause_id, source_kind, source_id
  ) values (
    v_move, p_cause, p_source_kind, p_source_id
  );
  insert into app.movement_attributions (movement_id, shift_id) values (v_move, p_shift);
  perform app.note_period_revision (v_move, p_shift, 'sort_transfer', -p_sort, p_item_id, p_cause);

  v_i := 0;

  for v_batch in
    select sm.batch_id
    from app.stock_movements sm
    where sm.item_id = p_item_id
      and (
        sm.movement_type = 'sort_out'::app.movement_type
        or (
          sm.movement_type = 'closed_period'::app.movement_type
          and sm.closed_economic_kind = 'sort_out'
        )
      )
      and sm.occurred_at > p_doc_at
      and sm.occurred_at <= p_change
    group by sm.batch_id
    order by min(sm.id)
  loop
    v_i := v_i + 1;
    v_share := v_batch_shares[v_i];

    if v_share = 0 then
      continue;
    end if;

    v_group_value := 0;
    v_group_qty := 0;

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select sum(ca.total_cost)
            from app.stock_movements ca
            where ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from app.stock_movements incoming
      where incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by incoming.event_position, incoming.piece_position, incoming.id
    loop
      v_group_value := v_group_value + v_out.eff_value;
      v_group_qty := v_group_qty + v_out.quantity;
    end loop;

    v_weights := '{}'::numeric[];

    for v_out in
      select
        incoming.item_id,
        incoming.quantity,
        incoming.total_cost + coalesce(
          (
            select sum(ca.total_cost)
            from app.stock_movements ca
            where ca.adjusts_movement_id = incoming.id
              and ca.movement_type = 'cost_adjustment'::app.movement_type
              and ca.settlement_event_id is null
          ),
          0
        ) as eff_value
      from app.stock_movements incoming
      where incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by incoming.event_position, incoming.piece_position, incoming.id
    loop
      if v_group_value <> 0 then
        v_weights := v_weights || v_out.eff_value;
      else
        v_weights := v_weights || v_out.quantity;
      end if;
    end loop;

    v_out_shares := app.split_money (v_share, v_weights);
    v_j := 0;

    for v_out in
      select incoming.id, incoming.item_id, incoming.quantity, incoming.occurred_at
      from app.stock_movements incoming
      where incoming.batch_id = v_batch.batch_id
        and (
          incoming.movement_type = 'sort_in'::app.movement_type
          or (
            incoming.movement_type = 'closed_period'::app.movement_type
            and incoming.closed_economic_kind = 'sort_in'
          )
        )
      order by incoming.event_position, incoming.piece_position, incoming.id
    loop
      v_j := v_j + 1;
      v_piece := v_out_shares[v_j];

      if v_piece = 0 then
        continue;
      end if;

      insert into app.stock_movements (
        batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
        is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
        closed_economic_kind, event_position, piece_position, accounting_run_id,
        posting_bucket
      ) values (
        p_cause, v_out.item_id, 'closed_period'::app.movement_type, p_change, 0, 0, v_piece,
        false, null, 'closed_period', p_source_id, 'sort_transfer', p_cause,
        null, 0, case when v_piece < 0 then 8 else 0 end, p_run_id,
        'sort_transfer'
      ) returning id into v_move;

      insert into app.closed_period_sources (
        movement_id, closed_cause_id, source_kind, source_id
      ) values (
        v_move, p_cause, p_source_kind, p_source_id
      );
      insert into app.movement_attributions (movement_id, shift_id) values (v_move, p_shift);
      perform app.note_period_revision (v_move, p_shift, 'sort_transfer', v_piece, v_out.item_id, p_cause);

      select b.on_hand_qty, b.on_hand_value
      into v_cur_qty, v_cur_val
      from ledger_scratch.recompute_bal b
      where b.item_id = v_out.item_id;

      if not found then
        select ib.on_hand_qty, ib.on_hand_value
        into v_cur_qty, v_cur_val
        from app.item_balances ib
        where ib.item_id = v_out.item_id;
      end if;

      v_cur_qty := coalesce(v_cur_qty, 0);
      v_cur_val := coalesce(v_cur_val, 0);
      v_on_now := greatest(v_cur_qty, 0::numeric);
      v_out_qty := app.closed_net_outflow_qty (v_out.item_id, v_out.occurred_at, p_change);
      v_den := v_on_now + v_out_qty;
      v_known := app.closed_layer_known (v_out.item_id, v_out.id, v_out.occurred_at, p_change);

      if v_out.quantity = 0 then
        v_held_qty := 0;
        v_raw := v_piece;
      elsif v_known then
        v_held_qty := least(v_on_now, v_out.quantity);
        v_raw := pg_catalog.round(v_piece * v_held_qty / v_out.quantity, 2);
      elsif v_den = 0 then
        v_held_qty := 0;
        v_raw := 0;
      else
        v_held_qty := v_out.quantity * v_on_now / v_den;
        v_raw := pg_catalog.round(v_piece * v_held_qty / v_out.quantity, 2);
      end if;

      if v_cur_qty > 0 and v_raw < -v_cur_val then
        v_held := -v_cur_val;
        v_overflow := pg_catalog.round(v_raw - v_held, 2);
      else
        v_held := v_raw;
        v_overflow := 0;
      end if;

      v_natural := pg_catalog.round(v_piece - v_raw, 2);
      v_child_weights := app.closed_bucket_weights (v_out.item_id, v_out.occurred_at, p_change);
      v_weight_sum := v_child_weights[1] + v_child_weights[2] + v_child_weights[3] + v_child_weights[4];
      v_consume_sum := v_child_weights[1] + v_child_weights[2] + v_child_weights[3];

      if v_natural = 0 then
        v_nat_parts := array[0, 0, 0, 0]::numeric[];
      elsif v_weight_sum = 0 then
        v_nat_parts := array[v_natural, 0, 0, 0]::numeric[];
      else
        v_nat_parts := app.split_money (v_natural, v_child_weights);
      end if;

      if v_overflow = 0 then
        v_ovf_parts := array[0, 0, 0]::numeric[];
      elsif v_consume_sum = 0 then
        v_ovf_parts := array[v_overflow, 0, 0]::numeric[];
      else
        v_ovf_parts := app.split_money (v_overflow, array[v_child_weights[1], v_child_weights[2], v_child_weights[3]]);
      end if;

      v_parts := array[
        v_nat_parts[1] + v_ovf_parts[1],
        v_nat_parts[2] + v_ovf_parts[2],
        v_nat_parts[3] + v_ovf_parts[3]
      ]::numeric[];

      for v_bi in 1..3 loop
        v_amt := -v_parts[v_bi];
        if v_amt <> 0 then
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            posting_bucket
          ) values (
            p_cause, v_out.item_id, 'closed_period'::app.movement_type, p_change, 0, 0, v_amt,
            false, null, 'closed_period', p_source_id, v_bucket_names[v_bi], p_cause,
            null, 0, case when v_amt < 0 then 9 else 1 end, p_run_id,
            v_bucket_names[v_bi]
          ) returning id into v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id
          ) values (
            v_move, p_cause, p_source_kind, p_source_id
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, p_shift);
          perform app.note_period_revision (v_move, p_shift, v_bucket_names[v_bi], v_amt, v_out.item_id, p_cause);
        end if;
      end loop;

      v_child_sort := v_nat_parts[4];

      if v_held <> 0 then
        update ledger_scratch.recompute_bal b
        set
          on_hand_value = app.assert_recompute_range (b.on_hand_value + v_held, 2, true),
          avg_cost = case
            when b.on_hand_qty > 0 then app.assert_recompute_range (
              pg_catalog.round((b.on_hand_value + v_held) / b.on_hand_qty, 6),
              6,
              false
            )
            else b.avg_cost
          end
        where b.item_id = v_out.item_id;

        if not found then
          update app.item_balances ib
          set
            on_hand_value = app.assert_recompute_range (ib.on_hand_value + v_held, 2, true),
            avg_cost = case
              when ib.on_hand_qty > 0 then app.assert_recompute_range (
                pg_catalog.round((ib.on_hand_value + v_held) / ib.on_hand_qty, 6),
                6,
                false
              )
              else ib.avg_cost
            end
          where ib.item_id = v_out.item_id;
        end if;
      end if;

      perform app.invalidate_checkpoints_from (v_out.item_id, p_change, 'closed_cause');

      if v_child_sort <> 0 then
        perform app.propagate_replayed_sort_share (
          p_cause, p_run_id, v_out.item_id, v_out.occurred_at, p_change, p_shift,
          v_child_sort, p_source_kind, p_source_id, p_depth + 1, v_visited_next
        );
      end if;
    end loop;
  end loop;
end;
$$;

revoke all on function app.propagate_replayed_sort_share (
  uuid,
  bigint,
  uuid,
  timestamptz,
  timestamptz,
  text,
  numeric,
  text,
  text,
  integer,
  uuid[]
)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.publish_replayed_dependents (p_cause uuid) returns void language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_run_token uuid;
  v_run app.accounting_runs;
  v_change timestamptz;
  v_change_shift text;
  v_t record;
  v_h app.dependent_operation_heads;
  v_orig_shift text;
  v_waste_chain uuid;
  v_piece integer;
  v_posted_orig boolean;
  v_posted_curr boolean;
  v_curr_source_delta numeric(14, 2);
  v_c record;
  v_d_receipt numeric(14, 2);
  v_d_orig_src numeric(14, 2);
  v_d_curr_src numeric(14, 2);
  v_d_cap numeric(14, 2);
  v_d_reclass numeric(14, 2);
  v_move bigint;
  v_mode text;
  v_post_at timestamptz;
  v_post_shift text;
  v_is_dest boolean;
  v_role text;
  v_cur_qty numeric(20, 6);
  v_cur_val numeric(14, 2);
  v_on_now numeric(20, 6);
  v_out numeric(20, 6);
  v_den numeric(20, 6);
  v_known boolean;
  v_held_qty numeric(20, 6);
  v_raw numeric(14, 2);
  v_held numeric(14, 2);
  v_overflow numeric(14, 2);
  v_natural numeric(14, 2);
  v_weights numeric[];
  v_weight_sum numeric;
  v_consume_sum numeric;
  v_nat_parts numeric[];
  v_ovf_parts numeric[];
  v_parts numeric[];
  v_bucket_names text[] := array['cogs', 'waste', 'count'];
  v_cap_amt numeric(14, 2);
  v_new_basis_diff boolean;
begin
  if not exists (select 1 from ledger_scratch.recompute_dep_target) then
    return;
  end if;

  v_run := app.current_accounting_posting ();
  if v_run.id is null then
    v_run_token := app.open_accounting_posting('replay_execute', p_cause);
    v_run := app.current_accounting_posting ();
  end if;
  perform app.confirm_accounting_posting ();

  v_change := v_run.t_change;
  v_change_shift := app.closed_containing_shift (v_change);

  for v_t in
    select t.*
    from ledger_scratch.recompute_dep_target t
    order by t.economic_at, t.event_position, t.piece_position, t.operation_id
  loop
    select h.* into strict v_h
    from app.dependent_operation_heads h
    where h.id = v_t.operation_id;

    if v_h.cancelled_at is not null then
      continue;
    end if;

    -- This publication writes the basis that the walk built from the unwound
    -- cover events below. Record the pairs as used for the rest of the run, so
    -- that a later walk of the same item does not apply them a second time.
    -- A dry walk never reaches this function, and an event that no operation
    -- consumed in this walk is not recorded here.
    if coalesce(pg_catalog.cardinality(v_t.consumed_events), 0) > 0 then
      update ledger_scratch.accounting_run_context ctx
      set
        unwind_used_events = ctx.unwind_used_events || v_t.consumed_events,
        unwind_used_ops = ctx.unwind_used_ops
          || pg_catalog.array_fill(v_t.operation_id, array[pg_catalog.cardinality(v_t.consumed_events)])
      where ctx.backend_pid = pg_catalog.pg_backend_pid()
        and ctx.xact_id = pg_catalog.pg_current_xact_id()
        and ctx.active;
    end if;

    if v_h.pinned_shift_resolved then
      v_orig_shift := v_h.pinned_shift_id;
    else
      v_orig_shift := app.closed_containing_shift (v_h.economic_at);
    end if;

    v_waste_chain := null;
    if v_h.source_kind = 'waste' and v_h.source_id ~ '^[0-9]+$' then
      select w.request_id into v_waste_chain
      from app.waste_documents w
      where w.id = v_h.source_id::bigint;
    end if;

    select coalesce(max(sm.piece_position), v_h.piece_position)
    into v_piece
    from app.stock_movements sm
    where sm.dependent_operation_id = v_h.id
      and sm.dependent_operation_id is not null;

    v_posted_orig := false;
    v_posted_curr := false;
    v_curr_source_delta := 0;
    v_new_basis_diff := (v_h.basis_qty is distinct from v_t.new_basis_qty);

    if v_h.operation_kind = 'return' then
      for v_c in
        select
          coalesce(t.bucket, old_c.bucket) as bucket,
          coalesce(t.waste_reason, old_c.waste_reason) as waste_reason,
          coalesce(t.report_class, old_c.report_class) as report_class,
          coalesce(t.new_basis_amount, 0) as new_basis_amount,
          coalesce(t.new_required_amount, 0) as new_required_amount,
          coalesce(t.new_receipt_target, 0) as new_receipt_target,
          coalesce(t.new_orig_source_target, 0) as new_orig_source_target,
          coalesce(t.new_current_source_target, 0) as new_current_source_target,
          coalesce(old_c.basis_amount, 0) as old_basis_amount,
          coalesce(old_c.required_amount, 0) as old_required_amount,
          coalesce(old_c.posted_receipt_amount, 0) as old_posted_receipt,
          coalesce(old_c.posted_original_source_amount, 0) as old_posted_orig_src,
          coalesce(old_c.posted_current_date_source_amount, 0) as old_posted_curr_src,
          (old_c.operation_id is not null) as had_row
        from (
          select * from ledger_scratch.recompute_dep_class_target
          where operation_id = v_h.id
        ) t
        full join (
          select * from app.dependent_operation_class_amounts
          where operation_id = v_h.id
        ) old_c
          on t.bucket = old_c.bucket
         and t.waste_reason is not distinct from old_c.waste_reason
         and t.report_class is not distinct from old_c.report_class
        order by coalesce(t.bucket, old_c.bucket),
          coalesce(t.waste_reason, old_c.waste_reason, ''),
          coalesce(t.report_class, old_c.report_class, '')
      loop
        v_d_receipt := v_c.new_receipt_target - v_c.old_posted_receipt;
        v_d_orig_src := v_c.new_orig_source_target - v_c.old_posted_orig_src;
        v_d_curr_src := v_c.new_current_source_target - v_c.old_posted_curr_src;

        if v_d_receipt <> 0 then
          v_piece := v_piece + 1;
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_cause, v_h.item_id, 'closed_period'::app.movement_type, v_h.economic_at, 0, 0, v_d_receipt,
            false, null, 'closed_period', v_h.source_id, v_c.bucket, p_cause,
            case when v_c.bucket = 'waste' then 'waste' else 'sale' end,
            v_h.event_position, v_piece, v_run.id,
            v_h.id, 'effective_receipt', 'original_key',
            v_c.bucket, v_c.waste_reason, v_c.report_class
          ) returning id into v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_move, p_cause, v_h.source_kind, v_h.source_id, v_waste_chain, v_c.waste_reason, v_c.report_class
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_orig_shift);
          perform app.note_period_revision (v_move, v_orig_shift, v_c.bucket, v_d_receipt, v_h.item_id, p_cause);
          perform app.adjust_recognized_class (
            v_h.source_kind, v_h.source_id, v_h.item_id,
            v_c.bucket, v_c.waste_reason, v_c.report_class,
            0, -v_d_receipt, v_run.id, v_change
          );
          v_posted_orig := true;
        end if;

        if v_d_orig_src <> 0 then
          v_piece := v_piece + 1;
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_cause, v_h.item_id, 'closed_period'::app.movement_type, v_h.economic_at, 0, 0, v_d_orig_src,
            false, null, 'closed_period', v_h.source_id, v_c.bucket, p_cause,
            case when v_c.bucket = 'waste' then 'waste' else 'sale' end,
            v_h.event_position, v_piece, v_run.id,
            v_h.id, 'signed_source', 'original_key',
            v_c.bucket, v_c.waste_reason, v_c.report_class
          ) returning id into v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_move, p_cause, v_h.source_kind, v_h.source_id, v_waste_chain, v_c.waste_reason, v_c.report_class
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_orig_shift);
          perform app.note_period_revision (v_move, v_orig_shift, v_c.bucket, v_d_orig_src, v_h.item_id, p_cause);
          perform app.adjust_recognized_class (
            v_h.source_kind, v_h.source_id, v_h.item_id,
            v_c.bucket, v_c.waste_reason, v_c.report_class,
            0, -v_d_orig_src, v_run.id, v_change
          );
          v_posted_orig := true;
        end if;

        if v_d_curr_src <> 0 then
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_cause, v_h.item_id, 'closed_period'::app.movement_type, v_change, 0, 0, v_d_curr_src,
            false, null, 'closed_period', v_h.source_id, v_c.bucket, p_cause,
            case when v_c.bucket = 'waste' then 'waste' else 'sale' end,
            0, case when v_d_curr_src < 0 then 8 else 2 end, v_run.id,
            v_h.id, 'signed_source', 'current_date_source',
            v_c.bucket, v_c.waste_reason, v_c.report_class
          ) returning id into v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_move, p_cause, v_h.source_kind, v_h.source_id, v_waste_chain, v_c.waste_reason, v_c.report_class
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_change_shift);
          perform app.note_period_revision (v_move, v_change_shift, v_c.bucket, v_d_curr_src, v_h.item_id, p_cause);
          perform app.adjust_recognized_class (
            v_h.source_kind, v_h.source_id, v_h.item_id,
            v_c.bucket, v_c.waste_reason, v_c.report_class,
            0, -v_d_curr_src, v_run.id, v_change
          );
          v_curr_source_delta := v_curr_source_delta + v_d_curr_src;
          v_posted_curr := true;
        end if;

        if not v_c.had_row
        or v_c.new_basis_amount <> v_c.old_basis_amount
        or v_c.new_required_amount <> v_c.old_required_amount
        or v_d_receipt <> 0
        or v_d_orig_src <> 0
        or v_d_curr_src <> 0 then
          v_new_basis_diff := true;
          insert into app.dependent_operation_class_amounts (
            operation_id, bucket, waste_reason, report_class,
            booked_amount, basis_amount, required_amount,
            posted_receipt_amount, posted_original_source_amount, posted_current_date_source_amount
          ) values (
            v_h.id, v_c.bucket, v_c.waste_reason, v_c.report_class,
            0, v_c.new_basis_amount, v_c.new_required_amount,
            v_c.new_receipt_target, v_c.new_orig_source_target, v_c.new_current_source_target
          )
          on conflict (operation_id, bucket, waste_reason, report_class) do update set
            basis_amount = excluded.basis_amount,
            required_amount = excluded.required_amount,
            posted_receipt_amount = excluded.posted_receipt_amount,
            posted_original_source_amount = excluded.posted_original_source_amount,
            posted_current_date_source_amount = excluded.posted_current_date_source_amount;
        end if;
      end loop;

      -- Original-key cap allocation (COGS empty-weight fallback, zero source-recognition effect).
      v_d_cap := v_t.new_cap_allocation - coalesce(v_h.cap_allocation, 0);
      if v_d_cap <> 0 then
        v_piece := v_piece + 1;
        insert into app.stock_movements (
          batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
          is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
          closed_economic_kind, event_position, piece_position, accounting_run_id,
          dependent_operation_id, dependent_role, dependent_mode,
          posting_bucket, posting_waste_reason, posting_report_class
        ) values (
          p_cause, v_h.item_id, 'closed_period'::app.movement_type, v_h.economic_at, 0, 0, v_d_cap,
          false, null, 'closed_period', v_h.source_id, 'cogs', p_cause,
          null, v_h.event_position, v_piece, v_run.id,
          v_h.id, 'cap_allocation', 'cap_offset',
          'cogs', null, null
        ) returning id into v_move;

        insert into app.closed_period_sources (
          movement_id, closed_cause_id, source_kind, source_id
        ) values (
          v_move, p_cause, v_h.source_kind, v_h.source_id
        );
        insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_orig_shift);
        perform app.note_period_revision (v_move, v_orig_shift, 'cogs', v_d_cap, v_h.item_id, p_cause);

        insert into app.dependent_operation_class_amounts (
          operation_id, bucket, waste_reason, report_class,
          booked_amount, basis_amount, required_amount, posted_cap_amount
        ) values (
          v_h.id, 'cogs', null, null, 0, 0, 0, v_d_cap
        )
        on conflict (operation_id, bucket, waste_reason, report_class) do update set
          posted_cap_amount = app.dependent_operation_class_amounts.posted_cap_amount + excluded.posted_cap_amount;

        v_posted_orig := true;
      end if;

      -- Current-date held/consumed allocation & cap for frozen return's current_date_source delta.
      if v_curr_source_delta <> 0 then
        select b.on_hand_qty, b.on_hand_value
        into v_cur_qty, v_cur_val
        from ledger_scratch.recompute_bal b
        where b.item_id = v_h.item_id;

        v_cur_qty := coalesce(v_cur_qty, 0);
        v_cur_val := coalesce(v_cur_val, 0);
        v_on_now := greatest(v_cur_qty, 0::numeric);
        v_out := app.closed_net_outflow_qty (v_h.item_id, v_h.economic_at, v_change);
        v_den := v_on_now + v_out;
        v_known := v_t.receipt_movement_id is not null
          and app.closed_layer_known (v_h.item_id, v_t.receipt_movement_id, v_h.economic_at, v_change);

        if v_h.quantity_intent = 0 then
          v_held_qty := 0;
          v_raw := v_curr_source_delta;
        elsif v_known then
          v_held_qty := least(v_on_now, v_h.quantity_intent);
          v_raw := pg_catalog.round(v_curr_source_delta * v_held_qty / v_h.quantity_intent, 2);
        elsif v_den = 0 then
          v_held_qty := 0;
          v_raw := 0;
        else
          v_held_qty := v_h.quantity_intent * v_on_now / v_den;
          v_raw := pg_catalog.round(v_curr_source_delta * v_held_qty / v_h.quantity_intent, 2);
        end if;

        if v_cur_qty > 0 and v_raw < -v_cur_val then
          v_held := -v_cur_val;
          v_overflow := pg_catalog.round(v_raw - v_held, 2);
        else
          v_held := v_raw;
          v_overflow := 0;
        end if;

        v_natural := pg_catalog.round(v_curr_source_delta - v_raw, 2);
        v_weights := app.closed_bucket_weights (v_h.item_id, v_h.economic_at, v_change);
        v_weight_sum := v_weights[1] + v_weights[2] + v_weights[3] + v_weights[4];
        v_consume_sum := v_weights[1] + v_weights[2] + v_weights[3];

        if v_natural = 0 then
          v_nat_parts := array[0, 0, 0, 0]::numeric[];
        elsif v_weight_sum = 0 then
          v_nat_parts := array[v_natural, 0, 0, 0]::numeric[];
        else
          v_nat_parts := app.split_money (v_natural, v_weights);
        end if;

        if v_overflow = 0 then
          v_ovf_parts := array[0, 0, 0]::numeric[];
        elsif v_consume_sum = 0 then
          v_ovf_parts := array[v_overflow, 0, 0]::numeric[];
        else
          v_ovf_parts := app.split_money (v_overflow, array[v_weights[1], v_weights[2], v_weights[3]]);
        end if;

        v_parts := array[
          v_nat_parts[1] + v_ovf_parts[1],
          v_nat_parts[2] + v_ovf_parts[2],
          v_nat_parts[3] + v_ovf_parts[3]
        ]::numeric[];

        for v_bi in 1..3 loop
          v_cap_amt := -v_parts[v_bi];
          if v_cap_amt <> 0 then
            insert into app.stock_movements (
              batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
              is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
              closed_economic_kind, event_position, piece_position, accounting_run_id,
              dependent_operation_id, dependent_role, dependent_mode,
              posting_bucket, posting_waste_reason, posting_report_class
            ) values (
              p_cause, v_h.item_id, 'closed_period'::app.movement_type, v_change, 0, 0, v_cap_amt,
              false, null, 'closed_period', v_h.source_id, v_bucket_names[v_bi], p_cause,
              null, 0, case when v_cap_amt < 0 then 9 else 1 end, v_run.id,
              v_h.id, 'cap_allocation', 'current_date_cap_offset',
              v_bucket_names[v_bi], null, null
            ) returning id into v_move;

            insert into app.closed_period_sources (
              movement_id, closed_cause_id, source_kind, source_id
            ) values (
              v_move, p_cause, v_h.source_kind, v_h.source_id
            );
            insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_change_shift);
            perform app.note_period_revision (v_move, v_change_shift, v_bucket_names[v_bi], v_cap_amt, v_h.item_id, p_cause);

            insert into app.dependent_operation_class_amounts (
              operation_id, bucket, waste_reason, report_class,
              booked_amount, basis_amount, required_amount, posted_current_date_cap_amount
            ) values (
              v_h.id, v_bucket_names[v_bi], null, null, 0, 0, 0, v_cap_amt
            )
            on conflict (operation_id, bucket, waste_reason, report_class) do update set
              posted_current_date_cap_amount = app.dependent_operation_class_amounts.posted_current_date_cap_amount + excluded.posted_current_date_cap_amount;
          end if;
        end loop;

        if v_nat_parts[4] <> 0 then
          perform app.propagate_replayed_sort_share (
            p_cause, v_run.id, v_h.item_id, v_h.economic_at, v_change, v_change_shift,
            v_nat_parts[4], v_h.source_kind, v_h.source_id, 0, '{}'::uuid[]
          );
        end if;

        if v_held <> 0 then
          update ledger_scratch.recompute_bal b
          set
            on_hand_value = app.assert_recompute_range (b.on_hand_value + v_held, 2, true),
            avg_cost = case
              when b.on_hand_qty > 0 then app.assert_recompute_range (
                pg_catalog.round((b.on_hand_value + v_held) / b.on_hand_qty, 6),
                6,
                false
              )
              else b.avg_cost
            end
          where b.item_id = v_h.item_id;
        end if;
      end if;

      if v_new_basis_diff or v_posted_orig or v_posted_curr
      or not v_h.pinned_shift_resolved
      or v_h.effective_receipt_credit is distinct from v_t.new_effective_receipt
      or v_h.original_signed_source_credit is distinct from v_t.new_signed_source
      or v_h.certified_held_effect is distinct from v_t.new_held_effect
      or v_h.cap_allocation is distinct from v_t.new_cap_allocation then
        update app.dependent_operation_heads set
          basis_qty = v_t.new_basis_qty,
          effective_receipt_credit = v_t.new_effective_receipt,
          original_signed_source_credit = v_t.new_signed_source,
          certified_held_effect = v_t.new_held_effect,
          cap_allocation = v_t.new_cap_allocation,
          pinned_shift_id = case when pinned_shift_resolved then pinned_shift_id else v_orig_shift end,
          pinned_shift_resolved = true,
          last_run_id = v_run.id,
          updated_at = v_change
        where id = v_h.id;
      end if;

      if v_posted_orig or (v_t.is_mutable and v_new_basis_diff) then
        perform app.invalidate_checkpoints_from (v_h.item_id, v_h.economic_at, 'dependent_return');
      end if;
      if v_posted_curr then
        perform app.invalidate_checkpoints_from (v_h.item_id, v_change, 'dependent_return');
      end if;
    else
      -- Reclassification publication (paired from one signed retained basis).
      v_mode := case when v_t.is_mutable then 'original_key' else 'current_date_reclass' end;
      v_post_at := case when v_t.is_mutable then v_h.economic_at else v_change end;
      v_post_shift := case when v_t.is_mutable then v_orig_shift else v_change_shift end;

      for v_c in
        select
          coalesce(t.bucket, old_c.bucket) as bucket,
          coalesce(t.waste_reason, old_c.waste_reason) as waste_reason,
          coalesce(t.report_class, old_c.report_class) as report_class,
          coalesce(t.new_basis_amount, 0) as new_basis_amount,
          coalesce(t.new_required_amount, 0) as new_required_amount,
          coalesce(t.new_reclass_target, 0) as new_reclass_target,
          coalesce(old_c.basis_amount, 0) as old_basis_amount,
          coalesce(old_c.required_amount, 0) as old_required_amount,
          coalesce(old_c.posted_original_reclass_amount, 0) as old_posted_orig,
          coalesce(old_c.posted_current_date_reclass_amount, 0) as old_posted_curr,
          (old_c.operation_id is not null) as had_row
        from (
          select * from ledger_scratch.recompute_dep_class_target
          where operation_id = v_h.id
        ) t
        full join (
          select * from app.dependent_operation_class_amounts
          where operation_id = v_h.id
        ) old_c
          on t.bucket = old_c.bucket
         and t.waste_reason is not distinct from old_c.waste_reason
         and t.report_class is not distinct from old_c.report_class
        order by (
          coalesce(t.bucket, old_c.bucket) = v_h.new_bucket
          and coalesce(t.waste_reason, old_c.waste_reason) is not distinct from v_h.new_waste_reason
          and coalesce(t.report_class, old_c.report_class) is not distinct from v_h.new_report_class
        ),
        coalesce(t.bucket, old_c.bucket),
        coalesce(t.waste_reason, old_c.waste_reason, ''),
        coalesce(t.report_class, old_c.report_class, '')
      loop
        v_is_dest := (
          v_c.bucket = v_h.new_bucket
          and v_c.waste_reason is not distinct from v_h.new_waste_reason
          and v_c.report_class is not distinct from v_h.new_report_class
        );
        v_role := case when v_is_dest then 'reclass_in' else 'reclass_out' end;
        if v_t.is_mutable then
          v_d_reclass := v_c.new_reclass_target - v_c.old_posted_orig;
        else
          v_d_reclass := v_c.new_reclass_target - v_c.old_posted_curr;
        end if;

        if v_d_reclass <> 0 then
          v_piece := v_piece + 1;
          insert into app.stock_movements (
            batch_id, item_id, movement_type, occurred_at, quantity, unit_cost, total_cost,
            is_provisional, shift_id, source_type, source_id, closed_bucket, closed_cause_id,
            closed_economic_kind, event_position, piece_position, accounting_run_id,
            dependent_operation_id, dependent_role, dependent_mode,
            posting_bucket, posting_waste_reason, posting_report_class
          ) values (
            p_cause, v_h.item_id, 'closed_period'::app.movement_type, v_post_at, 0, 0, v_d_reclass,
            false, null, 'closed_period', v_h.source_id, v_c.bucket, p_cause,
            case when v_c.bucket = 'waste' then 'waste' else 'sale' end,
            case when v_t.is_mutable then v_h.event_position else 0 end, v_piece, v_run.id,
            v_h.id, v_role, v_mode,
            v_c.bucket, v_c.waste_reason, v_c.report_class
          ) returning id into v_move;

          insert into app.closed_period_sources (
            movement_id, closed_cause_id, source_kind, source_id, waste_chain_id, reason_code, report_class
          ) values (
            v_move, p_cause, v_h.source_kind, v_h.source_id, v_waste_chain, v_c.waste_reason, v_c.report_class
          );
          insert into app.movement_attributions (movement_id, shift_id) values (v_move, v_post_shift);
          perform app.note_period_revision (v_move, v_post_shift, v_c.bucket, v_d_reclass, v_h.item_id, p_cause);
          perform app.adjust_recognized_class (
            v_h.source_kind, v_h.source_id, v_h.item_id,
            v_c.bucket, v_c.waste_reason, v_c.report_class,
            0, -v_d_reclass, v_run.id, v_change
          );

          if v_t.is_mutable then
            v_posted_orig := true;
          else
            v_posted_curr := true;
          end if;
        end if;

        if not v_c.had_row
        or v_c.new_basis_amount <> v_c.old_basis_amount
        or v_c.new_required_amount <> v_c.old_required_amount
        or v_d_reclass <> 0 then
          v_new_basis_diff := true;
          insert into app.dependent_operation_class_amounts (
            operation_id, bucket, waste_reason, report_class,
            booked_amount, basis_amount, required_amount,
            posted_original_reclass_amount, posted_current_date_reclass_amount
          ) values (
            v_h.id, v_c.bucket, v_c.waste_reason, v_c.report_class,
            0, v_c.new_basis_amount, v_c.new_required_amount,
            case when v_t.is_mutable then v_c.new_reclass_target else v_c.old_posted_orig end,
            case when v_t.is_mutable then v_c.old_posted_curr else v_c.new_reclass_target end
          )
          on conflict (operation_id, bucket, waste_reason, report_class) do update set
            basis_amount = excluded.basis_amount,
            required_amount = excluded.required_amount,
            posted_original_reclass_amount = excluded.posted_original_reclass_amount,
            posted_current_date_reclass_amount = excluded.posted_current_date_reclass_amount;
        end if;
      end loop;

      if v_new_basis_diff or v_posted_orig or v_posted_curr
      or not v_h.pinned_shift_resolved
      or v_h.reclass_value is distinct from v_t.new_reclass_value then
        update app.dependent_operation_heads set
          basis_qty = v_t.new_basis_qty,
          reclass_value = v_t.new_reclass_value,
          pinned_shift_id = case when pinned_shift_resolved then pinned_shift_id else v_orig_shift end,
          pinned_shift_resolved = true,
          last_run_id = v_run.id,
          updated_at = v_change
        where id = v_h.id;
      end if;

      if v_posted_orig or (v_t.is_mutable and v_new_basis_diff) then
        perform app.invalidate_checkpoints_from (v_h.item_id, v_h.economic_at, 'dependent_reclass');
      end if;
      if v_posted_curr then
        perform app.invalidate_checkpoints_from (v_h.item_id, v_change, 'dependent_reclass');
      end if;
    end if;
  end loop;

  if v_run_token is not null then
    perform app.finish_accounting_posting (v_run_token);
  end if;
end;
$$;

revoke all on function app.replay_apply_dependent_return (bigint, bigint, boolean),
app.replay_apply_dependent_reclass (bigint),
app.publish_replayed_dependents (uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create function app.retire_movement_bases (
  p_movement_ids bigint[],
  p_cause uuid,
  p_confirm boolean
) returns bigint[] language plpgsql security definer
set
  search_path = '' as $$
declare
  v_id bigint;
  v_new bigint;
  v_ids bigint[] := '{}'::bigint[];
  v_items uuid[];
  v_item uuid;
  v_type app.movement_type;
  v_rev_type app.movement_type;
  v_qty numeric(20, 6);
  v_total numeric(14, 2);
  v_unit numeric(20, 6);
  v_adj numeric(14, 2);
  v_adj_unit numeric(20, 6);
  v_at timestamptz;
  v_shift text;
  v_prov boolean;
  v_event bigint;
  v_piece integer;
  v_rev_total numeric(14, 2);
  v_rev_unit numeric(20, 6);
  v_resolved text;
  v_comp record;
  v_token uuid;
  v_run app.accounting_runs;
  v_deficit app.accounting_piece_keys;
  v_inflow app.accounting_piece_keys;
  v_inflow_piece_id bigint;
  v_cancelled_b numeric(14,2);
  v_split record;
begin
  perform app.assert_ledger_lock_held ();

  if p_cause is null then
    raise exception 'cause batch is required'
      using errcode = '22023';
  end if;

  if p_movement_ids is null
  or coalesce(pg_catalog.array_length(p_movement_ids, 1), 0) = 0
  or exists (
    select
      1
    from
      pg_catalog.unnest (p_movement_ids) as listed (id)
    where
      listed.id is null
  ) then
    raise exception 'movement ids are required'
      using errcode = '22023';
  end if;

  if (
    select
      count(*)
    from
      pg_catalog.unnest (p_movement_ids) as listed (id)
  ) is distinct from (
    select
      count(distinct listed.id)
    from
      pg_catalog.unnest (p_movement_ids) as listed (id)
  ) then
    raise exception 'duplicate movement id'
      using errcode = '22023';
  end if;

  perform app.lock_owner_sync_shares ();

  if (
    select
      count(*)
    from
      app.stock_movements sm
    where
      sm.id = any (p_movement_ids)
  ) is distinct from coalesce(pg_catalog.array_length(p_movement_ids, 1), 0) then
    raise exception 'unknown movement'
      using errcode = '22023';
  end if;

  select
    coalesce(
      pg_catalog.array_agg(
        distinct sm.item_id
        order by
          sm.item_id
      ),
      '{}'::uuid[]
    )
  into v_items
  from
    app.stock_movements sm
  where
    sm.id = any (p_movement_ids);

  perform app.prepare_balance_locks (app.recompute_item_set (v_items));

  v_token := app.open_accounting_posting('retire_movements', p_cause);
  v_run := app.current_accounting_posting();

  for v_id in
    select
      sm.id
    from
      app.stock_movements sm
    where
      sm.id = any (p_movement_ids)
    order by
      sm.id
  loop
    select
      sm.item_id,
      sm.movement_type,
      sm.quantity,
      sm.total_cost,
      sm.unit_cost,
      sm.occurred_at,
      sm.shift_id,
      sm.is_provisional,
      sm.event_position,
      sm.piece_position
    into
      v_item,
      v_type,
      v_qty,
      v_total,
      v_unit,
      v_at,
      v_shift,
      v_prov,
      v_event,
      v_piece
    from
      app.stock_movements sm
    where
      sm.id = v_id
    for share;

    if v_type = 'sale' then
      v_rev_type := 'sale_reversal';
    elsif v_type = 'waste' then
      v_rev_type := 'waste_reversal';
    else
      raise exception 'only a sale or waste movement can be reversed'
        using errcode = '22023';
    end if;

    if exists (
      select
        1
      from
        app.stock_movements rev
      where
        rev.reverses_movement_id = v_id
    ) then
      raise exception 'movement is already reversed'
        using errcode = '22023';
    end if;

    select
      coalesce(sum(ca.total_cost), 0),
      coalesce(sum(ca.unit_cost), 0)
    into
      v_adj,
      v_adj_unit
    from
      app.stock_movements ca
    where
      ca.adjusts_movement_id = v_id
      and ca.movement_type = 'cost_adjustment';

    v_rev_total := app.assert_recompute_range (-(v_total + v_adj), 2, true);
    v_rev_unit := app.assert_recompute_range (v_unit + v_adj_unit, 6, true);

    -- Pin the target's shift attribution before copying it, so a later
    -- boundary change cannot give the reversal a different shift.
    if v_shift is null
    and not exists (
      select
        1
      from
        app.movement_attributions ma
      where
        ma.movement_id = v_id
    ) then
      perform app.shift_for_target (v_id);
    end if;

    insert into
      app.stock_movements (
        batch_id,
        item_id,
        movement_type,
        occurred_at,
        quantity,
        unit_cost,
        total_cost,
        is_provisional,
        shift_id,
        source_type,
        source_id,
        reverses_movement_id,
        event_position,
        piece_position,
        engine_valued,
        accounting_run_id
      )
    values
      (
        p_cause,
        v_item,
        v_rev_type,
        v_at,
        -v_qty,
        v_rev_unit,
        v_rev_total,
        v_prov,
        v_shift,
        'reversal',
        v_id::text,
        v_id,
        v_event,
        v_piece,
        false,
        v_run.id
      )
    returning
      id into v_new;

    insert into
      app.movement_attributions (movement_id, shift_id)
    select
      v_new,
      ma.shift_id
    from
      app.movement_attributions ma
    where
      ma.movement_id = v_id
      and not exists (
        select
          1
        from
          app.movement_attributions existing
        where
          existing.movement_id = v_new
      );

    v_resolved := app.shift_for_target (v_new);

    -- One revision for the reversal itself. Replay does not see the pair, so
    -- the generic adjustment loop does not note it again.
    perform app.note_period_revision (
      v_new,
      v_resolved,
      app.profit_bucket (v_rev_type),
      v_rev_total,
      v_item,
      p_cause
    );

    v_ids := v_ids || v_new;
  end loop;

  perform app.confirm_accounting_posting ();
  foreach v_new in array v_ids loop
    select k.* into v_deficit
    from app.stock_movements rev
    join app.accounting_piece_keys k on k.movement_id = rev.reverses_movement_id
    where rev.id = v_new;

    if v_deficit.id is not null then
      for v_inflow_piece_id in
        select pair.inflow_piece_id
        from app.deficit_settlements pair
        where pair.deficit_piece_id = v_deficit.id and pair.settled_qty > 0
        order by pair.inflow_piece_id
      loop
        select k.* into strict v_inflow
        from app.accounting_piece_keys k where k.id = v_inflow_piece_id;
        perform app.publish_settlement_target(v_run, v_deficit, v_inflow,
          'inactive', 0, 0, 0, 0, v_new, p_cause);
      end loop;
    end if;

    select coalesce(sum(split.amount), 0) into v_cancelled_b
    from app.reversal_settlement_splits split where split.reversal_movement_id = v_new;

    insert into app.reversal_settlement_splits (
      reversal_movement_id, line_no, split_kind, quantity, amount, bucket, waste_reason, report_class
    )
    select rev.id, 1, 'base', rev.quantity, rev.total_cost - v_cancelled_b,
      coalesce(v_deficit.initial_bucket, app.profit_bucket(rev.movement_type)),
      v_deficit.initial_waste_reason, v_deficit.initial_report_class
    from app.stock_movements rev where rev.id = v_new;

    if v_deficit.id is not null and v_deficit.source_kind in ('order', 'waste') then
      for v_split in
        select s.split_kind, s.quantity, s.amount, s.bucket, s.waste_reason, s.report_class
        from app.reversal_settlement_splits s
        where s.reversal_movement_id = v_new
        order by s.line_no
      loop
        perform app.adjust_recognized_class (
          v_deficit.source_kind,
          v_deficit.source_id,
          v_deficit.item_id,
          v_split.bucket,
          v_split.waste_reason,
          v_split.report_class,
          case when v_split.split_kind = 'base' then -v_split.quantity else 0 end,
          -v_split.amount,
          v_run.id,
          v_run.t_change
        );
      end loop;
    end if;
  end loop;

  if not p_confirm then
    perform app.finish_accounting_posting(v_token);
    return v_ids;
  end if;

  for v_comp in
    select
      c.member_ids
    from
      app.replay_components (v_items) c
  loop
    perform app.replay_component (v_comp.member_ids, '[]'::jsonb, p_cause, true);
  end loop;

  perform app.finish_accounting_posting(v_token);
  return v_ids;
end;
$$;

revoke all on function app.retire_movement_bases (bigint[], uuid, boolean)
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.retire_movements (p_movement_ids bigint[], p_cause uuid) returns bigint[] language sql security definer
set
  search_path = '' as $$
  select app.retire_movement_bases(p_movement_ids, p_cause, true);
$$;

create function app.post_engine_outflow_bases (p_lines jsonb, p_retire_cause uuid) returns uuid language plpgsql security definer
set
  search_path = '' as $$
declare
  v_batch uuid;
  v_elem jsonb;
  v_item uuid;
  v_type text;
  v_at timestamptz;
  v_qty numeric;
  v_shift text;
  v_source text;
  v_note text;
  v_event bigint;
  v_n integer := 0;
  v_items uuid[] := '{}'::uuid[];
  v_times timestamptz[] := '{}'::timestamptz[];
  v_types text[] := '{}'::text[];
  v_pending jsonb := '[]'::jsonb;
  v_line jsonb;
  v_posted record;
  v_comp record;
  v_comp_pending jsonb;
  v_run app.accounting_runs;
  v_token uuid;
  v_cause uuid;
  v_ctx ledger_scratch.accounting_run_context;
  v_bucket text;
  v_reason text;
  v_report text;
begin
  perform app.assert_ledger_lock_held ();

  perform app.lock_owner_sync_shares ();

  if p_lines is null
  or pg_catalog.jsonb_typeof(p_lines) <> 'array'
  or pg_catalog.jsonb_array_length(p_lines) = 0 then
    raise exception 'p_lines must be a non-empty jsonb array'
      using errcode = '22023';
  end if;

  v_batch := pg_catalog.gen_random_uuid ();

  for v_elem in
    select
      elem.value
    from
      pg_catalog.jsonb_array_elements(p_lines) as elem (value)
  loop
    if pg_catalog.jsonb_typeof(v_elem) <> 'object' then
      raise exception 'each outflow line must be a jsonb object'
        using errcode = '22023';
    end if;

    v_item := (v_elem ->> 'item_id')::uuid;
    v_type := v_elem ->> 'movement_type';
    v_at := (v_elem ->> 'occurred_at')::timestamptz;
    v_qty := (v_elem ->> 'quantity')::numeric;
    v_shift := v_elem ->> 'shift_id';
    v_source := v_elem ->> 'source_id';
    v_note := v_elem ->> 'note';

    if v_item is null
    or v_type is null
    or v_at is null
    or v_qty is null then
      raise exception 'item_id, movement_type, occurred_at, and quantity are required'
        using errcode = '22023';
    end if;

    if not pg_catalog.isfinite(v_at) then
      raise exception 'occurred_at must be a finite timestamp'
        using errcode = '22023';
    end if;

    if v_qty in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
    or v_qty <= 0 then
      raise exception 'outflow quantity must be a finite number > 0'
        using errcode = '22023';
    end if;

    if v_type not in ('sale', 'waste') then
      raise exception 'engine outflow movement_type must be sale or waste'
        using errcode = '22023';
    end if;

    if not exists (
      select
        1
      from
        app.stock_items si
      where
        si.id = v_item
    ) then
      raise exception 'unknown stock_item id: %',
      v_item
        using errcode = '22023';
    end if;

    v_event := null;

    if v_elem ? 'event_position'
    and v_elem ->> 'event_position' is not null then
      v_event := (v_elem ->> 'event_position')::bigint;
    end if;

    v_n := v_n + 1;
    v_items := v_items || v_item;
    v_times := v_times || v_at;
    v_types := v_types || v_type;
    v_line := pg_catalog.jsonb_build_object(
      'line_key',
      v_n,
      'batch_id',
      v_batch,
      'item_id',
      v_item,
      'movement_type',
      v_type,
      'occurred_at',
      v_at,
      'quantity',
      -v_qty,
      'unit_cost',
      0,
      'total_cost',
      0,
      'is_input_total',
      false,
      'shift_id',
      v_shift,
      'source_type',
      'engine',
      'source_id',
      v_source,
      'note',
      v_note,
      'engine_valued',
      true,
      'piece_position',
      2 * (v_n - 1)
    );

    if v_event is not null then
      v_line := v_line || pg_catalog.jsonb_build_object('event_position', v_event);
    end if;

    v_pending := v_pending || pg_catalog.jsonb_build_array(v_line);
  end loop;

  -- Same helper and error text as post_backdated_batch, before either replay.
  -- A later opening must not cover a line dated before it.
  perform app.assert_not_before_opening (v_items, v_times, v_types);

  v_cause := coalesce(p_retire_cause, v_batch);
  v_token := app.open_accounting_posting('post_engine_outflows', v_cause);
  v_run := app.current_accounting_posting();

  select ctx.*
  into v_ctx
  from ledger_scratch.accounting_run_context ctx
  where ctx.backend_pid = pg_catalog.pg_backend_pid()
    and ctx.xact_id = pg_catalog.pg_current_xact_id_if_assigned()
    and ctx.active;

  if p_retire_cause is not null then
    v_items := v_items || array(
      select distinct rev.item_id from app.stock_movements rev
      where rev.batch_id = p_retire_cause and rev.reverses_movement_id is not null
    );
  end if;

  -- The replay scratch holds one component at a time, so each component is
  -- valued, inserted and confirmed before the next one starts.
  for v_comp in
    select
      c.member_ids
    from
      app.replay_components (v_items) c
  loop
    select
      coalesce(
        pg_catalog.jsonb_agg(
          pend.value
          order by
            (pend.value ->> 'line_key')::integer
        ),
        '[]'::jsonb
      )
    into v_comp_pending
    from
      pg_catalog.jsonb_array_elements(v_pending) as pend (value)
    where
      (pend.value ->> 'item_id')::uuid = any (v_comp.member_ids);

    perform app.replay_component (v_comp.member_ids, v_comp_pending, v_cause, false);

    for v_posted in
      insert into
        app.stock_movements (
          batch_id,
          item_id,
          movement_type,
          occurred_at,
          quantity,
          unit_cost,
          total_cost,
          is_provisional,
          shift_id,
          source_type,
          source_id,
          note,
          engine_valued,
          event_position,
          piece_position,
          accounting_run_id
        )
      select
        v_batch,
        piece.item_id,
        piece.movement_type,
        piece.occurred_at,
        piece.quantity,
        piece.unit_cost,
        piece.total_cost,
        piece.is_provisional,
        piece.shift_id,
        piece.source_type,
        piece.source_id,
        piece.note,
        true,
        pending_row.event_position,
        pg_catalog.row_number() over (
          partition by
            pending_row.event_position,
            piece.occurred_at
          order by
            piece.line_key,
            piece.piece_no
        )::integer,
        v_run.id
      from
        ledger_scratch.recompute_piece piece
        join ledger_scratch.recompute_row pending_row on pending_row.line_key = piece.line_key
        and pending_row.is_pending
      order by
        piece.line_key,
        piece.piece_no
      returning
        id,
        item_id,
        movement_type,
        occurred_at,
        quantity,
        total_cost,
        event_position,
        piece_position
    loop
      -- One revision for the posted piece. The confirming replay notes only a
      -- later valuation adjustment, whose source id is the adjustment row.
      perform app.note_period_revision (
        v_posted.id,
        app.shift_for_target (v_posted.id),
        app.profit_bucket (v_posted.movement_type),
        v_posted.total_cost,
        v_posted.item_id,
        v_batch
      );

      if v_ctx.source_kind in ('order', 'waste') and v_ctx.source_id is not null then
        v_bucket := app.profit_bucket (v_posted.movement_type);
        v_reason := case when v_ctx.source_kind = 'waste' then v_ctx.waste_reason end;
        v_report := coalesce(
          v_ctx.report_class,
          case
            when v_ctx.source_kind = 'order' and v_posted.movement_type = 'waste' then 'prepared_waste'
            when v_ctx.source_kind = 'waste' then 'manual'
          end
        );

        insert into app.accounting_piece_keys (
          item_id, origin_kind, movement_id, occurred_at, ord_class,
          event_position, piece_position, tie_breaker, source_kind, source_id,
          initial_bucket, initial_waste_reason, initial_report_class
        ) values (
          v_posted.item_id, 'movement', v_posted.id, v_posted.occurred_at, 0,
          coalesce(v_posted.event_position, v_posted.id), coalesce(v_posted.piece_position, 0), v_posted.id,
          v_ctx.source_kind, v_ctx.source_id, v_bucket, v_reason, v_report
        ) on conflict (movement_id) do nothing;

        perform app.ensure_source_class_interval (
          v_ctx.source_kind, v_ctx.source_id, v_posted.item_id,
          v_posted.occurred_at, coalesce(v_posted.event_position, v_posted.id),
          v_bucket, v_reason, v_report, null
        );

        perform app.adjust_recognized_class (
          v_ctx.source_kind, v_ctx.source_id, v_posted.item_id,
          v_bucket, v_reason, v_report,
          -v_posted.quantity, -v_posted.total_cost, v_run.id, v_run.t_change
        );
      end if;
    end loop;

    perform app.replay_component (v_comp.member_ids, '[]'::jsonb, v_cause, true);
  end loop;

  perform app.finish_accounting_posting(v_token);
  return v_batch;
end;
$$;

revoke all on function app.post_engine_outflow_bases (jsonb, uuid)
from
  public,
  anon,
  authenticated,
  service_role;

create or replace function app.post_engine_outflows (p_lines jsonb) returns uuid language sql security definer
set
  search_path = '' as $$
  select app.post_engine_outflow_bases(p_lines, null);
$$;

create or replace function app.apply_inflow_movement (
  p_batch_id uuid,
  p_item_id uuid,
  p_movement_type app.movement_type,
  p_occurred_at timestamptz,
  p_in_qty numeric(20, 6),
  p_in_unit_cost numeric(20, 6),
  p_shift_id text,
  p_source_type text,
  p_source_id text,
  p_note text,
  p_in_total_cost numeric(14, 2) default null
) returns void language plpgsql security definer
set
  search_path = '' as $$
declare
  v_bal app.item_balances;
  v_inflow_unit_cost numeric(20, 6);
  v_inflow_total_cost numeric(14, 2);
  v_delta_value numeric(14, 2);
  v_remaining_qty numeric(20, 6);
  v_remaining_inflow_value numeric(14, 2);
  v_covered_qty numeric(20, 6);
  v_covered_inflow_value numeric(14, 2);
  v_covered_prov_value numeric(14, 2);
  v_adj_unit_cost numeric(20, 6);
  v_adj_total_cost numeric(14, 2);
  v_prior_pos_qty numeric(20, 6);
  v_on_hand_value_after_cover numeric(14, 2);
  v_new_avg_cost numeric(20, 6);
  v_has_deficit boolean;
  v_use_queue boolean := false;
  v_def_move_id bigint;
  r_def record;
  v_inflow_id bigint;
  v_run_token uuid;
  v_run app.accounting_runs;
  v_inflow app.accounting_piece_keys;
  v_deficit app.accounting_piece_keys;
begin
  if p_in_qty is null
  or p_in_qty in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
  or p_in_qty <= 0 then
    raise exception 'inflow quantity must be a finite number > 0'
      using errcode = '22023';
  end if;

  v_bal := app.lock_and_validate_item_balance (p_item_id, p_occurred_at);

  if p_movement_type = 'count_adjustment' then
    v_inflow_unit_cost := v_bal.avg_cost;
  else
    v_inflow_unit_cost := p_in_unit_cost;
  end if;

  if v_inflow_unit_cost is null
  or v_inflow_unit_cost in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
  or v_inflow_unit_cost < 0 then
    raise exception 'inflow unit_cost must be a finite number >= 0'
      using errcode = '22023';
  end if;

  if p_in_total_cost is not null then
    if p_in_total_cost in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
    or p_in_total_cost < 0 then
      raise exception 'inflow total_cost must be a finite number >= 0'
        using errcode = '22023';
    end if;
    v_inflow_total_cost := p_in_total_cost;
  else
    v_inflow_total_cost := pg_catalog.round(p_in_qty * v_inflow_unit_cost, 2);
  end if;

  v_run_token := app.open_accounting_posting('apply_inflow_movement', p_batch_id);
  v_run := app.current_accounting_posting();

  insert into
    app.stock_movements (
      batch_id,
      item_id,
      movement_type,
      occurred_at,
      quantity,
      unit_cost,
      total_cost,
      is_provisional,
      shift_id,
      source_type,
      source_id,
      note,
      accounting_run_id
    )
  values
    (
      p_batch_id,
      p_item_id,
      p_movement_type,
      p_occurred_at,
      p_in_qty,
      v_inflow_unit_cost,
      v_inflow_total_cost,
      false,
      p_shift_id,
      p_source_type,
      p_source_id,
      p_note,
      v_run.id
    )
  returning
    id into v_inflow_id;

  perform app.confirm_accounting_posting ();

  v_delta_value := v_inflow_total_cost;
  v_remaining_qty := p_in_qty;
  v_remaining_inflow_value := v_inflow_total_cost;

  -- Cover uncovered deficits in logical order via app.open_deficit_queue
  -- (open_deficit_queue_fifo_idx, LIMIT 1 per slice) so forward receipts
  -- against 20,000+ open deficits never scan or sort the whole queue.
  v_use_queue := exists (
    select 1
    from app.open_deficit_queue q
    where q.item_id = p_item_id
      and q.qty_uncovered > 0
    limit 1
  );

  if v_use_queue then
    loop
      exit when v_remaining_qty <= 0;

      select
        q.piece_id,
        k.movement_id,
        k.count_id,
        k.count_line_no,
        q.qty_uncovered,
        q.value_uncovered,
        q.provisional_unit_cost
      into r_def
      from app.open_deficit_queue q
      join app.accounting_piece_keys k on k.id = q.piece_id
      where q.item_id = p_item_id
        and q.qty_uncovered > 0
      order by
        q.occurred_at asc,
        q.ord_class asc,
        q.event_position asc,
        q.piece_position asc,
        q.tie_breaker asc
      limit 1
      for update of q;

      exit when not found;

      select slice.quantity, slice.provisional_value, slice.inflow_value
      into strict v_covered_qty, v_covered_prov_value, v_covered_inflow_value
      from app.settlement_slice(v_remaining_qty, v_remaining_inflow_value,
        r_def.qty_uncovered, r_def.value_uncovered) slice;

      exit when v_covered_qty <= 0;

      if v_inflow.id is null then
        v_inflow := app.settlement_movement_piece(v_inflow_id);
      end if;

      select k.* into strict v_deficit
      from app.accounting_piece_keys k
      where k.id = r_def.piece_id;

      v_adj_unit_cost := v_inflow_unit_cost - r_def.provisional_unit_cost;
      v_adj_total_cost := v_covered_prov_value - v_covered_inflow_value;

      perform app.publish_settlement_target(v_run, v_deficit, v_inflow, 'fifo',
        v_covered_qty, v_covered_prov_value, v_covered_inflow_value, v_adj_unit_cost, null, p_batch_id);

      v_def_move_id := r_def.movement_id;
      if v_def_move_id is null and r_def.count_id is not null then
        select s.movement_id into v_def_move_id
        from app.stock_count_postings s
        join app.provisional_deficits pd on pd.movement_id = s.movement_id and pd.qty_uncovered > 0
        where s.count_id = r_def.count_id and s.line_no = r_def.count_line_no
        order by s.movement_id
        limit 1;
      end if;

      if v_def_move_id is not null then
        update app.provisional_deficits
        set
          qty_uncovered = qty_uncovered - v_covered_qty,
          value_uncovered = value_uncovered - v_covered_prov_value
        where
          movement_id = v_def_move_id;
      end if;

      if r_def.qty_uncovered <= v_covered_qty then
        delete from app.open_deficit_queue
        where piece_id = r_def.piece_id;
      else
        update app.open_deficit_queue
        set
          qty_uncovered = qty_uncovered - v_covered_qty,
          value_uncovered = value_uncovered - v_covered_prov_value
        where piece_id = r_def.piece_id;
      end if;

      v_remaining_qty := v_remaining_qty - v_covered_qty;
      v_remaining_inflow_value := v_remaining_inflow_value - v_covered_inflow_value;
      v_delta_value := v_delta_value + v_adj_total_cost;
    end loop;
  else
    -- Legacy fallback only for un-queued pre-cutover provisional_deficits (until 8f).
    for r_def in
      select
        pd.movement_id,
        pd.qty_uncovered,
        pd.value_uncovered,
        pd.provisional_unit_cost,
        sm.movement_type as prov_type,
        sm.occurred_at as prov_at
      from
        app.provisional_deficits pd
        join app.stock_movements sm on sm.id = pd.movement_id
      where
        pd.item_id = p_item_id
        and pd.qty_uncovered > 0
      order by
        sm.occurred_at asc,
        case
          when sm.movement_type = 'count_adjustment'
          and exists (
            select
              1
            from
              app.stock_count_lines scl
            where
              scl.movement_id = sm.id
          ) then 1
          else 0
        end asc,
        coalesce(sm.event_position, sm.id) asc,
        coalesce(sm.piece_position, 0) asc,
        sm.id asc
      for update of pd
    loop
      exit when v_remaining_qty <= 0;

      select slice.quantity, slice.provisional_value, slice.inflow_value
      into strict v_covered_qty, v_covered_prov_value, v_covered_inflow_value
      from app.settlement_slice(v_remaining_qty, v_remaining_inflow_value,
        r_def.qty_uncovered, r_def.value_uncovered) slice;

      if v_inflow.id is null then
        v_inflow := app.settlement_movement_piece(v_inflow_id);
      end if;
      v_deficit := app.settlement_movement_piece(r_def.movement_id);
      v_adj_unit_cost := v_inflow_unit_cost - r_def.provisional_unit_cost;
      v_adj_total_cost := v_covered_prov_value - v_covered_inflow_value;

      perform app.publish_settlement_target(v_run, v_deficit, v_inflow, 'fifo',
        v_covered_qty, v_covered_prov_value, v_covered_inflow_value, v_adj_unit_cost, null, p_batch_id);

      update app.provisional_deficits
      set
        qty_uncovered = qty_uncovered - v_covered_qty,
        value_uncovered = value_uncovered - v_covered_prov_value
      where
        movement_id = r_def.movement_id;

      v_remaining_qty := v_remaining_qty - v_covered_qty;
      v_remaining_inflow_value := v_remaining_inflow_value - v_covered_inflow_value;
      v_delta_value := v_delta_value + v_adj_total_cost;
    end loop;
  end if;

  v_prior_pos_qty := greatest(v_bal.on_hand_qty, 0::numeric(20, 6));
  v_on_hand_value_after_cover := case
    when v_bal.on_hand_qty > 0 then greatest(v_bal.on_hand_value, 0::numeric(14, 2))
    else 0::numeric(14, 2)
  end;

  if v_prior_pos_qty + v_remaining_qty > 0 then
    v_new_avg_cost := pg_catalog.round(
      (v_on_hand_value_after_cover + v_remaining_inflow_value) / (v_prior_pos_qty + v_remaining_qty),
      6
    );
  elsif p_movement_type in ('purchase', 'sort_in')
  or (
    p_movement_type = 'opening'
    and v_inflow_unit_cost > 0
  ) then
    v_new_avg_cost := v_inflow_unit_cost;
  else
    v_new_avg_cost := v_bal.avg_cost;
  end if;

  if v_use_queue then
    select
      exists (
        select
          1
        from
          app.open_deficit_queue q
        where
          q.item_id = p_item_id
          and q.qty_uncovered > 0
      )
    into v_has_deficit;
  else
    select
      exists (
        select
          1
        from
          app.provisional_deficits pd
        where
          pd.item_id = p_item_id
          and pd.qty_uncovered > 0
      )
    into v_has_deficit;
  end if;

  -- Put any piaster rounding remainder on on_hand_value so ledger sum == on_hand_value at all times.
  update app.item_balances
  set
    on_hand_qty = v_bal.on_hand_qty + p_in_qty,
    on_hand_value = v_bal.on_hand_value + v_delta_value,
    avg_cost = v_new_avg_cost,
    last_occurred_at = p_occurred_at,
    has_uncovered_deficit = v_has_deficit
  where
    item_id = p_item_id;

  if v_bal.last_occurred_at is not null
  and p_occurred_at <= v_bal.last_occurred_at then
    perform app.invalidate_checkpoints_from (p_item_id, p_occurred_at, 'movement');
  end if;

  perform app.finish_accounting_posting(v_run_token);
end;
$$;

-- A closed correction keeps the predecessor and posts the difference. It has a
-- posting batch and no reversal batch. A closed void keeps batch_id null and
-- stores the return batch in retire_batch_id.
alter table app.waste_documents
drop constraint waste_documents_retire_chk;

alter table app.waste_documents
add constraint waste_documents_retire_chk check (
  (
    predecessor_id is null
    and retire_batch_id is null
  )
  or (
    predecessor_id is not null
    and retire_batch_id is not null
  )
  or (
    predecessor_id is not null
    and retire_batch_id is null
    and batch_id is not null
    and not is_void
  )
);

comment on column app.waste_documents.retire_batch_id is 'Batch that removed the predecessor''s effect. An in-window correction stores the reversal batch. A closed void stores the return batch. A closed correction that still posts a replacement leaves this null. Null for a first document.';

create or replace function app.record_waste (p_request_id uuid, p_document jsonb) returns jsonb language plpgsql volatile security definer
set
  search_path = ''
set
  lock_timeout = '2s'
set
  statement_timeout = '15s' as $$
declare
  v_posting_token uuid;
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_pred_text text;
  v_pred bigint;
  v_n integer;
  v_void boolean;
  v_at_text text;
  v_at timestamptz;
  v_reason text;
  v_expl text;
  v_elem jsonb;
  v_ord bigint;
  v_item uuid;
  v_qty numeric;
  v_unit text;
  v_code text;
  v_base text;
  v_factor numeric;
  v_source text;
  v_ver uuid;
  v_base_qty numeric;
  v_norm jsonb := '[]'::jsonb;
  v_res jsonb := '[]'::jsonb;
  v_seen uuid[] := '{}'::uuid[];
  v_hash text;
  v_req record;
  v_prev app.waste_documents%rowtype;
  v_shift text;
  v_event bigint;
  v_items uuid[];
  v_old_ids bigint[];
  v_retire_batch uuid := null;
  v_batch uuid := null;
  v_lines jsonb;
  v_detail text;
  v_blocked uuid[];
  v_doc bigint;
  v_root bigint;
  v_diff record;
  v_kind text;
  v_result jsonb;
  v_closed_waste boolean := false;
  v_first_closed boolean := false;
  v_chain_doc_ids bigint[];
  v_any_live_closed boolean := false;
  v_whole_closed boolean := false;
  v_class_changed boolean := false;
  v_dep_res jsonb := '[]'::jsonb;
  v_engine_res jsonb := '[]'::jsonb;
  v_phys_retire_ids bigint[] := '{}'::bigint[];
  v_phys_retire_items uuid[] := '{}'::uuid[];
  v_rem_retire_items uuid[] := '{}'::uuid[];
  v_unwind_items uuid[] := '{}'::uuid[];
  v_dep_batch uuid := null;
  v_dep_items uuid[] := '{}'::uuid[];
  v_dep_piece integer := 0;
  v_dep_prior bigint;
  v_dep_out record;
  v_rec_qty_w numeric(20, 6);
  v_item_row record;
  v_comp record;
  v_uw_chain uuid;
begin
  if coalesce(app.is_owner (), false) is not true then
    raise exception 'insufficient_privilege'
      using errcode = '42501';
  end if;

  if p_request_id is null
  or p_document is null
  or pg_catalog.jsonb_typeof (p_document) <> 'object'
  or exists (
    select
      1
    from
      pg_catalog.jsonb_object_keys(p_document) k
    where
      k not in (
        'occurred_at',
        'reason_code',
        'explanation',
        'predecessor_id',
        'lines'
      )
  )
  or pg_catalog.jsonb_typeof (p_document -> 'lines') is distinct from 'array'
  or pg_catalog.jsonb_typeof (p_document -> 'predecessor_id') not in ('string', 'null')
  or pg_catalog.jsonb_typeof (p_document -> 'occurred_at') not in ('string', 'null')
  or pg_catalog.jsonb_typeof (p_document -> 'reason_code') not in ('string', 'null')
  or pg_catalog.jsonb_typeof (p_document -> 'explanation') not in ('string', 'null') then
    raise exception 'invalid waste document'
      using errcode = '22023';
  end if;

  v_pred_text := p_document ->> 'predecessor_id';

  if v_pred_text is not null
  and v_pred_text !~ '^[1-9][0-9]{0,17}$' then
    raise exception 'invalid predecessor id'
      using errcode = '22023';
  end if;

  v_pred := v_pred_text::bigint;
  v_n := pg_catalog.jsonb_array_length(p_document -> 'lines');

  if v_n > 50 then
    raise exception 'a waste document has at most 50 lines'
      using errcode = '22023';
  end if;

  if v_n = 0
  and v_pred is null then
    raise exception 'a waste document needs at least one line'
      using errcode = '22023';
  end if;

  v_void := v_n = 0;

  if v_void then
    if (p_document ->> 'occurred_at') is not null
    or (p_document ->> 'reason_code') is not null
    or (p_document ->> 'explanation') is not null then
      raise exception 'a void carries no time, reason or explanation'
        using errcode = '22023';
    end if;
  else
    v_at_text := p_document ->> 'occurred_at';
    v_reason := p_document ->> 'reason_code';
    v_expl := nullif(pg_catalog.btrim (p_document ->> 'explanation'), '');

    if v_at_text is null
    or v_at_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]{1,6})?)?(Z|[+-][0-9]{2}:[0-9]{2})$' then
      raise exception 'occurred_at must be an ISO timestamp with an offset'
        using errcode = '22023';
    end if;

    begin
      v_at := v_at_text::timestamptz;
    exception
      when others then
        raise exception 'occurred_at is not a valid timestamp'
          using errcode = '22023';
    end;

    if v_reason = 'cancel_after_preparation' then
      raise exception 'cancel_after_preparation is recorded by the system only'
        using errcode = '22023';
    end if;

    if v_reason is null
    or v_reason not in ('staff_meal', 'spoilage', 'other') then
      raise exception 'unknown waste reason'
        using errcode = '22023';
    end if;

    if v_expl is not null
    and length(v_expl) > 300 then
      raise exception 'explanation is longer than 300 characters'
        using errcode = '22023';
    end if;

    if v_reason = 'other'
    and v_expl is null then
      raise exception 'an explanation is required for the reason other'
        using errcode = '22023';
    end if;

    for v_elem in
      select
        e.value
      from
        pg_catalog.jsonb_array_elements(p_document -> 'lines') as e (value)
    loop
      if pg_catalog.jsonb_typeof (v_elem) <> 'object'
      or (
        select
          count(*)
        from
          pg_catalog.jsonb_object_keys(v_elem)
      ) <> 3
      or pg_catalog.jsonb_typeof (v_elem -> 'item_id') is distinct from 'string'
      or pg_catalog.jsonb_typeof (v_elem -> 'quantity') is distinct from 'string'
      or pg_catalog.jsonb_typeof (v_elem -> 'unit') is distinct from 'string'
      or pg_catalog.lower (v_elem ->> 'item_id') !~ c_uuid
      or v_elem ->> 'quantity' !~ '^[0-9]{1,14}(\.[0-9]{1,6})?$' then
        raise exception 'each line is {item_id, quantity, unit} with decimal text'
          using errcode = '22023';
      end if;

      v_item := pg_catalog.lower (v_elem ->> 'item_id')::uuid;
      v_qty := (v_elem ->> 'quantity')::numeric;
      v_unit := pg_catalog.btrim (v_elem ->> 'unit');

      if v_qty <= 0 then
        raise exception 'quantity must be greater than zero'
          using errcode = '22023';
      end if;

      if v_unit = ''
      or length(v_unit) > 20 then
        raise exception 'invalid unit'
          using errcode = '22023';
      end if;

      if v_item = any (v_seen) then
        raise exception 'a stock item is listed twice'
          using errcode = '22023';
      end if;

      v_seen := v_seen || v_item;
      v_norm := v_norm || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'item_id',
          v_item,
          'quantity',
          pg_catalog.trim_scale (v_qty)::text,
          'unit',
          v_unit
        )
      );
    end loop;
  end if;

  v_hash := pg_catalog.md5(
    pg_catalog.jsonb_build_object(
      'predecessor_id',
      v_pred_text,
      'occurred_at',
      app.costing_timestamptz_text (v_at),
      'reason_code',
      v_reason,
      'explanation',
      v_expl,
      'lines',
      v_norm
    )::text
  );

  -- Replay: the stored result, before any mutable state is read.
  select
    r.*
  into v_req
  from
    app.waste_requests r
  where
    r.request_id = p_request_id;

  if found then
    if v_req.payload_hash <> v_hash then
      raise exception 'request id was used for a different waste document'
        using errcode = '22023';
    end if;

    return v_req.result;
  end if;

  if not exists (
    select
      1
    from
      app.inventory_activation
  ) then
    raise exception 'inventory is not activated'
      using errcode = '55000';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(7342750000000000001::bigint);

  select
    r.*
  into v_req
  from
    app.waste_requests r
  where
    r.request_id = p_request_id;

  if found then
    if v_req.payload_hash <> v_hash then
      raise exception 'request id was used for a different waste document'
        using errcode = '22023';
    end if;

    return v_req.result;
  end if;

  lock table app.pos_sync_runs in share mode;

  if exists (
    select
      1
    from
      app.pos_sync_runs r
    where
      r.status = 'running'
  ) then
    raise exception 'a POS sync is running'
      using errcode = '55P03';
  end if;

  lock table app.pos_shifts in share mode;

  if v_pred is not null then
    select
      d.*
    into v_prev
    from
      app.waste_documents d
    where
      d.id = v_pred;

    if not found then
      raise exception 'unknown waste document'
        using errcode = '22023';
    end if;

    if exists (
      select
        1
      from
        app.waste_documents s
      where
        s.predecessor_id = v_pred
    ) then
      raise exception 'the waste document was already corrected'
        using errcode = '40001';
    end if;

    if v_prev.is_void then
      raise exception 'a voided waste document cannot be corrected'
        using errcode = '22023';
    end if;

    -- Walk the predecessor chain starting from v_pred once (PK lookups only)
    -- to obtain the root and the exact ancestor document IDs, then read their
    -- live physical movements via an indexed waste_line_movements(document_id)
    -- lookup without scanning unrelated waste chains.
    with recursive chain as (
      select d.id, d.predecessor_id
      from app.waste_documents d
      where d.id = v_pred
      union all
      select p.id, p.predecessor_id
      from chain c
      join app.waste_documents p on p.id = c.predecessor_id
    )
    select
      pg_catalog.array_agg(c.id),
      max(c.id) filter (where c.predecessor_id is null)
    into v_chain_doc_ids, v_root
    from chain c;

    select
      pg_catalog.array_agg(sm.id order by sm.id),
      coalesce(bool_or(sm.occurred_at < app.restatement_window_start ()), false)
    into v_old_ids, v_any_live_closed
    from app.waste_line_movements wm
    join app.stock_movements sm on sm.id = wm.movement_id
    where wm.document_id = any (coalesce(v_chain_doc_ids, '{}'::bigint[]))
      and not exists (
        select 1
        from app.stock_movements rev
        where rev.reverses_movement_id = sm.id
          and rev.reverses_movement_id is not null
      );
  end if;

  if v_void then
    v_at := v_prev.occurred_at;
    v_reason := v_prev.reason_code;
    v_expl := v_prev.explanation;
    v_shift := v_prev.shift_id;
  else
    v_shift := app.resolve_shift_id (v_at);

    for v_elem, v_ord in
      select
        e.value,
        e.ordinality
      from
        pg_catalog.jsonb_array_elements(v_norm) with ordinality as e (value, ordinality)
    loop
      v_item := (v_elem ->> 'item_id')::uuid;
      v_qty := (v_elem ->> 'quantity')::numeric;

      select
        si.base_unit
      into v_base
      from
        app.stock_items si
      where
        si.id = v_item;

      if not found then
        raise exception 'unknown stock item'
          using errcode = '22023';
      end if;

      v_code := app.resolve_unit_code (v_elem ->> 'unit');

      if v_code is null then
        raise exception 'unknown unit'
          using errcode = '22023';
      end if;

      v_factor := app.item_factor_at (v_item, v_code, v_at);
      v_ver := null;

      if v_code = v_base then
        v_source := 'base';
      else
        select
          v.id
        into v_ver
        from
          app.item_conversion_versions v
        where
          v.item_id = v_item
          and v.unit_code = v_code
          and v.superseded_change_id is null
          and v.valid_during @> v_at;

        v_source := case
          when found then 'explicit'
          else 'metric'
        end;
      end if;

      if v_qty * v_factor >= 100000000000000::numeric then
        raise exception 'quantity is too large'
          using errcode = '22023';
      end if;

      v_base_qty := pg_catalog.round(v_qty * v_factor, 6);

      if v_base_qty <= 0 then
        raise exception 'quantity is too small in the base unit'
          using errcode = '22023';
      end if;

      v_res := v_res || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'line_no',
          v_ord,
          'item_id',
          v_item,
          'input_quantity',
          v_qty,
          'input_unit',
          v_code,
          'factor',
          v_factor,
          'factor_source',
          v_source,
          'conversion_version_id',
          v_ver,
          'base_unit',
          v_base,
          'base_quantity',
          v_base_qty
        )
      );
    end loop;
  end if;

  select
    coalesce(
      pg_catalog.array_agg(
        x.id
        order by
          x.id
      ),
      '{}'::uuid[]
    )
  into v_items
  from
    (
      select
        (r.value ->> 'item_id')::uuid as id
      from
        pg_catalog.jsonb_array_elements(v_res) as r (value)
      union
      select
        sm.item_id
      from
        app.stock_movements sm
      where
        sm.id = any (coalesce(v_old_ids, '{}'::bigint[]))
    ) x;

  perform app.prepare_balance_locks (app.recompute_item_set (v_items));

  v_event := coalesce(
    v_prev.event_position,
    pg_catalog.nextval(
      pg_catalog.pg_get_serial_sequence('app.stock_movements', 'id')
    )
  );

  v_doc := pg_catalog.nextval(
    pg_catalog.pg_get_serial_sequence('app.waste_documents', 'id')
  );
  v_root := coalesce(v_root, v_doc);

  v_posting_token := app.open_accounting_posting(
    'record_waste',
    pg_catalog.gen_random_uuid(),
    'waste',
    v_root::text,
    v_reason,
    'manual'
  );

  -- Separate closed-period determination from financial transfer entries.
  -- A chain is whole-closed only if its predecessor, live movements, or new
  -- instant precede the restatement window, or it has no live physical
  -- waste_line_movements at all.
  v_first_closed := v_pred is null
  and not v_void
  and v_at < app.restatement_window_start ();

  v_whole_closed := v_pred is not null
  and (
    v_prev.occurred_at < app.restatement_window_start ()
    or (not v_void and v_at < app.restatement_window_start ())
    or v_any_live_closed
    or coalesce(pg_catalog.array_length(v_old_ids, 1), 0) = 0
  );

  if v_whole_closed then
    v_batch := app.apply_closed_waste_delta (v_pred, v_res, v_void, v_reason);
    v_closed_waste := true;

    -- A void has no posting batch. The return batch is the removal of the
    -- predecessor, which is what retire_batch_id records.
    if v_void then
      v_retire_batch := v_batch;
      v_batch := null;
    end if;
  elsif v_first_closed then
    v_closed_waste := true;
    v_batch := pg_catalog.gen_random_uuid ();
  elsif v_pred is null then
    v_engine_res := v_res;
  else
    -- In-window correction or void: route per item so retained unchanged-qty
    -- reclassifications preserve deficit identity & FIFO position, unchanged
    -- same-reason items stay untouched, and real economic changes (qty change,
    -- time change, or void) retire/replace only the affected movements and
    -- reset their reclassification heads and class intervals together.
    v_phys_retire_ids := '{}'::bigint[];
    v_phys_retire_items := '{}'::uuid[];
    v_unwind_items := '{}'::uuid[];
    v_dep_res := '[]'::jsonb;
    v_engine_res := '[]'::jsonb;

    if v_void or v_at is distinct from v_prev.occurred_at then
      for v_item_row in
        select
          sm.item_id,
          pg_catalog.array_agg(sm.id order by sm.id) as move_ids,
          exists (
            select 1
            from app.dependent_operation_heads h
            where h.source_kind = 'waste'
              and h.source_id = v_root::text
              and h.item_id = sm.item_id
              and h.operation_kind = 'return'
              and h.cancelled_at is null
              and h.quantity_intent > 0
          ) as has_return
        from app.stock_movements sm
        where sm.id = any (coalesce(v_old_ids, '{}'::bigint[]))
        group by sm.item_id
        order by sm.item_id
      loop
        if v_void and v_item_row.has_return then
          v_dep_res := v_dep_res || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('item_id', v_item_row.item_id::text, 'base_quantity', 0)
          );
        else
          v_phys_retire_ids := v_phys_retire_ids || v_item_row.move_ids;
          v_phys_retire_items := v_phys_retire_items || v_item_row.item_id;
          v_unwind_items := v_unwind_items || v_item_row.item_id;
        end if;
      end loop;

      if not v_void then
        v_engine_res := v_res;
      end if;
    else
      v_class_changed := (v_prev.reason_code is distinct from v_reason);

      for v_item_row in
        with old_l as (
          select
            pl.item_id,
            pl.base_quantity as qty
          from app.waste_lines pl
          where pl.document_id = v_pred
        ),
        new_l as (
          select
            (r.value ->> 'item_id')::uuid as item_id,
            (r.value ->> 'base_quantity')::numeric as qty,
            r.value as raw_elem
          from pg_catalog.jsonb_array_elements(coalesce(v_res, '[]'::jsonb)) as r (value)
        )
        select
          coalesce(old_l.item_id, new_l.item_id) as item_id,
          coalesce(old_l.qty, 0::numeric) as old_qty,
          coalesce(new_l.qty, 0::numeric) as new_qty,
          new_l.raw_elem,
          (
            select pg_catalog.array_agg(sm.id order by sm.id)
            from app.stock_movements sm
            where sm.id = any (coalesce(v_old_ids, '{}'::bigint[]))
              and sm.item_id = coalesce(old_l.item_id, new_l.item_id)
          ) as live_ids,
          exists (
            select 1
            from app.dependent_operation_heads h
            where h.source_kind = 'waste'
              and h.source_id = v_root::text
              and h.item_id = coalesce(old_l.item_id, new_l.item_id)
              and h.operation_kind = 'return'
              and h.cancelled_at is null
              and h.quantity_intent > 0
          ) as has_return
        from old_l
        full outer join new_l on new_l.item_id = old_l.item_id
        order by coalesce(old_l.item_id, new_l.item_id)
      loop
        if not v_class_changed and v_item_row.old_qty > 0 and v_item_row.new_qty = v_item_row.old_qty then
          continue;
        elsif (v_class_changed and v_item_row.old_qty > 0 and v_item_row.new_qty > 0)
        or v_item_row.has_return
        or (v_item_row.old_qty > 0 and coalesce(pg_catalog.array_length(v_item_row.live_ids, 1), 0) = 0) then
          v_dep_res := v_dep_res || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'item_id', v_item_row.item_id::text,
              'base_quantity', v_item_row.new_qty
            )
          );
        else
          if coalesce(pg_catalog.array_length(v_item_row.live_ids, 1), 0) > 0 then
            v_phys_retire_ids := v_phys_retire_ids || v_item_row.live_ids;
            v_phys_retire_items := v_phys_retire_items || v_item_row.item_id;
            v_unwind_items := v_unwind_items || v_item_row.item_id;
          end if;
          if v_item_row.new_qty > 0 then
            v_engine_res := v_engine_res || pg_catalog.jsonb_build_array(v_item_row.raw_elem);
          end if;
        end if;
      end loop;
    end if;

    -- Pre-validate cost basis for any dependent true addition before mutating.
    if pg_catalog.jsonb_array_length(v_dep_res) > 0 then
      for v_elem in
        select e.value
        from pg_catalog.jsonb_array_elements(v_dep_res) as e (value)
      loop
        v_item := (v_elem ->> 'item_id')::uuid;
        v_base_qty := (v_elem ->> 'base_quantity')::numeric;

        select coalesce(sum(c.quantity), 0)
        into v_rec_qty_w
        from app.recognized_contribution c
        where c.source_kind = 'waste'
          and c.source_id = v_root::text
          and c.item_id = v_item;

        if v_base_qty > v_rec_qty_w and app.closed_unit_cost (v_item) is null then
          raise exception 'missing_cost_basis'
            using errcode = 'P0001',
            detail = 'missing_cost_basis',
            hint = v_item::text;
        end if;
      end loop;
    end if;

    if coalesce(pg_catalog.array_length(v_phys_retire_ids, 1), 0) > 0 then
      v_retire_batch := pg_catalog.gen_random_uuid ();
      perform app.retire_movement_bases(v_phys_retire_ids, v_retire_batch, false);

      if coalesce(pg_catalog.array_length(v_unwind_items, 1), 0) > 0 then
        select d.request_id into v_uw_chain
        from app.waste_documents d
        where d.id = v_root;

        perform app.unwind_source_effects ('waste', v_root::text, v_unwind_items, v_retire_batch, v_uw_chain);
      end if;
    end if;

    if pg_catalog.jsonb_array_length(v_dep_res) > 0 then
      v_dep_batch := coalesce(v_retire_batch, pg_catalog.gen_random_uuid ());
      select d.request_id into v_uw_chain
      from app.waste_documents d
      where d.id = v_root;
      v_dep_piece := 0;
      v_dep_items := '{}'::uuid[];

      for v_elem in
        select e.value
        from pg_catalog.jsonb_array_elements(v_dep_res) as e (value)
      loop
        v_item := (v_elem ->> 'item_id')::uuid;
        v_base_qty := (v_elem ->> 'base_quantity')::numeric;

        select sm.id
        into v_dep_prior
        from app.accounting_piece_keys pk
        join app.stock_movements sm on sm.id = pk.movement_id
        left join app.provisional_deficits deficit
          on deficit.movement_id = sm.id and deficit.qty_uncovered > 0
        where pk.source_kind = 'waste'
          and pk.source_id = v_root::text
          and pk.item_id = v_item
          and sm.quantity < 0
        order by deficit.movement_id is null, sm.id
        limit 1;

        select r.posted, r.next_piece
        into strict v_dep_out
        from app.apply_dependent_source_change (
          v_dep_batch, 'waste', v_root::text, v_item, v_base_qty,
          'waste', 'waste', v_reason, 'manual', v_uw_chain, v_dep_prior, v_dep_piece
        ) r;

        v_dep_piece := v_dep_out.next_piece;
        if v_dep_out.posted then
          v_dep_items := v_dep_items || v_item;
        end if;
      end loop;

      if coalesce(pg_catalog.array_length(v_dep_items, 1), 0) = 0 then
        v_dep_batch := null;
      end if;
    end if;
  end if;

  if not v_void
  and not v_closed_waste
  and pg_catalog.jsonb_array_length(v_engine_res) > 0 then
    -- A line with the same item, time and base quantity as before reposts each previous piece, in order.
    with
      prior as (
        select
          pl.item_id,
          pl.base_quantity,
          pg_catalog.abs(sm.quantity) as qty,
          pg_catalog.row_number() over (
            partition by
              pl.id
            order by
              sm.event_position,
              coalesce(sm.piece_position, 0),
              sm.id
          ) as ord,
          pg_catalog.sum(pg_catalog.abs(sm.quantity)) over (
            partition by
              pl.id
          ) as total
        from
          app.waste_lines pl
          join app.waste_line_movements wm on wm.line_id = pl.id
          join app.stock_movements sm on sm.id = wm.movement_id
        where
          v_pred is not null
          and v_prev.occurred_at = v_at
          and pl.document_id = v_pred
      )
    select
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_id',
          req.item_id,
          'movement_type',
          'waste',
          'occurred_at',
          v_at,
          'quantity',
          coalesce(pr.qty, req.base_quantity),
          'shift_id',
          v_shift,
          'source_id',
          'waste:' || p_request_id::text || ':' || req.line_no::text,
          'note',
          null,
          'event_position',
          v_event
        )
        order by
          req.line_no,
          coalesce(pr.ord, 1)
      )
    into v_lines
    from
      (
        select
          (r.value ->> 'line_no')::integer as line_no,
          r.value ->> 'item_id' as item_id,
          (r.value ->> 'base_quantity')::numeric as base_quantity
        from
          pg_catalog.jsonb_array_elements(v_engine_res) as r (value)
      ) req
      left join prior pr on pr.item_id::text = req.item_id
      and pr.base_quantity = req.base_quantity
      and pr.total = req.base_quantity;

    begin
      v_batch := app.post_engine_outflow_bases(v_lines, v_retire_batch);
    exception
      when sqlstate 'P0001' then
        get stacked diagnostics v_detail = pg_exception_detail;

        if v_detail is distinct from 'missing_cost_basis' then
          raise;
        end if;

        select
          coalesce(
            pg_catalog.array_agg(
              (r.value ->> 'item_id')::uuid
              order by
                r.value ->> 'item_id'
            ),
            '{}'::uuid[]
          )
        into v_blocked
        from
          pg_catalog.jsonb_array_elements(v_engine_res) as r (value)
        where
          not exists (
            select
              1
            from
              app.item_provisional_seeds sd
            where
              sd.item_id = (r.value ->> 'item_id')::uuid
          )
          and not exists (
            select
              1
            from
              app.item_opening_prices p
            where
              p.item_id = (r.value ->> 'item_id')::uuid
              and p.superseded_change_id is null
          );

        if coalesce(pg_catalog.cardinality (v_blocked), 0) = 0 then
          select
            pg_catalog.array_agg(
              (r.value ->> 'item_id')::uuid
              order by
                r.value ->> 'item_id'
            )
          into v_blocked
          from
            pg_catalog.jsonb_array_elements(v_engine_res) as r (value);
        end if;

        raise exception 'missing_cost_basis'
          using errcode = 'P0001',
          detail = 'missing_cost_basis',
          hint = pg_catalog.array_to_string(v_blocked, ',');
    end;

    select coalesce(pg_catalog.array_agg(distinct u.item_id), '{}'::uuid[])
    into v_rem_retire_items
    from pg_catalog.unnest(v_phys_retire_items) as u (item_id)
    where not exists (
      select 1
      from pg_catalog.jsonb_array_elements(v_engine_res) as er (value)
      where (er.value ->> 'item_id')::uuid = u.item_id
    );

    if coalesce(pg_catalog.array_length(v_rem_retire_items, 1), 0) > 0 then
      for v_comp in
        select c.member_ids
        from app.replay_components (v_rem_retire_items) c
      loop
        perform app.replay_component (v_comp.member_ids, '[]'::jsonb, v_retire_batch, true);
      end loop;
    end if;

    if v_dep_batch is not null then
      if v_retire_batch is null then
        v_retire_batch := v_dep_batch;
      end if;
      perform app.finish_closed_cause (
        v_dep_batch,
        (
          select coalesce(pg_catalog.array_agg(distinct item_id), '{}'::uuid[])
          from pg_catalog.unnest(v_dep_items) as item (item_id)
        )
      );
    end if;
  elsif not v_closed_waste then
    if coalesce(pg_catalog.array_length(v_phys_retire_items, 1), 0) > 0 then
      for v_comp in
        select c.member_ids
        from app.replay_components (v_phys_retire_items) c
      loop
        perform app.replay_component (v_comp.member_ids, '[]'::jsonb, v_retire_batch, true);
      end loop;
    end if;

    if v_dep_batch is not null then
      perform app.finish_closed_cause (
        v_dep_batch,
        (
          select coalesce(pg_catalog.array_agg(distinct item_id), '{}'::uuid[])
          from pg_catalog.unnest(v_dep_items) as item (item_id)
        )
      );
      if v_void then
        if v_retire_batch is null then
          v_retire_batch := v_dep_batch;
        end if;
      else
        v_batch := v_dep_batch;
      end if;
    end if;
  end if;

  insert into
    app.waste_documents (
      id,
      request_id,
      occurred_at,
      reason_code,
      explanation,
      shift_id,
      predecessor_id,
      is_void,
      event_position,
      batch_id,
      retire_batch_id,
      actor
    )
  overriding system value
  values
    (
      v_doc,
      p_request_id,
      v_at,
      v_reason,
      v_expl,
      v_shift,
      v_pred,
      v_void,
      v_event,
      v_batch,
      v_retire_batch,
      auth.uid ()
    );

  insert into
    app.waste_lines (
      document_id,
      line_no,
      item_id,
      input_quantity,
      input_unit,
      factor,
      factor_source,
      conversion_version_id,
      base_unit,
      base_quantity
    )
  select
    v_doc,
    (r.value ->> 'line_no')::integer,
    (r.value ->> 'item_id')::uuid,
    (r.value ->> 'input_quantity')::numeric,
    r.value ->> 'input_unit',
    (r.value ->> 'factor')::numeric,
    r.value ->> 'factor_source',
    (r.value ->> 'conversion_version_id')::uuid,
    r.value ->> 'base_unit',
    (r.value ->> 'base_quantity')::numeric
  from
    pg_catalog.jsonb_array_elements(v_res) as r (value)
  order by
    (r.value ->> 'line_no')::integer;

  if v_first_closed then
    declare
      v_piece integer := 0;
      v_fc_res record;
    begin
      for v_elem in
        select
          line.value
        from
          pg_catalog.jsonb_array_elements(v_res) as line (value)
      loop
        v_item := (v_elem ->> 'item_id')::uuid;
        v_base_qty := (v_elem ->> 'base_quantity')::numeric;

        select r.posted, r.next_piece
        into strict v_fc_res
        from app.apply_dependent_source_change (
          v_batch,
          'waste',
          v_doc::text,
          v_item,
          v_base_qty,
          'waste',
          'waste',
          v_reason,
          'manual',
          null,
          null,
          v_piece
        ) r;

        v_piece := v_fc_res.next_piece;
      end loop;

      perform app.finish_closed_cause (v_batch, v_items);
    end;
  end if;

  if v_batch is not null
  and not v_closed_waste
  and pg_catalog.jsonb_array_length(v_engine_res) > 0 then
    insert into
      app.waste_line_movements (movement_id, line_id, document_id)
    select
      sm.id,
      l.id,
      v_doc
    from
      app.stock_movements sm
      join app.waste_lines l on l.document_id = v_doc
      and sm.source_id = 'waste:' || p_request_id::text || ':' || l.line_no::text
    where
      sm.batch_id = v_batch
      and sm.source_type = 'engine'
      and sm.movement_type = 'waste';

    if (
      select
        count(distinct wm.line_id)
      from
        app.waste_line_movements wm
      where
        wm.document_id = v_doc
    ) <> pg_catalog.jsonb_array_length(v_engine_res) then
      raise exception 'waste posting did not link every line'
        using errcode = '55000';
    end if;
  end if;

  select
    coalesce(e.stock_qty_delta, 0) as qty,
    coalesce(e.stock_value_delta, 0)::numeric(14, 2) as val,
    coalesce(e.cogs_cost_delta, 0)::numeric(14, 2) as cogs,
    coalesce(e.waste_cost_delta, 0)::numeric(14, 2) as waste,
    coalesce(e.profit_delta, 0)::numeric(14, 2) as profit
  into v_diff
  from
    app.disposition_effect (v_retire_batch, v_batch) e;

  v_kind := case
    when v_void then 'void'
    when v_pred is not null then 'correction'
    else 'record'
  end;

  v_result := pg_catalog.jsonb_build_object(
    'status',
    'ok',
    'document_id',
    v_doc,
    'predecessor_id',
    v_pred,
    'kind',
    v_kind,
    'occurred_at',
    app.costing_timestamptz_text (v_at),
    'reason_code',
    v_reason,
    'lines',
    (
      select
        coalesce(
          pg_catalog.jsonb_agg(
            pg_catalog.jsonb_build_object(
              'line_no',
              l.line_no,
              'item_id',
              l.item_id,
              'input_quantity',
              pg_catalog.trim_scale (l.input_quantity)::text,
              'input_unit',
              l.input_unit,
              'factor',
              pg_catalog.trim_scale (l.factor)::text,
              'factor_source',
              l.factor_source,
              'base_unit',
              l.base_unit,
              'base_quantity',
              pg_catalog.trim_scale (l.base_quantity)::text
            )
            order by
              l.line_no
          ),
          '[]'::jsonb
        )
      from
        app.waste_lines l
      where
        l.document_id = v_doc
    ),
    'differences',
    pg_catalog.jsonb_build_object(
      'stock_quantity',
      pg_catalog.trim_scale (v_diff.qty)::text,
      'stock_value',
      v_diff.val::text,
      'cogs',
      v_diff.cogs::text,
      'waste',
      v_diff.waste::text,
      'profit',
      v_diff.profit::text
    )
  );

  insert into
    app.waste_requests (request_id, payload_hash, document_id, result)
  values
    (p_request_id, v_hash, v_doc, v_result);

  perform app.finish_accounting_posting(v_posting_token);
  return v_result;
end;
$$;

comment on function app.record_waste (uuid, jsonb) is 'Owner only. A correction or cancellation of a waste document dated before the window posts the contribution difference and leaves the original rows. An in-window correction still retires and reposts.';

revoke all on function app.record_waste (uuid, jsonb)
from
  public,
  anon,
  authenticated,
  service_role;

grant
execute on function app.record_waste (uuid, jsonb) to authenticated;

create function app.register_waste_line_movement_key () returns trigger language plpgsql security definer
set
  search_path = ''
set
  enable_seqscan = off as $$
declare
  v_root bigint;
  v_reason text;
begin
  if exists (
    select 1
    from app.accounting_piece_keys k
    where k.movement_id = new.movement_id
  ) then
    return new;
  end if;

  v_root := app.waste_document_root (new.document_id);

  select d.reason_code
  into v_reason
  from app.waste_documents d
  where d.id = new.document_id;

  insert into app.accounting_piece_keys (
    item_id, origin_kind, movement_id, occurred_at, ord_class,
    event_position, piece_position, tie_breaker, source_kind, source_id,
    initial_bucket, initial_waste_reason, initial_report_class
  )
  select
    sm.item_id, 'movement', sm.id, sm.occurred_at, 0,
    coalesce(sm.event_position, sm.id), coalesce(sm.piece_position, 0), sm.id,
    'waste', v_root::text,
    coalesce(sm.posting_bucket, sm.closed_bucket, app.profit_bucket(sm.movement_type), 'waste'),
    coalesce(sm.posting_waste_reason, v_reason),
    coalesce(sm.posting_report_class, 'manual')
  from app.stock_movements sm
  where sm.id = new.movement_id
  on conflict (movement_id) do nothing;

  return new;
end;
$$;

revoke all on function app.register_waste_line_movement_key ()
from
  public,
  anon,
  authenticated,
  service_role;

create trigger trg_waste_line_movements_register_key
after insert on app.waste_line_movements for each row
execute function app.register_waste_line_movement_key ();

insert into
  app.accounting_piece_keys (
    item_id,
    origin_kind,
    movement_id,
    occurred_at,
    ord_class,
    event_position,
    piece_position,
    tie_breaker,
    source_kind,
    source_id,
    initial_bucket,
    initial_waste_reason,
    initial_report_class
  )
select
  sm.item_id,
  'movement',
  sm.id,
  sm.occurred_at,
  0,
  coalesce(sm.event_position, sm.id),
  coalesce(sm.piece_position, 0),
  sm.id,
  'waste',
  app.waste_document_root (wm.document_id)::text,
  coalesce(
    sm.posting_bucket,
    sm.closed_bucket,
    app.profit_bucket (sm.movement_type),
    'waste'
  ),
  coalesce(sm.posting_waste_reason, d.reason_code),
  coalesce(sm.posting_report_class, 'manual')
from
  app.waste_line_movements wm
  join app.waste_documents d on d.id = wm.document_id
  join app.stock_movements sm on sm.id = wm.movement_id
where
  not exists (
    select
      1
    from
      app.accounting_piece_keys k
    where
      k.movement_id = wm.movement_id
  )
on conflict (movement_id) do nothing;

do $posting_helper_grants$
declare
  v_helper regprocedure;
begin
  if exists (select 1 from pg_catalog.pg_roles r where r.rolname = 'backup_reader') then
    for v_helper in
      select p.oid::regprocedure
      from pg_catalog.pg_proc p
      join pg_catalog.pg_namespace n on n.oid = p.pronamespace and n.nspname = 'app'
      where p.proname in (
        'current_accounting_posting', 'open_accounting_posting', 'confirm_accounting_posting',
        'capture_accounting_posting', 'finish_accounting_posting', 'validate_accounting_posting',
        'refresh_accounting_posting_heads', 'settlement_slice', 'settlement_movement_piece',
        'publish_settlement_target', 'publish_replayed_settlements', 'settlement_replay_has_exact_identity',
        'replay_keeps_certified_piece', 'post_movements_with_batch', 'retire_movement_bases',
        'post_engine_outflow_bases', 'reconcile_cover_transfers',
        'piece_effective_source', 'adjust_recognized_class', 'ensure_source_class_interval',
        'resolve_source_class', 'add_recompute_source_diff', 'compute_dependent_return_vector',
        'apply_dependent_source_change', 'replay_apply_dependent_return',
        'replay_apply_dependent_reclass', 'publish_replayed_dependents',
        'propagate_replayed_sort_share', 'owner_reversal_settlement_splits',
        'register_waste_line_movement_key', 'unwind_source_effects',
        'replay_anchor_count', 'replay_anchor_bound_at', 'cover_transfer_value',
        'replay_checkpoint_digest', 'replay_certify_cut_before', 'trg_stock_movements_sort_group_items'
      )
    loop
      execute pg_catalog.format('revoke all on function %s from backup_reader', v_helper);
    end loop;
  end if;
end;
$posting_helper_grants$;

create or replace function app.accounting_scaling_ready () returns boolean language sql stable security definer
set
  search_path = '' as $$
  select
    true;
$$;

comment on function app.accounting_scaling_ready () is 'Private. True once this migration has installed the checkpoint, the closed-period cause, and the queue. No API role can execute it.';

revoke all on function app.accounting_scaling_ready ()
from
  public,
  anon,
  authenticated,
  service_role;

commit;
