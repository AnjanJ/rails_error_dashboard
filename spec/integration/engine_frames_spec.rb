# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# An engine beside the app, on a path that is the same on every deploy: its
# frames were stored from their last app/ or lib/ on, which read as the host's
# file of the same name (hardening-1-0-rc2/REQ-175).
RSpec.describe "An engine's frames outside Rails.root" do
  let(:processor) { RailsErrorDashboard::Services::BacktraceProcessor }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:crashes) { RailsErrorDashboard::Services::CrashCapture }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:config) { RailsErrorDashboard.configuration }
  let(:gems) { Gem.loaded_specs }

  around do |example|
    # The "z" keeps the name's random part from reading as a commit id.
    Dir.mktmpdir([ "red-frames-", "z" ]) do |tmp|
      @host = File.realpath(tmp)
      example.run
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.async_logging = false
    gems
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  # Runs what follows as the app at `root`, with a path gem at `engine`.
  def boot(root, engine)
    processor.instance_variable_set(:@engine_directories, nil)
    processor.instance_variable_set(:@engine_prefixes, {})
    allow(Rails).to receive(:root).and_return(Pathname.new(root))
    loaded = engine ? { "bill" => instance_double(Gem::Specification, full_gem_path: engine) } : {}
    allow(Gem).to receive(:loaded_specs).and_return(gems.merge(loaded))
  end

  def write(path, text = "# #{path}\n")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def error_at(*paths)
    ArgumentError.new("boom").tap { |e| e.set_backtrace(paths.map { "#{_1}:3:in 'total'" }) }
  end

  def stored(path) = processor.shorten_gem_path("#{path}:3:in 'total'").delete_suffix(":3:in 'total'")

  def source(path)
    reader = RailsErrorDashboard::Services::SourceCodeReader.new(path, 1)
    [ reader.read_lines(context: 1)&.first&.dig(:content), reader.error ]
  end

  def link(path)
    RailsErrorDashboard::Services::GithubLinkGenerator.new(
      repository_url: "https://github.com/o/r", file_path: path, line_number: 3, commit_sha: "abc"
    ).generate_link&.delete_prefix("https://github.com/o/r/blob/abc/")&.delete_suffix("#L3")
  end

  def parsed(path) = RailsErrorDashboard::Services::BacktraceParser.parse("#{path}:3:in 'total'").first

  files = %w[app/models/invoice.rb app/views/bills/show.html.erb lib/client.rb lib/pay/lib/api.rb lib/app/x.rb config/routes.rb]

  # The app's directory => the engine's, below a temporary directory
  {
    "beside the app" => %w[mono/apps/web mono/engines/bill],
    "in Docker's /usr/src/app" => %w[usr/src/app/apps/web usr/src/app/engines/bill],
    "in a release directory" => %w[releases/7/apps/web releases/7/engines/bill]
  }.each do |where, (app, engine)|
    it "shows the engine's file and links to it, never the host's of the same name, #{where} (hardening-1-0-rc2/REQ-175)" do
      root, bill = "#{@host}/#{app}", "#{@host}/#{engine}"
      boot(root, bill)

      files.each do |file|
        [ root, bill ].each { |directory| write("#{directory}/#{file}") }
        frame = stored("#{bill}/#{file}")

        expect(frame).to include("engines/bill/#{file}")
        expect(source(frame)).to eq([ "# #{bill}/#{file}", nil ])
        expect(link(frame)).to eq("engines/bill/#{file}")
        expect(parsed(frame)).to include(category: :app, short_path: a_string_including("engines/bill/#{file}"))

        expect(stored("#{root}/#{file}")).to eq(file)
        expect(source(file)).to eq([ "# #{root}/#{file}", nil ])
      end
    end
  end

  it "stores a frame relative to Rails.root, as in a release directory (hardening-1-0-rc2/REQ-175)" do
    boot("/srv/mono/apps/web", "/srv/mono/engines/bill")

    expect(stored("/srv/mono/engines/bill/app/models/x.rb")).to eq("../../engines/bill/app/models/x.rb")
    expect(stored("/srv/mono/engines/bill/lib/pay/lib/api.rb")).to eq("../../engines/bill/lib/pay/lib/api.rb")
    expect(processor.shorten_gem_path("/srv/mono/engines/bill/lib/x.rb")).to eq("../../engines/bill/lib/x.rb") # a storm's
    expect(stored("/srv/mono/engines/billing/lib/x.rb")).to eq("lib/x.rb") # not loaded
    expect(processor.shorten_gem_path("/srv/mono/engines/bill/lib/x.rb:3", "/srv/mono/apps/web/", [])).to eq("lib/x.rb:3")
  end

  it "keeps the whole path of a file whose app/ is the first directory, in Docker's /app (hardening-1-0-rc2/REQ-175)" do
    boot("/app/apps/web", "/app/engines/bill")

    expect(stored("/app/engines/bill/app/models/x.rb")).to eq("../../engines/bill/app/models/x.rb")
    frame = stored("/app/engines/bill/lib/x.rb")
    expect(frame).to eq("/app/engines/bill/lib/x.rb")
    expect(link(frame)).to eq("engines/bill/lib/x.rb")
    expect(parsed(frame)).to include(category: :app, short_path: "app/engines/bill/lib/x.rb")
  end

  it "knows the code this process really loaded: RED itself is a path gem beside the test app (hardening-1-0-rc2/REQ-175)" do
    processor.instance_variable_set(:@engine_directories, nil)

    expect(stored("#{RailsErrorDashboard::Engine.root}/lib/rails_error_dashboard/engine.rb")).to eq("../../lib/rails_error_dashboard/engine.rb")
    expect(source("../../lib/rails_error_dashboard/engine.rb").last).to be_nil
    expect(processor.engine_directories.map(&:first)).to include(RailsErrorDashboard::Engine.root.to_s)
    expect(processor.engine_directories.map(&:first).grep(%r{/gems/[^/]+-\d})).to eq([])
  end

  it "stores every kind of frame that way: the backtrace, a cause and a crash (hardening-1-0-rc2/REQ-175)" do
    root, bill = "#{@host}/mono/apps/web", "#{@host}/mono/engines/bill"
    boot(root, bill)
    line = "../../engines/bill/lib/client.rb:3:in 'total'"
    error = begin
      raise error_at("#{bill}/lib/client.rb")
    rescue ArgumentError
      begin
        raise IOError, "outer"
      rescue IOError => e
        e.tap { _1.cause.set_backtrace([ "#{bill}/lib/client.rb:3:in 'total'" ]) }
      end
    end
    error.set_backtrace([ "#{bill}/lib/client.rb:3:in 'total'" ])

    row = RailsErrorDashboard::Commands::LogError.call(error, { platform: "Web" })
    expect(row.backtrace).to eq(line)
    expect(JSON.parse(row.exception_cause).sole["backtrace"]).to eq([ line ])

    config.crash_capture_path = "#{@host}/crashes"
    crashes.enable!
    crashes.capture!(error_at("#{bill}/lib/client.rb"))
    crashes.import!
    expect(logs.order(:id).last.backtrace).to eq(line)
  ensure
    crashes.reset!
  end

  it "names the engine in a crash and a job of an earlier deploy, whose directory is gone (hardening-1-0-rc2/REQ-175)" do
    boot("/srv/build-412/apps/web", "/srv/build-412/engines/bill")

    lines = [ "/srv/build-411/engines/bill/lib/x.rb:3:in 'total'" ]
    expect(processor.truncate(lines, root: "/srv/build-411/apps/web/")).to eq("../../engines/bill/lib/x.rb:3:in 'total'")
  end

  # [ the app, the engine as it is loaded ]; a "~" path is below the temporary directory
  hash_layouts = {
    "a fixed path" => %w[~/mono/apps/web ~/mono/engines/bill],
    "a release directory" => %w[~/releases/20261230101010/apps/web ~/releases/20261230101010/engines/bill],
    "an engine shared by the releases" => %w[~/shop/releases/7/apps/web ~/shop/shared/bill],
    "an engine with releases of its own" => %w[~/web ~/bill/releases/20261230101010],
    "a symlinked root" => %w[~/current/apps/web ~/build-1/engines/bill],
    "a symlinked engine" => %w[~/linked/apps/web ~/linked/bill],
    "a symlink inside the engine" => %w[~/inner/apps/web ~/inner/bill],
    "Docker's /usr/src/app" => %w[/usr/src/app/apps/web /usr/src/app/engines/bill],
    "Docker's /app" => %w[/app/apps/web /app/engines/bill],
    "an engine beside /usr/src/app" => %w[/usr/src/app /usr/src/engines/bill]
  }

  hash_layouts.each do |layout, paths|
    it "gives every error the hash it has when RED doesn't know the engine, on #{layout} (hardening-1-0-rc2/REQ-175)" do
      root, bill = paths.map { _1.sub("~", @host) }
      %w[build-1/apps/web linked/apps/web real/bill inner/apps/web inner/bill real/lib].each { FileUtils.mkdir_p("#{@host}/#{_1}") }
      { "build-1" => "current", "real/bill" => "linked/bill", "real/lib" => "inner/bill/lib" }.each { |to, from| File.symlink("#{@host}/#{to}", "#{@host}/#{from}") }
      config.crash_capture_path = "#{@host}/crashes"
      crashes.enable!

      results = [ nil, bill ].map do |loaded|
        boot(root, loaded)
        [ bill, root ].product(files).map do |directory, file|
          error = error_at("#{directory}/#{file}", "#{root}/config/a.rb")
          logs.where(id: RailsErrorDashboard::Commands::LogError.call(error, { platform: "Web" }).id).pluck(:error_hash).tap do |hashes|
            crashes.capture!(error)
            crashes.import!
            hashes << logs.where(platform: "crash_capture").order(:last_seen_at, :id).last.error_hash
            RailsErrorDashboard::ErrorOccurrence.delete_all
            logs.delete_all
          end
        end
      end

      expect(results.first.flatten.size).to eq(files.size * 4)
      expect(results.last).to eq(results.first)
    ensure
      crashes.reset!
    end
  end

  describe "what View Source reads (hardening-1-0-rc2/REQ-175)" do
    let(:root) { "#{@host}/mono/apps/web" }
    let(:bill) { "#{@host}/mono/engines/bill" }

    before { boot(root, bill) }

    it "is only source files, in the directories the process loaded code from" do
      { "#{bill}/config/database.yml" => "secret", "#{bill}/.git/x.rb" => "secret", "#{bill}/config/x.yml.erb" => "secret",
        "#{@host}/mono/other/lib/x.rb" => "secret", "#{@host}/beside.rb" => "secret" }.each { |path, text| write(path, text) }

      %w[../../engines/bill/config/database.yml ../../engines/bill/.git/x.rb ../../engines/bill/config/x.yml.erb
         ../../other/lib/x.rb ../../engines/bill/../../other/lib/x.rb ../../../beside.rb].each do |path|
        expect(source(path)).to eq([ nil, "Invalid or unsafe file path" ])
      end
    end

    it "is never the host's file for an engine's that is gone, by its full path either" do
      write("#{root}/config/routes.rb")
      write("#{root}/lib/client.rb")

      [ "#{bill}/config/routes.rb", "../../engines/bill/lib/client.rb" ].each do |path|
        expect(source(path)).to eq([ nil, "File not found or not readable" ])
      end
    end

    it "is still the host's file for a frame of an earlier deploy" do
      write("#{root}/config/routes.rb")
      expect(source("/srv/old/config/routes.rb")).to eq([ "# #{root}/config/routes.rb", nil ])
    end

    it "is the engine's file in the release it has now, when it has releases of its own" do
      own = "#{@host}/bill/releases/20261231101010"
      boot("#{@host}/web", own)
      write("#{own}/lib/client.rb")
      frame = processor.truncate([ "#{@host}/bill/releases/20261230101010/lib/client.rb:3:in 'total'" ]).split(":").first

      expect(frame).to eq("../bill/releases/*/lib/client.rb")
      expect(source(frame)).to eq([ "# #{own}/lib/client.rb", nil ])
      expect(link(frame)).to be_nil
    end
  end

  it "gives no link to an engine that can't be in the app's repository (hardening-1-0-rc2/REQ-175)" do
    boot("/srv/shop", "/opt/bill")
    expect(link("../../opt/bill/lib/x.rb")).to be_nil

    boot("#{@host}/shop", "#{@host}/bill")
    expect(link("../bill/lib/x.rb")).to eq("bill/lib/x.rb")
    FileUtils.mkdir_p("#{@host}/shop/.git")
    expect(link("../bill/lib/x.rb")).to be_nil
  end

  it "looks no client's path up, and an engine's directory once (hardening-1-0-rc2/REQ-175)" do
    boot("#{@host}/mono/apps/web", "#{@host}/mono/engines/bill")
    processor.engine_directories
    allow(File).to receive(:realpath).and_call_original

    expect(processor.shorten_gem_path("/net/evil/app/x.rb:1:in 'a'")).to eq("app/x.rb:1:in 'a'")
    expect(File).not_to have_received(:realpath)
    3.times { stored("#{@host}/mono/engines/bill/lib/x.rb") }
    expect(File).to have_received(:realpath).twice # the root's and the engine's
  end

  it "knows an engine loaded after a frame of it was stored, while the app boots (hardening-1-0-rc2/REQ-175)" do
    boot("/srv/mono/apps/web", "/srv/mono/engines/bill")
    expect(stored("/srv/mono/engines/bill/lib/x.rb")).to eq("../../engines/bill/lib/x.rb") # another process remembers it

    allow(Rails.application).to receive(:initialized?).and_return(false)
    boot("/srv/mono/apps/web", nil)
    expect(stored("/srv/mono/engines/bill/lib/x.rb")).to eq("lib/x.rb")

    allow(Gem).to receive(:loaded_specs).and_return(gems.merge("bill" => instance_double(Gem::Specification, full_gem_path: "/srv/mono/engines/bill")))
    expect(stored("/srv/mono/engines/bill/lib/x.rb")).to eq("../../engines/bill/lib/x.rb")
  end

  it "stores the frame as before when the engines can't be listed (hardening-1-0-rc2/REQ-175)" do
    boot("/srv/mono/apps/web", nil)
    allow(Gem).to receive(:loaded_specs).and_raise("odd")

    expect(stored("/srv/mono/engines/bill/lib/x.rb")).to eq("lib/x.rb")
  end
end
