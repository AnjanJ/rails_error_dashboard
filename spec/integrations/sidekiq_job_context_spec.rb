# frozen_string_literal: true

require "rails_helper"
require "open3"
require "rbconfig"

# hardening-1-0-rc2/REQ-190. The suite doesn't load Sidekiq; these examples
# stand in for its constants. test/pre_release/chaos/phase_r_sidekiq.rb runs the
# same things in a real Sidekiq process.
RSpec.describe "RailsErrorDashboard::Integrations::SidekiqJobContext" do
  let(:integration) { RailsErrorDashboard::Integrations::SidekiqJobContext }
  let(:middleware) { integration.new }
  let(:job) { { "class" => "ReportJob", "jid" => "jid-1", "queue" => "critical", "retry_count" => 2, "args" => [ "secret" ] } }
  let(:job_keys) { { job_class: "ReportJob", jid: "jid-1", queue: "critical", retry_count: 2 } }
  # What Sidekiq's job logger keeps for the job the processor is running.
  let(:running) { { class: "ReportJob", jid: "jid-1" } }

  # Each module is named as it is assigned, which a constant path isn't.
  before do
    sidekiq = stub_const("Sidekiq", Module.new)
    sidekiq.const_set(:VERSION, "8.1.8")
    sidekiq.const_set(:JobRetry, Class.new)
    sidekiq::JobRetry.const_set(:Handled, Class.new(RuntimeError))
    context = sidekiq.const_set(:Context, Module.new)
    current = running
    context.define_singleton_method(:current) { current }
    ActiveSupport::ExecutionContext.clear
  end

  after { ActiveSupport::ExecutionContext.clear }

  def execution_context = ActiveSupport::ExecutionContext.to_h.compact

  describe "#call" do
    it "gives the job's class, id, queue and retry count, not the whole job, while it runs (hardening-1-0-rc2/REQ-190)" do
      during = nil
      result = middleware.call(nil, job, "critical") { during = execution_context; :done }

      expect(during).to eq(job_keys)
      expect(result).to eq(:done)
    end

    it "puts back what was there when the job ends (hardening-1-0-rc2/REQ-190)" do
      ActiveSupport::ExecutionContext.set(queue: "the host's", tenant: 7)
      middleware.call(nil, job, "critical") { nil }

      expect(execution_context).to eq(queue: "the host's", tenant: 7)
    end

    it "raises the job's own exception, untouched (hardening-1-0-rc2/REQ-190)" do
      error = Interrupt.new("stop")

      expect { middleware.call(nil, job, "critical") { raise error } }.to raise_error(Interrupt) { |raised| expect(raised).to equal(error) }
    end

    it "keeps a failed job's details until the executor around it has reported the failure, then nothing (hardening-1-0-rc2/REQ-190)" do
      at_report = nil
      allow(Rails.error).to receive(:report) { at_report = execution_context }

      expect do
        Rails.application.executor.wrap(source: "job.sidekiq") { middleware.call(nil, job, "critical") { raise IOError } }
      end.to raise_error(IOError)

      expect(at_report).to eq(job_keys)
      expect(execution_context).to eq({})
    end

    it "keeps nothing of a failed job when no executor will clear it (hardening-1-0-rc2/REQ-190)" do
      expect { middleware.call(nil, job, "critical") { raise IOError } }.to raise_error(IOError)

      expect(execution_context).to eq({})
    end

    it "puts the outer job back when a job run inline in it fails (hardening-1-0-rc2/REQ-190)" do
      after_inline = nil
      Rails.application.executor.wrap do
        middleware.call(nil, job, "critical") do
          begin
            integration.new.call(nil, job.merge("class" => "InlineJob", "jid" => "jid-2"), "low") { raise IOError }
          rescue IOError
            after_inline = execution_context
          end
        end
      end

      expect(after_inline).to eq(job_keys)
    end

    it "leaves Active Job's jobs to Active Job (hardening-1-0-rc2/REQ-190)" do
      during = nil
      middleware.call(nil, job.merge("wrapped" => "ReportJob"), "critical") { during = execution_context }

      expect(during).to eq({})
    end

    it "runs the job when the context can't be set (hardening-1-0-rc2/REQ-190)" do
      allow(ActiveSupport::ExecutionContext).to receive(:set).and_raise("no context")

      expect(middleware.call(nil, job, "critical") { :done }).to eq(:done)
      expect(ActiveSupport::ExecutionContext).to have_received(:set)
    end
  end

  describe ".register!" do
    it "puts itself first in the server's middleware (hardening-1-0-rc2/REQ-190)" do
      chain = [ :host_middleware ]
      config = Object.new
      config.define_singleton_method(:server_middleware) { |&block| block.call(chain) }
      config.define_singleton_method(:on) { |_event, &_block| nil }
      Sidekiq.define_singleton_method(:configure_server) { |&block| block.call(config) }

      expect(integration.register!).to be true
      expect(chain).to eq([ integration, :host_middleware ])
    end

    it "does nothing without Sidekiq (hardening-1-0-rc2/REQ-190)" do
      hide_const("Sidekiq")
      expect(RailsErrorDashboard::Logger).not_to receive(:warn)

      expect(integration.register!).to be false
    end

    it "never raises into the host's boot (hardening-1-0-rc2/REQ-190)" do
      Sidekiq.define_singleton_method(:configure_server) { raise FrozenError, "config is frozen" }

      expect(integration.register!).to be false
    end
  end

  # A Sidekiq process whose threads can take every connection RED writes with.
  describe "the warning at Sidekiq's startup (hardening-1-0-rc2/REQ-204)" do
    let(:lines) { [] }
    let(:threads) { 8 }
    let(:settings) { RailsErrorDashboard.configuration }

    before { allow(Rails.logger).to receive(:warn) { |line| lines << line } }

    # Sidekiq runs configure_server's block in a server only, and a :startup
    # block once, when the process is about to start its threads.
    def start_sidekiq(pool_size, server: true)
      started = []
      config = double("Sidekiq::Config", total_concurrency: threads, server_middleware: nil)
      allow(config).to receive(:on) { |event, &block| started << block if event == :startup }
      Sidekiq.define_singleton_method(:configure_server) { |&block| block.call(config) if server }
      allow(RailsErrorDashboard::ErrorLogsRecord).to receive(:connection_pool).and_return(double(size: pool_size))

      integration.register!
      expect(lines).to eq([])
      started.each(&:call)
    end

    it "names the threads, the connections and what it costs, once (hardening-1-0-rc2/REQ-204)" do
      settings.async_logging = false
      start_sidekiq(5)

      expect(lines.size).to eq(1)
      expect(lines.first).to start_with("[RailsErrorDashboard] ")
      expect(lines.first).to include("8 threads", "5 connections", "at most 0.1 s (capture_connection_timeout)", "isn't stored")
    end

    it "says what it costs when RED's own job writes the error (hardening-1-0-rc2/REQ-204)" do
      settings.async_logging = true
      start_sidekiq(5)

      expect(lines.size).to eq(1)
      expect(lines.first).to include("8 threads", "5 connections", "checkout_timeout", "3 tries")
      expect(lines.first).not_to include("capture_connection_timeout")
    end

    it "says the pool's own wait when captures aren't isolated (hardening-1-0-rc2/REQ-204)" do
      settings.async_logging = false
      settings.isolate_capture_writes = false
      start_sidekiq(5)

      expect(lines.first).to include("at most the pool's checkout_timeout", "isn't stored")
    end

    it "isn't logged at log_level :silent (hardening-1-0-rc2/REQ-204)" do
      settings.log_level = :silent
      start_sidekiq(5)

      expect(RailsErrorDashboard::ErrorLogsRecord).to have_received(:connection_pool)
      expect(lines).to eq([])
    end

    # Rails 8.1 has no size for a pool without a limit.
    [ 8, 20, nil ].each do |size|
      it "isn't logged with a pool of #{size || "no limit"} (hardening-1-0-rc2/REQ-204)" do
        start_sidekiq(size)

        expect(RailsErrorDashboard::ErrorLogsRecord).to have_received(:connection_pool)
        expect(lines).to eq([])
      end
    end

    it "isn't logged outside a Sidekiq server (hardening-1-0-rc2/REQ-204)" do
      start_sidekiq(5, server: false)

      expect(lines).to eq([])
    end

    it "never stops Sidekiq from starting (hardening-1-0-rc2/REQ-204)" do
      expect { start_sidekiq("five") }.not_to raise_error

      expect(RailsErrorDashboard::ErrorLogsRecord).to have_received(:connection_pool)
      expect(lines).to eq([])
    end
  end

  # The engine's boot block can't run twice in one process, so a child boots.
  describe "at boot" do
    def booted(setting)
      script = <<~'RUBY'
        require File.expand_path("spec/dummy/config/application", Dir.pwd)
        module Sidekiq
          def self.configure_server = puts("registered")
        end
        Dummy::Application.initializer "sidekiq_spec", after: :load_config_initializers do
          RailsErrorDashboard.configuration.enable_error_subscriber = ARGV.first == "on"
        end
        Rails.application.initialize!
        puts "booted"
      RUBY
      output, status = Open3.capture2e(RbConfig.ruby, "-e", script, setting, chdir: RailsErrorDashboard::Engine.root.to_s)
      expect(status).to be_success, output
      output.lines(chomp: true) & %w[registered booted]
    end

    it "is registered with the error subscriber, and not without it (hardening-1-0-rc2/REQ-190)" do
      expect(booted("on")).to eq(%w[registered booted])
      expect(booted("off")).to eq(%w[booted])
    end
  end

  describe "a failed job's row" do
    before do
      RailsErrorDashboard.configuration.async_logging = false
      RailsErrorDashboard.configuration.enable_storm_protection = false
    end

    after { RailsErrorDashboard.reset_configuration! }

    # As Sidekiq's processor does: the executor around the retry code around
    # the middleware.
    def run_job(job)
      Rails.application.executor.wrap(source: "job.sidekiq") do
        middleware.call(nil, job, job["queue"]) { raise IOError, "the report failed" }
      rescue IOError
        raise Sidekiq::JobRetry::Handled
      end
    rescue Sidekiq::JobRetry::Handled
      nil
    end

    it "is the job's own error, with the job (hardening-1-0-rc2/REQ-190)" do
      expect { run_job(job) }.to change(RailsErrorDashboard::ErrorLog, :count).by(1)

      row = RailsErrorDashboard::ErrorLog.last
      expect(row).to have_attributes(error_type: "IOError", message: "the report failed",
        request_url: "Sidekiq: ReportJob", user_agent: "Sidekiq Worker")
      expect(JSON.parse(row.request_params))
        .to eq("job_class" => "ReportJob", "job_id" => "jid-1", "queue" => "critical", "retry_count" => 2)
    end
  end
end
