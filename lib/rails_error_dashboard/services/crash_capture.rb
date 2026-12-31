# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "pathname"
require "securerandom"
require "tmpdir"
require "timeout"

module RailsErrorDashboard
  module Services
    # Last-resort crash capture via Ruby's `at_exit` hook.
    #
    # When the Rails process dies from an unhandled exception, the error never
    # reaches the error subscriber or middleware. This service registers an
    # `at_exit` hook that captures `$!` (the fatal exception) and writes it to
    # disk as JSON. On the next boot, `import!` reads crash files and creates
    # ErrorLog records with severity "fatal".
    #
    # BOOT CRASHES: the hook is registered from an engine initializer that
    # runs right after the host's config/initializers (so the configuration
    # is known) and before Rails' :eager_load! finisher. That ordering is the
    # whole point: a Zeitwerk::NameError from eager loading, a SyntaxError in
    # a model, an initializer that raised -- these kill the process before
    # config.after_initialize ever runs, so a hook registered there (as this
    # one was until 0.15) never saw them. A crash captured while
    # Rails.application.initialized? is still false is marked phase "boot",
    # imported with platform "boot_crash", and listed on the Boot Errors page.
    #
    # Safety contract:
    # - Default OFF (opt-in via config.enable_crash_capture)
    # - Writes to a file, NOT the database (connection pool may be closed), under
    #   a name of its own and whole before it has that name
    # - Timeout: 1 second max for file write, then give up
    # - Skips clean exits (SystemExit.success?, SignalException)
    # - Every operation wrapped in rescue (crash capture must never itself crash)
    # - Zero runtime overhead — hook only fires during process shutdown
    class CrashCapture
      FILE_PREFIX = "red_crash_"

      # A crash file's name from before 1.0.0-rc.3, red_crash_<pid>.json: one
      # part after the prefix, which says nothing about the app. Today's names
      # have three (crash_file_path).
      OLD_FILE_NAME = /\A#{FILE_PREFIX}[^_]*\.json\z/

      # A release directory, which each deploy replaces: Rails.root is
      # /srv/shop/releases/20261230 under Capistrano and its like.
      RELEASE_DIR = %r{/releases/[^/]+\z}

      BOOT_PHASE = "boot"
      RUNTIME_PHASE = "runtime"
      BOOT_PLATFORM = "boot_crash"
      RUNTIME_PLATFORM = "crash_capture"
      PLATFORMS = [ BOOT_PLATFORM, RUNTIME_PLATFORM ].freeze

      # How old a crash file the database refuses may get before it is set
      # aside: 7 days (hardening-1-0-rc2/REQ-137).
      KEEP_SECONDS = 7 * 24 * 60 * 60

      # The errors that say there is no connection, or no answer on it, so the
      # next file would fail as this one did, after as long a wait. The last
      # three are kinds of StatementInvalid, which is also what a refused row
      # raises: a connection lost during a statement, a server that stopped
      # answering one, and a database that isn't there
      # (hardening-1-0-rc2/REQ-137, REQ-161).
      NO_CONNECTION_ERRORS = [
        ActiveRecord::ConnectionNotEstablished,
        ActiveRecord::ConnectionFailed,
        ActiveRecord::AdapterTimeout,
        ActiveRecord::NoDatabaseError
      ].freeze

      # "expected file /app/app/models/foo.rb to define constant Foo, but didn't"
      ZEITWERK_MESSAGE = /expected file (?<file>.+?) to define constant (?<constant>\S+), but didn't/

      class << self
        # Enable crash capture. Registers the `at_exit` hook and records boot time.
        # @return [true]
        def enable!
          return true if enabled?

          @boot_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @enabled = true

          at_exit { capture!($!) }

          true
        end

        # Disable crash capture. The `at_exit` hook remains registered but will
        # no-op because `@enabled` is false.
        def disable!
          @enabled = false
        end

        # @return [Boolean] whether crash capture is enabled
        def enabled?
          @enabled == true
        end

        # Capture a fatal exception to disk. Called from the `at_exit` hook.
        # @param exception [Exception, nil] the fatal exception ($!)
        def capture!(exception)
          return unless @enabled
          return unless exception
          return if exception.is_a?(SystemExit) && exception.success?
          return if exception.is_a?(SignalException)

          crash_data = build_crash_data(exception)
          path = crash_file_path

          Timeout.timeout(1) { write_whole(path, JSON.generate(crash_data)) }
        rescue => e
          # Crash capture must NEVER itself crash the exit.
          # Best-effort stderr warning (may not be visible).
          $stderr.puts "[RailsErrorDashboard] CrashCapture.capture! failed: #{e.class} - #{e.message}" rescue nil
        end

        # Import crash files from disk into the database. Called during boot
        # (config.after_initialize) BEFORE enable! so old crashes are processed first.
        #
        # The crash may be the database's going down, which this boot can meet
        # too, so a file the database can't take now stays for the next boot,
        # for KEEP_SECONDS. A connection that can't be had, or is lost, ends the
        # import: each file would wait for one again, and the boot with it
        # (hardening-1-0-rc2/REQ-137, REQ-161).
        def import!
          dir = crash_capture_dir
          return unless Dir.exist?(dir)

          # The application is the same for every file, so it is looked up
          # once, by the first file that gets as far as needing it
          # (hardening-1-0-rc2/REQ-98). If the lookup fails and the import goes
          # on, the next file asks again.
          application = nil
          crash_files(dir).each do |file|
            import_crash_file(file) { application ||= Commands::FindOrCreateApplication.call }
          rescue *NO_CONNECTION_ERRORS # reported where it was raised
            break
          end
        rescue => e
          CaptureFailureLog.report("Services::CrashCapture.import!", e) do
            "CrashCapture.import! failed: #{e.class} - #{e.message}"
          end
        end

        # Reset internal state (for testing)
        def reset!
          @enabled = false
          @boot_time = nil
        end

        private

        def build_crash_data(exception)
          data = {
            exception_class: exception.class.name,
            # With the marker CaptureLimits adds everywhere else: the import
            # can't count characters this process never wrote.
            message: Services::CaptureLimits.message(exception.message.to_s),
            backtrace: exception.backtrace&.first(50),
            timestamp: Time.now.utc.iso8601,
            pid: Process.pid,
            ruby_version: RUBY_VERSION,
            thread_count: Thread.list.count
          }

          # Rails version (may not be available during crash)
          data[:rails_version] = Rails.version if defined?(Rails) && Rails.respond_to?(:version)

          # The import shortens the backtrace against the crashing app's root,
          # as every other capture stores its frames, so a deploy to a new
          # release directory keeps the crash in its group (hardening-1-0-rc2,
          # REQ-86). Left out when Rails.root can't be read: such a file is
          # imported as a file from before this was recorded.
          root = rails_root_prefix
          data[:root] = root if root

          # The environment that raised it, as every other capture names its own.
          # The process that imports the file can be another environment's
          # (hardening-1-0-rc2/REQ-176).
          data[:environment] = RailsErrorDashboard.configuration.current_environment

          # Boot or runtime: a process that died before initialize! finished
          # never served a request, which is a different kind of outage.
          data[:phase] = boot_phase? ? BOOT_PHASE : RUNTIME_PHASE
          data[:boot] = boot_detail(exception) if data[:phase] == BOOT_PHASE

          # Uptime
          if @boot_time
            data[:uptime_seconds] = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @boot_time).round(1)
          end

          # GC stats (safe, read-only, <1ms)
          data[:gc] = GC.stat rescue nil

          # Cause chain (up to 5 causes)
          data[:cause_chain] = extract_cause_chain(exception)

          data
        end

        # True while Rails is still running its initializers (eager loading
        # included). Rails.application.initialized? flips only after the last
        # finisher has run. Outside Rails (a plain Ruby script) there is no
        # boot phase to speak of.
        def boot_phase?
          defined?(Rails) && Rails.respond_to?(:application) && Rails.application &&
            !Rails.application.initialized?
        rescue
          false
        end

        # What a boot crash names, for the Boot Errors page: the file and the
        # constant for a Zeitwerk::NameError, else the first backtrace frame
        # under Rails.root (a SyntaxError or an initializer that raised).
        # Paths are made relative to Rails.root so the page reads
        # "app/models/foo.rb", not a deploy directory.
        def boot_detail(exception)
          detail = {}
          root = rails_root_prefix

          if exception.class.name == "Zeitwerk::NameError" && (m = ZEITWERK_MESSAGE.match(exception.message.to_s))
            detail[:file] = relative_path(m[:file], root)
            detail[:constant] = m[:constant]
          elsif (frame = Array(exception.backtrace).find { |f| root && f.to_s.start_with?(root) })
            detail[:file] = relative_path(frame.to_s.split(":in ").first, root)
          end

          detail
        rescue
          {}
        end

        def rails_root_prefix
          return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

          "#{Rails.root}/"
        rescue
          nil
        end

        def relative_path(path, root)
          path = path.to_s
          return path if root.nil?
          return path.delete_prefix(root) if path.start_with?(root)

          # An engine beside the app in the same release (REQ-147)
          Services::BacktraceProcessor.relative_to_release(path, Services::BacktraceProcessor.release_directories(root)) || path
        end

        def extract_cause_chain(exception)
          causes = []
          current = exception.cause
          5.times do
            break unless current
            causes << {
              exception_class: current.class.name,
              message: current.message.to_s[0, 2_000]
            }
            current = current.cause
          end
          causes
        end

        # A name no other crash has. The pid alone is not one: in a container
        # the process is pid 1 on every start. The time puts an app's files in
        # the order they were written (hardening-1-0-rc2/REQ-148).
        def crash_file_path
          time = Time.now.utc.strftime("%Y%m%dT%H%M%S%L")
          File.join(crash_capture_dir, "#{app_file_prefix}#{time}_#{Process.pid}-#{SecureRandom.hex(4)}.json")
        end

        # What the names of this app's crash files begin with. Every app on the
        # machine shares Dir.tmpdir, so the name says whose the file is: the
        # name errors are filed under, for a person to read, and a digest of it
        # and the environment, which tells "Shop" from "shop!"
        # (hardening-1-0-rc2/REQ-148). Rails.root is not part of it: a deploy
        # changes that.
        def app_file_prefix
          name = RailsErrorDashboard.resolved_application_name.to_s.scrub
          readable = name.gsub(/[^A-Za-z0-9]+/, "-")[0, 40]
          "#{FILE_PREFIX}#{readable}-#{Digest::SHA256.hexdigest("#{name}\0#{Rails.env}")[0, 12]}_"
        end

        # Written under another name, which no import lists, then renamed: the
        # file is whole from the moment a reader can find it, and a write cut
        # short leaves none (hardening-1-0-rc2/REQ-148). Only its owner can read
        # it, from its creation: a crash's message and frames are the app's, and
        # Dir.tmpdir is every user's (hardening-1-0-rc2/REQ-162).
        def write_whole(path, text)
          FileUtils.mkdir_p(File.dirname(path))
          unfinished = "#{path}.tmp"
          File.write(unfinished, text, mode: File::WRONLY | File::CREAT | File::EXCL, perm: 0o600)
          File.rename(unfinished, path)
        ensure
          File.delete(unfinished) if unfinished && File.exist?(unfinished)
        end

        # This app's crash files, and those an earlier version left. Their
        # names don't say whose they are: in crash_capture_path they are this
        # app's, as they were then; in Dir.tmpdir only one that names this
        # app's directory is.
        def crash_files(dir)
          own = app_file_prefix
          # base: takes the directory as it is; in the pattern, a [ in its name
          # would be read as one (hardening-1-0-rc2/REQ-148).
          names = Dir.glob("#{FILE_PREFIX}*.json", base: dir).select do |name|
            next true if name.start_with?(own)

            name.match?(OLD_FILE_NAME) &&
              (RailsErrorDashboard.configuration.crash_capture_path || names_this_directory?(File.join(dir, name)))
          end
          names.map { |name| File.join(dir, name) }
        end

        # Read before anything is done to the file: it may be another app's.
        def names_this_directory?(file)
          data = JSON.parse(File.read(file))
          data["root"].is_a?(String) && app_dir(data["root"]) == app_dir(rails_root_prefix)
        rescue
          false
        end

        # Whether another app of the same name and environment wrote it: "Api"
        # and "Web" are module names more than one app has. Its directory is
        # then another one that is still there. A directory that is gone was
        # this app's, before a deploy (hardening-1-0-rc2/REQ-148).
        def another_apps?(data)
          root = data["root"]
          root.is_a?(String) && app_dir(root) != app_dir(rails_root_prefix) && Dir.exist?(root)
        end

        # The directory an app stays in from one deploy to the next, with "*"
        # for a release's name above it or in its own (hardening-1-0-rc2/REQ-147).
        def app_dir(root)
          Services::BacktraceProcessor.without_release_names(root.to_s.chomp("/").sub(RELEASE_DIR, ""))
        end

        def crash_capture_dir
          RailsErrorDashboard.configuration.crash_capture_path || Dir.tmpdir
        end

        # One crash file, stored and deleted. The block gives the application.
        # Raises only NO_CONNECTION_ERRORS.
        def import_crash_file(file, &application)
          File.open(file) do |io|
            next unless claimed?(io, file)

            begin
              text = io.read
              data = JSON.parse(text)
              next if another_apps?(data)

              entry = ledger_entry(file, text)
              store_crash(data, entry, &application)
              delete_stored(file, entry)
            rescue => e
              keep_or_set_aside(file, e)
              raise if NO_CONNECTION_ERRORS.any? { |klass| e.is_a?(klass) }
            end
          end
        rescue Errno::ENOENT
          nil # another process imported it after this one listed it
        rescue SystemCallError => e
          # It can't be opened. Another user's is left to a process of that
          # user, which can: set aside, none would import it
          # (hardening-1-0-rc2/REQ-162).
          keep_or_set_aside(file, e) unless e.is_a?(Errno::EACCES) && !File.owned?(file)
        end

        # What the ledger of storm batches knows the file by, or nil before the
        # host has migrated. The row is written with the crash and deleted with
        # the file, so it is there only while the file is still to be deleted:
        # another user's in a temp directory, one in a read-only directory, or
        # one whose import died in between. Each boot counted such a crash again
        # (hardening-1-0-rc2/REQ-168).
        def ledger_entry(file, text)
          StormFlushBatch.digest_for_crash_file(File.basename(file), text) if StormFlushBatch.table_exists?
        end

        # Runs the block, which writes the crash, unless an earlier import did.
        # Again, once, when the database ended it as deadlocked or the unique
        # index refused it: FindOrIncrementError does that by itself only
        # outside a transaction, and another process may have stored this file.
        def store_once(entry)
          return yield unless entry

          retried = false
          begin
            return if StormFlushBatch.exists?(digest: entry)

            ErrorLog.write_transaction(requires_new: true) do
              StormFlushBatch.create!(digest: entry, applied_at: Time.current)
              yield
            end
          rescue ActiveRecord::Deadlocked, ActiveRecord::RecordNotUnique
            raise if retried

            retried = true
            retry
          end
        end

        # The crash is stored, so whatever fails here is not the file's failure,
        # and it is not set aside. A connection error still ends the import.
        def delete_stored(file, entry)
          begin
            File.delete(file)
          rescue Errno::ENOENT
            nil # another process deleted it
          end
          return unless entry

          StormFlushBatch.write_transaction(single_statement: true) { StormFlushBatch.where(digest: entry).delete_all }
        rescue SystemCallError => e
          CaptureFailureLog.report("Services::CrashCapture.import! (crash file stored, but it can't be deleted)", e) do
            "Crash file #{file} is stored, but it can't be deleted: #{e.class} - #{e.message}"
          end
        end

        # Whether this process has the file to itself. A web server and a job
        # worker boot together and list the same files; the lock lets one of
        # them count the crash. The kernel drops it with the process, so an
        # import that dies leaves the file to the next one. A file opened
        # before the other process deleted it is no longer the one at its path.
        # On a file system without locks the import goes on without one.
        def claimed?(io, file)
          locked =
            begin
              io.flock(File::LOCK_EX | File::LOCK_NB)
            rescue SystemCallError, NotImplementedError
              true
            end
          locked && File.identical?(io, file)
        end

        # After a failed import: a file the database refused in a way that may
        # pass stays where it is, for the next boot. Any other, and one the
        # database has refused for KEEP_SECONDS, is renamed to .failed, which
        # stops the import from trying it at every boot and keeps its data.
        def keep_or_set_aside(file, error)
          keep = Commands::LogError::RETRYABLE_STORE_ERRORS.any? { |klass| error.is_a?(klass) } &&
                 Time.now - File.mtime(file) < KEEP_SECONDS
          outcome = keep ? "kept for the next boot" : "set aside as .failed"
          CaptureFailureLog.report("Services::CrashCapture.import! (crash file #{outcome})", error) do
            "Crash file #{file} #{outcome}: #{error.class} - #{error.message}"
          end
          File.rename(file, set_aside_path(file)) unless keep
        rescue SystemCallError
          nil
        end

        # The file's name with .failed added. An old file's name may have been
        # set aside before (red_crash_1.json, at each start of a container), so
        # the later one gets a name of its own, which is still a crash file's
        # once .failed is taken off (hardening-1-0-rc2/REQ-148).
        def set_aside_path(file)
          path = "#{file}.failed"
          return path unless File.exist?(path)

          "#{file.delete_suffix(".json")}-#{SecureRandom.hex(4)}.json.failed"
        end

        # Stores what a crash file holds, once. The block gives the application,
        # before the transaction: a new one must outlive a crash that is refused.
        def store_crash(data, entry)
          # Build attributes for ErrorLog. A file written before it recorded
          # the root (REQ-86) is imported as written.
          backtrace = data["backtrace"]
          root = data["root"]
          hashed_backtrace = hashed_before_rc3 = nil
          backtrace_text =
            if backtrace.is_a?(Array) && root.is_a?(String) && root.end_with?("/")
              lines = backtrace.map(&:to_s)
              hashed_backtrace, hashed_before_rc3 = hashed_backtraces(lines, root)
              Services::BacktraceProcessor.truncate(lines, root: root)
            elsif backtrace.is_a?(Array)
              backtrace.join("\n")
            else
              backtrace.to_s
            end

          cause_chain = data["cause_chain"]
          cause_json = cause_chain.is_a?(Array) && cause_chain.any? ? cause_chain.to_json : nil

          boot = data["phase"] == BOOT_PHASE

          # Build environment_info from crash metadata
          env_info = {
            ruby_version: data["ruby_version"],
            rails_version: data["rails_version"],
            pid: data["pid"],
            thread_count: data["thread_count"],
            uptime_seconds: data["uptime_seconds"],
            gc: data["gc"],
            crash_captured_at: data["timestamp"],
            phase: data["phase"],
            boot: (data["boot"] if boot && data["boot"].is_a?(Hash) && data["boot"].any?),
            source: "crash_capture"
          }.compact

          # The application import! holds for all its files.
          application = yield

          occurred_at = parse_timestamp(data["timestamp"])

          attributes = {
            application_id: application.id,
            error_type: data["exception_class"] || "UnknownCrash",
            message: data["message"] || "Process crash captured via at_exit hook",
            backtrace: backtrace_text,
            occurred_at: occurred_at,
            # Boot crashes get their own platform so the Boot Errors page and
            # the index's platform filter can find them.
            platform: boot ? BOOT_PLATFORM : RUNTIME_PLATFORM,
            resolved: false
          }

          # Add optional columns if they exist on the model
          if ErrorLog.column_names.include?("environment_info")
            attributes[:environment_info] = env_info.to_json
          end

          if ErrorLog.column_names.include?("environment")
            attributes[:environment] = crashed_environment(data)
          end

          if ErrorLog.column_names.include?("exception_cause") && cause_json
            attributes[:exception_cause] = cause_json
          end

          # The at_exit hook wrote this backtrace from the crashed process
          if ErrorLog.column_names.include?("backtrace_source")
            attributes[:backtrace_source] = "server"
          end

          if ErrorLog.column_names.include?("error_hash")
            identity = {
              error_type: attributes[:error_type],
              # Without the length marker: its count differs per message, and
              # from_attributes hashes the whole (normalised) message, so it
              # would split one crash into a group per length. Stripped, this
              # is the text crash files held before the marker existed.
              message: attributes[:message].to_s.sub(Services::CaptureLimits::MESSAGE_MARKER, ""),
              application_id: application.id
            }
            attributes[:error_hash] = Services::ErrorHashGenerator.from_attributes(**identity, backtrace: hashed_backtrace || backtrace_text)
            # An engine lost its name from its app/ and lib/ frames before
            # 1.0.0-rc.3. A group stored then is found by that form and moved,
            # as an rc.1 group is (hardening-1-0-rc2/REQ-147, REQ-171).
            if hashed_before_rc3
              previous_hash = Services::ErrorHashGenerator.from_attributes(**identity, backtrace: hashed_before_rc3)
            end
          end

          if ErrorLog.column_names.include?("first_seen_at")
            attributes[:first_seen_at] = occurred_at
          end

          if ErrorLog.column_names.include?("last_seen_at")
            attributes[:last_seen_at] = occurred_at
          end

          # The same cleaning every other capture route applies, after the
          # fingerprint above has hashed the raw message: limits first so the
          # filter sees bounded input, then the filter (fails closed), then the
          # per-column nets so the row fits its columns on every adapter.
          attributes[:message] = Services::CaptureLimits.message(attributes[:message])
          attributes = Services::EncodingSanitizer.scrub_deep(attributes)
          attributes = Services::SensitiveDataFilter.filter_attributes(attributes)
          attributes = ErrorLog.clamp_text_attributes(ErrorLog.clamp_string_attributes(attributes))

          store_once(entry) { write_crash(attributes, application, previous_hash) }
        end

        # The environment the file names. One from before 1.0.0-rc.3 names none:
        # its crash gets the importing process's (hardening-1-0-rc2/REQ-176).
        def crashed_environment(data)
          name = data["environment"]
          (name.strip.presence if name.is_a?(String)) || RailsErrorDashboard.configuration.current_environment
        end

        # Through the same find-or-increment as every other capture: a crash
        # that repeats on every restart is one row with a count, not a new
        # row per restart -- and a plain create! collided with the unique
        # group-identity index on the second one, which left the file as
        # .failed and the crash unrecorded. previous_hash is what a group
        # stored before 1.0.0-rc.3 has, or nil.
        def write_crash(attributes, application, previous_hash)
          if attributes[:error_hash]
            # _application: a new group is validated against the application
            # the import holds, not read again (hardening-1-0-rc2/REQ-99).
            Commands::FindOrIncrementError.call(attributes[:error_hash], attributes.merge(_application: application, _error_hash_v1: previous_hash))
          else
            ErrorLog.write_transaction { ErrorLog.create!(attributes) }
          end
        end

        # The backtrace a crash is hashed by, and the one it was hashed by before
        # 1.0.0-rc.3: nil when that is the same, or is the host's crash too.
        def hashed_backtraces(lines, root)
          lines = lines.first(RailsErrorDashboard.configuration.max_backtrace_lines).map { |line| Services::EncodingSanitizer.scrub(line) }
          directories = Hash.new { |known, directory| known[directory] = engine_directory(directory, root) }
          now = lines.map { |line| with_engine_name(line, root, directories) }
          before = lines.map { |line| Services::BacktraceProcessor.shorten_gem_path(line, root, []) }

          [ now.join("\n"), (before.join("\n") unless now == before || names_host_file?(before, now, root)) ]
        end

        # A frame as it is stored, but for an engine's app/ file: from_attributes
        # reads any path from its last app/ on, so engines/bill/app/models/x.rb
        # was the host's app/models/x.rb. Its engine stays in the hash because
        # the "/" before app/ is a ":" there. The lib/ file of an engine beside
        # the app has lost its engine as it is stored (hardening-1-0-rc2/REQ-171).
        #
        # A file in the host's own app/ or lib/ is left as it was, and so is its
        # hash.
        def with_engine_name(line, root, directories)
          stored = Services::BacktraceProcessor.shorten_gem_path(line, root)
          # Outside the root and its release directory, a path is stored from there
          if stored.match?(%r{\A(?:app|lib)/.+?:\d+}) && line.start_with?("/") && !line.start_with?(root)
            directory = directories[line.delete_suffix("/#{stored}")]
            stored = "#{directory}/#{stored}" if directory
          end
          return stored if stored.start_with?("app/", "/")

          stored.sub(/\A.+?(?=:\d+)/) { |path| path.gsub(%r{/(?=app/)}, ":") }
        end

        # The directory of an engine outside the crashed root, as that root sees
        # it ("../../engines/bill"), so a deploy that renames what both are in
        # changes nothing. nil when it is the host's own directory by another
        # name ("current/"), or may be: a root that was set to a symlink says
        # nothing about where its files are.
        def engine_directory(directory, root)
          root = root.chomp("/")
          return nil unless real_path(root) == root

          from, to = [ root, real_path(directory) ].map { |path| Pathname.new(Services::BacktraceProcessor.without_release_names(path)) }
          relative = to.relative_path_from(from).to_s
          relative unless relative == "." || "#{relative}/".start_with?("app/", "lib/")
        rescue StandardError
          nil
        end

        # The path itself when it is gone, as an old release's is
        def real_path(path)
          File.realpath(path)
        rescue SystemCallError
          path
        end

        # Whether the first frame whose form changed in 1.0.0-rc.3 was hashed
        # before it under the name of a file the host has too: lib/client.rb or
        # app/models/x.rb for an engine's. That name is then the host's crash as
        # well, whose group the engine's would take over
        # (hardening-1-0-rc2/REQ-147, REQ-171).
        def names_host_file?(before, now, root)
          changed, = before.zip(now).find { |old, new| old != new }
          file = changed && changed[/\A(.+?):\d+/, 1]&.sub(%r{.*/(?=app/)}, "")
          return false if file.nil? || file.start_with?("/")

          [ root, rails_root_prefix ].compact.any? { |directory| File.file?(File.join(directory, file)) }
        end

        def parse_timestamp(ts)
          return Time.current unless ts
          Time.parse(ts).utc
        rescue
          Time.current
        end
      end
    end
  end
end
