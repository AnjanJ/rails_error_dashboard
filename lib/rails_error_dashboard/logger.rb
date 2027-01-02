# frozen_string_literal: true

module RailsErrorDashboard
  # Internal logger wrapper for Rails Error Dashboard
  #
  # Error lines need only log_level, which defaults to :error; a failed
  # capture writes its line through Services::CaptureFailureLog. debug, info
  # and warn need enable_internal_logging too, notice and boot_warning don't.
  # :silent writes nothing
  # (hardening-1-0-rc2, REQ-54 to REQ-58, REQ-61, REQ-210).
  #
  # @example Enable logging for debugging
  #   RailsErrorDashboard.configure do |config|
  #     config.enable_internal_logging = true
  #     config.log_level = :debug
  #   end
  module Logger
    # What every line RED logs starts with, once (hardening-1-0-rc2, REQ-74).
    PREFIX = "[RailsErrorDashboard]"

    # The levels Configuration#validate! accepts: it reads this hash, so the two
    # can't drift apart again (validate! once accepted :fatal while this hash
    # lacked it, and every log call raised). RED emits nothing at :fatal, so it
    # logs nothing, as with Ruby's Logger.
    LOG_LEVELS = {
      debug: 0,
      info: 1,
      warn: 2,
      error: 3,
      fatal: 4,
      silent: 5
    }.freeze

    class << self
      # Log debug message (only if internal logging enabled)
      #
      # @param message [String] The message to log
      # @example
      #   RailsErrorDashboard::Logger.debug("Processing error #123")
      def debug(message)
        return unless logging_enabled?
        return unless log_level_enabled?(:debug)

        Rails.logger.debug(formatted_message(message))
      end

      # Log info message (only if internal logging enabled)
      #
      # @param message [String] The message to log
      # @example
      #   RailsErrorDashboard::Logger.info("Registered plugin: MyPlugin")
      def info(message)
        return unless logging_enabled?
        return unless log_level_enabled?(:info)

        Rails.logger.info(formatted_message(message))
      end

      # Log warning message (only if internal logging enabled)
      #
      # @param message [String] The message to log
      # @example
      #   RailsErrorDashboard::Logger.warn("Plugin already registered")
      def warn(message)
        return unless logging_enabled?
        return unless log_level_enabled?(:warn)

        Rails.logger.warn(formatted_message(message))
      end

      # Log a warning about the app's own setup, found while it boots. It is for
      # everyone who runs the app, so enable_internal_logging isn't asked: it is
      # written wherever RED's error lines are, so not at :silent or :fatal.
      # Never raises.
      #
      # @param message [String] The message to log
      # @example
      #   RailsErrorDashboard::Logger.boot_warning("The pool is smaller than Sidekiq's threads")
      def boot_warning(message)
        notice(message)
      end

      # Log a line that isn't a failure but that people see with the default
      # settings: a refused request, a deprecation, an issue closed. Written
      # wherever RED's error lines are, whatever enable_internal_logging says, so
      # not at :silent or :fatal. Never raises.
      #
      # @param message [String] The message to log
      # @param level [Symbol] the level it is written at, :warn or :info
      # @example
      #   RailsErrorDashboard::Logger.notice("Closed issue #12", level: :info)
      def notice(message, level: :warn)
        return unless log_level_enabled?(:error)

        text = formatted_message(message)
        level == :info ? Rails.logger.info(text) : Rails.logger.warn(text)
      rescue StandardError
        nil
      end

      # Log error message
      # Errors are logged by default unless log_level is :silent
      #
      # @param message [String] The message to log
      # @example
      #   RailsErrorDashboard::Logger.error("Failed to save error log")
      def error(message)
        return unless log_level_enabled?(:error)

        Rails.logger.error(formatted_message(message))
      end

      # Would a message at this level be written? The same gates as the
      # methods above: error needs only log_level, the other levels need
      # enable_internal_logging too. For callers that build a message only
      # when it will be written.
      #
      # @param level [Symbol] :debug, :info, :warn or :error
      # @return [Boolean]
      def enabled?(level)
        return false unless level == :error || logging_enabled?

        log_level_enabled?(level)
      rescue StandardError
        false
      end

      private

      # Check if internal logging is enabled
      #
      # @return [Boolean]
      def logging_enabled?
        RailsErrorDashboard.configuration.enable_internal_logging
      end

      # Check if the given log level is enabled
      #
      # @param level [Symbol] The log level to check (:debug, :info, :warn, :error)
      # @return [Boolean]
      def log_level_enabled?(level)
        config_level = RailsErrorDashboard.configuration.log_level.to_s.to_sym
        LOG_LEVELS.fetch(level) >= LOG_LEVELS.fetch(config_level, LOG_LEVELS[:silent])
      rescue StandardError
        # The logger runs inside rescue blocks on the capture path; it must never raise.
        false
      end

      # The message with RED's prefix, added unless it starts with it already
      #
      # @param message [String] The message to format
      # @return [String] Formatted message with prefix
      def formatted_message(message)
        text = message.to_s
        text.start_with?(PREFIX) ? text : "#{PREFIX} #{text}"
      end
    end
  end
end
