# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Service: Parse and categorize backtrace frames
    # Filters out framework noise to show only relevant application code
    class BacktraceParser
      # Match both formats:
      # /path/file.rb:123:in `method'
      # /path/file.rb:123:in 'ClassName#method'
      FRAME_PATTERN = %r{^(.+):(\d+)(?::in [`'](.+)['`])?$}

      # Ruby's own library, wherever a frame was captured: "<internal:",
      # Fedora's /usr/share/ruby/, any install's ruby/ followed by a version
      # (3.4.0, a development build's 3.5.0+1), site_ruby, vendor_ruby, stdlib
      # (JRuby) or bin (Homebrew's opt/ruby/bin/bundle), and a source tree's
      # ruby-3.4.5/lib/.
      RUBY_LIBRARY = %r{(?:\A|/)(?:ruby/(?:\d+\.\d+[^/]*|site_ruby|vendor_ruby|stdlib|bin)|ruby-\d+\.\d+\.\d+/lib)/}
      RUBY_LIBRARY_DIRS = [ "<internal:", "/usr/share/ruby/" ].freeze

      # A gem's own directory, wherever a frame was captured: gems/<name>-<version>/
      # (a version starts with a digit), Bundler's git checkout gems/<name>-<12 hex>/,
      # or a gem home's gems/<ruby version>/. GEM_FILE finds the last one in a
      # path, the one the file is in.
      GEM_DIRECTORY = %r{(?:\A|/)gems/(?:[^/]+-(?:\d[^/]*|\h{12})|\d+\.\d+[^/]*)/}
      GEM_FILE = %r{\A(?:.*/)?gems/(?<directory>[^/]+-(?:\d[^/]*|\h{12})|\d+\.\d+[^/]*)/(?<path>.*)\z}
      GEM_VERSION = /-(?:\h{12}|\d.*)\z/

      # Rails' own gems, labelled Rails' rather than a gem's.
      RAILS_GEMS = %w[rails railties actionpack actionview activerecord activemodel activesupport actioncable
                      activejob actionmailer activestorage actionmailbox actiontext].freeze

      def self.parse(backtrace_string)
        new(backtrace_string).parse
      end

      # Whether a frame's file is Ruby's own, by where it is, not because its
      # path contains "/ruby/" somewhere: an app under ~/code/ruby/shop is the
      # app (hardening-1-0-rc2/REQ-82). Works on a frame from any machine.
      def self.ruby_code?(file_path)
        path = file_path.to_s
        path.start_with?(*RUBY_LIBRARY_DIRS) || path.match?(RUBY_LIBRARY)
      end

      # Whether a frame's file is a gem's, by the shape of a gem's directory,
      # not because its path contains "gems/" somewhere: an app under
      # ~/gems/shop is the app (hardening-1-0-rc2/REQ-82).
      def self.gem_code?(file_path)
        path = file_path.to_s
        path.match?(GEM_DIRECTORY) || path.include?("vendor/bundle/")
      end

      # Convert Thread::Backtrace::Location objects to frame hashes
      # Uses structured data directly — no regex needed.
      # @param locations [Array<Thread::Backtrace::Location>, nil] Backtrace locations
      # @return [Array<Hash>] Parsed frames with same structure as .parse
      def self.from_locations(locations)
        return [] if locations.nil? || locations.empty?

        new(nil).send(:convert_locations, locations)
      rescue => e
        RailsErrorDashboard::Logger.debug("BacktraceParser.from_locations failed: #{e.message}")
        []
      end

      def initialize(backtrace_string)
        @backtrace_string = backtrace_string
      end

      def parse
        return [] if @backtrace_string.blank?

        lines = @backtrace_string.split("\n")
        lines.map.with_index do |line, index|
          parse_frame(line.strip, index)
        end.compact
      end

      private

      def convert_locations(locations)
        locations.map.with_index do |loc, index|
          file_path = loc.absolute_path || loc.path
          line_number = loc.lineno
          method_name = loc.label || "(unknown)"

          {
            index: index,
            file_path: file_path,
            line_number: line_number,
            method_name: method_name,
            category: categorize_frame(file_path),
            full_line: loc.to_s,
            short_path: shorten_path(file_path)
          }
        end
      end

      def parse_frame(line, index)
        match = line.match(FRAME_PATTERN)
        return nil unless match

        file_path = match[1]
        line_number = match[2].to_i
        method_name = match[3] || "(unknown)"

        {
          index: index,
          file_path: file_path,
          line_number: line_number,
          method_name: method_name,
          category: categorize_frame(file_path),
          full_line: line,
          short_path: shorten_path(file_path)
        }
      end

      def categorize_frame(file_path)
        # Application code (highest priority)
        return :app if app_code?(file_path)

        # Rails framework, before the gem check: Rails' gems are gems too, and
        # after it this label never showed (hardening-1-0-rc2/REQ-82)
        return :framework if rails_code?(file_path)

        # Gem code (dependencies)
        return :gem if gem_code?(file_path)

        # Ruby core/stdlib
        :ruby_core
      end

      def app_code?(file_path)
        # A gem's own app/ or lib/ (an engine's models, a gem's lib) is not
        # the host's code: it got the View Source button and a link into the
        # host's repository for a file that is not there.
        return false if gem_code?(file_path) || ruby_code?(file_path)

        # Outside Rails.root, in its release directory: an engine or a script
        # deployed with the app (hardening-1-0-rc2/REQ-147), or an engine
        # elsewhere (hardening-1-0-rc2/REQ-175)
        return true if file_path.start_with?("../")

        # Match /app/ or app/ (shortened paths start without leading /), and
        # the other host directories a Rails.root-relative frame can start with
        return true if file_path.include?("/app/") || file_path.start_with?("app/", "config/", "db/")

        # Match /lib/ or lib/ (the host's lib/, gems and stdlib excluded above)
        return true if file_path.include?("/lib/") || file_path.start_with?("lib/")

        engine_file?(file_path)
      end

      # A file outside Rails.root that is in neither app/ nor lib/, such as an
      # engine's config/routes.rb, is stored with its full path
      # (hardening-1-0-rc2/REQ-175)
      def engine_file?(file_path)
        file_path.start_with?("/") && !BacktraceProcessor.engine_file(file_path).nil?
      end

      def ruby_code?(file_path)
        self.class.ruby_code?(file_path)
      end

      def gem_code?(file_path)
        self.class.gem_code?(file_path)
      end

      # A file in one of Rails' own gems, by its gem directory's name, so
      # rails-html-sanitizer stays a gem
      def rails_code?(file_path)
        gem = GEM_FILE.match(file_path)
        gem ? RAILS_GEMS.include?(gem[:directory].sub(GEM_VERSION, "")) : false
      end

      def shorten_path(file_path)
        # A gem's file: the gem's name without its version, then the path in it.
        # /Users/.../gems/activerecord-8.0.4/lib/... and, as stored,
        # gems/activerecord-8.0.4/lib/... → activerecord/lib/...
        if (gem = GEM_FILE.match(file_path))
          "#{gem[:directory].sub(GEM_VERSION, "")}/#{gem[:path]}"
        # ../../engines/bill/lib/bill.rb stays whole: cut at lib/, it would lose
        # the engine's name and read as the host's lib/bill.rb
        elsif file_path.start_with?("../") && !ruby_code?(file_path)
          file_path
        # /path/to/app/controllers/... → app/controllers/...
        elsif file_path.include?("/app/")
          file_path.split("/app/").last.prepend("app/")
        elsif file_path.include?("/lib/") && !ruby_code?(file_path)
          file_path.split("/lib/").last.prepend("lib/")
        # An engine's config/routes.rb: its name alone would read as the host's
        elsif !ruby_code?(file_path) && engine_file?(file_path)
          file_path
        # Already relative to Rails.root, as BacktraceProcessor stores the app's frames
        # (not /..., C:/... or uri:...)
        elsif !file_path.match?(%r{\A(?:/|\w+:)}) && !ruby_code?(file_path) && !gem_code?(file_path)
          file_path
        else
          # Just show filename for Ruby core
          File.basename(file_path)
        end
      end
    end
  end
end
