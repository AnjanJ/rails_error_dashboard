# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-118. The breadcrumb and system-health pages ask the
# database for the rows that can hold what they show. A row that filter misses
# is an error the page silently leaves out, so the rows here are written by the
# code that writes them in a host: RED's own subscribers fill the trail, and
# every route a capture can take to the table stores it.
RSpec.describe "What the breadcrumb and system-health pages read" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:collector) { RailsErrorDashboard::Services::BreadcrumbCollector }
  let(:log_error) { RailsErrorDashboard::Commands::LogError }

  queries = RailsErrorDashboard::Queries
  # Each page's query, and the ids of the errors it shows.
  pages = {
    queries::DeprecationWarnings => ->(result) { result[:deprecations].flat_map { |entry| entry[:error_ids] } },
    queries::NplusOneSummary => ->(result) { result[:patterns].flat_map { |entry| entry[:error_ids] } },
    queries::CacheHealthSummary => ->(result) { result[:entries].map { |entry| entry[:error_id] } },
    queries::ActionCableSummary => ->(result) { result[:channels].flat_map { |entry| entry[:error_ids] } },
    queries::ActiveStorageSummary => ->(result) { result[:services].flat_map { |entry| entry[:error_ids] } },
    queries::LlmHealthSummary => ->(result) { result[:models].flat_map { |entry| entry[:error_ids] } },
    queries::JobHealthSummary => ->(result) { result[:entries].map { |entry| entry[:error_id] } },
    queries::DatabaseHealthSummary => ->(result) { result[:entries].map { |entry| entry[:error_id] } }
  }
  subscribers = [
    RailsErrorDashboard::Subscribers::BreadcrumbSubscriber, RailsErrorDashboard::Subscribers::ActionCableSubscriber,
    RailsErrorDashboard::Subscribers::ActiveStorageSubscriber, RailsErrorDashboard::Subscribers::LlmCallSubscriber
  ]

  # What a host does to leave each kind of crumb.
  events = {
    deprecation: lambda do
      ActiveSupport::Notifications.instrument("deprecation.rails", message: "old call", callstack: [ "app/models/old.rb:1" ])
    end,
    sql: -> { 3.times { |index| ActiveRecord::Base.connection.select_value("SELECT #{index + 1}") } },
    cache: -> { ActiveSupport::Cache::MemoryStore.new.read("users/1") },
    action_cable: lambda do
      ActiveSupport::Notifications.instrument("perform_action.action_cable", channel_class: "ChatChannel", action: "speak")
    end,
    active_storage: -> { ActiveSupport::Notifications.instrument("service_upload.active_storage", service: "Disk", key: "abc") },
    llm: -> { ActiveSupport::Notifications.instrument("red.llm_call", provider: "ollama", model: "llama", input_tokens: 12) },
    llm_tool: -> { ActiveSupport::Notifications.instrument("red.llm_tool_call", provider: "ollama", model: "llama", tool_name: "search") }
  }

  before do
    RailsErrorDashboard.reset_configuration!
    %i[enable_breadcrumbs enable_system_health enable_llm_observability enable_actioncable_tracking
       enable_activestorage_tracking].each { |flag| config.public_send("#{flag}=", true) }
    config.async_logging = false
    config.enable_storm_protection = false
    config.sampling_rate = 1.0
    config.system_health_queue_stats_cache_seconds = 0
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    stub_const("Sidekiq::Stats", Class.new do
      def enqueued = 5
      def processed = 100
      def failed = 2
      def dead_size = 1
      def scheduled_size = 3
      def retry_size = 0
      def workers_size = 4
    end)
    # A sync capture looks its application up in Rails.cache while the trail is
    # still open, which leaves a cache crumb of RED's own on every error here.
    application = create(:application)
    allow(RailsErrorDashboard::Application).to receive(:find_or_create_by_name).and_return(application)
    RailsErrorDashboard::Subscribers::BreadcrumbSubscriber.install_job_buffer!
    subscribers.each(&:subscribe!)
    collector.init_buffer
  end

  after do
    subscribers.each(&:unsubscribe!)
    collector.clear_buffer
    RailsErrorDashboard.reset_configuration!
  end

  def boom(name)
    StandardError.new("#{name} boom").tap do |error|
      error.set_backtrace([ "#{Rails.root}/app/models/#{name}.rb:1:in 'call'" ])
    end
  end

  def stored(name)
    RailsErrorDashboard::ErrorLog.find_by!(message: "#{name} boom")
  end

  # Leaves the crumbs of +kinds+ and captures an error, as a request does.
  define_method(:capture) do |name, *kinds|
    collector.init_buffer
    kinds.each { |kind| events.fetch(kind).call }
    log_error.call(boom(name))
    stored(name)
  end

  # How many error rows the block's statements return.
  def rows_read
    rows = 0
    count = lambda do |*, payload|
      rows += payload[:record_count] if payload[:class_name] == "RailsErrorDashboard::ErrorLog"
    end
    ActiveSupport::Notifications.subscribed(count, "instantiation.active_record") { yield }
    rows
  end

  describe "an error whose trail mixes every category (hardening-1-0-rc2/REQ-118)" do
    routes = {
      "a sync capture" => ->(spec, name) { spec.capture(name, *events.keys) },
      "an async capture" => lambda do |spec, name|
        spec.config.async_logging = true
        events.each_value(&:call)
        spec.log_error.call(spec.boom(name))
        spec.perform_enqueued_jobs
      end,
      # A queue adapter that keeps the arguments as plain JSON hands the worker
      # string keys all the way down.
      "an async capture whose arguments come back with string keys" => lambda do |spec, name|
        spec.config.async_logging = true
        events.each_value(&:call)
        spec.log_error.call(spec.boom(name))
        job = spec.enqueued_jobs.reverse.find { |entry| entry["job_class"] == "RailsErrorDashboard::AsyncErrorLoggingJob" }
        arguments = ActiveJob::Arguments.deserialize(job["arguments"]).map { |argument| JSON.parse(argument.to_json) }
        spec.expect(arguments.last["_serialized_breadcrumbs"].first.keys).to spec.include("c")
        RailsErrorDashboard::AsyncErrorLoggingJob.perform_now(*arguments)
      end,
      "a capture that waited for the host's transaction" => lambda do |spec, name|
        ActiveRecord::Base.transaction do
          events.each_value(&:call)
          spec.log_error.call(spec.boom(name))
          spec.expect(RailsErrorDashboard::ErrorLog.where(message: "#{name} boom")).to spec.be_empty
        end
      end,
      "a failing job's capture" => lambda do |spec, name|
        spec.collector.clear_buffer
        error = spec.boom(name)
        spec.stub_const("MixedTrailJob", Class.new(ActiveJob::Base) do
          define_method(:perform) do
            events.each_value(&:call)
            raise error
          end
        end)
        spec.expect {
          ActiveJob::Base.execute("job_class" => "MixedTrailJob", "job_id" => SecureRandom.uuid, "queue_name" => "default",
                                  "arguments" => [], "executions" => 0, "priority" => nil)
        }.to spec.raise_error(StandardError, error.message)
      end,
      # A known error's row takes the trail of its latest capture.
      "a repeat of an error stored without a trail" => lambda do |spec, name|
        first = spec.capture(name)
        spec.expect(first.breadcrumbs).to spec.be_nil
        spec.capture(name, *events.keys)
      end
    }

    routes.each do |route, write|
      it "is on all eight pages, with its values, after #{route}" do
        write.call(self, "mixed")
        error = stored("mixed")
        shown = pages.keys.to_h { |page| [ page, page.call(30).values.first ] }

        expect(shown[queries::DeprecationWarnings])
          .to match([ a_hash_including(message: "old call", source: "app/models/old.rb:1", count: 1, error_ids: [ error.id ]) ])
        expect(shown[queries::NplusOneSummary])
          .to include(a_hash_including(fingerprint: "SELECT ?", sample_query: "SELECT 1", count: 3, error_ids: [ error.id ]))
        expect(shown[queries::CacheHealthSummary])
          .to match([ a_hash_including(error_id: error.id, reads: 1, misses: 1, hit_rate: 0.0) ])
        expect(shown[queries::ActionCableSummary])
          .to match([ a_hash_including(channel: "ChatChannel", perform_count: 1, error_ids: [ error.id ]) ])
        expect(shown[queries::ActiveStorageSummary])
          .to match([ a_hash_including(service: "Disk", upload_count: 1, error_ids: [ error.id ]) ])
        expect(shown[queries::LlmHealthSummary])
          .to match([ a_hash_including(provider: "ollama", model: "llama", call_count: 1, tool_call_count: 1, avg_input_tokens: 12) ])
        expect(shown[queries::JobHealthSummary])
          .to match([ a_hash_including(error_id: error.id, adapter: "sidekiq", enqueued: 5, failed: 2, workers: 4) ])
        expect(shown[queries::DatabaseHealthSummary])
          .to match([ a_hash_including(error_id: error.id, size: be_positive) ])
      end
    end
  end

  describe "the errors that hold nothing a page shows (hardening-1-0-rc2/REQ-118)" do
    # Which of the captures below each page shows. It reads these and no other.
    breadcrumb_pages = {
      queries::DeprecationWarnings => %w[mixed deprecation],
      queries::NplusOneSummary => %w[mixed sql],
      queries::CacheHealthSummary => %w[mixed cache],
      queries::ActionCableSummary => %w[mixed action_cable],
      queries::ActiveStorageSummary => %w[mixed active_storage],
      queries::LlmHealthSummary => %w[mixed llm llm_tool]
    }

    breadcrumb_pages.each do |page, names|
      it "are not read by #{page.name.demodulize}" do
        capture("mixed", *events.keys)
        events.each_key { |kind| capture(kind.to_s, kind) }
        capture("bare")
        # "_" stands for any character in a LIKE pattern.
        %w[actionXcable activeXstorage llmXtool].each do |category|
          collector.init_buffer
          collector.add(category, "not RED's")
          log_error.call(boom(category))
        end
        # A category named in a crumb's text is not a crumb of that category.
        collector.init_buffer
        events.each_key { |kind| RailsErrorDashboard.add_breadcrumb(%(looked at {"c":"#{kind}"})) }
        log_error.call(boom("quoted"))

        shown = nil
        read = rows_read { shown = pages.fetch(page).call(page.call(30)) }

        expect(shown.uniq).to match_array(names.map { |name| stored(name).id })
        expect(read).to eq(names.size)
      end
    end

    # LLM Health reads two categories. Every trail in the window without either
    # is searched once, for what both begin with, not once for each; a category
    # that only begins the same is still told apart.
    it "are searched once by LlmHealthSummary for what its categories begin with, and a look-alike is not read" do
      llm_categories = collector::LLM_CATEGORIES
      expect(llm_categories).to eq(%w[llm llm_tool])
      %i[llm llm_tool].each { |kind| capture(kind.to_s, kind) }
      %w[llms llm_tools llm_cache llmXtool xllm].each do |category|
        collector.init_buffer
        collector.add(category, "not RED's")
        log_error.call(boom(category))
      end

      statements = []
      shown = nil
      listen = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("breadcrumbs LIKE") }
      read = rows_read do
        ActiveSupport::Notifications.subscribed(listen, "sql.active_record") do
          shown = pages.fetch(queries::LlmHealthSummary).call(queries::LlmHealthSummary.call(30))
        end
      end

      expect(shown.uniq).to match_array(llm_categories.map { |name| stored(name).id })
      expect(read).to eq(2)
      # The shared pattern has to hold before either category is looked for.
      expect(statements.map { |sql| sql.split(" OR ").map { |part| part.scan("breadcrumbs LIKE").size } }).to all(eq([ 2, 1 ]))
    end

    it "are not read by JobHealthSummary when no queue was measured" do
      measured = capture("measured")
      config.system_health_queue_stats = false
      unmeasured = capture("unmeasured")
      expect(JSON.parse(unmeasured.system_health)).to include("job_queue" => nil, "connection_pool" => a_kind_of(Hash))

      shown = nil
      read = rows_read { shown = pages.fetch(queries::JobHealthSummary).call(queries::JobHealthSummary.call(30)) }

      expect(shown).to eq([ measured.id ])
      expect(read).to eq(1)
    end

    it "are not read by DatabaseHealthSummary when the snapshot has no pool" do
      measured = capture("measured")
      # What SystemHealthSnapshot.capture answers when the snapshot fails.
      allow(RailsErrorDashboard::Services::SystemHealthSnapshot).to receive(:new).and_raise("no snapshot")
      failed = capture("failed")
      expect(JSON.parse(failed.system_health).keys).to eq(%w[captured_at])

      shown = nil
      read = rows_read { shown = pages.fetch(queries::DatabaseHealthSummary).call(queries::DatabaseHealthSummary.call(30)) }

      expect(shown).to eq([ measured.id ])
      expect(read).to eq(1)
    end
  end
end
