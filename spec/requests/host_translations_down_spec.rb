# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-142. A host may keep its translations in a database.
# When that is down, its I18n backend raises, and 16 of RED's pages answered 500:
# Rails' number_to_human_size, number_to_human and time_ago_in_words ask it.
RSpec.describe "The dashboard while the host's translations are down", type: :request do
  flags = %i[
    enable_platform_comparison enable_error_correlation enable_breadcrumbs enable_system_health
    detect_swallowed_exceptions enable_rack_attack_tracking enable_missing_translation_tracking
    enable_crash_capture enable_actioncable_tracking enable_activestorage_tracking enable_llm_observability
    enable_diagnostic_dump enable_baseline_alerts enable_occurrence_patterns enable_similar_errors
    enable_co_occurring_errors enable_error_cascades
  ]
  pages = %w[
    /overview /settings /errors /errors/analytics /errors/platform_comparison /errors/correlation /errors/releases
    /errors/user_impact /errors/storms /errors/diagnostic_dumps /errors/deprecations /errors/n_plus_one_summary
    /errors/cache_health_summary /errors/job_health_summary /errors/database_health_summary
    /errors/swallowed_exceptions /errors/rack_attack_summary /errors/missing_translations /errors/boot_errors
    /errors/actioncable_health_summary /errors/activestorage_health_summary /errors/llm_health_summary
  ]

  let(:config) { RailsErrorDashboard.configuration }

  before do
    config.authenticate_with = -> { true }
    flags.each { |flag| config.public_send("#{flag}=", true) }
  end

  after { RailsErrorDashboard.reset_configuration! }

  # @return [Integer] how often the host's backend was asked
  def while_down
    asked = 0
    down = I18n::Backend::Simple.new
    %i[translate localize].each do |method|
      down.define_singleton_method(method) do |*, **|
        asked += 1
        raise "the host's translations are down"
      end
    end
    original = I18n.backend
    I18n.backend = down
    yield
    asked
  ensure
    I18n.backend = original
  end

  # Not only 200: a page that asks the host and survives fails here too.
  it "answers on every page, and asks for nothing (hardening-1-0-rc2/REQ-142)" do
    seed = DashboardSeed.new.grow_to(2)
    answers = {}
    asked = while_down do
      (pages + [ "/errors/#{seed.first_error.id}" ]).each do |page|
        get "/error_dashboard#{page}"
        answers[page] = response.status
      end
    end

    expect(answers.reject { |_page, status| status == 200 }).to be_empty
    expect(asked).to eq(0)
  end

  describe "on the error page" do
    let!(:error) { create(:error_log) }

    def delays(*seconds)
      other = create(:error_log)
      found = seconds.map { |delay| { error: other, frequency: 3, avg_delay_seconds: delay } }
      allow_any_instance_of(RailsErrorDashboard::ErrorLog).to receive(:co_occurring_errors).and_return(found)
      while_down { get "/error_dashboard/errors/#{error.id}" }
      expect(response).to have_http_status(:ok)
      Nokogiri::HTML(response.body).css("td span.text-success, td span.text-warning").map { |node| node.text.strip }
    end

    # number_to_human's precision is of significant digits: it made 12.34
    # seconds "10 s" and 125 "100 s".
    it "says how far apart two errors were, to a tenth of a second (hardening-1-0-rc2/REQ-142)" do
      expect(delays(12.34, -125.0)).to include("12.3s after", "125.0s before")
    end
  end
end
