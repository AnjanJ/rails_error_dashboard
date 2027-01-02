# frozen_string_literal: true

require "rails_helper"
require "prism"

# hardening-1-0-rc2/REQ-210. Every line RED logs goes through its own logger,
# which log_level :silent stops. A new line that goes straight to Rails.logger is
# found here, by reading the source.
RSpec.describe "RED's log lines" do
  let(:reds_logger) { "lib/rails_error_dashboard/logger.rb" }

  # Another file that may name Rails.logger, how often, and why.
  let(:allowed) do
    {
      # An example plugin that writes to the logger the host gives it; this is the default for that argument.
      "lib/rails_error_dashboard/plugins/audit_log_plugin.rb" => 1
    }
  end

  let(:levels) { %i[debug info warn error fatal unknown add log] }

  # The lines of the Ruby source that name Rails.logger, or call a level on the
  # `logger` a controller or a job has, which is the host's too.
  def direct_lines(source)
    found = []
    visit = lambda do |node|
      found << node.location.start_line if node.is_a?(Prism::CallNode) && (rails_logger?(node) || on_own_logger?(node))
      node.compact_child_nodes.each(&visit)
    end
    visit.call(Prism.parse(source).value)
    found
  end

  def rails_logger?(call)
    call.name == :logger && call.receiver&.slice&.delete_prefix("::") == "Rails"
  end

  def on_own_logger?(call)
    receiver = call.receiver
    levels.include?(call.name) && receiver.is_a?(Prism::CallNode) && receiver.name == :logger &&
      (receiver.receiver.nil? || receiver.receiver.is_a?(Prism::SelfNode))
  end

  # Only the Ruby in a template, each line where it was.
  def ruby_in(path)
    source = File.read(path)
    return source unless path.end_with?(".erb")

    ActionView::Template::Handlers::ERB::Erubi.new(source).src
  end

  it "go through RED's logger, never straight to Rails.logger (hardening-1-0-rc2/REQ-210)" do
    root = RailsErrorDashboard::Engine.root
    paths = Dir[root.join("{lib,app}/**/*.{rb,rake,erb}")].sort
    expect(paths.size).to be > 200

    found = paths.to_h { |path| [ Pathname(path).relative_path_from(root).to_s, direct_lines(ruby_in(path)) ] }
    expect(found.delete(reds_logger)).not_to be_empty # so the scan does find them
    found.reject! { |file, lines| lines.size == allowed.fetch(file, 0) }

    expect(found).to be_empty, "#{found.values.sum(&:size)} direct calls; use RailsErrorDashboard::Logger:\n" \
                               "#{found.map { |file, lines| "#{file}: lines #{lines.join(", ")}" }.join("\n")}"
  end

  it "are found in each way a line can reach Rails.logger (hardening-1-0-rc2/REQ-210)" do
    {
      'Rails.logger.warn("x")' => 1,
      '::Rails.logger&.error "x"' => 1,
      'Rails.logger.debug { "x" }' => 1,
      "def log(to = Rails.logger) = to.info(1)" => 1,
      'logger.error("x")' => 1,
      'self.logger.error("x")' => 1,
      'RailsErrorDashboard::Logger.error("x")' => 0,
      'Logger.notice("x", level: :info)' => 0,
      '# Rails.logger.warn("x")' => 0,
      '@logger.info("x")' => 0
    }.each { |source, count| expect(direct_lines(source).size).to eq(count), source }
  end
end
