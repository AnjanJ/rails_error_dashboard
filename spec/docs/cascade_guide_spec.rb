# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-129. The grouping guide said detection loads the whole
# lookback long after it read an hour at a time, and two pages said a cascade is
# one error causing another. What they say is checked against the detector and
# the card. jekyll_copies_spec keeps the site's copies equal to these pages.
RSpec.describe "What the docs say about cascades" do
  root = RailsErrorDashboard::Engine.root
  detector = RailsErrorDashboard::Services::CascadeDetector
  # The text under a heading, up to the next one of any level.
  section = lambda do |path, heading|
    root.join(path).read[/^#{Regexp.escape(heading)}\n(.*?)(?=^\#{2,} |\z)/m, 1].to_s
  end
  guide = "docs/features/ADVANCED_ERROR_GROUPING.md"

  it "says detection reads its lookback a slice at a time, with the window after it (hardening-1-0-rc2/REQ-129)" do
    slice = { 1.hour => "one hour at a time, each hour" }.fetch(detector::READ_SLICE)
    memory = section.call(guide, "### Cascade Detection")[/^- \*\*Memory\*\*:.*$/].to_s

    expect(memory).to include("Reads the lookback #{slice} with the #{detector::DETECTION_WINDOW.to_i} seconds after it")
    expect(memory).to include("a count and a total delay")
    expect(root.join(guide).read).not_to match(/(loads|reads) .*(every occurrence in|the whole|all of) the lookback/i)
  end

  it "names the detector's window and minimum (hardening-1-0-rc2/REQ-129)" do
    algorithm = section.call(guide, "### Detection Algorithm")

    expect(algorithm).to include("looks at the #{detector::DETECTION_WINDOW.to_i} seconds after it")
    expect(algorithm).to include("counted #{detector::MIN_CASCADE_FREQUENCY}+ times")
  end

  it "calls the card's tables what the card calls them (hardening-1-0-rc2/REQ-129)" do
    before, after = %w[came_before came_after].map do |key|
      RailsErrorDashboard::I18nStore.translate("red.errors.cascades.#{key}", locale: "en")
    end

    card = root.join(guide).read[/^The "Error Cascades" card has .*$/].to_s
    expect(card).to include("\"#{before}\" (parents) and \"#{after}\" (children)")
  end

  {
    guide => "### What It Does",
    "docs/guides/CONFIGURATION.md" => "### Error Cascades",
    "docs/GLOSSARY.md" => "### Cascade Detection"
  }.each do |path, heading|
    it "describes a cascade in #{path} as a sequence in time, not a cause (hardening-1-0-rc2/REQ-129)" do
      text = root.join(path).read.scan(/^#{Regexp.escape(heading)}\n(.*?)(?=^\#{2,} |\z)/m).flatten
        .find { |body| body.include?("60 seconds") && body.include?("follow") }.to_s

      expect(text).to include("a sequence in time, not a cause")
      expect(text).not_to match(/\b(causes|triggers)\b|caused by|triggered by/i)
    end
  end
end
