# frozen_string_literal: true

require "rails_helper"
require "rake"
require "tmpdir"

# hardening-1-0-rc2/REQ-112. Everything RED files under an application finds it
# by one path: by name, in the database, never through Rails.cache. A cache that
# raised lost captures and a storm's counts and set crash files aside, one that
# hung was waited for on the host's request, and an id cached by another
# database or by a renamed row filed one application's errors under another.
RSpec.describe "The application lookup", type: :request do
  let(:config) { RailsErrorDashboard.configuration }
  let(:applications) { RailsErrorDashboard::Application }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:dumps) { RailsErrorDashboard::DiagnosticDump }

  around do |example|
    saved = ENV["APPLICATION_NAME"]
    ENV.delete("APPLICATION_NAME")
    Dir.mktmpdir("red_application_lookup") { |dir| (@dir = dir) && example.run }
  ensure
    saved.nil? ? ENV.delete("APPLICATION_NAME") : ENV["APPLICATION_NAME"] = saved
  end

  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:diagnostic_dump") }

  before do
    RailsErrorDashboard.reset_configuration!
    config.async_logging = false
    config.sampling_rate = 1.0
    config.application_name = "B"
    config.enable_diagnostic_dump = true
    config.crash_capture_path = File.join(@dir, "crashes").tap { |dir| Dir.mkdir(dir) }
    config.authenticate_with = -> { true }
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    @forgery_protection = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
  end

  after do
    ActionController::Base.allow_forgery_protection = @forgery_protection
    RailsErrorDashboard.reset_configuration!
  end

  def error(message)
    ArgumentError.new(message).tap { |e| e.set_backtrace([ "#{Rails.root}/app/models/widget.rb:3:in 'load'" ]) }
  end

  def capture(message = "captured") = RailsErrorDashboard::Commands::LogError.call(error(message), {})

  def capture_in_a_job
    config.async_logging = true
    perform_enqueued_jobs { capture("in a job") }
  ensure
    config.async_logging = false
  end

  def flush
    now = Time.current.iso8601
    RailsErrorDashboard::Commands::FlushStormCounts.call(entries: [ {
      "error_class" => "StormError", "message" => "storm", "first_app_frame" => "app/models/storm.rb",
      "count" => 10, "first_seen_at" => now, "last_seen_at" => now
    } ])
  end

  def import_a_crash
    File.write(File.join(config.crash_capture_path, "red_crash_1.json"), JSON.generate(
      exception_class: "CrashError", message: "crash", backtrace: [ "app/models/crash.rb:1:in 'load'" ],
      timestamp: Time.now.utc.iso8601, pid: 1, ruby_version: RUBY_VERSION, cause_chain: []
    ))
    RailsErrorDashboard::Services::CrashCapture.import!
  end

  def dump_from_the_dashboard = post("/error_dashboard/errors/create_diagnostic_dump")

  def dump_from_the_task
    task = Rake::Task["rails_error_dashboard:diagnostic_dump"]
    task.reenable
    expect { task.invoke }.to output(/saved to database/).to_stdout
  end

  # Everything that files a row under the application, once each.
  def run_every_caller
    2.times { capture }
    capture_in_a_job
    flush
    import_a_crash
    dump_from_the_dashboard
    dump_from_the_task
  end

  # { application => { message => occurrences } }, and the dumps of each.
  def filed
    counts = logs.joins(:application).group("rails_error_dashboard_applications.name", :message).sum(:occurrence_count)
    counts.each_with_object({}) { |((name, message), count), all| (all[name] ||= {})[message] = count }
  end

  def everything_filed_under(name)
    expect(filed).to eq(name => { "captured" => 2, "in a job" => 1, "storm" => 10, "crash" => 1 })
    expect(dumps.all.map { |dump| dump.application.name }).to eq([ name ] * 2)
    expect(Dir.children(config.crash_capture_path)).to eq([])
  end

  raising_store = Class.new(ActiveSupport::Cache::Store) do
    def initialize(error) = (super(nil); @error = error)
    def read_entry(*, **) = raise(@error, "cache down")
    def write_entry(*, **) = raise(@error, "cache down")
    def delete_entry(*, **) = raise(@error, "cache down")
  end

  caches = {
    # Rails' default store. Its reads miss, and its writes raise Errno::EACCES.
    "a file store it can't write to" => lambda do |dir|
      path = File.join(dir, "cache").tap { |cache| Dir.mkdir(cache, 0o555) }
      ActiveSupport::Cache::FileStore.new(path)
    end,
    "a store that raises on every call" => ->(_dir) { raising_store.new(IOError) },
    # What Solid Cache raises without its table.
    "a store that raises a database error" => ->(_dir) { raising_store.new(ActiveRecord::StatementInvalid) }
  }

  caches.each do |description, build|
    [ [], %w[A], %w[A C], %w[A B] ].each do |stored|
      it "files everything under its own name with #{description}, and #{stored.inspect} stored (hardening-1-0-rc2/REQ-112)" do
        stored.each { |name| applications.create!(name: name) }
        cache = build.call(@dir)
        skip "this user can write to a directory without write permission" if description.start_with?("a file") && Process.uid.zero?
        expect { cache.write("probe", 1) }.to raise_error(StandardError)
        allow(Rails).to receive(:cache).and_return(cache)

        run_every_caller

        everything_filed_under("B")
        expect(applications.pluck(:name)).to match_array(stored | %w[B])
      end
    end
  end

  # One cache for two databases, or a database restored within the hour.
  it "files nothing under the application whose id a shared cache holds for its name (hardening-1-0-rc2/REQ-112)" do
    other = applications.create!(name: "A")
    cache = ActiveSupport::Cache::MemoryStore.new
    cache.write("error_dashboard/application_id/B", other.id)
    allow(Rails).to receive(:cache).and_return(cache)

    run_every_caller

    everything_filed_under("B")
  end

  it "doesn't file under a row that no longer has its name (hardening-1-0-rc2/REQ-112)" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    capture("before")
    applications.find_by!(name: "B").update!(name: "Renamed")
    capture("after")

    expect(filed).to eq("Renamed" => { "before" => 1 }, "B" => { "after" => 1 })
  end

  it "makes no cache call, so a slow cache costs the host's request nothing (hardening-1-0-rc2/REQ-112)" do
    keys = []
    listen = ->(*, payload) { keys << payload[:key].to_s }
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)

    ActiveSupport::Notifications.subscribed(listen, /\Acache_\w+[?!]?\.active_support\z/) do
      2.times { capture }
      flush
      import_a_crash
    end

    expect(keys).to eq([])
  end

  # One name chain: each of these had a copy of its own.
  { "the app's module name" => [ nil, nil ], "the app's module name, with a blank setting" => [ "", " " ],
    "APPLICATION_NAME" => [ nil, "FromEnv" ], "APPLICATION_NAME, with a blank setting" => [ "", "FromEnv" ] }.each do |what, (setting, env)|
    it "files everything under #{what} (hardening-1-0-rc2/REQ-112)" do
      config.application_name = setting
      ENV["APPLICATION_NAME"] = env

      run_every_caller

      everything_filed_under(env.presence || Rails.application.class.module_parent_name)
      expect(applications.count).to eq(1)
    end
  end

  it "is asked once by a storm flush that loses its events' timing, and the gap is filed under it (hardening-1-0-rc2/REQ-112)" do
    applications.create!(name: "A")
    own = applications.create!(name: "B")
    allow(RailsErrorDashboard::EventCount).to receive(:table_exists?).and_return(false)

    run = QueryGrowth.measure { expect(flush).to include(success: true, reconciled: 10) }

    expect(RailsErrorDashboard::EventTimingGap.sole.application_id).to eq(own.id)
    asked = run.lookups.grep(/FROM \W?#{applications.table_name}\W? WHERE/)
    expect(asked.size).to eq(1), asked.join("\n")
  end
end
