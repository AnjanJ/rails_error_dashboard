# frozen_string_literal: true

require "rails_helper"

# The host's own tables, and a queue and a cache kept in the host's database:
# what Solid Queue and Solid Cache are to a new Rails app, without the gems.
# Their statements run on the host's connection and name none of RED's tables.
module OwnWorkSpec
  class Order < ActiveRecord::Base
    self.table_name = "own_work_spec_orders"
  end

  class QueueRow < ActiveRecord::Base
    self.table_name = "own_work_spec_queue"
  end

  class CacheRow < ActiveRecord::Base
    self.table_name = "own_work_spec_cache"
  end

  class SqlQueue < ActiveJob::QueueAdapters::AbstractAdapter
    def enqueue(job) = QueueRow.create!(name: job.class.name)
    def enqueue_at(job, _timestamp) = enqueue(job)
    def enqueue_after_transaction_commit? = false
  end

  class SqlCache < ActiveSupport::Cache::MemoryStore
    private

    def read_entry(key, **options)
      CacheRow.where(name: key).exists?
      super
    end

    def write_entry(key, entry, **options)
      CacheRow.create!(name: key)
      super
    end
  end
end

# hardening-1-0-rc2/REQ-121. A trail is what the host did. RED works on the
# host's thread and connection, through its queue and cache, so while RED's own
# code runs nothing is collected, and the host code RED calls still is.
#
# Committed rows (:non_transactional): inside a test's transaction every BEGIN
# would be a SAVEPOINT, and no capture would wait for the host's commit.
RSpec.describe "RED's own work in the host's breadcrumbs", :non_transactional, type: :request do
  self.use_transactional_tests = false

  let(:config) { RailsErrorDashboard.configuration }
  let(:collector) { RailsErrorDashboard::Services::BreadcrumbCollector }
  let(:subscriber) { RailsErrorDashboard::Subscribers::BreadcrumbSubscriber }
  let(:errors) { RailsErrorDashboard::ErrorLog }
  let(:order) { OwnWorkSpec::Order }
  let(:sql_cache) { OwnWorkSpec::SqlCache.new }

  models = [ OwnWorkSpec::Order, OwnWorkSpec::QueueRow, OwnWorkSpec::CacheRow ]

  before(:all) do
    models.each do |model|
      ActiveRecord::Base.lease_connection.create_table(model.table_name, force: true) { |t| t.string :name }
      model.reset_column_information
    end
  end

  after(:all) do
    models.each { |model| ActiveRecord::Base.lease_connection.drop_table(model.table_name, if_exists: true) }
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.enable_breadcrumbs = true
    config.breadcrumb_buffer_size = 1_000
    config.async_logging = false
    config.enable_storm_protection = false
    config.sampling_rate = 1.0
    config.application_name = "Own Work"
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    models.each(&:count) # loads the schemas before the trail opens
    subscriber.install_job_buffer!
    subscriber.subscribe!
    collector.init_buffer
  end

  after do
    subscriber.unsubscribe!
    collector.clear_buffer
    RailsErrorDashboard.reset_configuration!
  end

  def capture(message)
    RailsErrorDashboard::Commands::LogError.call(StandardError.new(message))
  end

  # What a crumb did, spelt the same on every adapter: the statement's verb and
  # the table's short name, or the category and what it names.
  def spell(crumbs)
    crumbs.map do |crumb|
      category, message = crumb.transform_keys(&:to_s).values_at("c", "m")
      next "#{category} #{message}" unless category == "sql"

      [ message[/\A\w+/].upcase, message[/own_work_spec_(\w+)/, 1] ].compact.join(" ")
    end
  end

  def trail = spell(collector.harvest)
  def stored_trail(message) = spell(JSON.parse(errors.find_by!(message: message).breadcrumbs || "[]"))

  def use_queue(adapter)
    allow_any_instance_of(RailsErrorDashboard::ApplicationJob).to receive(:queue_adapter).and_return(adapter)
  end

  def notify_slack
    config.enable_slack_notifications = true
    config.slack_webhook_url = "https://hooks.slack.com/services/T/B/x"
    WebMock.stub_request(:post, config.slack_webhook_url).to_return(status: 200, body: "ok")
  end

  # The trail a request had when it ended; the app's own copy is cleared then.
  def request_trail
    seen = nil
    allow(collector).to receive(:clear_buffer).and_wrap_original do |original|
      seen ||= spell(collector.current_breadcrumbs)
      original.call
    end
    yield
    seen
  end

  describe "a capture (hardening-1-0-rc2/REQ-121)" do
    it "leaves out the statements of a cache kept in the host's database" do
      allow(Rails).to receive(:cache).and_return(sql_cache)
      # Whatever RED reads or writes in the cache during a capture.
      allow(RailsErrorDashboard).to receive(:resolved_application_name).and_wrap_original do |original|
        Rails.cache.read("red reads")
        Rails.cache.write("red writes", 1)
        original.call
      end

      %w[one two].each { |message| order.count && capture(message) }
      left = trail

      expect(OwnWorkSpec::CacheRow.where(name: "red writes").count).to be >= 2
      expect(%w[one two].map { |message| stored_trail(message) }).to eq([ [ "SELECT orders" ] ] * 2)
      expect(left).to eq([])
    end

    it "leaves out a notification handed to a queue kept in the host's database" do
      notify_slack
      use_queue(OwnWorkSpec::SqlQueue.new)

      %w[one two].each { |message| order.count && capture(message) }
      left = trail

      expect(OwnWorkSpec::QueueRow.pluck(:name)).to eq([ "RailsErrorDashboard::SlackErrorNotificationJob" ] * 2)
      expect(stored_trail("two")).to eq([ "SELECT orders" ])
      expect(left).to eq([])
    end

    it "leaves out its own enqueue, with async_logging" do
      config.async_logging = true
      use_queue(OwnWorkSpec::SqlQueue.new)

      order.count
      capture("queued")

      expect(trail).to eq([])
      expect(OwnWorkSpec::QueueRow.pluck(:name)).to eq([ "RailsErrorDashboard::AsyncErrorLoggingJob" ])
    end

    it "leaves out RED's job and all it does on the :inline queue" do
      notify_slack
      config.async_logging = true
      use_queue(ActiveJob::QueueAdapters::InlineAdapter.new)

      order.count
      capture("inline")

      expect(WebMock).to have_requested(:post, config.slack_webhook_url)
      expect(stored_trail("inline")).to eq([ "SELECT orders" ])
      expect(trail).to eq([])
    end

    it "leaves the trail open for the host when it fails" do
      allow(RailsErrorDashboard::Services::ExceptionFilter).to receive(:should_log?).and_raise(NotImplementedError)

      expect(capture("not stored")).to be_nil
      order.count

      expect(errors.count).to eq(0)
      expect(trail).to eq([ "SELECT orders" ])
    end
  end

  describe "RED's jobs (hardening-1-0-rc2/REQ-121)" do
    it "leave no crumb when the host enqueues one, and none when it runs one" do
      use_queue(OwnWorkSpec::SqlQueue.new)
      RailsErrorDashboard::RetentionCleanupJob.perform_later
      use_queue(ActiveJob::QueueAdapters::TestAdapter.new)
      config.retention_days = 30
      RailsErrorDashboard::RetentionCleanupJob.perform_now

      expect(trail).to eq([])
      expect(OwnWorkSpec::QueueRow.count).to eq(1)
    end

    it "do not hide the BEGIN of a transaction the host had not used yet" do
      use_queue(OwnWorkSpec::SqlQueue.new)

      order.transaction do
        RailsErrorDashboard::RetentionCleanupJob.perform_later
        order.create!(name: "after")
      end

      expect(trail).to eq([ "BEGIN", "INSERT orders", "COMMIT" ])
    end
  end

  # Usually a RED job writes these counts. They are written on the host's thread
  # at the end of a request, and in the middle of one when the enqueue fails.
  describe "the trackers' own writes (hardening-1-0-rc2/REQ-121)" do
    tracker = RailsErrorDashboard::Services
    writes = {
      "Rack Attack's, when its job can't be enqueued" => [ :enable_rack_attack_tracking, RailsErrorDashboard::RackAttackEvent, lambda do |spec|
        spec.allow(RailsErrorDashboard::RackAttackFlushJob).to spec.receive(:perform_later).and_raise("queue down")
        tracker::RackAttackTracker.record(rule: "logins/ip", match_type: "throttle", discriminator: "1.2.3.4", path: "/login")
        tracker::RackAttackTracker.flush!
      end ],
      "Rack Attack's, at the end of a request" => [ :enable_rack_attack_tracking, RailsErrorDashboard::RackAttackEvent, lambda do |_spec|
        tracker::RackAttackTracker.record(rule: "logins/ip", match_type: "throttle", discriminator: "1.2.3.4", path: "/login")
        tracker::RackAttackTracker.flush!(sync: true)
      end ],
      "missing translations'" => [ :enable_missing_translation_tracking, RailsErrorDashboard::MissingTranslation, lambda do |_spec|
        tracker::MissingTranslationTracker.record(locale: "fr", key: "cart.title")
        tracker::MissingTranslationTracker.flush!
      end ],
      "swallowed exceptions'" => [ :detect_swallowed_exceptions, RailsErrorDashboard::SwallowedException, lambda do |_spec|
        Thread.current[tracker::SwallowedExceptionTracker::RESCUE_THREAD_KEY] = { "KeyError|a.rb:1->a.rb:2" => 1 }
        tracker::SwallowedExceptionTracker.flush!(sync: true)
      end ]
    }

    writes.each do |name, (setting, model, write)|
      it "leave no crumb: #{name}" do
        config.public_send("#{setting}=", true)
        write.call(self)
        left = trail

        expect(model.count).to eq(1)
        expect(left).to eq([])
      end
    end
  end

  describe "the user count (hardening-1-0-rc2/REQ-121)" do
    it "leaves no crumb, asked for directly" do
      order.create!(name: "a user")
      collector.init_buffer

      expect(RailsErrorDashboard::Helpers::UserModelDetector.query_user_count("OwnWorkSpec::Order")).to eq(1)
      expect(trail).to eq([])
      order.count
      expect(trail).to eq([ "SELECT orders" ])
    end
  end

  describe "the rate limiter (hardening-1-0-rc2/REQ-121)" do
    it "leaves no crumb, and the request's own are kept" do
      allow(Rails).to receive(:cache).and_return(sql_cache)
      config.enable_rate_limiting = true
      limiter = RailsErrorDashboard::Middleware::RateLimiter.new(->(_env) { order.count && [ 200, {}, [] ] })

      limiter.call(Rack::MockRequest.env_for("#{config.engine_mount_path}/errors", "REMOTE_ADDR" => "10.0.0.1"))

      expect(trail).to eq([ "SELECT orders" ])
      expect(OwnWorkSpec::CacheRow.pluck(:name)).to match([ /\Arate_limit:/ ])
    end
  end

  describe "the dashboard (hardening-1-0-rc2/REQ-121)" do
    let(:page) { "RailsErrorDashboard::ErrorsController" }

    before do
      allow(Rails).to receive(:cache).and_return(sql_cache)
      spec = self
      config.authenticate_with = -> { spec.order.where(name: "me").exists? || true }
      config.retention_days = 30
      config.enable_system_health = true
      ActionController::Base.allow_forgery_protection = false
    end

    after { ActionController::Base.allow_forgery_protection = true }

    it "leaves no crumb of what its pages read, and keeps the host's login" do
      create(:error_log, user_id: 1)
      allow(RailsErrorDashboard::Helpers::UserModelDetector).to receive(:detect_user_model).and_return("OwnWorkSpec::Order")
      { "" => "overview", "/errors" => "index", "/errors/user_impact" => "user_impact", "/errors/database_health_summary" => "database_health_summary" }.each do |path, action|
        config.clear_total_users_cache!
        sql_cache.clear
        seen = request_trail { get "/error_dashboard#{path}" }

        expect(response).to have_http_status(:ok), path
        expect(seen).to eq([ "SELECT orders", "controller #{page}##{action}" ]), "#{path}: #{seen}"
      end
      expect(OwnWorkSpec::CacheRow.count).to be_positive
    end

    it "leaves no crumb of its error page, which Rails renders after the page's own callbacks" do
      allow(RailsErrorDashboard::Queries::UserImpactSummary).to receive(:call).and_raise("page failed")
      seen = request_trail { get "/error_dashboard/errors/user_impact" }

      expect(response).to have_http_status(:internal_server_error)
      expect(OwnWorkSpec::CacheRow.where("name LIKE '%retention_overdue%'")).to exist
      expect(seen).to eq([ "SELECT orders", "controller #{page}#user_impact" ])
    end

    it "keeps what dashboard_actor, a plugin and an error_resolved callback do" do
      error = create(:error_log)
      spec = self
      config.dashboard_actor = -> { spec.order.create!(name: "actor").name }
      config.notification_callbacks[:error_resolved] = [ ->(_error) { spec.order.create!(name: "callback") } ]
      listener = ActiveSupport::Notifications.subscribe("error_resolved.rails_error_dashboard") { order.count }
      plugin = Class.new(RailsErrorDashboard::Plugin) do
        define_method(:name) { "own work" }
        define_method(:on_error_resolved) { |_error| spec.order.create!(name: "plugin") }
      end
      RailsErrorDashboard.register_plugin(plugin.new)

      seen = request_trail { post "/error_dashboard/errors/#{error.id}/resolve" }

      expect(error.reload).to have_attributes(status: "resolved", resolved_by_name: "actor")
      expect(order.pluck(:name)).to match_array(%w[actor plugin callback])
      expect(seen).to eq([ "SELECT orders", *([ "BEGIN", "INSERT orders", "COMMIT" ] * 3), "SELECT orders", "controller #{page}#resolve" ])
    ensure
      ActiveSupport::Notifications.unsubscribe(listener)
      RailsErrorDashboard.unregister_plugin("own work")
    end

    it "leaves no crumb of answering a webhook, and keeps the host callback's" do
      config.enable_issue_tracking = true
      config.issue_webhook_secret = "secret"
      error = create(:error_log, external_issue_provider: "github", external_issue_number: 42, external_issue_repo: "me/shop",
        external_issue_url: "https://github.com/me/shop/issues/42")
      spec = self
      config.notification_callbacks[:error_resolved] = [ ->(_error) { spec.order.create!(name: "callback") } ]
      body = { action: "closed", issue: { number: 42, html_url: error.external_issue_url }, repository: { full_name: "me/shop" } }.to_json

      seen = request_trail do
        post "/error_dashboard/webhooks/github", params: body, headers: {
          "CONTENT_TYPE" => "application/json", "X-GitHub-Event" => "issues",
          "X-Hub-Signature-256" => "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", "secret", body)}"
        }
      end

      expect(error.reload.status).to eq("resolved")
      expect(seen).to eq([ "BEGIN", "INSERT orders", "COMMIT", "controller RailsErrorDashboard::WebhooksController#receive" ])
    end
  end

  # Both settings take a lambda, which may well ask a vault, a cache or a table.
  describe "the lambdas of issue_tracker_token and llm_api_key (hardening-1-0-rc2/REQ-121)" do
    # The crumbs the lambdas should leave, in the order they ran, and how often
    # one ran with no trail left to put them on.
    let(:did) { [] }
    let(:after_the_trail) { [] }

    before do
      allow(Rails).to receive(:cache).and_return(sql_cache) # RED's own use of it must not show
      host_cache = ActiveSupport::Cache::MemoryStore.new
      config.authenticate_with = -> { true }
      config.enable_issue_tracking = true
      config.issue_tracker_provider = :github
      config.issue_tracker_repo = "me/shop"
      config.issue_tracker_token = lambda do
        (collector.open_trail ? did : after_the_trail) << "cache cache read: vault/token"
        host_cache.read("vault/token") || "token"
      end
      config.llm_provider = :openai
      config.llm_api_key = lambda do
        (collector.open_trail ? did : after_the_trail) << "SELECT orders"
        "key #{order.count}"
      end
      ActionController::Base.allow_forgery_protection = false
    end

    after { ActionController::Base.allow_forgery_protection = true }

    it "keeps what they do for an error's page, and nothing of the page's own" do
      error = create(:error_log)
      seen = request_trail { get "/error_dashboard/errors/#{error.id}" }

      expect(response).to have_http_status(:ok)
      expect(did.uniq).to contain_exactly("cache cache read: vault/token", "SELECT orders")
      expect(OwnWorkSpec::CacheRow.count).to be_positive
      expect(seen).to eq([ *did, "controller RailsErrorDashboard::ErrorsController#show" ])
    end

    # The page asks for the key once. The answer is streamed, which asks again,
    # when the request and its trail have ended.
    it "keeps what the key's does for a question to the AI" do
      WebMock.stub_request(:post, "https://api.openai.com/v1/responses")
        .to_return(status: 200, body: { output_text: "an answer" }.to_json, headers: { "Content-Type" => "application/json" })
      error = create(:error_log)
      seen = request_trail { post "/error_dashboard/errors/#{error.id}/ai_help", params: { question: "why?" } }

      expect(WebMock).to have_requested(:post, "https://api.openai.com/v1/responses").with(headers: { "Authorization" => "Bearer key 0" })
      expect(did).to eq([ "SELECT orders" ])
      expect(after_the_trail).to all(eq("SELECT orders")).and be_present
      expect(seen).to eq([ *did, "controller RailsErrorDashboard::ErrorsController#ai_help" ])
    end

    it "keeps what the token's does in a RED job, and nothing of the job's own" do
      WebMock.stub_request(:post, "https://api.github.com/repos/me/shop/issues")
        .to_return(status: 201, body: { html_url: "https://github.com/me/shop/issues/7", number: 7 }.to_json)
      error = create(:error_log)
      collector.init_buffer
      RailsErrorDashboard::CreateIssueJob.perform_now(error.id)

      expect(error.reload.external_issue_number).to eq(7)
      expect(did).to include("cache cache read: vault/token")
      expect(trail).to eq(did)
    end

    it "keeps what they did before they failed, and still leaves RED's own work out" do
      config.issue_tracker_token = -> { order.count && raise("vault down") }
      config.llm_api_key = -> { order.count && raise("vault down") }
      collector.without_trail do
        expect([ config.effective_issue_tracker_token, config.effective_llm_api_key ]).to eq([ nil, nil ])
        OwnWorkSpec::QueueRow.count # RED's own, after
      end

      expect(trail).to eq([ "SELECT orders" ] * 2)
    end
  end

  describe "host code a capture calls (hardening-1-0-rc2/REQ-121)" do
    it "keeps what custom_fingerprint reads, for the storm gate and for the capture" do
      reads = 0
      config.custom_fingerprint = ->(_error, _context) { (reads += 1) && order.count.to_s }
      capture("from the capture")
      expect(reads).to be_positive
      # Read before the harvest: on the error's own trail.
      expect(stored_trail("from the capture")).to eq([ "SELECT orders" ] * reads)

      RailsErrorDashboard::Services::StormProtection::Gate.reset!
      config.enable_storm_protection = true
      reads = 0
      expect(RailsErrorDashboard::Services::StormProtection::Gate).to receive(:admit!).and_wrap_original do |original, *args|
        original.call(*args).tap { expect(spell(collector.current_breadcrumbs)).to eq([ "SELECT orders" ] * reads) }
        :count_only
      end
      capture("from the gate")
      expect(reads).to be_positive
    ensure
      RailsErrorDashboard::Services::StormProtection::Gate.reset!
    end

    it "keeps what plugins, callbacks and subscribers do, and a host job one of them runs inline" do
      stub_const("OwnWorkHostJob", Class.new(ActiveJob::Base) do
        self.queue_adapter = :inline
        define_method(:perform) { OwnWorkSpec::Order.create!(name: "host job") }
      end)
      config.notification_callbacks[:error_logged] = [
        ->(_error) { raise "a callback that fails" }, ->(_error) { OwnWorkHostJob.perform_later }
      ]
      config.notification_callbacks[:critical_error] = [ ->(_error) { order.create!(name: "critical") } ]
      listener = ActiveSupport::Notifications.subscribe("error_logged.rails_error_dashboard") { order.count }
      plugin = Class.new(RailsErrorDashboard::Plugin) do
        define_method(:name) { "own work" }
        define_method(:on_error_logged) { |_error| OwnWorkSpec::Order.create!(name: "plugin") }
      end
      RailsErrorDashboard.register_plugin(plugin.new)

      RailsErrorDashboard::Commands::LogError.call(SecurityError.new("critical"))

      insert = [ "BEGIN", "INSERT orders", "COMMIT" ]
      expect(errors.sole.critical?).to be(true)
      expect(trail).to eq([ *insert, *insert, "job OwnWorkHostJob", *insert, "SELECT orders" ])
    ensure
      ActiveSupport::Notifications.unsubscribe(listener)
      RailsErrorDashboard.unregister_plugin("own work")
    end

    it "leaves out a RED job that a callback enqueues" do
      use_queue(OwnWorkSpec::SqlQueue.new)
      config.notification_callbacks[:error_logged] = [ lambda { |error|
        order.count
        RailsErrorDashboard::CreateIssueJob.perform_later(error.id)
      } ]
      capture("an issue")

      expect(trail).to eq([ "SELECT orders" ])
      expect(OwnWorkSpec::QueueRow.count).to eq(1)
    end
  end

  # Rails sends BEGIN at a transaction's first query.
  describe "a host transaction not used yet (hardening-1-0-rc2/REQ-121)" do
    # The report runs no statement there (hardening-1-0-rc2/REQ-179): the
    # queue is counted once the transaction has ended, so the BEGIN is the
    # host's to send, with its first query, and stays on its trail.
    it "keeps its BEGIN, which the report leaves to the host (hardening-1-0-rc2/REQ-179)" do
      config.enable_system_health = true
      statements = []
      thread = Thread.current
      listen = ->(*, payload) { statements << payload[:sql] if Thread.current == thread && !payload[:name].to_s.start_with?("SCHEMA") }

      order.transaction do
        ActiveSupport::Notifications.subscribed(listen, "sql.active_record") { capture("reported") }
        expect(statements).to eq([])
        order.create!(name: "after")
      end

      expect(trail).to eq([ "BEGIN", "INSERT orders", "COMMIT" ])
    end

    it "is not begun for an error RED ignores, nor with no trail open" do
      config.isolate_capture_writes = false
      begun = lambda do |&report|
        statements = []
        listen = ->(*, payload) { statements << payload[:sql] if payload[:name] == "TRANSACTION" }
        ActiveSupport::Notifications.subscribed(listen, "sql.active_record") { order.transaction { report.call } }
        statements
      end
      config.ignored_exceptions = [ "ArgumentError" ]
      expect(begun.call { RailsErrorDashboard::Commands::LogError.call(ArgumentError.new("ignored")) }).to eq([])

      collector.clear_buffer
      expect(begun.call { RailsErrorDashboard::Services::CaptureWriteGuard.send_host_begin }).to eq([])
      collector.init_buffer
      expect(begun.call { RailsErrorDashboard::Services::CaptureWriteGuard.send_host_begin }.size).to eq(2)
    end

    it "is the host's to begin when it can't be here: the capture goes on" do
      config.isolate_capture_writes = false
      connection = ActiveRecord::Base.lease_connection
      calls = 0
      allow(connection).to receive(:materialize_transactions).and_wrap_original do |original|
        (calls += 1) == 1 ? raise(ActiveRecord::ConnectionNotEstablished, "gone") : original.call
      end

      expect { order.transaction { capture("begin failed") } }.not_to raise_error
      expect(errors.pluck(:message)).to eq([ "begin failed" ])
    end
  end

  # hardening-1-0-rc2/REQ-139. The capture takes its trail when it is reported
  # and is written at the commit; what the host did in between is the next
  # error's.
  describe "a capture inside the host's transaction (hardening-1-0-rc2/REQ-139)" do
    { "sync" => nil, "async, :inline" => ActiveJob::QueueAdapters::InlineAdapter }.each do |name, adapter|
      it "leaves what the host does after it on the trail, #{name}" do
        config.async_logging = !adapter.nil?
        use_queue(adapter.new) if adapter

        order.transaction do
          order.create!(name: "before")
          capture("waited")
          order.create!(name: "after")
        end
        order.count
        capture("the next")

        expect(stored_trail("waited")).to eq([ "BEGIN", "INSERT orders" ])
        expect(stored_trail("the next")).to eq([ "INSERT orders", "COMMIT", "SELECT orders" ])
      end
    end

    it "stores no trail when the host had done nothing before the report" do
      order.transaction do
        capture("nothing yet")
        order.create!(name: "after")
      end

      expect(errors.sole.breadcrumbs).to be_nil
      expect(trail).to eq([ "BEGIN", "INSERT orders", "COMMIT" ])
    end

    # A job's trail is closed by the around_perform that opened it, so not
    # harvesting at the write leaves nothing on a worker's thread.
    it "leaves no trail on a worker's thread" do
      collector.clear_buffer
      config.async_logging = true
      stub_const("OwnWorkFailingJob", Class.new(ActiveJob::Base) do
        define_method(:perform) do
          OwnWorkSpec::Order.transaction do
            OwnWorkSpec::Order.create!(name: "before")
            RailsErrorDashboard::Commands::LogError.call(StandardError.new("in a worker"))
            OwnWorkSpec::Order.create!(name: "after")
          end
        end
      end)
      run = lambda do |name, arguments|
        ActiveJob::Base.execute("job_class" => name, "job_id" => SecureRandom.uuid, "queue_name" => "default",
          "arguments" => arguments, "executions" => 0, "priority" => nil)
      end

      run.call("OwnWorkFailingJob", [])
      expect(collector.open_trail).to be_nil
      queued = enqueued_jobs.find { |job| job["job_class"] == "RailsErrorDashboard::AsyncErrorLoggingJob" }
      run.call("RailsErrorDashboard::AsyncErrorLoggingJob", queued["arguments"])

      expect(collector.open_trail).to be_nil
      expect(stored_trail("in a worker")).to eq([ "BEGIN", "INSERT orders" ])
    end
  end
end
