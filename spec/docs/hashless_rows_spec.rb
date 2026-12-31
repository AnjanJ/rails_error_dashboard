# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-174. Every capture route gives a row its error_hash.
# Only a row the host's own code inserts without one is hashed by ErrorLog's
# callback, which reads a path from its last app/ on.
RSpec.describe "What the public API page says about a row inserted without a hash" do
  let(:application) { create(:application) }

  def inserted(file, line)
    RailsErrorDashboard::ErrorLog.create!(application: application, error_type: "ArgumentError", message: "no total",
      backtrace: "#{file}:#{line}:in 'total'", occurred_at: line.days.ago)
  end

  it "says it is grouped by the older rule, and what that merges (hardening-1-0-rc2/REQ-174)" do
    grouping = RailsErrorDashboard::Engine.root.join("docs/PUBLIC_API.md").read[/^## Grouping\n.*?(?=^## )/m].squish

    expect(grouping).to include(
      "A row your own code inserts with `ErrorLog.create!` and no `error_hash` is grouped by an older rule",
      "reads each path from its last `app/` on",
      "an engine's `app/models/invoice.rb` counts as your app's file of that name"
    )
  end

  it "is right about the engine's file and the app's (hardening-1-0-rc2/REQ-174)" do
    engine = inserted("/srv/shop/engines/bill/app/models/invoice.rb", 1)
    host = inserted("/srv/shop/app/models/invoice.rb", 2)
    other = inserted("/srv/shop/app/models/receipt.rb", 3)

    expect(engine.error_hash).to eq(host.error_hash)
    expect(other.error_hash).not_to eq(host.error_hash)
  end
end
