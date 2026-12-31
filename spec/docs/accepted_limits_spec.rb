# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-173. The limits the maintainer accepted for 1.0 are
# said in the guide a reader would open for each. jekyll_copies_spec keeps the
# site's copies equal to these pages.
RSpec.describe "What the guides say about the limits accepted for 1.0" do
  root = RailsErrorDashboard::Engine.root
  # The text under a heading, up to the next one of any level, on one line.
  section = lambda do |path, heading|
    root.join(path).read[/^#{Regexp.escape(heading)}\n(.*?)(?=^\#{2,} |\z)/m, 1].to_s.squish
  end
  limit = "`capture_connection_timeout` (#{RailsErrorDashboard::Configuration.new.capture_connection_timeout} s)"

  it "says two deletes of the same errors at once can both announce them (hardening-1-0-rc2/REQ-173)" do
    limits = section.call("docs/guides/BATCH_OPERATIONS.md", "### Limits")

    expect(limits).to include("Two deletes of the same errors at the same time can both announce them")
    expect(limits).to include("`on_errors_batch_deleted` can come twice for the same IDs")
  end

  it "says a batch delete can fail on a MySQL deadlock, and quotes what the dashboard then shows (hardening-1-0-rc2/REQ-173)" do
    limits = section.call("docs/guides/BATCH_OPERATIONS.md", "### Limits")
    shown = I18n.with_locale(:en) { I18n.t("red.flash.batch.deleted_before_failure", count: 40, reason: "...") }

    expect(limits).to include("A delete can fail on a MySQL deadlock", "tries once more", "says how many errors went")
    expect(section.call("docs/guides/BATCH_OPERATIONS.md", '### "Batch operation failed"')).to include(shown.delete_suffix(" ..."))
    expect(section.call("docs/TROUBLESHOOTING.md", "### A Deadlock on MySQL")).to include("A batch delete says it failed")
  end

  it "says a deleted error that happens again can open a new issue (hardening-1-0-rc2/REQ-173)" do
    issues = section.call("docs/guides/CONFIGURATION.md", "### Issue Tracking — GitHub/GitLab/Codeberg (v0.5.8+)")

    expect(issues).to include("Deleting an error deletes its link to the issue")
    expect(issues).to include("If the error happens again, RED can open a new issue")
  end

  it "says the retry limit is on when a retry starts, and what a longer lock costs (hardening-1-0-rc2/REQ-173)" do
    deadlock = section.call("docs/TROUBLESHOOTING.md", "### A Deadlock on MySQL")

    expect(deadlock).to include("for up to #{limit} after the first deadlock")
    expect(deadlock).to include("are each tried again once after a deadlock") # hardening-1-0-rc2/REQ-172
    expect(deadlock).to include("The limit is on when a retry starts, not on how long it runs")
    expect(deadlock).to include("holds the lock for longer than that", "one of the two can be lost")
  end

  it "says storm counts queued before the upgrade keep their full path, once (hardening-1-0-rc2/REQ-173)" do
    note = root.join("docs/UPGRADING.md").read[/^- \*\*Storm counts queued before the upgrade.*?(?=^- |^#|\z)/m].to_s.squish

    expect(note).to include("keep their full path", "(from 1.0.0-rc.3)", "happens once", "Grouping is not affected")
  end

  # A capture can take two groups in an order it can't choose
  # (FindOrIncrementError#call), so no page may promise there are no deadlocks.
  it "promises nowhere that RED can't deadlock, or that a write locks one row (hardening-1-0-rc2/REQ-173)" do
    pages = Dir[root.join("{docs,_getting_started,_guides,_features,_reference}/**/*.md"), root.join("README.md")]
    promise = /
      prevents?\ deadlocks | (no|zero|never|without)\ deadlocks? | deadlock\ count\ \(should\ be\ 0\) |
      locks?\ (a\ |one\ )?single\ (error\ )?row | never\ block\ each\ other
    /xi

    expect(pages.size).to be > 60
    expect(pages.flat_map { |page| File.readlines(page).grep(promise).map { |line| "#{page.delete_prefix("#{root}/")}: #{line.strip}" } }).to eq([])
  end

  it "says how a capture can deadlock and what RED does then, in the multi-app guide (hardening-1-0-rc2/REQ-173)" do
    page = "docs/MULTI_APP_PERFORMANCE.md"
    detection = section.call(page, "### Deadlock Detection")

    expect(detection).to include("A capture can hold two error groups, in an order it can't choose")
    expect(detection).to include("in one order, by id", "tried again for up to #{limit}")
    [ detection, section.call(page, "### Problem: Deadlocks") ].each do |text|
      expect(text).to include("(TROUBLESHOOTING.md#a-deadlock-on-mysql)")
    end
  end

  describe "SQLite before Rails 8" do
    writers = section.call("docs/guides/DATABASE_OPTIMIZATION.md", "#### Several writers at once")

    # .shipkit/research/rc3-round2/sqlite-wait.md, 1,600 captures a row.
    it "gives the captures lost at the default limit, as measured (hardening-1-0-rc2/REQ-173)" do
      expect(limit).to include("(0.1 s)")
      expect(writers).to include("at the default 0.1 s")
      expect(writers).to include("| Lighter load | 13 (0.8%) | 8 (0.5%) |", "| Heavy load | 117 (7.3%) | 837 (52%) |")
      { 13 => 0.8, 8 => 0.5, 117 => 7.3, 837 => 52.3 }.each { |lost, percent| expect((lost / 16.0).round(1)).to eq(percent) }
    end

    it "warns about a debug log (hardening-1-0-rc2/REQ-173)" do
      expect(writers).to include("Don't run production with Rails' log level at `:debug` there")
    end

    it "names async_logging beside the immediate-mode recipe, with what each costs (hardening-1-0-rc2/REQ-173)" do
      expect(writers).to include("Two things lost none in the same test")
      expect(writers).to include("`config.async_logging = true`", "`default_transaction_mode: immediate` with the busy handler below")
      expect(writers).to include("99th percentile 210 ms, against 60 ms")
      expect(writers).to include("a queue kept in SQLite")
    end
  end
end
