# frozen_string_literal: true

require "rails_helper"

# A host's own model, with a table of its own.
module OwnTransactionsSpec
  class Order < ActiveRecord::Base
    self.table_name = "own_transactions_spec_orders"
  end
end

# hardening-1-0-rc2/REQ-121. A trail is what the host did before the error, and
# RED's own code runs with it set aside (BreadcrumbCollector.without_trail). The
# harvest empties the trail but leaves it open, so the BEGIN, SAVEPOINT and
# COMMIT of one capture's writes used to be on the next one's: 8 crumbs of the
# 40 a trail holds. The first error of all had its application's INSERT.
#
# Committed rows (:non_transactional): inside a test's transaction every BEGIN
# would be a SAVEPOINT.
RSpec.describe "RED's own transactions in a capture's breadcrumbs", :non_transactional do
  self.use_transactional_tests = false

  let(:config) { RailsErrorDashboard.configuration }
  let(:collector) { RailsErrorDashboard::Services::BreadcrumbCollector }
  let(:subscriber) { RailsErrorDashboard::Subscribers::BreadcrumbSubscriber }
  let(:errors) { RailsErrorDashboard::ErrorLog }
  let(:order) { OwnTransactionsSpec::Order }

  control = /\A(BEGIN|SAVEPOINT|RELEASE|COMMIT|ROLLBACK)/i

  before(:all) do
    ActiveRecord::Base.lease_connection.create_table(OwnTransactionsSpec::Order.table_name, if_not_exists: true) { |t| t.string :name }
    OwnTransactionsSpec::Order.reset_column_information
  end

  after(:all) do
    ActiveRecord::Base.lease_connection.drop_table(OwnTransactionsSpec::Order.table_name, if_exists: true)
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.enable_breadcrumbs = true
    config.breadcrumb_buffer_size = 1_000
    config.async_logging = false
    config.enable_storm_protection = false
    config.sampling_rate = 1.0
    config.application_name = "Own Transactions"
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    order.count # loads the schema before the trail opens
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

  # What a crumb did, spelt the same on every adapter.
  def verbs(crumbs)
    crumbs.map { |crumb| (crumb[:m] || crumb["m"])[/\A(ROLLBACK TO|\w+)/i].upcase }
  end

  def trail
    verbs(collector.harvest)
  end

  # The transaction statements the block sent, on the trail or not.
  def sent(&block)
    statements = []
    listen = ->(*, payload) { statements << payload[:sql] if payload[:name] == "TRANSACTION" }
    ActiveSupport::Notifications.subscribed(listen, "sql.active_record", &block)
    statements
  end

  # Runs the block as RED's own code runs on a host's thread: in one of its jobs,
  # performed inline. What the block raises is this helper's to raise again.
  def in_red_job(&work)
    raised = nil
    stub_const("OwnTransactionsJob", Class.new(RailsErrorDashboard::ApplicationJob) do
      define_method(:perform) do
        work.call
      rescue StandardError => e
        raised = e
      end
    end)
    OwnTransactionsJob.perform_now
    raise raised if raised
  end

  it "are left out of every capture of a request, and the host's are kept" do
    statements = sent do
      # A new application and group, a new group, the same group again.
      [ "own a", "own b", "own b" ].each_with_index do |message, index|
        order.create!(name: "order #{index}")
        capture(message)
      end
    end

    expect(statements.grep(/SAVEPOINT/i)).not_to be_empty
    expect(statements.grep(control).size).to be > 6 # 6 are the host's
    expect(errors.order(:id).pluck(:message, :occurrence_count)).to eq([ [ "own a", 1 ], [ "own b", 2 ] ])
    expect(errors.order(:id).map { |error| verbs(JSON.parse(error.breadcrumbs)) }).to eq([ %w[BEGIN INSERT COMMIT] ] * 2)
    expect(trail).to eq([])
  end

  it "are left out when one is rolled back" do
    statements = sent do
      in_red_job do
        errors.transaction do
          create(:application)
          raise ActiveRecord::Rollback
        end
      end
    end

    expect(statements.grep(/\AROLLBACK/i)).not_to be_empty
    expect(trail).to eq([])
  end

  it "are left out for a save, a touch, a destroy and a lock in RED's job" do
    error = create(:error_log)
    collector.init_buffer

    statements = sent do
      in_red_job do
        error.update!(message: "changed")
        error.touch
        error.with_lock { error.reload }
        error.transaction { error.reload }
        error.destroy!
      end
    end

    expect(statements.grep(/\ABEGIN/i).size).to eq(5)
    expect(trail).to eq([])
  end

  it "do not hide the host's after them, even when one raised" do
    # An error no RED job rescues, so it passes through the scope too.
    stub_const("OwnTransactionsJob", Class.new(RailsErrorDashboard::ApplicationJob) do
      define_method(:perform) { RailsErrorDashboard::ErrorLog.transaction { RailsErrorDashboard::ErrorLog.first; raise NotImplementedError, "in RED's transaction" } }
    end)
    expect(sent { expect { OwnTransactionsJob.perform_now }.to raise_error(NotImplementedError, "in RED's transaction") }.size).to eq(2)
    expect(trail).to eq([])

    order.transaction { order.create!(name: "kept"); order.transaction(requires_new: true) { order.create!(name: "nested") } }
    order.transaction { order.create!(name: "undone"); raise ActiveRecord::Rollback }

    expect(trail).to eq(%w[BEGIN INSERT SAVEPOINT INSERT RELEASE COMMIT BEGIN INSERT ROLLBACK])
  end

  # Rails sends BEGIN at the first query, here one inside RED's transaction.
  it "do not hide the BEGIN of a transaction the host had not used yet" do
    config.isolate_capture_writes = false # so RED writes inside the host's

    statements = sent do
      order.transaction do
        capture("first")
        capture("second")
        order.create!(name: "after")
      end
    end

    expect(statements.grep(/\ABEGIN/i).size).to eq(1)
    expect(statements.grep(/SAVEPOINT/i).size).to be >= 4 # RED's
    trails = errors.order(:id).map { |error| verbs(JSON.parse(error.breadcrumbs || "[]")) }
    expect([ trails, trail ]).to eq([ [ %w[BEGIN], [] ], %w[INSERT COMMIT] ])
  end

  it "are left out of a capture inside the host's transaction" do
    config.isolate_capture_writes = false

    order.transaction do
      capture("inside the host's")
      order.create!(name: "after")
    end

    expect(verbs(JSON.parse(errors.sole.breadcrumbs))).to eq(%w[BEGIN])
    expect(trail).to eq(%w[INSERT COMMIT])
  end

  it "do not hide what a host's own callback writes during a capture" do
    config.notification_callbacks[:error_logged] = [ ->(_error) { order.create!(name: "audit") } ]
    capture("with a callback")

    expect(trail).to eq(%w[BEGIN INSERT COMMIT])
    expect(order.pluck(:name)).to eq(%w[audit])
  end

  it "cost nothing with no trail open: the transaction is Rails' own" do
    collector.clear_buffer
    config.isolate_capture_writes = false

    # The host's is not begun before RED's first query needs it.
    begun = nil
    allow(RailsErrorDashboard::Services::CaptureWriteGuard).to receive(:send_host_begin).and_wrap_original do |original|
      begun = sent { original.call }
    end
    order.transaction { capture("no trail") }

    expect(begun).to eq([])
    expect(errors.sole.breadcrumbs).to be_nil
    expect(collector.open_trail).to be_nil
    # RED's models take no transaction method of their own.
    expect(errors.method(:transaction).owner).to eq(ActiveRecord::Base.method(:transaction).owner)
    expect(errors.instance_method(:with_transaction_returning_status).owner.name).to start_with("ActiveRecord::")
  end
end
