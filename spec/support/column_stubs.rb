# frozen_string_literal: true

# Pretends a model's table lacks some columns, or has only some, for one
# example, and throws away what Rails built from that pretence once the example
# is over (hardening-1-0-rc2/REQ-107).
#
# Rails caches what it derives from column_names: attributes_builder keeps
# every attribute column_names didn't list as a default on every record loaded
# afterwards. A raw `allow(Model).to receive(:column_names)` left that cache
# built under the stub, and later examples saw columns they never selected.
# The around hook resets the model's column information after the example,
# outside it, where RSpec has already taken the stub down, so nothing is
# rebuilt from it. column_stub_cleanup_spec.rb keeps raw stubs out of spec/.
#
#   stub_column_names(RailsErrorDashboard::ErrorLog, without: %w[environment])
#   stub_column_names(RailsErrorDashboard::ErrorOccurrence, only: %w[id error_log_id])
module ColumnStubs
  def self.models
    @models ||= Set.new
  end

  def stub_column_names(model, without: nil, only: nil)
    raise ArgumentError, "stub_column_names takes without: or only:, not both" unless without.nil? ^ only.nil?

    ColumnStubs.models << model
    allow(model).to receive(:column_names).and_wrap_original do |original|
      (only ? only.map(&:to_s) : original.call - Array(without).map(&:to_s)).freeze
    end
  end
end

RSpec.configure do |config|
  config.include ColumnStubs

  config.around do |example|
    example.run
  ensure
    ColumnStubs.models.each(&:reset_column_information)
    ColumnStubs.models.clear
  end
end
