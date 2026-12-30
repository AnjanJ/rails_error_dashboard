# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-142. The charts' axes and tooltips count errors too.
# Chartkick wrote 1234, and Chart.js the browser's language's separator. Only
# the browser knows what a chart shows, so each chart is asked for its labels.
RSpec.describe "The charts' number format", type: :system do
  let(:config) { RailsErrorDashboard.configuration }

  around do |example|
    original = config.dashboard_locale
    comparison = config.enable_platform_comparison
    config.enable_platform_comparison = true
    example.run
  ensure
    config.dashboard_locale = original
    config.enable_platform_comparison = comparison
    RailsErrorDashboard::Current.locale = nil
  end

  before do
    application = create(:application)
    { "Web" => 5_000, "iOS" => 1_234 }.each do |platform, count|
      create(:error_log, application: application, platform: platform, occurrence_count: count, occurred_at: 1.hour.ago,
                         first_seen_at: 1.hour.ago, last_seen_at: 1.hour.ago)
    end
  end

  # Every number the charts that count errors draw, axis ticks and tooltips.
  def chart_numbers(chart)
    page.evaluate_script(<<~JS)
      (function() {
        var chart = #{chart};
        var axis = chart.options.indexAxis === 'y' ? 'x' : 'y';
        var labels = chart.scales[axis].ticks.map(function(tick) { return tick.label; });
        chart.data.datasets[0].data.forEach(function(_, index) {
          chart.tooltip.setActiveElements([{ datasetIndex: 0, index: index }], { x: 1, y: 1 });
          chart.update();
          chart.tooltip.body.forEach(function(part) { labels = labels.concat(part.lines); });
        });
        return labels.map(String);
      })();
    JS
  end

  # Spanish is here because Intl leaves 1234 whole in it.
  { "en" => ",", "de" => ".", "es" => ".", "fr" => "\u202F" }.each do |locale, separator|
    it "is the page's own in #{locale} (hardening-1-0-rc2/REQ-142)" do
      config.dashboard_locale = locale
      { "/errors/platform_comparison" => "Chart.getChart('errorRateChart')",
        "/errors/analytics" => "Chartkick.charts['errors-by-type-chart'].getChartObject()" }.each do |path, chart|
        visit_dashboard(path)
        wait_for_page_load

        numbers = chart_numbers(chart)
        expect(numbers.join(" ")).to match(/\d#{Regexp.escape(separator)}\d{3}/), "#{path}: #{numbers}"
        expect(numbers.grep(/\d{4}/)).to be_empty, "#{path}: #{numbers}"
      end
    end
  end

  it "writes 1,234 in a Chart.js tooltip (hardening-1-0-rc2/REQ-142)" do
    config.dashboard_locale = "es"
    visit_dashboard("/errors/platform_comparison")
    wait_for_page_load

    expect(chart_numbers("Chart.getChart('errorRateChart')").join(" ")).to include("1.234")
  end
end
