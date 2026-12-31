# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

# Hand-maintained mirror of db/migrate for the SQLite test database (the CI
# PostgreSQL/MySQL rows build from the migrations instead). Kept loadable on
# every adapter: foreign-key columns are bigint like the ids they reference
# (MySQL rejects an int -> bigint FK), and the swallowed-exceptions strings
# carry the 250 limit the MySQL index-key migration leaves them with.
# bin/check-schema-parity compares this file with the migrations.
ActiveRecord::Schema[7.0].define(version: 2026_12_30_000001) do
  create_table "rails_error_dashboard_error_occurrence_contexts", force: :cascade do |t|
    t.bigint "error_occurrence_id", null: false
    t.bigint "error_log_id", null: false
    t.text "breadcrumbs"
    t.text "system_health"
    t.text "local_variables"
    t.text "instance_variables"
    t.datetime "created_at", null: false
    t.index [ "error_log_id" ], name: "index_red_occurrence_contexts_on_error_log"
    t.index [ "error_occurrence_id" ], name: "index_red_occurrence_contexts_on_occurrence", unique: true
  end

  create_table "rails_error_dashboard_missing_translations", force: :cascade do |t|
    t.string "locale", limit: 35, null: false
    t.string "translation_key", limit: 191, null: false
    t.string "source", limit: 250
    t.bigint "miss_count", default: 0, null: false
    t.datetime "first_seen_at", null: false
    t.datetime "last_seen_at", null: false
    t.bigint "application_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "last_seen_at" ], name: "index_red_missing_translations_on_last_seen_at"
    t.index [ "locale", "translation_key", "application_id" ], name: "index_red_missing_translations_upsert_key", unique: true
  end

  create_table "rails_error_dashboard_rack_attack_events", force: :cascade do |t|
    t.string "rule", limit: 250, null: false
    t.string "match_type", limit: 50, null: false
    t.string "discriminator", limit: 191
    t.string "path", limit: 191
    t.string "http_method", limit: 10
    t.string "user_agent", limit: 191
    t.datetime "period_hour", null: false
    t.integer "event_count", default: 0, null: false
    t.datetime "last_seen_at"
    t.bigint "application_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "application_id", "period_hour" ], name: "index_rack_attack_events_on_app_and_hour"
    t.index [ "period_hour" ], name: "index_rack_attack_events_on_period_hour"
    t.index [ "rule", "match_type", "discriminator", "path", "period_hour", "application_id" ], name: "index_rack_attack_events_upsert_key", unique: true
    t.index [ "rule", "period_hour" ], name: "index_rack_attack_events_on_rule_and_hour"
  end

  create_table "rails_error_dashboard_storm_flush_batches", force: :cascade do |t|
    t.string "digest", limit: 64, null: false
    t.integer "entry_count", default: 0, null: false
    t.bigint "occurrences_applied", default: 0, null: false
    t.datetime "applied_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "applied_at" ], name: "index_storm_flush_batches_on_applied_at"
    t.index [ "digest" ], name: "index_storm_flush_batches_on_digest", unique: true
  end

  create_table "rails_error_dashboard_event_timing_gaps", force: :cascade do |t|
    t.bigint "application_id"
    t.datetime "covered_from", null: false
    t.datetime "covered_until", null: false
    t.bigint "events_affected", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "covered_until" ], name: "index_red_timing_gaps_on_covered_until"
  end

  create_table "rails_error_dashboard_storm_events", force: :cascade do |t|
    t.datetime "started_at", null: false
    t.datetime "ended_at"
    t.integer "peak_rate_per_minute", default: 0
    t.boolean "reached_open", default: false
    t.bigint "events_total", default: 0
    t.bigint "events_counted_only", default: 0
    t.bigint "events_overflow", default: 0
    t.boolean "buckets_incomplete", default: false
    t.integer "fingerprints_affected", default: 0
    t.text "top_fingerprints"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "ended_at" ], name: "index_red_storm_events_on_ended_at"
    t.index [ "started_at" ], name: "index_red_storm_events_on_started_at"
  end

  create_table "rails_error_dashboard_applications", force: :cascade do |t|
    t.string "name", limit: 255, null: false
    t.text "description"
    t.datetime "created_at", precision: nil
    t.datetime "updated_at", precision: nil
    t.index [ "name" ], name: "index_rails_error_dashboard_applications_on_name", unique: true
  end

  create_table "rails_error_dashboard_diagnostic_dumps", force: :cascade do |t|
    t.bigint "application_id", null: false
    t.text "dump_data", null: false
    t.string "note"
    t.datetime "captured_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "application_id" ], name: "index_diagnostic_dumps_on_application_id"
    t.index [ "captured_at" ], name: "index_diagnostic_dumps_on_captured_at"
  end

  create_table "rails_error_dashboard_cascade_patterns", force: :cascade do |t|
    t.bigint "parent_error_id", null: false
    t.bigint "child_error_id", null: false
    t.integer "frequency", default: 1, null: false
    t.float "avg_delay_seconds"
    t.float "cascade_probability"
    t.datetime "last_detected_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "parent_occurrences", default: 0, null: false
    t.datetime "counted_until"
    t.index [ "cascade_probability" ], name: "index_cascade_patterns_on_probability"
    t.index [ "child_error_id" ], name: "index_cascade_patterns_on_child"
    t.index [ "parent_error_id", "child_error_id" ], name: "index_cascade_patterns_on_parent_and_child", unique: true
    t.index [ "parent_error_id" ], name: "index_cascade_patterns_on_parent"
  end

  create_table "rails_error_dashboard_error_baselines", force: :cascade do |t|
    t.string "error_type", null: false
    t.string "platform", null: false
    t.string "baseline_type", null: false
    t.datetime "period_start", null: false
    t.datetime "period_end", null: false
    t.integer "count", default: 0, null: false
    t.float "mean"
    t.float "std_dev"
    t.float "percentile_95"
    t.float "percentile_99"
    t.integer "sample_size", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "error_type", "platform", "baseline_type", "period_start" ], name: "index_error_baselines_on_type_platform_baseline_period"
    t.index [ "error_type", "platform" ], name: "index_error_baselines_on_error_type_and_platform"
    t.index [ "period_end" ], name: "index_error_baselines_on_period_end"
  end

  create_table "rails_error_dashboard_error_comments", force: :cascade do |t|
    t.bigint "error_log_id", null: false
    t.string "author_name", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "error_log_id", "created_at" ], name: "index_error_comments_on_error_and_time"
    t.index [ "error_log_id" ], name: "index_rails_error_dashboard_error_comments_on_error_log_id"
  end

  create_table "rails_error_dashboard_error_logs", force: :cascade do |t|
    t.string "error_type", null: false
    t.text "message", null: false
    t.text "backtrace"
    t.bigint "user_id"
    t.text "request_url"
    t.text "request_params"
    t.text "user_agent"
    t.string "ip_address"
    t.string "platform"
    t.string "environment", limit: 64
    t.boolean "resolved", default: false, null: false
    t.text "resolution_comment"
    t.string "resolution_reference"
    t.string "resolved_by_name"
    t.datetime "resolved_at"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "error_hash"
    t.datetime "first_seen_at"
    t.datetime "last_seen_at"
    t.integer "occurrence_count", default: 1, null: false
    t.string "controller_name"
    t.string "action_name"
    t.string "app_version"
    t.string "git_sha"
    t.integer "priority_score"
    t.float "similarity_score"
    t.string "backtrace_signature"
    t.string "status", default: "new"
    t.string "assigned_to"
    t.datetime "assigned_at"
    t.datetime "snoozed_until"
    t.integer "priority_level", default: 0
    t.boolean "muted", default: false, null: false
    t.datetime "muted_at"
    t.string "muted_by"
    t.string "muted_reason"
    t.string "external_issue_url"
    t.integer "external_issue_number"
    t.string "external_issue_provider", limit: 20
    t.string "external_issue_repo", limit: 255
    t.bigint "application_id", null: false
    t.text "exception_cause"
    t.string "http_method", limit: 10
    t.string "hostname", limit: 255
    t.string "content_type", limit: 100
    t.integer "request_duration_ms"
    t.text "environment_info"
    t.datetime "reopened_at"
    t.text "breadcrumbs"
    t.text "system_health"
    t.text "local_variables"
    t.text "instance_variables"
    t.string "group_window", limit: 10
    t.datetime "context_captured_at"
    t.string "context_fidelity", limit: 10
    t.datetime "last_notified_at"
    t.string "backtrace_source", limit: 10
    t.boolean "resolved_by_verified"
    t.boolean "muted_by_verified"
    t.index [ "app_version" ], name: "index_rails_error_dashboard_error_logs_on_app_version"
    t.index [ "application_id", "occurred_at" ], name: "index_error_logs_on_app_occurred"
    t.index [ "application_id", "resolved" ], name: "index_error_logs_on_app_resolved"
    t.index [ "application_id" ], name: "index_rails_error_dashboard_error_logs_on_application_id"
    t.index [ "backtrace_signature" ], name: "index_rails_error_dashboard_error_logs_on_backtrace_signature"
    t.index [ "controller_name", "action_name", "error_hash" ], name: "index_error_logs_on_controller_action_hash"
    t.index [ "error_hash", "resolved", "occurred_at" ], name: "index_error_logs_on_hash_resolved_occurred"
    t.index [ "external_issue_provider", "external_issue_number", "external_issue_repo" ], name: "index_error_logs_on_issue_identity"
    t.index [ "error_hash" ], name: "index_rails_error_dashboard_error_logs_on_error_hash"
    t.index [ "error_type", "occurred_at" ], name: "index_error_logs_on_error_type_and_occurred_at"
    t.index [ "error_type" ], name: "index_rails_error_dashboard_error_logs_on_error_type"
    t.index [ "first_seen_at" ], name: "index_rails_error_dashboard_error_logs_on_first_seen_at"
    t.index [ "git_sha" ], name: "index_rails_error_dashboard_error_logs_on_git_sha"
    t.index [ "last_seen_at" ], name: "index_rails_error_dashboard_error_logs_on_last_seen_at"
    t.index [ "occurred_at" ], name: "index_rails_error_dashboard_error_logs_on_occurred_at"
    t.index [ "occurrence_count" ], name: "index_rails_error_dashboard_error_logs_on_occurrence_count"
    t.index [ "platform", "occurred_at" ], name: "index_error_logs_on_platform_and_occurred_at"
    t.index [ "environment", "occurred_at" ], name: "index_error_logs_on_environment_and_occurred_at"
    t.index [ "platform" ], name: "index_rails_error_dashboard_error_logs_on_platform"
    t.index [ "priority_score" ], name: "index_rails_error_dashboard_error_logs_on_priority_score"
    t.index [ "app_version", "resolved", "occurred_at" ], name: "index_error_logs_on_version_resolution_time"
    t.index [ "assigned_to", "status", "occurred_at" ], name: "index_error_logs_on_assignment_workflow"
    t.index [ "muted" ], name: "index_rails_error_dashboard_error_logs_on_muted"
    t.index [ "platform", "status", "occurred_at" ], name: "index_error_logs_on_platform_status_time"
    t.index [ "priority_level", "resolved", "occurred_at" ], name: "index_error_logs_on_priority_resolution"
    t.index [ "resolved", "occurred_at" ], name: "index_error_logs_on_resolved_and_occurred_at"
    t.index [ "resolved" ], name: "index_rails_error_dashboard_error_logs_on_resolved"
    t.index [ "similarity_score" ], name: "index_rails_error_dashboard_error_logs_on_similarity_score"
    t.index [ "user_id" ], name: "index_rails_error_dashboard_error_logs_on_user_id"
    t.index "application_id, error_hash, COALESCE(environment,''), COALESCE(group_window,'')", name: "index_error_logs_on_group_identity", unique: true, where: "resolved = false"
  end

  create_table "rails_error_dashboard_swallowed_exceptions", force: :cascade do |t|
    t.string "exception_class", limit: 250, null: false
    t.string "raise_location", limit: 250, null: false
    t.string "rescue_location", limit: 250
    t.datetime "period_hour", null: false
    t.integer "raise_count", default: 0, null: false
    t.integer "rescue_count", default: 0, null: false
    t.datetime "last_seen_at"
    t.bigint "application_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "application_id", "period_hour" ], name: "index_swallowed_exceptions_on_app_and_hour"
    t.index [ "exception_class", "period_hour" ], name: "index_swallowed_exceptions_on_class_and_hour"
    t.index [ "exception_class", "raise_location", "rescue_location", "period_hour", "application_id" ], name: "index_swallowed_exceptions_upsert_key", unique: true
    t.index [ "period_hour" ], name: "index_swallowed_exceptions_on_period_hour"
  end

  create_table "rails_error_dashboard_error_occurrences", force: :cascade do |t|
    t.bigint "error_log_id", null: false
    t.datetime "occurred_at", null: false
    t.bigint "user_id"
    t.string "request_id"
    t.string "session_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "app_version"
    t.string "git_sha"
    t.string "capture_source", limit: 10
    t.index [ "app_version", "occurred_at" ], name: "index_error_occurrences_on_version_and_time"
    t.index [ "error_log_id" ], name: "index_error_occurrences_on_error_log"
    t.index [ "occurred_at", "error_log_id" ], name: "index_error_occurrences_on_time_and_error"
    t.index [ "request_id" ], name: "index_error_occurrences_on_request"
    t.index [ "user_id" ], name: "index_error_occurrences_on_user"
  end

  create_table "rails_error_dashboard_event_counts", force: :cascade do |t|
    t.bigint "error_log_id", null: false
    t.datetime "bucket_at", null: false
    t.bigint "count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "bucket_at" ], name: "index_red_event_counts_on_bucket_at"
    t.index [ "error_log_id", "bucket_at" ], name: "index_red_event_counts_on_group_and_bucket", unique: true
  end

  add_foreign_key "rails_error_dashboard_diagnostic_dumps", "rails_error_dashboard_applications", column: "application_id"
  add_foreign_key "rails_error_dashboard_cascade_patterns", "rails_error_dashboard_error_logs", column: "child_error_id"
  add_foreign_key "rails_error_dashboard_cascade_patterns", "rails_error_dashboard_error_logs", column: "parent_error_id"
  add_foreign_key "rails_error_dashboard_error_comments", "rails_error_dashboard_error_logs", column: "error_log_id"
  add_foreign_key "rails_error_dashboard_error_logs", "rails_error_dashboard_applications", column: "application_id"
  add_foreign_key "rails_error_dashboard_error_occurrences", "rails_error_dashboard_error_logs", column: "error_log_id"
end
