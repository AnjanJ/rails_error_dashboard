# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Pure algorithm service for backtrace processing
    # Handles truncation and signature generation with no database access.
    class BacktraceProcessor
      # A directory each deploy makes anew, by its name: one holding a
      # timestamp (12 to 14 digits) or a commit id (7 to 40 hex characters,
      # a digit and a letter among them), as app-1a2b3c4d and 20261230101010.
      RELEASE_NAME = /(?<![0-9A-Za-z])(?:\d{12,14}|(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{7,40})(?![0-9A-Za-z])/

      # What a frame outside Rails.root but in its release directory starts with
      ABOVE_ROOT = %r{\A(?:\.\./)+}

      # Truncate backtrace to a maximum number of lines and shorten gem paths.
      #
      # Gem paths like:
      #   /home/user/.local/share/mise/installs/ruby/4.0.2/lib/ruby/gems/4.0.0/gems/actionpack-8.1.3/lib/...
      # are shortened to:
      #   gems/actionpack-8.1.3/lib/...
      #
      # This saves significant disk space without losing debugging value (issue #115).
      #
      # @param backtrace [Array<String>, nil] The backtrace lines
      # @param max_lines [Integer] Maximum lines to keep
      # @param root [String, nil] "#{Rails.root}/" of the process that raised:
      #   this one's unless the caller knows another (a crash file's, a job's)
      # @return [String, nil] Truncated backtrace as a single string
      def self.truncate(backtrace, max_lines: nil, root: rails_root_prefix)
        return nil if backtrace.nil?

        max_lines ||= RailsErrorDashboard.configuration.max_backtrace_lines

        # Scrubbed per line: a frame label can hold any bytes, and both the sub
        # below and the join (mixed encodings) raise on an invalid one.
        limited_backtrace = backtrace.first(max_lines).map { |line| shorten_gem_path(EncodingSanitizer.scrub(line), root) }
        result = limited_backtrace.join("\n")

        if backtrace.length > max_lines
          truncation_notice = "... (#{backtrace.length - max_lines} more lines truncated)"
          result = result.empty? ? truncation_notice : result + "\n" + truncation_notice
        end

        result
      end

      # Shorten gem/ruby paths to remove user-specific prefixes.
      # Preserves gem name + version for debugging.
      #
      # Examples:
      #   /home/user/.gem/ruby/3.4.0/gems/rack-3.2.6/lib/rack/head.rb:15
      #   → gems/rack-3.2.6/lib/rack/head.rb:15
      #
      #   /home/user/.local/share/mise/installs/ruby/4.0.2/lib/ruby/4.0.0/net/http.rb:1234
      #   → ruby/4.0.0/net/http.rb:1234
      #
      #   /home/user/myapp/app/controllers/users_controller.rb:10
      #   → app/controllers/users_controller.rb:10
      #
      #   /srv/shop/releases/20261230101010/engines/bill/lib/bill.rb:10, the app
      #   being in that release's apps/web
      #   → ../../engines/bill/lib/bill.rb:10
      #
      #   /srv/mono/engines/bill/lib/bill.rb:10, bill being an engine this
      #   process loaded and the app being in /srv/mono/apps/web
      #   → ../../engines/bill/lib/bill.rb:10
      #
      # @param line [String] A single backtrace line
      # @param root [String, nil] "#{Rails.root}/", passed by a caller that
      #   shortens many lines
      # @param releases [Array, nil] [] for the form frames had before
      #   1.0.0-rc.3, with no engine's name and no release directory
      # @return [String] The line with shortened path
      def self.shorten_gem_path(line, root = rails_root_prefix, releases = nil)
        name_engines = releases.nil?
        releases ||= release_directories(root)
        # A frame under Rails.root is the app's but for what is below the root
        # (a gem in vendor/bundle, a Ruby in vendor/): an app in a folder named
        # gems/ or lib/ruby/ keeps its frames, and its own lib/ruby/ is its own
        # (hardening-1-0-rc2/REQ-82). Elsewhere, the markers anywhere, as before.
        # A frame outside the root but in its release directory is judged by
        # what is below that directory (REQ-147).
        in_root = root && line.start_with?(root)
        release = releases.find { |directory, _| line.start_with?(directory) } unless in_root || releases.empty?
        below = in_root ? root.length : release ? release[0].length : 0

        # Strip everything before /gems/ (gem code)
        if line.index("/gems/", below)
          line.sub(%r{^.*/gems/}, "gems/")
        # Strip everything before /lib/ruby/ (Ruby stdlib)
        elsif line.index("/lib/ruby/", below)
          line.sub(%r{^.*/lib/ruby/}, "ruby/")
        # A frame under Rails.root is that path relative to it, whatever the
        # root is called. The /app/ heuristic below cannot tell a root named
        # /app from the app/ directory: /app/lib/foo.rb became app/lib/foo.rb,
        # which the source reader then looked for at /app/app/lib/foo.rb.
        elsif in_root
          line.delete_prefix(root)
        # Relative to Rails.root too, so it holds neither the deploy's directory
        # nor a path the app's own files could have (hardening-1-0-rc2/REQ-147)
        elsif release
          "#{release[1]}#{line[below..]}"
        # Strip everything before /app/ (application code)
        elsif line.include?("/app/")
          shortened = line.sub(%r{^.*/app/}, "app/")
          name_engines ? with_engine(line, shortened, root) : shortened
        # Strip everything before /lib/ for app lib code (but not gem/ruby paths already handled)
        elsif line.include?("/lib/")
          shortened = line.sub(%r{^.*/lib/}, "lib/")
          name_engines ? with_engine(line, shortened, root) : shortened
        else
          line
        end
      end
      # Keep public — used by LogError for cause chain backtrace shortening too.

      # "#{Rails.root}/", or nil outside Rails.
      def self.rails_root_prefix
        return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

        "#{Rails.root}/"
      rescue StandardError
        nil
      end

      # The directories above a root that a deploy replaces: a child of
      # releases/, or one named by a timestamp or a commit (RELEASE_NAME). Each
      # with the "../" that leads to it from the root, the nearest first, and
      # none beyond a child of releases/: an outer name that matches by chance
      # (/home/ab12cd34) must not leave a deploy's own name in a frame. Empty
      # when the root is a child of releases/ itself, or its path is the same
      # on every deploy (hardening-1-0-rc2/REQ-147).
      #
      # @param root [String, nil] "#{Rails.root}/"
      # @return [Array<Array(String, String)>] e.g.
      #   [ [ "/srv/shop/releases/20261230101010/", "../../" ] ]
      def self.release_directories(root)
        return [].freeze if root.nil?

        cached = @release_directories
        return cached[1] if cached && cached[0] == root

        parts = root.chomp("/").split("/")
        directories = []
        (parts.size - 1).downto(1) do |i|
          release = parts[i - 1] == "releases"
          up = "../" * (parts.size - 1 - i)
          directories << [ "#{parts[0..i].join("/")}/", up ].freeze if !up.empty? && (release || RELEASE_NAME.match?(parts[i]))
          break if release
        end
        @release_directories = [ root.dup.freeze, directories.freeze ].freeze
        directories
      rescue StandardError
        [].freeze
      end

      # A directory with "*" for what a deploy names anew in it: a child of
      # releases/, a timestamp or a commit id. The same for every release of
      # one app: /srv/shop/releases/*/apps/web, /srv/app-*/apps/web.
      def self.without_release_names(directory)
        parts = directory.split("/")
        parts.each_index.map { |i| i.positive? && parts[i - 1] == "releases" ? "*" : parts[i].sub(RELEASE_NAME, "*") }.join("/")
      rescue StandardError
        directory
      end

      # A path in one of those directories, as the root sees it ("../../..."),
      # or nil when it is in none.
      def self.relative_to_release(path, releases)
        directory, up = releases.find { |candidate, _| path.start_with?(candidate) }
        directory && "#{up}#{path[directory.length..]}"
      end

      # The file a stored "../../..." frame names under this root's release
      # directory, or nil when the root has none that many levels up.
      def self.release_file(path, root = rails_root_prefix)
        up = path[ABOVE_ROOT]
        directory, = release_directories(root).find { |_, candidate| candidate == up } if up
        directory && "#{directory}#{path[up.length..]}"
      end

      # How many directories engine_prefix remembers
      ENGINE_PREFIXES_LIMIT = 2_000

      @engine_prefixes = {}
      @engine_prefixes_lock = Mutex.new

      # A frame outside Rails.root and its release directory, shortened from its
      # last app/ or lib/ on, with its engine's directory put back when it is in
      # code this process loaded from there (engine_directories): it read as the
      # host's own app/models/x.rb (hardening-1-0-rc2/REQ-175).
      #
      # What is put back is what CrashCapture hashes such a frame by, so that a
      # crash's hash is the same whether its engine is known here or not. That is
      # why "/app/engines/bill/lib/x.rb", whose shortened form starts at the
      # first directory, stays whole.
      def self.with_engine(line, shortened, root)
        return shortened unless root && line.start_with?("/")

        prefix = engine_prefix(File.dirname(line[/\A.+?(?=:\d+|\z)/]), line.delete_suffix("/#{shortened}"), root)
        prefix ? "#{prefix}#{shortened}" : shortened
      rescue StandardError
        shortened
      end

      # What goes before the shortened form of a file in `directory`, which was
      # cut after `cut`: "../../engines/bill/", or nil for a file that isn't in
      # an engine's directory. Remembered: a real path is a filesystem call. It
      # is made only for a path in one of those directories, so what a client
      # reports doesn't reach the filesystem.
      def self.engine_prefix(directory, cut, root)
        engines = engine_directories
        return nil if engines.empty?

        key = "#{root}\0#{directory}"
        known = @engine_prefixes_lock.synchronize { @engine_prefixes[key] }
        return known || nil unless known.nil?

        path = relative_directory(directory, root)
        prefix =
          if engines.any? { |_, name| in_directory?(path, name) }
            cut.empty? ? "/" : real_engine_prefix(cut, root)
          end
        @engine_prefixes_lock.synchronize do
          next unless @engine_directories&.last.equal?(engines) # not while the app boots

          @engine_prefixes.shift while @engine_prefixes.size >= ENGINE_PREFIXES_LIMIT
          @engine_prefixes[key] = prefix || false
        end
        prefix
      end

      # nil when it is the host's own directory by another name ("current/"), or
      # may be: a root set to a symlink says nothing about where its files are.
      def self.real_engine_prefix(cut, root)
        root = root.chomp("/")
        return nil unless real_path(root) == root

        relative = relative_directory(real_path(cut), root)
        "#{relative}/" unless relative == "." || "#{relative}/".start_with?("app/", "lib/")
      end

      # Where the code this process loaded from outside Rails.root is: engines,
      # gems with a path: in the Gemfile and autoloaded directories, not
      # installed gems or Ruby's own. Each with the name Rails.root has for it,
      # which is the same in every release of the app.
      #
      # @return [Array<Array(String, String)>] e.g.
      #   [ [ "/srv/mono/engines/bill", "../../engines/bill" ] ]
      def self.engine_directories
        root = rails_root_prefix
        return [].freeze if root.nil?

        cached = @engine_directories
        return cached[1] if cached && cached[0] == root

        found = loaded_directories.flat_map { |directory| [ real_path(directory), directory ] }.uniq
          .reject { |directory| "#{directory}/".start_with?(root) || installed?(directory) }
          .map { |directory| [ directory, relative_directory(directory, root) ].freeze }.freeze
        # While the app boots, more are still to be loaded
        if Rails.application&.initialized?
          @engine_prefixes_lock.synchronize do
            @engine_prefixes = {}
            @engine_directories = [ root, found ].freeze
          end
        end
        found
      rescue StandardError
        [].freeze
      end

      def self.loaded_directories
        application = Rails.application
        engines = application ? application.railties.grep(Rails::Engine).map(&:root) : []
        autoloaded = Rails.respond_to?(:autoloaders) ? Rails.autoloaders.flat_map(&:dirs) : []
        [ *Gem.loaded_specs.each_value.map(&:full_gem_path), *engines, *autoloaded ]
          .map { |directory| directory.to_s.chomp("/") }.uniq
          .select { |directory| directory.start_with?("/") && !installed?(directory) }
      end

      def self.installed?(directory)
        BacktraceParser.gem_code?("#{directory}/") || BacktraceParser.ruby_code?("#{directory}/")
      end

      # The file a stored frame of an engine names, and the engine's directory:
      # "../../engines/bill/lib/x.rb", or the full path a frame outside
      # Rails.root has when nothing could be cut. nil when it is in no directory
      # this process loaded code from (hardening-1-0-rc2/REQ-175).
      #
      # @return [Array(String, String), nil]
      def self.engine_file(path, root = rails_root_prefix)
        return nil unless root && path.start_with?("/", "../")

        full = File.expand_path(path, root)
        return nil if full.start_with?(root)

        name = without_release_names(full)
        directory, = engine_directories.find { |candidate, _| name.start_with?("#{without_release_names(candidate)}/") }
        directory && [ File.join(directory, *full.split("/").drop(directory.count("/") + 1)), directory ]
      rescue StandardError
        nil
      end

      # A directory as the root sees it, with "*" for a release's name in either
      def self.relative_directory(directory, root)
        from, to = [ root.chomp("/"), directory ].map { |path| Pathname.new(without_release_names(path)) }
        to.relative_path_from(from).to_s
      end

      # Whether a relative path is in the directory of that name: "../../x" is
      # in "../..", and "../../../x" is not.
      def self.in_directory?(path, name)
        path == name || (path.start_with?("#{name}/") && !path[(name.length + 1)..].start_with?(".."))
      end

      # The path itself when it is gone, as an old release's is
      def self.real_path(path)
        File.realpath(path)
      rescue SystemCallError
        path
      end
      private_class_method :with_engine, :engine_prefix, :real_engine_prefix, :loaded_directories, :installed?, :relative_directory,
                           :in_directory?, :real_path

      # Calculate a signature hash from backtrace for fuzzy similarity matching
      # Extracts file paths and method names, ignoring line numbers,
      # then produces an order-independent SHA256 digest.
      # @param backtrace [String, Array<String>, nil] The backtrace
      # @param locations [Array<Thread::Backtrace::Location>, nil] Optional structured locations
      # @return [String, nil] 16-character hex signature
      def self.calculate_signature(backtrace, locations: nil)
        # Try structured locations first (more reliable, no regex)
        if locations && !locations.empty?
          return signature_from_locations(locations)
        end

        return nil if backtrace.blank?

        lines = backtrace.is_a?(String) ? backtrace.split("\n") : backtrace
        frames = lines.first(20).map { |line| frame_key(line) }.compact.uniq

        return nil if frames.empty?

        file_paths = frames.map { |frame| frame.split(":").first }.sort
        Digest::SHA256.hexdigest(file_paths.join("|"))[0..15]
      end

      # "file.rb:method" for one backtrace line, the unit similar-error matching
      # compares. It accepts Ruby 3.3's in `save' and Ruby 3.4's in 'User#save',
      # and drops 3.4's class qualifier ("block in User#save" -> "block in
      # save"), so a frame matches whichever Ruby recorded it.
      #
      # @param line [String]
      # @return [String, nil]
      def self.frame_key(line)
        if line =~ %r{([^/]+\.rb):.*?in [`'](.+)'$}
          "#{Regexp.last_match(1)}:#{Regexp.last_match(2).gsub(/\b[A-Z][\w:]*[#.]/, "")}"
        elsif line =~ %r{([^/]+\.rb)}
          Regexp.last_match(1)
        end
      end

      # Calculate signature directly from Location objects
      # @param locations [Array<Thread::Backtrace::Location>] Backtrace locations
      # @return [String, nil] 16-character hex signature
      def self.signature_from_locations(locations)
        frames = locations.first(20).map do |loc|
          path = loc.absolute_path || loc.path
          next nil unless path&.end_with?(".rb")
          file_name = File.basename(path)
          method_name = loc.label
          method_name ? "#{file_name}:#{method_name}" : file_name
        end.compact.uniq

        return nil if frames.empty?

        file_paths = frames.map { |frame| frame.split(":").first }.sort
        Digest::SHA256.hexdigest(file_paths.join("|"))[0..15]
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "signature_from_locations failed: #{e.message}"
        )
        nil
      end
      private_class_method :signature_from_locations
    end
  end
end
