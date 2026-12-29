# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Services::StoredTime do
  let(:instant) { Time.utc(2026, 11, 2, 2, 0, 0, 123_456) }

  %w[America/New_York Asia/Kolkata UTC].each do |zone|
    it "reads text as the stored UTC time and answers in #{zone} (hardening-1-0-rc2/REQ-120)" do
      Time.use_zone(zone) do
        time = described_class.read("2026-11-02 02:00:00.123456")

        expect(time).to eq(instant)
        expect(time.time_zone.name).to eq(zone)
      end
    end

    it "keeps a time's instant and answers in #{zone} (hardening-1-0-rc2/REQ-120)" do
      Time.use_zone(zone) do
        time = described_class.read(instant)

        expect(time).to eq(instant)
        expect(time.time_zone.name).to eq(zone)
      end
    end
  end

  it "answers a UTC time when the host has no zone (hardening-1-0-rc2/REQ-120)" do
    Time.use_zone(nil) { expect(described_class.read("2026-11-02 02:00:00.123456")).to eq(instant) }
  end

  it "answers nil for nil and for text that is no time (hardening-1-0-rc2/REQ-120)" do
    [ nil, "", "never", "2026-13-45 99:00:00" ].each do |value|
      expect(described_class.read(value)).to be_nil, "#{value.inspect} was read as #{described_class.read(value).inspect}"
    end
  end
end
