
export type Json = string | number | boolean | null | { [key: string]: Json | undefined } | Json[]

export type Database = {
  
  "app": {
          Tables: {
            "accounting_accrual_versions": {
                  Row: {
                    "change_id": number | null,"committed_at": string | null,"cost_input_id": number | null,"disposition_event_id": number | null,"id": number,"item_id": string,"owner_application_id": number | null,"recognized_qty": number,"recognized_value": number,"recognized_vector": NonNullable<Json>,"source_id": string,"source_kind": string,"span_id": number | null,"voided_at": string | null,"window_start": string
                  }
                  ComputedFields: never
                  Insert: {
                    "change_id"?: number | null,"committed_at"?: string | null,"cost_input_id"?: number | null,"disposition_event_id"?: number | null,"id"?: never,"item_id": string,"owner_application_id"?: number | null,"recognized_qty": number,"recognized_value": number,"recognized_vector"?: NonNullable<Json>,"source_id": string,"source_kind": string,"span_id"?: number | null,"voided_at"?: string | null,"window_start": string
                  }
                  Update: {
                    "change_id"?: number | null,"committed_at"?: string | null,"cost_input_id"?: number | null,"disposition_event_id"?: number | null,"id"?: never,"item_id"?: string,"owner_application_id"?: number | null,"recognized_qty"?: number,"recognized_value"?: number,"recognized_vector"?: NonNullable<Json>,"source_id"?: string,"source_kind"?: string,"span_id"?: number | null,"voided_at"?: string | null,"window_start"?: string
                  }
                  Relationships: [
                    
                  ]
                },"accounting_attempt_progress": {
                  Row: {
                    "attempt_id": string,"recorded_at": string,"status": string
                  }
                  ComputedFields: never
                  Insert: {
                    "attempt_id": string,"recorded_at"?: string,"status": string
                  }
                  Update: {
                    "attempt_id"?: string,"recorded_at"?: string,"status"?: string
                  }
                  Relationships: [
                    
                  ]
                },"accounting_piece_keys": {
                  Row: {
                    "count_id": string | null,"count_line_no": number | null,"created_at": string,"event_position": number,"id": number,"initial_bucket": string,"initial_report_class": string | null,"initial_waste_reason": string | null,"item_id": string,"movement_id": number | null,"occurred_at": string,"ord_class": number,"origin_kind": string,"piece_position": number,"source_id": string,"source_kind": string,"tie_breaker": number
                  }
                  ComputedFields: never
                  Insert: {
                    "count_id"?: string | null,"count_line_no"?: number | null,"created_at"?: string,"event_position": number,"id"?: never,"initial_bucket": string,"initial_report_class"?: string | null,"initial_waste_reason"?: string | null,"item_id": string,"movement_id"?: number | null,"occurred_at": string,"ord_class": number,"origin_kind": string,"piece_position": number,"source_id": string,"source_kind": string,"tie_breaker": number
                  }
                  Update: {
                    "count_id"?: string | null,"count_line_no"?: number | null,"created_at"?: string,"event_position"?: number,"id"?: never,"initial_bucket"?: string,"initial_report_class"?: string | null,"initial_waste_reason"?: string | null,"item_id"?: string,"movement_id"?: number | null,"occurred_at"?: string,"ord_class"?: number,"origin_kind"?: string,"piece_position"?: number,"source_id"?: string,"source_kind"?: string,"tie_breaker"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "accounting_piece_keys_count_line_fk"
      columns: ["count_id","count_line_no","item_id"]
isOneToOne: false
      referencedRelation: "stock_count_line_current"
      referencedColumns: ["count_id","line_no","item_id"]
    },{
      foreignKeyName: "accounting_piece_keys_count_line_fk"
      columns: ["count_id","count_line_no","item_id"]
isOneToOne: false
      referencedRelation: "stock_count_lines"
      referencedColumns: ["count_id","line_no","item_id"]
    },{
      foreignKeyName: "accounting_piece_keys_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "accounting_piece_keys_movement_fk"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"accounting_queue_stats": {
                  Row: {
                    "eligible_count": number,"id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "eligible_count": number,"id"?: number
                  }
                  Update: {
                    "eligible_count"?: number,"id"?: number
                  }
                  Relationships: [
                    
                  ]
                },"accounting_rederive_spans": {
                  Row: {
                    "cause": string,"change_id": number,"completed_at": string | null,"created_at": string,"cursor_order_id": string | null,"cursor_ordered_at": string | null,"effective_from": string,"effective_to": string | null,"family": string,"id": number,"orders_enqueued": number,"version_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "cause": string,"change_id": number,"completed_at"?: string | null,"created_at"?: string,"cursor_order_id"?: string | null,"cursor_ordered_at"?: string | null,"effective_from": string,"effective_to"?: string | null,"family": string,"id"?: never,"orders_enqueued"?: number,"version_id": string
                  }
                  Update: {
                    "cause"?: string,"change_id"?: number,"completed_at"?: string | null,"created_at"?: string,"cursor_order_id"?: string | null,"cursor_ordered_at"?: string | null,"effective_from"?: string,"effective_to"?: string | null,"family"?: string,"id"?: never,"orders_enqueued"?: number,"version_id"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "accounting_rederive_spans_change_id_fkey"
      columns: ["change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"accounting_runs": {
                  Row: {
                    "cause_id": string,"created_at": string,"entry_point": string,"historical_authorized": boolean,"id": number,"t_change": string,"window_start": string
                  }
                  ComputedFields: never
                  Insert: {
                    "cause_id": string,"created_at"?: string,"entry_point": string,"historical_authorized"?: boolean,"id"?: never,"t_change": string,"window_start": string
                  }
                  Update: {
                    "cause_id"?: string,"created_at"?: string,"entry_point"?: string,"historical_authorized"?: boolean,"id"?: never,"t_change"?: string,"window_start"?: string
                  }
                  Relationships: [
                    
                  ]
                },"accounting_window_watermark": {
                  Row: {
                    "id": number,"last_instant": string | null,"updated_at": string,"window_start": string
                  }
                  ComputedFields: never
                  Insert: {
                    "id"?: number,"last_instant"?: string | null,"updated_at"?: string,"window_start": string
                  }
                  Update: {
                    "id"?: number,"last_instant"?: string | null,"updated_at"?: string,"window_start"?: string
                  }
                  Relationships: [
                    
                  ]
                },"accounting_work_attempts": {
                  Row: {
                    "attempt_id": string,"kind": string,"order_id": string,"reason": string,"recorded_at": string,"sqlstate": string | null,"work_generation": number
                  }
                  ComputedFields: never
                  Insert: {
                    "attempt_id": string,"kind": string,"order_id": string,"reason": string,"recorded_at"?: string,"sqlstate"?: string | null,"work_generation": number
                  }
                  Update: {
                    "attempt_id"?: string,"kind"?: string,"order_id"?: string,"reason"?: string,"recorded_at"?: string,"sqlstate"?: string | null,"work_generation"?: number
                  }
                  Relationships: [
                    
                  ]
                },"accounting_work_completions": {
                  Row: {
                    "application_id": number | null,"attempt_id": string,"completed_at": string,"order_id": string,"outcome": string,"work_generation": number
                  }
                  ComputedFields: never
                  Insert: {
                    "application_id"?: number | null,"attempt_id": string,"completed_at"?: string,"order_id": string,"outcome": string,"work_generation": number
                  }
                  Update: {
                    "application_id"?: number | null,"attempt_id"?: string,"completed_at"?: string,"order_id"?: string,"outcome"?: string,"work_generation"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "accounting_work_completions_application_id_fkey"
      columns: ["application_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    }
                  ]
                },"accounting_work_events": {
                  Row: {
                    "cause": string,"cost_input_id": number | null,"created_at": string,"id": number,"order_id": string,"processed_at": string | null,"source_key": string,"span_id": number | null,"work_generation": number | null
                  }
                  ComputedFields: never
                  Insert: {
                    "cause": string,"cost_input_id"?: number | null,"created_at"?: string,"id"?: never,"order_id": string,"processed_at"?: string | null,"source_key": string,"span_id"?: number | null,"work_generation"?: number | null
                  }
                  Update: {
                    "cause"?: string,"cost_input_id"?: number | null,"created_at"?: string,"id"?: never,"order_id"?: string,"processed_at"?: string | null,"source_key"?: string,"span_id"?: number | null,"work_generation"?: number | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "accounting_work_events_cost_input_id_fkey"
      columns: ["cost_input_id"]
isOneToOne: false
      referencedRelation: "pos_cost_inputs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "accounting_work_events_span_id_fkey"
      columns: ["span_id"]
isOneToOne: false
      referencedRelation: "accounting_rederive_spans"
      referencedColumns: ["id"]
    }
                  ]
                },"accounting_work_queue": {
                  Row: {
                    "due_at": string | null,"eff_generation": number,"eligible": boolean,"has_new": boolean,"occurrence_at": string | null,"order_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "due_at"?: string | null,"eff_generation": number,"eligible": boolean,"has_new": boolean,"occurrence_at"?: string | null,"order_id": string
                  }
                  Update: {
                    "due_at"?: string | null,"eff_generation"?: number,"eligible"?: boolean,"has_new"?: boolean,"occurrence_at"?: string | null,"order_id"?: string
                  }
                  Relationships: [
                    
                  ]
                },"accounting_work_state": {
                  Row: {
                    "attempts": number,"blocked_item_ids": (string)[],"failed_at": string | null,"last_error_code": string | null,"last_outcome": string | null,"last_reason": string | null,"order_id": string,"updated_at": string,"work_generation": number
                  }
                  ComputedFields: never
                  Insert: {
                    "attempts"?: number,"blocked_item_ids"?: (string)[],"failed_at"?: string | null,"last_error_code"?: string | null,"last_outcome"?: string | null,"last_reason"?: string | null,"order_id": string,"updated_at"?: string,"work_generation"?: number
                  }
                  Update: {
                    "attempts"?: number,"blocked_item_ids"?: (string)[],"failed_at"?: string | null,"last_error_code"?: string | null,"last_outcome"?: string | null,"last_reason"?: string | null,"order_id"?: string,"updated_at"?: string,"work_generation"?: number
                  }
                  Relationships: [
                    
                  ]
                },"activation_history_bound": {
                  Row: {
                    "bound_at": string,"id": number,"stock_started_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "bound_at": string,"id"?: number,"stock_started_at": string
                  }
                  Update: {
                    "bound_at"?: string,"id"?: number,"stock_started_at"?: string
                  }
                  Relationships: [
                    
                  ]
                },"activation_history_input": {
                  Row: {
                    "bound_at": string,"cost_input_id": number,"order_id": string,"ordered_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "bound_at": string,"cost_input_id": number,"order_id": string,"ordered_at": string
                  }
                  Update: {
                    "bound_at"?: string,"cost_input_id"?: number,"order_id"?: string,"ordered_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "activation_history_input_cost_input_id_fkey"
      columns: ["cost_input_id"]
isOneToOne: false
      referencedRelation: "pos_cost_inputs"
      referencedColumns: ["id"]
    }
                  ]
                },"activation_history_loaded": {
                  Row: {
                    "id": number,"loaded_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "id"?: number,"loaded_at": string
                  }
                  Update: {
                    "id"?: number,"loaded_at"?: string
                  }
                  Relationships: [
                    
                  ]
                },"activation_history_posted": {
                  Row: {
                    "application_id": number,"cost_input_id": number,"order_id": string,"posted_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "application_id": number,"cost_input_id": number,"order_id": string,"posted_at"?: string
                  }
                  Update: {
                    "application_id"?: number,"cost_input_id"?: number,"order_id"?: string,"posted_at"?: string
                  }
                  Relationships: [
                    
                  ]
                },"closed_period_sources": {
                  Row: {
                    "closed_cause_id": string,"dependent_operation_id": number | null,"movement_id": number,"reason_code": string | null,"report_class": string | null,"source_id": string,"source_kind": string,"unwinds_movement_id": number | null,"waste_chain_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "closed_cause_id": string,"dependent_operation_id"?: number | null,"movement_id": number,"reason_code"?: string | null,"report_class"?: string | null,"source_id": string,"source_kind": string,"unwinds_movement_id"?: number | null,"waste_chain_id"?: string | null
                  }
                  Update: {
                    "closed_cause_id"?: string,"dependent_operation_id"?: number | null,"movement_id"?: number,"reason_code"?: string | null,"report_class"?: string | null,"source_id"?: string,"source_kind"?: string,"unwinds_movement_id"?: number | null,"waste_chain_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "closed_period_sources_dependent_operation_id_fkey"
      columns: ["dependent_operation_id"]
isOneToOne: false
      referencedRelation: "dependent_operation_heads"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "closed_period_sources_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "closed_period_sources_unwinds_movement_id_fkey"
      columns: ["unwinds_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"closed_span_orders": {
                  Row: {
                    "cause_id": string | null,"order_id": string,"ordered_at": string,"span_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "cause_id"?: string | null,"order_id": string,"ordered_at": string,"span_id": number
                  }
                  Update: {
                    "cause_id"?: string | null,"order_id"?: string,"ordered_at"?: string,"span_id"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "closed_span_orders_span_id_fkey"
      columns: ["span_id"]
isOneToOne: false
      referencedRelation: "accounting_rederive_spans"
      referencedColumns: ["id"]
    }
                  ]
                },"costing_changes": {
                  Row: {
                    "actor_id": string | null,"id": number,"kind": string,"payload": NonNullable<Json>,"reason": string | null,"recorded_at": string,"request_id": string,"result": NonNullable<Json>
                  }
                  ComputedFields: never
                  Insert: {
                    "actor_id"?: string | null,"id"?: never,"kind": string,"payload": NonNullable<Json>,"reason"?: string | null,"recorded_at"?: string,"request_id": string,"result": NonNullable<Json>
                  }
                  Update: {
                    "actor_id"?: string | null,"id"?: never,"kind"?: string,"payload"?: NonNullable<Json>,"reason"?: string | null,"recorded_at"?: string,"request_id"?: string,"result"?: NonNullable<Json>
                  }
                  Relationships: [
                    
                  ]
                },"deficit_settlement_effects": {
                  Row: {
                    "bucket": string,"id": number,"posted_b": number,"posted_c": number,"report_class": string | null,"settlement_id": number,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "bucket": string,"id"?: never,"posted_b"?: number,"posted_c"?: number,"report_class"?: string | null,"settlement_id": number,"waste_reason"?: string | null
                  }
                  Update: {
                    "bucket"?: string,"id"?: never,"posted_b"?: number,"posted_c"?: number,"report_class"?: string | null,"settlement_id"?: number,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "deficit_settlement_effects_settlement_id_fkey"
      columns: ["settlement_id"]
isOneToOne: false
      referencedRelation: "deficit_settlements"
      referencedColumns: ["id"]
    }
                  ]
                },"deficit_settlement_event_deltas": {
                  Row: {
                    "bucket": string,"delta_amount": number,"event_id": number,"locus": string,"report_class": string | null,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "bucket": string,"delta_amount": number,"event_id": number,"locus": string,"report_class"?: string | null,"waste_reason"?: string | null
                  }
                  Update: {
                    "bucket"?: string,"delta_amount"?: number,"event_id"?: number,"locus"?: string,"report_class"?: string | null,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "deficit_settlement_event_deltas_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "deficit_settlement_events"
      referencedColumns: ["id"]
    }
                  ]
                },"deficit_settlement_events": {
                  Row: {
                    "cause_id": string,"created_at": string,"delta_b_total": number,"delta_c_total": number,"economic_at": string,"event_no": number,"id": number,"new_bucket": string | null,"new_inflow_value": number,"new_kind": string,"new_provisional_value": number,"new_qty": number,"new_report_class": string | null,"new_waste_reason": string | null,"old_bucket": string | null,"old_inflow_value": number,"old_kind": string,"old_provisional_value": number,"old_qty": number,"old_report_class": string | null,"old_waste_reason": string | null,"operation": string,"posting_at": string,"run_id": number,"settlement_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "cause_id": string,"created_at"?: string,"delta_b_total"?: number,"delta_c_total"?: number,"economic_at": string,"event_no": number,"id"?: never,"new_bucket"?: string | null,"new_inflow_value": number,"new_kind": string,"new_provisional_value": number,"new_qty": number,"new_report_class"?: string | null,"new_waste_reason"?: string | null,"old_bucket"?: string | null,"old_inflow_value": number,"old_kind": string,"old_provisional_value": number,"old_qty": number,"old_report_class"?: string | null,"old_waste_reason"?: string | null,"operation": string,"posting_at": string,"run_id": number,"settlement_id": number
                  }
                  Update: {
                    "cause_id"?: string,"created_at"?: string,"delta_b_total"?: number,"delta_c_total"?: number,"economic_at"?: string,"event_no"?: number,"id"?: never,"new_bucket"?: string | null,"new_inflow_value"?: number,"new_kind"?: string,"new_provisional_value"?: number,"new_qty"?: number,"new_report_class"?: string | null,"new_waste_reason"?: string | null,"old_bucket"?: string | null,"old_inflow_value"?: number,"old_kind"?: string,"old_provisional_value"?: number,"old_qty"?: number,"old_report_class"?: string | null,"old_waste_reason"?: string | null,"operation"?: string,"posting_at"?: string,"run_id"?: number,"settlement_id"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "deficit_settlement_events_run_id_fkey"
      columns: ["run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "deficit_settlement_events_settlement_id_fkey"
      columns: ["settlement_id"]
isOneToOne: false
      referencedRelation: "deficit_settlements"
      referencedColumns: ["id"]
    }
                  ]
                },"deficit_settlements": {
                  Row: {
                    "carrier_shift_id": string | null,"carrier_shift_resolved": boolean,"deficit_piece_id": number,"event_no": number,"id": number,"inflow_piece_id": number,"inflow_value": number,"item_id": string,"last_run_id": number | null,"provisional_value": number,"required_bucket": string | null,"required_report_class": string | null,"required_waste_reason": string | null,"settled_qty": number,"settlement_kind": string,"updated_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "carrier_shift_id"?: string | null,"carrier_shift_resolved"?: boolean,"deficit_piece_id": number,"event_no"?: number,"id"?: never,"inflow_piece_id": number,"inflow_value": number,"item_id": string,"last_run_id"?: number | null,"provisional_value": number,"required_bucket"?: string | null,"required_report_class"?: string | null,"required_waste_reason"?: string | null,"settled_qty": number,"settlement_kind": string,"updated_at"?: string
                  }
                  Update: {
                    "carrier_shift_id"?: string | null,"carrier_shift_resolved"?: boolean,"deficit_piece_id"?: number,"event_no"?: number,"id"?: never,"inflow_piece_id"?: number,"inflow_value"?: number,"item_id"?: string,"last_run_id"?: number | null,"provisional_value"?: number,"required_bucket"?: string | null,"required_report_class"?: string | null,"required_waste_reason"?: string | null,"settled_qty"?: number,"settlement_kind"?: string,"updated_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "deficit_settlements_deficit_fk"
      columns: ["deficit_piece_id","item_id"]
isOneToOne: false
      referencedRelation: "accounting_piece_keys"
      referencedColumns: ["id","item_id"]
    },{
      foreignKeyName: "deficit_settlements_inflow_fk"
      columns: ["inflow_piece_id","item_id"]
isOneToOne: false
      referencedRelation: "accounting_piece_keys"
      referencedColumns: ["id","item_id"]
    },{
      foreignKeyName: "deficit_settlements_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "deficit_settlements_last_run_id_fkey"
      columns: ["last_run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    }
                  ]
                },"dependent_operation_class_amounts": {
                  Row: {
                    "basis_amount": number,"booked_amount": number,"bucket": string,"operation_id": number,"posted_cap_amount": number,"posted_current_date_cap_amount": number,"posted_current_date_reclass_amount": number,"posted_current_date_source_amount": number,"posted_original_reclass_amount": number,"posted_original_source_amount": number,"posted_receipt_amount": number,"report_class": string | null,"required_amount": number,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "basis_amount"?: number,"booked_amount"?: number,"bucket": string,"operation_id": number,"posted_cap_amount"?: number,"posted_current_date_cap_amount"?: number,"posted_current_date_reclass_amount"?: number,"posted_current_date_source_amount"?: number,"posted_original_reclass_amount"?: number,"posted_original_source_amount"?: number,"posted_receipt_amount"?: number,"report_class"?: string | null,"required_amount"?: number,"waste_reason"?: string | null
                  }
                  Update: {
                    "basis_amount"?: number,"booked_amount"?: number,"bucket"?: string,"operation_id"?: number,"posted_cap_amount"?: number,"posted_current_date_cap_amount"?: number,"posted_current_date_reclass_amount"?: number,"posted_current_date_source_amount"?: number,"posted_original_reclass_amount"?: number,"posted_original_source_amount"?: number,"posted_receipt_amount"?: number,"report_class"?: string | null,"required_amount"?: number,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "dependent_operation_class_amounts_operation_id_fkey"
      columns: ["operation_id"]
isOneToOne: false
      referencedRelation: "dependent_operation_heads"
      referencedColumns: ["id"]
    }
                  ]
                },"dependent_operation_heads": {
                  Row: {
                    "basis_qty": number,"cancelled_at": string | null,"cancelled_run_id": number | null,"cap_allocation": number | null,"certified_held_effect": number | null,"created_at": string,"economic_at": string,"effective_receipt_credit": number | null,"event_position": number,"id": number,"item_id": string,"last_run_id": number | null,"new_bucket": string | null,"new_report_class": string | null,"new_waste_reason": string | null,"old_bucket": string | null,"old_report_class": string | null,"old_waste_reason": string | null,"operation_kind": string,"original_signed_source_credit": number | null,"piece_position": number,"pinned_shift_id": string | null,"pinned_shift_resolved": boolean,"quantity_intent": number,"reclass_value": number | null,"retained_qty": number | null,"source_id": string,"source_kind": string,"updated_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "basis_qty"?: number,"cancelled_at"?: string | null,"cancelled_run_id"?: number | null,"cap_allocation"?: number | null,"certified_held_effect"?: number | null,"created_at"?: string,"economic_at": string,"effective_receipt_credit"?: number | null,"event_position": number,"id"?: never,"item_id": string,"last_run_id"?: number | null,"new_bucket"?: string | null,"new_report_class"?: string | null,"new_waste_reason"?: string | null,"old_bucket"?: string | null,"old_report_class"?: string | null,"old_waste_reason"?: string | null,"operation_kind": string,"original_signed_source_credit"?: number | null,"piece_position"?: number,"pinned_shift_id"?: string | null,"pinned_shift_resolved"?: boolean,"quantity_intent": number,"reclass_value"?: number | null,"retained_qty"?: number | null,"source_id": string,"source_kind": string,"updated_at"?: string
                  }
                  Update: {
                    "basis_qty"?: number,"cancelled_at"?: string | null,"cancelled_run_id"?: number | null,"cap_allocation"?: number | null,"certified_held_effect"?: number | null,"created_at"?: string,"economic_at"?: string,"effective_receipt_credit"?: number | null,"event_position"?: number,"id"?: never,"item_id"?: string,"last_run_id"?: number | null,"new_bucket"?: string | null,"new_report_class"?: string | null,"new_waste_reason"?: string | null,"old_bucket"?: string | null,"old_report_class"?: string | null,"old_waste_reason"?: string | null,"operation_kind"?: string,"original_signed_source_credit"?: number | null,"piece_position"?: number,"pinned_shift_id"?: string | null,"pinned_shift_resolved"?: boolean,"quantity_intent"?: number,"reclass_value"?: number | null,"retained_qty"?: number | null,"source_id"?: string,"source_kind"?: string,"updated_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "dependent_operation_heads_cancelled_run_id_fkey"
      columns: ["cancelled_run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "dependent_operation_heads_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "dependent_operation_heads_last_run_id_fkey"
      columns: ["last_run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    }
                  ]
                },"expense_categories": {
                  Row: {
                    "active": boolean,"created_at": string,"id": string,"kind": string,"name": string
                  }
                  ComputedFields: never
                  Insert: {
                    "active"?: boolean,"created_at"?: string,"id"?: string,"kind": string,"name": string
                  }
                  Update: {
                    "active"?: boolean,"created_at"?: string,"id"?: string,"kind"?: string,"name"?: string
                  }
                  Relationships: [
                    
                  ]
                },"expense_entries": {
                  Row: {
                    "amount": number | null,"category_id": string | null,"created_at": string,"created_by": string | null,"driver_label": string | null,"expense_date": string | null,"hourly_rate": number | null,"hours": number | null,"id": string,"is_estimate": boolean | null,"note": string | null,"paid_on": string | null,"period_month": string | null,"request_id": string,"void_reason": string | null,"voids_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "amount"?: number | null,"category_id"?: string | null,"created_at"?: string,"created_by"?: string | null,"driver_label"?: string | null,"expense_date"?: string | null,"hourly_rate"?: number | null,"hours"?: number | null,"id"?: string,"is_estimate"?: boolean | null,"note"?: string | null,"paid_on"?: string | null,"period_month"?: string | null,"request_id": string,"void_reason"?: string | null,"voids_id"?: string | null
                  }
                  Update: {
                    "amount"?: number | null,"category_id"?: string | null,"created_at"?: string,"created_by"?: string | null,"driver_label"?: string | null,"expense_date"?: string | null,"hourly_rate"?: number | null,"hours"?: number | null,"id"?: string,"is_estimate"?: boolean | null,"note"?: string | null,"paid_on"?: string | null,"period_month"?: string | null,"request_id"?: string,"void_reason"?: string | null,"voids_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "expense_entries_category_id_fkey"
      columns: ["category_id"]
isOneToOne: false
      referencedRelation: "expense_categories"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "expense_entries_voids_id_fkey"
      columns: ["voids_id"]
isOneToOne: true
      referencedRelation: "expense_entries"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "expense_entries_voids_id_fkey"
      columns: ["voids_id"]
isOneToOne: true
      referencedRelation: "expense_lines"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "expense_entries_voids_id_fkey"
      columns: ["voids_id"]
isOneToOne: true
      referencedRelation: "expense_lines"
      referencedColumns: ["void_id"]
    }
                  ]
                },"inventory_activation": {
                  Row: {
                    "approved_at": string,"approved_by": string | null,"id": number,"opening_manifest_hash": string,"request_id": string,"stock_started_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "approved_at"?: string,"approved_by"?: string | null,"id"?: number,"opening_manifest_hash": string,"request_id": string,"stock_started_at": string
                  }
                  Update: {
                    "approved_at"?: string,"approved_by"?: string | null,"id"?: number,"opening_manifest_hash"?: string,"request_id"?: string,"stock_started_at"?: string
                  }
                  Relationships: [
                    
                  ]
                },"inventory_activation_requests": {
                  Row: {
                    "created_at": string,"payload_hash": string,"request_id": string,"result": NonNullable<Json>
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"payload_hash": string,"request_id": string,"result": NonNullable<Json>
                  }
                  Update: {
                    "created_at"?: string,"payload_hash"?: string,"request_id"?: string,"result"?: NonNullable<Json>
                  }
                  Relationships: [
                    
                  ]
                },"inventory_opening_observations": {
                  Row: {
                    "base_unit": string,"explicit_zero": boolean,"item_id": string,"line_no": number | null,"observed_at": string,"opening_id": string | null,"quantity": number
                  }
                  ComputedFields: never
                  Insert: {
                    "base_unit": string,"explicit_zero": boolean,"item_id": string,"line_no"?: number | null,"observed_at": string,"opening_id"?: string | null,"quantity": number
                  }
                  Update: {
                    "base_unit"?: string,"explicit_zero"?: boolean,"item_id"?: string,"line_no"?: number | null,"observed_at"?: string,"opening_id"?: string | null,"quantity"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "inventory_opening_observations_item_id_fkey"
      columns: ["item_id"]
isOneToOne: true
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "inventory_opening_observations_line_fk"
      columns: ["opening_id","line_no"]
isOneToOne: false
      referencedRelation: "opening_stock_lines"
      referencedColumns: ["opening_id","line_no"]
    }
                  ]
                },"item_balances": {
                  Row: {
                    "avg_cost": number,"has_uncovered_deficit": boolean,"item_id": string,"last_occurred_at": string | null,"on_hand_qty": number,"on_hand_value": number
                  }
                  ComputedFields: never
                  Insert: {
                    "avg_cost"?: number,"has_uncovered_deficit"?: boolean,"item_id": string,"last_occurred_at"?: string | null,"on_hand_qty"?: number,"on_hand_value"?: number
                  }
                  Update: {
                    "avg_cost"?: number,"has_uncovered_deficit"?: boolean,"item_id"?: string,"last_occurred_at"?: string | null,"on_hand_qty"?: number,"on_hand_value"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_balances_item_id_fkey"
      columns: ["item_id"]
isOneToOne: true
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"item_conversion_versions": {
                  Row: {
                    "created_change_id": number,"effective_from": string,"effective_to": string | null,"factor_to_base": number,"id": string,"item_id": string,"superseded_change_id": number | null,"unit_code": string,"valid_during": unknown
                  }
                  ComputedFields: never
                  Insert: {
                    "created_change_id": number,"effective_from": string,"effective_to"?: string | null,"factor_to_base": number,"id"?: string,"item_id": string,"superseded_change_id"?: number | null,"unit_code": string,"valid_during"?: never
                  }
                  Update: {
                    "created_change_id"?: number,"effective_from"?: string,"effective_to"?: string | null,"factor_to_base"?: number,"id"?: string,"item_id"?: string,"superseded_change_id"?: number | null,"unit_code"?: string,"valid_during"?: never
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_conversion_versions_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_conversion_versions_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_conversion_versions_superseded_change_id_fkey"
      columns: ["superseded_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_conversion_versions_unit_code_fkey"
      columns: ["unit_code"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    }
                  ]
                },"item_loss_versions": {
                  Row: {
                    "created_change_id": number,"effective_from": string,"effective_to": string | null,"id": string,"item_id": string,"loss_pct": number,"superseded_change_id": number | null,"valid_during": unknown
                  }
                  ComputedFields: never
                  Insert: {
                    "created_change_id": number,"effective_from": string,"effective_to"?: string | null,"id"?: string,"item_id": string,"loss_pct": number,"superseded_change_id"?: number | null,"valid_during"?: never
                  }
                  Update: {
                    "created_change_id"?: number,"effective_from"?: string,"effective_to"?: string | null,"id"?: string,"item_id"?: string,"loss_pct"?: number,"superseded_change_id"?: number | null,"valid_during"?: never
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_loss_versions_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_loss_versions_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_loss_versions_superseded_change_id_fkey"
      columns: ["superseded_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"item_opening_prices": {
                  Row: {
                    "approved_at": string,"approved_by": string | null,"base_unit": string,"created_change_id": number,"id": string,"item_id": string,"superseded_change_id": number | null,"unit_cost": number,"zero_cost_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "approved_at"?: string,"approved_by"?: string | null,"base_unit": string,"created_change_id": number,"id"?: string,"item_id": string,"superseded_change_id"?: number | null,"unit_cost": number,"zero_cost_reason"?: string | null
                  }
                  Update: {
                    "approved_at"?: string,"approved_by"?: string | null,"base_unit"?: string,"created_change_id"?: number,"id"?: string,"item_id"?: string,"superseded_change_id"?: number | null,"unit_cost"?: number,"zero_cost_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_opening_prices_base_unit_fkey"
      columns: ["base_unit"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "item_opening_prices_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_opening_prices_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "item_opening_prices_superseded_change_id_fkey"
      columns: ["superseded_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"item_provisional_seeds": {
                  Row: {
                    "base_unit": string,"created_at": string,"item_id": string,"opening_price_id": string,"unit_cost": number
                  }
                  ComputedFields: never
                  Insert: {
                    "base_unit": string,"created_at"?: string,"item_id": string,"opening_price_id": string,"unit_cost": number
                  }
                  Update: {
                    "base_unit"?: string,"created_at"?: string,"item_id"?: string,"opening_price_id"?: string,"unit_cost"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_provisional_seeds_base_unit_fkey"
      columns: ["base_unit"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "item_provisional_seeds_item_id_fkey"
      columns: ["item_id"]
isOneToOne: true
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"item_tracking_history": {
                  Row: {
                    "active": boolean,"basis": string,"count_frequency": string,"id": number,"item_id": string,"known_since": string,"recorded_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "active": boolean,"basis": string,"count_frequency": string,"id"?: never,"item_id": string,"known_since": string,"recorded_at"?: string
                  }
                  Update: {
                    "active"?: boolean,"basis"?: string,"count_frequency"?: string,"id"?: never,"item_id"?: string,"known_since"?: string,"recorded_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_tracking_history_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"item_unit_conversions": {
                  Row: {
                    "factor_to_base": number,"item_id": string,"unit": string
                  }
                  ComputedFields: never
                  Insert: {
                    "factor_to_base": number,"item_id": string,"unit": string
                  }
                  Update: {
                    "factor_to_base"?: number,"item_id"?: string,"unit"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "item_unit_conversions_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"legacy_certification_groups": {
                  Row: {
                    "certified_at": string,"certified_qty": number,"certified_value": number,"group_kind": string,"id": number,"item_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "certified_at"?: string,"certified_qty": number,"certified_value": number,"group_kind": string,"id"?: never,"item_id": string
                  }
                  Update: {
                    "certified_at"?: string,"certified_qty"?: number,"certified_value"?: number,"group_kind"?: string,"id"?: never,"item_id"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "legacy_certification_groups_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"legacy_certification_members": {
                  Row: {
                    "group_id": number,"item_id": string,"member_role": string,"movement_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "group_id": number,"item_id": string,"member_role": string,"movement_id": number
                  }
                  Update: {
                    "group_id"?: number,"item_id"?: string,"member_role"?: string,"movement_id"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "legacy_certification_members_group_fk"
      columns: ["group_id","item_id"]
isOneToOne: false
      referencedRelation: "legacy_certification_groups"
      referencedColumns: ["id","item_id"]
    },{
      foreignKeyName: "legacy_certification_members_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "legacy_certification_members_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"legacy_certification_splits": {
                  Row: {
                    "amount": number,"bucket": string,"group_id": number,"line_no": number,"locus": string,"report_class": string | null,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "amount": number,"bucket": string,"group_id": number,"line_no": number,"locus": string,"report_class"?: string | null,"waste_reason"?: string | null
                  }
                  Update: {
                    "amount"?: number,"bucket"?: string,"group_id"?: number,"line_no"?: number,"locus"?: string,"report_class"?: string | null,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "legacy_certification_splits_group_id_fkey"
      columns: ["group_id"]
isOneToOne: false
      referencedRelation: "legacy_certification_groups"
      referencedColumns: ["id"]
    }
                  ]
                },"month_expense_status": {
                  Row: {
                    "complete": boolean,"confirmed_at": string | null,"confirmed_by": string | null,"month": string
                  }
                  ComputedFields: never
                  Insert: {
                    "complete": boolean,"confirmed_at"?: string | null,"confirmed_by"?: string | null,"month": string
                  }
                  Update: {
                    "complete"?: boolean,"confirmed_at"?: string | null,"confirmed_by"?: string | null,"month"?: string
                  }
                  Relationships: [
                    
                  ]
                },"movement_attributions": {
                  Row: {
                    "attributed_at": string,"movement_id": number,"shift_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "attributed_at"?: string,"movement_id": number,"shift_id"?: string | null
                  }
                  Update: {
                    "attributed_at"?: string,"movement_id"?: number,"shift_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "movement_attributions_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"movement_value_heads": {
                  Row: {
                    "base_adjustment_total": number,"base_qty": number,"base_total": number,"base_unit_cost": number,"item_id": string,"last_run_id": number | null,"opened_deficit_qty": number,"opened_deficit_value": number,"piece_id": number,"settlement_adjustment_total": number,"updated_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "base_adjustment_total"?: number,"base_qty": number,"base_total"?: number,"base_unit_cost"?: number,"item_id": string,"last_run_id"?: number | null,"opened_deficit_qty"?: number,"opened_deficit_value"?: number,"piece_id": number,"settlement_adjustment_total"?: number,"updated_at"?: string
                  }
                  Update: {
                    "base_adjustment_total"?: number,"base_qty"?: number,"base_total"?: number,"base_unit_cost"?: number,"item_id"?: string,"last_run_id"?: number | null,"opened_deficit_qty"?: number,"opened_deficit_value"?: number,"piece_id"?: number,"settlement_adjustment_total"?: number,"updated_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "movement_value_heads_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "movement_value_heads_last_run_id_fkey"
      columns: ["last_run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "movement_value_heads_piece_fk"
      columns: ["piece_id","item_id"]
isOneToOne: false
      referencedRelation: "accounting_piece_keys"
      referencedColumns: ["id","item_id"]
    }
                  ]
                },"open_deficit_queue": {
                  Row: {
                    "event_position": number,"item_id": string,"occurred_at": string,"ord_class": number,"piece_id": number,"piece_position": number,"provisional_unit_cost": number,"qty_uncovered": number,"source_id": string,"source_kind": string,"tie_breaker": number,"value_uncovered": number
                  }
                  ComputedFields: never
                  Insert: {
                    "event_position": number,"item_id": string,"occurred_at": string,"ord_class": number,"piece_id": number,"piece_position": number,"provisional_unit_cost": number,"qty_uncovered": number,"source_id": string,"source_kind": string,"tie_breaker": number,"value_uncovered": number
                  }
                  Update: {
                    "event_position"?: number,"item_id"?: string,"occurred_at"?: string,"ord_class"?: number,"piece_id"?: number,"piece_position"?: number,"provisional_unit_cost"?: number,"qty_uncovered"?: number,"source_id"?: string,"source_kind"?: string,"tie_breaker"?: number,"value_uncovered"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "open_deficit_queue_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "open_deficit_queue_piece_fk"
      columns: ["piece_id","item_id"]
isOneToOne: false
      referencedRelation: "accounting_piece_keys"
      referencedColumns: ["id","item_id"]
    }
                  ]
                },"opening_stock_lines": {
                  Row: {
                    "item_id": string,"line_no": number,"opening_id": string,"quantity": number,"unit": string,"unit_cost": number
                  }
                  ComputedFields: never
                  Insert: {
                    "item_id": string,"line_no": number,"opening_id": string,"quantity": number,"unit": string,"unit_cost": number
                  }
                  Update: {
                    "item_id"?: string,"line_no"?: number,"opening_id"?: string,"quantity"?: number,"unit"?: string,"unit_cost"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "opening_stock_lines_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "opening_stock_lines_opening_id_fkey"
      columns: ["opening_id"]
isOneToOne: false
      referencedRelation: "opening_stocks"
      referencedColumns: ["id"]
    }
                  ]
                },"opening_stocks": {
                  Row: {
                    "created_at": string,"created_by": string | null,"id": string,"occurred_at": string,"request_id": string,"requested_at": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"created_by"?: string | null,"id": string,"occurred_at": string,"request_id": string,"requested_at"?: string | null
                  }
                  Update: {
                    "created_at"?: string,"created_by"?: string | null,"id"?: string,"occurred_at"?: string,"request_id"?: string,"requested_at"?: string | null
                  }
                  Relationships: [
                    
                  ]
                },"order_cost_applications": {
                  Row: {
                    "algorithm_version": number,"attempt_id": string | null,"causes": NonNullable<Json>,"cost_input_id": number,"created_at": string,"disposition": string,"event_position": number | null,"exact_requirements": Json | null,"id": number,"movement_owner_id": number | null,"occurred_at": string | null,"order_id": string,"posting_batch": string | null,"predecessor_id": number | null,"provenance": Json | null,"receipt_kind": string,"requirements": Json | null,"retire_batch": string | null,"retired_application_id": number | null,"reversal_movement_ids": (number)[],"shift_id": string | null,"signature": string,"snapshot_id": number,"work_generation": number
                  }
                  ComputedFields: never
                  Insert: {
                    "algorithm_version"?: number,"attempt_id"?: string | null,"causes"?: NonNullable<Json>,"cost_input_id": number,"created_at"?: string,"disposition": string,"event_position"?: number | null,"exact_requirements"?: Json | null,"id"?: number,"movement_owner_id"?: number | null,"occurred_at"?: string | null,"order_id": string,"posting_batch"?: string | null,"predecessor_id"?: number | null,"provenance"?: Json | null,"receipt_kind": string,"requirements"?: Json | null,"retire_batch"?: string | null,"retired_application_id"?: number | null,"reversal_movement_ids"?: (number)[],"shift_id"?: string | null,"signature": string,"snapshot_id": number,"work_generation": number
                  }
                  Update: {
                    "algorithm_version"?: number,"attempt_id"?: string | null,"causes"?: NonNullable<Json>,"cost_input_id"?: number,"created_at"?: string,"disposition"?: string,"event_position"?: number | null,"exact_requirements"?: Json | null,"id"?: number,"movement_owner_id"?: number | null,"occurred_at"?: string | null,"order_id"?: string,"posting_batch"?: string | null,"predecessor_id"?: number | null,"provenance"?: Json | null,"receipt_kind"?: string,"requirements"?: Json | null,"retire_batch"?: string | null,"retired_application_id"?: number | null,"reversal_movement_ids"?: (number)[],"shift_id"?: string | null,"signature"?: string,"snapshot_id"?: number,"work_generation"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_cost_applications_cost_input_id_fkey"
      columns: ["cost_input_id"]
isOneToOne: false
      referencedRelation: "pos_cost_inputs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_applications_movement_owner_id_fkey"
      columns: ["movement_owner_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_applications_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_applications_retired_application_id_fkey"
      columns: ["retired_application_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_applications_snapshot_id_fkey"
      columns: ["snapshot_id"]
isOneToOne: false
      referencedRelation: "pos_order_snapshots"
      referencedColumns: ["id"]
    }
                  ]
                },"order_cost_movement_links": {
                  Row: {
                    "application_id": number,"event_position": number | null,"item_id": string,"movement_id": number,"order_id": string,"piece_position": number | null
                  }
                  ComputedFields: never
                  Insert: {
                    "application_id": number,"event_position"?: number | null,"item_id": string,"movement_id": number,"order_id": string,"piece_position"?: number | null
                  }
                  Update: {
                    "application_id"?: number,"event_position"?: number | null,"item_id"?: string,"movement_id"?: number,"order_id"?: string,"piece_position"?: number | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_cost_movement_links_application_id_fkey"
      columns: ["application_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_movement_links_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_movement_links_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"order_cost_state": {
                  Row: {
                    "causes": NonNullable<Json>,"disposition": string | null,"evaluated_at": string | null,"event_position": number | null,"latest_application_id": number | null,"latest_input_id": number | null,"order_id": string,"owner_application_id": number | null,"signature": string | null,"updated_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "causes"?: NonNullable<Json>,"disposition"?: string | null,"evaluated_at"?: string | null,"event_position"?: number | null,"latest_application_id"?: number | null,"latest_input_id"?: number | null,"order_id": string,"owner_application_id"?: number | null,"signature"?: string | null,"updated_at"?: string
                  }
                  Update: {
                    "causes"?: NonNullable<Json>,"disposition"?: string | null,"evaluated_at"?: string | null,"event_position"?: number | null,"latest_application_id"?: number | null,"latest_input_id"?: number | null,"order_id"?: string,"owner_application_id"?: number | null,"signature"?: string | null,"updated_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_cost_state_latest_application_id_fkey"
      columns: ["latest_application_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_state_latest_input_id_fkey"
      columns: ["latest_input_id"]
isOneToOne: false
      referencedRelation: "pos_cost_inputs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_cost_state_owner_application_id_fkey"
      columns: ["owner_application_id"]
isOneToOne: false
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    }
                  ]
                },"order_disposition_applications": {
                  Row: {
                    "application_id": number,"cogs_cost_delta": number,"created_at": string,"event_id": number,"order_id": string,"profit_delta": number,"stock_qty_delta": number,"stock_value_delta": number,"waste_cost_delta": number
                  }
                  ComputedFields: never
                  Insert: {
                    "application_id": number,"cogs_cost_delta": number,"created_at"?: string,"event_id": number,"order_id": string,"profit_delta": number,"stock_qty_delta": number,"stock_value_delta": number,"waste_cost_delta": number
                  }
                  Update: {
                    "application_id"?: number,"cogs_cost_delta"?: number,"created_at"?: string,"event_id"?: number,"order_id"?: string,"profit_delta"?: number,"stock_qty_delta"?: number,"stock_value_delta"?: number,"waste_cost_delta"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_disposition_applications_application_id_fkey"
      columns: ["application_id"]
isOneToOne: true
      referencedRelation: "order_cost_applications"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_disposition_applications_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "order_decision_queue"
      referencedColumns: ["event_id"]
    },{
      foreignKeyName: "order_disposition_applications_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "order_disposition_events"
      referencedColumns: ["id"]
    }
                  ]
                },"order_disposition_events": {
                  Row: {
                    "actor": string | null,"class": string,"cost_input_id": number,"created_at": string,"decision": string,"episode": number,"id": number,"order_id": string,"order_total": number,"owner_reviewed": boolean,"prep_hash": string | null,"prep_snapshot_id": number | null,"prior_event_id": number | null,"q_items": NonNullable<Json>,"q_signature": string | null,"reason": string | null,"refund_revision_ids": (number)[],"refund_signature": string,"refund_total": number,"returned": NonNullable<Json>,"source": string
                  }
                  ComputedFields: never
                  Insert: {
                    "actor"?: string | null,"class": string,"cost_input_id": number,"created_at"?: string,"decision": string,"episode": number,"id"?: never,"order_id": string,"order_total": number,"owner_reviewed": boolean,"prep_hash"?: string | null,"prep_snapshot_id"?: number | null,"prior_event_id"?: number | null,"q_items"?: NonNullable<Json>,"q_signature"?: string | null,"reason"?: string | null,"refund_revision_ids"?: (number)[],"refund_signature": string,"refund_total": number,"returned"?: NonNullable<Json>,"source": string
                  }
                  Update: {
                    "actor"?: string | null,"class"?: string,"cost_input_id"?: number,"created_at"?: string,"decision"?: string,"episode"?: number,"id"?: never,"order_id"?: string,"order_total"?: number,"owner_reviewed"?: boolean,"prep_hash"?: string | null,"prep_snapshot_id"?: number | null,"prior_event_id"?: number | null,"q_items"?: NonNullable<Json>,"q_signature"?: string | null,"reason"?: string | null,"refund_revision_ids"?: (number)[],"refund_signature"?: string,"refund_total"?: number,"returned"?: NonNullable<Json>,"source"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_disposition_events_cost_input_id_fkey"
      columns: ["cost_input_id"]
isOneToOne: false
      referencedRelation: "pos_cost_inputs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_disposition_events_prep_snapshot_id_fkey"
      columns: ["prep_snapshot_id"]
isOneToOne: false
      referencedRelation: "pos_order_snapshots"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_disposition_events_prior_event_id_fkey"
      columns: ["prior_event_id"]
isOneToOne: false
      referencedRelation: "order_decision_queue"
      referencedColumns: ["event_id"]
    },{
      foreignKeyName: "order_disposition_events_prior_event_id_fkey"
      columns: ["prior_event_id"]
isOneToOne: false
      referencedRelation: "order_disposition_events"
      referencedColumns: ["id"]
    }
                  ]
                },"order_disposition_requests": {
                  Row: {
                    "created_at": string,"event_id": number,"order_id": string,"payload_hash": string,"request_id": string,"result": NonNullable<Json>
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"event_id": number,"order_id": string,"payload_hash": string,"request_id": string,"result": NonNullable<Json>
                  }
                  Update: {
                    "created_at"?: string,"event_id"?: number,"order_id"?: string,"payload_hash"?: string,"request_id"?: string,"result"?: NonNullable<Json>
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_disposition_requests_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "order_decision_queue"
      referencedColumns: ["event_id"]
    },{
      foreignKeyName: "order_disposition_requests_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "order_disposition_events"
      referencedColumns: ["id"]
    }
                  ]
                },"order_disposition_state": {
                  Row: {
                    "class": string | null,"context": NonNullable<Json>,"cost_input_id": number | null,"episode": number,"event_id": number | null,"is_open": boolean,"order_id": string,"review_reason": string | null,"token": string | null,"updated_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "class"?: string | null,"context"?: NonNullable<Json>,"cost_input_id"?: number | null,"episode"?: number,"event_id"?: number | null,"is_open"?: boolean,"order_id": string,"review_reason"?: string | null,"token"?: string | null,"updated_at"?: string
                  }
                  Update: {
                    "class"?: string | null,"context"?: NonNullable<Json>,"cost_input_id"?: number | null,"episode"?: number,"event_id"?: number | null,"is_open"?: boolean,"order_id"?: string,"review_reason"?: string | null,"token"?: string | null,"updated_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "order_disposition_state_cost_input_id_fkey"
      columns: ["cost_input_id"]
isOneToOne: false
      referencedRelation: "pos_cost_inputs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "order_disposition_state_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "order_decision_queue"
      referencedColumns: ["event_id"]
    },{
      foreignKeyName: "order_disposition_state_event_id_fkey"
      columns: ["event_id"]
isOneToOne: false
      referencedRelation: "order_disposition_events"
      referencedColumns: ["id"]
    }
                  ]
                },"owner": {
                  Row: {
                    "created_at": string,"id": boolean,"user_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"id"?: boolean,"user_id": string
                  }
                  Update: {
                    "created_at"?: string,"id"?: boolean,"user_id"?: string
                  }
                  Relationships: [
                    
                  ]
                },"packaging_lines": {
                  Row: {
                    "capacity_kg": number | null,"id": string,"line_no": number,"quantity": number,"stock_item_id": string,"unit_code": string,"version_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "capacity_kg"?: number | null,"id"?: string,"line_no": number,"quantity": number,"stock_item_id": string,"unit_code": string,"version_id": string
                  }
                  Update: {
                    "capacity_kg"?: number | null,"id"?: string,"line_no"?: number,"quantity"?: number,"stock_item_id"?: string,"unit_code"?: string,"version_id"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "packaging_lines_stock_item_id_fkey"
      columns: ["stock_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "packaging_lines_unit_code_fkey"
      columns: ["unit_code"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "packaging_lines_version_id_fkey"
      columns: ["version_id"]
isOneToOne: false
      referencedRelation: "packaging_versions"
      referencedColumns: ["id"]
    }
                  ]
                },"packaging_subjects": {
                  Row: {
                    "created_change_id": number,"id": string,"kind": string,"order_type_key": Json | null,"pos_item_id": string | null,"size_key": Json | null
                  }
                  ComputedFields: never
                  Insert: {
                    "created_change_id": number,"id"?: string,"kind": string,"order_type_key"?: Json | null,"pos_item_id"?: string | null,"size_key"?: Json | null
                  }
                  Update: {
                    "created_change_id"?: number,"id"?: string,"kind"?: string,"order_type_key"?: Json | null,"pos_item_id"?: string | null,"size_key"?: Json | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "packaging_subjects_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"packaging_versions": {
                  Row: {
                    "created_change_id": number,"decision": string,"effective_from": string,"effective_to": string | null,"id": string,"subject_id": string,"superseded_change_id": number | null,"valid_during": unknown
                  }
                  ComputedFields: never
                  Insert: {
                    "created_change_id": number,"decision": string,"effective_from": string,"effective_to"?: string | null,"id"?: string,"subject_id": string,"superseded_change_id"?: number | null,"valid_during"?: never
                  }
                  Update: {
                    "created_change_id"?: number,"decision"?: string,"effective_from"?: string,"effective_to"?: string | null,"id"?: string,"subject_id"?: string,"superseded_change_id"?: number | null,"valid_during"?: never
                  }
                  Relationships: [
                    {
      foreignKeyName: "packaging_versions_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "packaging_versions_subject_id_fkey"
      columns: ["subject_id"]
isOneToOne: false
      referencedRelation: "packaging_subjects"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "packaging_versions_superseded_change_id_fkey"
      columns: ["superseded_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"period_revisions": {
                  Row: {
                    "amount": number,"bucket": string,"cause_batch_id": string,"created_at": string,"id": number,"item_id": string,"shift_id": string | null,"source_movement_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "amount": number,"bucket": string,"cause_batch_id": string,"created_at"?: string,"id"?: never,"item_id": string,"shift_id"?: string | null,"source_movement_id": number
                  }
                  Update: {
                    "amount"?: number,"bucket"?: string,"cause_batch_id"?: string,"created_at"?: string,"id"?: never,"item_id"?: string,"shift_id"?: string | null,"source_movement_id"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "period_revisions_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "period_revisions_source_movement_id_fkey"
      columns: ["source_movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"pos_cost_inputs": {
                  Row: {
                    "captured_at": string,"digest": string,"id": number,"input_revision": number,"missing_from_pos": boolean,"order_id": string,"origin": string,"refund_revision_ids": (number)[],"snapshot_id": number,"source_run_id": number | null
                  }
                  ComputedFields: never
                  Insert: {
                    "captured_at"?: string,"digest": string,"id"?: never,"input_revision": number,"missing_from_pos": boolean,"order_id": string,"origin": string,"refund_revision_ids": (number)[],"snapshot_id": number,"source_run_id"?: number | null
                  }
                  Update: {
                    "captured_at"?: string,"digest"?: string,"id"?: never,"input_revision"?: number,"missing_from_pos"?: boolean,"order_id"?: string,"origin"?: string,"refund_revision_ids"?: (number)[],"snapshot_id"?: number,"source_run_id"?: number | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "pos_cost_inputs_snapshot_id_fkey"
      columns: ["snapshot_id"]
isOneToOne: false
      referencedRelation: "pos_order_snapshots"
      referencedColumns: ["id"]
    }
                  ]
                },"pos_map_subjects": {
                  Row: {
                    "created_change_id": number,"id": string,"kind": string,"option_scope": string | null,"option_value": string | null,"pos_item_id": string | null,"size_key": Json | null
                  }
                  ComputedFields: never
                  Insert: {
                    "created_change_id": number,"id"?: string,"kind": string,"option_scope"?: string | null,"option_value"?: string | null,"pos_item_id"?: string | null,"size_key"?: Json | null
                  }
                  Update: {
                    "created_change_id"?: number,"id"?: string,"kind"?: string,"option_scope"?: string | null,"option_value"?: string | null,"pos_item_id"?: string | null,"size_key"?: Json | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "pos_map_subjects_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"pos_map_versions": {
                  Row: {
                    "created_change_id": number,"effective_from": string,"effective_to": string | null,"exception_reason": string | null,"family": string,"id": string,"option_policy": string | null,"quantity_per_basis": number | null,"recipe_id": string | null,"stock_item_id": string | null,"subject_id": string,"superseded_change_id": number | null,"target_kind": string | null,"unit_code": string | null,"valid_during": unknown
                  }
                  ComputedFields: never
                  Insert: {
                    "created_change_id": number,"effective_from": string,"effective_to"?: string | null,"exception_reason"?: string | null,"family": string,"id"?: string,"option_policy"?: string | null,"quantity_per_basis"?: number | null,"recipe_id"?: string | null,"stock_item_id"?: string | null,"subject_id": string,"superseded_change_id"?: number | null,"target_kind"?: string | null,"unit_code"?: string | null,"valid_during"?: never
                  }
                  Update: {
                    "created_change_id"?: number,"effective_from"?: string,"effective_to"?: string | null,"exception_reason"?: string | null,"family"?: string,"id"?: string,"option_policy"?: string | null,"quantity_per_basis"?: number | null,"recipe_id"?: string | null,"stock_item_id"?: string | null,"subject_id"?: string,"superseded_change_id"?: number | null,"target_kind"?: string | null,"unit_code"?: string | null,"valid_during"?: never
                  }
                  Relationships: [
                    {
      foreignKeyName: "pos_map_versions_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "pos_map_versions_recipe_id_fkey"
      columns: ["recipe_id"]
isOneToOne: false
      referencedRelation: "recipes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "pos_map_versions_stock_item_id_fkey"
      columns: ["stock_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "pos_map_versions_subject_id_fkey"
      columns: ["subject_id"]
isOneToOne: false
      referencedRelation: "pos_map_subjects"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "pos_map_versions_superseded_change_id_fkey"
      columns: ["superseded_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "pos_map_versions_unit_code_fkey"
      columns: ["unit_code"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    }
                  ]
                },"pos_order_lines": {
                  Row: {
                    "item_id": string,"item_name": string | null,"line_id": string,"line_total": number,"options": NonNullable<Json>,"order_id": string,"price_per_kg": number | null,"quantity": number,"size_name": string | null,"unit_price": number | null,"weighted_qty": number | null,"weighted_unit": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "item_id": string,"item_name"?: string | null,"line_id": string,"line_total": number,"options"?: NonNullable<Json>,"order_id": string,"price_per_kg"?: number | null,"quantity": number,"size_name"?: string | null,"unit_price"?: number | null,"weighted_qty"?: number | null,"weighted_unit"?: string | null
                  }
                  Update: {
                    "item_id"?: string,"item_name"?: string | null,"line_id"?: string,"line_total"?: number,"options"?: NonNullable<Json>,"order_id"?: string,"price_per_kg"?: number | null,"quantity"?: number,"size_name"?: string | null,"unit_price"?: number | null,"weighted_qty"?: number | null,"weighted_unit"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "pos_order_lines_order_id_fkey"
      columns: ["order_id"]
isOneToOne: false
      referencedRelation: "pos_orders"
      referencedColumns: ["id"]
    }
                  ]
                },"pos_order_snapshots": {
                  Row: {
                    "captured_at": string,"content_hash": string,"delivery_fee": number,"discount": number,"financial_revision": number | null,"id": number,"last_financial_operation_key": string | null,"lines": NonNullable<Json>,"order_id": string,"order_number": number | null,"order_type": string | null,"ordered_at": string,"origin": string,"payment_type": string | null,"pos_update_time": string,"service_tax": number,"shift_id": string,"source_run_id": number | null,"status": string,"subtotal": number,"tax": number,"total": number,"version": number
                  }
                  ComputedFields: never
                  Insert: {
                    "captured_at"?: string,"content_hash": string,"delivery_fee": number,"discount": number,"financial_revision"?: number | null,"id"?: never,"last_financial_operation_key"?: string | null,"lines": NonNullable<Json>,"order_id": string,"order_number"?: number | null,"order_type"?: string | null,"ordered_at": string,"origin": string,"payment_type"?: string | null,"pos_update_time": string,"service_tax": number,"shift_id": string,"source_run_id"?: number | null,"status": string,"subtotal": number,"tax": number,"total": number,"version": number
                  }
                  Update: {
                    "captured_at"?: string,"content_hash"?: string,"delivery_fee"?: number,"discount"?: number,"financial_revision"?: number | null,"id"?: never,"last_financial_operation_key"?: string | null,"lines"?: NonNullable<Json>,"order_id"?: string,"order_number"?: number | null,"order_type"?: string | null,"ordered_at"?: string,"origin"?: string,"payment_type"?: string | null,"pos_update_time"?: string,"service_tax"?: number,"shift_id"?: string,"source_run_id"?: number | null,"status"?: string,"subtotal"?: number,"tax"?: number,"total"?: number,"version"?: number
                  }
                  Relationships: [
                    
                  ]
                },"pos_orders": {
                  Row: {
                    "content_hash": string,"delivery_fee": number,"discount": number,"financial_revision": number | null,"first_synced_at": string,"id": string,"last_financial_operation_key": string | null,"last_synced_at": string,"missing_from_pos": boolean,"order_number": number | null,"order_type": string | null,"ordered_at": string,"payment_type": string | null,"pos_update_time": string,"service_tax": number,"shift_id": string,"status": string,"subtotal": number,"tax": number,"total": number,"version": number
                  }
                  ComputedFields: never
                  Insert: {
                    "content_hash": string,"delivery_fee": number,"discount": number,"financial_revision"?: number | null,"first_synced_at"?: string,"id": string,"last_financial_operation_key"?: string | null,"last_synced_at"?: string,"missing_from_pos"?: boolean,"order_number"?: number | null,"order_type"?: string | null,"ordered_at": string,"payment_type"?: string | null,"pos_update_time": string,"service_tax": number,"shift_id": string,"status": string,"subtotal": number,"tax": number,"total": number,"version"?: number
                  }
                  Update: {
                    "content_hash"?: string,"delivery_fee"?: number,"discount"?: number,"financial_revision"?: number | null,"first_synced_at"?: string,"id"?: string,"last_financial_operation_key"?: string | null,"last_synced_at"?: string,"missing_from_pos"?: boolean,"order_number"?: number | null,"order_type"?: string | null,"ordered_at"?: string,"payment_type"?: string | null,"pos_update_time"?: string,"service_tax"?: number,"shift_id"?: string,"status"?: string,"subtotal"?: number,"tax"?: number,"total"?: number,"version"?: number
                  }
                  Relationships: [
                    
                  ]
                },"pos_refund_revisions": {
                  Row: {
                    "amount": number,"captured_at": string,"id": number,"occurred_at": string,"order_id": string | null,"origin": string,"present": boolean,"shift_id": string,"source_run_id": number | null,"tx_id": string,"tx_type": number
                  }
                  ComputedFields: never
                  Insert: {
                    "amount": number,"captured_at"?: string,"id"?: never,"occurred_at": string,"order_id"?: string | null,"origin": string,"present": boolean,"shift_id": string,"source_run_id"?: number | null,"tx_id": string,"tx_type": number
                  }
                  Update: {
                    "amount"?: number,"captured_at"?: string,"id"?: never,"occurred_at"?: string,"order_id"?: string | null,"origin"?: string,"present"?: boolean,"shift_id"?: string,"source_run_id"?: number | null,"tx_id"?: string,"tx_type"?: number
                  }
                  Relationships: [
                    
                  ]
                },"pos_shift_transactions": {
                  Row: {
                    "amount": number,"occurred_at": string,"order_id": string | null,"shift_id": string,"tx_id": string,"tx_type": number
                  }
                  ComputedFields: never
                  Insert: {
                    "amount": number,"occurred_at": string,"order_id"?: string | null,"shift_id": string,"tx_id": string,"tx_type": number
                  }
                  Update: {
                    "amount"?: number,"occurred_at"?: string,"order_id"?: string | null,"shift_id"?: string,"tx_id"?: string,"tx_type"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "pos_shift_transactions_shift_id_fkey"
      columns: ["shift_id"]
isOneToOne: false
      referencedRelation: "pos_shift_summaries"
      referencedColumns: ["shift_id"]
    },{
      foreignKeyName: "pos_shift_transactions_shift_id_fkey"
      columns: ["shift_id"]
isOneToOne: false
      referencedRelation: "pos_shifts"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "pos_shift_transactions_shift_id_fkey"
      columns: ["shift_id"]
isOneToOne: false
      referencedRelation: "shift_count_coverage"
      referencedColumns: ["shift_id"]
    }
                  ]
                },"pos_shifts": {
                  Row: {
                    "close_recorded_at": string | null,"closed_at": string | null,"drawer_cash_net": number | null,"drawer_credit": number | null,"id": string,"is_active": boolean,"opened_at": string,"pos_update_time": string,"synced_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "close_recorded_at"?: string | null,"closed_at"?: string | null,"drawer_cash_net"?: number | null,"drawer_credit"?: number | null,"id": string,"is_active": boolean,"opened_at": string,"pos_update_time": string,"synced_at"?: string
                  }
                  Update: {
                    "close_recorded_at"?: string | null,"closed_at"?: string | null,"drawer_cash_net"?: number | null,"drawer_credit"?: number | null,"id"?: string,"is_active"?: boolean,"opened_at"?: string,"pos_update_time"?: string,"synced_at"?: string
                  }
                  Relationships: [
                    
                  ]
                },"pos_sync_clock": {
                  Row: {
                    "id": boolean,"pinned_at": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "id"?: boolean,"pinned_at"?: string | null
                  }
                  Update: {
                    "id"?: boolean,"pinned_at"?: string | null
                  }
                  Relationships: [
                    
                  ]
                },"pos_sync_complete_runs": {
                  Row: {
                    "based_on_run_id": number | null,"finished_at": string,"from_at": string,"history_start": string | null,"run_id": number,"started_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "based_on_run_id"?: number | null,"finished_at": string,"from_at": string,"history_start"?: string | null,"run_id": number,"started_at": string
                  }
                  Update: {
                    "based_on_run_id"?: number | null,"finished_at"?: string,"from_at"?: string,"history_start"?: string | null,"run_id"?: number,"started_at"?: string
                  }
                  Relationships: [
                    
                  ]
                },"pos_sync_coverage": {
                  Row: {
                    "finished_at": string,"legacy_direct": boolean,"orders_scope_applied": boolean,"presented_shift_ids": (string)[],"run_id": number,"scope_from": string | null,"scope_kind": string | null,"scope_shift_ids": (string)[],"started_at": string,"transactions_covered": boolean
                  }
                  ComputedFields: never
                  Insert: {
                    "finished_at": string,"legacy_direct"?: boolean,"orders_scope_applied": boolean,"presented_shift_ids": (string)[],"run_id": number,"scope_from"?: string | null,"scope_kind"?: string | null,"scope_shift_ids": (string)[],"started_at": string,"transactions_covered": boolean
                  }
                  Update: {
                    "finished_at"?: string,"legacy_direct"?: boolean,"orders_scope_applied"?: boolean,"presented_shift_ids"?: (string)[],"run_id"?: number,"scope_from"?: string | null,"scope_kind"?: string | null,"scope_shift_ids"?: (string)[],"started_at"?: string,"transactions_covered"?: boolean
                  }
                  Relationships: [
                    
                  ]
                },"pos_sync_run_orders": {
                  Row: {
                    "order_id": string,"run_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "order_id": string,"run_id": number
                  }
                  Update: {
                    "order_id"?: string,"run_id"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "pos_sync_run_orders_run_id_fkey"
      columns: ["run_id"]
isOneToOne: false
      referencedRelation: "pos_sync_runs"
      referencedColumns: ["id"]
    }
                  ]
                },"pos_sync_runs": {
                  Row: {
                    "client_start_id": string | null,"counts": Json | null,"error": string | null,"expected_from": string | null,"finished_at": string | null,"id": number,"lease_until": string | null,"mode": string,"presented_shift_ids": (string)[],"scan_end": string | null,"scope_applied": boolean,"scope_confirmed_missing": (string)[] | null,"scope_from": string | null,"scope_kind": string | null,"scope_missing_shifts": (string)[] | null,"scope_result": Json | null,"scope_shift_ids": (string)[],"started_at": string,"status": string
                  }
                  ComputedFields: never
                  Insert: {
                    "client_start_id"?: string | null,"counts"?: Json | null,"error"?: string | null,"expected_from"?: string | null,"finished_at"?: string | null,"id"?: never,"lease_until"?: string | null,"mode": string,"presented_shift_ids"?: (string)[],"scan_end"?: string | null,"scope_applied"?: boolean,"scope_confirmed_missing"?: (string)[] | null,"scope_from"?: string | null,"scope_kind"?: string | null,"scope_missing_shifts"?: (string)[] | null,"scope_result"?: Json | null,"scope_shift_ids"?: (string)[],"started_at"?: string,"status"?: string
                  }
                  Update: {
                    "client_start_id"?: string | null,"counts"?: Json | null,"error"?: string | null,"expected_from"?: string | null,"finished_at"?: string | null,"id"?: never,"lease_until"?: string | null,"mode"?: string,"presented_shift_ids"?: (string)[],"scan_end"?: string | null,"scope_applied"?: boolean,"scope_confirmed_missing"?: (string)[] | null,"scope_from"?: string | null,"scope_kind"?: string | null,"scope_missing_shifts"?: (string)[] | null,"scope_result"?: Json | null,"scope_shift_ids"?: (string)[],"started_at"?: string,"status"?: string
                  }
                  Relationships: [
                    
                  ]
                },"pos_sync_settled_shifts": {
                  Row: {
                    "deleted_in_pos": boolean,"run_id": number,"shift_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "deleted_in_pos": boolean,"run_id": number,"shift_id": string
                  }
                  Update: {
                    "deleted_in_pos"?: boolean,"run_id"?: number,"shift_id"?: string
                  }
                  Relationships: [
                    
                  ]
                },"provisional_deficits": {
                  Row: {
                    "item_id": string,"movement_id": number,"provisional_unit_cost": number,"qty_uncovered": number,"value_uncovered": number
                  }
                  ComputedFields: never
                  Insert: {
                    "item_id": string,"movement_id": number,"provisional_unit_cost": number,"qty_uncovered": number,"value_uncovered": number
                  }
                  Update: {
                    "item_id"?: string,"movement_id"?: number,"provisional_unit_cost"?: number,"qty_uncovered"?: number,"value_uncovered"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "provisional_deficits_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "provisional_deficits_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"purchase_lines": {
                  Row: {
                    "amount_paid": number,"base_quantity": number,"item_id": string,"line_no": number,"movement_id": number,"purchase_id": string,"quantity": number,"unit": string
                  }
                  ComputedFields: never
                  Insert: {
                    "amount_paid": number,"base_quantity": number,"item_id": string,"line_no": number,"movement_id": number,"purchase_id": string,"quantity": number,"unit": string
                  }
                  Update: {
                    "amount_paid"?: number,"base_quantity"?: number,"item_id"?: string,"line_no"?: number,"movement_id"?: number,"purchase_id"?: string,"quantity"?: number,"unit"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "purchase_lines_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "purchase_lines_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "purchase_lines_purchase_id_fkey"
      columns: ["purchase_id"]
isOneToOne: false
      referencedRelation: "purchases"
      referencedColumns: ["id"]
    }
                  ]
                },"purchases": {
                  Row: {
                    "batch_id": string,"created_at": string,"created_by": string | null,"id": string,"invoice_no": string | null,"note": string | null,"purchased_at": string,"request_id": string,"requested_at": string | null,"supplier": string | null,"total_paid": number
                  }
                  ComputedFields: never
                  Insert: {
                    "batch_id": string,"created_at"?: string,"created_by"?: string | null,"id"?: string,"invoice_no"?: string | null,"note"?: string | null,"purchased_at": string,"request_id": string,"requested_at"?: string | null,"supplier"?: string | null,"total_paid": number
                  }
                  Update: {
                    "batch_id"?: string,"created_at"?: string,"created_by"?: string | null,"id"?: string,"invoice_no"?: string | null,"note"?: string | null,"purchased_at"?: string,"request_id"?: string,"requested_at"?: string | null,"supplier"?: string | null,"total_paid"?: number
                  }
                  Relationships: [
                    
                  ]
                },"recipe_import_bindings": {
                  Row: {
                    "created_at": string,"id": string,"import_id": string,"is_block": boolean,"recipe_id": string | null,"source_name": string,"stock_item_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"id"?: string,"import_id": string,"is_block"?: boolean,"recipe_id"?: string | null,"source_name": string,"stock_item_id"?: string | null
                  }
                  Update: {
                    "created_at"?: string,"id"?: string,"import_id"?: string,"is_block"?: boolean,"recipe_id"?: string | null,"source_name"?: string,"stock_item_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "recipe_import_bindings_import_id_fkey"
      columns: ["import_id"]
isOneToOne: false
      referencedRelation: "recipe_imports"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recipe_import_bindings_recipe_id_fkey"
      columns: ["recipe_id"]
isOneToOne: false
      referencedRelation: "recipes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recipe_import_bindings_stock_item_id_fkey"
      columns: ["stock_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"recipe_imports": {
                  Row: {
                    "counts": NonNullable<Json>,"created_at": string,"created_change_id": number,"id": string,"request_id": string,"structural_hash": string,"summary": NonNullable<Json>
                  }
                  ComputedFields: never
                  Insert: {
                    "counts": NonNullable<Json>,"created_at"?: string,"created_change_id": number,"id"?: string,"request_id": string,"structural_hash": string,"summary": NonNullable<Json>
                  }
                  Update: {
                    "counts"?: NonNullable<Json>,"created_at"?: string,"created_change_id"?: number,"id"?: string,"request_id"?: string,"structural_hash"?: string,"summary"?: NonNullable<Json>
                  }
                  Relationships: [
                    {
      foreignKeyName: "recipe_imports_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: true
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"recipe_lines": {
                  Row: {
                    "child_recipe_id": string | null,"id": string,"line_no": number,"quantity": number,"stock_item_id": string | null,"unit": string,"version_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "child_recipe_id"?: string | null,"id"?: string,"line_no": number,"quantity": number,"stock_item_id"?: string | null,"unit": string,"version_id": string
                  }
                  Update: {
                    "child_recipe_id"?: string | null,"id"?: string,"line_no"?: number,"quantity"?: number,"stock_item_id"?: string | null,"unit"?: string,"version_id"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "recipe_lines_child_recipe_id_fkey"
      columns: ["child_recipe_id"]
isOneToOne: false
      referencedRelation: "recipes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recipe_lines_stock_item_id_fkey"
      columns: ["stock_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recipe_lines_unit_fkey"
      columns: ["unit"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "recipe_lines_version_id_fkey"
      columns: ["version_id"]
isOneToOne: false
      referencedRelation: "recipe_versions"
      referencedColumns: ["id"]
    }
                  ]
                },"recipe_versions": {
                  Row: {
                    "batch_qty": number | null,"batch_unit": string | null,"created_change_id": number,"effective_from": string,"effective_to": string | null,"id": string,"recipe_id": string,"superseded_change_id": number | null,"valid_during": unknown
                  }
                  ComputedFields: never
                  Insert: {
                    "batch_qty"?: number | null,"batch_unit"?: string | null,"created_change_id": number,"effective_from": string,"effective_to"?: string | null,"id"?: string,"recipe_id": string,"superseded_change_id"?: number | null,"valid_during"?: never
                  }
                  Update: {
                    "batch_qty"?: number | null,"batch_unit"?: string | null,"created_change_id"?: number,"effective_from"?: string,"effective_to"?: string | null,"id"?: string,"recipe_id"?: string,"superseded_change_id"?: number | null,"valid_during"?: never
                  }
                  Relationships: [
                    {
      foreignKeyName: "recipe_versions_batch_unit_fkey"
      columns: ["batch_unit"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "recipe_versions_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recipe_versions_recipe_id_fkey"
      columns: ["recipe_id"]
isOneToOne: false
      referencedRelation: "recipes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recipe_versions_superseded_change_id_fkey"
      columns: ["superseded_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"recipes": {
                  Row: {
                    "active": boolean,"created_change_id": number,"id": string,"kind": string,"name": string
                  }
                  ComputedFields: never
                  Insert: {
                    "active"?: boolean,"created_change_id": number,"id"?: string,"kind": string,"name": string
                  }
                  Update: {
                    "active"?: boolean,"created_change_id"?: number,"id"?: string,"kind"?: string,"name"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "recipes_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    }
                  ]
                },"recognized_class_amounts": {
                  Row: {
                    "amount": number,"bucket": string,"id": number,"item_id": string,"last_run_id": number | null,"report_class": string | null,"source_id": string,"source_kind": string,"updated_at": string,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "amount"?: number,"bucket": string,"id"?: never,"item_id": string,"last_run_id"?: number | null,"report_class"?: string | null,"source_id": string,"source_kind": string,"updated_at"?: string,"waste_reason"?: string | null
                  }
                  Update: {
                    "amount"?: number,"bucket"?: string,"id"?: never,"item_id"?: string,"last_run_id"?: number | null,"report_class"?: string | null,"source_id"?: string,"source_kind"?: string,"updated_at"?: string,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "recognized_class_amounts_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "recognized_class_amounts_last_run_id_fkey"
      columns: ["last_run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    }
                  ]
                },"recognized_contribution": {
                  Row: {
                    "amount": number,"bucket": string,"item_id": string,"quantity": number,"source_id": string,"source_kind": string
                  }
                  ComputedFields: never
                  Insert: {
                    "amount": number,"bucket": string,"item_id": string,"quantity"?: number,"source_id": string,"source_kind": string
                  }
                  Update: {
                    "amount"?: number,"bucket"?: string,"item_id"?: string,"quantity"?: number,"source_id"?: string,"source_kind"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "recognized_contribution_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"replay_checkpoint_anchors": {
                  Row: {
                    "checkpoint_id": number,"count_id": string,"line_no": number
                  }
                  ComputedFields: never
                  Insert: {
                    "checkpoint_id": number,"count_id": string,"line_no": number
                  }
                  Update: {
                    "checkpoint_id"?: number,"count_id"?: string,"line_no"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "replay_checkpoint_anchors_checkpoint_id_fkey"
      columns: ["checkpoint_id"]
isOneToOne: false
      referencedRelation: "replay_checkpoints"
      referencedColumns: ["id"]
    }
                  ]
                },"replay_checkpoint_deficits": {
                  Row: {
                    "checkpoint_id": number,"event_position": number,"item_id": string,"movement_id": number,"occurred_at": string,"ord_class": number,"piece_position": number,"provisional_unit_cost": number,"qty_uncovered": number,"value_uncovered": number
                  }
                  ComputedFields: never
                  Insert: {
                    "checkpoint_id": number,"event_position": number,"item_id": string,"movement_id": number,"occurred_at": string,"ord_class": number,"piece_position": number,"provisional_unit_cost": number,"qty_uncovered": number,"value_uncovered": number
                  }
                  Update: {
                    "checkpoint_id"?: number,"event_position"?: number,"item_id"?: string,"movement_id"?: number,"occurred_at"?: string,"ord_class"?: number,"piece_position"?: number,"provisional_unit_cost"?: number,"qty_uncovered"?: number,"value_uncovered"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "replay_checkpoint_deficits_checkpoint_id_fkey"
      columns: ["checkpoint_id"]
isOneToOne: false
      referencedRelation: "replay_checkpoints"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "replay_checkpoint_deficits_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"replay_checkpoint_invalidations": {
                  Row: {
                    "checkpoint_id": number,"invalidated_at": string,"reason": string
                  }
                  ComputedFields: never
                  Insert: {
                    "checkpoint_id": number,"invalidated_at"?: string,"reason": string
                  }
                  Update: {
                    "checkpoint_id"?: number,"invalidated_at"?: string,"reason"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "replay_checkpoint_invalidations_checkpoint_id_fkey"
      columns: ["checkpoint_id"]
isOneToOne: true
      referencedRelation: "replay_checkpoints"
      referencedColumns: ["id"]
    }
                  ]
                },"replay_checkpoints": {
                  Row: {
                    "anchor_count": number,"avg_cost": number,"cost_known": boolean,"cut_occurred_at": string,"digest": string,"has_uncovered_deficit": boolean,"id": number,"item_id": string,"max_movement_id": number,"on_hand_qty": number,"on_hand_value": number,"published_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "anchor_count": number,"avg_cost": number,"cost_known": boolean,"cut_occurred_at": string,"digest": string,"has_uncovered_deficit": boolean,"id"?: never,"item_id": string,"max_movement_id": number,"on_hand_qty": number,"on_hand_value": number,"published_at"?: string
                  }
                  Update: {
                    "anchor_count"?: number,"avg_cost"?: number,"cost_known"?: boolean,"cut_occurred_at"?: string,"digest"?: string,"has_uncovered_deficit"?: boolean,"id"?: never,"item_id"?: string,"max_movement_id"?: number,"on_hand_qty"?: number,"on_hand_value"?: number,"published_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "replay_checkpoints_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "replay_checkpoints_max_movement_id_fkey"
      columns: ["max_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"replay_read_probe": {
                  Row: {
                    "balance_buffers": number,"balance_plan": string,"captured_at": string,"component_plan": string,"deficit_buffers": number,"deficit_index": boolean,"deficit_plan": string,"deficit_rows": number,"id": number,"id_arm_index": boolean,"id_arm_plan": string,"id_arm_rows": number,"is_confirming": boolean,"override_mode": string,"prefix_rows": number,"processed_pieces": NonNullable<Json>,"replace_plan": string,"replay_ms": number,"resume_detail": NonNullable<Json>,"selected_cuts": NonNullable<Json>,"time_arm_index": boolean,"time_arm_plan": string,"time_arm_rows": number
                  }
                  ComputedFields: never
                  Insert: {
                    "balance_buffers"?: number,"balance_plan"?: string,"captured_at"?: string,"component_plan"?: string,"deficit_buffers"?: number,"deficit_index": boolean,"deficit_plan": string,"deficit_rows": number,"id"?: never,"id_arm_index": boolean,"id_arm_plan": string,"id_arm_rows": number,"is_confirming"?: boolean,"override_mode"?: string,"prefix_rows"?: number,"processed_pieces"?: NonNullable<Json>,"replace_plan"?: string,"replay_ms"?: number,"resume_detail"?: NonNullable<Json>,"selected_cuts"?: NonNullable<Json>,"time_arm_index": boolean,"time_arm_plan": string,"time_arm_rows": number
                  }
                  Update: {
                    "balance_buffers"?: number,"balance_plan"?: string,"captured_at"?: string,"component_plan"?: string,"deficit_buffers"?: number,"deficit_index"?: boolean,"deficit_plan"?: string,"deficit_rows"?: number,"id"?: never,"id_arm_index"?: boolean,"id_arm_plan"?: string,"id_arm_rows"?: number,"is_confirming"?: boolean,"override_mode"?: string,"prefix_rows"?: number,"processed_pieces"?: NonNullable<Json>,"replace_plan"?: string,"replay_ms"?: number,"resume_detail"?: NonNullable<Json>,"selected_cuts"?: NonNullable<Json>,"time_arm_index"?: boolean,"time_arm_plan"?: string,"time_arm_rows"?: number
                  }
                  Relationships: [
                    
                  ]
                },"reversal_settlement_splits": {
                  Row: {
                    "amount": number,"bucket": string,"created_at": string,"line_no": number,"quantity": number,"report_class": string | null,"reversal_movement_id": number,"settlement_event_id": number | null,"settlement_id": number | null,"split_kind": string,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "amount": number,"bucket": string,"created_at"?: string,"line_no": number,"quantity": number,"report_class"?: string | null,"reversal_movement_id": number,"settlement_event_id"?: number | null,"settlement_id"?: number | null,"split_kind": string,"waste_reason"?: string | null
                  }
                  Update: {
                    "amount"?: number,"bucket"?: string,"created_at"?: string,"line_no"?: number,"quantity"?: number,"report_class"?: string | null,"reversal_movement_id"?: number,"settlement_event_id"?: number | null,"settlement_id"?: number | null,"split_kind"?: string,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "reversal_settlement_splits_reversal_movement_id_fkey"
      columns: ["reversal_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "reversal_settlement_splits_settlement_event_id_fkey"
      columns: ["settlement_event_id"]
isOneToOne: false
      referencedRelation: "deficit_settlement_events"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "reversal_settlement_splits_settlement_id_fkey"
      columns: ["settlement_id"]
isOneToOne: false
      referencedRelation: "deficit_settlements"
      referencedColumns: ["id"]
    }
                  ]
                },"sales_revision_facts": {
                  Row: {
                    "captured_at": string,"id": number,"net_sales_difference": number,"order_id": string | null,"recorded_at": string,"shift_id": string,"source_at": string,"source_kind": string,"source_revision_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "captured_at": string,"id"?: never,"net_sales_difference": number,"order_id"?: string | null,"recorded_at"?: string,"shift_id": string,"source_at": string,"source_kind": string,"source_revision_id": number
                  }
                  Update: {
                    "captured_at"?: string,"id"?: never,"net_sales_difference"?: number,"order_id"?: string | null,"recorded_at"?: string,"shift_id"?: string,"source_at"?: string,"source_kind"?: string,"source_revision_id"?: number
                  }
                  Relationships: [
                    
                  ]
                },"shift_report_flags": {
                  Row: {
                    "profit_delta": number,"revised_at": string,"shift_id": string,"sort_transfer_delta": number
                  }
                  ComputedFields: never
                  Insert: {
                    "profit_delta": number,"revised_at": string,"shift_id": string,"sort_transfer_delta": number
                  }
                  Update: {
                    "profit_delta"?: number,"revised_at"?: string,"shift_id"?: string,"sort_transfer_delta"?: number
                  }
                  Relationships: [
                    
                  ]
                },"sort_batch_lines": {
                  Row: {
                    "batch_id": string,"line_no": number,"quantity": number,"size_item_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "batch_id": string,"line_no": number,"quantity": number,"size_item_id": string
                  }
                  Update: {
                    "batch_id"?: string,"line_no"?: number,"quantity"?: number,"size_item_id"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "sort_batch_lines_batch_id_fkey"
      columns: ["batch_id"]
isOneToOne: false
      referencedRelation: "sort_batches"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "sort_batch_lines_batch_id_fkey"
      columns: ["batch_id"]
isOneToOne: false
      referencedRelation: "sort_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "sort_batch_lines_size_item_id_fkey"
      columns: ["size_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"sort_batches": {
                  Row: {
                    "created_at": string,"created_by": string | null,"id": string,"mixed_item_id": string,"note": string | null,"occurred_at": string,"qty_taken": number,"request_id": string,"requested_at": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"created_by"?: string | null,"id": string,"mixed_item_id": string,"note"?: string | null,"occurred_at": string,"qty_taken": number,"request_id": string,"requested_at"?: string | null
                  }
                  Update: {
                    "created_at"?: string,"created_by"?: string | null,"id"?: string,"mixed_item_id"?: string,"note"?: string | null,"occurred_at"?: string,"qty_taken"?: number,"request_id"?: string,"requested_at"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "sort_batches_mixed_item_id_fkey"
      columns: ["mixed_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"sort_group_items": {
                  Row: {
                    "batch_id": string,"item_id": string,"occurred_at": string
                  }
                  ComputedFields: never
                  Insert: {
                    "batch_id": string,"item_id": string,"occurred_at": string
                  }
                  Update: {
                    "batch_id"?: string,"item_id"?: string,"occurred_at"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "sort_group_items_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"source_classification_intervals": {
                  Row: {
                    "bucket": string,"effective_from_at": string,"effective_from_pos": number,"effective_to_at": string | null,"effective_to_pos": number | null,"ended_movement_id": number | null,"id": number,"item_id": string,"operation_id": number | null,"report_class": string | null,"source_id": string,"source_kind": string,"waste_reason": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "bucket": string,"effective_from_at": string,"effective_from_pos"?: number,"effective_to_at"?: string | null,"effective_to_pos"?: number | null,"ended_movement_id"?: number | null,"id"?: never,"item_id": string,"operation_id"?: number | null,"report_class"?: string | null,"source_id": string,"source_kind": string,"waste_reason"?: string | null
                  }
                  Update: {
                    "bucket"?: string,"effective_from_at"?: string,"effective_from_pos"?: number,"effective_to_at"?: string | null,"effective_to_pos"?: number | null,"ended_movement_id"?: number | null,"id"?: never,"item_id"?: string,"operation_id"?: number | null,"report_class"?: string | null,"source_id"?: string,"source_kind"?: string,"waste_reason"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "source_classification_intervals_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "source_classification_intervals_operation_id_fkey"
      columns: ["operation_id"]
isOneToOne: false
      referencedRelation: "dependent_operation_heads"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_anchors": {
                  Row: {
                    "actual_qty": number,"base_unit": string,"count_id": string,"counted_at": string,"economic": boolean,"item_id": string,"line_no": number,"shift_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "actual_qty": number,"base_unit": string,"count_id": string,"counted_at": string,"economic"?: boolean,"item_id": string,"line_no": number,"shift_id"?: string | null
                  }
                  Update: {
                    "actual_qty"?: number,"base_unit"?: string,"count_id"?: string,"counted_at"?: string,"economic"?: boolean,"item_id"?: string,"line_no"?: number,"shift_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "stock_count_anchors_count_id_line_no_fkey"
      columns: ["count_id","line_no"]
isOneToOne: true
      referencedRelation: "stock_count_line_current"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_anchors_count_id_line_no_fkey"
      columns: ["count_id","line_no"]
isOneToOne: true
      referencedRelation: "stock_count_lines"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_anchors_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_derivations": {
                  Row: {
                    "cause_batch_id": string,"count_id": string,"created_at": string,"expected_qty": number,"id": number,"line_no": number,"predecessor_id": number | null,"required_qty": number,"required_value": number
                  }
                  ComputedFields: never
                  Insert: {
                    "cause_batch_id": string,"count_id": string,"created_at"?: string,"expected_qty": number,"id"?: never,"line_no": number,"predecessor_id"?: number | null,"required_qty": number,"required_value": number
                  }
                  Update: {
                    "cause_batch_id"?: string,"count_id"?: string,"created_at"?: string,"expected_qty"?: number,"id"?: never,"line_no"?: number,"predecessor_id"?: number | null,"required_qty"?: number,"required_value"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "stock_count_derivations_count_id_line_no_fkey"
      columns: ["count_id","line_no"]
isOneToOne: false
      referencedRelation: "stock_count_line_current"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_derivations_count_id_line_no_fkey"
      columns: ["count_id","line_no"]
isOneToOne: false
      referencedRelation: "stock_count_lines"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_derivations_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: false
      referencedRelation: "stock_count_derivations"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_lines": {
                  Row: {
                    "count_id": string,"counted_qty": number,"delta_qty": number,"delta_value": number,"expected_base_unit": string,"expected_qty": number,"item_id": string,"line_no": number,"movement_id": number | null
                  }
                  ComputedFields: never
                  Insert: {
                    "count_id": string,"counted_qty": number,"delta_qty": number,"delta_value": number,"expected_base_unit": string,"expected_qty": number,"item_id": string,"line_no": number,"movement_id"?: number | null
                  }
                  Update: {
                    "count_id"?: string,"counted_qty"?: number,"delta_qty"?: number,"delta_value"?: number,"expected_base_unit"?: string,"expected_qty"?: number,"item_id"?: string,"line_no"?: number,"movement_id"?: number | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "stock_count_lines_count_id_fkey"
      columns: ["count_id"]
isOneToOne: false
      referencedRelation: "stock_count_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_count_lines_count_id_fkey"
      columns: ["count_id"]
isOneToOne: false
      referencedRelation: "stock_counts"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_count_lines_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_count_lines_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_postings": {
                  Row: {
                    "count_id": string,"created_at": string,"line_no": number,"movement_id": number,"posting_role": string
                  }
                  ComputedFields: never
                  Insert: {
                    "count_id": string,"created_at"?: string,"line_no": number,"movement_id": number,"posting_role": string
                  }
                  Update: {
                    "count_id"?: string,"created_at"?: string,"line_no"?: number,"movement_id"?: number,"posting_role"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "stock_count_postings_count_id_line_no_fkey"
      columns: ["count_id","line_no"]
isOneToOne: false
      referencedRelation: "stock_count_line_current"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_postings_count_id_line_no_fkey"
      columns: ["count_id","line_no"]
isOneToOne: false
      referencedRelation: "stock_count_lines"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_postings_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_requests": {
                  Row: {
                    "counted_at_ledger": string | null,"created_by": string | null,"payload": NonNullable<Json>,"prepared_at": string,"request_id": string
                  }
                  ComputedFields: never
                  Insert: {
                    "counted_at_ledger"?: string | null,"created_by"?: string | null,"payload": NonNullable<Json>,"prepared_at": string,"request_id": string
                  }
                  Update: {
                    "counted_at_ledger"?: string | null,"created_by"?: string | null,"payload"?: NonNullable<Json>,"prepared_at"?: string,"request_id"?: string
                  }
                  Relationships: [
                    
                  ]
                },"stock_counts": {
                  Row: {
                    "counted_at": string,"created_at": string,"created_by": string | null,"frequency": string,"id": string,"note": string | null,"request_id": string,"requested_at": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "counted_at": string,"created_at"?: string,"created_by"?: string | null,"frequency": string,"id": string,"note"?: string | null,"request_id": string,"requested_at"?: string | null
                  }
                  Update: {
                    "counted_at"?: string,"created_at"?: string,"created_by"?: string | null,"frequency"?: string,"id"?: string,"note"?: string | null,"request_id"?: string,"requested_at"?: string | null
                  }
                  Relationships: [
                    
                  ]
                },"stock_items": {
                  Row: {
                    "active": boolean,"base_unit": string,"count_frequency": string,"created_at": string,"id": string,"kind": string,"loss_pct": number,"name": string,"parent_item_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "active"?: boolean,"base_unit": string,"count_frequency": string,"created_at"?: string,"id"?: string,"kind": string,"loss_pct"?: number,"name": string,"parent_item_id"?: string | null
                  }
                  Update: {
                    "active"?: boolean,"base_unit"?: string,"count_frequency"?: string,"created_at"?: string,"id"?: string,"kind"?: string,"loss_pct"?: number,"name"?: string,"parent_item_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "stock_items_base_unit_fkey"
      columns: ["base_unit"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "stock_items_parent_item_id_fkey"
      columns: ["parent_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_movements": {
                  Row: {
                    "accounting_run_id": number | null,"adjusts_movement_id": number | null,"batch_id": string,"closed_bucket": string | null,"closed_cause_id": string | null,"closed_economic_kind": string | null,"cover_deficit_movement_id": number | null,"cover_inflow_movement_id": number | null,"created_at": string,"created_by": string | null,"dependent_booking": boolean,"dependent_mode": string | null,"dependent_operation_id": number | null,"dependent_role": string | null,"engine_valued": boolean | null,"event_position": number | null,"id": number,"is_provisional": boolean,"item_id": string,"movement_type": Database["app"]['Enums']["movement_type"],"note": string | null,"occurred_at": string,"piece_position": number | null,"posting_bucket": string | null,"posting_report_class": string | null,"posting_waste_reason": string | null,"quantity": number,"reverses_movement_id": number | null,"settlement_event_id": number | null,"settlement_locus": string | null,"shift_id": string | null,"source_id": string | null,"source_type": string | null,"total_cost": number,"unit_cost": number
                  }
                  ComputedFields: never
                  Insert: {
                    "accounting_run_id"?: number | null,"adjusts_movement_id"?: number | null,"batch_id": string,"closed_bucket"?: string | null,"closed_cause_id"?: string | null,"closed_economic_kind"?: string | null,"cover_deficit_movement_id"?: number | null,"cover_inflow_movement_id"?: number | null,"created_at"?: string,"created_by"?: string | null,"dependent_booking"?: boolean,"dependent_mode"?: string | null,"dependent_operation_id"?: number | null,"dependent_role"?: string | null,"engine_valued"?: boolean | null,"event_position"?: number | null,"id"?: never,"is_provisional"?: boolean,"item_id": string,"movement_type": Database["app"]['Enums']["movement_type"],"note"?: string | null,"occurred_at": string,"piece_position"?: number | null,"posting_bucket"?: string | null,"posting_report_class"?: string | null,"posting_waste_reason"?: string | null,"quantity": number,"reverses_movement_id"?: number | null,"settlement_event_id"?: number | null,"settlement_locus"?: string | null,"shift_id"?: string | null,"source_id"?: string | null,"source_type"?: string | null,"total_cost": number,"unit_cost": number
                  }
                  Update: {
                    "accounting_run_id"?: number | null,"adjusts_movement_id"?: number | null,"batch_id"?: string,"closed_bucket"?: string | null,"closed_cause_id"?: string | null,"closed_economic_kind"?: string | null,"cover_deficit_movement_id"?: number | null,"cover_inflow_movement_id"?: number | null,"created_at"?: string,"created_by"?: string | null,"dependent_booking"?: boolean,"dependent_mode"?: string | null,"dependent_operation_id"?: number | null,"dependent_role"?: string | null,"engine_valued"?: boolean | null,"event_position"?: number | null,"id"?: never,"is_provisional"?: boolean,"item_id"?: string,"movement_type"?: Database["app"]['Enums']["movement_type"],"note"?: string | null,"occurred_at"?: string,"piece_position"?: number | null,"posting_bucket"?: string | null,"posting_report_class"?: string | null,"posting_waste_reason"?: string | null,"quantity"?: number,"reverses_movement_id"?: number | null,"settlement_event_id"?: number | null,"settlement_locus"?: string | null,"shift_id"?: string | null,"source_id"?: string | null,"source_type"?: string | null,"total_cost"?: number,"unit_cost"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "stock_movements_accounting_run_id_fkey"
      columns: ["accounting_run_id"]
isOneToOne: false
      referencedRelation: "accounting_runs"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_adjusts_movement_id_fkey"
      columns: ["adjusts_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_cover_deficit_movement_id_fkey"
      columns: ["cover_deficit_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_cover_inflow_movement_id_fkey"
      columns: ["cover_inflow_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_dependent_operation_id_fkey"
      columns: ["dependent_operation_id"]
isOneToOne: false
      referencedRelation: "dependent_operation_heads"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_reverses_movement_id_fkey"
      columns: ["reverses_movement_id"]
isOneToOne: false
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_movements_settlement_event_id_fkey"
      columns: ["settlement_event_id"]
isOneToOne: false
      referencedRelation: "deficit_settlement_events"
      referencedColumns: ["id"]
    }
                  ]
                },"unit_aliases": {
                  Row: {
                    "alias": string,"created_change_id": number,"unit_code": string
                  }
                  ComputedFields: never
                  Insert: {
                    "alias": string,"created_change_id": number,"unit_code": string
                  }
                  Update: {
                    "alias"?: string,"created_change_id"?: number,"unit_code"?: string
                  }
                  Relationships: [
                    {
      foreignKeyName: "unit_aliases_created_change_id_fkey"
      columns: ["created_change_id"]
isOneToOne: false
      referencedRelation: "costing_changes"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "unit_aliases_unit_code_fkey"
      columns: ["unit_code"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    }
                  ]
                },"units": {
                  Row: {
                    "code": string,"dimension": string,"label_ar": string,"metric_scale": number | null
                  }
                  ComputedFields: never
                  Insert: {
                    "code": string,"dimension": string,"label_ar": string,"metric_scale"?: number | null
                  }
                  Update: {
                    "code"?: string,"dimension"?: string,"label_ar"?: string,"metric_scale"?: number | null
                  }
                  Relationships: [
                    
                  ]
                },"waste_documents": {
                  Row: {
                    "actor": string,"batch_id": string | null,"created_at": string,"event_position": number,"explanation": string | null,"id": number,"is_void": boolean,"occurred_at": string,"predecessor_id": number | null,"reason_code": string,"replaced_values": Json | null,"request_id": string,"retire_batch_id": string | null,"shift_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                    "actor": string,"batch_id"?: string | null,"created_at"?: string,"event_position": number,"explanation"?: string | null,"id"?: never,"is_void"?: boolean,"occurred_at": string,"predecessor_id"?: number | null,"reason_code": string,"replaced_values"?: Json | null,"request_id": string,"retire_batch_id"?: string | null,"shift_id"?: string | null
                  }
                  Update: {
                    "actor"?: string,"batch_id"?: string | null,"created_at"?: string,"event_position"?: number,"explanation"?: string | null,"id"?: never,"is_void"?: boolean,"occurred_at"?: string,"predecessor_id"?: number | null,"reason_code"?: string,"replaced_values"?: Json | null,"request_id"?: string,"retire_batch_id"?: string | null,"shift_id"?: string | null
                  }
                  Relationships: [
                    {
      foreignKeyName: "waste_documents_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: true
      referencedRelation: "waste_documents"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_documents_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: true
      referencedRelation: "waste_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_documents_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: true
      referencedRelation: "waste_history"
      referencedColumns: ["successor_id"]
    }
                  ]
                },"waste_line_movements": {
                  Row: {
                    "document_id": number,"line_id": number,"movement_id": number
                  }
                  ComputedFields: never
                  Insert: {
                    "document_id": number,"line_id": number,"movement_id": number
                  }
                  Update: {
                    "document_id"?: number,"line_id"?: number,"movement_id"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "waste_line_movements_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_documents"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_line_movements_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_line_movements_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_history"
      referencedColumns: ["successor_id"]
    },{
      foreignKeyName: "waste_line_movements_line_id_fkey"
      columns: ["line_id"]
isOneToOne: false
      referencedRelation: "waste_lines"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_line_movements_movement_id_fkey"
      columns: ["movement_id"]
isOneToOne: true
      referencedRelation: "stock_movements"
      referencedColumns: ["id"]
    }
                  ]
                },"waste_lines": {
                  Row: {
                    "base_quantity": number,"base_unit": string,"conversion_version_id": string | null,"document_id": number,"factor": number,"factor_source": string,"id": number,"input_quantity": number,"input_unit": string,"item_id": string,"line_no": number
                  }
                  ComputedFields: never
                  Insert: {
                    "base_quantity": number,"base_unit": string,"conversion_version_id"?: string | null,"document_id": number,"factor": number,"factor_source": string,"id"?: never,"input_quantity": number,"input_unit": string,"item_id": string,"line_no": number
                  }
                  Update: {
                    "base_quantity"?: number,"base_unit"?: string,"conversion_version_id"?: string | null,"document_id"?: number,"factor"?: number,"factor_source"?: string,"id"?: never,"input_quantity"?: number,"input_unit"?: string,"item_id"?: string,"line_no"?: number
                  }
                  Relationships: [
                    {
      foreignKeyName: "waste_lines_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_documents"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_lines_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_lines_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_history"
      referencedColumns: ["successor_id"]
    },{
      foreignKeyName: "waste_lines_input_unit_fkey"
      columns: ["input_unit"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "waste_lines_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"waste_requests": {
                  Row: {
                    "created_at": string,"document_id": number,"payload_hash": string,"request_id": string,"result": NonNullable<Json>
                  }
                  ComputedFields: never
                  Insert: {
                    "created_at"?: string,"document_id": number,"payload_hash": string,"request_id": string,"result": NonNullable<Json>
                  }
                  Update: {
                    "created_at"?: string,"document_id"?: number,"payload_hash"?: string,"request_id"?: string,"result"?: NonNullable<Json>
                  }
                  Relationships: [
                    {
      foreignKeyName: "waste_requests_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_documents"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_requests_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_requests_document_id_fkey"
      columns: ["document_id"]
isOneToOne: false
      referencedRelation: "waste_history"
      referencedColumns: ["successor_id"]
    }
                  ]
                }
          }
          Views: {
            "accounting_revision_differences": {
                  Row: {
                    "captured_at": string | null,"cause_id": string | null,"cause_kind": string | null,"cause_sort": number | null,"cogs_difference": string | null,"count_difference": string | null,"cumulative_cogs_difference": string | null,"cumulative_count_difference": string | null,"cumulative_inventory_difference": string | null,"cumulative_net_sales_difference": string | null,"cumulative_profit_difference": string | null,"cumulative_waste_difference": string | null,"inventory_difference": string | null,"is_latest": boolean | null,"net_sales_difference": string | null,"profit_difference": string | null,"recorded_at": string | null,"shift_id": string | null,"source_at": string | null,"waste_difference": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"expense_lines": {
                  Row: {
                    "amount": number | null,"category_id": string | null,"category_kind": string | null,"category_name": string | null,"created_at": string | null,"driver_label": string | null,"expense_date": string | null,"hourly_rate": number | null,"hours": number | null,"id": string | null,"is_estimate": boolean | null,"note": string | null,"paid_on": string | null,"period_month": string | null,"void_id": string | null,"void_reason": string | null,"voided_at": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    {
      foreignKeyName: "expense_entries_category_id_fkey"
      columns: ["category_id"]
isOneToOne: false
      referencedRelation: "expense_categories"
      referencedColumns: ["id"]
    }
                  ]
                },"item_units_current": {
                  Row: {
                    "effective_from": string | null,"factor_text": string | null,"factor_to_base": number | null,"item_id": string | null,"label_ar": string | null,"source": string | null,"unit_code": string | null,"version_id": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"order_decision_queue": {
                  Row: {
                    "basis_items": Json | null,"basis_status": string | null,"current_class": string | null,"decided_at": string | null,"decided_class": string | null,"decided_order_total": string | null,"decided_refund_total": string | null,"decision": string | null,"decision_reason": string | null,"differences": Json | null,"episode": number | null,"event_id": number | null,"history": Json | null,"missing_from_pos": boolean | null,"needs_decision": boolean | null,"order_id": string | null,"order_number": number | null,"order_status": string | null,"order_total": string | null,"ordered_at": string | null,"owner_reviewed": boolean | null,"refund_total": string | null,"refunds": Json | null,"returned": Json | null,"review_reason": string | null,"source": string | null,"token": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"packaging_line_rows": {
                  Row: {
                    "capacity_kg": number | null,"id": string | null,"line_no": number | null,"quantity": number | null,"stock_item_id": string | null,"subject_id": string | null,"unit_code": string | null,"version_id": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    {
      foreignKeyName: "packaging_lines_stock_item_id_fkey"
      columns: ["stock_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "packaging_lines_unit_code_fkey"
      columns: ["unit_code"]
isOneToOne: false
      referencedRelation: "units"
      referencedColumns: ["code"]
    },{
      foreignKeyName: "packaging_lines_version_id_fkey"
      columns: ["version_id"]
isOneToOne: false
      referencedRelation: "packaging_versions"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "packaging_versions_subject_id_fkey"
      columns: ["subject_id"]
isOneToOne: false
      referencedRelation: "packaging_subjects"
      referencedColumns: ["id"]
    }
                  ]
                },"packaging_observed_order_types": {
                  Row: {
                    "last_ordered_at": string | null,"order_count": number | null,"order_type_key": Json | null,"order_type_key_text": string | null,"order_type_label": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"pos_observed_bases": {
                  Row: {
                    "item_name": string | null,"last_ordered_at": string | null,"latest_line_id": string | null,"latest_order_id": string | null,"map_status": string | null,"pos_item_id": string | null,"sale_count": number | null,"size_key": Json | null,"size_key_text": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"pos_observed_options": {
                  Row: {
                    "option_value": string | null,"pos_item_id": string | null,"seen_count": number | null,"size_key": Json | null,"size_key_text": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"pos_shift_summaries": {
                  Row: {
                    "closed_at": string | null,"drawer_difference": number | null,"drawer_total": number | null,"gross_sales": number | null,"is_active": boolean | null,"net_sales": number | null,"opened_at": string | null,"orders_canceled": number | null,"orders_complete": number | null,"orders_missing": number | null,"orders_open": number | null,"refunds": number | null,"shift_id": string | null,"unknown_tx": number | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"shift_count_coverage": {
                  Row: {
                    "anchor_count_id": string | null,"anchor_counted_at": string | null,"anchor_line_no": number | null,"count_frequency": string | null,"covered": boolean | null,"interval_end": string | null,"interval_owning_shift_id": string | null,"interval_start": string | null,"item_id": string | null,"known_since": string | null,"owning_shift_id": string | null,"shift_id": string | null,"sync_scope_covered": boolean | null
                  }
                  ComputedFields: never
                  Relationships: [
                    {
      foreignKeyName: "item_tracking_history_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_count_anchors_count_id_line_no_fkey"
      columns: ["anchor_count_id","anchor_line_no"]
isOneToOne: true
      referencedRelation: "stock_count_line_current"
      referencedColumns: ["count_id","line_no"]
    },{
      foreignKeyName: "stock_count_anchors_count_id_line_no_fkey"
      columns: ["anchor_count_id","anchor_line_no"]
isOneToOne: true
      referencedRelation: "stock_count_lines"
      referencedColumns: ["count_id","line_no"]
    }
                  ]
                },"sort_history": {
                  Row: {
                    "cost_per_kg": number | null,"created_at": string | null,"id": string | null,"loss_qty": number | null,"loss_value": number | null,"mixed_item_id": string | null,"mixed_item_name": string | null,"note": string | null,"occurred_at": string | null,"qty_taken": number | null,"sizes_qty": number | null
                  }
                  ComputedFields: never
                  Relationships: [
                    {
      foreignKeyName: "sort_batches_mixed_item_id_fkey"
      columns: ["mixed_item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_history": {
                  Row: {
                    "compensator_sum": number | null,"counted_at": string | null,"created_at": string | null,"frequency": string | null,"has_compensator": boolean | null,"has_surplus": boolean | null,"id": string | null,"item_count": number | null,"note": string | null,"revised_difference": number | null,"shortage_value": number | null,"surplus_value": number | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"stock_count_line_current": {
                  Row: {
                    "compensator_qty": number | null,"compensator_value": number | null,"count_id": string | null,"counted_at": string | null,"counted_qty": number | null,"has_compensator": boolean | null,"item_id": string | null,"latest_expected_qty": number | null,"latest_required_qty": number | null,"latest_required_value": number | null,"line_no": number | null,"original_delta_qty": number | null,"original_delta_value": number | null,"original_expected_qty": number | null,"revised_difference": number | null
                  }
                  ComputedFields: never
                  Relationships: [
                    {
      foreignKeyName: "stock_count_lines_count_id_fkey"
      columns: ["count_id"]
isOneToOne: false
      referencedRelation: "stock_count_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_count_lines_count_id_fkey"
      columns: ["count_id"]
isOneToOne: false
      referencedRelation: "stock_counts"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "stock_count_lines_item_id_fkey"
      columns: ["item_id"]
isOneToOne: false
      referencedRelation: "stock_items"
      referencedColumns: ["id"]
    }
                  ]
                },"stock_count_pending": {
                  Row: {
                    "counted_at": string | null,"created_by": string | null,"frequency": string | null,"item_count": number | null,"note": string | null,"payload": Json | null,"prepared_at": string | null,"request_id": string | null
                  }
                  ComputedFields: never
                  Insert: {
                           "counted_at"?: never,"created_by"?: string | null,"frequency"?: never,"item_count"?: never,"note"?: never,"payload"?: Json | null,"prepared_at"?: string | null,"request_id"?: string | null
                         }
                        Update: {
                           "counted_at"?: never,"created_by"?: string | null,"frequency"?: never,"item_count"?: never,"note"?: never,"payload"?: Json | null,"prepared_at"?: string | null,"request_id"?: string | null
                         }
                        Relationships: [
                    
                  ]
                },"unlinked_refunds": {
                  Row: {
                    "amount": string | null,"occurred_at": string | null,"shift_id": string | null,"tx_id": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    
                  ]
                },"waste_history": {
                  Row: {
                    "created_at": string | null,"explanation": string | null,"id": number | null,"is_current": boolean | null,"is_void": boolean | null,"kind": string | null,"lines": Json | null,"occurred_at": string | null,"predecessor_id": number | null,"reason_code": string | null,"request_id": string | null,"shift_id": string | null,"successor_id": number | null,"value": string | null
                  }
                  ComputedFields: never
                  Relationships: [
                    {
      foreignKeyName: "waste_documents_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: true
      referencedRelation: "waste_documents"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_documents_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: true
      referencedRelation: "waste_history"
      referencedColumns: ["id"]
    },{
      foreignKeyName: "waste_documents_predecessor_id_fkey"
      columns: ["predecessor_id"]
isOneToOne: true
      referencedRelation: "waste_history"
      referencedColumns: ["successor_id"]
    }
                  ]
                }
          }
          Functions: {
            "accounting_clock_now":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"accounting_next_work":
{ Args: Record<PropertyKey, never>; Returns: Json
                           },
"accounting_order_pending":
{ Args: { "p_order_id": string }; Returns: {
              "eff_generation": number,"has_new": boolean
            }[]
                           },
"accounting_pending_orders":
{ Args: { "p_limit": number }; Returns: {
              "eff_generation": number,"has_new": boolean,"order_id": string
            }[]
                           },
"accounting_processing_summary":
{ Args: Record<PropertyKey, never>; Returns: Json
                           },
"accounting_read_conversion_versions":
{ Args: { "p_value": Json }; Returns: Json
                           },
"accounting_read_loss_versions":
{ Args: { "p_value": Json }; Returns: Json
                           },
"accounting_read_uuid_list":
{ Args: { "p_value": Json }; Returns: Json
                           },
"accounting_run_assert":
{ Args: { "p_allowed_phases": (string)[],"p_require_historical"?: boolean }; Returns: string
                           },
"accounting_run_assert_locks":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"accounting_run_cancel":
{ Args: { "p_run_token": string }; Returns: undefined
                           },
"accounting_run_close":
{ Args: { "p_allowed_phases": (string)[],"p_run_token": string }; Returns: undefined
                           },
"accounting_run_enter":
{ Args: { "p_entry_point": string }; Returns: string
                           },
"accounting_run_exit":
{ Args: { "p_run_token": string }; Returns: undefined
                           },
"accounting_run_set_phase":
{ Args: { "p_next_phase": string,"p_run_token": string }; Returns: undefined
                           },
"accounting_scaling_ready":
{ Args: Record<PropertyKey, never>; Returns: boolean
                           },
"activate_inventory":
{ Args: { "p_explicit_zero_item_ids": (string)[],"p_manifest_hash": string,"p_request_id": string }; Returns: Json
                           },
"add_custom_unit":
{ Args: { "p_code": string,"p_label_ar": string,"p_request_id": string }; Returns: string
                           },
"add_expense_category":
{ Args: { "p_kind": string,"p_name": string }; Returns: string
                           },
"add_expense_entry":
{ Args: { "p_amount"?: number,"p_category_id": string,"p_driver_label"?: string,"p_expense_date"?: string,"p_hourly_rate"?: number,"p_hours"?: number,"p_is_estimate"?: boolean,"p_note"?: string,"p_paid_on"?: string,"p_period_month"?: string,"p_request_id"?: string }; Returns: string
                           },
"add_recompute_source_diff":
{ Args: { "p_bucket": string,"p_delta_amount": number,"p_item_id": string,"p_movement_id": number,"p_report_class": string,"p_source_id": string,"p_source_kind": string,"p_waste_reason": string }; Returns: undefined
                           },
"add_unit_conversion":
{ Args: { "p_expected_base_unit": string,"p_factor": number,"p_item_id": string,"p_unit": string }; Returns: undefined
                           },
"adjust_recognized_class":
{ Args: { "p_amount_delta": number,"p_at"?: string,"p_bucket": string,"p_item_id": string,"p_qty_delta": number,"p_report_class": string,"p_run_id"?: number,"p_source_id": string,"p_source_kind": string,"p_waste_reason": string }; Returns: undefined
                           },
"advance_accounting_window_watermark":
{ Args: { "p_window_start": string }; Returns: string
                           },
"append_pos_cost_input":
{ Args: { "p_order_id": string,"p_origin": string,"p_run_id": number }; Returns: number
                           },
"apply_closed_waste_delta":
{ Args: { "p_lines": Json,"p_predecessor": number,"p_reason": string,"p_void": boolean }; Returns: string
                           },
"apply_decision_work":
{ Args: { "p_order_id": string }; Returns: Json
                           },
"apply_dependent_source_change":
{ Args: { "p_cause": string,"p_item_id": string,"p_piece_base": number,"p_return_movement": number,"p_source_id": string,"p_source_kind": string,"p_target_bucket": string,"p_target_economic": string,"p_target_qty": number,"p_target_reason": string,"p_target_report": string,"p_waste_chain": string }; Returns: {
              "next_piece": number,"posted": boolean
            }[]
                           },
"apply_inflow_movement":
{ Args: { "p_batch_id": string,"p_in_qty": number,"p_in_total_cost"?: number,"p_in_unit_cost": number,"p_item_id": string,"p_movement_type": Database["app"]['Enums']["movement_type"],"p_note": string,"p_occurred_at": string,"p_shift_id": string,"p_source_id": string,"p_source_type": string }; Returns: undefined
                           },
"apply_outflow_movement":
{ Args: { "p_batch_id": string,"p_item_id": string,"p_movement_type": Database["app"]['Enums']["movement_type"],"p_note": string,"p_occurred_at": string,"p_out_qty": number,"p_override_total_cost"?: number,"p_shift_id": string,"p_source_id": string,"p_source_type": string }; Returns: undefined
                           },
"apply_pos_sync_scope":
{ Args: { "p_confirmed_missing": (string)[],"p_missing_shifts"?: (string)[],"p_run_id": number }; Returns: Json
                           },
"assert_accounting_clock_step":
{ Args: { "p_committed": string,"p_window_start": string }; Returns: undefined
                           },
"assert_accounting_window_watermark":
{ Args: { "p_window_start": string }; Returns: string
                           },
"assert_c0_write_allowed":
{ Args: { "p_context": string,"p_occurred_at": string }; Returns: undefined
                           },
"assert_count_barrier":
{ Args: { "p_item_ids": (string)[],"p_occurred_at": (string)[],"p_set": (string)[] }; Returns: undefined
                           },
"assert_expense_write_allowed":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"assert_ledger_lock_held":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"assert_ledger_write_allowed":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"assert_no_phone_text":
{ Args: { "p_text": string }; Returns: undefined
                           },
"assert_not_before_opening":
{ Args: { "p_item_ids": (string)[],"p_occurred_at": (string)[],"p_types": (string)[] }; Returns: undefined
                           },
"assert_pos_write_allowed":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"assert_recompute_range":
{ Args: { "p_allow_negative": boolean,"p_scale": number,"p_value": number }; Returns: number
                           },
"audit_accounting_state":
{ Args: Record<PropertyKey, never>; Returns: {
              "check_name": string,"expected": string,"found": string,"subject": string
            }[]
                           },
"backdated_batch_is_closed":
{ Args: { "p_pending": Json }; Returns: boolean
                           },
"backfill_legacy_costing":
{ Args: { "p_at": string }; Returns: Json
                           },
"backfill_pos_accounting_inputs":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"batch_is_forward":
{ Args: { "p_item_ids": (string)[],"p_occurred_at": (string)[] }; Returns: boolean
                           },
"capture_pos_order_snapshot":
{ Args: { "p_order_id": string,"p_origin": string,"p_run_id": number }; Returns: number
                           },
"capture_pos_refund_revisions":
{ Args: { "p_run_id": number,"p_shifts": Json }; Returns: (string)[]
                           },
"closed_allocation":
{ Args: { "p_affected_qty": number,"p_change": string,"p_doc_at": string,"p_document_id": number,"p_item_id": string,"p_qty_delta": number,"p_value_delta": number }; Returns: Json
                           },
"closed_bucket_weights":
{ Args: { "p_change": string,"p_doc_at": string,"p_item_id": string }; Returns: (number)[]
                           },
"closed_containing_shift":
{ Args: { "p_at": string }; Returns: string
                           },
"closed_layer_known":
{ Args: { "p_change": string,"p_doc_at": string,"p_document_id": number,"p_item_id": string }; Returns: boolean
                           },
"closed_net_outflow_qty":
{ Args: { "p_change": string,"p_doc_at": string,"p_item_id": string }; Returns: number
                           },
"closed_required_value":
{ Args: { "p_recognized_amount": number,"p_recognized_qty": number,"p_required_qty": number,"p_unit": number }; Returns: number
                           },
"closed_sort_cover_bucket":
{ Args: { "p_bucket": string,"p_deficit_movement_id": number }; Returns: string
                           },
"closed_sort_state":
{ Args: { "p_at": string,"p_item_id": string }; Returns: {
              "has_uncovered_deficit": boolean,"on_hand_qty": number,"on_hand_value": number
            }[]
                           },
"closed_unit_cost":
{ Args: { "p_item_id": string }; Returns: number
                           },
"commit_recipe_import":
{ Args: { "p_payload": Json,"p_request_id": string }; Returns: Json
                           },
"compute_dependent_return_vector":
{ Args: { "p_basis_qty": number,"p_classes": Json,"p_own"?: Json,"p_own_open_qty"?: number,"p_own_returned_qty"?: number,"p_return_qty": number }; Returns: {
              "basis_amount": number,"bucket": string,"report_class": string,"required_amount": number,"waste_reason": string
            }[]
                           },
"confirm_accounting_posting":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"costing_impact":
{ Args: { "p_from": string,"p_item_id"?: string,"p_to": string }; Returns: Json
                           },
"costing_replay_result":
{ Args: { "p_payload": Json,"p_request_id": string }; Returns: Json
                           },
"costing_schedule_line":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_id": string,"p_payload": number }; Returns: string
                           },
"costing_timestamptz_text":
{ Args: { "p_at": string }; Returns: string
                           },
"count_net_quantities":
{ Args: { "p_from": string,"p_item_id": string,"p_to": string }; Returns: {
              "inflow": number,"outflow": number
            }[]
                           },
"count_sync_scope_covered":
{ Args: { "p_counted_at": string }; Returns: boolean
                           },
"cover_profit_bucket":
{ Args: { "p_movement_id": number }; Returns: string
                           } |
{ Args: { "p_as_of": string,"p_event_position"?: number,"p_movement_id": number }; Returns: string
                           },
"cover_transfer_value":
{ Args: { "p_at": string,"p_bucket": string,"p_item_id": string,"p_order_id": string,"p_transfer_id": number }; Returns: number
                           },
"cover_transfers":
{ Args: { "p_movement_id": number }; Returns: {
              "from_bucket": string,"occurred_at": string,"order_id": string,"piece_position": number,"to_bucket": string,"transfer_id": number
            }[]
                           },
"coverage_dependency_items":
{ Args: { "p_provenance": Json }; Returns: string[]
                           },
"coverage_stock_start":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"create_recipe":
{ Args: { "p_kind": string,"p_name": string,"p_request_id": string }; Returns: Json
                           },
"create_stock_item":
{ Args: { "p_active": boolean,"p_base_unit": string,"p_count_frequency": string,"p_kind": string,"p_loss_pct": number,"p_name": string,"p_parent_item_id": string,"p_request_id": string }; Returns: string
                           },
"current_accounting_posting":
{ Args: Record<PropertyKey, never>; Returns: {
              "cause_id": string,
"created_at": string,
"entry_point": string,
"historical_authorized": boolean,
"id": number,
"t_change": string,
"window_start": string
            }
                          SetofOptions: {
        from: "*"
        to: "accounting_runs"
        isOneToOne: true
        isSetofReturn: false
      } },
"current_decision_basis":
{ Args: { "p_order_id": string }; Returns: {
              "context": Json,"cost_input_id": number,"token": string
            }[]
                           },
"current_shift_start":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"delete_unit_conversion":
{ Args: { "p_expected_base_unit": string,"p_expected_factor": number,"p_item_id": string,"p_unit": string }; Returns: undefined
                           },
"dependent_bucket_weights":
{ Args: { "p_change": string,"p_doc_at": string,"p_item_id": string }; Returns: (number)[]
                           },
"dependent_current_date_event_position":
{ Args: { "p_item_id": string,"p_occurred_at": string,"p_run_id": number }; Returns: number
                           },
"dependent_current_date_piece_position":
{ Args: { "p_op_rank": number,"p_slot": number }; Returns: number
                           },
"dependent_first_movement":
{ Args: { "p_operation_id": number }; Returns: number
                           },
"dependent_op_publish_order":
{ Args: Record<PropertyKey, never>; Returns: {
              "consumed_events": (number)[],"economic_at": string,"event_position": number,"is_mutable": boolean,"item_id": string,"new_basis_qty": number,"new_cap_allocation": number,"new_effective_receipt": number,"new_held_effect": number,"new_reclass_value": number,"new_signed_source": number,"op_rank": number,"operation_id": number,"operation_kind": string,"piece_position": number,"post_at_t_change": boolean,"receipt_movement_id": number,"source_id": string,"source_kind": string
            }[]
                           },
"disposition_class_of":
{ Args: { "p_ctx": Json,"p_total": number }; Returns: string
                           },
"disposition_context":
{ Args: { "p_input_id": number }; Returns: Json
                           },
"disposition_effect":
{ Args: { "p_post": string,"p_retire": string }; Returns: {
              "cogs_cost_delta": number,"profit_delta": number,"stock_qty_delta": number,"stock_value_delta": number,"waste_cost_delta": number
            }[]
                           },
"disposition_effective_context":
{ Args: { "p_event_id": number,"p_input_id": number }; Returns: Json
                           },
"disposition_family":
{ Args: { "p_class": string }; Returns: string
                           },
"disposition_token":
{ Args: { "p_ctx": Json,"p_event_id": number }; Returns: string
                           },
"economic_on_hand_as_of":
{ Args: { "p_at": string,"p_item_id": string }; Returns: number
                           },
"effect_follows_base":
{ Args: { "p_effect_id": number,"p_item_id": string,"p_retired_ids": (number)[] }; Returns: boolean
                           },
"engine_outflow_lines":
{ Args: { "p_event_position": number,"p_keep_application_id": number,"p_movement_type": string,"p_occurred_at": string,"p_requirements": Json,"p_shift_id": string,"p_source_id": string }; Returns: Json
                           },
"enqueue_accounting_event":
{ Args: { "p_cause": string,"p_cost_input_id": number,"p_order_id": string,"p_source_key": string,"p_span_id": number }; Returns: undefined
                           },
"ensure_provisional_seed":
{ Args: { "p_item_id": string }; Returns: number
                           },
"ensure_source_class_interval":
{ Args: { "p_at": string,"p_bucket": string,"p_item_id": string,"p_movement_id": number,"p_operation_id": number,"p_pos": number,"p_report_class": string,"p_source_id": string,"p_source_kind": string,"p_waste_reason": string }; Returns: undefined
                           },
"entry_position":
{ Args: { "p_first_position": number,"p_fresh_position": number,"p_item_id": string,"p_posted_before": boolean,"p_source_id": string,"p_source_kind": string }; Returns: number
                           },
"expand_recipe":
{ Args: { "p_at": string,"p_output_qty": number,"p_output_unit": string,"p_recipe_id": string }; Returns: Json
                           },
"expense_daily":
{ Args: { "p_from": string,"p_to": string }; Returns: {
              "daily_total": number,"date": string,"depreciation": number,"driver_total": number,"fixed_share": number,"interest": number,"total": number
            }[]
                           },
"expense_day_share":
{ Args: { "p_amount": number,"p_day_count": number,"p_day_index": number }; Returns: number
                           },
"expense_effective":
{ Args: Record<PropertyKey, never>; Returns: {
              "amount": number,"category_id": string,"expense_date": string,"id": string,"is_estimate": boolean,"kind": string,"period_month": string
            }[]
                           },
"expense_month_check":
{ Args: { "p_month": string }; Returns: {
              "balanced": boolean,"days_total": number,"entries_total": number
            }[]
                           },
"finish_accounting_posting":
{ Args: { "p_token": string }; Returns: undefined
                           },
"finish_closed_cause":
{ Args: { "p_cause": string,"p_items": (string)[] }; Returns: undefined
                           },
"finish_pos_sync_period":
{ Args: { "p_counts": Json,"p_error": string,"p_run_id": number,"p_status": string }; Returns: Json
                           },
"finish_pos_sync_run":
{ Args: { "p_counts": Json,"p_error": string,"p_run_id": number,"p_status": string }; Returns: undefined
                           },
"heartbeat_pos_sync_run":
{ Args: { "p_run_id": number }; Returns: Json
                           },
"import_array":
{ Args: { "p_key": string,"p_max": number,"p_node": Json }; Returns: Json
                           },
"import_assert_keys":
{ Args: { "p_allowed": (string)[],"p_node": Json,"p_what": string }; Returns: undefined
                           },
"import_loss_canonical_to":
{ Args: { "p_at": string,"p_item_id": string }; Returns: string
                           },
"import_normalize_payload":
{ Args: { "p_payload": Json }; Returns: Json
                           },
"import_numeric":
{ Args: { "p_key": string,"p_node": Json,"p_what": string }; Returns: number
                           },
"import_publish_order":
{ Args: { "p_deps": Json }; Returns: (number)[]
                           },
"import_recipe_canonical_to":
{ Args: { "p_at": string,"p_recipe_id": string }; Returns: string
                           },
"import_sub_request_id":
{ Args: { "p_label": string,"p_request_id": string }; Returns: string
                           },
"import_text":
{ Args: { "p_key": string,"p_max": number,"p_min": number,"p_node": Json,"p_required": boolean,"p_what": string }; Returns: string
                           },
"import_uuid":
{ Args: { "p_key": string,"p_node": Json,"p_what": string }; Returns: string
                           },
"import_version_matches":
{ Args: { "p_at": string,"p_batch_qty": number,"p_batch_unit": string,"p_lines": Json,"p_recipe_id": string }; Returns: boolean
                           },
"ingest_pos_batch":
{ Args: { "p_orders": Json,"p_run_id": number,"p_scope": Json,"p_shifts": Json }; Returns: Json
                           },
"ingest_pos_sync_page":
{ Args: { "p_orders": Json,"p_run_id": number,"p_shifts": Json }; Returns: Json
                           },
"insert_closed_movement":
{ Args: { "p_at": string,"p_bucket": string,"p_cause": string,"p_cover_deficit": number,"p_cover_inflow": number,"p_economic": string,"p_event": number,"p_item_id": string,"p_piece": number,"p_qty": number,"p_reason_code": string,"p_report_class": string,"p_shift": string,"p_source_id": string,"p_source_kind": string,"p_total": number,"p_waste_chain": string }; Returns: number
                           },
"insert_import_costing_change":
{ Args: { "p_payload": Json,"p_reason": string,"p_request_id": string,"p_result": Json }; Returns: Json
                           },
"insert_mapping_costing_change":
{ Args: { "p_payload": Json,"p_reason": string,"p_request_id": string,"p_result": Json }; Returns: Json
                           },
"insert_owner_costing_change":
{ Args: { "p_payload": Json,"p_reason": string,"p_request_id": string,"p_result": Json }; Returns: Json
                           },
"invalidate_checkpoints_from":
{ Args: { "p_at": string,"p_item_id": string,"p_reason": string }; Returns: undefined
                           },
"is_authorized_historical_run":
{ Args: Record<PropertyKey, never>; Returns: boolean
                           },
"is_owner":
{ Args: Record<PropertyKey, never>; Returns: boolean
                           },
"is_trusted_fixture_caller":
{ Args: Record<PropertyKey, never>; Returns: boolean
                           },
"item_costing_schedule":
{ Args: { "p_item_id": string }; Returns: Json
                           },
"item_factor_at":
{ Args: { "p_at": string,"p_item_id": string,"p_unit_code": string }; Returns: number
                           },
"item_loss_at":
{ Args: { "p_at": string,"p_item_id": string }; Returns: number
                           },
"item_roster_as_of":
{ Args: { "p_at": string }; Returns: {
              "count_frequency": string,"item_id": string,"known_since": string
            }[]
                           },
"item_units_at":
{ Args: { "p_at": string,"p_item_ids": (string)[] }; Returns: Json
                           },
"ledger_clock_now":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"ledger_document_time":
{ Args: { "p_at": string }; Returns: string
                           },
"ledger_posting_instant":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"ledger_reading":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"legacy_costing_snapshot_work":
{ Args: { "p_at": string,"p_change_id": number }; Returns: Json
                           },
"list_shift_accounting_status":
{ Args: { "p_after_id"?: string,"p_after_opened_at"?: string,"p_limit"?: number }; Returns: Json[]
                           },
"lock_and_validate_item_balance":
{ Args: { "p_item_id": string,"p_occurred_at": string }; Returns: {
              "avg_cost": number,
"has_uncovered_deficit": boolean,
"item_id": string,
"last_occurred_at": string | null,
"on_hand_qty": number,
"on_hand_value": number
            }
                          SetofOptions: {
        from: "*"
        to: "item_balances"
        isOneToOne: true
        isSetofReturn: false
      } },
"lock_owner_sync_shares":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"maybe_mark_activation_loaded":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"note_change_instant":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"note_order_total_sales_revision":
{ Args: { "p_input_id": number }; Returns: undefined
                           },
"note_period_revision":
{ Args: { "p_amount": number,"p_bucket": string,"p_cause": string,"p_item_id": string,"p_shift_id": string,"p_source_id": number }; Returns: undefined
                           },
"note_recognized_cover":
{ Args: { "p_consumption_delta": number,"p_movement_id": number }; Returns: undefined
                           },
"note_refund_sales_revision":
{ Args: { "p_revision_id": number }; Returns: undefined
                           },
"open_accounting_posting":
{ Args: { "p_cause": string,"p_entry": string,"p_historical_authorized"?: boolean,"p_report_class"?: string,"p_source_id"?: string,"p_source_kind"?: string,"p_waste_reason"?: string }; Returns: string
                           },
"opening_activation_review":
{ Args: { "p_after_id"?: string,"p_limit"?: number }; Returns: Json
                           },
"opening_manifest_digest":
{ Args: { "p_confirmed": boolean }; Returns: string
                           },
"opening_manifest_token":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"order_cost_detail":
{ Args: { "p_order_id": string }; Returns: Json
                           },
"order_coverage_counts":
{ Args: { "p_order_id": string }; Returns: {
              "lines_covered": number,"lines_denom": number,"ready": number
            }[]
                           },
"order_processing_input_id":
{ Args: { "p_order_id": string }; Returns: number
                           },
"order_settlement_shifts":
{ Args: { "p_order_id": string }; Returns: {
              "shift_id": string
            }[]
                           },
"own_open_units":
{ Args: { "p_at": string,"p_item_id": string,"p_movement_id": number,"p_pos": number,"p_replayed": boolean,"p_return_qty": number,"p_source_id": string,"p_source_kind": string }; Returns: {
              "open_qty": number,"own": Json,"returned_qty": number
            }[]
                           },
"owner_reversal_settlement_splits":
{ Args: { "p_movement_id": number }; Returns: {
              "amount": number,"bucket": string
            }[]
                           },
"owner_waste_chain_value":
{ Args: { "p_document_id": number }; Returns: {
              "amount": number,"item_id": string
            }[]
                           },
"packaging_apply":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_fn": string,"p_kind": string,"p_order_type": string,"p_order_type_key": Json,"p_policy": Json,"p_pos_item_id": string,"p_reason": string,"p_request_id": string,"p_size_key": Json }; Returns: Json
                           },
"packaging_assert_keys":
{ Args: { "p_node": Json }; Returns: undefined
                           },
"packaging_base_schedule":
{ Args: { "p_pos_item_id": string,"p_size_key": Json }; Returns: Json
                           },
"packaging_body":
{ Args: { "p_decision": string,"p_lines": Json }; Returns: string
                           },
"packaging_distinct_ids":
{ Args: { "p_ids": Json }; Returns: Json
                           },
"packaging_expand":
{ Args: { "p_at": string,"p_kind": string,"p_line_id": string,"p_order_type_key": Json,"p_pos_item_id": string,"p_scale_den": number,"p_scale_num": number,"p_scale_ok": boolean,"p_size_key": Json,"p_weighted": boolean }; Returns: Json
                           },
"packaging_identity":
{ Args: { "p_kind": string,"p_order_type_key": Json,"p_pos_item_id": string,"p_size_key": Json }; Returns: string
                           },
"packaging_kg_scale":
{ Args: { "p_qty": number,"p_unit": string }; Returns: Json
                           },
"packaging_line_recipe_paths":
{ Args: { "p_line_id": string,"p_order_id": string }; Returns: Json
                           },
"packaging_line_recipe_paths_core":
{ Args: { "p_item": string,"p_line_id": string,"p_options": Json,"p_ordered": string,"p_qty": number,"p_size_name": string,"p_weighted": number,"p_weighted_unit": string }; Returns: Json
                           },
"packaging_normalize_policy":
{ Args: { "p_allow_capacity": boolean,"p_policy": Json }; Returns: Json
                           },
"packaging_order_type_key":
{ Args: { "p_order_type": string }; Returns: Json
                           },
"packaging_order_type_schedule":
{ Args: { "p_order_type": string }; Returns: Json
                           },
"packaging_positive_numeric":
{ Args: { "p_value": Json,"p_what": string }; Returns: number
                           },
"packaging_schedule_line":
{ Args: { "p_body": string,"p_effective_from": string,"p_effective_to": string,"p_id": string }; Returns: string
                           },
"packaging_subject_id":
{ Args: { "p_kind": string,"p_order_type_key": Json,"p_pos_item_id": string,"p_size_key": Json }; Returns: string
                           },
"packaging_target_recipe_paths":
{ Args: { "p_at": string,"p_line_id": string,"p_mapping_version_id": string,"p_option_value": string,"p_pos_item_id": string,"p_recipe_id": string,"p_role": string,"p_scale_den": number,"p_scale_num": number,"p_size_key": Json,"p_target_kind": string,"p_weighted": boolean }; Returns: Json
                           },
"packaging_token":
{ Args: { "p_kind": string,"p_order_type_key": Json,"p_pos_item_id": string,"p_size_key": Json }; Returns: string
                           },
"packaging_version_lines_json":
{ Args: { "p_version_id": string }; Returns: Json
                           },
"packaging_versions_json":
{ Args: { "p_subject": string }; Returns: Json
                           },
"packaging_with_subject":
{ Args: { "p_kind": string,"p_order_type_key": Json,"p_pos_item_id": string,"p_result": Json,"p_size_key": Json }; Returns: Json
                           },
"piece_effective_source":
{ Args: { "p_movement_id": number,"p_source_id": string,"p_source_kind": string }; Returns: {
              "source_id": string,"source_kind": string
            }[]
                           },
"pos_base_schedule":
{ Args: { "p_pos_item_id": string,"p_size_key": Json }; Returns: Json
                           },
"pos_map_apply":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_exception_reason": string,"p_expected_token": string,"p_family": string,"p_fn": string,"p_gap": boolean,"p_kind": string,"p_option_value": string,"p_policy": string,"p_pos_item_id": string,"p_quantity": number,"p_reason": string,"p_recipe_id": string,"p_request_id": string,"p_scope": string,"p_size_key": Json,"p_stock_item_id": string,"p_target": Json,"p_target_kind": string,"p_unit": string }; Returns: Json
                           },
"pos_map_assert_keys":
{ Args: { "p_node": Json }; Returns: undefined
                           },
"pos_map_assert_recipe":
{ Args: { "p_from": string,"p_label": string,"p_recipe_id": string,"p_to": string }; Returns: undefined
                           },
"pos_map_expand_target":
{ Args: { "p_at": string,"p_quantity": number,"p_recipe_id": string,"p_role": string,"p_scale_den": number,"p_scale_num": number,"p_stock_item_id": string,"p_target_kind": string,"p_unit": string,"p_weighted": boolean }; Returns: Json
                           },
"pos_map_identity":
{ Args: { "p_kind": string,"p_option_value": string,"p_pos_item_id": string,"p_scope": string,"p_size_key": Json }; Returns: string
                           },
"pos_map_label":
{ Args: { "p_kind": string,"p_option_value": string,"p_pos_item_id": string,"p_scope": string,"p_size_key": Json }; Returns: string
                           },
"pos_map_merge_req":
{ Args: { "p_dst": Json,"p_src": Json }; Returns: Json
                           },
"pos_map_option_at":
{ Args: { "p_at": string,"p_pos_item_id": string,"p_scale_den": number,"p_scale_num": number,"p_size_key": Json,"p_value": string,"p_weighted": boolean }; Returns: Json
                           },
"pos_map_schedule_line":
{ Args: { "p_body": string,"p_effective_from": string,"p_effective_to": string,"p_family": string,"p_id": string }; Returns: string
                           },
"pos_map_subject_id":
{ Args: { "p_kind": string,"p_option_value": string,"p_pos_item_id": string,"p_scope": string,"p_size_key": Json }; Returns: string
                           },
"pos_map_target_normalize":
{ Args: { "p_allow_disposition": boolean,"p_target": Json }; Returns: Json
                           },
"pos_map_token":
{ Args: { "p_kind": string,"p_option_value": string,"p_pos_item_id": string,"p_scope": string,"p_size_key": Json }; Returns: string
                           },
"pos_map_version_body":
{ Args: { "p_exception_reason": string,"p_family": string,"p_policy": string,"p_quantity": number,"p_recipe_id": string,"p_stock_item_id": string,"p_target_kind": string,"p_unit": string }; Returns: string
                           },
"pos_map_with_subject":
{ Args: { "p_kind": string,"p_option_value": string,"p_pos_item_id": string,"p_result": Json,"p_scope": string,"p_size_key": Json }; Returns: Json
                           },
"pos_mapping_coverage":
{ Args: { "p_from": string,"p_to": string }; Returns: Json
                           },
"pos_money":
{ Args: { "p_value": number }; Returns: number
                           },
"pos_name_key":
{ Args: { "p_text": string }; Returns: string
                           },
"pos_option_schedule":
{ Args: { "p_option_value": string,"p_pos_item_id": string,"p_scope": string,"p_size_key": Json }; Returns: Json
                           },
"pos_preparation_input":
{ Args: { "p_order_id": string }; Returns: {
              "captured_at": string,
"content_hash": string,
"delivery_fee": number,
"discount": number,
"financial_revision": number | null,
"id": number,
"last_financial_operation_key": string | null,
"lines": NonNullable<Json>,
"order_id": string,
"order_number": number | null,
"order_type": string | null,
"ordered_at": string,
"origin": string,
"payment_type": string | null,
"pos_update_time": string,
"service_tax": number,
"shift_id": string,
"source_run_id": number | null,
"status": string,
"subtotal": number,
"tax": number,
"total": number,
"version": number
            }[]
                          SetofOptions: {
        from: "*"
        to: "pos_order_snapshots"
        isOneToOne: false
        isSetofReturn: true
      } },
"pos_qty":
{ Args: { "p_value": number }; Returns: number
                           },
"pos_shift_is_abandoned":
{ Args: { "p_at"?: string,"p_shift_id": string }; Returns: boolean
                           },
"pos_shift_state":
{ Args: { "p_at"?: string,"p_shift_id": string }; Returns: string
                           },
"pos_size_key":
{ Args: { "p_size_name": string }; Returns: Json
                           },
"pos_size_key_normalize":
{ Args: { "p_key": Json }; Returns: Json
                           },
"pos_sync_disappeared":
{ Args: { "p_run_id": number }; Returns: (string)[]
                           },
"pos_sync_disappeared_orders":
{ Args: { "p_run_id": number }; Returns: (string)[]
                           },
"pos_sync_history_start":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"pos_sync_lock_run":
{ Args: { "p_must_run": boolean,"p_run_id": number }; Returns: {
              "client_start_id": string | null,
"counts": Json | null,
"error": string | null,
"expected_from": string | null,
"finished_at": string | null,
"id": number,
"lease_until": string | null,
"mode": string,
"presented_shift_ids": (string)[],
"scan_end": string | null,
"scope_applied": boolean,
"scope_confirmed_missing": (string)[] | null,
"scope_from": string | null,
"scope_kind": string | null,
"scope_missing_shifts": (string)[] | null,
"scope_result": Json | null,
"scope_shift_ids": (string)[],
"started_at": string,
"status": string
            }
                          SetofOptions: {
        from: "*"
        to: "pos_sync_runs"
        isOneToOne: true
        isSetofReturn: false
      } },
"pos_sync_newest_complete_run":
{ Args: { "p_started_after": string }; Returns: {
              "finished_at": string,"from_at": string,"run_id": number,"started_at": string
            }[]
                           },
"pos_sync_now":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"pos_sync_open_shift_ids":
{ Args: Record<PropertyKey, never>; Returns: (string)[]
                           },
"pos_sync_pick_from":
{ Args: { "p_full": boolean,"p_now": string }; Returns: string
                           },
"pos_sync_scope_covers_count":
{ Args: { "p_applied": boolean,"p_counted_at": string,"p_from": string,"p_kind": string,"p_shift_ids": (string)[] }; Returns: boolean
                           },
"pos_sync_scope_ok":
{ Args: { "p_run_id": number }; Returns: boolean
                           },
"pos_sync_shift_covered":
{ Args: { "p_shift_id": string }; Returns: {
              "covered": boolean,"fresh_since": string
            }[]
                           },
"pos_sync_shift_is_empty":
{ Args: { "p_shift_id": string }; Returns: boolean
                           },
"pos_sync_shift_is_settled":
{ Args: { "p_shift_id": string }; Returns: boolean
                           },
"pos_sync_shifts_ok":
{ Args: { "p_run_id": number }; Returns: boolean
                           },
"pos_sync_stands_on":
{ Args: { "p_run_id": number }; Returns: {
              "based_on_run_id": number,"ok": boolean
            }[]
                           },
"pos_sync_start_reply":
{ Args: { "p_run_id": number }; Returns: Json
                           },
"pos_sync_try_mark":
{ Args: { "p_run_id": number }; Returns: boolean
                           },
"pos_sync_unknown_orders":
{ Args: { "p_ids": (string)[],"p_run_id": number }; Returns: (string)[]
                           },
"pos_sync_unsettled_shift_ids":
{ Args: Record<PropertyKey, never>; Returns: (string)[]
                           },
"pos_text_id":
{ Args: { "p_value": string,"p_what": string }; Returns: string
                           },
"post_accumulated_closed_span":
{ Args: { "p_order_ids"?: (string)[],"p_span_id": number }; Returns: undefined
                           },
"post_backdated_batch":
{ Args: { "p_batch_id": string,"p_pending": Json }; Returns: (number)[]
                           },
"post_closed_backdated_batch":
{ Args: { "p_batch_id": string,"p_pending": Json }; Returns: (number)[]
                           },
"post_closed_document_correction":
{ Args: { "p_affected_qty": number,"p_cause": string,"p_document_id": number,"p_economic_kind": string,"p_item_id": string,"p_qty_delta": number,"p_reason_code": string,"p_report_class": string,"p_source_id": string,"p_source_kind": string,"p_value_delta": number,"p_waste_chain": string }; Returns: string
                           },
"post_closed_historical_order":
{ Args: { "p_attempt_id": string,"p_cost_input_id": number,"p_order_id": string,"p_work_generation": number }; Returns: Json
                           },
"post_closed_item_rows":
{ Args: { "p_allocation": Json,"p_at": string,"p_cause": string,"p_depth": number,"p_economic": string,"p_item_id": string,"p_post_receipt": boolean,"p_qty_delta": number,"p_reason_code": string,"p_report_class": string,"p_source_id": string,"p_source_kind": string,"p_value_delta": number,"p_visited": (string)[],"p_waste_chain": string }; Returns: undefined
                           },
"post_closed_legs":
{ Args: { "p_cause": string,"p_legs": Json }; Returns: string
                           },
"post_closed_order_difference":
{ Args: { "p_bucket": string,"p_cause"?: string,"p_economic": string,"p_order_id": string,"p_requirements": Json }; Returns: string
                           },
"post_engine_outflow_bases":
{ Args: { "p_lines": Json,"p_retire_cause": string }; Returns: string
                           },
"post_engine_outflows":
{ Args: { "p_lines": Json }; Returns: string
                           },
"post_movements":
{ Args: { "p_movements": Json }; Returns: string
                           },
"post_movements_internal":
{ Args: { "p_movements": Json }; Returns: string
                           },
"post_movements_with_batch":
{ Args: { "p_batch_id": string,"p_movements": Json }; Returns: string
                           },
"post_recognized_delta":
{ Args: { "p_bucket": string,"p_cause": string,"p_economic": string,"p_item_id": string,"p_piece": number,"p_reason": string,"p_report": string,"p_required_qty": number,"p_required_value": number,"p_return_movement": number,"p_source_id": string,"p_source_kind": string,"p_span_id": number,"p_waste_chain": string }; Returns: number
                           },
"post_sort":
{ Args: { "p_mixed_item": string,"p_occurred_at": string,"p_qty_taken": number,"p_shift_id"?: string,"p_sizes": Json }; Returns: string
                           },
"preparation_basis_hash":
{ Args: { "p_lines": Json,"p_order_type": string,"p_ordered_at": string }; Returns: string
                           },
"prepare_balance_locks":
{ Args: { "p_item_ids": (string)[] }; Returns: undefined
                           },
"process_order_accounting":
{ Args: { "p_attempt_id": string,"p_order_id": string,"p_work_generation": number }; Returns: Json
                           },
"profit_bucket":
{ Args: { "p_type": Database["app"]['Enums']["movement_type"] }; Returns: string
                           },
"publish_order_work_state":
{ Args: { "p_order_id": string,"p_result": Json }; Returns: undefined
                           },
"publish_replayed_dependents":
{ Args: { "p_cause": string }; Returns: undefined
                           },
"publish_replayed_settlements":
{ Args: { "p_cause": string,"p_walked_ids": (number)[] }; Returns: undefined
                           },
"publish_settlement_target":
{ Args: { "p_deficit": Omit<Database["app"]['Tables']["accounting_piece_keys"]['Row'], Database["app"]['Tables']["accounting_piece_keys"]['ComputedFields']>,"p_inflow": Omit<Database["app"]['Tables']["accounting_piece_keys"]['Row'], Database["app"]['Tables']["accounting_piece_keys"]['ComputedFields']>,"p_inflow_value": number,"p_kind": string,"p_posting_batch"?: string,"p_provisional": number,"p_qty": number,"p_reversal_id"?: number,"p_run": Omit<Database["app"]['Tables']["accounting_runs"]['Row'], Database["app"]['Tables']["accounting_runs"]['ComputedFields']>,"p_unit_difference": number }; Returns: undefined
                           },
"raise_recompute_failure":
{ Args: { "p_reason": string }; Returns: undefined
                           },
"rebuild_accounting_queue":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"rebuild_derived_balances":
{ Args: { "p_cause_batch": string,"p_item_ids": (string)[] }; Returns: undefined
                           },
"recipe_expand_exact":
{ Args: { "p_at": string,"p_recipe_id": string,"p_scale": number,"p_scale_den"?: number }; Returns: Json
                           } |
{ Args: { "p_apply_loss": boolean,"p_at": string,"p_recipe_id": string,"p_scale": number,"p_scale_den": number }; Returns: Json
                           },
"recipe_lines_normalize":
{ Args: { "p_lines": Json }; Returns: Json
                           },
"recipe_payload_assert_no_price_keys":
{ Args: { "p_depth": number,"p_node": Json }; Returns: undefined
                           },
"recipe_publish_version":
{ Args: { "p_batch_qty": number,"p_batch_unit": string,"p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_lines": Json,"p_reason": string,"p_recipe_id": string,"p_request_id": string,"p_validate": boolean }; Returns: Json
                           },
"recipe_schedule":
{ Args: { "p_recipe_id": string }; Returns: Json
                           },
"recipe_schedule_line":
{ Args: { "p_batch_qty": number,"p_batch_unit": string,"p_effective_from": string,"p_effective_to": string,"p_id": string }; Returns: string
                           },
"recipe_schedule_token":
{ Args: { "p_recipe_id": string }; Returns: string
                           },
"recipe_unit_ratio":
{ Args: { "p_from_unit": string,"p_to_unit": string }; Returns: {
              "ratio_den": number,"ratio_num": number
            }[]
                           },
"recipe_validate_publication":
{ Args: { "p_from": string,"p_recipe_id": string,"p_to": string }; Returns: undefined
                           },
"recipe_walk":
{ Args: { "p_at": string,"p_recipe_id": string,"p_scale": number,"p_scale_den"?: number,"p_validate": boolean }; Returns: Json
                           } |
{ Args: { "p_apply_loss": boolean,"p_at": string,"p_recipe_id": string,"p_scale": number,"p_scale_den": number,"p_validate": boolean }; Returns: Json
                           },
"recompute_item_set":
{ Args: { "p_item_ids": (string)[] }; Returns: (string)[]
                           },
"reconcile_cover_transfers":
{ Args: { "p_cause": string,"p_deficit_id": number,"p_inflow_at": string,"p_inflow_event": number,"p_item": string }; Returns: undefined
                           },
"record_accounting_call_failure":
{ Args: { "p_attempt_id": string,"p_order_id": string,"p_work_generation": number }; Returns: Json
                           },
"record_accounting_recompute_timeout":
{ Args: { "p_attempt_id": string,"p_order_id": string,"p_work_generation": number }; Returns: Json
                           },
"record_accrual_version":
{ Args: { "p_change_id": number,"p_cost_input_id": number,"p_disposition_event_id": number,"p_item_id": string,"p_owner_application_id"?: number,"p_qty": number,"p_recognized_vector"?: Json,"p_source_id": string,"p_source_kind": string,"p_span_id": number,"p_value": number,"p_window_start": string }; Returns: number
                           },
"record_count":
{ Args: { "p_count": Json }; Returns: Json
                           },
"record_opening_stock":
{ Args: { "p_lines": Json,"p_occurred_at": string,"p_request_id": string }; Returns: string
                           },
"record_purchase":
{ Args: { "p_purchase": Json }; Returns: string
                           },
"record_sort":
{ Args: { "p_sort": Json }; Returns: string
                           },
"record_waste":
{ Args: { "p_document": Json,"p_request_id": string }; Returns: Json
                           },
"recover_accounting_attempt":
{ Args: { "p_attempt_id": string }; Returns: Json
                           },
"refresh_accounting_posting_heads":
{ Args: { "p_items": (string)[],"p_run": Omit<Database["app"]['Tables']["accounting_runs"]['Row'], Database["app"]['Tables']["accounting_runs"]['ComputedFields']> }; Returns: undefined
                           },
"refresh_accounting_queue":
{ Args: { "p_order_id": string }; Returns: undefined
                           },
"rename_expense_category":
{ Args: { "p_id": string,"p_name": string }; Returns: undefined
                           },
"replace_pos_order_lines":
{ Args: { "p_lines": Json,"p_order_id": string }; Returns: undefined
                           },
"replay_anchor_bound_at":
{ Args: { "p_after_at": string,"p_economic_only": boolean,"p_item_id": string }; Returns: string
                           },
"replay_anchor_count":
{ Args: { "p_after_at": string,"p_before_at": string,"p_item_id": string,"p_upto_at": string }; Returns: number
                           },
"replay_apply_anchor":
{ Args: { "p_anchor_ord": number }; Returns: undefined
                           },
"replay_apply_closed_period":
{ Args: { "p_forced_normal"?: number,"p_is_pending": boolean,"p_item_id": string,"p_line_key": number,"p_movement_id": number,"p_note": string,"p_occurred_at": string,"p_quantity": number,"p_shift_id": string,"p_source_id": string,"p_source_type": string,"p_total_cost": number,"p_unit_cost": number }; Returns: undefined
                           },
"replay_apply_closed_sort":
{ Args: { "p_batch_id": string }; Returns: undefined
                           },
"replay_apply_dependent_reclass":
{ Args: { "p_op_id": number }; Returns: undefined
                           },
"replay_apply_dependent_return":
{ Args: { "p_is_pending": boolean,"p_op_id": number,"p_receipt_movement_id": number }; Returns: undefined
                           },
"replay_bind_resume":
{ Args: { "p_apply_probe_override"?: boolean,"p_item_ids": (string)[],"p_pending": Json }; Returns: undefined
                           },
"replay_bounded_sort_edges":
{ Args: { "p_after_at": string,"p_after_id": number,"p_before_at": string,"p_before_id": number,"p_item_id": string,"p_sibling_ids": (string)[] }; Returns: {
              "edge_id": number,"occurred_at": string,"sibling_id": string
            }[]
                           },
"replay_cap_waived":
{ Args: { "p_item_ids": (string)[] }; Returns: boolean
                           },
"replay_capture_read":
{ Args: { "p_is_confirming"?: boolean,"p_item_ids": (string)[] }; Returns: undefined
                           },
"replay_certify_cut_before":
{ Args: { "p_before_at": string,"p_item_ids": (string)[] }; Returns: undefined
                           },
"replay_check_resumed_conservation":
{ Args: { "p_base_on_hand_qty": number,"p_base_on_hand_value": number,"p_cut_occurred_at": string,"p_item_id": string,"p_max_movement_id": number,"p_on_hand_qty": number,"p_on_hand_value": number,"p_probe_enabled": boolean }; Returns: string
                           },
"replay_checkpoint_digest":
{ Args: { "p_anchor_count": number,"p_avg_cost": number,"p_cost_known": boolean,"p_cut_occurred_at": string,"p_has_uncovered_deficit": boolean,"p_item_id": string,"p_max_movement_id": number,"p_on_hand_qty": number,"p_on_hand_value": number }; Returns: string
                           },
"replay_component":
{ Args: { "p_cause": string,"p_item_ids": (string)[],"p_pending": Json,"p_write": boolean }; Returns: undefined
                           },
"replay_components":
{ Args: { "p_item_ids": (string)[] }; Returns: {
              "member_ids": (string)[]
            }[]
                           },
"replay_cut_has_straddle":
{ Args: { "p_cut_at": string,"p_item_id": string }; Returns: boolean
                           },
"replay_execute":
{ Args: { "p_cause": string,"p_item_ids": (string)[],"p_pending": Json,"p_write": boolean }; Returns: undefined
                           },
"replay_inflow":
{ Args: { "p_in_qty": number,"p_is_pending": boolean,"p_item_id": string,"p_line_key": number,"p_movement_id": number,"p_note": string,"p_occurred_at": string,"p_shift_id": string,"p_source_id": string,"p_source_type": string,"p_total_cost": number,"p_type": Database["app"]['Enums']["movement_type"],"p_unit_cost": number }; Returns: undefined
                           },
"replay_keeps_certified_piece":
{ Args: { "p_at": string,"p_item": string }; Returns: boolean
                           },
"replay_load_item_suffix":
{ Args: { "p_before_sort_at": string,"p_cut_before_at": string,"p_cut_occurred_at": string,"p_item_id": string,"p_max_movement_id": number }; Returns: undefined
                           },
"replay_note_probe_ms":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"replay_note_window":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"replay_outflow":
{ Args: { "p_forced_total": number,"p_is_pending": boolean,"p_item_id": string,"p_line_key": number,"p_movement_id": number,"p_note": string,"p_occurred_at": string,"p_out_qty": number,"p_shift_id": string,"p_source_id": string,"p_source_type": string,"p_type": Database["app"]['Enums']["movement_type"] }; Returns: undefined
                           },
"replay_plan_shared_buffers":
{ Args: { "p_plan": string }; Returns: number
                           },
"replay_plan_uses_deficit_index":
{ Args: { "p_plan": string }; Returns: boolean
                           },
"replay_plan_uses_movement_index":
{ Args: { "p_plan": string }; Returns: boolean
                           },
"replay_posted_sort_siblings":
{ Args: { "p_members": (string)[],"p_pending_ids": (string)[] }; Returns: (string)[]
                           },
"replay_prepare_tables":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"replay_probe_active_override":
{ Args: Record<PropertyKey, never>; Returns: {
              "forced_cuts": Json,"mode": string
            }[]
                           },
"replay_probe_arm":
{ Args: { "p_forced_cuts"?: Json,"p_override_mode"?: string,"p_probe_enabled"?: boolean }; Returns: undefined
                           },
"replay_probe_clear":
{ Args: Record<PropertyKey, never>; Returns: undefined
                           },
"replay_probe_is_enabled":
{ Args: Record<PropertyKey, never>; Returns: boolean
                           },
"replay_publish_checkpoints":
{ Args: { "p_item_ids": (string)[] }; Returns: undefined
                           },
"replay_replace_movement_ids":
{ Args: { "p_item_ids": (string)[] }; Returns: (number)[]
                           },
"replay_sort_after_key":
{ Args: { "p_item_id": string }; Returns: {
              "after_at": string,"after_id": number
            }[]
                           },
"replay_sort_edge_sql":
{ Args: { "p_after_at": string,"p_after_id": number,"p_before_at": string,"p_before_id": number,"p_item_id": string,"p_sibling_ids": (string)[] }; Returns: string
                           },
"replay_sort_members":
{ Args: { "p_item_id": string,"p_pending": Json }; Returns: (string)[]
                           },
"replay_touch_deficit_flag":
{ Args: { "p_item_id": string }; Returns: undefined
                           },
"replay_untracked_sort_siblings":
{ Args: { "p_cut_at": string,"p_item_id": string }; Returns: (string)[]
                           },
"replay_write_cover_pairs":
{ Args: { "p_cause": string }; Returns: undefined
                           },
"reserve_ledger_instant":
{ Args: { "p_at": string }; Returns: undefined
                           },
"resolve_line_requirements":
{ Args: { "p_line_id": string,"p_order_id": string }; Returns: Json
                           },
"resolve_line_requirements_core":
{ Args: { "p_item": string,"p_name": string,"p_options": Json,"p_ordered": string,"p_qty": number,"p_size_name": string,"p_weighted": number,"p_weighted_unit": string }; Returns: Json
                           },
"resolve_line_requirements_exact":
{ Args: { "p_line_id": string,"p_order_id": string }; Returns: Json
                           },
"resolve_order_requirements":
{ Args: { "p_expected_order_version": number,"p_order_id": string }; Returns: Json
                           },
"resolve_order_requirements_core":
{ Args: { "p_lines": Json,"p_missing": boolean,"p_order_type": string,"p_ordered": string,"p_preparation": boolean,"p_status": string }; Returns: Json
                           },
"resolve_order_requirements_exact":
{ Args: { "p_expected_order_version": number,"p_order_id": string }; Returns: Json
                           },
"resolve_order_snapshot_exact":
{ Args: { "p_missing_from_pos"?: boolean,"p_preparation_mode"?: boolean,"p_snapshot_id": number }; Returns: Json
                           },
"resolve_shift_id":
{ Args: { "p_at": string }; Returns: string
                           },
"resolve_source_class":
{ Args: { "p_at": string,"p_fallback_bucket": string,"p_fallback_reason": string,"p_fallback_report": string,"p_item_id": string,"p_movement_id": number,"p_pos": number,"p_source_id": string,"p_source_kind": string }; Returns: {
              "bucket": string,"report_class": string,"waste_reason": string
            }[]
                           },
"resolve_unit_code":
{ Args: { "p_unit": string }; Returns: string
                           },
"restatement_window_start":
{ Args: { "p_at"?: string }; Returns: string
                           },
"retire_movement_bases":
{ Args: { "p_cause": string,"p_confirm": boolean,"p_movement_ids": (number)[] }; Returns: (number)[]
                           },
"retire_movements":
{ Args: { "p_cause": string,"p_movement_ids": (number)[] }; Returns: (number)[]
                           },
"retry_accounting_work":
{ Args: { "p_order_id": string }; Returns: Json
                           },
"revision_entry":
{ Args: { "p_closed_bucket": string,"p_movement_type": Database["app"]['Enums']["movement_type"],"p_posting_bucket": string,"p_split_amount": number,"p_split_bucket": string,"p_target_closed_bucket": string,"p_target_type": Database["app"]['Enums']["movement_type"],"p_total_cost": number }; Returns: {
              "amount": number,"bucket": string,"is_closed": boolean
            }[]
                           },
"round_order_requirements":
{ Args: { "p_exact": Json }; Returns: Json
                           },
"run_accounting_work":
{ Args: { "p_attempt_id": string,"p_limit": number,"p_order_id"?: string,"p_work_generation"?: number }; Returns: Json
                           },
"schedule_token":
{ Args: { "p_family": string,"p_item_id": string,"p_unit_code": string }; Returns: string
                           },
"seed_order_recognized":
{ Args: { "p_order_id": string }; Returns: undefined
                           },
"set_base_packaging":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_policy": Json,"p_pos_item_id": string,"p_reason": string,"p_request_id": string,"p_size_key": Json }; Returns: Json
                           },
"set_expense_category_active":
{ Args: { "p_active": boolean,"p_id": string }; Returns: undefined
                           },
"set_item_conversion":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_factor": number,"p_item_id": string,"p_reason": string,"p_request_id": string,"p_unit_code": string }; Returns: Json
                           },
"set_item_loss":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_item_id": string,"p_loss_pct": number,"p_reason": string,"p_request_id": string }; Returns: Json
                           },
"set_item_opening_price":
{ Args: { "p_expected_current_id": string,"p_item_id": string,"p_request_id": string,"p_unit_cost": number,"p_zero_cost_reason": string }; Returns: Json
                           } |
{ Args: { "p_expected_current_id": string,"p_expected_identity": string,"p_item_id": string,"p_request_id": string,"p_unit_cost": number,"p_zero_cost_reason": string }; Returns: Json
                           },
"set_month_expense_complete":
{ Args: { "p_complete": boolean,"p_month": string }; Returns: undefined
                           },
"set_order_disposition":
{ Args: { "p_decision": string,"p_order_id": string,"p_reason": string,"p_request_id": string,"p_returned": Json,"p_token": string }; Returns: Json
                           },
"set_order_type_packaging":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_order_type": string,"p_policy": Json,"p_reason": string,"p_request_id": string }; Returns: Json
                           },
"set_pos_base_mapping":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_pos_item_id": string,"p_reason": string,"p_request_id": string,"p_size_key": Json,"p_target": Json }; Returns: Json
                           },
"set_pos_exception":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_exception_reason": string,"p_expected_token": string,"p_pos_item_id": string,"p_reason": string,"p_request_id": string,"p_size_key": Json }; Returns: Json
                           },
"set_pos_option_mapping":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_option_value": string,"p_pos_item_id": string,"p_reason": string,"p_request_id": string,"p_scope": string,"p_size_key": Json,"p_target": Json }; Returns: Json
                           },
"set_pos_option_policy":
{ Args: { "p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_policy": string,"p_pos_item_id": string,"p_reason": string,"p_request_id": string,"p_size_key": Json }; Returns: Json
                           },
"set_recipe_version":
{ Args: { "p_batch_qty": number,"p_batch_unit": string,"p_effective_from": string,"p_effective_to": string,"p_expected_token": string,"p_lines": Json,"p_reason": string,"p_recipe_id": string,"p_request_id": string }; Returns: Json
                           },
"settle_count_anchors":
{ Args: { "p_cause": string,"p_item_ids": (string)[] }; Returns: undefined
                           },
"settlement_movement_piece":
{ Args: { "p_movement_id": number }; Returns: {
              "count_id": string | null,
"count_line_no": number | null,
"created_at": string,
"event_position": number,
"id": number,
"initial_bucket": string,
"initial_report_class": string | null,
"initial_waste_reason": string | null,
"item_id": string,
"movement_id": number | null,
"occurred_at": string,
"ord_class": number,
"origin_kind": string,
"piece_position": number,
"source_id": string,
"source_kind": string,
"tie_breaker": number
            }
                          SetofOptions: {
        from: "*"
        to: "accounting_piece_keys"
        isOneToOne: true
        isSetofReturn: false
      } },
"settlement_replay_has_exact_identity":
{ Args: { "p_deficit": number,"p_inflow": number }; Returns: boolean
                           },
"settlement_slice":
{ Args: { "p_done_qty": number,"p_event_qty": number,"p_event_value": number,"p_receipt_qty": number,"p_receipt_value": number,"p_uncovered_qty": number }; Returns: {
              "inflow_value": number,"provisional_value": number,"quantity": number
            }[]
                           },
"shift_for_target":
{ Args: { "p_movement_id": number }; Returns: string
                           },
"shift_page_order_coverage":
{ Args: { "p_opening": string,"p_shift_ids": (string)[] }; Returns: Json
                           },
"sort_family_ids":
{ Args: { "p_item_id": string }; Returns: (string)[]
                           },
"source_closed_items":
{ Args: { "p_movement_ids": (number)[],"p_posted_at": string,"p_source_id": string,"p_source_kind": string }; Returns: (string)[]
                           },
"source_entry_end":
{ Args: { "p_item_id": string,"p_movement_id": number,"p_source_id": string,"p_source_kind": string }; Returns: number
                           },
"source_movement_is_living":
{ Args: { "p_item_id": string,"p_movement_id": number,"p_source_id": string,"p_source_kind": string }; Returns: boolean
                           },
"source_recognized_vector":
{ Args: { "p_source_id": string,"p_source_kind": string }; Returns: Json
                           },
"source_unwind_effects":
{ Args: { "p_item_ids": (string)[],"p_retired_ids": (number)[],"p_source_id": string,"p_source_kind": string }; Returns: {
              "effect_id": number,"effect_kind": string,"effective_at": string
            }[]
                           },
"split_money":
{ Args: { "p_total": number,"p_weights": (number)[] }; Returns: (number)[]
                           },
"spread_open_events":
{ Args: { "p_piece_ids": (number)[] }; Returns: (number)[]
                           },
"spread_recompute_item":
{ Args: { "p_item_id": string }; Returns: undefined
                           },
"standing_position":
{ Args: { "p_item_id": string,"p_movement_ids": (number)[] }; Returns: number
                           },
"start_pos_sync_period":
{ Args: { "p_client_start_id": string,"p_full"?: boolean }; Returns: Json
                           },
"start_pos_sync_run":
{ Args: { "p_mode": string }; Returns: number
                           },
"stock_count_derivation_detail":
{ Args: { "p_count_id": string }; Returns: Json
                           },
"suggest_pos_mappings":
{ Args: { "p_name": string }; Returns: Json
                           },
"sync_coverage_covers_shift":
{ Args: { "p_applied": boolean,"p_from": string,"p_kind": string,"p_legacy": boolean,"p_opened_at": string,"p_presented": (string)[],"p_scope_shifts": (string)[],"p_shift_id": string }; Returns: boolean
                           },
"test_clock_pin":
{ Args: Record<PropertyKey, never>; Returns: string
                           },
"text_has_long_digit_run":
{ Args: { "p_text": string }; Returns: boolean
                           },
"unwind_source_effects":
{ Args: { "p_item_ids": (string)[],"p_retire_batch": string,"p_retired_ids": (number)[],"p_source_id": string,"p_source_kind": string,"p_waste_chain": string }; Returns: undefined
                           },
"update_recipe":
{ Args: { "p_active": boolean,"p_expected_active": boolean,"p_expected_name": string,"p_name": string,"p_recipe_id": string,"p_request_id": string }; Returns: Json
                           },
"update_unit_conversion":
{ Args: { "p_expected_base_unit": string,"p_expected_factor": number,"p_factor": number,"p_item_id": string,"p_unit": string }; Returns: undefined
                           },
"validate_accounting_posting":
{ Args: { "p_run_id": number }; Returns: undefined
                           },
"void_expense_entry":
{ Args: { "p_id": string,"p_reason": string,"p_request_id": string }; Returns: string
                           },
"wake_closed_cost_basis":
{ Args: { "p_cause": string,"p_item_id": string }; Returns: undefined
                           },
"waste_document_root":
{ Args: { "p_document_id": number }; Returns: number
                           },
"waste_piece_root":
{ Args: { "p_movement_id": number }; Returns: number
                           },
"work_waits":
{ Args: { "p_result": Json }; Returns: boolean
                           }
          }
          Enums: {
            "movement_type": "opening"|"purchase"|"sort_out"|"sort_in"|"sort_loss"|"sale"|"sale_reversal"|"waste"|"count_adjustment"|"cost_adjustment"|"waste_reversal"|"count_compensation"|"closed_period"
          }
          CompositeTypes: {
            [_ in never]: never
          }
        },"public": {
          Tables: {
            [_ in never]: never
          }
          Views: {
            [_ in never]: never
          }
          Functions: {
            [_ in never]: never
          }
          Enums: {
            [_ in never]: never
          }
          CompositeTypes: {
            [_ in never]: never
          }
        }
}

type DatabaseWithoutInternals = Omit<Database, '__InternalSupabase'>

type DefaultSchema = DatabaseWithoutInternals[Extract<keyof Database, "public">]

export type Tables<
  DefaultSchemaTableNameOrOptions extends
    | keyof (DefaultSchema["Tables"] & DefaultSchema["Views"])
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof (DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"] &
        DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Views"])
    : never = never
> = DefaultSchemaTableNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? (DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"] &
      DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Views"])[TableName] extends {
      Row: infer R
    }
    ? R
    : never
  : DefaultSchemaTableNameOrOptions extends keyof (DefaultSchema["Tables"] & DefaultSchema["Views"])
  ? (DefaultSchema["Tables"] & DefaultSchema["Views"])[DefaultSchemaTableNameOrOptions] extends {
      Row: infer R
    }
    ? R
    : never
  : never

export type TablesInsert<
  DefaultSchemaTableNameOrOptions extends
    | keyof DefaultSchema["Tables"]
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"]
    : never = never
> = DefaultSchemaTableNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"][TableName] extends {
      Insert: infer I
    }
    ? I
    : never
  : DefaultSchemaTableNameOrOptions extends keyof DefaultSchema["Tables"]
  ? DefaultSchema["Tables"][DefaultSchemaTableNameOrOptions] extends {
      Insert: infer I
    }
    ? I
    : never
  : never

export type TablesUpdate<
  DefaultSchemaTableNameOrOptions extends
    | keyof DefaultSchema["Tables"]
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"]
    : never = never
> = DefaultSchemaTableNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"][TableName] extends {
      Update: infer U
    }
    ? U
    : never
  : DefaultSchemaTableNameOrOptions extends keyof DefaultSchema["Tables"]
  ? DefaultSchema["Tables"][DefaultSchemaTableNameOrOptions] extends {
      Update: infer U
    }
    ? U
    : never
  : never

export type Enums<
  DefaultSchemaEnumNameOrOptions extends
    | keyof DefaultSchema["Enums"]
    | { schema: keyof DatabaseWithoutInternals },
  EnumName extends DefaultSchemaEnumNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaEnumNameOrOptions["schema"]]["Enums"]
    : never = never
> = DefaultSchemaEnumNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[DefaultSchemaEnumNameOrOptions["schema"]]["Enums"][EnumName]
  : DefaultSchemaEnumNameOrOptions extends keyof DefaultSchema["Enums"]
  ? DefaultSchema["Enums"][DefaultSchemaEnumNameOrOptions]
  : never

export type CompositeTypes<
  PublicCompositeTypeNameOrOptions extends
    | keyof DefaultSchema["CompositeTypes"]
    | { schema: keyof DatabaseWithoutInternals },
  CompositeTypeName extends PublicCompositeTypeNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[PublicCompositeTypeNameOrOptions["schema"]]["CompositeTypes"]
    : never = never
> = PublicCompositeTypeNameOrOptions extends { schema: keyof DatabaseWithoutInternals }
  ? DatabaseWithoutInternals[PublicCompositeTypeNameOrOptions["schema"]]["CompositeTypes"][CompositeTypeName]
  : PublicCompositeTypeNameOrOptions extends keyof DefaultSchema["CompositeTypes"]
  ? DefaultSchema["CompositeTypes"][PublicCompositeTypeNameOrOptions]
  : never

export const Constants = {
  "app": {
          Enums: {
            "movement_type": ["opening", "purchase", "sort_out", "sort_in", "sort_loss", "sale", "sale_reversal", "waste", "count_adjustment", "cost_adjustment", "waste_reversal", "count_compensation", "closed_period"]
          }
        },"public": {
          Enums: {
            
          }
        }
} as const
