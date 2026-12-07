# frozen_string_literal: true

require "rails_helper"

# spec_helper.rb's SimpleCov setup used add_filter and add_group, which
# SimpleCov deprecated: every run printed three warnings (hardening-1-0-rc2,
# REQ-78). SimpleCov keeps the place each warning came from.
RSpec.describe "The suite's coverage setup" do
  it "calls no deprecated SimpleCov method (hardening-1-0-rc2/REQ-78)" do
    skip "this SimpleCov records no deprecations" unless SimpleCov::Deprecation.respond_to?(:emitted)

    expect(SimpleCov::Deprecation.emitted.to_a).to be_empty
  end
end
