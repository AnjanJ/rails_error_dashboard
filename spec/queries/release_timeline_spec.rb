# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Queries::ReleaseTimeline do
  let!(:app) { create(:application) }

  # A captured error: the group row plus the occurrence that carries the
  # release it happened under (the :with_version trait creates both, as
  # LogError does for every capture).
  def versioned_error(**attrs)
    create(:error_log, :with_version, **attrs)
  end

  describe ".call" do
    it "returns releases and summary keys" do
      result = described_class.call(30)
      expect(result).to have_key(:releases)
      expect(result).to have_key(:summary)
    end

    it "returns empty results when no version data exists" do
      create(:error_log, application: app)

      result = described_class.call(30)
      expect(result[:releases]).to be_empty
      expect(result[:summary][:total_releases]).to eq(0)
    end

    context "with versioned error data" do
      before do
        # v1.0.0: 3 errors, 2 unique types, oldest release
        versioned_error(application: app,
          app_version: "1.0.0", git_sha: "aaa111", error_type: "NoMethodError",
          error_hash: "hash_a", occurred_at: 20.days.ago)
        versioned_error(application: app,
          app_version: "1.0.0", git_sha: "aaa111", error_type: "NoMethodError",
          error_hash: "hash_a", occurred_at: 18.days.ago)
        versioned_error(application: app,
          app_version: "1.0.0", git_sha: "aaa111", error_type: "TypeError",
          error_hash: "hash_b", occurred_at: 15.days.ago)

        # v1.1.0: 2 errors, 1 new type + 1 from v1.0.0
        versioned_error(application: app,
          app_version: "1.1.0", git_sha: "bbb222", error_type: "NoMethodError",
          error_hash: "hash_a", occurred_at: 10.days.ago)
        versioned_error(application: app,
          app_version: "1.1.0", git_sha: "bbb222", error_type: "RuntimeError",
          error_hash: "hash_c", occurred_at: 8.days.ago)

        # v1.2.0: 1 error, 1 new type — most recent release
        versioned_error(application: app,
          app_version: "1.2.0", git_sha: "ccc333", error_type: "ArgumentError",
          error_hash: "hash_d", occurred_at: 2.days.ago)
      end

      it "lists releases in reverse chronological order (newest first)" do
        result = described_class.call(30, application_id: app.id)
        versions = result[:releases].map { |r| r[:version] }
        expect(versions).to eq([ "1.2.0", "1.1.0", "1.0.0" ])
      end

      it "counts total errors per release" do
        result = described_class.call(30, application_id: app.id)
        counts = result[:releases].map { |r| [ r[:version], r[:total_errors] ] }.to_h
        expect(counts["1.0.0"]).to eq(3)
        expect(counts["1.1.0"]).to eq(2)
        expect(counts["1.2.0"]).to eq(1)
      end

      it "counts unique error types per release" do
        result = described_class.call(30, application_id: app.id)
        types = result[:releases].map { |r| [ r[:version], r[:unique_error_types] ] }.to_h
        expect(types["1.0.0"]).to eq(2)
        expect(types["1.1.0"]).to eq(2)
        expect(types["1.2.0"]).to eq(1)
      end

      it "calculates first_seen and last_seen per release" do
        result = described_class.call(30, application_id: app.id)
        v100 = result[:releases].find { |r| r[:version] == "1.0.0" }
        expect(v100[:first_seen]).to be_within(1.second).of(20.days.ago)
        expect(v100[:last_seen]).to be_within(1.second).of(15.days.ago)
      end

      it "includes git_shas" do
        result = described_class.call(30, application_id: app.id)
        v100 = result[:releases].find { |r| r[:version] == "1.0.0" }
        expect(v100[:git_shas]).to include("aaa111")
      end

      it "marks the most recent release as current" do
        result = described_class.call(30, application_id: app.id)
        current = result[:releases].find { |r| r[:current] }
        expect(current[:version]).to eq("1.2.0")
        non_current = result[:releases].reject { |r| r[:current] }
        expect(non_current.size).to eq(2)
      end

      it "returns summary with current version and total releases" do
        result = described_class.call(30, application_id: app.id)
        expect(result[:summary][:total_releases]).to eq(3)
        expect(result[:summary][:current_version]).to eq("1.2.0")
        expect(result[:summary][:avg_errors_per_release]).to eq(2.0)
      end
    end

    context "recurrence after a deploy" do
      it "attributes each occurrence to the release it happened under, not the group's first release" do
        group = versioned_error(application: app, app_version: "1.0.0", git_sha: "aaa111",
                                error_type: "NoMethodError", error_hash: "hash_a", occurred_at: 3.days.ago)
        # The same group recurs after the 2.0.0 deploy: LogError increments the
        # group (which keeps 1.0.0) and records an occurrence under 2.0.0.
        create(:error_occurrence, error_log: group, occurred_at: 1.day.ago, app_version: "2.0.0", git_sha: "bbb222")
        create(:error_occurrence, error_log: group, occurred_at: 1.hour.ago, app_version: "2.0.0", git_sha: "bbb222")
        expect(group.reload.app_version).to eq("1.0.0")

        releases = described_class.call(30, application_id: app.id)[:releases]
        by_version = releases.to_h { |r| [ r[:version], r ] }

        expect(by_version.keys).to contain_exactly("1.0.0", "2.0.0")
        expect(by_version["1.0.0"][:total_errors]).to eq(1)
        expect(by_version["2.0.0"][:total_errors]).to eq(2)
        expect(by_version["2.0.0"][:git_shas]).to eq([ "bbb222" ])
        expect(by_version["2.0.0"][:new_error_count]).to eq(0) # hash_a was new in 1.0.0
        expect(releases.first[:version]).to eq("2.0.0")
      end

      it "falls back to counting group rows when occurrences do not carry a release" do
        create(:error_log, :with_version, application: app, app_version: "1.0.0", occurred_at: 2.days.ago)
        stub_column_names(RailsErrorDashboard::ErrorOccurrence, only: %w[id error_log_id occurred_at])

        releases = described_class.call(30, application_id: app.id)[:releases]
        expect(releases.map { |r| [ r[:version], r[:total_errors] ] }).to eq([ [ "1.0.0", 1 ] ])
      end
    end

    context "new errors detection" do
      before do
        # hash_a first appears in v1.0.0
        versioned_error(application: app,
          app_version: "1.0.0", error_type: "NoMethodError",
          error_hash: "hash_a", occurred_at: 20.days.ago)

        # hash_a also appears in v1.1.0 — NOT new
        versioned_error(application: app,
          app_version: "1.1.0", error_type: "NoMethodError",
          error_hash: "hash_a", occurred_at: 10.days.ago)

        # hash_c first appears in v1.1.0 — NEW
        versioned_error(application: app,
          app_version: "1.1.0", error_type: "RuntimeError",
          error_hash: "hash_c", occurred_at: 8.days.ago)
      end

      it "identifies errors whose error_hash first appeared in a given version" do
        result = described_class.call(30, application_id: app.id)
        v110 = result[:releases].find { |r| r[:version] == "1.1.0" }
        expect(v110[:new_error_count]).to eq(1) # only hash_c is new
      end

      it "counts all errors in the first version as new" do
        result = described_class.call(30, application_id: app.id)
        v100 = result[:releases].find { |r| r[:version] == "1.0.0" }
        expect(v100[:new_error_count]).to eq(1) # hash_a is new to v1.0.0
      end
    end

    context "stability indicator" do
      before do
        # v1.0.0: 2 errors (average)
        2.times do |i|
          versioned_error(application: app,
            app_version: "1.0.0", error_hash: "hash_#{i}",
            occurred_at: 20.days.ago)
        end

        # v1.1.0: 2 errors (average)
        2.times do |i|
          versioned_error(application: app,
            app_version: "1.1.0", error_hash: "hash_10#{i}",
            occurred_at: 10.days.ago)
        end

        # v1.2.0: 10 errors (5x average — red)
        10.times do |i|
          versioned_error(application: app,
            app_version: "1.2.0", error_hash: "hash_20#{i}",
            occurred_at: 2.days.ago)
        end
      end

      it "marks low error releases as stable (green)" do
        result = described_class.call(30, application_id: app.id)
        v100 = result[:releases].find { |r| r[:version] == "1.0.0" }
        expect(v100[:stability]).to eq(:green)
      end

      it "marks high error releases as problematic (red)" do
        result = described_class.call(30, application_id: app.id)
        v120 = result[:releases].find { |r| r[:version] == "1.2.0" }
        expect(v120[:stability]).to eq(:red)
        expect(v120[:problematic]).to be true
      end
    end

    context "release comparison (delta)" do
      before do
        3.times do |i|
          versioned_error(application: app,
            app_version: "1.0.0", error_hash: "hash_#{i}",
            occurred_at: 20.days.ago)
        end

        5.times do |i|
          versioned_error(application: app,
            app_version: "1.1.0", error_hash: "hash_10#{i}",
            occurred_at: 10.days.ago)
        end
      end

      it "calculates error count delta between consecutive releases" do
        result = described_class.call(30, application_id: app.id)
        v110 = result[:releases].find { |r| r[:version] == "1.1.0" }
        expect(v110[:delta_from_previous]).to eq(2) # 5 - 3
      end

      it "calculates percentage change" do
        result = described_class.call(30, application_id: app.id)
        v110 = result[:releases].find { |r| r[:version] == "1.1.0" }
        expect(v110[:delta_percentage]).to be_within(0.1).of(66.7) # (5-3)/3 * 100
      end

      it "sets nil delta for the oldest release" do
        result = described_class.call(30, application_id: app.id)
        v100 = result[:releases].find { |r| r[:version] == "1.0.0" }
        expect(v100[:delta_from_previous]).to be_nil
      end
    end

    context "filters" do
      it "respects the days parameter" do
        versioned_error(application: app,
          app_version: "1.0.0", occurred_at: 40.days.ago)
        versioned_error(application: app,
          app_version: "1.1.0", occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        versions = result[:releases].map { |r| r[:version] }
        expect(versions).to include("1.1.0")
        expect(versions).not_to include("1.0.0")
      end

      it "filters by application_id" do
        other_app = create(:application, name: "other-app")
        versioned_error(application: app,
          app_version: "1.0.0", occurred_at: 5.days.ago)
        versioned_error(application: other_app,
          app_version: "2.0.0", occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        versions = result[:releases].map { |r| r[:version] }
        expect(versions).to include("1.0.0")
        expect(versions).not_to include("2.0.0")
      end
    end

    context "edge cases" do
      it "handles a single release" do
        versioned_error(application: app,
          app_version: "1.0.0", error_hash: "hash_a", occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        expect(result[:releases].size).to eq(1)
        release = result[:releases].first
        expect(release[:current]).to be true
        expect(release[:delta_from_previous]).to be_nil
        expect(release[:delta_percentage]).to be_nil
      end

      it "counts all distinct hashes as new when all errors are the same version" do
        versioned_error(application: app,
          app_version: "1.0.0", error_hash: "hash_a", occurred_at: 5.days.ago)
        versioned_error(application: app,
          app_version: "1.0.0", error_hash: "hash_b", occurred_at: 4.days.ago)

        result = described_class.call(30, application_id: app.id)
        expect(result[:releases].first[:new_error_count]).to eq(2)
      end

      it "excludes errors with empty string app_version" do
        create(:error_log, application: app, app_version: "", occurred_at: 5.days.ago)
        versioned_error(application: app,
          app_version: "1.0.0", occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        versions = result[:releases].map { |r| r[:version] }
        expect(versions).to eq([ "1.0.0" ])
      end

      it "handles days=0 without error" do
        versioned_error(application: app,
          app_version: "1.0.0", occurred_at: Time.current)

        result = described_class.call(0, application_id: app.id)
        expect(result).to have_key(:releases)
        expect(result).to have_key(:summary)
      end

      it "handles negative days without error" do
        result = described_class.call(-5)
        expect(result[:releases]).to be_empty
        expect(result[:summary][:total_releases]).to eq(0)
      end

      it "returns zero delta when consecutive releases have equal error counts" do
        2.times do |i|
          versioned_error(application: app,
            app_version: "1.0.0", error_hash: "hash_#{i}", occurred_at: 20.days.ago)
        end
        2.times do |i|
          versioned_error(application: app,
            app_version: "1.1.0", error_hash: "hash_10#{i}", occurred_at: 10.days.ago)
        end

        result = described_class.call(30, application_id: app.id)
        v110 = result[:releases].find { |r| r[:version] == "1.1.0" }
        expect(v110[:delta_from_previous]).to eq(0)
        expect(v110[:delta_percentage]).to eq(0.0)
      end

      it "assigns yellow stability for releases between 1x and 2x average" do
        # v1.0.0: 1 error, v1.1.0: 3 errors — avg = 2, v1.1.0 is 1.5x avg → yellow
        versioned_error(application: app,
          app_version: "1.0.0", error_hash: "hash_a", occurred_at: 20.days.ago)
        3.times do |i|
          versioned_error(application: app,
            app_version: "1.1.0", error_hash: "hash_1#{i}", occurred_at: 10.days.ago)
        end

        result = described_class.call(30, application_id: app.id)
        v110 = result[:releases].find { |r| r[:version] == "1.1.0" }
        expect(v110[:stability]).to eq(:yellow)
      end

      it "handles very long version strings" do
        long_version = "v" * 200 # within the 255 clamp on every adapter
        versioned_error(application: app,
          app_version: long_version, occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        expect(result[:releases].first[:version]).to eq(long_version)
      end
    end

    # hardening-1-0-rc2/REQ-111: "new in this release" built one ErrorLog record
    # per group in the window (+413 MB for 50,000 groups) to read two columns.
    describe "what it reads for the new errors per release (hardening-1-0-rc2/REQ-111)" do
      let(:other_app) { create(:application) }

      # { "ErrorLog" => records built, ... } on this thread while the block runs.
      def records_built
        built = Hash.new(0)
        measuring = Thread.current
        counter = lambda do |_name, _start, _finish, _id, payload|
          built[payload[:class_name].demodulize] += payload[:record_count] if Thread.current.equal?(measuring)
        end
        ActiveSupport::Notifications.subscribed(counter, "instantiation.active_record") { yield }
        built
      end

      def new_error_counts(**options)
        described_class.call(30, **options)[:releases].to_h { |release| [ release[:version], release[:new_error_count] ] }
      end

      # What the query answered when it built a record per group: the release of
      # the first row of each error_hash, in `order(:occurred_at)` order.
      def new_error_counts_from_records
        first_release = {}
        RailsErrorDashboard::ErrorLog.where("occurred_at >= ?", 30.days.ago)
          .where.not(app_version: [ nil, "" ]).where.not(error_hash: [ nil, "" ])
          .order(:occurred_at).each { |row| first_release[row.error_hash] ||= row.app_version }
        first_release.values.tally
      end

      it "counts each error_hash once, under the release of its earliest row, however the rows were stored" do
        # Stored newest first, so the order of the ids is not the answer.
        versioned_error(application: app, app_version: "3.0.0", error_hash: "hash_a", occurred_at: 2.days.ago)
        versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_a", occurred_at: 10.days.ago)
        versioned_error(application: app, app_version: "1.0.0", error_hash: "hash_a", occurred_at: 20.days.ago)
        versioned_error(application: app, app_version: "3.0.0", error_hash: "hash_b", occurred_at: 3.days.ago)
        versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_b", occurred_at: 9.days.ago)
        versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_c", occurred_at: 8.days.ago)
        # New before the window, so its first release inside it is what counts.
        versioned_error(application: app, app_version: "1.0.0", error_hash: "hash_d", occurred_at: 40.days.ago)
        versioned_error(application: app, app_version: "3.0.0", error_hash: "hash_d", occurred_at: 1.day.ago)
        # No fingerprint: in the release's total, never "new".
        versioned_error(application: app, app_version: "3.0.0", occurred_at: 1.day.ago).update_columns(error_hash: nil)

        expect(new_error_counts(application_id: app.id)).to eq("3.0.0" => 1, "2.0.0" => 2, "1.0.0" => 1)
      end

      it "gives a tie at the same occurred_at to the row that comes first in occurred_at order" do
        tied = 5.days.ago.change(usec: 0)
        # Two applications hold the same error_hash at the same instant. The
        # release that is stored first alternates, so no rule that sorts the
        # releases by name gives this answer.
        20.times do |i|
          releases = i.even? ? [ "2.0.0", "1.0.0" ] : [ "1.0.0", "3.0.0" ]
          [ app, other_app ].zip(releases) do |application, release|
            versioned_error(application: application, app_version: release, error_hash: "tied_#{i}", occurred_at: tied)
          end
        end

        counts = new_error_counts

        expect(counts.values.sum).to eq(20)
        expect(counts.reject { |_release, count| count.zero? }).to eq(new_error_counts_from_records)
      end

      # Records are scrubbed as they load, values are not. The release's name
      # comes from a record, so its count has to be found under the same name.
      it "still counts the new errors of a release whose name was stored with invalid bytes" do
        connection = RailsErrorDashboard::ErrorLog.connection
        skip "raw invalid bytes can only be stored on SQLite here" unless connection.adapter_name.match?(/sqlite/i)

        versioned_error(application: app, app_version: "1.0.0", error_hash: "hash_a", occurred_at: 5.days.ago)
        hex = "bad \xFF".b.unpack1("H*")
        [ RailsErrorDashboard::ErrorLog, RailsErrorDashboard::ErrorOccurrence ].each do |model|
          connection.execute("UPDATE #{model.table_name} SET app_version = CAST(X'#{hex}' AS TEXT)")
        end

        expect(new_error_counts(application_id: app.id)).to eq("bad ?" => 1)
      end

      # The same for the release's git SHAs, found under the release's
      # scrubbed name (hardening-1-0-rc2/REQ-111; found by the T102 work).
      it "lists the git SHAs of a release whose name was stored with invalid bytes" do
        connection = RailsErrorDashboard::ErrorLog.connection
        skip "raw invalid bytes can only be stored on SQLite here" unless connection.adapter_name.match?(/sqlite/i)

        versioned_error(application: app, app_version: "1.0.0", git_sha: "abc1234", error_hash: "hash_a", occurred_at: 5.days.ago)
        hex = "bad \xFF".b.unpack1("H*")
        [ RailsErrorDashboard::ErrorLog, RailsErrorDashboard::ErrorOccurrence ].each do |model|
          connection.execute("UPDATE #{model.table_name} SET app_version = CAST(X'#{hex}' AS TEXT)")
        end

        release = described_class.call(30, application_id: app.id)[:releases].find { |r| r[:version] == "bad ?" }
        expect(release[:git_shas]).to eq([ "abc1234" ])

        # And where occurrences carry no release, so the error rows give it.
        stub_column_names(RailsErrorDashboard::ErrorOccurrence, without: %w[app_version])
        release = described_class.call(30, application_id: app.id)[:releases].find { |r| r[:version] == "bad ?" }
        expect(release[:git_shas]).to eq([ "abc1234" ])
      end

      it "builds no ErrorLog record, and no more of anything else, however many groups are in the window" do
        grow = lambda do |from, to|
          (from...to).each do |i|
            versioned_error(application: app, app_version: "#{i % 2}.0.0", error_hash: "hash_#{i}", occurred_at: 5.days.ago)
          end
        end

        grow.call(0, 4)
        few = records_built { expect(new_error_counts.values.sum).to eq(4) }
        grow.call(4, 20)
        many = records_built { expect(new_error_counts.values.sum).to eq(20) }

        expect(many["ErrorLog"]).to eq(0)
        expect(many).to eq(few)
      end
    end

    # A delete claims its groups first: each gets a hash of its own, so an error
    # that recurs meanwhile opens a second group with the first one's old hash.
    describe "a group that is being deleted" do
      let(:timeline) { described_class.call(30, application_id: app.id) }
      let(:new_errors) { timeline[:releases].to_h { |release| [ release[:version], release[:new_error_count] ] } }

      def claim(*groups)
        RailsErrorDashboard::RetentionCleanupJob.send(:claim, RailsErrorDashboard::ErrorLog.where(id: groups.map(&:id)))
        expect(groups.map { |group| group.reload.error_hash }).to all(start_with("deleting:"))
      end

      before { versioned_error(application: app, app_version: "1.0.0", error_hash: "hash_a", occurred_at: 5.days.ago) }

      it "is no new error beside the group its recurrence opened (hardening-1-0-rc2/REQ-160)" do
        claim(versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_b", occurred_at: 2.days.ago))
        versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_b", occurred_at: 1.day.ago)

        expect(new_errors).to eq("1.0.0" => 1, "2.0.0" => 1)
        expect(timeline[:releases].first).to include(version: "2.0.0", total_errors: 1)
        expect(timeline[:releases].first[:git_shas].size).to eq(1)
      end

      it "leaves no release that only it was seen in (hardening-1-0-rc2/REQ-160)" do
        claim(versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_b", occurred_at: 2.days.ago))

        expect(new_errors).to eq("1.0.0" => 1)
        expect(timeline[:summary]).to include(total_releases: 1, current_version: "1.0.0")
      end

      it "isn't counted where the occurrences carry no release either (hardening-1-0-rc2/REQ-160)" do
        stub_column_names(RailsErrorDashboard::ErrorOccurrence, without: [ "app_version" ])
        claim(versioned_error(application: app, app_version: "2.0.0", error_hash: "hash_b", occurred_at: 2.days.ago))

        expect(timeline[:releases].map { |release| release.slice(:version, :total_errors) }).to eq([ { version: "1.0.0", total_errors: 1 } ])
      end

      it "takes no group without a fingerprint with it (hardening-1-0-rc2/REQ-160)" do
        versioned_error(application: app, app_version: "2.0.0", occurred_at: 1.day.ago).update_columns(error_hash: nil)

        expect(new_errors).to eq("1.0.0" => 1, "2.0.0" => 0)
        expect(timeline[:releases].first).to include(version: "2.0.0", total_errors: 1)
      end
    end

    context "column guards" do
      it "returns empty results when app_version column does not exist" do
        stub_column_names(RailsErrorDashboard::ErrorLog, only: [])

        result = described_class.call(30)
        expect(result[:releases]).to be_empty
        expect(result[:summary][:total_releases]).to eq(0)
      end
    end

    context "error handling" do
      it "rescues exceptions and returns safe defaults" do
        allow(RailsErrorDashboard::ErrorLog).to receive(:where).and_raise(StandardError, "boom")

        result = described_class.call(30)
        expect(result[:releases]).to be_empty
        expect(result[:summary][:total_releases]).to eq(0)
      end
    end
  end
end
