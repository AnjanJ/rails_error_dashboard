# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-138: on a dashboard page a cache error is a miss.
RSpec.describe RailsErrorDashboard::Services::DashboardCache do
  let(:store) { ActiveSupport::Cache::MemoryStore.new }

  before { allow(Rails).to receive(:cache).and_return(store) }

  def break_store(*operations)
    operations.each { |operation| allow(store).to receive(operation).and_raise(Errno::ECONNREFUSED, "cache down") }
  end

  it "answers a working store's value without running the block again" do
    runs = 0
    values = Array.new(2) { described_class.fetch("k", expires_in: 1.minute) { runs += 1 } }

    expect(values).to eq([ 1, 1 ])
    expect(described_class.read("k")).to eq(1)
  end

  it "passes the options on" do
    described_class.fetch("fetched", expires_in: 1.minute) { 1 }
    described_class.write("written", 1, expires_in: 1.minute)

    travel_to(2.minutes.from_now) do
      expect([ described_class.read("fetched"), described_class.read("written") ]).to eq([ nil, nil ])
    end
  end

  it "runs the block once when the store cannot be read" do
    break_store(:fetch)
    runs = 0

    expect(described_class.fetch("k") { runs += 1 }).to eq(1)
    expect(runs).to eq(1)
  end

  it "keeps the block's answer, without running it again, when the store cannot be written" do
    allow(store).to receive(:write_entry).and_raise(Errno::EPIPE)
    [ "answer", nil ].each do |answer|
      runs = 0
      result = described_class.fetch("k") do
        runs += 1
        answer
      end

      expect([ result, runs ]).to eq([ answer, 1 ])
    end
  end

  it "passes the block's own error through, and does not run it again" do
    runs = 0
    failing = lambda do
      described_class.fetch("k") do
        runs += 1
        raise ActiveRecord::StatementInvalid, "no such table"
      end
    end

    expect(&failing).to raise_error(ActiveRecord::StatementInvalid)
    expect(runs).to eq(1)

    break_store(:fetch)
    expect(&failing).to raise_error(ActiveRecord::StatementInvalid)
    expect(runs).to eq(2)
  end

  it "reads nil and writes false when the store raises" do
    break_store(:read, :write)

    expect(described_class.read("k")).to be_nil
    expect(described_class.write("k", 1)).to be(false)
  end

  it "takes a host without a cache as a miss" do
    allow(Rails).to receive(:cache).and_return(nil)

    expect(described_class.fetch("k") { 1 }).to eq(1)
    expect(described_class.read("k")).to be_nil
    expect(described_class.write("k", 1)).to be(false)
  end
end
