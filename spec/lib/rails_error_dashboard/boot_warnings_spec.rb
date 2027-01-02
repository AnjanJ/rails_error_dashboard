# frozen_string_literal: true

require "rails_helper"
require "open3"
require "rbconfig"

# What RED warns about while the app boots is seen with the default settings,
# and is not written under log_level :silent, which promises nothing is.
RSpec.describe "RED's warnings at boot" do
  describe "Logger.boot_warning" do
    let(:config) { RailsErrorDashboard.configuration }
    let(:lines) { [] }

    before { allow(Rails.logger).to receive(:warn) { |line| lines << line } }

    def warn_at(level)
      config.log_level = level
      RailsErrorDashboard::Logger.boot_warning("the pool is small")
    end

    it "is written at warn level by default, with the prefix (hardening-1-0-rc2/REQ-204)" do
      expect(config.enable_internal_logging).to be(false)
      RailsErrorDashboard::Logger.boot_warning("the pool is small")

      expect(lines).to eq([ "[RailsErrorDashboard] the pool is small" ])
    end

    it "is written at every level that writes RED's error lines (hardening-1-0-rc2/REQ-204)" do
      %i[debug info warn error].each { |level| warn_at(level) }

      expect(lines.size).to eq(4)
    end

    it "is not written at :silent or :fatal (hardening-1-0-rc2/REQ-204)" do
      %i[silent fatal].each { |level| warn_at(level) }

      expect(lines).to eq([])
    end

    it "never raises, with a broken configuration or a broken logger (hardening-1-0-rc2/REQ-204)" do
      allow(Rails.logger).to receive(:warn).and_raise(IOError, "disk full")
      expect { RailsErrorDashboard::Logger.boot_warning("lost") }.not_to raise_error

      allow(Rails).to receive(:logger).and_return(nil)
      expect { RailsErrorDashboard::Logger.boot_warning("lost") }.not_to raise_error

      allow(RailsErrorDashboard).to receive(:configuration).and_raise("no configuration")
      expect { RailsErrorDashboard::Logger.boot_warning("lost") }.not_to raise_error
    end
  end

  # The engine's boot block can't run twice in one process, so a child boots.
  describe "in an app that boots" do
    def boot_lines(level)
      script = <<~'RUBY'
        require File.expand_path("spec/dummy/config/application", Dir.pwd)
        Dummy::Application.config.logger = Logger.new($stdout)
        Dummy::Application.initializer "boot_warnings_spec", after: :load_config_initializers do
          RailsErrorDashboard.configuration.log_level = ARGV.first.to_sym
          RailsErrorDashboard.configuration.git_branch_strategy = :master
          RailsErrorDashboard.configuration.enable_otel_export = true
          RailsErrorDashboard::Integrations::Tracer.define_singleton_method(:otel_api_loaded?) { false }
          RailsErrorDashboard.configuration.enable_scheduled_digests = true
          ActionMailer.send(:remove_const, :Base)
        end
        Rails.application.initialize!
        puts "booted"
      RUBY
      output, status = Open3.capture2e(RbConfig.ruby, "-e", script, level, chdir: RailsErrorDashboard::Engine.root.to_s)
      expect(status).to be_success, output
      expect(output).to include("booted")
      output.lines.grep(/WARN.*\[RailsErrorDashboard\]/)
    end

    it "warns of a setting, a missing OpenTelemetry API and a framework that isn't loaded, and of none at :silent (hardening-1-0-rc2/REQ-204)" do
      warnings = [ /git_branch_strategy must be one of/, /OpenTelemetry API/, /doesn't load Action Mailer/ ]

      written = boot_lines("error")
      warnings.each { |warning| expect(written.grep(warning).size).to eq(1), "#{warning.inspect} in #{written}" }
      expect(boot_lines("silent")).to eq([])
    end
  end
end
