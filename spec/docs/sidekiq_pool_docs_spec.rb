# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-204. A Sidekiq process with more threads than database
# connections loses captures, and the two pages a reader opens for it say so.
# jekyll_copies_spec keeps the site's copies equal to them.
RSpec.describe "What the docs say about Sidekiq's threads and the database pool" do
  root = RailsErrorDashboard::Engine.root
  section = lambda do |path, heading|
    root.join(path).read[/^#{Regexp.escape(heading)}\n(.*?)(?=^\#{2,} |\z)/m, 1].to_s.squish
  end
  timeout = "`capture_connection_timeout` (#{RailsErrorDashboard::Configuration.new.capture_connection_timeout} s)"

  {
    "docs/PRODUCTION.md" => "## 1. Run a worker for RED's jobs",
    "docs/TROUBLESHOOTING.md" => "### Background Job Errors Not Logged"
  }.each do |path, heading|
    it "says in #{path} how long a job's capture waits, and that it is given up after it (hardening-1-0-rc2/REQ-204)" do
      text = section.call(path, heading)

      expect(text).to include("waits at most #{timeout} for a database connection and is then given up")
      expect(text).to include("at least as many connections as Sidekiq has threads")
      expect(text).to include("logs one warning when Sidekiq starts")
    end
  end
end
