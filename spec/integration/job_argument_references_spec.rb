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
