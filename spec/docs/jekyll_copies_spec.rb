# frozen_string_literal: true

require "rails_helper"

# The Jekyll site serves a copy of each docs/ page (see _config.yml), with its
# links rewritten for the site. A copy edited apart from its page drifts:
# _guides/notifications.md went without "Muting Notifications for Specific
# Errors" (hardening-1-0-rc2, REQ-75).
RSpec.describe "The Jekyll copies of the docs" do
  root = RailsErrorDashboard::Engine.root
  copies = Dir[root.join("{_getting_started,_guides,_features,_reference}/*.md")].sort

  # A copy is named after its page: docs/guides/SOLID_QUEUE_SETUP.md is
  # _guides/solid-queue-setup.md. The docs index is _getting_started/documentation.md.
  page_of = lambda do |copy|
    name = File.basename(copy, ".md")
    next root.join("docs/README.md").to_s if name == "documentation"

    Dir[root.join("docs/**/*.md")].find { |page| File.basename(page, ".md").downcase.tr("_", "-") == name }
  end

  # A page's lines, headings included, without front matter, blank lines or
  # link targets, which a copy rewrites.
  lines_of = lambda do |path|
    File.read(path).sub(/\A---\n.*?\n---\n/m, "").lines
      .map { |line| line.rstrip.gsub(/\]\([^)]*\)/, "]()") }
      .reject(&:empty?)
  end

  it "has a docs/ page for every copy (hardening-1-0-rc2/REQ-75)" do
    expect(copies.size).to be > 30
    expect(copies.reject { |copy| page_of.call(copy) }.map { |copy| File.basename(copy) }).to be_empty
  end

  copies.each do |copy|
    page = page_of.call(copy)
    next unless page

    name = Pathname(copy).relative_path_from(root).to_s
    source = Pathname(page).relative_path_from(root).to_s

    it "#{name} carries every section and line of #{source}, links aside (hardening-1-0-rc2/REQ-75)" do
      have = lines_of.call(copy).tally
      missing = lines_of.call(page).reject { |line| have[line].to_i.positive? && (have[line] -= 1) }

      expect(missing).to be_empty, "#{missing.size} lines of #{source} are missing from #{name}:\n#{missing.first(10).join("\n")}"
    end
  end
end
