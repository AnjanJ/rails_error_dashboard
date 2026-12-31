# frozen_string_literal: true

namespace :rails_error_dashboard do
  desc "Verify Rails Error Dashboard setup (database, tables, configuration)"
  task verify: :environment do
    puts "\n" + "=" * 70
    puts "  RAILS ERROR DASHBOARD - SETUP VERIFICATION"
    puts "=" * 70

    checks_passed = 0
    checks_failed = 0
    warnings = 0

    # 1. Configuration check
    print "\n  Checking configuration... "
    config = RailsErrorDashboard.configuration
    begin
      config.validate!
      puts "OK"
      checks_passed += 1
    rescue RailsErrorDashboard::ConfigurationError => e
      puts "FAILED"
      puts "    Error: #{e.message}"
      checks_failed += 1
    end

    # 2. Database mode
    print "  Database mode... "
    if config.use_separate_database
      db_name = config.database || :error_dashboard
      puts "SEPARATE (key: #{db_name})"
    else
      puts "SHARED (using primary database)"
    end
    checks_passed += 1

    # 2b. Separate database: the database.yml entry for this environment. Without
    # it the engine skips connects_to and RED uses the main database, which
    # usually has no RED tables, so nothing is recorded.
    if config.use_separate_database
      print "  Error database entry... "
      db_name = config.database || :error_dashboard
      if config.separate_database_entry?
        puts "OK"
        checks_passed += 1
      else
        puts "FAILED"
        puts "    config/database.yml has no '#{db_name}' entry for the '#{Rails.env}' environment."
        puts "    RED is using the main database instead, so errors are not recorded in the error database."
        puts "    Add '#{db_name}:' under '#{Rails.env}:' with migrations_paths: db/error_dashboard_migrate"
        puts "    (see docs/guides/DATABASE_OPTIONS.md), then restart."
        checks_failed += 1
      end
    end

    # 3. Database connection
    print "  Database connection... "
    begin
      RailsErrorDashboard::ErrorLogsRecord.connection.active?
      adapter = RailsErrorDashboard::ErrorLogsRecord.connection.adapter_name
      puts "OK (#{adapter})"
      checks_passed += 1
    rescue => e
      puts "FAILED"
      puts "    Error: #{e.message}"
      if config.use_separate_database
        db_name = config.database || :error_dashboard
        puts "    Hint: Make sure '#{db_name}:' is configured in config/database.yml"
        puts "    Hint: Run 'rails db:create:#{db_name}' to create the database"
      end
      checks_failed += 1
    end

    # 3b. MySQL only: named-zone conversion needs the server's time zone
    # tables; without them groupdate (charts, baselines) raises.
    begin
      conn = RailsErrorDashboard::ErrorLogsRecord.connection
      if conn.adapter_name.match?(/mysql|trilogy/i)
        print "  MySQL time zone tables... "
        zone = (Time.zone || ActiveSupport::TimeZone["UTC"]).tzinfo.name
        converted = conn.select_value("SELECT CONVERT_TZ(NOW(), '+00:00', #{conn.quote(zone)})")
        if converted.nil?
          puts "MISSING"
          puts "    CONVERT_TZ to '#{zone}' returned NULL: the server has no time zone tables,"
          puts "    so the dashboard's time-bucketed charts and baselines will raise."
          puts "    Fix (on the MySQL server): mysql_tzinfo_to_sql /usr/share/zoneinfo | mysql -u root mysql"
          puts "    See docs/guides/DATABASE_OPTIONS.md (MySQL)."
          warnings += 1
        else
          puts "OK (#{zone})"
          checks_passed += 1
        end
      end
    rescue => e
      puts "SKIPPED (#{e.message.truncate(60)})"
    end

    # 4. Tables check
    print "  Required tables... "
    required_tables = %w[
      rails_error_dashboard_applications
      rails_error_dashboard_error_logs
      rails_error_dashboard_error_occurrences
      rails_error_dashboard_error_comments
      rails_error_dashboard_error_baselines
      rails_error_dashboard_cascade_patterns
    ]

    begin
      conn = RailsErrorDashboard::ErrorLogsRecord.connection
      existing = required_tables.select { |t| conn.table_exists?(t) }
      missing = required_tables - existing

      if missing.empty?
        puts "OK (#{existing.size} tables found)"
        checks_passed += 1
      else
        puts "INCOMPLETE"
        missing.each { |t| puts "    Missing: #{t}" }
        if config.use_separate_database
          db_name = config.database || :error_dashboard
          puts "    Hint: Run 'rails db:migrate:#{db_name}'"
        else
          puts "    Hint: Run 'rails db:migrate'"
        end
        checks_failed += 1
      end
    rescue => e
      puts "SKIPPED (no connection)"
    end

    # 5. Application registration
    print "  Application registration... "
    begin
      app_name = RailsErrorDashboard.resolved_application_name

      current_app = RailsErrorDashboard::Application.find_by(name: app_name)
      if current_app
        puts "OK"
        puts "    This app: \"#{app_name}\" (ID: #{current_app.id})"
        checks_passed += 1
      else
        puts "PENDING"
        puts "    App \"#{app_name}\" will be registered on first error"
        warnings += 1
      end

      # List other registered apps
      all_apps = RailsErrorDashboard::Application.order(:name).pluck(:name, :id)
      other_apps = all_apps.reject { |name, _| name == app_name }
      if other_apps.any?
        puts "    Other apps in this database:"
        other_apps.each { |name, id| puts "      - \"#{name}\" (ID: #{id})" }
      end
    rescue => e
      puts "SKIPPED (#{e.message.truncate(60)})"
    end

    # 6. Error count
    print "  Error data... "
    begin
      total = RailsErrorDashboard::ErrorLog.count
      unresolved = RailsErrorDashboard::ErrorLog.where(resolved: false).count
      puts "#{total} total errors (#{unresolved} unresolved)"
      checks_passed += 1
    rescue => e
      puts "SKIPPED (#{e.message.truncate(60)})"
    end

    # 7. Data retention check
    print "  Data retention... "
    if config.retention_days.present?
      puts "OK (#{config.retention_days} days)"
      checks_passed += 1
    else
      if Rails.env.production?
        puts "WARNING - no retention policy (errors kept forever)"
        warnings += 1
      else
        puts "OK (no limit - set retention_days for production)"
        checks_passed += 1
      end
    end

    # 8. Authentication check
    print "  Authentication... "
    if config.authenticate_with
      puts "OK (custom authentication)"
      checks_passed += 1
    elsif (problem = config.credentials_problem)
      # Same rule and environment allowlist as the boot check in validate!
      label = problem == :blank ? "blank credentials" : "default credentials"
      if config.refuse_default_credentials?
        puts "WARNING - #{label} outside development and test!"
        checks_failed += 1
      elsif problem == :blank
        # The login denies everyone on a blank credential, in every environment.
        puts "WARNING - #{label}: every login is denied"
        warnings += 1
      else
        puts "OK (#{label} - set ERROR_DASHBOARD_USER and ERROR_DASHBOARD_PASSWORD before deploying)"
        warnings += 1
      end
    elsif config.dashboard_password == RailsErrorDashboard::Configuration::DEFAULT_DASHBOARD_PASSWORD
      puts "OK (the published default password, set explicitly by ERROR_DASHBOARD_PASSWORD)"
      warnings += 1
    else
      puts "OK (custom credentials)"
      checks_passed += 1
    end

    # 9. Solid Queue config. A section with workers and no dispatchers runs no
    # dispatcher, so no delayed job ever runs, the app's own included; the
    # retired rails_error_dashboard:solid_queue generator wrote exactly that.
    # Checked whenever the file exists, not only when Solid Queue is the current
    # adapter or even loaded: Rails 8 sets it in production only, and verify
    # usually runs locally.
    queue_check = RailsErrorDashboard::Services::SolidQueueConfigCheck
    queue_config = queue_check.config_path(Rails.root)
    if queue_config.exist?
      print "  Solid Queue config... "
      environments = queue_check.app_environments(Rails.root).presence || [ Rails.env.to_s ]
      result = queue_check.call(queue_config, environments: environments)
      if result[:skipped]
        puts "SKIPPED (#{result[:skipped]})"
        warnings += 1
      elsif result[:problems].any?
        puts "FAILED"
        result[:problems].each { |problem| puts "    - #{problem}" }
        queue_check::FIX.each { |line| puts "    #{line}" }
        checks_failed += 1
      else
        puts "OK"
        checks_passed += 1
      end
    elsif defined?(SolidQueue)
      puts "  Solid Queue config... OK (no #{queue_config.basename}: Solid Queue's defaults, a \"*\" worker and a dispatcher, process RED's queues)"
      checks_passed += 1
    end

    # 10. json 3.0 breaks Rails before 8.1.4 and 7.2.4: dashboard pages return
    # 500 and captures can fail, with no error message. The bug is in Rails.
    json_version = Gem.loaded_specs["json"]&.version
    if json_version && json_version >= Gem::Version.new("3")
      print "  json gem... "
      rails_version = Gem::Version.new(Rails.version)
      series = rails_version.segments.first(2)
      json3_ok = (series == [ 8, 1 ] && rails_version >= Gem::Version.new("8.1.4")) ||
                 (series == [ 7, 2 ] && rails_version >= Gem::Version.new("7.2.4")) ||
                 (series <=> [ 8, 1 ]) == 1
      if json3_ok
        puts "OK (json #{json_version}, Rails #{Rails.version})"
        checks_passed += 1
      else
        puts "WARNING"
        puts "    json #{json_version} breaks Rails #{Rails.version} (fixed in Rails 8.1.4 and 7.2.4):"
        puts "    dashboard pages return 500 and errors can fail to be captured."
        puts "    Add gem \"json\", \"< 3\" to your Gemfile and run bundle update json, or upgrade Rails."
        warnings += 1
      end
    end

    # Summary
    puts "\n" + "-" * 70
    puts "  Results: #{checks_passed} passed, #{checks_failed} failed, #{warnings} warnings"

    if checks_failed > 0
      puts "  Status: NEEDS ATTENTION"
    elsif warnings > 0
      puts "  Status: OK (with warnings)"
    else
      puts "  Status: ALL GOOD"
    end

    puts "=" * 70 + "\n"
  end

  desc "List all registered applications with error counts"
  task list_applications: :environment do
    puts "\n" + "=" * 80
    puts "RAILS ERROR DASHBOARD - REGISTERED APPLICATIONS"
    puts "=" * 80

    # Use single SQL query with aggregates to avoid N+1 queries
    # This fetches all app data + error counts in one query instead of 6N queries
    apps = RailsErrorDashboard::Application
             .select("rails_error_dashboard_applications.*")
             .select("COUNT(rails_error_dashboard_error_logs.id) as total_errors")
             .select("COALESCE(SUM(CASE WHEN NOT rails_error_dashboard_error_logs.resolved THEN 1 ELSE 0 END), 0) as unresolved_errors")
             .joins("LEFT JOIN rails_error_dashboard_error_logs ON rails_error_dashboard_error_logs.application_id = rails_error_dashboard_applications.id")
             .group("rails_error_dashboard_applications.id")
             .order(:name)

    if apps.empty?
      puts "\nNo applications registered yet."
      puts "Applications are auto-registered when they log their first error."
      puts "\n" + "=" * 80 + "\n"
      next
    end

    puts "\n#{apps.length} application(s) registered:\n\n"

    # Calculate column widths using aggregated data (no additional queries)
    name_width = [ apps.map(&:name).map(&:length).max, 20 ].max
    total_width = [ apps.map(&:total_errors).map(&:to_s).map(&:length).max, 5 ].max
    unresolved_width = [ apps.map(&:unresolved_errors).map(&:to_s).map(&:length).max, 10 ].max

    # Print header
    printf "%-#{name_width}s  %#{total_width}s  %#{unresolved_width}s  %s\n",
           "APPLICATION", "TOTAL", "UNRESOLVED", "CREATED"
    puts "-" * 80

    # Print each application (total_errors and unresolved_errors are already loaded as attributes)
    apps.each do |app|
      printf "%-#{name_width}s  %#{total_width}d  %#{unresolved_width}d  %s\n",
             app.name,
             app.total_errors.to_i,
             app.unresolved_errors.to_i,
             app.created_at.strftime("%Y-%m-%d %H:%M")
    end

    puts "\n" + "=" * 80

    # Summary stats using already-loaded aggregates (no additional queries)
    total_errors = apps.sum(&:total_errors)
    total_unresolved = apps.sum(&:unresolved_errors)

    puts "\nSUMMARY:"
    puts "  Total Applications: #{apps.length}"
    puts "  Total Errors: #{total_errors}"
    puts "  Total Unresolved: #{total_unresolved}"
    puts "  Resolution Rate: #{total_errors.zero? ? 'N/A' : "#{((total_errors - total_unresolved).to_f / total_errors * 100).round(1)}%"}"

    puts "\n" + "=" * 80 + "\n"
  end

  desc "Backfill application_id for existing errors"
  task backfill_application: :environment do
    # APP_NAME overrides; otherwise the name capture files new errors under
    app_name = ENV["APP_NAME"].presence || RailsErrorDashboard.resolved_application_name

    puts "\n" + "=" * 80
    puts "RAILS ERROR DASHBOARD - BACKFILL APPLICATION"
    puts "=" * 80
    puts "\nApplication Name: #{app_name}"

    # Check if there are any errors without application
    orphaned_count = RailsErrorDashboard::ErrorLog.where(application_id: nil).count

    if orphaned_count.zero?
      puts "\n✓ No errors found without application_id"
      puts "  All errors are already associated with an application."
      puts "\n" + "=" * 80 + "\n"
      next
    end

    puts "Errors to backfill: #{orphaned_count}"

    # Find or create application
    app = RailsErrorDashboard::Application.write_transaction do
      RailsErrorDashboard::Application.find_or_create_by!(name: app_name) do |a|
        a.description = "Backfilled via rake task on #{Time.current.strftime('%Y-%m-%d %H:%M:%S')}"
      end
    end

    puts "Using application: #{app.name} (ID: #{app.id})"

    # Confirm before proceeding
    print "\nProceed with backfill? (y/N): "
    confirmation = $stdin.gets.to_s.chomp.downcase

    unless confirmation == "y" || confirmation == "yes"
      puts "\n✗ Backfill cancelled"
      puts "\n" + "=" * 80 + "\n"
      next
    end

    puts "\nBackfilling errors..."
    count = 0
    start_time = Time.current

    # One UPDATE for each batch of 1,000 rows, with a dot for each, not one a
    # row: every row takes the same application (hardening-1-0-rc2/REQ-98).
    # update_all, like the update_column it replaces, runs no callback and no
    # validation.
    RailsErrorDashboard::ErrorLog.where(application_id: nil).in_batches(of: 1000) do |batch|
      count += RailsErrorDashboard::ErrorLog.write_transaction(single_statement: true) do
        batch.update_all(application_id: app.id)
      end
      print "."
    end

    elapsed = (Time.current - start_time).round(2)

    puts "\n\n✓ Backfill complete!"
    puts "  Processed: #{count} errors"
    puts "  Time elapsed: #{elapsed} seconds"
    # A backfill that takes under 5 ms has an elapsed time of 0.0, and a rate of
    # Infinity can't be rounded: the task raised here, after its work was done.
    puts "  Rate: #{(count / elapsed).round(0)} errors/sec" if elapsed.positive?

    puts "\n" + "=" * 80 + "\n"
  end

  desc "Show application statistics and health metrics"
  task app_stats: :environment do
    app_id = ENV["APP_ID"]
    app_name = ENV["APP_NAME"]

    puts "\n" + "=" * 80
    puts "RAILS ERROR DASHBOARD - APPLICATION STATISTICS"
    puts "=" * 80

    # Find application
    app = if app_id
            RailsErrorDashboard::Application.find_by(id: app_id)
    elsif app_name
            RailsErrorDashboard::Application.find_by(name: app_name)
    else
            puts "\n✗ Please specify APP_ID or APP_NAME"
            puts "\nExamples:"
            puts "  rails rails_error_dashboard:app_stats APP_NAME='My App'"
            puts "  rails rails_error_dashboard:app_stats APP_ID=1"
            puts "\n" + "=" * 80 + "\n"
            next
    end

    unless app
      puts "\n✗ Application not found"
      puts "\n" + "=" * 80 + "\n"
      next
    end

    # Display application info
    puts "\nApplication: #{app.name}"
    puts "Created: #{app.created_at.strftime('%Y-%m-%d %H:%M')}"
    puts "Description: #{app.description || 'N/A'}"
    puts "\n" + "-" * 80

    # Error counts
    # Counted once each: the total is also what every platform's share is of,
    # and it was counted again for each platform printed
    # (hardening-1-0-rc2/REQ-98).
    errors = app.error_logs
    total = errors.count
    resolved = errors.resolved.count
    puts "\nERROR COUNTS:"
    puts "  Total: #{total}"
    puts "  Unresolved: #{errors.unresolved.count}"
    puts "  Resolved: #{resolved}"
    puts "  Resolution Rate: #{total.zero? ? 'N/A' : "#{(resolved.to_f / total * 100).round(1)}%"}"

    # Time-based stats
    puts "\nTIME-BASED STATS:"
    puts "  Last 24 hours: #{errors.where('occurred_at >= ?', 24.hours.ago).count}"
    puts "  Last 7 days: #{errors.where('occurred_at >= ?', 7.days.ago).count}"
    puts "  Last 30 days: #{errors.where('occurred_at >= ?', 30.days.ago).count}"

    # Top error types
    puts "\nTOP 5 ERROR TYPES:"
    top_errors = errors.group(:error_type).count.sort_by { |_, count| -count }.first(5)
    if top_errors.any?
      top_errors.each_with_index do |(error_type, count), index|
        puts "  #{index + 1}. #{error_type}: #{count}"
      end
    else
      puts "  No errors logged yet"
    end

    # Platform breakdown
    platforms = errors.group(:platform).count
    if platforms.any?
      puts "\nPLATFORM BREAKDOWN:"
      platforms.sort_by { |_, count| -count }.each do |platform, count|
        platform_name = platform || "Unknown"
        percentage = (count.to_f / total * 100).round(1)
        puts "  #{platform_name}: #{count} (#{percentage}%)"
      end
    end

    # Recent activity
    recent = errors.order(occurred_at: :desc).limit(5).to_a
    if recent.any?
      puts "\nRECENT ERRORS:"
      recent.each do |error|
        time_ago = Time.current - error.occurred_at
        time_str = if time_ago < 3600
                     "#{(time_ago / 60).to_i}m ago"
        elsif time_ago < 86400
                     "#{(time_ago / 3600).to_i}h ago"
        else
                     "#{(time_ago / 86400).to_i}d ago"
        end
        puts "  • #{error.error_type} (#{time_str}) - #{error.message.truncate(50)}"
      end
    end

    puts "\n" + "=" * 80 + "\n"
  end

  desc "Clean up old resolved errors"
  task cleanup_resolved: :environment do
    days = ENV["DAYS"]&.to_i || 90
    app_name = ENV["APP_NAME"]

    puts "\n" + "=" * 80
    puts "RAILS ERROR DASHBOARD - CLEANUP RESOLVED ERRORS"
    puts "=" * 80
    puts "\nCleaning up resolved errors older than #{days} days"

    scope = RailsErrorDashboard::ErrorLog.resolved
                                         .where("resolved_at < ?", days.days.ago)

    if app_name
      app = RailsErrorDashboard::Application.find_by(name: app_name)
      unless app
        puts "\n✗ Application '#{app_name}' not found"
        puts "\n" + "=" * 80 + "\n"
        next
      end
      scope = scope.where(application: app)
      puts "Filtering to application: #{app_name}"
    end

    count = scope.count

    if count.zero?
      puts "\n✓ No resolved errors found older than #{days} days"
      puts "\n" + "=" * 80 + "\n"
      next
    end

    puts "Found #{count} resolved errors to delete"

    # Confirm before proceeding
    print "\nProceed with deletion? (y/N): "
    confirmation = $stdin.gets.to_s.chomp.downcase

    unless confirmation == "y" || confirmation == "yes"
      puts "\n✗ Cleanup cancelled"
      puts "\n" + "=" * 80 + "\n"
      next
    end

    puts "\nDeleting errors..."
    start_time = Time.current
    # Dependents first, in batches: occurrences, comments and cascade patterns
    # hold foreign keys to the log, so a plain delete_all failed on them.
    deleted = RailsErrorDashboard::RetentionCleanupJob.delete_with_dependents(scope)
    # delete_all skips callbacks, and the stat cards are cached.
    RailsErrorDashboard::Services::AnalyticsCacheManager.clear
    elapsed = (Time.current - start_time).round(2)

    puts "\n✓ Cleanup complete!"
    puts "  Deleted: #{deleted} errors"
    puts "  Time elapsed: #{elapsed} seconds"

    puts "\n" + "=" * 80 + "\n"
  end

  desc "Capture diagnostic dump of current system state"
  task diagnostic_dump: :environment do
    unless RailsErrorDashboard.configuration.enable_diagnostic_dump
      puts "\n  Diagnostic dumps are not enabled."
      puts "  Set config.enable_diagnostic_dump = true in your initializer."
      next
    end

    # Held to its column as the dashboard's note is (ErrorsController::TEXT_LIMITS):
    # 255 on MySQL, no limit on PostgreSQL and SQLite. In English, as this
    # task's output is, and with a failing exit status, since nothing is saved.
    note = RailsErrorDashboard::Services::EncodingSanitizer.scrub(ENV["NOTE"])
    note_limit = RailsErrorDashboard::DiagnosticDump.columns_hash["note"]&.limit
    if note && note_limit && note.length > note_limit
      abort RailsErrorDashboard::I18nStore.translate(
        "red.flash.text_too_long.single",
        locale: "en",
        field: RailsErrorDashboard::I18nStore.translate("red.flash.text_too_long.fields.note", locale: "en"),
        limit: note_limit
      )
    end

    puts "\n" + "=" * 70
    puts "  RAILS ERROR DASHBOARD - DIAGNOSTIC DUMP"
    puts "=" * 70

    dump = RailsErrorDashboard::Services::DiagnosticDumpGenerator.call

    app = RailsErrorDashboard::Commands::FindOrCreateApplication.call

    RailsErrorDashboard::DiagnosticDump.write_transaction do
      RailsErrorDashboard::DiagnosticDump.create!(
        application_id: app.id,
        dump_data: dump.to_json,
        captured_at: Time.current,
        note: note
      )
    end

    puts "\n" + JSON.pretty_generate(dump)
    puts "\n  Diagnostic dump saved to database."
    puts "  Application: #{app.name}"
    puts "  Note: #{ENV['NOTE'] || '(none)'}"
    puts "\n" + "=" * 70 + "\n"
  end

  desc "Run retention cleanup (delete errors not seen for retention_days, old occurrences with occurrence_retention_days, hidden cascade patterns, and old diagnostic records)"
  task retention_cleanup: :environment do
    config = RailsErrorDashboard.configuration
    job_class = RailsErrorDashboard::RetentionCleanupJob

    puts "\n" + "=" * 80
    puts "RAILS ERROR DASHBOARD - RETENTION CLEANUP"
    puts "=" * 80

    if config.retention_days.blank? && config.occurrence_retention_days.blank?
      puts "\n  retention_days is not configured (set it in your initializer)"
    end

    # The job's own selections, so the numbers shown are the numbers deleted.
    # It finishes the claimed errors first, so an expired one of them is counted
    # there, and what goes with either isn't counted again.
    claimed = job_class.claimed_scope
    claimed_count = claimed.count
    going = claimed

    count = 0
    records = {}
    if config.retention_days.present?
      cutoff = config.retention_days.days.ago
      expired = job_class.expired_scope(cutoff)
      count = expired.where.not(id: claimed.select(:id)).count
      going = claimed.or(expired)

      puts "\n  Retention policy: #{config.retention_days} days"
      puts "  Cutoff date: #{cutoff.strftime('%Y-%m-%d %H:%M:%S')}"
      puts "  Errors to delete: #{count}"

      # What the job's cleanup_* methods delete, on their conditions: records
      # that aren't errors and expire by their own age
      # (hardening-1-0-rc2/REQ-167).
      gap_cutoff = [ cutoff, RailsErrorDashboard::Queries::DashboardStats::WIDEST_DISPLAYED_WINDOW.ago ].min
      records = {
        "Diagnostic dumps" => [ RailsErrorDashboard::DiagnosticDump, :captured_at, cutoff ],
        "Swallowed exceptions" => [ RailsErrorDashboard::SwallowedException, :period_hour, cutoff ],
        "Missing translations" => [ RailsErrorDashboard::MissingTranslation, :last_seen_at, cutoff ],
        "Rack Attack events" => ([ RailsErrorDashboard::RackAttackEvent, :period_hour, cutoff ] if config.enable_rack_attack_tracking),
        "Storm flush batches" => ([ RailsErrorDashboard::StormFlushBatch, :applied_at, cutoff ] if config.enable_storm_protection),
        "Event timing gaps" => [ RailsErrorDashboard::EventTimingGap, :covered_until, gap_cutoff ]
      }.transform_values do |model, column, before|
        # Retention may run before the host has migrated.
        model&.table_exists? ? model.where(column => (...before)) : RailsErrorDashboard::ErrorLog.none
      end
    end

    occurrence_count = 0
    if config.occurrence_retention_days.present?
      occurrence_cutoff = config.occurrence_retention_days.days.ago
      occurrence_count = job_class.expired_occurrences(occurrence_cutoff)
        .where.not(error_log_id: going.select(:id)).count

      puts "\n  Occurrence retention: #{config.occurrence_retention_days} days, for errors still live"
      puts "  Cutoff date: #{occurrence_cutoff.strftime('%Y-%m-%d %H:%M:%S')}"
      puts "  Occurrences to delete: #{occurrence_count}"
      puts "  Their events stay in the dashboard's counts"
    end

    # Whatever the two settings are (hardening-1-0-rc2/REQ-114, REQ-133).
    pattern_count = RailsErrorDashboard::Commands::DeleteCascadePatterns.hidden_scope
      .where.not(parent_error_id: going.select(:id))
      .where.not(child_error_id: going.select(:id)).count

    puts "\n  Unfinished deletes to finish: #{claimed_count}"
    puts "  Hidden cascade patterns to delete: #{pattern_count}"

    record_counts = records.transform_values(&:count)
    record_counts.each { |name, expired| puts "  #{name} to delete: #{expired}" }

    if [ count, occurrence_count, claimed_count, pattern_count, *record_counts.values ].all?(&:zero?)
      if config.occurrence_retention_days.present? || config.retention_days.blank?
        puts "\n  Nothing to delete"
      else
        puts "\n  No errors unseen for more than #{config.retention_days} days, and nothing else to delete"
      end
      puts "\n" + "=" * 80 + "\n"
      next
    end

    print "\n  Proceed with deletion? (y/N): "
    confirmation = $stdin.gets.to_s.chomp.downcase

    unless confirmation == "y" || confirmation == "yes"
      puts "\n  Cleanup cancelled"
      puts "\n" + "=" * 80 + "\n"
      next
    end

    puts "\n  Deleting..."
    start_time = Time.current
    job = job_class.new
    deleted = job.perform
    elapsed = (Time.current - start_time).round(2)

    puts "\n  Retention cleanup complete!"
    puts "  Deleted: #{deleted} errors" if config.retention_days.present? || claimed_count.positive?
    puts "  Deleted: #{job.occurrences_deleted} occurrences" if config.occurrence_retention_days.present?
    puts "  Deleted: #{job.hidden_patterns_deleted} hidden cascade patterns" if pattern_count.positive?
    # Counted again: the job logs a cleanup that fails, and goes on.
    record_counts.select { |_name, expired| expired.positive? }.each do |name, expired|
      puts "  Deleted: #{expired - records[name].count} #{name.downcase}"
    end
    puts "  Time elapsed: #{elapsed} seconds"

    puts "\n" + "=" * 80 + "\n"
  end

  desc "Repair rows stored with invalid UTF-8 or NUL bytes (run once after upgrading on SQLite/MySQL)"
  task scrub_invalid_encoding: :environment do
    puts "Scanning error logs and occurrences for invalid bytes..."
    result = RailsErrorDashboard::Commands::ScrubInvalidEncoding.call

    puts "  scanned:    #{result[:scanned]}"
    puts "  repaired:   #{result[:repaired]}"
    puts "  unreadable: #{result[:unreadable].size}"
    result[:unreadable].each { |row| puts "    - #{row}" }
  end

  desc "Backfill resolved_at for errors resolved through the status workflow (run once after upgrading)"
  task backfill_resolved_at: :environment do
    result = RailsErrorDashboard::Commands::BackfillResolvedAt.call

    puts "Backfilled resolved_at on #{result[:updated]} resolved error(s)."
    puts "MTTR now includes them, so expect the figure to rise to its true value." if result[:updated].positive?
  end

  desc "Replace raw session IDs stored on occurrences with keyed digests (idempotent)"
  task digest_session_ids: :environment do
    filter = RailsErrorDashboard::Services::SensitiveDataFilter
    prefix = filter::SESSION_DIGEST_PREFIX
    scope = RailsErrorDashboard::ErrorOccurrence
      .where.not(session_id: [ nil, "" ])
      .where("session_id NOT LIKE ? OR LENGTH(session_id) <> 35", "#{prefix}%")

    digested = 0
    failed = 0
    scope.in_batches(of: 1000) do |batch|
      # One UPDATE for each session in the batch, not one a row: a session's
      # occurrences take the same digest (hardening-1-0-rc2/REQ-98).
      batch.pluck(:id, :session_id).group_by(&:last).each do |raw, rows|
        digest = filter.digest_session_id(raw)
        next if digest == raw # already a digest that the SQL prefilter let through

        if digest
          digested += RailsErrorDashboard::ErrorOccurrence.write_transaction(single_statement: true) do
            RailsErrorDashboard::ErrorOccurrence.where(id: rows.map(&:first)).update_all(session_id: digest)
          end
        else
          failed += rows.size
        end
      end
    end

    puts "Session IDs digested: #{digested}"
    puts "Could not be digested (left unchanged): #{failed}" if failed.positive?
  end

  desc "Send error digest email (PERIOD=daily|weekly, APP_ID=optional)"
  task send_digest: :environment do
    period = ENV.fetch("PERIOD", "daily")
    app_id = ENV["APP_ID"]

    unless defined?(ActionMailer::Base)
      puts "A digest is an email, and this app doesn't load Action Mailer. Add `require \"action_mailer/railtie\"` to config/application.rb"
      next
    end

    unless RailsErrorDashboard.configuration.enable_scheduled_digests
      puts "Scheduled digests are not enabled. Set config.enable_scheduled_digests = true"
      next
    end

    recipients = RailsErrorDashboard.configuration.digest_recipients ||
                 RailsErrorDashboard.configuration.notification_email_recipients

    if recipients.blank?
      puts "No digest recipients configured. Set config.digest_recipients or config.notification_email_recipients"
      next
    end

    puts "Sending #{period} error digest to #{recipients.join(', ')}..."
    RailsErrorDashboard::ScheduledDigestJob.perform_later(
      period: period,
      application_id: app_id,
      locale: RailsErrorDashboard::ApplicationJob.enqueue_locale
    )
    puts "Digest job enqueued."
  end
end

# The old names, until 2.0: a crontab that calls one mustn't quietly stop. They
# have no desc, so `rake -T` lists only the new names.
namespace :error_dashboard do
  %w[
    verify list_applications backfill_application app_stats cleanup_resolved diagnostic_dump
    retention_cleanup scrub_invalid_encoding backfill_resolved_at digest_session_ids send_digest
  ].each do |name|
    task name => :environment do
      RailsErrorDashboard::Deprecation.warn(
        "rake:#{name}",
        "rake error_dashboard:#{name} is now rails_error_dashboard:#{name}. Update your scripts and cron entries. " \
        "The old name will be removed in 2.0.",
        stderr: true
      )
      Rake::Task["rails_error_dashboard:#{name}"].invoke
    end
  end
end
