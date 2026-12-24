# frozen_string_literal: true

# hardening-1-0-rc2/REQ-95. Data for the query-growth specs: at size N it holds
# N of everything a dashboard page counts, groups or lists.
#
#   - N error types on N platforms (N x N groups, two occurrences each), with
#     N app versions, N git SHAs and N user ids, spread over N applications
#   - on every group: breadcrumbs of each kind a summary page reads, a
#     system-health snapshot, and the three baselines
#   - 2N resolved groups, with resolution times that differ by platform, and
#     N boot errors
#   - N comments and 2N cascade patterns on the first group
#   - N rows in each side table: swallowed exceptions, missing translations,
#     Rack::Attack events, storm events, diagnostic dumps
#
# It only grows: `grow_to(5)` after `grow_to(2)` adds what size 5 has and size
# 2 lacks, inside the same example, so one example can measure a page at both.
class DashboardSeed
  include FactoryBot::Syntax::Methods

  PLATFORMS = %w[Web iOS Android API Worker Desktop Tablet Watch].freeze

  # The tables the seed writes, for the check that it really grew. Names, not
  # classes: this file is loaded before the test schema is built.
  MODELS = %w[
    Application ErrorLog ErrorOccurrence ErrorComment CascadePattern ErrorBaseline SwallowedException
    MissingTranslation RackAttackEvent StormEvent DiagnosticDump
  ].freeze

  attr_reader :size, :applications

  def initialize
    @size = 0
    @applications = []
    @groups = {}
    @now = Time.current
  end

  def grow_to(size)
    raise ArgumentError, "the seed only grows (#{@size} to #{size})" unless size > @size
    raise ArgumentError, "#{PLATFORMS.size} platforms at most" if size > PLATFORMS.size

    (@size...size).each { |index| @applications << create(:application, name: "SeedApp#{index}") }
    size.times do |type|
      size.times { |platform| @groups[[ type, platform ]] ||= group(type, platform) }
    end
    (@size...size).each { |index| rows_for(index) }

    @size = size
    self
  end

  # The group the error page is measured on: it carries the comments and the
  # cascade patterns.
  def first_error
    @groups.fetch([ 0, 0 ])
  end

  def first_occurrence
    first_error.error_occurrences.order(:id).first
  end

  # { table name => rows }
  def counts
    MODELS.to_h do |name|
      model = RailsErrorDashboard.const_get(name)
      [ model.table_name, model.count ]
    end
  end

  private

  # The application is picked from the ones that existed when this pair first
  # appeared, so growing the seed never moves an older group.
  def application_for(type, platform)
    @applications[(type + platform) % ([ type, platform ].max + 1)]
  end

  def group(type, platform)
    occurred_at = @now - (type * 7 + platform * 3).hours - 20.minutes
    log = create(:error_log,
                 application: application_for(type, platform),
                 error_type: "SeedError#{type}", platform: PLATFORMS[platform],
                 message: "seed #{type}/#{platform}", app_version: "1.#{type}.0", git_sha: sha(platform),
                 user_id: platform + 1, occurred_at: occurred_at, priority_level: 4,
                 breadcrumbs: breadcrumbs("#{type}#{platform}"), system_health: system_health(type + platform))
    2.times do |index|
      create(:error_occurrence, error_log: log, occurred_at: occurred_at + index.minutes,
                                app_version: log.app_version, git_sha: log.git_sha, user_id: log.user_id)
    end
    %w[hourly daily weekly].each do |kind|
      create(:error_baseline, error_type: log.error_type, platform: log.platform, baseline_type: kind)
    end
    log
  end

  def rows_for(index)
    application = @applications[index]
    partner = @groups.fetch(index.zero? ? [ 0, 1 ] : [ index, index ])

    # Two resolved groups a platform, with resolution times that are not round
    # numbers of hours and differ by platform.
    [ 3.days + (index * 17).minutes, 31.hours + (index * 7).minutes + 40.seconds ].each_with_index do |ago, nth|
      create(:error_log, :resolved, application: application, error_type: "SeedResolved#{index}",
                                    message: "seed resolved #{index}/#{nth}", platform: PLATFORMS[index],
                                    occurred_at: @now - ago, resolved_at: @now - 2.hours - (nth * 11).minutes,
                                    app_version: "1.#{index}.0", git_sha: sha(index), user_id: index + 1)
    end
    create(:error_log, application: application, platform: "boot_crash", error_type: "SeedBootError#{index}",
                       message: "expected file app/models/w#{index}.rb to define constant W#{index}",
                       occurrence_count: 2, first_seen_at: 1.day.ago, last_seen_at: 1.hour.ago, occurred_at: 1.hour.ago,
                       environment_info: { phase: "boot",
                                           boot: { file: "app/models/w#{index}.rb", constant: "W#{index}" } }.to_json)

    first_error.comments.create!(author_name: "seed#{index}", body: "comment #{index}")
    create(:cascade_pattern, parent_error: first_error, child_error: partner)
    create(:cascade_pattern, parent_error: partner, child_error: first_error)

    create(:swallowed_exception, application: application, exception_class: "SeedSwallowed#{index}Error",
                                 raise_location: "app/services/s#{index}.rb:42")
    RailsErrorDashboard::MissingTranslation.create!(
      locale: "en", translation_key: "seed.key#{index}", miss_count: 3, source: "app/views/x#{index}.erb",
      first_seen_at: 1.day.ago, last_seen_at: 1.hour.ago
    )
    RailsErrorDashboard::RackAttackEvent.create!(
      rule: "throttle#{index}", match_type: "throttle", discriminator: "1.2.3.#{index}", path: "/p#{index}",
      http_method: "GET", event_count: 5, period_hour: 1.day.ago.beginning_of_hour, last_seen_at: 1.day.ago
    )
    RailsErrorDashboard::StormEvent.create!(
      started_at: (index + 2).hours.ago, ended_at: (index + 1).hours.ago, peak_rate_per_minute: 4200,
      reached_open: true, events_counted_only: 48_231, events_overflow: 120, fingerprints_affected: 37,
      top_fingerprints: [ { "class" => "SeedStorm#{index}Error", "message" => "boom", "count" => 40_000 } ].to_json
    )
    RailsErrorDashboard::DiagnosticDump.create!(
      application: application, dump_data: { system_health: { thread_count: 10 + index } }.to_json,
      captured_at: (index + 1).hours.ago
    )
  end

  def sha(index)
    format("%07x", 0xabc000 + index)
  end

  # One breadcrumb of every kind a summary page reads, with values that differ
  # by group so each page has as many distinct entries as there are groups.
  def breadcrumbs(tag)
    [
      { "c" => "deprecation", "m" => "Deprecated call #{tag}", "meta" => { "caller" => "app/models/m#{tag}.rb:5" } },
      { "c" => "sql", "m" => %(SELECT "t#{tag}".* FROM "t#{tag}" WHERE "t#{tag}"."id" = 1), "d" => 1.0 },
      { "c" => "sql", "m" => %(SELECT "t#{tag}".* FROM "t#{tag}" WHERE "t#{tag}"."id" = 2), "d" => 1.0 },
      { "c" => "sql", "m" => %(SELECT "t#{tag}".* FROM "t#{tag}" WHERE "t#{tag}"."id" = 3), "d" => 1.0 },
      { "c" => "cache", "m" => "cache read: users/#{tag}", "d" => 0.5, "meta" => { "hit" => true } },
      { "c" => "cache", "m" => "cache read: posts/#{tag}", "d" => 1.0, "meta" => { "hit" => false } },
      { "c" => "action_cable", "m" => "perform_action: Chat#{tag}Channel",
        "meta" => { "channel" => "Chat#{tag}Channel", "event_type" => "perform_action", "action" => "speak" } },
      { "c" => "active_storage", "m" => "upload key#{tag} (disk#{tag})", "d" => 3.0,
        "meta" => { "service" => "disk#{tag}", "operation" => "upload", "key" => "key#{tag}" } },
      { "c" => "llm", "m" => "anthropic · model-#{tag}",
        "meta" => { "provider" => "anthropic", "model" => "model-#{tag}", "status" => "success",
                    "input_tokens" => 100, "output_tokens" => 50, "duration_ms" => 900, "cost_usd" => 0.01 } }
    ].to_json
  end

  def system_health(tag)
    {
      "job_queue" => { "adapter" => "sidekiq", "enqueued" => 10 + tag, "failed" => 3, "dead" => 1, "retry" => 1,
                       "workers" => 5 },
      "connection_pool" => { "size" => 10, "busy" => 8, "dead" => 1, "idle" => 1, "waiting" => 2 }
    }.to_json
  end
end
