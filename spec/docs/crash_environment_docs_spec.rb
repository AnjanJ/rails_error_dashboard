# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-176. A crash was stored with no environment, so one seen
# in two shared a group. spec/services/crash_capture_environment_spec.rb proves
# what these pages say.
RSpec.describe "What the docs say about a crash's environment" do
  def page(file) = RailsErrorDashboard::Engine.root.join(file).read

  %w[docs/FEATURES.md _getting_started/features.md].each do |file|
    it "says whose environment a crash gets, in #{file} (hardening-1-0-rc2/REQ-176)" do
      section = page(file)[/^\*\*A crash's environment\*\*.*?$/].to_s

      expect(section).to include("(from 1.0.0-rc.3)", "`config.environment`, or `Rails.env`")
      expect(section).to include("the same crash in two environments makes two groups")
      expect(section).to include("A file from an earlier version names none: its crash gets the environment of the process that imports it")
    end
  end

  %w[docs/UPGRADING.md _getting_started/upgrading.md].each do |file|
    it "says what happens to the groups there are, in #{file} (hardening-1-0-rc2/REQ-176)" do
      note = page(file)[/^- \*\*A crash is stored under the environment that raised it\*\*.*?(?=^- |^#|\z)/m].to_s.squish

      expect(note).to include("(from 1.0.0-rc.3)", "`enable_crash_capture`")
      expect(note).to include("A crash seen in two environments now makes two groups")
      expect(note).to include("goes, with its count, to the environment that crashes that way first")
      expect(note).to include("A crash file from before the upgrade names no environment: its crash gets the one of the process that imports it")
    end
  end
end
