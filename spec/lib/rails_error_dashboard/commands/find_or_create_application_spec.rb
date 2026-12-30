# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Commands::FindOrCreateApplication do
  describe ".call" do
    context "when application does not exist" do
      it "creates a new application" do
        expect {
          described_class.call("MyNewApp")
        }.to change(RailsErrorDashboard::Application, :count).by(1)
      end

      it "returns the new application" do
        result = described_class.call("MyNewApp")

        expect(result).to be_a(RailsErrorDashboard::Application)
        expect(result.name).to eq("MyNewApp")
      end

      it "caches the application ID" do
        result = described_class.call("CachedApp")

        cached_id = Rails.cache.read("error_dashboard/application_id/CachedApp")
        expect(cached_id).to eq(result.id)
      end
    end

    context "when application already exists" do
      let!(:existing_app) { create(:application, name: "ExistingApp") }

      it "returns the existing application" do
        result = described_class.call("ExistingApp")

        expect(result.id).to eq(existing_app.id)
      end

      it "does not create a duplicate" do
        expect {
          described_class.call("ExistingApp")
        }.not_to change(RailsErrorDashboard::Application, :count)
      end

      it "caches the application ID for future lookups" do
        described_class.call("ExistingApp")

        cached_id = Rails.cache.read("error_dashboard/application_id/ExistingApp")
        expect(cached_id).to eq(existing_app.id)
      end
    end

    context "when application ID is cached" do
      let!(:existing_app) { create(:application, name: "CachedLookup") }

      before do
        Rails.cache.write("error_dashboard/application_id/CachedLookup", existing_app.id, expires_in: 1.hour)
      end

      it "returns the application from cache without DB query for find_by name" do
        result = described_class.call("CachedLookup")

        expect(result.id).to eq(existing_app.id)
      end
    end

    context "when cached ID is stale (record deleted)" do
      before do
        Rails.cache.write("error_dashboard/application_id/StaleApp", 999_999, expires_in: 1.hour)
      end

      it "clears stale cache and creates new application" do
        result = described_class.call("StaleApp")

        expect(result).to be_a(RailsErrorDashboard::Application)
        expect(result.name).to eq("StaleApp")

        # Cache should be updated with new ID
        cached_id = Rails.cache.read("error_dashboard/application_id/StaleApp")
        expect(cached_id).to eq(result.id)
      end
    end

    # On every adapter. The race itself, with two connections, is in
    # spec/commands/find_or_create_application_race_spec.rb.
    context "when another process stores the application after the lookup" do
      let(:applications) { RailsErrorDashboard::Application }
      let!(:stored) { create(:application, name: "RacedApp") }
      let(:command) { described_class.new("RacedApp") }

      before { allow(command).to receive(:find_from_database).and_return(nil) }

      # The validation passed before the row was there; the index refuses it.
      def pass_the_validation
        allow(applications).to receive(:create!) { |attributes| applications.new(attributes).save!(validate: false) }
      end

      it "returns and caches that row when the unique index refuses the INSERT (hardening-1-0-rc2/REQ-112)" do
        pass_the_validation

        expect(command.call).to eq(stored)
        expect(applications).to have_received(:create!).once
        expect(Rails.cache.read("error_dashboard/application_id/RacedApp")).to eq(stored.id)
      end

      it "returns that row when the uniqueness validation refuses it (hardening-1-0-rc2/REQ-112)" do
        expect(command.call).to eq(stored)
        expect(Rails.cache.read("error_dashboard/application_id/RacedApp")).to eq(stored.id)
      end

      # A transaction of its own: the suite's isn't joinable, so inside it a
      # missing `requires_new` would still get a savepoint.
      it "leaves the caller's transaction usable (hardening-1-0-rc2/REQ-112)" do
        pass_the_validation

        applications.transaction do
          expect(command.call).to eq(stored)
          applications.new(name: "WrittenAfterwards").save!
        end

        expect(applications.pluck(:name)).to contain_exactly("RacedApp", "WrittenAfterwards")
      end
    end

    # MySQL has rolled the caller's transaction back: carrying on would commit
    # half of the caller's work.
    it "raises a deadlock inside a caller's transaction, even if the row is there (hardening-1-0-rc2/REQ-112)" do
      create(:application, name: "RacedApp")
      command = described_class.new("RacedApp")
      allow(command).to receive(:find_from_database).and_return(nil)
      allow(RailsErrorDashboard::Application).to receive(:create!).and_raise(ActiveRecord::Deadlocked)

      RailsErrorDashboard::Application.transaction do
        expect { command.call }.to raise_error(ActiveRecord::Deadlocked)
      end
    end

    it "still raises when the name itself is invalid (hardening-1-0-rc2/REQ-112)" do
      expect { described_class.call("") }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end

  # What a capture calls when the lookup has failed and none is stored: the
  # cache may be what failed, so it isn't asked.
  describe ".create" do
    before do
      allow(Rails.cache).to receive(:read).and_raise(IOError, "cache down")
      allow(Rails.cache).to receive(:write).and_raise(IOError, "cache down")
    end

    it "creates the application without the cache (hardening-1-0-rc2/REQ-112)" do
      result = described_class.create("Uncached App")

      expect(result).to be_persisted
      expect(RailsErrorDashboard::Application.sole).to eq(result)
      expect(result.name).to eq("Uncached App")
    end

    it "returns the row another process stored first (hardening-1-0-rc2/REQ-112)" do
      stored = create(:application, name: "Uncached App")

      expect(described_class.create("Uncached App")).to eq(stored)
    end

    it "raises when the name itself is invalid (hardening-1-0-rc2/REQ-112)" do
      expect { described_class.create("") }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end
end
