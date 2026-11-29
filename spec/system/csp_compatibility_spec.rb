# frozen_string_literal: true

require "rails_helper"

# A host policy with a nonce on style-src, which Rails' generated initializer
# suggests next to script-src, refused the layout's <style>, every inline style
# attribute and the line-numbers plugin's <style>: 79 violations on the error
# page, the page in the browser's default font, and a source viewer with no
# line numbers. This loads the pages in Chrome under that policy and listens
# for violations from before each page parses.
RSpec.describe "Dashboard under a host content security policy", type: :system do
  let!(:application) { create(:application) }
  # spec/dummy/config/source_viewer_fixture.rb: the viewer shows lines 6 to 16
  # around the frame's line 11, and lines 10 to 13 are one heredoc.
  let(:fixture_lines) { File.readlines(Rails.root.join("config/source_viewer_fixture.rb"), chomp: true) }
  let!(:error_log) do
    create(:error_log, application: application, backtrace_source: "server",
                       backtrace: "config/source_viewer_fixture.rb:11:in '<main>'")
  end

  around do |example|
    config = RailsErrorDashboard.configuration
    saved = config.enable_source_code_integration
    config.enable_source_code_integration = true
    with_host_csp { example.run }
  ensure
    config.enable_source_code_integration = saved
  end

  before do
    page.driver.browser.page.command("Page.addScriptToEvaluateOnNewDocument", source: <<~JS)
      window.__redViolations = [];
      document.addEventListener("securitypolicyviolation", function(e) {
        window.__redViolations.push(e.effectiveDirective + " " + e.blockedURI + " " + (e.sample || ""));
      });
    JS
  end

  def violations
    page.evaluate_script("window.__redViolations")
  end

  # The layout's stylesheet applied: refused, the body is in the browser's default font.
  def styled?
    page.evaluate_script("getComputedStyle(document.body).fontFamily").include?("Inter")
  end

  # hardening-1-0-rc2/REQ-42, REQ-43
  { "the error list" => "/errors", "the overview, which has a <style> of its own" => "/overview" }.each do |name, path|
    it "loads #{name} with no violation" do
      visit_dashboard(path)
      wait_for_page_load

      expect(violations).to eq([])
      expect(styled?).to be(true)
    end
  end

  # hardening-1-0-rc2/REQ-42: the source viewer numbers its own lines, so no
  # script adds a <style> the nonce can't reach.
  it "loads the error page with no violation, its source viewer numbering the file's own lines" do
    visit_error(error_log)
    wait_for_page_load

    expect(violations).to eq([])
    expect(styled?).to be(true)

    rows = page.evaluate_script(<<~JS)
      Array.from(document.querySelectorAll(".source-code-content table.hljs-ln tr")).map(function(tr) {
        var code = tr.querySelector(".hljs-ln-code");
        return { number: tr.querySelector(".hljs-ln-numbers").textContent, error: tr.classList.contains("error-line"),
                 string: !!code.querySelector(".hljs-string"), text: code.textContent };
      })
    JS
    expect(rows.map { _1["number"] }).to eq(("6".."16").to_a)
    expect(rows.map { _1["text"] }).to eq(fixture_lines[5..15].map { _1.empty? ? " " : _1 })
    expect(rows.select { _1["error"] }.map { _1["number"] }).to eq([ "11" ])
    # One highlight.js token across a line break keeps its class on every row.
    expect(rows.map { _1["string"] }).to eq([ false, false, false, false, true, true, true, true, false, false, false ])
  end
end
