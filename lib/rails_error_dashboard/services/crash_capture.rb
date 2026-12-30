# frozen_string_literal: true

require "json"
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
    # - Writes to tmpfile, NOT the database (connection pool may be closed)
    # - Timeout: 1 second max for file write, then give up
    # - Skips clean exits (SystemExit.success?, SignalException)
    # - Every operation wrapped in rescue (crash capture must never itself crash)
    # - Zero runtime overhead — hook only fires during process shutdown
    class CrashCapture
      FILE_PREFIX = "red_crash_"

      BOOT_PHASE = "boot"
      RUNTIME_PHASE = "runtime"
      BOOT_PLATFORM = "boot_crash"
      RUNTIME_PLATFORM = "crash_capture"
      PLATFORMS = [ BOOT_PLATFORM, RUNTIME_PLATFORM ].freeze

      # How old a crash file the database refuses may get before it is set
      # aside: 7 days (hardening-1-0-rc2/REQ-137).
      KEEP_SECONDS = 7 * 24 * 60 * 60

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

          Timeout.timeout(1) do
            FileUtils.mkdir_p(File.dirname(path))
            File.write(path, JSON.generate(crash_data))
          end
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
        # for KEEP_SECONDS. A connection that can't be had ends the import: each
        # file would wait for one again, and the boot with it
        # (hardening-1-0-rc2/REQ-137).
        def import!
          dir = crash_capture_dir
          return unless Dir.exist?(dir)

          pattern = File.join(dir, "#{FILE_PREFIX}*.json")
          # The application is the same for every file, so it is looked up
          # once, by the first file that gets as far as needing it
          # (hardening-1-0-rc2/REQ-98). If the lookup fails and the import goes
          # on, the next file asks again.
          application = nil
          Dir.glob(pattern).each do |file|
            import_crash_file(file) { application ||= Commands::FindOrCreateApplication.call }
          rescue ActiveRecord::ConnectionNotEstablished # reported where it was raised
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
          root && path.start_with?(root) ? path.delete_prefix(root) : path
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

        def crash_file_path
          File.join(crash_capture_dir, "#{FILE_PREFIX}#{Process.pid}.json")
        end

        def crash_capture_dir
          RailsErrorDashboard.configuration.crash_capture_path || Dir.tmpdir
        end

        # One crash file, stored and deleted. The block gives the application.
        # Raises only when no connection could be had.
        def import_crash_file(file, &application)
          File.open(file) do |io|
            next unless claimed?(io, file)

            begin
              store_crash(JSON.parse(io.read), &application)
              File.delete(file)
            rescue => e
              keep_or_set_aside(file, e)
              raise if e.is_a?(ActiveRecord::ConnectionNotEstablished)
            end
          end
        rescue Errno::ENOENT
          nil # another process imported it after this one listed it
        rescue SystemCallError => e
          keep_or_set_aside(file, e) # it can't be opened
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
          File.rename(file, "#{file}.failed") unless keep
        rescue SystemCallError
          nil
        end

        # Stores what a crash file holds. The block gives the application.
        def store_crash(data)
          # Build attributes for ErrorLog. A file written before it recorded
          # the root (REQ-86) is imported as written.
          backtrace = data["backtrace"]
          root = data["root"]
          backtrace_text =
            if backtrace.is_a?(Array) && root.is_a?(String) && root.end_with?("/")
              Services::BacktraceProcessor.truncate(backtrace.map(&:to_s), root: root)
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

          if ErrorLog.column_names.include?("exception_cause") && cause_json
            attributes[:exception_cause] = cause_json
          end

          # The at_exit hook wrote this backtrace from the crashed process
          if ErrorLog.column_names.include?("backtrace_source")
            attributes[:backtrace_source] = "server"
          end

          if ErrorLog.column_names.include?("error_hash")
            attributes[:error_hash] = Services::ErrorHashGenerator.from_attributes(
              error_type: attributes[:error_type],
              # Without the length marker: its count differs per message, and
              # from_attributes hashes the whole (normalised) message, so it
              # would split one crash into a group per length. Stripped, this
              # is the text crash files held before the marker existed.
              message: attributes[:message].to_s.sub(Services::CaptureLimits::MESSAGE_MARKER, ""),
              backtrace: backtrace_text,
              application_id: application.id
            )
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

          # Through the same find-or-increment as every other capture: a crash
          # that repeats on every restart is one row with a count, not a new
          # row per restart -- and a plain create! collided with the unique
          # group-identity index on the second one, which left the file as
          # .failed and the crash unrecorded.
          if attributes[:error_hash]
            # _application: a new group is validated against the application
            # the import holds, not read again (hardening-1-0-rc2/REQ-99).
            Commands::FindOrIncrementError.call(attributes[:error_hash], attributes.merge(_application: application))
          else
            ErrorLog.create!(attributes)
          end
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
