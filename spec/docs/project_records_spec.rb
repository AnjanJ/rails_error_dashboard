# frozen_string_literal: true

require "rails_helper"

# The repository's own records went stale unnoticed: PROJECT_MAP described
# 0.16.1, and two finished specs stayed open while later work changed their
# paths (hardening-1-0-rc2, REQ-88). ROADMAP's "Next up" is prose, checked by
# reading.
RSpec.describe "The repository's own records" do
  let(:root) { RailsErrorDashboard::Engine.root }

  # Paths the map names on purpose that aren't in this repository.
  ELSEWHERE = {
    "app/assets" => "the map says RED has none, and must not",
    "db/error_dashboard_migrate" => "a host app's folder for RED's migrations on a separate database"
  }.freeze

  it "has PROJECT_MAP name only paths that exist, or that it names as elsewhere (hardening-1-0-rc2/REQ-88)" do
    tops = %w[app bin config db docs lib spec test benchmark .github .shipkit .claude _guides _features _reference _getting_started]
    paths = root.join("PROJECT_MAP.md").read.scan(/`([^`\s]+)`/).flatten
      .map { |path| path.sub(/:\d+\z/, "").delete_suffix("/") }
      .select { |path| tops.include?(path.split("/").first) && path.include?("/") && !path.match?(/[*<>{}]/) }

    # Tracked files only: a git-ignored file this machine happens to have
    # isn't in a fresh checkout.
    tracked = IO.popen([ "git", "-C", root.to_s, "ls-files", "-z" ], &:read).split("\0")
    present = ->(path) { tracked.include?(path) || tracked.any? { |file| file.start_with?("#{path}/") } }

    expect(paths.size).to be > 20
    expect(paths.reject { |path| present.call(path) || ELSEWHERE.key?(path) }).to be_empty
    expect(ELSEWHERE.keys.reject { |path| paths.include?(path) }).to be_empty
    expect(root.join("app/assets")).not_to exist
  end

  # The skill went on naming two cascade commands after they were deleted.
  it "has the CQRS skill list only commands and queries that exist (hardening-1-0-rc2/REQ-88)" do
    skill = root.join(".claude/skills/cqrs-patterns/SKILL.md").read

    { "Commands" => RailsErrorDashboard::Commands, "Queries" => RailsErrorDashboard::Queries }.each do |kind, namespace|
      listed = skill[/^### Existing #{kind}\n(.*?)(?=^\#{2,} |\z)/m, 1].to_s
        .lines.flat_map { |line| line[/\A- (.*?) — /, 1].to_s.scan(/`(\w+)`/).flatten }

      expect(listed.size).to be > 10
      expect(listed.reject { |name| namespace.const_defined?(name, false) }).to be_empty
    end
  end

  it "has every spec under _shipped say it shipped (hardening-1-0-rc2/REQ-88)" do
    specs = Dir[root.join(".shipkit/specs/_shipped/*/spec.md")]

    expect(specs.size).to be >= 30
    expect(specs.reject { |spec| File.read(spec).match?(/^> Status: shipped/) }.map { |spec| spec.delete_prefix("#{root}/") }).to be_empty
  end
end
