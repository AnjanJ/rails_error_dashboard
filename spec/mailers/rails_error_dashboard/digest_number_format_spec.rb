# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-142: the digest's counts, in its subject and both parts.
RSpec.describe "The digest's number format" do
  digest = {
    period: "daily", period_label: "x", generated_at: Time.utc(2026, 12, 30),
    stats: { new_errors: 1_234, total_occurrences: 1_234, resolved: 1_234, unresolved: 1_234, critical_high: 1_234,
             resolution_rate: 50.0 },
    top_errors: [ { error_type: "A", message: "b", count: 1_234, id: 1 } ],
    critical_unresolved: [],
    comparison: { current_count: 1_234, previous_count: 1_234, error_delta: 1_234, error_delta_percentage: 12.5 }
  }

  { "en" => "1,234", "de" => "1.234", "fr" => "1\u202F234" }.each do |locale, number|
    it "separates every count in #{locale} (hardening-1-0-rc2/REQ-142)" do
      mail = RailsErrorDashboard::DigestMailer.digest_summary(digest, [ "a@example.com" ], locale: locale)
      html = Nokogiri::HTML(mail.html_part.decoded.force_encoding("UTF-8")).text
      text = mail.text_part.decoded.force_encoding("UTF-8")

      expect(mail.subject).to include(number)
      # Five figures, the change, and the top error's count; the text part has both periods too.
      expect([ html.scan(number).size, text.scan(number).size ]).to eq([ 7, 9 ])
      expect([ html, text ].join).to include("+#{number}")
      expect([ mail.subject, html, text ].join("\n")).not_to match(/1234/)
    end
  end

  it "keeps the sign of a fall (hardening-1-0-rc2/REQ-142)" do
    fallen = digest.merge(comparison: digest[:comparison].merge(error_delta: -1_234, error_delta_percentage: -12.5))
    mail = RailsErrorDashboard::DigestMailer.digest_summary(fallen, [ "a@example.com" ], locale: "de")

    expect(mail.html_part.decoded.force_encoding("UTF-8")).to include("-1.234")
    expect(mail.text_part.decoded.force_encoding("UTF-8")).to include("-1.234 (-12,5%)")
  end
end
