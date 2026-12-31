# frozen_string_literal: true

require "rails_helper"
require "prosopite"

# hardening-1-0-rc2/REQ-103. The guide tells a host that runs Prosopite or
# Bullet what to expect from RED, and names every statement RED repeats on
# purpose. A guide like that goes stale quietly: a method is renamed, a read is
# added to the capture, an allow path stops matching. So what it says is
# checked against the code, and the Prosopite setting it shows is run.
RSpec.describe "The guide for a host that runs Prosopite or Bullet" do
  root = RailsErrorDashboard::Engine.root
  guide = root.join("docs/guides/DATABASE_OPTIMIZATION.md").read
  heading = "## Running Prosopite or Bullet in Your App"
  section = guide[/^#{Regexp.escape(heading)}\n.*?(?=^## )/m].to_s

  # `Commands::FindOrIncrementError#find_unresolved`, with `#find_resolved`
  # after it in the same cell taking the same class.
  named_methods = section.lines.grep(/^\|/).flat_map do |row|
    owner = nil
    row.scan(/`((?:[A-Z]\w*::)*[A-Z]\w*)?([#.])(\w+[?!]?)`/).map do |constant, separator, name|
      owner = constant || owner
      [ owner, separator, name ]
    end
  end
  # Up to the bracket that closes the list, on a line of its own: a path may hold a bracket.
  allow_paths = section[/Prosopite\.allow_stack_paths = \[\n(.*?)^\]/m, 1].to_s.scan(/"([^"]+)"/).flatten

  # Where a named method is defined, relative to the gem's root.
  source_of = lambda do |(owner, separator, name)|
    constant = "RailsErrorDashboard::#{owner}".constantize
    method = separator == "#" ? constant.instance_method(name) : constant.method(name)
    Pathname(method.source_location.first).relative_path_from(root).to_s
  end

  it "has the section" do
    expect(section).to include("What RED Repeats on Purpose"), "#{heading} is missing from the guide"
  end

  it "names, for each statement RED repeats on purpose, a method that exists" do
    expect(named_methods.map { |owner, separator, name| "#{owner}#{separator}#{name}" }).to match_array(%w[
      Commands::FindOrCreateApplication#call
      Commands::FindOrIncrementError#find_wont_fix
      Commands::FindOrIncrementError#find_unresolved
      Commands::FindOrIncrementError#find_resolved
      Services::PriorityScoreCalculator.unique_users_affected
      Commands::RecordOccurrenceContext#trim
      Commands::FlushStormCounts#reconcile_entry_count
      Commands::FlushStormCounts#wont_fix_target
      Commands::FlushStormCounts#unresolved_target
      Commands::FlushStormCounts#known_groups
      Commands::FlushStormCounts#in_lock_order
      Queries::DeprecationWarnings#aggregated_deprecations
      Queries::NplusOneSummary#aggregated_patterns
      Queries::CacheHealthSummary#aggregated_entries
      Queries::ActionCableSummary#aggregated_channels
      Queries::ActiveStorageSummary#aggregated_services
      Queries::LlmHealthSummary#aggregated_models
      Queries::JobHealthSummary#aggregated_entries
      Queries::DatabaseHealthSummary#aggregated_entries
      RetentionCleanupJob.delete_with_dependents
      RetentionCleanupJob.delete_old_occurrences
      Commands::DeleteCascadePatterns.call
      Commands::BackfillResolvedAt#call
      Commands::BackfillEnvironments#call
      Commands::ScrubInvalidEncoding#scrub_model
      Services::BaselineCalculator#stored_baselines
      Services::BaselineCalculator#events_by_pair
      Services::CascadeDetector#each_slice
      Commands::UpsertCascadePattern#call
    ])
    named_methods.each { |named| expect { source_of.call(named) }.not_to raise_error, named.join }
  end

  describe "the Prosopite setting it shows" do
    it "is one the installed Prosopite has" do
      expect(Prosopite).to respond_to(:allow_stack_paths=)
    end

    it "allows the files the named methods are in, and no other file of the gem" do
      pattern = Regexp.union(allow_paths.map { |path| Regexp.new(path) })
      allowed = Dir[root.join("{lib,app}/**/*.rb")].select { |file| file.match?(pattern) }
                                                  .map { |file| Pathname(file).relative_path_from(root).to_s }

      expect(allow_paths.size).to eq(22)
      expect(allowed).to match_array(named_methods.map(&source_of).uniq)
    end

    # The rake tasks have no method to name: their file is matched where the
    # gem is checked out and where Bundler installs it, and nothing else of
    # the gem's is.
    it "allows the rake file wherever the gem is installed, and no other file of the gem" do
      rake = allow_paths.grep(/tasks/)
      pattern = Regexp.union(rake.map { |path| Regexp.new(path) })
      rake_file = root.join("lib/tasks/error_dashboard.rake").to_s
      # Where a host's frames put the file: a checkout of the repository, a
      # gem Bundler installed, a git source. Written out, because the folder
      # this suite runs in may have any name (a worktree's does not start
      # with rails_error_dashboard).
      inside = ->(file) { file.sub("#{root}/", "/") }
      others = (Dir[root.join("{lib,app}/**/*.{rb,rake}")] - [ rake_file ]).map(&inside)

      expect(rake.size).to eq(1)
      expect(File.exist?(rake_file)).to be(true)
      %w[
        /home/dev/rails_error_dashboard/lib/tasks/error_dashboard.rake
        /usr/local/bundle/gems/rails_error_dashboard-1.0.0/lib/tasks/error_dashboard.rake
        /usr/local/bundle/bundler/gems/rails_error_dashboard-0c9b42bef94d/lib/tasks/error_dashboard.rake
      ].each { |path| expect(path).to match(pattern) }
      expect(others.map { |file| "/home/dev/rails_error_dashboard#{file}" }.grep(pattern)).to eq([])
    end

    # Why the guide says not to allow the gem as a whole: Prosopite skips a
    # report when any frame of its call stack matches, and RED's middleware is
    # a frame of every request the host serves.
    it "leaves RED's middleware out, which `rails_error_dashboard` alone would not" do
      middleware = RailsErrorDashboard::Middleware::ErrorCatcher.instance_method(:call).source_location.first
      pattern = Regexp.union(allow_paths.map { |path| Regexp.new(path) })

      expect(middleware).not_to match(pattern)
      expect(middleware).to match(/rails_error_dashboard/)
      expect(section).to include("Don't allow `rails_error_dashboard` as a whole")
    end
  end

  describe "what it says a host will see" do
    let(:config) { RailsErrorDashboard.configuration }
    let(:log_error) { RailsErrorDashboard::Commands::LogError }

    before do
      config.async_logging = false
      config.sampling_rate = 1.0
      config.enable_system_health = true
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
      log_error.call(boom("warm_up"), {})
    end

    around do |example|
      allowed = Prosopite.allow_stack_paths
      example.run
    ensure
      Prosopite.allow_stack_paths = allowed
    end

    after { RailsErrorDashboard.reset_configuration! }

    def boom(name)
      raise ArgumentError, "guide #{name}"
    rescue => e
      e.set_backtrace([ "#{Rails.root}/app/models/#{name}.rb:1:in 'call'" ])
      e
    end

    # What Prosopite reports for a block, as the gem files its statements came from.
    def reported_from
      QueryGrowth.measure { yield }.n_plus_ones.flat_map do |notification|
        notification[:call_stack].map(&:to_s).grep(%r{/(?:lib/rails_error_dashboard/(?:commands|services|queries)|app/jobs/rails_error_dashboard)/})
                                 .first(1).map { |frame| frame[%r{rails_error_dashboard/(?:commands|services|queries)/\w+|jobs/rails_error_dashboard/\w+}] }
      end.uniq
    end

    it "gives Prosopite nothing to report for one capture" do
      expect(reported_from { log_error.call(boom("single"), { user_id: 42 }) }).to eq([])
    end

    it "gives it the named statements for two captures in one request, and nothing once the guide's paths are allowed" do
      # Two errors RED has not seen, from one line. Names without digits: the
      # fingerprint reads "first1" and "first2" as one error.
      twice = ->(tag) { %w[alpha beta].each { |name| log_error.call(boom("#{tag}_#{name}"), { user_id: 42 }) } }

      expect(reported_from { twice.call("first") }).to match_array(%w[
        rails_error_dashboard/commands/find_or_create_application
        rails_error_dashboard/commands/find_or_increment_error
        rails_error_dashboard/commands/record_occurrence_context
        rails_error_dashboard/services/priority_score_calculator
      ])

      Prosopite.allow_stack_paths = allow_paths
      expect(reported_from { twice.call("second") }).to eq([])
    end

    it "gives it a storm flush that reopens two groups, and nothing once the guide's paths are allowed" do
      flush = RailsErrorDashboard::Commands::FlushStormCounts
      now = Time.current.iso8601
      entries = Array.new(2) do |index|
        { "error_class" => "GuideStorm#{index}", "message" => "storm #{index}", "first_app_frame" => "app/models/storm#{index}.rb",
          "controller_name" => "c", "action_name" => "a", "count" => 2, "first_seen_at" => now, "last_seen_at" => now }
      end
      resolve_all = -> { RailsErrorDashboard::ErrorLog.where("error_type LIKE ?", "GuideStorm%").update_all(status: "resolved", resolved: true, resolved_at: Time.current) }
      flush.call(entries: entries)

      resolve_all.call
      expect(reported_from { flush.call(entries: entries, batch_id: "reopen-1") }).to eq(%w[rails_error_dashboard/commands/flush_storm_counts])

      resolve_all.call
      Prosopite.allow_stack_paths = allow_paths
      expect(reported_from { flush.call(entries: entries, batch_id: "reopen-2") }).to eq([])
    end

    # hardening-1-0-rc2/REQ-116 (T104): a flush past one chunk reads each
    # chunk's groups with the same statements, from the same lines.
    it "gives it a storm flush of three chunks, and nothing once the guide's paths are allowed" do
      stub_const("RailsErrorDashboard::Commands::FlushStormCounts::CHUNK_SIZE", 2)
      flush = RailsErrorDashboard::Commands::FlushStormCounts
      now = Time.current.iso8601
      entries = %w[alpha beta gamma delta epsilon zeta].map do |name|
        { "error_class" => "GuideChunk", "message" => "chunk #{name}", "first_app_frame" => "app/models/chunk.rb",
          "controller_name" => "c", "action_name" => "a", "count" => 2, "first_seen_at" => now, "last_seen_at" => now }
      end
      flush.call(entries: entries, batch_id: "chunks-seed")

      expect(reported_from { flush.call(entries: entries, batch_id: "chunks-1") }).to eq(%w[rails_error_dashboard/commands/flush_storm_counts])

      Prosopite.allow_stack_paths = allow_paths
      expect(reported_from { flush.call(entries: entries, batch_id: "chunks-2") }).to eq([])
    end

    # hardening-1-0-rc2/REQ-95, REQ-96, REQ-98, REQ-103 (T99). The batched
    # reads only show past the batch size: Rails' first batch is a statement
    # of its own, so Prosopite needs two more of the same, from one line.
    describe "past the batch size", type: :request do
      let(:application) { create(:application) }

      before do
        config.authenticate_with = -> { true }
        %i[enable_breadcrumbs enable_system_health enable_llm_observability enable_actioncable_tracking
           enable_activestorage_tracking].each { |flag| config.public_send("#{flag}=", true) }
      end

      # +count+ error groups in the window, each with a crumb of every kind a
      # page reads in its breadcrumbs, and a job queue and a pool in its system
      # health: a page reads only the errors that hold what it shows
      # (hardening-1-0-rc2/REQ-118).
      def seed_error_rows(count)
        now = Time.current
        crumbs = [
          { "c" => "deprecation", "m" => "old call", "meta" => { "caller" => "app/models/old.rb:1" } },
          *%w[sql cache action_cable active_storage llm].map { |category| { "c" => category, "m" => "a #{category} crumb" } }
        ].to_json
        health = { "job_queue" => { "adapter" => "sidekiq", "enqueued" => 1 }, "connection_pool" => { "size" => 5, "busy" => 1 } }.to_json
        rows = Array.new(count) do |index|
          { application_id: application.id, error_type: "PagedError", message: "paged #{index}", error_hash: "paged-#{index}",
            occurred_at: now - 1.hour, resolved: false, breadcrumbs: crumbs, system_health: health, created_at: now, updated_at: now }
        end
        RailsErrorDashboard::ErrorLog.insert_all(rows)
      end

      paged_pages = {
        "/errors/deprecations" => "rails_error_dashboard/queries/deprecation_warnings",
        "/errors/n_plus_one_summary" => "rails_error_dashboard/queries/n_plus_one_summary",
        "/errors/cache_health_summary" => "rails_error_dashboard/queries/cache_health_summary",
        "/errors/job_health_summary" => "rails_error_dashboard/queries/job_health_summary",
        "/errors/database_health_summary" => "rails_error_dashboard/queries/database_health_summary",
        "/errors/actioncable_health_summary" => "rails_error_dashboard/queries/action_cable_summary",
        "/errors/activestorage_health_summary" => "rails_error_dashboard/queries/active_storage_summary",
        "/errors/llm_health_summary" => "rails_error_dashboard/queries/llm_health_summary"
      }

      it "pages the eight pages' rows 500 at a time, counting every row, and reports nothing once the guide's paths are allowed" do
        seed_error_rows(1_001)
        expect(RailsErrorDashboard::Queries::DeprecationWarnings.call(30)[:deprecations].sum { |entry| entry[:count] }).to eq(1_001)

        paged_pages.each do |path, file|
          reported = reported_from { get "/error_dashboard#{path}" }
          expect(response).to have_http_status(:ok), path
          expect(reported).to eq([ file ]), path
        end

        Prosopite.allow_stack_paths = allow_paths
        paged_pages.each_key do |path|
          expect(reported_from { get "/error_dashboard#{path}" }).to eq([]), path
        end
      end

      it "deletes old occurrences 1,000 at a time, and reports nothing once the guide's paths are allowed" do
        job = RailsErrorDashboard::RetentionCleanupJob
        group = create(:error_log, application: application)
        old = 2.years.ago
        seed = lambda do
          RailsErrorDashboard::ErrorOccurrence.insert_all(Array.new(2_000) do
            { error_log_id: group.id, occurred_at: old, created_at: old, updated_at: old }
          end)
        end

        seed.call
        expect(reported_from { expect(job.delete_old_occurrences(1.year.ago)).to eq(2_000) })
          .to eq(%w[jobs/rails_error_dashboard/retention_cleanup_job])

        seed.call
        Prosopite.allow_stack_paths = allow_paths
        expect(reported_from { job.delete_old_occurrences(1.year.ago) }).to eq([])
      end

      # hardening-1-0-rc2/REQ-110
      it "stores cascade detection's pairs a chunk at a time, and reports nothing once the guide's paths are allowed" do
        stub_const("RailsErrorDashboard::Commands::UpsertCascadePattern::CHUNK_SIZE", 2)
        parent, *children = Array.new(7) { |index| create(:error_log, application: application, error_type: "Chunked#{index}") }
        3.times do |index|
          at = (index * 10 + 7).minutes.ago
          create(:error_occurrence, error_log: parent, occurred_at: at)
          # At one instant, so no child is another's.
          children.each { |child| create(:error_occurrence, error_log: child, occurred_at: at + 5.seconds) }
        end
        detecting = -> { RailsErrorDashboard::Services::CascadeDetector.call(lookback_hours: 1) }

        expect(reported_from { expect(detecting.call).to eq(detected: 6, updated: 0) })
          .to eq(%w[rails_error_dashboard/commands/upsert_cascade_pattern])

        # As if they had been counted an hour ago.
        RailsErrorDashboard::CascadePattern.update_all(counted_until: 66.minutes.ago)
        Prosopite.allow_stack_paths = allow_paths
        expect(reported_from { expect(detecting.call).to eq(detected: 0, updated: 6) }).to eq([])
      end

      # hardening-1-0-rc2/REQ-114
      it "deletes the hidden cascade patterns 1,000 at a time, and reports nothing once the guide's paths are allowed" do
        ids = Array.new(46) { |index| create(:error_log, application: application, error_type: "HiddenPair#{index}").id }
        old = 40.days.ago
        rows = ids.permutation(2).first(2_000).map do |parent_id, child_id|
          { parent_error_id: parent_id, child_error_id: child_id, frequency: 3, cascade_probability: 0.1,
            last_detected_at: old, created_at: old, updated_at: old }
        end
        deleting = -> { expect(RailsErrorDashboard::Commands::DeleteCascadePatterns.hidden).to eq(2_000) }

        RailsErrorDashboard::CascadePattern.insert_all(rows)
        expect(reported_from(&deleting)).to eq(%w[rails_error_dashboard/commands/delete_cascade_patterns])

        RailsErrorDashboard::CascadePattern.insert_all(rows)
        Prosopite.allow_stack_paths = allow_paths
        expect(reported_from(&deleting)).to eq([])
      end

      # hardening-1-0-rc2/REQ-109
      it "works the baselines out 50 error types at a time, and reports nothing once the guide's paths are allowed" do
        calculator = RailsErrorDashboard::Services::BaselineCalculator
        at = 9.days.ago
        # Two whole slices: a last one that is not full is yielded from another
        # frame, which Prosopite takes for another place.
        100.times do |index|
          group = create(:error_log, application: application, error_type: "SlicedError#{index}", platform: "Web", occurred_at: at)
          create(:error_occurrence, error_log: group, occurred_at: at)
        end

        expect(reported_from { expect(calculator.calculate_all_baselines).to eq(calculated: 300) })
          .to eq(%w[rails_error_dashboard/services/baseline_calculator])

        Prosopite.allow_stack_paths = allow_paths
        expect(reported_from { calculator.calculate_all_baselines }).to eq([])
      end

      # hardening-1-0-rc2/REQ-115
      it "reads cascade detection's lookback an hour at a time, and reports nothing once the guide's paths are allowed" do
        detector = RailsErrorDashboard::Services::CascadeDetector
        parent, child = %w[SlicedParent SlicedChild].map { |name| create(:error_log, application: application, error_type: name) }
        3.times do |index|
          at = (index * 40 + 30).minutes.ago
          create(:error_occurrence, error_log: parent, occurred_at: at)
          create(:error_occurrence, error_log: child, occurred_at: at + 5.seconds)
        end

        expect(reported_from { expect(detector.call(lookback_hours: 1)).to eq(detected: 0, updated: 0) }).to eq([])
        expect(reported_from { expect(detector.call(lookback_hours: 2)).to eq(detected: 1, updated: 0) })
          .to eq(%w[rails_error_dashboard/services/cascade_detector])

        Prosopite.allow_stack_paths = allow_paths
        expect(reported_from { detector.call(lookback_hours: 3) }).to eq([])
      end
    end
  end

  it "is linked from the troubleshooting page" do
    expect(root.join("docs/TROUBLESHOOTING.md").read)
      .to include("guides/DATABASE_OPTIMIZATION.md#running-prosopite-or-bullet-in-your-app")
  end
end
