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
  allow_paths = section[/Prosopite\.allow_stack_paths = \[(.*?)\]/m, 1].to_s.scan(/"([^"]+)"/).flatten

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
      Commands::FindOrCreateApplication#find_from_cache
      Commands::FindOrIncrementError#find_wont_fix
      Commands::FindOrIncrementError#find_unresolved
      Commands::FindOrIncrementError#find_resolved
      Services::PriorityScoreCalculator.unique_users_affected
      Commands::RecordOccurrenceContext#trim
      Commands::FlushStormCounts#reconcile_entry_count
      Commands::FlushStormCounts#wont_fix_target
      Commands::FlushStormCounts#unresolved_target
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

      expect(allow_paths.size).to eq(5)
      expect(allowed).to match_array(named_methods.map(&source_of).uniq)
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
        notification[:call_stack].map(&:to_s).grep(%r{/lib/rails_error_dashboard/(?:commands|services)/})
                                 .first(1).map { |frame| frame[%r{rails_error_dashboard/(?:commands|services)/\w+}] }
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
  end

  it "is linked from the troubleshooting page" do
    expect(root.join("docs/TROUBLESHOOTING.md").read)
      .to include("guides/DATABASE_OPTIMIZATION.md#running-prosopite-or-bullet-in-your-app")
  end
end
