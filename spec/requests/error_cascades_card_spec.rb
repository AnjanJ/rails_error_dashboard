# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-129. The card said "Causal relationships" and "caused
# by". What is measured is that one error followed another within the detection
# window, in a share of the earlier one's occurrences: a sequence, not a cause.
RSpec.describe "The error page's cascade card", type: :request do
  # Each language's word stems for causing, triggering and being caused. Only
  # the footnote may use one, to say that a cascade is not a cause.
  causal_words = {
    "en" => /caus|trigger/i,
    "de" => /ursach|ursäch|ausgelöst|löst/i,
    "es" => /causa|provoca|desencadena/i,
    "fr" => /cause|provoqu|déclench/i,
    "it" => /causa|innesca/i,
    "ja" => /因果|原因|起因|誘発|引き起こ/,
    "pl" => /przyczyn|powoduj|spowodowan|wywoł/i,
    "pt-BR" => /causa|dispara/i,
    "ru" => /причин|вызван|привод/i,
    "uk" => /причин/i,
    "zh-CN" => /因果|引发|导致/
  }
  sequence_not_a_cause = {
    "en" => "A cascade is a sequence in time, not a cause.",
    "de" => "Eine Kaskade ist eine zeitliche Abfolge, keine Ursache.",
    "es" => "Una cascada es una secuencia en el tiempo, no una causa.",
    "fr" => "Une cascade est une succession dans le temps, pas une cause.",
    "it" => "Una cascata è una sequenza nel tempo, non una causa.",
    "ja" => "連鎖は時間的な順序を示すもので、原因を示すものではありません。",
    "pl" => "Kaskada to następstwo w czasie, a nie przyczyna.",
    "pt-BR" => "Uma cascata é uma sequência no tempo, não uma causa.",
    "ru" => "Каскад — это последовательность во времени, а не причина.",
    "uk" => "Каскад — це послідовність у часі, а не причина.",
    "zh-CN" => "级联表示时间上的先后顺序，而非因果关系。"
  }

  let!(:application) { create(:application) }
  let!(:error) { create(:error_log, application: application, error_type: "MiddleError") }
  let!(:earlier) { create(:error_log, application: application, error_type: "EarlierError") }
  let!(:later) { create(:error_log, application: application, error_type: "LaterError") }

  before do
    RailsErrorDashboard.configuration.authenticate_with = -> { true }
    RailsErrorDashboard.configuration.enable_error_cascades = true
    [ [ earlier, error ], [ error, later ] ].each do |parent, child|
      RailsErrorDashboard::CascadePattern.create!(
        parent_error: parent, child_error: child, frequency: 4, parent_occurrences: 5, avg_delay_seconds: 2.0,
        cascade_probability: 0.8, last_detected_at: Time.current, counted_until: 5.minutes.ago
      )
    end
  end

  after do
    RailsErrorDashboard.configuration.authenticate_with = nil
    RailsErrorDashboard.configuration.enable_error_cascades = false
    RailsErrorDashboard.configuration.dashboard_locale = "en"
  end

  def card(locale = "en")
    RailsErrorDashboard.configuration.dashboard_locale = locale
    get "/error_dashboard/errors/#{error.id}"
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css("#section-error-cascades")
  end

  def text(node)
    node.text.squish
  end

  it "says one error followed another within the detection window (hardening-1-0-rc2/REQ-129)" do
    page = card

    expect(text(page.at_css(".card-header"))).to eq("Error Cascades One error followed another within 60 seconds")
    before, after = page.css("h6").map { |heading| text(heading) }
    expect(before).to eq("Came Before (errors this one followed)")
    expect(after).to eq("Came After (errors that followed this one)")
    tables = page.css("table").map { |table| text(table) }
    expect(tables.first).to include("EarlierError")
    expect(tables.last).to include("LaterError")
  end

  it "says probability is a share of the earlier error's occurrences (hardening-1-0-rc2/REQ-129)" do
    expect(text(card.css("small").last)).to eq(
      "A cascade is a sequence in time, not a cause. Probability is how often the later error followed, " \
      "as a share of the earlier error's occurrences. High probability (≥70%) and frequency (≥3) " \
      "indicate strong cascades."
    )
  end

  it "takes the window it names from the detector (hardening-1-0-rc2/REQ-129)" do
    stub_const("RailsErrorDashboard::Services::CascadeDetector::DETECTION_WINDOW", 90.seconds)

    expect(text(card.at_css(".card-header"))).to include("within 90 seconds")
  end

  it "covers every language the dashboard ships (hardening-1-0-rc2/REQ-129)" do
    shipped = RailsErrorDashboard::I18nStore.available_locales.map(&:to_s)

    expect(causal_words.keys).to match_array(shipped)
    expect(sequence_not_a_cause.keys).to match_array(shipped)
  end

  sequence_not_a_cause.each do |locale, sentence|
    it "names a sequence and no cause in #{locale} (hardening-1-0-rc2/REQ-129)" do
      page = card(locale)
      labels = [ page.at_css(".card-header"), *page.css("h6") ].map { |node| text(node) }

      expect(labels.first).to include("60")
      labels.each { |label| expect(label).not_to match(causal_words.fetch(locale)) }
      footnote = text(page.css("small").last)
      expect(footnote).to start_with(sentence)
      expect(footnote).to include("70").and include("3")
      expect(footnote.delete_prefix(sentence)).not_to match(causal_words.fetch(locale))
    end
  end
end
