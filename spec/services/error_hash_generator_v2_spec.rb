# frozen_string_literal: true

require "rails_helper"
require "shellwords"
require "tmpdir"

# The v2 fingerprint recipe and ErrorHashGenerator.identities.
# See .shipkit/specs/hardening-1-0-rc2 (REQ-1 to REQ-4, REQ-7; REQ-2 amended
# 2026-11-20 to skip a C method's frame reported at its caller's line).
module ErrorHashGeneratorV2Fixtures
  def self.two_lines(flag)
    raise ArgumentError, "boom" if flag
    raise ArgumentError, "boom"
  end

  def self.first_method
    raise ArgumentError, "boom"
  end

  def self.second_method
    raise ArgumentError, "boom"
  end

  def self.load_user(params) = params.fetch(:id)
  def self.load_order(params) = params.fetch(:id)

  def self.parse_a(value) = Integer(value)
  def self.parse_b(value) = Integer(value)

  def self.send_to_nil(name) = nil.public_send(name)

  def self.split_words(text) = Shellwords.split(text)
end

RSpec.describe RailsErrorDashboard::Services::ErrorHashGenerator, ".identities" do
  let(:fixtures) { ErrorHashGeneratorV2Fixtures }

  def capture
    yield
    raise "expected the block to raise"
  rescue => e
    e
  end

  def identities(exception, context = {})
    described_class.identities(exception, context)
  end

  # An exception with the same class, message, name and backtrace strings, but
  # no backtrace_locations: a backtrace set from strings.
  def strings_only(exception)
    copy = exception.is_a?(NameError) ? exception.class.new(exception.message, exception.name) : exception.class.new(exception.message)
    copy.set_backtrace(exception.backtrace)
    copy
  end

  describe "the result" do
    it "returns opaque 16-character v2 and v1 identities and no custom value" do
      result = identities(capture { fixtures.first_method })

      expect(result.keys).to contain_exactly(:v2, :v1, :custom)
      expect(result[:v2]).to match(/\A[0-9a-f]{16}\z/)
      expect(result[:v1]).to match(/\A[0-9a-f]{16}\z/)
      expect(result[:custom]).to be_nil
      expect(result[:v2]).not_to eq(result[:v1])
    end

    it "gives v1 equal to rc.1's ErrorHashGenerator.call once completed with the application (hardening-1-0-rc2/REQ-5)" do
      error = capture { fixtures.first_method }
      context = { controller_name: "users", action_name: "show" }

      completed = described_class.complete(identities(error, context)[:v1], 7)
      rc1 = described_class.call(error, controller_name: "users", action_name: "show", application_id: 7)

      expect(completed).to eq(rc1)
    end
  end

  describe "the app frame's path, relative to Rails.root (hardening-1-0-rc2/REQ-1)" do
    around do |example|
      Dir.mktmpdir("red-v2-") do |tmp|
        @tmp = File.realpath(tmp)
        example.run
      end
    end

    # The same file, deployed to a new release directory, as Capistrano does.
    def deploy(release)
      dir = File.join(@tmp, "releases", release)
      FileUtils.mkdir_p(File.join(dir, "app/services"))
      File.write(File.join(dir, "app/services/widget_service.rb"), <<~RUBY)
        module ErrorHashGeneratorV2Widget
          def self.explode
            raise ArgumentError, "widget 42 failed"
          end
        end
      RUBY
      dir
    end

    def raise_from(dir, root:)
      silence_warnings { load File.join(dir, "app/services/widget_service.rb") }
      error = capture { ErrorHashGeneratorV2Widget.explode }
      allow(Rails).to receive(:root).and_return(Pathname.new(root))
      identities(error)
    end

    it "gives one v2 identity for one file loaded from two release directories" do
      first = deploy("20261101000000")
      second = deploy("20261102000000")

      from_first = raise_from(first, root: first)
      from_second = raise_from(second, root: second)

      expect(from_second[:v2]).to eq(from_first[:v2])
      expect(from_second[:v1]).not_to eq(from_first[:v1]) # rc.1 split them
    end

    it "gives the same v2 identity when Rails.root is a symlink to the release" do
      release = deploy("20261102000000")
      current = File.join(@tmp, "current")
      File.symlink(release, current)

      through_release = raise_from(release, root: release)
      through_symlink_root = raise_from(release, root: current)
      loaded_through_symlink = raise_from(current, root: current)

      expect(through_symlink_root[:v2]).to eq(through_release[:v2])
      expect(loaded_through_symlink[:v2]).to eq(through_release[:v2])
    end
  end

  describe "frames that are not the app's (hardening-1-0-rc2/REQ-2)" do
    it "skips an <internal: frame" do
      error = capture { fixtures.parse_a("x") }
      other = capture { fixtures.parse_b("x") }

      expect(identities(error)[:v2]).not_to eq(identities(other)[:v2])
    end

    it "skips frames under Ruby's own library directory" do
      error = capture { fixtures.split_words("a 'b") }
      expect(error.backtrace_locations.first.path).to start_with(RbConfig::CONFIG["rubylibdir"])

      same_method = capture { fixtures.split_words("c 'd") }
      expect(identities(error)[:v2]).to eq(identities(same_method)[:v2])

      direct = capture { Shellwords.split("a 'b") }
      expect(identities(error)[:v2]).not_to eq(identities(direct)[:v2])
    end

    it "skips a C method's frame reported at its caller's line" do
      user = capture { fixtures.load_user({}) }
      order = capture { fixtures.load_order({}) }

      expect(user.message).to eq(order.message)
      expect(identities(user)[:v2]).not_to eq(identities(order)[:v2])
      expect(identities(user)[:v1]).to eq(identities(order)[:v1]) # rc.1 merged them
    end
  end

  describe "the app frame's method, without its line (hardening-1-0-rc2/REQ-3)" do
    it "gives one v2 identity for one method raising at two lines" do
      at_first_line = capture { fixtures.two_lines(true) }
      at_second_line = capture { fixtures.two_lines(false) }

      expect(at_first_line.backtrace_locations.first.lineno).not_to eq(at_second_line.backtrace_locations.first.lineno)
      expect(identities(at_first_line)[:v2]).to eq(identities(at_second_line)[:v2])
    end

    it "gives two v2 identities for two methods in one file" do
      first = capture { fixtures.first_method }
      second = capture { fixtures.second_method }

      expect(identities(first)[:v2]).not_to eq(identities(second)[:v2])
      expect(identities(first)[:v1]).to eq(identities(second)[:v1]) # rc.1 merged them
    end
  end

  describe "NameError#name (hardening-1-0-rc2/REQ-4)" do
    it "gives two v2 identities for two misspelled method names" do
      nme = capture { fixtures.send_to_nil(:nme) }
      emial = capture { fixtures.send_to_nil(:emial) }

      expect(identities(nme)[:v2]).not_to eq(identities(emial)[:v2])
    end

    # Ruby 3.4 quotes the name as 'nme', which the normaliser folds to '', so
    # the message alone can't tell the two apart. Ruby 3.3 writes `nme', which
    # it doesn't fold. Both messages are written the 3.4 way here, so the name
    # is the only difference on every Ruby.
    it "tells two names apart when their messages normalise the same" do
      raised = capture { fixtures.send_to_nil(:nme) }
      nme, emial = [ :nme, :emial ].map do |name|
        NoMethodError.new("undefined method '#{name}' for nil", name).tap { |error| error.set_backtrace(raised.backtrace) }
      end

      expect(described_class.normalize_message(nme.message)).to eq(described_class.normalize_message(emial.message))
      expect(identities(nme)[:v2]).not_to eq(identities(emial)[:v2])
      expect(identities(nme)[:v1]).to eq(identities(emial)[:v1]) # rc.1 merged them
    end

    it "replaces digits in the name, as in the message" do
      first = capture { fixtures.send_to_nil(:item_1) }
      second = capture { fixtures.send_to_nil(:item_22) }

      expect(identities(first)[:v2]).to eq(identities(second)[:v2])
    end
  end

  describe "a backtrace set from strings (hardening-1-0-rc2/REQ-1, REQ-2, REQ-3)" do
    it "gives the same v2 identity as the backtrace locations" do
      [
        capture { fixtures.two_lines(true) },
        capture { fixtures.load_user({}) },
        capture { fixtures.parse_a("x") },
        capture { fixtures.split_words("a 'b") },
        capture { fixtures.send_to_nil(:nme) }
      ].each do |error|
        copy = strings_only(error)
        expect(copy.backtrace_locations).to be_nil

        expect(identities(copy)[:v2]).to eq(identities(error)[:v2]), "for #{error.class}: #{error.message}"
      end
    end

    it "follows the same rules when backtrace_locations raises" do
      error = capture { fixtures.first_method }
      expected = identities(error)[:v2]
      allow(error).to receive(:backtrace_locations).and_raise(RuntimeError, "unexpected")

      expect(identities(error)[:v2]).to eq(expected)
    end
  end

  # Grouping itself, through each capture path: spec/integration/symlink_grouping_spec.rb
  describe "a text frame's real path (hardening-1-0-rc2/REQ-143)" do
    around do |example|
      Dir.mktmpdir("red-v2-") do |tmp|
        @root = File.realpath(tmp)
        example.run
      end
    end

    before do
      allow(Rails).to receive(:root).and_return(Pathname.new(@root))
      described_class.send(:real_paths).clear
      described_class.send(:root_prefixes) # its own realpath call, before any count
    end

    def text(*lines) = ArgumentError.new("boom").tap { _1.set_backtrace(lines) }
    def frame(*lines) = described_class.send(:app_frame_v2, text(*lines))

    def link(target, name)
      FileUtils.mkdir_p([ File.join(@root, File.dirname(target)), File.join(@root, File.dirname(name)) ])
      FileUtils.touch(File.join(@root, target))
      File.symlink(File.join(@root, target), File.join(@root, name))
    end

    it "is looked up once, whether or not the path exists" do
      link("shared/a.rb", "packs/a.rb")
      allow(File).to receive(:realpath).and_call_original

      3.times do
        expect(frame("#{@root}/packs/a.rb:1:in 'x'")).to eq("shared/a.rb#x")
        expect(frame("#{@root}/gone/b.rb:1:in 'x'")).to eq("gone/b.rb#x")
        described_class.send(:first_kept_frame, text("#{@root}/packs/a.rb:1:in 'x'"))
      end

      expect(File).to have_received(:realpath).twice
    end

    it "is found for a path relative to Rails.root, wherever the process has moved to" do
      link("shared/a.rb", "packs/a.rb")

      Dir.chdir("/") { expect(frame("packs/a.rb:1:in 'x'")).to eq("shared/a.rb#x") }
    end

    it "decides whether the frame is a gem's, as a live frame's does" do
      link("vendor/bundle/gems/foo-1/foo.rb", "packs/foo.rb")

      expect(frame("#{@root}/packs/foo.rb:1:in 'x'", "#{@root}/app/a.rb:2:in 'y'")).to eq("app/a.rb#y")
    end

    # ActionView evaluates a template under the path it was found by, so a live
    # frame has that path and no real one.
    it "is not used for a compiled template, whose live frame has none" do
      views = File.join(@root, "packs/views")
      FileUtils.mkdir_p([ File.join(@root, "shared/views/orders"), File.dirname(views) ])
      File.write(File.join(@root, "shared/views/orders/show.html.erb"), "<%= nil.name %>")
      File.symlink(File.join(@root, "shared/views"), views)
      error = capture { ActionView::Base.with_empty_template_cache.with_view_paths([ views ], {}).render(template: "orders/show") }

      expect(described_class.send(:app_frame_v2, error)).to eq("packs/views/orders/show.html.erb")
      expect(frame(*error.backtrace)).to eq("packs/views/orders/show.html.erb")
    end

    [ Errno::EACCES, Errno::ELOOP, ArgumentError, RuntimeError ].each do |failure|
      it "falls back to the path as written when realpath raises #{failure}" do
        link("shared/a.rb", "packs/a.rb")
        allow(File).to receive(:realpath).and_raise(failure)

        expect(frame("#{@root}/packs/a.rb:1:in 'x'")).to eq("packs/a.rb#x")
        expect(File).to have_received(:realpath).once
      end
    end

    it "leaves an absurdly long path, or one with a NUL, as it is" do
      long = "/#{"x" * 5_000}.rb"

      expect(frame("#{long}:1:in 'x'")).to eq("#{long}#x")
      expect(frame("/a\0b.rb:1:in 'x'")).to eq("/ab.rb#x")
      expect(described_class.send(:real_paths).keys).not_to include(long)
    end

    it "keeps a bounded number of paths, dropping the oldest, from many threads at once" do
      limit = 50
      stub_const("#{described_class}::REAL_PATHS_LIMIT", limit)

      errors = 8.times.map { |t|
        Thread.new do
          100.times { |i| described_class.v2_identity(text("/nowhere/#{t}/#{i}.rb:1:in 'x'")) }
          nil
        rescue => e
          e
        end
      }.map(&:value)

      expect(errors.compact).to be_empty
      expect(described_class.send(:real_paths).size).to eq(limit)
      frame("/nowhere/newest.rb:1:in 'x'")
      expect(described_class.send(:real_paths).size).to eq(limit)
      expect(described_class.send(:real_paths).keys.last).to eq("/nowhere/newest.rb")
    end
  end

  describe "an app under a folder named gems/ (hardening-1-0-rc2/REQ-82)" do
    around do |example|
      Dir.mktmpdir("red-v2-") do |tmp|
        @root = File.join(File.realpath(tmp), "gems", "shop")
        example.run
      end
    end

    # An app file that calls a gem installed under the app's vendor/bundle,
    # or in a gems/ directory of its own.
    def raise_through_vendored_gem(gems_dir = "vendor/bundle/ruby/3.4.0/gems")
      gem_file = File.join(@root, gems_dir, "foo-1.0.0/lib/foo.rb")
      app_file = File.join(@root, "app/services/gems_widget.rb")
      FileUtils.mkdir_p([ File.dirname(gem_file), File.dirname(app_file) ])
      File.write(gem_file, <<~RUBY)
        module ErrorHashGeneratorV2GemsFoo
          def self.fetch!(key)
            raise KeyError, "key not found: \#{key}"
          end
        end
      RUBY
      File.write(app_file, <<~RUBY)
        module ErrorHashGeneratorV2GemsWidget
          def self.explode
            ErrorHashGeneratorV2GemsFoo.fetch!(:id)
          end
        end
      RUBY
      silence_warnings { [ gem_file, app_file ].each { load _1 } }
      capture { ErrorHashGeneratorV2GemsWidget.explode }
    end

    it "gives the v2 identity and the storm gate's key the app's frame, not the vendored gem's" do
      error = raise_through_vendored_gem
      allow(Rails).to receive(:root).and_return(Pathname.new(@root))

      expect(described_class.send(:app_frame_v2, error)).to eq("app/services/gems_widget.rb#explode")
      expect(described_class.send(:app_frame_v2, strings_only(error))).to eq("app/services/gems_widget.rb#explode")
      expect(described_class.send(:first_kept_frame, error)).to eq("#{@root}/app/services/gems_widget.rb:3")
    end

    it "calls a gem in the root's own gems/ directory a gem's, and the app's frame the app's" do
      error = raise_through_vendored_gem("gems")
      allow(Rails).to receive(:root).and_return(Pathname.new(@root))

      expect(described_class.send(:app_frame_v2, error)).to eq("app/services/gems_widget.rb#explode")
    end

    it "still calls a frame under a gems/ folder outside Rails.root a gem's, as before" do
      error = raise_through_vendored_gem
      allow(Rails).to receive(:root).and_return(Pathname.new(File.dirname(@root, 2)).join("elsewhere"))

      expect(described_class.send(:app_frame_v2, error)).not_to include("gems_widget")
      expect(described_class.send(:first_kept_frame, error)).not_to include("gems/shop")
    end
  end

  describe "an error raised in a template (hardening-1-0-rc2/REQ-85)" do
    around do |example|
      Dir.mktmpdir("red-v2-") do |tmp|
        @root = File.realpath(tmp)
        @views = File.join(@root, "app/views")
        FileUtils.mkdir_p(File.join(@views, "orders"))
        File.write(File.join(@views, "orders/show.html.erb"), "<p>Order</p>\n<%= @order.name %>\n")
        example.run
      end
    end

    before { allow(Rails).to receive(:root).and_return(Pathname.new(@root)) }

    # The template compiled afresh each time, as in another process: a view
    # class with an empty template cache.
    def render_error
      ActionView::Base.with_empty_template_cache.with_view_paths([ @views ], { order: nil }).render(template: "orders/show")
      raise "expected the template to raise"
    rescue ActionView::Template::Error => e
      e
    end

    def template_label(error)
      error.backtrace_locations.find { _1.path.end_with?(".erb") }.base_label
    end

    it "gives one v2 identity however many times the template is compiled" do
      first = render_error
      second = render_error
      expect(template_label(second)).not_to eq(template_label(first)) # ActionView's method names differ

      expect(identities(second)[:v2]).to eq(identities(first)[:v2])

      # The same backtraces as strings (a Template::Error can't be rebuilt from its message)
      from_strings = [ first, second ].map { |error| RuntimeError.new("boom").tap { _1.set_backtrace(error.backtrace) } }
      expect(identities(from_strings[1])[:v2]).to eq(identities(from_strings[0])[:v2])
    end

    it "names the template's file as the frame, without its compiled method" do
      expect(described_class.send(:app_frame_v2, render_error)).to eq("app/views/orders/show.html.erb")
    end

    it "keeps the method of a .rb file's frame whose name looks like a compiled template's" do
      file = File.join(@root, "app/services/report_v_2.rb")
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, <<~RUBY)
        module ErrorHashGeneratorV2Report
          def self._report_v_2_10(value) = Integer(value)
        end
      RUBY
      silence_warnings { load file }
      error = capture { ErrorHashGeneratorV2Report._report_v_2_10("x") }

      expect(described_class.send(:app_frame_v2, error)).to eq("app/services/report_v_2.rb#_report_v_2_10")
    end
  end

  describe "custom_fingerprint (hardening-1-0-rc2/REQ-7)" do
    after { RailsErrorDashboard.reset_configuration! }

    it "returns rc.1's value as the custom identity, and no v2 or v1" do
      RailsErrorDashboard.configure do |config|
        config.custom_fingerprint = ->(exception, _context) { "custom:#{exception.class.name}" }
      end
      error = capture { fixtures.first_method }

      result = identities(error)

      expect(result[:custom]).to eq(described_class.call(error))
      expect(result[:custom]).to eq(Digest::SHA256.hexdigest("custom:ArgumentError")[0..15])
      expect(result[:v2]).to be_nil
      expect(result[:v1]).to be_nil
    end
  end
end
