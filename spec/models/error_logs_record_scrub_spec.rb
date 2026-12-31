# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-118. The scrub on load (ErrorLogsRecord) checks the
# values a query loaded, and those only: a page that reads three columns of
# every error in its window paid for the other sixty on each of them.
RSpec.describe RailsErrorDashboard::ErrorLogsRecord, "the scrub on load" do
  let(:model) { RailsErrorDashboard::ErrorLog }
  let(:sqlite) { model.connection.adapter_name.match?(/sqlite/i) }
  let(:error) { create(:error_log, message: "fine", controller_name: "OrdersController") }

  # Raw bytes, bypassing ActiveRecord. Only SQLite stores them.
  def poison(column, id)
    skip "raw invalid bytes can only be stored on SQLite here" unless sqlite
    hex = "bad \xFF\xFE\x00row".b.unpack1("H*")
    model.connection.execute("UPDATE #{model.table_name} SET #{column} = CAST(X'#{hex}' AS TEXT) WHERE id = #{id.to_i}")
  end

  # The attributes Active Record built while the block ran, by how it built
  # them: an uninitialized one stands for a column the query did not load.
  def attributes_built
    built = Hash.new { |hash, kind| hash[kind] = [] }
    %i[from_database uninitialized].each do |kind|
      allow(ActiveModel::Attribute).to receive(kind).and_wrap_original do |original, name, *rest|
        built[kind] << name
        original.call(name, *rest)
      end
    end
    yield
    built
  end

  describe "a record loaded with some of its columns" do
    it "has what it loaded scrubbed, and nothing else" do
      poison("message", error.id)
      poison("controller_name", error.id)

      record = model.select(:id, :message).find(error.id)

      expect(record.message).to eq("bad ??row")
      expect(record.invalid_encoding_attributes).to eq(%w[message])
      expect(record).not_to be_changed
      expect(record.attributes.keys).to match_array(%w[id message])
      expect { record.controller_name }.to raise_error(ActiveModel::MissingAttributeError)
    end

    it "is not reported as repaired when only a column it did not load is bad" do
      poison("controller_name", error.id)

      record = model.select(:id, :message).find(error.id)

      expect(record.message).to eq("fine")
      expect(record.invalid_encoding_attributes).to eq([])
    end

    it "has a value the query computed scrubbed too" do
      poison("message", error.id)

      record = model.select("id, message AS note").find(error.id)

      expect(record.note).to eq("bad ??row")
      expect(record.invalid_encoding_attributes).to eq(%w[note])
    end

    it "builds no attribute for a column it did not load, nor for a clean value" do
      id = error.id
      model.select(:id, :message).find(id)
      record = nil

      built = attributes_built { record = model.select(:id, :message, :occurred_at).where(id: id).to_a.first }

      expect(record.message).to eq("fine")
      expect(built[:uninitialized]).to eq([])
      expect(built[:from_database]).to eq([])
    end
  end

  describe "a record loaded whole" do
    it "has every bad value scrubbed, and its other values as stored" do
      poison("message", error.id)
      poison("controller_name", error.id)

      record = model.find(error.id)

      expect(record.message).to eq("bad ??row")
      expect(record.controller_name).to eq("bad ??row")
      expect(record.invalid_encoding_attributes).to match_array(%w[message controller_name])
      expect(record).not_to be_changed
      expect(record.error_type).to eq(error.error_type)
      expect(record.occurred_at).to be_within(1.second).of(error.occurred_at)
    end

    it "is scrubbed when another record's query loaded it" do
      occurrence = RailsErrorDashboard::ErrorOccurrence.create!(error_log: error, occurred_at: Time.current)
      poison("message", error.id)

      loaded = RailsErrorDashboard::ErrorOccurrence.eager_load(:error_log).find(occurrence.id)

      expect(loaded.association(:error_log)).to be_loaded
      expect(loaded.error_log.message).to eq("bad ??row")
      expect(loaded.error_log.invalid_encoding_attributes).to eq(%w[message])
    end
  end

  # No database here, so these say the same thing on every adapter.
  describe "a value that is not clean UTF-8" do
    {
      "invalid UTF-8" => [ "bad \xFF row", "bad ? row" ],
      "a NUL" => [ "bad \0row", "bad row" ],
      "valid bytes under a binary tag" => [ "caf\xC3\xA9".b, "café" ]
    }.each do |kind, (stored, clean)|
      it "is repaired: #{kind}" do
        record = model.instantiate({ "id" => 7, "message" => stored })

        expect(record.message).to eq(clean)
        expect(record.message.encoding).to eq(Encoding::UTF_8)
        expect(record.invalid_encoding_attributes).to eq(%w[message])
        expect(record).not_to be_changed
      end
    end

    # A record read back from YAML holds a plain attribute set, with no list of
    # what a query loaded.
    it "is repaired in a record built from attributes that no query loaded" do
      attribute = ActiveModel::Attribute.from_database("message", "bad \xFF row", model.type_for_attribute("message"))
      record = model.allocate.init_with_attributes(ActiveModel::AttributeSet.new({ "message" => attribute }))

      expect(record.message).to eq("bad ? row")
      expect(record.invalid_encoding_attributes).to eq(%w[message])
    end
  end
end
