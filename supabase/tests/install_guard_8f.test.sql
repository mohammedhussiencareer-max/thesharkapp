-- PR 63 Round 8f F1: catalog completeness test for the pre-20261108090000 table
-- classification (refused vs conditional vs allowed with reason, plus tables
-- created by 20261108090000 and 20261216090000). Fails if any table in app or
-- ledger_scratch is unclassified. The install guard itself is tested on a database
-- that stands before the migration by install_guard_8f.sh, which also checks that
-- the three pre_ lists below are the lists inside the migration.
begin;

select
  plan (4);

create temp table f1_table_catalog (
  fqname text primary key,
  category text not null check (
    category in (
      'pre_refused',
      'pre_conditional',
      'pre_allowed',
      'created_in_20261108090000',
      'created_after_20261108090000'
    )
  ),
  reason text not null
);

insert into
  f1_table_catalog (fqname, category, reason)
values
  -- Pre-20261108090000 REFUSED if any row exists (35 tables)
  (
    'app.stock_movements',
    'pre_refused',
    'core inventory ledger'
  ),
  (
    'app.provisional_deficits',
    'pre_refused',
    'derived provisional deficit state'
  ),
  (
    'app.item_provisional_seeds',
    'pre_refused',
    'derived provisional cost seeds'
  ),
  (
    'app.movement_attributions',
    'pre_refused',
    'derived movement shift attributions'
  ),
  (
    'app.period_revisions',
    'pre_refused',
    'derived period revision ledger'
  ),
  (
    'app.shift_report_flags',
    'pre_refused',
    'derived shift report flags'
  ),
  (
    'app.purchases',
    'pre_refused',
    'purchase documents'
  ),
  (
    'app.purchase_lines',
    'pre_refused',
    'purchase document lines'
  ),
  (
    'app.opening_stocks',
    'pre_refused',
    'opening stock documents'
  ),
  (
    'app.opening_stock_lines',
    'pre_refused',
    'opening stock document lines'
  ),
  (
    'app.sort_batches',
    'pre_refused',
    'sort documents'
  ),
  (
    'app.sort_batch_lines',
    'pre_refused',
    'sort document lines'
  ),
  (
    'app.stock_counts',
    'pre_refused',
    'stock count documents'
  ),
  (
    'app.stock_count_lines',
    'pre_refused',
    'stock count document lines'
  ),
  (
    'app.stock_count_requests',
    'pre_refused',
    'stock count idempotency requests'
  ),
  (
    'app.stock_count_anchors',
    'pre_refused',
    'derived stock count anchors'
  ),
  (
    'app.stock_count_derivations',
    'pre_refused',
    'derived stock count derivations'
  ),
  (
    'app.stock_count_postings',
    'pre_refused',
    'derived stock count movement postings'
  ),
  (
    'app.waste_documents',
    'pre_refused',
    'waste documents'
  ),
  (
    'app.waste_lines',
    'pre_refused',
    'waste document lines'
  ),
  (
    'app.waste_line_movements',
    'pre_refused',
    'derived waste movement links'
  ),
  (
    'app.waste_requests',
    'pre_refused',
    'waste idempotency requests'
  ),
  (
    'app.inventory_activation',
    'pre_refused',
    'inventory activation seal'
  ),
  (
    'app.inventory_opening_observations',
    'pre_refused',
    'activation opening observations'
  ),
  (
    'app.inventory_activation_requests',
    'pre_refused',
    'activation idempotency requests'
  ),
  (
    'app.accounting_work_state',
    'pre_refused',
    'derived worker state per order'
  ),
  (
    'app.accounting_work_attempts',
    'pre_refused',
    'worker attempt receipts'
  ),
  (
    'app.accounting_work_completions',
    'pre_refused',
    'worker completion receipts'
  ),
  (
    'app.order_cost_applications',
    'pre_refused',
    'derived order cost applications'
  ),
  (
    'app.order_cost_movement_links',
    'pre_refused',
    'derived order movement links'
  ),
  (
    'app.order_cost_state',
    'pre_refused',
    'derived order cost state'
  ),
  (
    'app.order_disposition_events',
    'pre_refused',
    'order disposition events'
  ),
  (
    'app.order_disposition_state',
    'pre_refused',
    'derived order disposition state'
  ),
  (
    'app.order_disposition_requests',
    'pre_refused',
    'order disposition idempotency requests'
  ),
  (
    'app.order_disposition_applications',
    'pre_refused',
    'derived order disposition applications'
  ),
  -- Pre-20261108090000 CONDITIONAL (3 tables)
  (
    'app.item_balances',
    'pre_conditional',
    'allowed only if every on_hand_qty = 0, on_hand_value = 0, avg_cost = 0, has_uncovered_deficit is false and last_occurred_at is null'
  ),
  (
    'app.accounting_rederive_spans',
    'pre_conditional',
    'trigger-recorded config spans allowed only while no worker has started them (completed_at null, orders_enqueued 0, no cursor)'
  ),
  (
    'app.accounting_work_events',
    'pre_conditional',
    'trigger-recorded POS ingest events allowed only while no worker has claimed them (processed_at, work_generation and span_id null, cause pos_input)'
  ),
  -- Pre-20261108090000 ALLOWED with reason (34 app + 8 ledger_scratch = 42 tables)
  (
    'app.owner',
    'pre_allowed',
    'owner account identity'
  ),
  (
    'app.stock_items',
    'pre_allowed',
    'catalog: stock items'
  ),
  (
    'app.item_unit_conversions',
    'pre_allowed',
    'catalog: legacy item unit conversions'
  ),
  (
    'app.costing_changes',
    'pre_allowed',
    'catalog/config: costing change log'
  ),
  (
    'app.units',
    'pre_allowed',
    'catalog: unit definitions'
  ),
  (
    'app.unit_aliases',
    'pre_allowed',
    'catalog: unit aliases'
  ),
  (
    'app.item_loss_versions',
    'pre_allowed',
    'catalog/config: dated item loss versions'
  ),
  (
    'app.item_conversion_versions',
    'pre_allowed',
    'catalog/config: dated item conversion versions'
  ),
  (
    'app.item_opening_prices',
    'pre_allowed',
    'catalog/config: opening price configuration'
  ),
  (
    'app.item_tracking_history',
    'pre_allowed',
    'catalog: stock_items insert trigger tracking history'
  ),
  (
    'app.recipes',
    'pre_allowed',
    'recipes: recipe catalog'
  ),
  (
    'app.recipe_versions',
    'pre_allowed',
    'recipes: dated recipe versions'
  ),
  (
    'app.recipe_lines',
    'pre_allowed',
    'recipes: recipe ingredient lines'
  ),
  (
    'app.recipe_imports',
    'pre_allowed',
    'recipes: import batches'
  ),
  (
    'app.recipe_import_bindings',
    'pre_allowed',
    'recipes: import bindings'
  ),
  (
    'app.pos_map_subjects',
    'pre_allowed',
    'mappings: POS mapping subjects'
  ),
  (
    'app.pos_map_versions',
    'pre_allowed',
    'mappings: dated POS mapping versions'
  ),
  (
    'app.packaging_subjects',
    'pre_allowed',
    'mappings: packaging subjects'
  ),
  (
    'app.packaging_versions',
    'pre_allowed',
    'mappings: dated packaging versions'
  ),
  (
    'app.packaging_lines',
    'pre_allowed',
    'mappings: packaging lines'
  ),
  (
    'app.pos_shifts',
    'pre_allowed',
    'POS mirror: shifts'
  ),
  (
    'app.pos_orders',
    'pre_allowed',
    'POS mirror: orders'
  ),
  (
    'app.pos_order_lines',
    'pre_allowed',
    'POS mirror: order lines'
  ),
  (
    'app.pos_sync_runs',
    'pre_allowed',
    'POS mirror: sync run log'
  ),
  (
    'app.pos_sync_run_orders',
    'pre_allowed',
    'POS mirror: sync run orders'
  ),
  (
    'app.pos_shift_transactions',
    'pre_allowed',
    'POS mirror: shift transactions/refunds'
  ),
  (
    'app.pos_order_snapshots',
    'pre_allowed',
    'POS mirror: immutable order snapshots'
  ),
  (
    'app.pos_refund_revisions',
    'pre_allowed',
    'POS mirror: immutable refund revisions'
  ),
  (
    'app.pos_cost_inputs',
    'pre_allowed',
    'POS mirror: immutable order cost inputs'
  ),
  (
    'app.pos_sync_coverage',
    'pre_allowed',
    'POS mirror: sync coverage windows'
  ),
  (
    'app.sales_revision_facts',
    'pre_allowed',
    'POS mirror: trigger-recorded order/refund sales revisions'
  ),
  (
    'app.expense_categories',
    'pre_allowed',
    'expenses: expense category catalog'
  ),
  (
    'app.expense_entries',
    'pre_allowed',
    'expenses: monthly expense entries'
  ),
  (
    'app.month_expense_status',
    'pre_allowed',
    'expenses: monthly expense confirmation status'
  ),
  (
    'ledger_scratch.recompute_anchor',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_bal',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_def',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_effect',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_override',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_piece',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_row',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  (
    'ledger_scratch.recompute_seq',
    'pre_allowed',
    'transient unlogged replay scratch'
  ),
  -- Created by 20261108090000_replay_checkpoint.sql (34 app + 10 ledger_scratch = 44 tables)
  (
    'app.replay_checkpoints',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.replay_checkpoint_deficits',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.replay_checkpoint_anchors',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.replay_checkpoint_invalidations',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.replay_read_probe',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.closed_period_sources',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.recognized_contribution',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_queue_stats',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_work_queue',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.activation_history_bound',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.activation_history_input',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.activation_history_loaded',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.activation_history_posted',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.closed_span_orders',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_attempt_progress',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_accrual_versions',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_runs',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_window_watermark',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.accounting_piece_keys',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.deficit_settlements',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.deficit_settlement_effects',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.deficit_settlement_events',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.deficit_settlement_event_deltas',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.movement_value_heads',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.dependent_operation_heads',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.dependent_operation_class_amounts',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.source_classification_intervals',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.recognized_class_amounts',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.reversal_settlement_splits',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.legacy_certification_groups',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.legacy_certification_members',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.legacy_certification_splits',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.open_deficit_queue',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'app.sort_group_items',
    'created_in_20261108090000',
    'checkpoint migration durable table'
  ),
  (
    'ledger_scratch.ledger_clock_reading',
    'created_in_20261108090000',
    'the one clock reading of a ledger call'
  ),
  (
    'ledger_scratch.replay_resume',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.recompute_cover_pair',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.replay_restore_plan',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.recompute_source_diff',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.recompute_dep_target',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.recompute_dep_class_target',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.accounting_run_context',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.replay_probe_control',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  (
    'ledger_scratch.replay_probe_pieces',
    'created_in_20261108090000',
    'checkpoint migration scratch table'
  ),
  -- Created after 20261108090000 (3 tables in 20261216090000_pos_sync_period.sql).
  -- The install guard accepts them when they exist (v_optional_allowed) and
  -- never requires them; install_guard_8f.sh checks that the list is these three.
  (
    'app.pos_sync_clock',
    'created_after_20261108090000',
    'post-checkpoint migration table'
  ),
  (
    'app.pos_sync_complete_runs',
    'created_after_20261108090000',
    'post-checkpoint migration table'
  ),
  (
    'app.pos_sync_settled_shifts',
    'created_after_20261108090000',
    'post-checkpoint migration table'
  );

-- 1. Every live table in app and ledger_scratch is classified (no missing table).
select
  is (
    coalesce(
      (
        select
          jsonb_agg(
            t.schemaname || '.' || t.tablename
            order by
              t.schemaname,
              t.tablename
          )
        from
          pg_catalog.pg_tables t
        where
          t.schemaname in ('app', 'ledger_scratch')
          and not exists (
            select
              1
            from
              f1_table_catalog c
            where
              c.fqname = t.schemaname || '.' || t.tablename
          )
      ),
      '[]'::jsonb
    ),
    '[]'::jsonb,
    '[F1] every live table in app and ledger_scratch is classified'
  );

-- 2. No stale table in the classification list is absent from the live catalog.
select
  is (
    coalesce(
      (
        select
          jsonb_agg(
            c.fqname
            order by
              c.fqname
          )
        from
          f1_table_catalog c
        where
          not exists (
            select
              1
            from
              pg_catalog.pg_tables t
            where
              t.schemaname || '.' || t.tablename = c.fqname
          )
      ),
      '[]'::jsonb
    ),
    '[]'::jsonb,
    '[F1] every classified table exists in the live catalog'
  );

-- 3. Negative proof: creating an unclassified table in app immediately fails the catalog check.
create function pg_temp.f1_unclassified_negative () returns jsonb language plpgsql as $$
declare
  v_missing jsonb;
begin
  begin
    create table app.f1_unclassified_probe_tmp (id int);
    select coalesce(
      jsonb_agg(t.schemaname || '.' || t.tablename order by t.schemaname, t.tablename),
      '[]'::jsonb
    )
    into v_missing
    from pg_catalog.pg_tables t
    where t.schemaname in ('app', 'ledger_scratch')
      and not exists (
        select 1 from f1_table_catalog c where c.fqname = t.schemaname || '.' || t.tablename
      );
    raise exception using errcode = 'P9998', message = v_missing::text;
  exception
    when sqlstate 'P9998' then
      return sqlerrm::jsonb;
  end;
end;
$$;

select
  is (
    pg_temp.f1_unclassified_negative (),
    '["app.f1_unclassified_probe_tmp"]'::jsonb,
    '[F1] catalog check fails and names any unclassified table'
  );

-- 4. Verify the pre-checkpoint counts (35 refused + 3 conditional + 42 allowed = 80).
select
  is (
    (
      select
        jsonb_object_agg(category, cnt)
      from
        (
          select
            category,
            count(*)::integer as cnt
          from
            f1_table_catalog
          group by
            category
        ) s
    ),
    jsonb_build_object(
      'pre_refused',
      35,
      'pre_conditional',
      3,
      'pre_allowed',
      42,
      'created_in_20261108090000',
      44,
      'created_after_20261108090000',
      3
    ),
    '[F1] exact table counts across all five catalog categories (80 pre + 44 checkpoint + 3 post = 127)'
  );

select
  *
from
  finish ();

rollback;
