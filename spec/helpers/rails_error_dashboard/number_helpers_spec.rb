# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-142: sizes and ages from RED's own locale data.
RSpec.describe RailsErrorDashboard::I18nHelper, type: :helper do
  def in_locale(locale)
    helper.instance_variable_set(:@red_locale, locale)
    yield
  end

  describe "#red_size" do
    it "writes what Rails writes in English, with the thousands separated (hardening-1-0-rc2/REQ-142)" do
      sizes = [ 0, 1, 2, 1_023, 1_024, 1_536, 20_992, 1_234_567, 120_000_000, 999 * 1024, 1_023 * 1_024, 1_048_575,
                1_048_576, 5 * 1024**3, 1024**4 + 1, 7 * 1024**5, 3 * 1024**6, -1_536 ]
      rails = sizes.map { |size| ActiveSupport::NumberHelper.number_to_human_size(size, locale: :en).sub(/\A(\d)(\d{3})\b/, '\1,\2') }

      expect(in_locale("en") { sizes.map { |size| helper.red_size(size) } }).to eq(rails)
    end

    it "uses each language's units and marks (hardening-1-0-rc2/REQ-142)" do
      written = %w[de fr ru uk pl ja zh-CN pt-BR].to_h { |locale| [ locale, in_locale(locale) { [ 2, 5, 1_536, 1_234_567 ].map { |size| helper.red_size(size) } } ] }

      expect(written).to eq(
        "de" => [ "2 Bytes", "5 Bytes", "1,5 KB", "1,18 MB" ],
        "fr" => [ "2 octets", "5 octets", "1,5 Ko", "1,18 Mo" ],
        "ru" => [ "2 байта", "5 байт", "1,5 КБ", "1,18 МБ" ],
        "uk" => [ "2 байти", "5 байтів", "1,5 КБ", "1,18 МБ" ],
        "pl" => [ "2 bajty", "5 bajtów", "1,5 KB", "1,18 MB" ],
        "ja" => [ "2 バイト", "5 バイト", "1.5 KB", "1.18 MB" ],
        "zh-CN" => [ "2 字节", "5 字节", "1.5 KB", "1.18 MB" ],
        "pt-BR" => [ "2 bytes", "5 bytes", "1,5 KB", "1,18 MB" ]
      )
    end

    it "is empty for no size (hardening-1-0-rc2/REQ-142)" do
      expect(helper.red_size(nil)).to eq("")
    end
  end

  describe "#red_time_ago" do
    minute, hour, day = 60, 3_600, 86_400

    { 0 => "1 second", 59 => "59 seconds", 60 => "1 minute", hour - 1 => "59 minutes", hour => "1 hour",
      day - 1 => "23 hours", day => "1 day", 30 * day - 1 => "29 days", 30 * day => "1 month",
      359 * day => "11 months", 360 * day => "1 year", 364 * day => "1 year", 730 * day => "2 years",
      -5 * minute => "1 second" }.each do |seconds, words|
      it "is #{words} ago for #{seconds} seconds (hardening-1-0-rc2/REQ-142)" do
        freeze_time { expect(helper.red_time_ago(Time.current - seconds)).to eq("#{words} ago") }
      end
    end

    it "is in the dashboard's language, not the host's (hardening-1-0-rc2/REQ-142)" do
      time = 3.hours.ago - 1
      expect(%w[de fr ru].map { |locale| in_locale(locale) { helper.red_time_ago(time) } })
        .to eq([ "vor 3 Stunden", "il y a 3 heures", "3 часа назад" ])
    end
  end
end
