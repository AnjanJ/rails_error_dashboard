# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-142: RED writes a number of 1,000 or more with its own
# locale's separator, read from its own files.
RSpec.describe "RED's number format" do
  store = RailsErrorDashboard::I18nStore
  # Unicode CLDR's grouping separator for each language.
  separators = {
    en: ",", ja: ",", "zh-CN": ",", de: ".", es: ".", it: ".", "pt-BR": ".",
    fr: "\u202F", pl: "\u00A0", ru: "\u00A0", uk: "\u00A0"
  }

  it "has a separator for every locale RED ships (hardening-1-0-rc2/REQ-142)" do
    expect(store.available_locales).to match_array(separators.keys)
  end

  separators.each do |locale, separator|
    it "groups by three with #{separator.dump} in #{locale} (hardening-1-0-rc2/REQ-142)" do
      written = [ 0, 999, 1_000, 1_234, 12_345, 123_456, 1_234_567, -999, -1_234 ].map { |n| store.number(n, locale: locale) }

      expect(written).to eq([ "0", "999", "1_000", "1_234", "12_345", "123_456", "1_234_567", "-999", "-1_234" ]
        .map { |text| text.tr("_", separator) })
    end
  end

  it "groups as Rails does in English (hardening-1-0-rc2/REQ-142)" do
    [ 0, 7, 999, 1_000, 65_535, 1_000_000, 2**63, -1, -1_000 ].each do |number|
      expect(store.number(number)).to eq(ActiveSupport::NumberHelper.number_to_delimited(number, locale: :en))
    end
  end

  # Unicode CLDR's decimal mark for each language.
  separators.each do |locale, separator|
    mark = separator == "," ? "." : ","

    it "writes decimals with #{mark.dump} in #{locale} (hardening-1-0-rc2/REQ-142)" do
      written = [ 0.5, 12.5, 100.0, 1_234.56, -0.1, BigDecimal("1234.5") ].map { |n| store.number(n, locale: locale) }

      expect(written).to eq([ "0|5", "12|5", "100|0", "1_234|56", "-0|1", "1_234|5" ]
        .map { |text| text.tr("_", separator).sub("|", mark) })
    end
  end

  it "writes as many decimals as it is asked for (hardening-1-0-rc2/REQ-142)" do
    expect([ 0.000123, 1_234.5, 2 ].map { |n| store.number(n, locale: "de", precision: 4) }).to eq([ "0,0001", "1.234,5000", "2,0000" ])
  end

  it "gives anything that isn't a number back as text (hardening-1-0-rc2/REQ-142)" do
    expect([ nil, "1234", "1.5.0", :many, true, Float::NAN, Float::INFINITY, 1.0e-05 ].map { |value| store.number(value, locale: "de") })
      .to eq([ "", "1234", "1.5.0", "many", "true", "NaN", "Infinity", "1.0e-05" ])
  end

  it "never raises, and takes English for a locale it doesn't ship (hardening-1-0-rc2/REQ-142)" do
    expect([ "zz", nil, 7 ].map { |locale| store.number(1_234, locale: locale) }).to all(eq("1,234"))

    allow(store).to receive(:backend).and_raise(RuntimeError, "no files")
    expect(store.number(1_234)).to eq("1234")
  end

  describe "in a string" do
    it "is used for a count and for decimals, and for nothing else (hardening-1-0-rc2/REQ-142)" do
      expect(store.translate("red.settings.values.days", locale: "de", count: 1_234)).to eq("1.234 Tage")
      expect(store.translate("red.errors.show.page_title", locale: "de", id: 1_234)).to end_with("#1234")
      expect(store.translate("red.errors.pages.percent", locale: "de", value: 12.5)).to eq("12,5 %")
      expect(store.translate("red.settings.version", locale: "de", version: "1.5")).to eq("v1.5")
      expect(store.translate("red.errors.index.summary.capped_count", locale: "de", count: "1.000")).to eq("1.000+")
    end

    # Formatting the count before the form was chosen would give each the last.
    it "leaves the plural form to the number itself (hardening-1-0-rc2/REQ-142)" do
      written = [ 1_021, 1_022, 1_025 ].map { |count| store.translate("red.settings.values.days", locale: "ru", count: count) }

      expect(written).to eq([ "1\u00A0021 день", "1\u00A0022 дня", "1\u00A0025 дней" ])
      expect(store.translate("red.settings.values.days", locale: "en", count: 1)).to eq("1 day")
    end
  end

  # hardening-1-0-rc2/REQ-142. The host's helpers read the host's locale, and
  # Pagy's info_tag has no separator at all.
  describe "in the code" do
    root = RailsErrorDashboard::Engine.root
    others = /number_(?:to|with)_\w+|time_ago_in_words|distance_of_time_in_words|Duration.build|NumberTo\w+|to_(fs|formatted_s)\(:delimited|\.info_tag\b(?!\.)/
    # Only code: a comment may name the helper it says not to use.
    uses = lambda do |file|
      File.readlines(file).each_with_index.filter_map do |text, index|
        next if text.match?(/\A\s*(#|<%#)/)

        "#{Pathname(file).relative_path_from(root)}:#{index + 1}: #{text.strip}" if text.match?(others)
      end
    end

    it "is the only one: no view, controller, command or service uses another (hardening-1-0-rc2/REQ-142)" do
      files = Dir[root.join("{app,lib}/**/*.{rb,erb,rake}")]
      expect(files.size).to be > 200
      # red_pager_info falls back to Pagy's own line, whose numbers are then short.
      pager = root.join("app/helpers/rails_error_dashboard/application_helper.rb").to_s
      expect(uses.call(pager).size).to eq(2)

      found = (files - [ pager ]).sort.flat_map(&uses)
      expect(found).to be_empty, "use red_number (red_pager_info for a pager):\n#{found.join("\n")}"
    end

    it "recognises each of the others (hardening-1-0-rc2/REQ-142)" do
      Tempfile.create([ "view", ".erb" ]) do |file|
        file.write("<%= number_with_delimiter(@n) %>\n<%== @pagy.info_tag %>\n<%= @n.to_fs(:delimited) %>\n" \
                   "ActiveSupport::NumberHelper.number_to_delimited(1)\n<%= time_ago_in_words(@t) %>\n<%= number_to_human_size(1) %>\n# number_with_delimiter\n<%= red_number(1) %>\n")
        file.flush
        expect(uses.call(file.path).size).to eq(6)
      end
    end
  end
end
