# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::ErrorReporter do
  let(:reporter) { described_class.new }
  let(:error) { StandardError.new("test error") }
  let(:env) { Rack::MockRequest.env_for("/users?name=XXX", method: "GET") }

  before do
    error.set_backtrace([ "app/controllers/test_controller.rb:10" ])
  end

  after do
    Thread.current[:rails_error_dashboard_request_env] = nil
    Thread.current[:rails_error_dashboard_reported_errors] = nil
    RailsErrorDashboard.reset_configuration!
  end

  describe "context round trip through the subscriber path" do
    before do
      RailsErrorDashboard.configuration.async_logging = false
      RailsErrorDashboard.configuration.enable_storm_protection = false
    end

    it "stores request/session IDs on the occurrence and honours an explicit environment" do
      reporter.report(error, handled: false, severity: :error,
        context: { request_id: "req-round-trip", session_id: "sess-round-trip", environment: "staging" })

      occurrence = RailsErrorDashboard::ErrorOccurrence.last
      expect(occurrence.request_id).to eq("req-round-trip")
      # Stored as a keyed digest, never raw (filter_sensitive_data is on by default).
      expect(occurrence.session_id)
        .to eq(RailsErrorDashboard::Services::SensitiveDataFilter.digest_session_id("sess-round-trip"))
      expect(RailsErrorDashboard::ErrorOccurrence.for_session("sess-round-trip")).to include(occurrence)
      expect(occurrence.error_log.environment).to eq("staging")
    end

    it "stores the Rails request ID when the request comes from the middleware's Thread.current env" do
      Thread.current[:rails_error_dashboard_request_env] = env.merge("action_dispatch.request_id" => "rails-req-77")

      reporter.report(error, handled: false, severity: :error, context: {}, source: "application.action_dispatch")

      expect(RailsErrorDashboard::ErrorOccurrence.last.request_id).to eq("rails-req-77")
    end
  end

  describe "#report" do
    context "when error from Rails internals inside an HTTP request" do
      before do
        Thread.current[:rails_error_dashboard_request_env] = env
      end

      it "enriches context with the request from Thread.current" do
        captured_context = nil
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call) do |_err, ctx|
          captured_context = ctx
        end

        reporter.report(error,
          handled: false,
          severity: :error,
          context: {},
          source: "application.action_dispatch"
        )

        expect(captured_context[:request_url]).to include("/users")
      end

      it "captures request params from Thread.current" do
        captured_context = nil
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call) do |_err, ctx|
          captured_context = ctx
        end

        reporter.report(error,
          handled: false,
          severity: :error,
          context: {},
          source: "application.action_dispatch"
        )

        expect(captured_context[:request_params]).to include("name")
      end

      it "does not override an existing request in context" do
        custom_env = Rack::MockRequest.env_for("/custom-path")
        custom_request = ActionDispatch::Request.new(custom_env)

        captured_context = nil
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call) do |_err, ctx|
          captured_context = ctx
        end

        reporter.report(error,
          handled: false,
          severity: :error,
          context: { request: custom_request },
          source: "application.action_dispatch"
        )

        expect(captured_context[:request_url]).to eq("/custom-path")
      end
    end

    context "deduplication with middleware" do
      before do
        Thread.current[:rails_error_dashboard_request_env] = env
      end

      it "skips duplicate report from rack.middleware for same error" do
        # First report: subscriber captures error
        expect(RailsErrorDashboard::Commands::LogError).to receive(:call).once

        reporter.report(error,
          handled: false,
          severity: :error,
          context: {},
          source: "application.action_dispatch"
        )

        # Second report: middleware catches same error — should be skipped
        reporter.report(error,
          handled: false,
          severity: :error,
          context: { request: ActionDispatch::Request.new(env) },
          source: "rack.middleware"
        )
      end

      it "does not skip middleware report for a different error" do
        other_error = RuntimeError.new("different error")
        other_error.set_backtrace([ "app/models/user.rb:5" ])

        expect(RailsErrorDashboard::Commands::LogError).to receive(:call).twice

        reporter.report(error,
          handled: false,
          severity: :error,
          context: {},
          source: "application.action_dispatch"
        )

        reporter.report(other_error,
          handled: false,
          severity: :error,
          context: { request: ActionDispatch::Request.new(env) },
          source: "rack.middleware"
        )
      end

      it "does not skip non-middleware sources" do
        expect(RailsErrorDashboard::Commands::LogError).to receive(:call).twice

        reporter.report(error,
          handled: false,
          severity: :error,
          context: {},
          source: "application.action_dispatch"
        )

        # Same error reported from a different (non-middleware) source
        reporter.report(error,
          handled: false,
          severity: :error,
          context: {},
          source: "application.controller"
        )
      end
    end

    context "when outside an HTTP request (background job)" do
      before do
        Thread.current[:rails_error_dashboard_request_env] = nil
      end

      it "processes the report normally without enrichment" do
        captured_context = nil
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call) do |_err, ctx|
          captured_context = ctx
        end

        reporter.report(error,
          handled: false,
          severity: :error,
          context: { job: double(class: double(name: "TestJob"), job_id: "123", queue_name: "default", arguments: [], executions: 0) },
          source: "active_job"
        )

        expect(captured_context[:request_url]).to include("Background Job")
      end
    end

    context "when source is rack.middleware without prior subscriber report" do
      before do
        Thread.current[:rails_error_dashboard_request_env] = env
      end

      it "processes the report (no prior report to dedup against)" do
        expect(RailsErrorDashboard::Commands::LogError).to receive(:call)

        reporter.report(error,
          handled: false,
          severity: :error,
          context: { request: ActionDispatch::Request.new(env) },
          source: "rack.middleware"
        )
      end
    end

    # Sidekiq isn't loaded here: RED knows its exceptions by name.
    # test/pre_release/chaos/phase_r_sidekiq.rb runs a real one.
    context "when Sidekiq's executor reports a failed job" do
      let(:stored) { [] }

      before do
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call) { |error, context| stored << [ error, context ] }
      end

      # Each constant is named as it is assigned.
      def load_sidekiq(version, running: {})
        sidekiq = stub_const("Sidekiq", Module.new)
        sidekiq.const_set(:VERSION, version)
        sidekiq.const_set(:Shutdown, Class.new(Interrupt))
        retries = sidekiq.const_set(:JobRetry, Class.new)
        retries.const_set(:Handled, Class.new(RuntimeError))
        retries.const_set(:Skip, Class.new(retries::Handled))
        sidekiq.const_set(:Context, Module.new).define_singleton_method(:current) { running }
      end

      # What Sidekiq raises in place of the job's error.
      def in_place_of(job_error, signal)
        begin
          raise job_error
        rescue StandardError
          raise signal
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        e
      end

      def report(error, context: {}, **options)
        reporter.report(error, handled: false, severity: :error, context: context, source: "job.sidekiq", **options)
      end

      it "stores the job's own error for one Sidekiq will retry (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("7.3.0")
        report(in_place_of(error, Sidekiq::JobRetry::Handled))

        expect(stored.map(&:first)).to contain_exactly(equal(error))
      end

      it "stores nothing for Skip from 7.3.0, an interrupted iterable job (hardening-1-0-rc2/REQ-190)" do
        %w[7.3.0 7.3.10 8.1.8 10.0.0].each do |version|
          load_sidekiq(version)
          report(in_place_of(StandardError.new("interrupted"), Sidekiq::JobRetry::Skip))
        end

        expect(stored).to be_empty
      end

      it "stores Skip's cause before 7.3.0, a failure Sidekiq will retry (hardening-1-0-rc2/REQ-190)" do
        errors = %w[6.5.12 7.2.4].map do |version|
          load_sidekiq(version)
          StandardError.new("failed on #{version}").tap { |error| report(in_place_of(error, Sidekiq::JobRetry::Skip)) }
        end

        expect(stored.map(&:first)).to match([ equal(errors.first), equal(errors.last) ])
      end

      it "stores nothing for a job killed at shutdown, or a signal with no cause (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("7.2.4")
        [ Sidekiq::Shutdown, Sidekiq::JobRetry::Handled, Sidekiq::JobRetry::Skip ].each { |signal| report(signal.new) }

        expect(stored).to be_empty
      end

      it "stores an error the job already reported once (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("8.1.8")
        report(error, source: "application")
        report(in_place_of(error, Sidekiq::JobRetry::Handled))

        expect(stored.map(&:first)).to contain_exactly(equal(error))
      end

      it "stores an error the job only warned about, which RED had skipped (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("8.1.8")
        report(error, handled: true, severity: :warning)
        report(in_place_of(error, Sidekiq::JobRetry::Handled))

        expect(stored.map(&:first)).to contain_exactly(equal(error))
      end

      it "stores a frozen error (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("8.1.8")
        report(error.freeze)

        expect(stored.map(&:first)).to contain_exactly(equal(error))
      end

      it "takes the class and id from Sidekiq for a job whose class doesn't load (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("8.1.8", running: { class: "MissingJob", jid: "jid-9" })
        report(NameError.new("uninitialized constant MissingJob"))

        context = stored.first.last
        expect(context[:request_url]).to eq("Sidekiq: MissingJob")
        expect(JSON.parse(context[:request_params])).to include("job_class" => "MissingJob", "job_id" => "jid-9")
      end

      it "asks Sidekiq for no job where the context has one, or a request (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("8.1.8", running: { class: "RunningJob", jid: "jid-9" })
        report(error, context: { job_class: "OwnJob", jid: "jid-1" })
        report(error, context: { request: ActionDispatch::Request.new(env) })

        expect(stored.map { |_, context| context[:request_url] }).to eq([ "Sidekiq: OwnJob", "/users?name=XXX" ])
      end

      it "stores the error when Sidekiq's context can't be read (hardening-1-0-rc2/REQ-190)" do
        load_sidekiq("8.1.8")
        Sidekiq::Context.define_singleton_method(:current) { raise "no context" }
        report(error)

        expect(stored.map(&:first)).to contain_exactly(equal(error))
      end

      it "changes nothing with Sidekiq not loaded (hardening-1-0-rc2/REQ-190)" do
        hide_const("Sidekiq")
        wrapped = in_place_of(error, RuntimeError.new("wrapped"))
        report(wrapped)

        expect(stored.map(&:first)).to contain_exactly(equal(wrapped))
        expect(stored.first.last).to include(request_url: "job.sidekiq", request_params: "{}")
      end
    end

    it "skips handled warnings" do
      expect(RailsErrorDashboard::Commands::LogError).not_to receive(:call)

      reporter.report(error,
        handled: true,
        severity: :warning,
        context: {}
      )
    end

    it "does not propagate exceptions from error logging" do
      allow(RailsErrorDashboard::Commands::LogError).to receive(:call).and_raise(RuntimeError, "DB down")

      expect {
        reporter.report(error, handled: false, severity: :error, context: {})
      }.not_to raise_error
    end

    context "re-entrancy guard (issue #114)" do
      after do
        Thread.current[:rails_error_dashboard_logging] = nil
      end

      it "skips recursive calls when already logging" do
        Thread.current[:rails_error_dashboard_logging] = true

        expect(RailsErrorDashboard::Commands::LogError).not_to receive(:call)

        reporter.report(error, handled: false, severity: :error, context: {})
      end

      it "clears the guard after successful logging" do
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call)

        reporter.report(error, handled: false, severity: :error, context: {})

        expect(Thread.current[:rails_error_dashboard_logging]).to be_nil
      end

      it "clears the guard even when logging raises" do
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call).and_raise(RuntimeError, "DB down")

        reporter.report(error, handled: false, severity: :error, context: {})

        expect(Thread.current[:rails_error_dashboard_logging]).to be_nil
      end

      it "prevents recursive error capture when LogError triggers an error" do
        call_count = 0
        allow(RailsErrorDashboard::Commands::LogError).to receive(:call) do
          call_count += 1
          # Simulate LogError triggering another Rails.error.report (e.g., Redis down)
          if call_count == 1
            reporter.report(
              RuntimeError.new("Redis connection refused"),
              handled: false,
              severity: :error,
              context: {}
            )
          end
        end

        reporter.report(error, handled: false, severity: :error, context: {})

        # LogError should only be called ONCE — the recursive call is blocked
        expect(call_count).to eq(1)
      end
    end
  end
end
