# frozen_string_literal: true

# Abstract base class for models stored in the error dashboard database
#
# By default, this connects to the same database as the main application.
#
# To enable a separate error dashboard database:
# 1. Set config.use_separate_database = true in the gem configuration
# 2. Set config.database = :error_dashboard in the gem configuration
# 3. Add an "error_dashboard:" entry in config/database.yml
# 4. Run: rails db:create:error_dashboard
# 5. Run: rails db:migrate:error_dashboard
#
# For multi-app setups, point all apps' database.yml "error_dashboard:" entry
# to the same physical database. Each app is identified by config.application_name.
#
# Run "rails rails_error_dashboard:verify" to check your setup.
#
# Benefits of separate database:
# - Performance isolation (error logging doesn't slow down user requests)
# - Independent scaling (can put error DB on separate server)
# - Multi-app support (centralized error tracking across multiple Rails apps)
# - Different retention policies (archive old errors without affecting main data)
#
# Trade-offs:
# - No foreign keys between error_logs and users tables
# - No joins across databases (Rails handles with separate queries)
# - Slightly more complex operations (need to manage 2 databases)

module RailsErrorDashboard
  class ErrorLogsRecord < ActiveRecord::Base
    self.abstract_class = true

    # Database connection will be configured by the engine initializer
    # after the user's configuration is loaded
    # See lib/rails_error_dashboard/engine.rb

    # A required `belongs_to` is validated as Rails validates it under
    # `load_defaults 7.1` and later, whatever the host's own defaults are:
    # only when the foreign key is missing or has changed
    # (hardening-1-0-rc2/REQ-102).
    #
    # Rails picks one of two validations when the association is defined,
    # from the host's `active_record.belongs_to_required_validates_foreign_key`.
    # A host on `load_defaults` below 7.1 has it on, and there every save
    # validates the parent's presence by loading it: one more SELECT for each
    # recurring capture, each row of a batch action, each group a storm flush
    # reopens. So Rails is told the association is optional, and the
    # validation it adds under current defaults is added here, for every host.
    # Whether an association is required at all is still Rails' rule:
    # `optional:`, `required:`, then `belongs_to_required_by_default`.
    def self.belongs_to(name, scope = nil, **options)
      required =
        if options.key?(:required) then options.delete(:required)
        elsif options.key?(:optional) then !options[:optional]
        else belongs_to_required_by_default
        end
      reflection = super(name, scope, **options, optional: true)
      return reflection unless required

      association = reflect_on_association(name)
      validates_presence_of name, message: :required, if: lambda { |record|
        key_changed = record.read_attribute(association.foreign_key).nil? || record.attribute_changed?(association.foreign_key)
        key_changed || (association.polymorphic? &&
          (record.read_attribute(association.foreign_type).nil? || record.attribute_changed?(association.foreign_type)))
      }
      reflection
    end

    # Every transaction of a RED model goes through one of these two: the ones
    # RED opens, and the one Rails opens around a save, a touch or a destroy,
    # which doesn't call `transaction`. Their BEGIN, SAVEPOINT and COMMIT stay
    # out of the host's breadcrumbs (hardening-1-0-rc2/REQ-121).
    def self.transaction(**options, &block)
      Subscribers::BreadcrumbSubscriber.own_transaction(self) { super(**options, &block) }
    end

    def with_transaction_returning_status
      Subscribers::BreadcrumbSubscriber.own_transaction(self.class) { super }
    end

    # `belongs_to :user` for the host's user model (hardening-1-0-rc2/REQ-104):
    # the model named in config.user_model, whatever it is called, or ::User
    # when the setting is unset. Where there is no such Active Record model,
    # `user` is defined to answer nil, so asking a row for its user never
    # raises: a host need not have a class called User, and RED's Slack alert
    # for an error with a user id once failed in every host that didn't.
    #
    # Called from a model's class body, so it reads what the host has set by
    # the time RED's models load: its initializer has run by then (the engine
    # touches no model before after_initialize).
    def self.belongs_to_host_user
      model = host_user_class_name
      if model
        belongs_to :user, class_name: "::#{model}", optional: true
      else
        define_method(:user) { nil }
      end
    end

    # The host's user model, by name, or nil when the host has none RED can
    # read rows of. RED's guess at a model when the setting is unset (Account,
    # Member, Person) is deliberately not used: a user_id is not an account's
    # id, and a guessed model would show another record's e-mail.
    # @return [String, nil]
    def self.host_user_class_name
      name = RailsErrorDashboard.configuration.user_model.to_s.delete_prefix("::").presence || "User"
      model = name.safe_constantize
      name if model.is_a?(Class) && model < ActiveRecord::Base
    rescue StandardError, LoadError
      nil
    end

    # Read-side half of the invalid-bytes defence. Capture scrubs what it
    # writes, but SQLite and MySQL will happily hold a row written before that
    # (or by anything else), and one such string takes down every page that
    # renders it: ERB raises "invalid byte sequence in UTF-8". Scrubbing on load
    # makes the page render whether or not the operator has run
    # rails_error_dashboard:scrub_invalid_encoding yet. In memory only: nothing is
    # written, and the record is not left dirty.
    after_find :scrub_invalid_strings

    # Names of the attributes the load-time scrub had to repair, so that
    # Commands::ScrubInvalidEncoding can persist the repair: once the values
    # are clean in memory, re-reading them can no longer tell a bad row apart.
    # @return [Array<String>]
    def invalid_encoding_attributes
      @invalid_encoding_attributes || []
    end

    # Rails' default for a string column when the adapter has one (MySQL).
    DEFAULT_STRING_LIMIT = 255

    # Truncate string-typed attributes to their column limits. MySQL in strict
    # mode rejects an over-long value outright, the capture path rescues the
    # failure, and the error is silently lost — over a 300-character app
    # version. Columns without a declared limit are clamped to the Rails
    # default so behaviour is the same on every adapter. Text columns are
    # untouched. Identity (error_hash) is computed from the raw values before
    # this runs, so clamping display metadata never changes grouping.
    # @param attributes [Hash] attribute name => value
    # @return [Hash] a copy with over-long strings truncated
    def self.clamp_string_attributes(attributes)
      limits = string_column_limits
      attributes.each_with_object({}) do |(name, value), clamped|
        limit = limits[name.to_s]
        clamped[name] = if limit && value.is_a?(String) && value.length > limit
          value[0, limit]
        else
          value
        end
      end
    rescue => e
      RailsErrorDashboard::Logger.debug("clamp_string_attributes failed: #{e.message}")
      attributes
    end

    # @return [Hash] column name => character limit, string columns only (memoized per class)
    def self.string_column_limits
      @string_column_limits ||= columns_hash.each_with_object({}) do |(name, column), limits|
        limits[name] = column.limit || DEFAULT_STRING_LIMIT if column.type == :string
      end
    end

    # Bytes a TEXT column holds on MySQL, the tightest adapter RED supports.
    TEXT_LIMIT = 65_535

    # Text columns holding JSON. Cutting one would leave a payload nothing can
    # parse, so an oversized one is left out instead: context is RED's own data
    # to give up, and the error row survives without it.
    JSON_TEXT_COLUMNS = %w[
      request_params exception_cause environment_info breadcrumbs system_health
      local_variables instance_variables top_fingerprints dump_data
    ].freeze

    # The text-column half of clamp_string_attributes. MySQL in strict mode
    # rejects the whole INSERT when one TEXT value is over 65,535 bytes, and the
    # capture path rescues the failure, so a single oversized payload lost the
    # error. The same limit applies on every adapter, so the behaviour doesn't
    # depend on the database. Run on the final attributes, just before writing.
    # @param attributes [Hash] attribute name => value
    # @return [Hash] a copy with oversized text cut (plain text) or left out (JSON)
    def self.clamp_text_attributes(attributes)
      columns = text_columns
      attributes.each_with_object({}) do |(name, value), clamped|
        clamped[name] = if value.is_a?(String) && value.bytesize > TEXT_LIMIT && columns.include?(name.to_s)
          JSON_TEXT_COLUMNS.include?(name.to_s) ? nil : Services::CaptureLimits.cut_bytes(value, TEXT_LIMIT)
        else
          value
        end
      end
    rescue => e
      RailsErrorDashboard::Logger.debug("clamp_text_attributes failed: #{e.message}")
      attributes
    end

    # @return [Set<String>] text column names (memoized per class)
    def self.text_columns
      @text_columns ||= columns_hash.each_with_object(Set.new) do |(name, column), names|
        names << name if column.type == :text
      end
    end

    private

    def scrub_invalid_strings
      each_loaded_value do |name, value|
        next unless value.is_a?(String)
        next if value.encoding == Encoding::UTF_8 && value.valid_encoding? && !value.include?("\0")

        self[name] = Services::EncodingSanitizer.scrub(value)
        clear_attribute_changes([ name ])
        (@invalid_encoding_attributes ||= []) << name
      end
    rescue => e
      RailsErrorDashboard::Logger.debug("scrub on load failed: #{e.class}: #{e.message}")
    end

    # Each value the query loaded, as the database gave it, with its name
    # (hardening-1-0-rc2/REQ-118). `values` is private to Rails' lazy attribute
    # set, the same on 7.2, 8.0 and 8.1: the row itself, a Hash or an
    # ActiveRecord::Result::IndexedRow. Every public way to ask what was loaded
    # (attribute_names, has_attribute?, attributes_before_type_cast) first
    # builds an attribute for each column of the table, on every record, which
    # was most of the time of a page that reads three columns of 50,000 errors.
    # A set without a row to read (a record from YAML, a later Rails) is walked
    # attribute by attribute.
    def each_loaded_value
      row = @attributes.send(:values) if @attributes.respond_to?(:values, true)
      if row.respond_to?(:each_key) && row.respond_to?(:fetch)
        row.each_key { |name| yield name, row.fetch(name) }
      else
        @attributes.each_value { |attribute| yield attribute.name, attribute.value_before_type_cast }
      end
    end
  end
end
