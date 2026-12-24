# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-79: the open error that holds a resolved error's group
# identity, matched as index_error_logs_on_group_identity matches it.
RSpec.describe RailsErrorDashboard::Queries::UnresolvedTwin do
  let(:application) { create(:application) }
  let(:at) { Time.utc(2026, 11, 20, 12) }

  def group(resolved:, **attrs)
    create(:error_log, application: application, error_hash: "twin-hash", environment: "production",
                       occurred_at: at, resolved: resolved, status: resolved ? "resolved" : "new",
                       resolved_at: resolved ? at + 1.hour : nil, **attrs)
  end

  it "finds the open error with the same application, hash, environment and window (hardening-1-0-rc2/REQ-79)" do
    resolved = group(resolved: true)
    open = group(resolved: false)

    expect(described_class.call(resolved)).to eq(open)
  end

  it "takes a NULL environment or window for an empty one, as the index does (hardening-1-0-rc2/REQ-79)" do
    resolved = group(resolved: true)
    resolved.update_columns(environment: nil, group_window: nil)
    open = group(resolved: false)
    open.update_columns(environment: "", group_window: "")

    expect(described_class.call(resolved)).to eq(open)
  end

  it "finds nothing in another application, environment or window (hardening-1-0-rc2/REQ-79)" do
    resolved = group(resolved: true)
    group(resolved: false, application: create(:application))
    group(resolved: false, environment: "staging")
    group(resolved: false, occurred_at: at - 2.days)

    expect(described_class.call(resolved)).to be_nil
  end

  it "never answers with the error it was asked about (hardening-1-0-rc2/REQ-79)" do
    expect(described_class.call(group(resolved: false))).to be_nil
  end
end
