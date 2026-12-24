# frozen_string_literal: true

require "rails_helper"

# The chaos tests find their errors by message. When the 16 random hex
# characters at the end of one are all digits, about once in 1,800, the
# sensitive-data filter reads them as a card number and stores "[FILTERED]",
# and the lookup finds nothing: phase E's E0 failed that way (hardening-1-0-rc2,
# REQ-77). A letter before them leaves no word boundary for the filter to match.
RSpec.describe "The chaos tests' probe messages" do
  let(:root) { RailsErrorDashboard::Engine.root }

  it "put a letter before every 16 or more random hex characters (hardening-1-0-rc2/REQ-77)" do
    offenders = Dir[root.join("test/pre_release/**/*.rb")].sort.flat_map do |path|
      File.readlines(path).each_with_index.filter_map do |line, index|
        exposed = line.scan(/(.)#\{SecureRandom\.hex\((\d+)\)\}/).any? { |before, bytes| bytes.to_i >= 8 && !before.match?(/\w/) }
        "#{Pathname(path).relative_path_from(root)}:#{index + 1}" if exposed
      end
    end

    expect(offenders).to be_empty
  end

  it "would lose a probe whose random part is all digits, and keeps one with a letter before it (hardening-1-0-rc2/REQ-77)" do
    filter = ->(message) { RailsErrorDashboard::Services::SensitiveDataFilter.filter_attributes(message: message)[:message] }

    expect(filter.call("subscriber probe 1234567890123456")).to eq("subscriber probe [FILTERED]")
    expect(filter.call("subscriber probe p1234567890123456")).to eq("subscriber probe p1234567890123456")
  end
end
