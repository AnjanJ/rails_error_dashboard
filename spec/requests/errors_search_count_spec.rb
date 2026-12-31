# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-117. The pagination COUNT of a search that matches
# every row recomputed to_tsvector for each one on PostgreSQL, and ran LIKE
# over the whole table elsewhere: seconds at 50,000 groups, on every page.
RSpec.describe "Error list search count", :search_matches, type: :request do
  let!(:application) { create(:application) }

  before { RailsErrorDashboard.configuration.authenticate_with = -> { true } }
  after { RailsErrorDashboard.configuration.authenticate_with = nil }

  def list(**params)
    get "/error_dashboard/errors", params: params
  end

  def page_html
    Nokogiri::HTML(response.body)
  end

  def rows
    page_html.css("#error_list tr").map { |row| row.text[/row-(\d+)\./, 1].to_i }
  end

  def total
    page_html.css("main strong").first.text
  end

  def range_text
    response.body[/Showing [^<]*/]
  end

  # hardening-1-0-rc2/REQ-142: each language's own separator, from Unicode CLDR.
  def thousand(locale)
    separator = { en: ",", ja: ",", "zh-CN": ",", de: ".", es: ".", it: ".", "pt-BR": ".",
                  fr: "\u202F", pl: "\u00A0", ru: "\u00A0", uk: "\u00A0" }.fetch(locale)
    "1#{separator}000"
  end

  def next_link
    page_html.at_css("nav.pagy-bootstrap li.next:not(.disabled) a[href]")
  end

  def page_numbers
    page_html.css("nav.pagy-bootstrap li.page-item:not(.previous):not(.next):not(.gap)").map { |item| item.text.to_i }
  end

  describe "above 1,000 matches" do
    it "shows 1,000+ and a next link, from one count that stops at 1,001 (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_001, application: application)

      counts = group_counts { list(search: "needle") }

      expect(counts.map { |count| count[:limit] }).to eq([ 1_001 ])
      expect(response).to have_http_status(:ok)
      expect(total).to eq("1,000+")
      expect(range_text).to eq("Showing 1–25 of 1,000+ errors")
      expect(rows).to eq((1..25).to_a)
      expect(next_link).to be_present
    end

    it "shows the row after the 1,000th on page 41, the last, with no next (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_001, application: application)

      list(search: "needle", page: 40)
      expect(rows).to eq((976..1_000).to_a)
      get next_link["href"]

      expect(rows).to eq([ 1_001 ])
      expect(range_text).to eq("Showing 1,001–1,001 of 1,000+ errors")
      expect(next_link).to be_nil
    end

    # 1,030 rows: page 42 lies past the 41 pages that a count of 1,001 has.
    it "pages on past what the capped count covers, keeping the search (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_030, application: application)

      list(search: "needle", page: 41)
      expect(rows).to eq((1_001..1_025).to_a)
      expect(next_link["href"]).to include("search=needle")
      get next_link["href"]

      expect(response).to have_http_status(:ok)
      expect(rows).to eq((1_026..1_030).to_a)
      expect(next_link).to be_nil
    end

    it "preloads the applications when the list shows them (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_001, application: application)
      create(:application)

      list(search: "needle")

      expect(rows.size).to eq(25)
      expect(page_html.at_css("#error_list").text).to include(application.name)
    end

    it "answers odd page params without an error (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_001, application: application)

      [ "abc", "-3", "0", "", " " ].each do |page|
        list(search: "needle", page: page)
        expect(response).to have_http_status(:ok), "page=#{page.inspect} answered #{response.status}"
        expect(rows.first).to eq(1)
      end
      list(search: "needle", page: [ "2" ])
      expect(response).to have_http_status(:ok)
      list(search: "needle", page: { a: "2" })
      expect(response).to have_http_status(:ok)

      # Past the end: back to the first page of the same search.
      [ "42", "999999", "9" * 30 ].each do |page|
        list(search: "needle", page: page)
        expect(response).to have_http_status(:see_other), "page=#{page} answered #{response.status}"
        expect(response.location).to end_with("/error_dashboard/errors?search=needle")
      end
      list(search: "needle", per_page: "-1")
      expect(response).to have_http_status(:see_other)
    end

    # Pagy's countless links carry "page+last"; the last is only a hint, so a
    # made-up one must not become page numbers that don't exist.
    it "takes no page numbers from the URL's own last page (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_001, application: application)

      list(search: "needle", page: "2 9999")

      expect(rows).to eq((26..50).to_a)
      expect(page_numbers.max).to eq(3)
    end
  end

  describe "at 1,000 matches or fewer" do
    it "shows the exact count and every page number for 999 (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(999, application: application)

      counts = group_counts { list(search: "needle") }

      expect(total).to eq("999")
      expect(range_text).to eq("Showing 1–25 of 999 errors")
      expect(page_numbers.max).to eq(40)
      expect(counts.size).to eq(1)
    end

    it "still shows the exact count for 1,000 (hardening-1-0-rc2/REQ-117)" do
      create_search_matches(1_000, application: application)

      list(search: "needle")

      expect(total).to eq("1,000")
      expect(range_text).to eq("Showing 1–25 of 1,000 errors")
      expect(page_numbers.max).to eq(40)
    end
  end

  it "counts every row and numbers every page without a search (hardening-1-0-rc2/REQ-117)" do
    create_search_matches(1_030, application: application)

    [ {}, { search: " " } ].each do |params|
      list(**params)
      expect(total).to eq("1,030")
      expect(range_text).to eq("Showing 1–25 of 1,030 errors")
      expect(page_numbers.max).to eq(42)
    end
  end

  it "says 1,000+ in every language the dashboard ships, with its separator (hardening-1-0-rc2/REQ-117)" do
    create_search_matches(1_001, application: application)

    RailsErrorDashboard::I18nStore.available_locales.each do |locale|
      RailsErrorDashboard.configuration.dashboard_locale = locale.to_s
      list(search: "needle")
      expect(total).to eq("#{thousand(locale)}+"), "#{locale} shows #{total.inspect}"
    end
  ensure
    RailsErrorDashboard.configuration.dashboard_locale = "en"
  end

  # The same separator as the capped count, in the summary line and the pager.
  it "separates an exact total of 1,000 in every language the dashboard ships (hardening-1-0-rc2/REQ-117)" do
    create_search_matches(1_000, application: application)

    RailsErrorDashboard::I18nStore.available_locales.each do |locale|
      RailsErrorDashboard.configuration.dashboard_locale = locale.to_s
      list(search: "needle")
      pager = page_html.at_css("nav.pagy-bootstrap").parent.previous_element.text
      expect(total).to eq(thousand(locale)), "#{locale} shows #{total.inspect}"
      expect(pager).to match(/(?<!\d)#{Regexp.escape(thousand(locale))}(?!\d)/), "#{locale} shows #{pager.inspect}"
    end
  ensure
    RailsErrorDashboard.configuration.dashboard_locale = "en"
  end

  # The total had its separator while the range beside it and the unresolved
  # count next to it read "1201–1225" and "1234".
  describe "with 1,234 errors" do
    before { create_search_matches(1_234, application: application) }

    def unresolved
      summary = page_html.css("main strong").find { |strong| strong["style"].to_s.include?("--status-critical") }
      pill = page_html.at_css("a.filter-pill[href*='unresolved=1'] span")
      [ summary.text, pill.text, response.body[/var unresolvedLabel = (.*);/, 1] ]
    end

    it "separates thousands in the pager's range and total (hardening-1-0-rc2/REQ-117)" do
      list(page: 49)
      expect(rows).to eq((1_201..1_225).to_a)
      expect(range_text).to eq("Showing 1,201–1,225 of 1,234 errors")

      list(page: 40)
      expect(range_text).to eq("Showing 976–1,000 of 1,234 errors")
    end

    it "separates thousands wherever it shows the unresolved count (hardening-1-0-rc2/REQ-117)" do
      list

      expect(unresolved).to eq([ "1,234", "1,234", '"1,234"' ])
    end

    # Neither the host's separator nor its locale (hardening-1-0-rc2/REQ-142).
    it "uses the separator of the dashboard's locale, never the host's (hardening-1-0-rc2/REQ-142)" do
      original = I18n.backend
      I18n.backend = I18n::Backend::Chain.new(I18n::Backend::Simple.new, original)
      I18n.backend.store_translations(:de, number: { format: { delimiter: "'" } })

      I18n.with_locale(:de) { list(page: 49) }
      expect(total).to eq("1,234")
      expect(range_text).to eq("Showing 1,201–1,225 of 1,234 errors")
      expect(unresolved).to eq([ "1,234", "1,234", '"1,234"' ])

      RailsErrorDashboard.configuration.dashboard_locale = "de"
      I18n.with_locale(:de) { list(page: 49) }
      expect(total).to eq("1.234")
      expect(unresolved).to eq([ "1.234", "1.234", '"1.234"' ])
    ensure
      I18n.backend = original
      RailsErrorDashboard.configuration.dashboard_locale = "en"
    end
  end
end
