# frozen_string_literal: true

require "rails_helper"

# validate! accepted log_level :fatal, but LOG_LEVELS had no :fatal, so every
# internal log call compared an Integer with nil and raised, including the
# Logger.error calls inside rescue blocks.
RSpec.describe RailsErrorDashboard::Logger do
  let(:config) { RailsErrorDashboard.configuration }

  around do |example|
    original = [ config.log_level, config.enable_internal_logging ]
    example.run
  ensure
    config.log_level, config.enable_internal_logging = original
  end

  before do
    config.enable_internal_logging = true
    %i[debug info warn error].each { |level| allow(Rails.logger).to receive(level) }
  end

  def log_everything
    described_class.debug("debug message")
    described_class.info("info message")
    described_class.warn("warn message")
    described_class.error("error message")
  end

  it "accepts at boot exactly the levels it defines" do
    described_class::LOG_LEVELS.each_key do |level|
      config.log_level = level
      expect { config.validate! }.not_to raise_error, "validate! rejected #{level.inspect}"
    end

    config.log_level = :verbose
    expect { config.validate! }.to raise_error(RailsErrorDashboard::ConfigurationError, /log_level/)
  end

  it "defines :fatal, which validate! has always accepted" do
    expect(described_class::LOG_LEVELS).to include(:fatal)
  end

  it "logs nothing and raises nothing at :fatal" do
    config.log_level = :fatal

    expect { log_everything }.not_to raise_error
    expect(Rails.logger).not_to have_received(:error)
  end

  it "never raises, whatever log_level holds" do
    [ :nonsense, "error", 42 ].each do |level|
      config.log_level = level
      expect { log_everything }.not_to raise_error, "raised for log_level #{level.inspect}"
    end
  end

  it "still logs errors at :error" do
    config.log_level = :error

    log_everything

    expect(Rails.logger).to have_received(:error).with("[RailsErrorDashboard] error message")
    expect(Rails.logger).not_to have_received(:warn)
  end

  it "still logs debug messages at :debug with internal logging on" do
    config.log_level = :debug

    log_everything

    expect(Rails.logger).to have_received(:debug).with("[RailsErrorDashboard] debug message")
  end

  it "logs nothing at :silent" do
    config.log_level = :silent

    log_everything

    expect(Rails.logger).not_to have_received(:error)
  end

  it "writes the prefix once when a message already starts with it (hardening-1-0-rc2/REQ-74)" do
    config.log_level = :debug

    %i[debug info warn error].each { |level| described_class.public_send(level, "[RailsErrorDashboard] #{level} message") }

    %i[debug info warn error].each do |level|
      expect(Rails.logger).to have_received(level).with("[RailsErrorDashboard] #{level} message")
    end
  end

  # For a line that isn't a failure and that people see with the defaults.
  describe ".notice" do
    before { config.enable_internal_logging = false }

    it "is at warn level unless told, without enable_internal_logging (hardening-1-0-rc2/REQ-210)" do
      config.log_level = :error
      described_class.notice("no channel")

      expect(Rails.logger).to have_received(:warn).once.with("[RailsErrorDashboard] no channel")
      expect(Rails.logger).not_to have_received(:info)
    end

    it "is at info level when told, without enable_internal_logging (hardening-1-0-rc2/REQ-210)" do
      config.log_level = :error
      described_class.notice("issue closed", level: :info)

      expect(Rails.logger).to have_received(:info).once.with("[RailsErrorDashboard] issue closed")
      expect(Rails.logger).not_to have_received(:warn)
    end

    it "is not written at :silent or :fatal, at either level (hardening-1-0-rc2/REQ-210)" do
      config.enable_internal_logging = true
      %i[silent fatal].product(%i[warn info]).each do |log_level, level|
        config.log_level = log_level
        described_class.notice("lost", level: level)
      end

      expect(Rails.logger).not_to have_received(:warn)
      expect(Rails.logger).not_to have_received(:info)
    end

    it "never raises, with a broken logger or a broken configuration (hardening-1-0-rc2/REQ-210)" do
      allow(Rails.logger).to receive(:warn).and_raise(IOError, "disk full")
      expect { described_class.notice("lost") }.not_to raise_error

      allow(Rails).to receive(:logger).and_return(nil)
      expect { described_class.notice("lost", level: :info) }.not_to raise_error

      allow(RailsErrorDashboard).to receive(:configuration).and_raise("no configuration")
      expect { described_class.notice("lost") }.not_to raise_error
    end
  end
end

# Each line RED logs starts with "[RailsErrorDashboard]" once (hardening-1-0-rc2,
# REQ-74). RED's Logger adds it, so a call to it passes none; a call straight to
# Rails.logger, or any other logger, passes it as the start of a literal
# message. A capture failure's detail lines go to Logger.debug, so they pass none.
RSpec.describe "The prefix on each line RED logs" do
  LOG_PREFIX_LEVELS = %i[debug info warn notice boot_warning error fatal unknown].freeze
  RED_LOGGERS = %w[Logger RailsErrorDashboard::Logger ::RailsErrorDashboard::Logger].freeze

  # Calls whose message the scan can't read, and why each is still prefixed once.
  UNREAD_MESSAGES = {
    "lib/rails_error_dashboard/logger.rb" => "RED's Logger adds the prefix to every message it writes"
  }.freeze

  def nodes(node)
    [ node, *node.compact_child_nodes.flat_map { |child| nodes(child) } ]
  end

  # The literal text a message starts with, or nil when it starts with code. A
  # message continued with a backslash nests one interpolated string in another.
  def message_head(node)
    case node
    when Prism::StringNode then node.unescaped
    when Prism::InterpolatedStringNode then message_head(node.parts.first)
    end
  end

  def message_of(call)
    argument = call.arguments&.arguments&.first
    return argument unless argument.nil? || argument.is_a?(Prism::BlockArgumentNode)

    call.block.body&.body&.last if call.block.is_a?(Prism::BlockNode)
  end

  # Every log call in the source that breaks the rule, as "line: reason".
  def prefix_offences(source, file = "(source)")
    offences = []
    nodes(Prism.parse(source).value).grep(Prism::CallNode).each do |call|
      receiver = call.receiver&.slice
      next unless receiver

      if call.name == :report && receiver.end_with?("CaptureFailureLog") && call.block.is_a?(Prism::BlockNode)
        nodes(call.block).each do |node|
          head = message_head(node)
          offences << "#{file}:#{node.location.start_line}: a capture failure's detail passes the prefix" if head&.start_with?("[Rails")
        end
        next
      end

      next unless LOG_PREFIX_LEVELS.include?(call.name)

      head = message_head(message_of(call))
      line = "#{file}:#{call.location.start_line}"
      if RED_LOGGERS.include?(receiver)
        offences << "#{line}: RED's Logger is passed a prefix" if head&.start_with?("[Rails")
      elsif receiver.match?(/logger\z/i)
        if head.nil?
          offences << "#{line}: #{receiver} is passed a message that doesn't start with literal text" unless UNREAD_MESSAGES.key?(file)
        elsif !head.start_with?("[RailsErrorDashboard] ")
          offences << "#{line}: #{receiver} is passed a message without the prefix"
        end
      end
    end
    offences.uniq
  end

  it "finds no log call in lib/ or app/ that writes the prefix twice, or not at all (hardening-1-0-rc2/REQ-74)" do
    root = RailsErrorDashboard::Engine.root
    offences = Dir[root.join("{lib,app}/**/*.rb")].sort.flat_map do |path|
      prefix_offences(File.read(path), Pathname(path).relative_path_from(root).to_s)
    end

    expect(offences).to be_empty, "#{offences.size} log calls break the rule:\n#{offences.join("\n")}"
  end

  it "reads each call it can't scan as the reason says (hardening-1-0-rc2/REQ-74)" do
    UNREAD_MESSAGES.each_key do |file|
      expect(RailsErrorDashboard::Engine.root.join(file)).to exist
    end
    expect(RailsErrorDashboard::Deprecation::PREFIX).to start_with("[RailsErrorDashboard] ")
  end

  it "catches each way a line can miss the rule (hardening-1-0-rc2/REQ-74)" do
    {
      'Logger.debug("[RailsErrorDashboard] twice")' => 1,
      'RailsErrorDashboard::Logger.error("[Rails Error Dashboard] twice")' => 1,
      'RailsErrorDashboard::Logger.boot_warning("[RailsErrorDashboard] twice")' => 1,
      'RailsErrorDashboard::Logger.notice("[RailsErrorDashboard] twice", level: :info)' => 1,
      'Rails.logger.error("no prefix")' => 1,
      'Rails.logger.warn("[Rails Error Dashboard] another spelling")' => 1,
      'Rails.logger.error(e.backtrace.first(5).join("\n"))' => 1,
      'Rails.logger.debug { "no prefix" }' => 1,
      'Rails.logger.debug { "[RailsErrorDashboard] once" }' => 0,
      'logger.error("no prefix")' => 1,
      '@logger.info("[RailsErrorDashboard Audit] another spelling")' => 1,
      'CaptureFailureLog.report("Site", e) { "[RailsErrorDashboard] detail" }' => 1,
      'Rails.logger.error("[RailsErrorDashboard] once " \\' + "\n" + '"and more")' => 0,
      'Rails.logger.info("[RailsErrorDashboard] once #{1}")' => 0,
      'Rails.logger.error("[RailsErrorDashboard] #{x} once " \\' + "\n" + '"and more")' => 0,
      'Logger.error("[RailsErrorDashboard] #{x} twice " \\' + "\n" + '"and more")' => 1,
      'CaptureFailureLog.report("Site", e) { "[RailsErrorDashboard] #{x} detail " \\' + "\n" + '"and more" }' => 1,
      'Logger.debug("no prefix: the Logger adds it")' => 0,
      'Logger.error(line)' => 0,
      'CaptureFailureLog.report("Site", e) { "detail" }' => 0
    }.each do |source, count|
      expect(prefix_offences(source).size).to eq(count), "#{source}: #{prefix_offences(source).inspect}"
    end
  end
end
