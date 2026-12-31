# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-171. An engine's crash was in the host's group when both
# have a file of one name. spec/services/crash_capture_engines_spec.rb proves
# what the note says.
RSpec.describe "What the upgrade notes say about an engine's crashes" do
  %w[docs/UPGRADING.md _getting_started/upgrading.md].each do |file|
    it "says when one starts a new group, once, and when it keeps its own, in #{file} (hardening-1-0-rc2/REQ-171)" do
      note = RailsErrorDashboard::Engine.root.join(file).read[
        /^- \*\*An engine's crash is no longer in the group of your app's file of the same name\*\*.*?(?=^- |^#|\z)/m
      ].to_s.squish

      expect(note).to include("(from 1.0.0-rc.3)", "`enable_crash_capture`")
      expect(note).to include("`engines/bill/app/models/invoice.rb`", "`app/models/invoice.rb`", "`lib/`")
      expect(note).to include("starts a new group once", "the old group stays your app's")
      expect(note).to include("If your app has no file of that name, the engine's crash keeps its group")
    end
  end
end
