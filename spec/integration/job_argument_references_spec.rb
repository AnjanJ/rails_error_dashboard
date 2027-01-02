# frozen_string_literal: true

require "rails_helper"

module JobArgumentReferencesSpec
  # A record with a column that no filter_parameters entry names.
  class Customer < ActiveRecord::Base
    self.table_name = "red_job_argument_customers"
  end

  class FailingJob < ActiveJob::Base
    # Active Job's own log lines inspect the arguments, which reads a relation.
    self.log_arguments = false

    def perform(*) = raise(ArgumentError, "the job failed")
  end
end

# hardening-1-0-rc2/REQ-189. A failed job's arguments were stored with to_json,
# which writes a record as all of its columns, so a customer's phone number was
# in the error's row, and in the webhook and the Copy for LLM text made from it.
RSpec.describe "The arguments of a failed job" do
  let(:customers) { JobArgumentReferencesSpec::Customer }
  let(:job_class) { JobArgumentReferencesSpec::FailingJob }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:phone) { "+1-555-010-4477" }
  let(:customer) { customers.create!(name: "Nadia Petrov", phone: phone) }
  let(:reference) { customer.to_global_id.to_s }

  before(:all) do
    ActiveRecord::Base.lease_connection.create_table(JobArgumentReferencesSpec::Customer.table_name, if_not_exists: true) do |t|
      t.string :name
      t.string :phone
    end
    JobArgumentReferencesSpec::Customer.reset_column_information
  end

  after(:all) do
    ActiveRecord::Base.lease_connection.drop_table(JobArgumentReferencesSpec::Customer.table_name, if_exists: true)
  end

  before { RailsErrorDashboard.configuration.sampling_rate = 1.0 }

  # Runs the job from the queue inside the executor, which is what reports a
  # worker's failed job, then RED's own job if the capture is async.
  def fail_from_queue(*arguments)
    job_class.perform_later(*arguments)
    expect_failure { perform_enqueued_jobs(only: job_class) }
    perform_enqueued_jobs(only: RailsErrorDashboard::AsyncErrorLoggingJob)
  end

  def fail_now(*arguments)
    expect_failure { job_class.perform_now(*arguments) }
  end

  def expect_failure(&block)
    expect { Rails.application.executor.wrap(&block) }.to raise_error(ArgumentError, "the job failed")
  end

  def stored_params
    expect(logs.pluck(:error_type)).to eq([ "ArgumentError" ])
    logs.last.request_params
  end

  def stored_arguments = JSON.parse(stored_params)["arguments"]

  %i[sync async].each do |mode|
    it "has a reference to a record, not its columns, with #{mode} capture (hardening-1-0-rc2/REQ-189)" do
      RailsErrorDashboard.configuration.async_logging = mode == :async

      fail_from_queue(customer)

      expect(reference).to match(%r{\Agid://.+/JobArgumentReferencesSpec::Customer/\d+\z})
      expect(stored_arguments).to eq([ reference ])
      expect(stored_params).not_to include(phone)
    end

    it "has references inside hashes and arrays too, with #{mode} capture (hardening-1-0-rc2/REQ-189)" do
      RailsErrorDashboard.configuration.async_logging = mode == :async

      fail_from_queue({ "buyer" => customer, "note" => "rush" }, [ 7, [ customer ] ])

      expect(stored_arguments).to eq([ { "buyer" => reference, "note" => "rush" }, [ 7, [ reference ] ] ])
      expect(stored_params).not_to include(phone)
    end
  end

  it "has the class name of an unsaved record, which has no reference (hardening-1-0-rc2/REQ-189)" do
    fail_now(customers.new(phone: phone))

    expect(stored_arguments).to eq([ "JobArgumentReferencesSpec::Customer" ])
  end

  it "has a relation's class name, and doesn't load it (hardening-1-0-rc2/REQ-189)" do
    customer
    relation = customers.where(name: "Nadia Petrov")
    reads = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      reads << payload[:sql] if payload[:sql].match?(/SELECT.*#{customers.table_name}/i)
    end

    fail_now(relation)

    expect(reads).to eq([])
    expect(relation).not_to be_loaded
    expect(stored_arguments).to eq([ relation.class.name ])
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end

# hardening-1-0-rc2/REQ-203. What a host adds to a capture's context was stored
# the same way: a record passed there was all of its columns in the row.
RSpec.describe "The context a host gives a capture" do
  let(:customers) { JobArgumentReferencesSpec::Customer }
  let(:phone) { "+1-555-010-4477" }
  let(:customer) { customers.create!(name: "Nadia Petrov", phone: phone) }
  let(:reference) { customer.to_global_id.to_s }
  let(:error) { ArgumentError.new("the checkout failed") }

  before(:all) do
    ActiveRecord::Base.lease_connection.create_table(JobArgumentReferencesSpec::Customer.table_name, if_not_exists: true) do |t|
      t.string :name
      t.string :phone
    end
    JobArgumentReferencesSpec::Customer.reset_column_information
  end

  after(:all) do
    ActiveRecord::Base.lease_connection.drop_table(JobArgumentReferencesSpec::Customer.table_name, if_exists: true)
  end

  before { RailsErrorDashboard.configuration.sampling_rate = 1.0 }

  def stored_params
    perform_enqueued_jobs(only: RailsErrorDashboard::AsyncErrorLoggingJob)
    logs = RailsErrorDashboard::ErrorLog.where(error_type: "ArgumentError")
    expect(logs.count).to eq(1)
    logs.first.request_params
  end

  %i[sync async].each do |mode|
    describe "with #{mode} capture" do
      before { RailsErrorDashboard.configuration.async_logging = mode == :async }

      %i[params additional_context metadata].each do |key|
        it "has references to the records in #{key}, not their columns (hardening-1-0-rc2/REQ-203)" do
          given = { buyer: customer, cart: { owner: customer, note: "rush" }, seen: [ 7, [ customer ] ] }

          Rails.error.report(error, handled: false, context: { key => given })

          params = stored_params
          expect(JSON.parse(params)).to eq(
            "buyer" => reference, "cart" => { "owner" => reference, "note" => "rush" }, "seen" => [ 7, [ reference ] ]
          )
          expect(params).not_to include(phone)
        end
      end

      it "has references in a manual report's metadata (hardening-1-0-rc2/REQ-203)" do
        RailsErrorDashboard::ManualErrorReporter.report(
          error_type: "ArgumentError", message: "the checkout failed", metadata: { buyer: customer, step: "pay" }
        )

        params = stored_params
        expect(JSON.parse(params)).to eq("buyer" => reference, "step" => "pay")
        expect(params).not_to include(phone)
      end

      it "has the class name of an unsaved record (hardening-1-0-rc2/REQ-203)" do
        Rails.error.report(error, handled: false, context: { params: { buyer: customers.new(phone: phone) } })

        expect(JSON.parse(stored_params)).to eq("buyer" => "JobArgumentReferencesSpec::Customer")
      end
    end
  end

  # sync and async store the same user, whichever key the host gives.
  %i[sync async].each do |mode|
    it "has its user's id, taken in one order, with #{mode} capture (hardening-1-0-rc2/REQ-203)" do
      RailsErrorDashboard.configuration.async_logging = mode == :async
      other = customers.create!(name: "Ines Duarte")
      unsaved = customers.new
      given = {
        "first" => { current_user: customer, user_id: 987_001, user: other },
        "second" => { current_user: unsaved, user_id: 987_001, user: other },
        "third" => { current_user: unsaved, user: other }
      }

      given.each { |message, context| RailsErrorDashboard::Commands::LogError.call(ArgumentError.new(message), context) }
      perform_enqueued_jobs(only: RailsErrorDashboard::AsyncErrorLoggingJob)

      expect(RailsErrorDashboard::ErrorLog.pluck(:message, :user_id).to_h)
        .to eq("first" => customer.id, "second" => 987_001, "third" => other.id)
    end
  end

  # RED's job runs where the request's Current is empty.
  %i[sync async].each do |mode|
    describe "with Current.user set, and #{mode} capture" do
      before do
        RailsErrorDashboard.configuration.async_logging = mode == :async
        stub_const("Current", Class.new(ActiveSupport::CurrentAttributes) { attribute :user })
        Current.user = customer
      end

      after { Current.reset }

      def stored_user_ids
        Current.reset
        perform_enqueued_jobs(only: RailsErrorDashboard::AsyncErrorLoggingJob)
        RailsErrorDashboard::ErrorLog.pluck(:message, :user_id).to_h
      end

      def report_manually(message, **given)
        RailsErrorDashboard::ManualErrorReporter.report(error_type: "ArgumentError", message: message, **given)
      end

      def log_error(message, **given)
        RailsErrorDashboard::Commands::LogError.call(ArgumentError.new(message), given)
      end

      it "has that user's id, through each way to report (hardening-1-0-rc2/REQ-203)" do
        report_manually("manual")
        log_error("direct")
        Rails.error.report(ArgumentError.new("reporter"), handled: false)

        expect(stored_user_ids).to eq("manual" => customer.id, "direct" => customer.id, "reporter" => customer.id)
      end

      it "has the user the host gave instead, when it gave one (hardening-1-0-rc2/REQ-203)" do
        other = customers.create!(name: "Ines Duarte")
        report_manually("manual", user_id: 987_001)
        log_error("direct", user_id: 987_001)
        log_error("record", user: other)

        expect(stored_user_ids).to eq("manual" => 987_001, "direct" => 987_001, "record" => other.id)
      end

      it "has no user when there is none anywhere (hardening-1-0-rc2/REQ-203)" do
        Current.user = nil
        report_manually("manual")
        log_error("direct")

        expect(stored_user_ids).to eq("manual" => nil, "direct" => nil)
      end
    end
  end

  # A record on the queue is looked up again when RED's job runs.
  describe "with async capture, when the record is deleted before RED's job runs" do
    before { RailsErrorDashboard.configuration.async_logging = true }

    it "is stored with a manual report (hardening-1-0-rc2/REQ-203)" do
      reference
      RailsErrorDashboard::ManualErrorReporter.report(
        error_type: "ArgumentError", message: "the checkout failed", metadata: { buyer: customer }
      )
      customer.destroy!

      expect(JSON.parse(stored_params)).to eq("buyer" => reference)
    end

    %i[current_user user].each do |key|
      it "is stored with the id of the record given as #{key} (hardening-1-0-rc2/REQ-203)" do
        id = customer.id
        RailsErrorDashboard::Commands::LogError.call(error, key => customer)
        customer.destroy!
        perform_enqueued_jobs(only: RailsErrorDashboard::AsyncErrorLoggingJob)

        expect(RailsErrorDashboard::ErrorLog.pluck(:error_type, :user_id)).to eq([ [ "ArgumentError", id ] ])
      end
    end

    it "is stored with a direct LogError.call, a later key winning as in a sync one (hardening-1-0-rc2/REQ-203)" do
      reference
      RailsErrorDashboard::Commands::LogError.call(
        error, params: { buyer: customer, step: 1 }, additional_context: { step: 2 }, metadata: { seen: [ customer ], step: 3 }
      )
      customer.destroy!

      expect(JSON.parse(stored_params)).to eq("buyer" => reference, "step" => 3, "seen" => [ reference ])
    end
  end
end
