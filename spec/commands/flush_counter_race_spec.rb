# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-101. The Rack::Attack and swallowed-exception flushes
# read a row's count, added to it in Ruby and saved the result. A second flush
# of the same key that landed between the read and the save was overwritten,
# and a second flush that inserted the row first made the insert fail, which
# was logged at debug and its count dropped. Buffers are per thread and flush
# every few seconds, so two flushes of one hot key at once is the ordinary
# case, not a rare one. Both now add in the database.
RSpec.describe "Two flushes adding to one counter at once" do
  let(:commands) { RailsErrorDashboard::Commands }
  let(:services) { RailsErrorDashboard::Services }
  let!(:application) { create(:application, name: RailsErrorDashboard.resolved_application_name) }

  around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

  # Runs the block the first time +model+'s table is read from inside the
  # outer flush: after that flush has looked at the row, before it writes.
  def interleave_after_first_read_of(model)
    interleaved = false
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next if interleaved || payload[:name] == "SCHEMA"
      next unless payload[:sql].match?(/\A\s*SELECT\b.*#{model.table_name}/m)

      interleaved = true
      yield
    end
    subscription
  end

  def rack_key(rule: "login", discriminator: "1.2.3.4", path: "/login", http_method: "POST", user_agent: "UA one")
    services::RackAttackTracker.send(:build_key, rule, "throttle", discriminator, path, http_method, user_agent)
  end

  describe "Rack::Attack events" do
    let(:events) { RailsErrorDashboard::RackAttackEvent }

    def flush(counts)
      commands::FlushRackAttackEvents.call(counts: counts)
    end

    it "stores the sum when the second flush lands between the first's read and its write of a row that exists" do
      flush(rack_key => 5)
      subscription = interleave_after_first_read_of(events) { flush(rack_key => 3) }

      flush(rack_key => 2)

      expect(events.sole.event_count).to eq(10)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "stores the sum when the second flush creates the row first" do
      subscription = interleave_after_first_read_of(events) { flush(rack_key => 3) }

      flush(rack_key => 2)

      expect(events.pluck(:event_count).sum).to eq(5)
      expect(events.count).to eq(1)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "puts buffer keys that differ only in fields outside the row's identity in one row, first writer's fields kept" do
      flush(rack_key(http_method: "POST", user_agent: "UA one") => 2, rack_key(http_method: "GET", user_agent: "UA two") => 3)
      flush(rack_key(http_method: "PUT", user_agent: "UA three") => 4)

      expect(events.sole).to have_attributes(event_count: 9, http_method: "POST", user_agent: "UA one",
                                             period_hour: Time.utc(2026, 11, 5, 17), last_seen_at: Time.current)
    end

    it "treats a blank discriminator and path as none, as the row does" do
      flush(rack_key(discriminator: "", path: "") => 2)
      flush(rack_key(discriminator: "", path: "") => 3)

      expect(events.sole).to have_attributes(event_count: 5, discriminator: nil, path: nil)
    end

    # A NULL in the unique index lets two first inserts of one key through on
    # every database, so a key can have two rows. The summary sums them, so a
    # flush must add its count to one of them, not to both.
    it "adds a count once when a key already has two rows" do
      2.times do |index|
        events.create!(rule: "login", match_type: "throttle", discriminator: nil, path: nil,
                       period_hour: Time.current.beginning_of_hour, application_id: application.id,
                       event_count: 10 + index, last_seen_at: 1.minute.ago)
      end

      flush(rack_key(discriminator: "", path: "") => 3)

      expect(events.order(:id).pluck(:event_count)).to eq([ 13, 11 ])
    end

    it "keeps one hour's events out of the next hour's row" do
      flush(rack_key => 2)
      travel 1.hour
      flush(rack_key => 3)

      expect(events.order(:period_hour).pluck(:event_count)).to eq([ 2, 3 ])
    end

    # MySQL compares these columns without regard to case, so its unique index
    # holds one row for both spellings. The others hold two.
    it "adds a rule that differs only by case to the row the database says it is" do
      flush(rack_key(rule: "Login") => 2)
      flush(rack_key(rule: "login") => 3)

      case_blind = events.connection.adapter_name.match?(/mysql|trilogy/i)
      expect(events.order(:id).pluck(:event_count)).to eq(case_blind ? [ 5 ] : [ 2, 3 ])
    end
  end

  describe "swallowed exceptions" do
    let(:rows) { RailsErrorDashboard::SwallowedException }
    let(:raised) { "Stripe::CardError|app/services/pay.rb:42" }
    let(:rescued) { "Stripe::CardError|app/services/pay.rb:42->app/services/pay.rb:45" }

    def flush(raises: {}, rescues: {})
      commands::FlushSwallowedExceptions.call(raise_counts: raises, rescue_counts: rescues)
    end

    it "stores the sum of raises when the second flush lands between the first's read and its write" do
      flush(raises: { raised => 5 })
      subscription = interleave_after_first_read_of(rows) { flush(raises: { raised => 3 }) }

      flush(raises: { raised => 2 })

      expect(rows.sole.raise_count).to eq(10)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "stores the sum of rescues when the second flush creates the row first" do
      subscription = interleave_after_first_read_of(rows) { flush(rescues: { rescued => 3 }) }

      flush(rescues: { rescued => 2 })

      expect(rows.pluck(:rescue_count).sum).to eq(5)
      expect(rows.count).to eq(1)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "keeps raises and rescues in the rows they had: one for the raise site, one for each rescue site" do
      flush(raises: { raised => 4 }, rescues: { rescued => 3 })
      flush(raises: { raised => 1 }, rescues: { rescued => 2 })

      expect(rows.order(:id).map { |row| [ row.rescue_location, row.raise_count, row.rescue_count ] })
        .to eq([ [ nil, 5, 0 ], [ "app/services/pay.rb:45", 0, 5 ] ])
      expect(rows.pluck(:period_hour, :last_seen_at).uniq).to eq([ [ Time.utc(2026, 11, 5, 17), Time.current ] ])
    end

    it "adds a rescue with no rescue site to the raise site's own row" do
      flush(raises: { raised => 4 })
      flush(rescues: { "Stripe::CardError|app/services/pay.rb:42->" => 3 })

      expect(rows.sole).to have_attributes(raise_count: 4, rescue_count: 3, rescue_location: nil)
    end
  end

  describe "missing translations, which already added in the database" do
    let(:rows) { RailsErrorDashboard::MissingTranslation }
    let(:key) { services::MissingTranslationTracker.send(:build_key, "en", "users.title") }

    before { RailsErrorDashboard.configuration.enable_missing_translation_tracking = true }
    after { RailsErrorDashboard.reset_configuration! }

    def flush(count, source = "app/views/users/index.html.erb")
      commands::FlushMissingTranslations.call(counts: { key => [ count, source ] })
    end

    it "store the sum when the second flush lands between the first's read and its write" do
      flush(5)
      subscription = interleave_after_first_read_of(rows) { flush(3) }

      flush(2)

      expect(rows.sole.miss_count).to eq(10)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "store the sum when the second flush creates the row first, and keep the first source seen" do
      subscription = interleave_after_first_read_of(rows) { flush(3, "app/views/first.html.erb") }

      flush(2, "app/views/second.html.erb")

      expect(rows.sole).to have_attributes(miss_count: 5, source: "app/views/first.html.erb")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "fill in a source only while the row has none" do
      flush(1, nil)
      flush(1, "app/views/first.html.erb")
      flush(1, "app/views/second.html.erb")

      expect(rows.sole).to have_attributes(miss_count: 3, source: "app/views/first.html.erb")
    end
  end
end
