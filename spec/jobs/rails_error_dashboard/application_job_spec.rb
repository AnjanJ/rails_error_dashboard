# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::ApplicationJob do
  # These two helpers decide whether a capture was handed off or silently
  # dropped. Both the ordinary async capture path (Commands::LogError) and the
  # storm flush (StormProtection::Gate) branch on them, so they are unit-tested
  # here rather than only through those callers.
  describe ".enqueued?" do
    it "is false when perform_later returned nil" do
      expect(described_class.enqueued?(nil)).to be(false)
    end

    it "is false when perform_later returned false (Rails 7.2+ swallowed EnqueueError)" do
      expect(described_class.enqueued?(false)).to be(false)
    end

    it "is false when the job reports it was not successfully enqueued" do
      job = double("job", successfully_enqueued?: false)

      expect(described_class.enqueued?(job)).to be(false)
    end

    it "is true when the job reports a successful enqueue" do
      job = double("job", successfully_enqueued?: true)

      expect(described_class.enqueued?(job)).to be(true)
    end
  end

  describe ".enqueue_failure_reason" do
    it "prefers the adapter's own enqueue_error message" do
      job = double("job", enqueue_error: ActiveJob::EnqueueError.new("queue store down"))

      expect(described_class.enqueue_failure_reason(job)).to eq("queue store down")
    end

    it "describes the falsy return when there is no enqueue_error to report" do
      expect(described_class.enqueue_failure_reason(false)).to eq("perform_later returned false")
    end

    it "describes the return value when enqueue_error is nil" do
      job = double("job", enqueue_error: nil, inspect: "#<Job>")

      expect(described_class.enqueue_failure_reason(job)).to eq("perform_later returned #<Job>")
    end
  end

  # hardening-1-0-rc2/REQ-145. With enqueue_after_transaction_commit on, Rails
  # holds a job back until the host's transaction commits: a rollback drops it,
  # perform_later says it was queued, and before Rails 8.1 (which runs the
  # enqueue callbacks at the commit too) a queue kept in the host's database
  # writes its row outside the scope that keeps RED's work off the trail (REQ-121).
  #
  # Committed rows (:non_transactional): Rails defers to no transaction of a test's.
  describe "a job enqueued in a host transaction (hardening-1-0-rc2/REQ-145)", :non_transactional do
    self.use_transactional_tests = false

    order = Class.new(ActiveRecord::Base) { self.table_name = "application_job_spec_orders" }
    row = Class.new(ActiveRecord::Base) { self.table_name = "application_job_spec_queue" }

    # A queue kept in the host's database. Rails 7.2's :default asks the adapter,
    # and most answer true; later versions never ask.
    let(:queue) do
      Class.new(ActiveJob::QueueAdapters::AbstractAdapter) do
        define_method(:enqueue) { |job| row.create!(name: job.class.name) }
        define_method(:enqueue_after_transaction_commit?) { true }
      end.new
    end
    let(:collector) { RailsErrorDashboard::Services::BreadcrumbCollector }
    let(:job) { RailsErrorDashboard::RetentionCleanupJob }

    before(:all) do
      [ order, row ].each do |model|
        ActiveRecord::Base.lease_connection.create_table(model.table_name, force: true) { |t| t.string :name }
        model.reset_column_information
      end
    end

    after(:all) do
      [ order, row ].each { |model| ActiveRecord::Base.lease_connection.drop_table(model.table_name, if_exists: true) }
    end

    before do
      RailsErrorDashboard.reset_configuration!
      RailsErrorDashboard.configuration.enable_breadcrumbs = true
      [ order, row ].each(&:count) # loads the schemas before the trail opens
      allow_any_instance_of(ActiveJob::Base).to receive(:queue_adapter).and_return(queue)
      RailsErrorDashboard::Subscribers::BreadcrumbSubscriber.subscribe!
      collector.init_buffer
    end

    after do
      RailsErrorDashboard::Subscribers::BreadcrumbSubscriber.unsubscribe!
      collector.clear_buffer
      RailsErrorDashboard.reset_configuration!
    end

    def trail
      collector.harvest.map do |crumb|
        message = crumb.transform_keys(&:to_s).fetch("m")
        [ message[/\A\w+/].upcase, message[/application_job_spec_(\w+)/, 1] ].compact.join(" ")
      end
    end

    # What a host can set: Rails 8.0 replaced 7.2's three names with true and false.
    settings = ActiveJob.version < Gem::Version.new("8.0") ? %i[always default] : [ true ]
    settings.each do |setting|
      context "with the host's enqueue_after_transaction_commit = #{setting.inspect}" do
        around do |example|
          was = ActiveJob::Base.enqueue_after_transaction_commit
          ActiveJob::Base.enqueue_after_transaction_commit = setting
          example.run
        ensure
          ActiveJob::Base.enqueue_after_transaction_commit = was
        end

        it "reaches the queue at once and leaves no breadcrumb", :aggregate_failures do
          queued = nil
          order.transaction do
            order.create!(name: "host's")
            job.perform_later
            queued = row.pluck(:name)
          end
          left = trail

          expect(queued).to eq([ job.name ])
          expect(row.count).to eq(1)
          expect(left).to eq([ "BEGIN", "INSERT orders", "SELECT queue", "COMMIT" ])
        end

        it "still holds back the host's own jobs" do
          host_job = stub_const("ApplicationJobSpecHostJob", Class.new(ActiveJob::Base))
          queued = nil
          order.transaction do
            order.create!(name: "host's")
            host_job.perform_later
            queued = row.count
          end

          expect(queued).to eq(0)
          expect(row.pluck(:name)).to eq([ "ApplicationJobSpecHostJob" ])
        end

        it "is reported as not queued when the queue refuses it" do
          allow(queue).to receive(:enqueue).and_raise(ActiveJob::EnqueueError, "queue store down")
          enqueued = order.transaction do
            order.create!(name: "host's")
            described_class.enqueued?(job.perform_later) # asked at once, as a capture asks
          end

          expect(enqueued).to be(false)
        end

        # Rails 8.0 warns about 7.2's names on every enqueue.
        it "gives the host no deprecation warning" do
          warnings = []
          allow(ActiveJob.deprecator).to receive(:warn) { |message, *| warnings << message }
          order.transaction { job.perform_later }

          expect(warnings).to eq([])
        end
      end
    end
  end
end
