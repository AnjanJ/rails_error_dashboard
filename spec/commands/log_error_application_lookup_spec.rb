# frozen_string_literal: true

require "rails_helper"

# What a capture does when RED can't look its application up. A connection
# timeout ends it there (hardening-1-0-rc2/REQ-21): another read asks the same
# starved pool, and waited the whole checkout_timeout a second time on the
# request's thread. After any other error it reads the application by name, and
# takes another one only when no other is stored: in a database several
# applications share, Application.first filed the error under the wrong one.
# With none stored it creates its own (hardening-1-0-rc2/REQ-112).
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
    allow(application_model).to receive(:find_or_create_by_name).and_raise(error_class, message)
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
    allow(application_model).to receive(:first).and_call_original

    result = :unset
    statements = application_statements { expect { result = capture }.not_to raise_error }

    expect(result).to be_nil
    expect(application_model).not_to have_received(:first)
    expect(statements).to eq([])
    expect(logs.count).to eq(0)
  end

  it "doesn't ask a third time when the read by name times out (hardening-1-0-rc2/REQ-21)" do
    application_model.create!(name: "Another App")
    lookup_fails(ActiveRecord::StatementInvalid)
    allow(application_model).to receive(:find_by).and_raise(ActiveRecord::ConnectionTimeoutError, "could not obtain a connection")

    result = :unset
    expect(application_statements { result = capture }).to eq([])

    expect(application_model).to have_received(:find_by).once
    expect(result).to be_nil
    expect(logs.count).to eq(0)
  end

  it "takes the only application there is after any other error (hardening-1-0-rc2/REQ-21, REQ-112)" do
    only = application_model.create!(name: "Fallback App")
    lookup_fails(ActiveRecord::StatementInvalid)

    result = capture

    expect(result).to be_a(logs)
    expect(result.application_id).to eq(only.id)
    expect(application_model.count).to eq(1)
  end

  it "files the error under its own application, of several (hardening-1-0-rc2/REQ-112)" do
    application_model.create!(name: "Another App")
    own = application_model.create!(name: own_name)
    # Not a database error: Rails.cache went away, say.
    lookup_fails(IOError)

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
    # A database error, and one that isn't: Rails.cache went away, say.
    [ ActiveRecord::StatementInvalid, IOError ].each do |error_class|
      it "creates its own after #{error_class}, once, and stores the capture (hardening-1-0-rc2/REQ-112)" do
        lookup_fails(error_class)

        results = nil
        lines = failure_lines { results = Array.new(2) { capture } }

        own = application_model.sole
        expect(own.name).to eq(own_name)
        expect(results.map { |result| result&.application_id }).to eq([ own.id, own.id ])
        expect(logs.sole.occurrence_count).to eq(2)
        expect(lines).to eq([ [ "Commands::LogError#find_or_create_application", error_class ] ] * 2)
      end
    end

    # The lookup itself, not a stub of it: the store's cache refuses every read
    # and write of the application's id.
    it "creates its own while Rails.cache is down (hardening-1-0-rc2/REQ-112)" do
      %i[read write].each do |operation|
        allow(Rails.cache).to receive(operation).and_wrap_original do |original, key, *args, **options|
          raise IOError, "cache down" if key.to_s.start_with?("error_dashboard/application_id")

          original.call(key, *args, **options)
        end
      end

      expect(capture&.application&.name).to eq(own_name)
      expect(Rails.cache).to have_received(:read).with("error_dashboard/application_id/#{own_name}")
    end

    it "creates its own in the capture job (hardening-1-0-rc2/REQ-112)" do
      lookup_fails(ActiveRecord::StatementInvalid)

      expect(capture_in_a_job&.application&.name).to eq(own_name)
    end

    context "and the create fails too" do
      before do
        lookup_fails(IOError)
        allow(application_model).to receive(:create!).and_raise(ActiveRecord::StatementInvalid, "insert refused")
      end

      it "gives the capture up with its failure line, and doesn't raise (hardening-1-0-rc2/REQ-112)" do
        result = :unset
        lines = failure_lines { expect { result = capture }.not_to raise_error }

        expect(result).to be_nil
        expect(application_model).to have_received(:create!).once
        expect([ application_model.count, logs.count ]).to eq([ 0, 0 ])
        expect(lines).to eq([
          [ "Commands::LogError#find_or_create_application", IOError ],
          [ "Commands::LogError#capture", ActiveRecord::StatementInvalid ]
        ])
      end

      it "raises the store's error in the capture job, which is tried again (hardening-1-0-rc2/REQ-112)" do
        expect { capture_in_a_job }.to raise_error(ActiveRecord::StatementInvalid, "insert refused")
        expect(logs.count).to eq(0)
      end
    end
  end

  context "when the read by name fails too" do
    before do
      application_model.create!(name: "Another App")
      lookup_fails(IOError)
      allow(application_model).to receive(:find_by).and_raise(ActiveRecord::StatementInvalid, "still down")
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
  # transaction, which the failed statement may have ended (PostgreSQL). The
  # reads are refused there too, and nothing reaches the host.
  it "raises nothing inside a host's transaction that a failed lookup ended (hardening-1-0-rc2/REQ-112)" do
    RailsErrorDashboard.configuration.isolate_capture_writes = false
    %w[First Second].each { |name| application_model.create!(name: name) }
    allow(application_model).to receive(:find_or_create_by_name) { application_model.connection.execute("SELECT no_such_column FROM #{application_model.table_name}") }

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
