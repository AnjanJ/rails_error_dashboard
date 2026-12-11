# frozen_string_literal: true

require "spec_helper"
require "open3"
require "socket"

# bin/smoke-test checks the live demo after a release. Its asset checks used to
# grep a page for a word: "Bootstrap CSS referenced" passed on any "bootstrap",
# which every page has in inline scripts (`bootstrap.Modal`), though RED has
# loaded no Bootstrap CSS since v0.6.0. These run the script against a local
# server that answers like the dashboard: HTTP Basic auth, and pages past every
# check's size floor, whose <head> holds the layout's own jsDelivr tags.
RSpec.describe "bin/smoke-test" do
  let(:script) { File.expand_path("../../bin/smoke-test", __dir__) }
  let(:layout) { File.expand_path("../../app/views/layouts/rails_error_dashboard.html.erb", __dir__) }
  let(:layout_tags) do
    File.readlines(layout).grep(%r{\A\s*<(script|link)\b.*https://cdn\.jsdelivr\.net/npm/}).map(&:strip)
  end
  let(:assets) do
    {
      "Bootstrap JS bundle" => "/npm/bootstrap@",
      "Bootstrap Icons" => "/npm/bootstrap-icons@",
      "Chart.js" => "/npm/chart.js@"
    }
  end

  # Everything the old checks accepted, none of it a tag that loads an asset.
  let(:mentions) do
    <<~HTML
      <p>Built on bootstrap and chart.js, icons from bootstrap-icons, charts drawn by Chartkick.</p>
      <script>new bootstrap.Modal(document.body); new Chart(ctx); Chartkick.eachChart(function (c) {});</script>
    HTML
  end

  def page(tags)
    body = '<h1>Dashboard Errors Analytics Platform Correlation</h1><a href="/error_dashboard/errors/1">Error Details</a> Backtrace'
    "<html><head>#{tags.join("\n")}</head><body>#{body}#{mentions}" + ("<p>padding</p>\n" * 5_000) + "</body></html>"
  end

  def serve(html)
    server = TCPServer.new("127.0.0.1", 0)
    credentials = "Basic #{[ "frodo:precious" ].pack("m0")}"
    thread = Thread.new do
      loop do
        client = server.accept
        headers = []
        while (line = client.gets) && line != "\r\n"
          headers << line
        end
        authorized = headers.any? do |header|
          name, value = header.split(":", 2)
          name.strip.casecmp?("authorization") && value.to_s.strip == credentials
        end
        status, body = authorized ? [ "200 OK", html ] : [ "401 Unauthorized", "" ]
        client.write("HTTP/1.1 #{status}\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n" \
                     "Connection: close\r\n\r\n#{body}")
        client.close
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    thread&.kill
    server&.close
  end

  def smoke(html)
    serve(html) do |url|
      output, status = Open3.capture2e({ "SMOKE_WAKE_TIMEOUT" => "5" }, "bash", script, url, "frodo", "precious")
      [ output.gsub(/\e\[[0-9;]*m/, ""), status ]
    end
  end

  it "passes on a page with the layout's jsDelivr tags, each check named for its asset (hardening-1-0-rc2/REQ-93)" do
    assets.each_value { |path| expect(layout_tags.grep(/#{Regexp.escape(path)}/).size).to eq(1), path }

    output, status = smoke(page(layout_tags))

    expect(status).to be_success, output
    assets.each_key { |name| expect(output).to match(/#{Regexp.escape(name)} referenced\s+PASS/) }
  end

  it "passes whatever version a tag pins: it runs from main against a demo on the published gem (hardening-1-0-rc2/REQ-93)" do
    repinned = layout_tags.map { |tag| tag.sub(%r{(/npm/(?:@[^/]+/)?[^/@]+)@[^/]+/}, '\1@99.1.2/') }
    expect(repinned.join).not_to include("@5.3.0/", "@1.11.3/", "@4.4.0/")

    output, status = smoke(page(repinned))

    expect(status).to be_success, output
  end

  it "fails on a page that only mentions an asset, naming the asset whose tag is missing (hardening-1-0-rc2/REQ-93)" do
    assets.each do |name, path|
      output, status = smoke(page(layout_tags.reject { |tag| tag.include?(path) }))

      expect(status).not_to be_success, "#{name}: #{output}"
      expect(output).to match(/#{Regexp.escape(name)} referenced\s+FAIL/), "#{name}: #{output}"
    end
  end

  it "runs every check after one fails, sums them up and keeps the pages it names (hardening-1-0-rc2/REQ-94)" do
    output, status = smoke(page(layout_tags.reject { |tag| tag.include?("/npm/bootstrap@") }))
    artifacts = output[/Check test artifacts in: (\S+)/, 1]

    expect(status).not_to be_success, output
    expect(output).to match(/Bootstrap JS bundle referenced\s+FAIL/)
    expect(output).to match(/Bootstrap Icons referenced\s+PASS/).and match(/Chart\.js referenced\s+PASS/)
    expect(output).to match(/Total Tests:\s+16/).and match(/Failed:\s+1$/)
    expect(artifacts).not_to be_nil, output
    expect(Dir.exist?(artifacts)).to be(true), "#{artifacts} was named but is gone"
  ensure
    FileUtils.rm_rf(artifacts) if artifacts&.start_with?(Dir.tmpdir, "/tmp/", "/var/folders/")
  end

  it "removes its pages when every check passes (hardening-1-0-rc2/REQ-94)" do
    output, status = smoke(page(layout_tags))
    temp = output[/Temp dir: (\S+)/, 1]

    expect(status).to be_success, output
    expect(temp).not_to be_nil, output
    expect(Dir.exist?(temp)).to be(false)
  end
end
