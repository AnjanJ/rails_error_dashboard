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

      it "finds that application the next time, by its name (hardening-1-0-rc2/REQ-112)" do
        result = described_class.call("FoundAgain")

        expect(described_class.call("FoundAgain")).to eq(result)
        expect(RailsErrorDashboard::Application.where(name: "FoundAgain").count).to eq(1)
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

      it "reads it by name, in one query, and leaves the cache alone (hardening-1-0-rc2/REQ-112)" do
        allow(Rails).to receive(:cache).and_raise("the lookup used Rails.cache")

        run = QueryGrowth.measure { expect(described_class.call("ExistingApp")).to eq(existing_app) }

        table = RailsErrorDashboard::Application.table_name
        expect(run.lookups.size).to eq(1)
        expect(run.lookups.sole).to match(/FROM \W?#{table}\W? WHERE \W?#{table}\W?\.\W?name\W? = /)
      end
    end

    # What rc.2 left in the cache, or another database wrote to it.
    context "when the cache holds an ID under the name" do
      let(:key) { "error_dashboard/application_id/CachedLookup" }

      it "returns the application of that name, not the one with that ID (hardening-1-0-rc2/REQ-112)" do
        other = create(:application, name: "Other")
        own = create(:application, name: "CachedLookup")
        Rails.cache.write(key, other.id, expires_in: 1.hour)

        expect(described_class.call("CachedLookup")).to eq(own)
      end

      it "creates the application when neither is stored (hardening-1-0-rc2/REQ-112)" do
        Rails.cache.write(key, 999_999, expires_in: 1.hour)

        result = described_class.call("CachedLookup")

        expect(result).to be_persisted
        expect(result.name).to eq("CachedLookup")
        expect(RailsErrorDashboard::Application.sole).to eq(result)
      end
    end

    it "looks up the application RED files under when no name is given (hardening-1-0-rc2/REQ-112)" do
      expect(described_class.call.name).to eq(RailsErrorDashboard.resolved_application_name)
    end

    # On every adapter. The race itself, with two connections, is in
    # spec/commands/find_or_create_application_race_spec.rb.
    context "when another process stores the application after the lookup" do
      let(:applications) { RailsErrorDashboard::Application }
      let!(:stored) { create(:application, name: "RacedApp") }
      let(:command) { described_class.new("RacedApp") }

      before { allow(applications).to receive(:find_by).with(name: "RacedApp").and_return(nil) }

      # The validation passed before the row was there; the index refuses it.
      def pass_the_validation
        allow(applications).to receive(:create!) { |attributes| applications.new(attributes).save!(validate: false) }
      end

      it "returns that row when the unique index refuses the INSERT (hardening-1-0-rc2/REQ-112)" do
        pass_the_validation

        expect(command.call).to eq(stored)
        expect(applications).to have_received(:create!).once
      end

      it "returns that row when the uniqueness validation refuses it (hardening-1-0-rc2/REQ-112)" do
        expect(command.call).to eq(stored)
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
      allow(RailsErrorDashboard::Application).to receive(:find_by).and_return(nil)
      allow(RailsErrorDashboard::Application).to receive(:create!).and_raise(ActiveRecord::Deadlocked)

      RailsErrorDashboard::Application.transaction do
        expect { command.call }.to raise_error(ActiveRecord::Deadlocked)
      end
    end

    it "still raises when the name itself is invalid (hardening-1-0-rc2/REQ-112)" do
      expect { described_class.call("") }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end

  # With a cache that raises, which is what the lookup used to depend on.
  context "when Rails.cache raises" do
    before do
      %i[read write delete].each { |operation| allow(Rails.cache).to receive(operation).and_raise(IOError, "cache down") }
    end

    it "creates the application (hardening-1-0-rc2/REQ-112)" do
      result = described_class.call("Uncached App")

      expect(result).to be_persisted
      expect(RailsErrorDashboard::Application.sole).to eq(result)
      expect(result.name).to eq("Uncached App")
    end

    it "returns the stored one (hardening-1-0-rc2/REQ-112)" do
      stored = create(:application, name: "Uncached App")

      expect(described_class.call("Uncached App")).to eq(stored)
    end

    it "raises when the name itself is invalid (hardening-1-0-rc2/REQ-112)" do
      expect { described_class.call("") }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end
end
