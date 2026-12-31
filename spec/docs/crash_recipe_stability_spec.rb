# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-177. The crash recipe is a promise of 1.x, like the default one: chosen by the maintainer on
# 2026-12-31, so an upgrade within 1.x never splits a crash group or merges two.
RSpec.describe "What the public API page promises about the crash recipe" do
  let(:page) { File.read(RailsErrorDashboard::Engine.root.join("docs/PUBLIC_API.md")) }
  let(:crash_paragraph) { page[/^A crash that `enable_crash_capture` imports.*?(?=\n\n)/m] }

  it "says the crash recipe is stable for all of 1.x (hardening-1-0-rc2/REQ-177)" do
    expect(crash_paragraph).to include("This recipe is stable for all of 1.x as well")
  end
end
