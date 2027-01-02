# frozen_string_literal: true

require "rails_helper"

# Every failure RED logs is written with the default settings, and not at
# log_level :silent, which promises nothing is (hardening-1-0-rc2/REQ-210).
RSpec.describe "The line a failure logs, by log_level" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:log) { StringIO.new }

  around do |example|
    saved = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    Rails.logger.formatter = ->(severity, _time, _program, message) { "#{severity} #{message}\n" }
    example.run
  ensure
    Rails.logger = saved
  end

  after { RailsErrorDashboard.reset_configuration! }

  # RED's own lines: the swapped logger gets Active Job's and the host's too.
  def red_lines
    log.string.lines(chomp: true).grep(/\[RailsErrorDashboard\]/)
  end

  def expect_error_line_unless_silent(line)
    expect(config).to have_attributes(log_level: :error, enable_internal_logging: false)
    yield
    expect(red_lines.grep(line).size).to eq(1), "no line like #{line.inspect} in:\n#{log.string}"
    expect(red_lines).to all(start_with("ERROR [RailsErrorDashboard] "))

    log.truncate(0)
    log.rewind
    config.log_level = :silent
    yield
    expect(red_lines).to eq([])
  end

  describe "in a job" do
    it "is at error level when cascade detection fails, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      config.enable_error_cascades = true
      allow(RailsErrorDashboard::Services::CascadeDetector).to receive(:call).and_raise("no table")

      expect_error_line_unless_silent(/CascadeDetectionJob failed: RuntimeError: no table/) do
        expect { RailsErrorDashboard::CascadeDetectionJob.new.perform }.to raise_error("no table")
      end
    end

    it "is at error level when the circuit breaker drops an issue, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      job = RailsErrorDashboard::CreateIssueJob
      job.class_variable_set(:@@recent_failures, Array.new(job::CIRCUIT_BREAKER_THRESHOLD) { Time.current })

      expect_error_line_unless_silent(/CreateIssueJob circuit breaker open/) { job.new.perform(1) }
    ensure
      job.class_variable_set(:@@recent_failures, [])
    end

    it "leaves a success to enable_internal_logging (hardening-1-0-rc2/REQ-210)" do
      allow(RailsErrorDashboard::Services::BaselineCalculator).to receive(:calculate_all_baselines).and_return({ calculated: 3 })

      RailsErrorDashboard::BaselineCalculationJob.new.perform
      expect(red_lines).to eq([])

      config.enable_internal_logging = true
      config.log_level = :info
      RailsErrorDashboard::BaselineCalculationJob.new.perform
      expect(red_lines).to eq([ "INFO [RailsErrorDashboard] Baselines recalculated: 3" ])
    end
  end
end
