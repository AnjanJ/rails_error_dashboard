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

  # The storms page said "1 hour, 3 minutes, and 20 seconds" in every language.
  describe "#red_duration" do
    { "en" => [ "1 hour, 3 minutes, 20 seconds", "2 days, 1 minute", "0 seconds" ],
      "de" => [ "1 Stunde, 3 Minuten, 20 Sekunden", "2 Tage, 1 Minute", "0 Sekunden" ],
      "fr" => [ "1 heure, 3 minutes, 20 secondes", "2 jours, 1 minute", "0 seconde" ],
      "es" => [ "1 hora, 3 minutos, 20 segundos", "2 días, 1 minuto", "0 segundos" ],
      "it" => [ "1 ora, 3 minuti, 20 secondi", "2 giorni, 1 minuto", "0 secondi" ],
      "pt-BR" => [ "1 hora, 3 minutos, 20 segundos", "2 dias, 1 minuto", "0 segundo" ],
      "pl" => [ "1 godzina 3 minuty 20 sekund", "2 dni 1 minuta", "0 sekund" ],
      "ru" => [ "1 час 3 минуты 20 секунд", "2 дня 1 минута", "0 секунд" ],
      "uk" => [ "1 година 3 хвилини 20 секунд", "2 дні 1 хвилина", "0 секунд" ],
      "ja" => [ "1時間3分20秒", "2日1分", "0秒" ],
      "zh-CN" => [ "1 小时 3 分钟 20 秒", "2 天 1 分钟", "0 秒" ] }.each do |locale, words|
      it "is written in #{locale} (hardening-1-0-rc2/REQ-142)" do
        written = in_locale(locale) { [ 3_800, 2 * 86_400 + 60, 0 ].map { |seconds| helper.red_duration(seconds) } }

        expect(written).to eq(words)
      end
    end
  end
end
