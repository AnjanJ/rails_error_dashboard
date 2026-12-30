# frozen_string_literal: true

require "rails_helper"

# What a capture does when RED can't look its application up. The lookup is one
# read by name, and a create when there is none, both in the database: when one
# fails, the capture ends as after any other failed write, and is never filed
# under another application (hardening-1-0-rc2/REQ-112). It isn't asked again: a
# starved pool would be waited for twice, on the request's thread
# (hardening-1-0-rc2/REQ-21). What works while Rails.cache is down is in
# spec/integration/application_lookup_spec.rb too, for every caller.
RSpec.describe RailsErrorDashboard::Commands::LogError, "application lookup" do
  let(:application_model) { RailsErrorDashboard::Application }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:own_name) { "Lookup App" }

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.application_name = own_name
  end

  after { RailsErrorDashboard.reset_configuration! }

  def exception
    ArgumentError.new("lookup").tap { |error| error.set_backtrace([ "#{Rails.root}/app/models/widget.rb:3:in 'load'" ]) }
  end

  def capture = described_class.call(exception, {})

  def capture_in_a_job = described_class.new(exception, {}, worker: true).call

  def lookup_fails(error_class, message = "boom")
    allow(application_model).to receive(:find_by).and_raise(error_class, message)
  end

  def cache_is_down
    %i[read write].each { |operation| allow(Rails.cache).to receive(operation).and_raise(IOError, "cache down") }
  end

  # The statements on the applications table this thread runs in the block.
  def application_statements
    here = Thread.current
    statements = []
    record = lambda do |*, payload|
      statements << payload[:sql] if Thread.current == here && payload[:sql].include?(application_model.table_name)
    end
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { yield }
    statements
  end

  # The failures RED reported in the block: where, and the error's class.
  def failure_lines
    lines = []
    allow(RailsErrorDashboard::Services::CaptureFailureLog).to receive(:report).and_wrap_original do |original, site, *args, **options, &block|
      lines << [ site, args.first.class ]
      original.call(site, *args, **options, &block)
    end
    yield
    lines
  end

  it "doesn't ask again after a connection timeout, and returns nil without raising (hardening-1-0-rc2/REQ-21)" do
    application_model.create!(name: own_name)
    lookup_fails(ActiveRecord::ConnectionTimeoutError, "could not obtain a connection from the pool")

    result = :unset
    statements = application_statements { expect { result = capture }.not_to raise_error }

    expect(result).to be_nil
    expect(application_model).to have_received(:find_by).once
    expect(statements).to eq([])
    expect(logs.count).to eq(0)
  end

  it "doesn't ask again when the create times out (hardening-1-0-rc2/REQ-21)" do
    application_model.create!(name: "Another App")
    allow(application_model).to receive(:create!).and_raise(ActiveRecord::ConnectionTimeoutError, "could not obtain a connection")

    result = :unset
    statements = application_statements { result = capture }

    expect(application_model).to have_received(:create!).once
    expect(statements.size).to eq(1), statements.join("\n") # the read by name
    expect(result).to be_nil
    expect(logs.count).to eq(0)
  end

  it "isn't filed under the only application there is after any other error (hardening-1-0-rc2/REQ-21, REQ-112)" do
    application_model.create!(name: "Another App")
    lookup_fails(ActiveRecord::StatementInvalid)

    expect(capture).to be_nil

    expect(application_model).to have_received(:find_by).once
    expect(logs.count).to eq(0)
    expect(application_model.pluck(:name)).to eq([ "Another App" ])
  end

  it "files the error under its own application, of several, while Rails.cache is down (hardening-1-0-rc2/REQ-112)" do
    application_model.create!(name: "Another App")
    own = application_model.create!(name: own_name)
    cache_is_down

    expect(capture&.application_id).to eq(own.id)
  end

  context "when several applications are stored, and its own is not" do
    before { %w[First Second].each { |name| application_model.create!(name: name) } }

    it "gives the capture up with its failure line, and doesn't raise (hardening-1-0-rc2/REQ-112)" do
      lookup_fails(ActiveRecord::StatementInvalid)

      result = :unset
      lines = failure_lines { expect { result = capture }.not_to raise_error }

      expect(result).to be_nil
      expect(logs.count).to eq(0)
      expect(lines).to include([ "Commands::LogError#capture", ActiveRecord::StatementInvalid ])
      expect(application_model.pluck(:name)).to contain_exactly("First", "Second")
    end

    # As for any other write the store refused: the job raises, so Active Job
    # runs it again.
    it "raises a store error in the capture job, which is tried again (hardening-1-0-rc2/REQ-112)" do
      lookup_fails(ActiveRecord::StatementInvalid)

      expect { capture_in_a_job }.to raise_error(ActiveRecord::StatementInvalid, "boom")
      expect(logs.count).to eq(0)
    end

    # An error that another attempt would meet again.
    it "drops the capture in the job after an error that isn't the store's (hardening-1-0-rc2/REQ-112)" do
      lookup_fails(ArgumentError)

      expect(capture_in_a_job).to be_nil
      expect(logs.count).to eq(0)
    end
  end

  context "when no application is stored" do
    # The next capture is stored: nothing remembers the failure.
    it "gives the capture up after a store error, and stores the next one (hardening-1-0-rc2/REQ-112)" do
      lookup_fails(ActiveRecord::StatementInvalid)

      result = :unset
      lines = failure_lines { result = capture }

      expect(result).to be_nil
      expect([ application_model.count, logs.count ]).to eq([ 0, 0 ])
      expect(lines).to eq([ [ "Commands::LogError#capture", ActiveRecord::StatementInvalid ] ])

      allow(application_model).to receive(:find_by).and_call_original
      expect(capture&.application&.name).to eq(own_name)
    end

    it "creates its own, once, while Rails.cache is down (hardening-1-0-rc2/REQ-112)" do
      cache_is_down

      results = nil
      lines = failure_lines { results = Array.new(2) { capture } }

      own = application_model.sole
      expect(own.name).to eq(own_name)
      expect(results.map { |result| result&.application_id }).to eq([ own.id, own.id ])
      expect(logs.sole.occurrence_count).to eq(2)
      expect(lines).to eq([])
    end

    it "creates its own in the capture job, while Rails.cache is down (hardening-1-0-rc2/REQ-112)" do
      cache_is_down

      expect(capture_in_a_job&.application&.name).to eq(own_name)
    end

    context "and the create fails" do
      before do
        allow(application_model).to receive(:create!).and_raise(ActiveRecord::StatementInvalid, "insert refused")
      end

      it "gives the capture up with its failure line, and doesn't raise (hardening-1-0-rc2/REQ-112)" do
        result = :unset
        lines = failure_lines { expect { result = capture }.not_to raise_error }

        expect(result).to be_nil
        expect(application_model).to have_received(:create!).once
        expect([ application_model.count, logs.count ]).to eq([ 0, 0 ])
        expect(lines).to eq([ [ "Commands::LogError#capture", ActiveRecord::StatementInvalid ] ])
      end

      it "raises the store's error in the capture job, which is tried again (hardening-1-0-rc2/REQ-112)" do
        expect { capture_in_a_job }.to raise_error(ActiveRecord::StatementInvalid, "insert refused")
        expect(logs.count).to eq(0)
      end
    end
  end

  context "when the read by name fails and Rails.cache is down too" do
    before do
      application_model.create!(name: "Another App")
      cache_is_down
      lookup_fails(ActiveRecord::StatementInvalid, "still down")
    end

    it "gives the capture up without raising (hardening-1-0-rc2/REQ-112)" do
      result = :unset
      expect { result = capture }.not_to raise_error

      expect(result).to be_nil
      expect(logs.count).to eq(0)
    end

    it "raises the store's error in the capture job (hardening-1-0-rc2/REQ-112)" do
      expect { capture_in_a_job }.to raise_error(ActiveRecord::StatementInvalid, "still down")
    end
  end

  # With isolate_capture_writes off, a capture runs inside the host's
  # transaction, which the failed statement may have ended (PostgreSQL).
  # Nothing reaches the host.
  it "raises nothing inside a host's transaction that a failed lookup ended (hardening-1-0-rc2/REQ-112)" do
    RailsErrorDashboard.configuration.isolate_capture_writes = false
    %w[First Second].each { |name| application_model.create!(name: name) }
    allow(application_model).to receive(:find_by) { application_model.connection.execute("SELECT no_such_column FROM #{application_model.table_name}") }

    result = :unset
    expect do
      application_model.transaction(requires_new: true) do
        result = capture
        raise ActiveRecord::Rollback
      end
    end.not_to raise_error

    expect(result).to be_nil
    expect(logs.count).to eq(0)
  end
end
