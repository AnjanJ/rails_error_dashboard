# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Services::BacktraceParser do
  describe ".parse" do
    it "parses standard backtrace lines" do
      backtrace = "/app/models/user.rb:10:in `save'\n/app/controllers/users_controller.rb:20:in `create'"
      result = described_class.parse(backtrace)

      expect(result.length).to eq(2)
      expect(result.first[:file_path]).to eq("/app/models/user.rb")
      expect(result.first[:line_number]).to eq(10)
      expect(result.first[:method_name]).to eq("save")
    end

    it "returns empty array for blank input" do
      expect(described_class.parse(nil)).to eq([])
      expect(described_class.parse("")).to eq([])
    end

    it "categorizes app frames correctly" do
      backtrace = "/my_app/app/models/user.rb:10:in `save'"
      result = described_class.parse(backtrace)
      expect(result.first[:category]).to eq(:app)
    end

    it "categorizes gem frames correctly" do
      backtrace = "/usr/local/lib/ruby/gems/3.2.0/gems/rack-3.1.8/lib/rack/head.rb:10:in `call'"
      result = described_class.parse(backtrace)
      expect(result.first[:category]).to eq(:gem)
    end
  end

  describe "where a frame's file is (hardening-1-0-rc2/REQ-82)" do
    def frame(line)
      described_class.parse(line).first
    end

    [ "/home/me/code/ruby/shop", "/home/me/gems/shop", "/home/me/lib/ruby/shop" ].each do |root|
      it "calls the frames of an app under #{root} the app's" do
        model = frame("#{root}/app/models/order.rb:12:in 'Order#total'")
        lib = frame("#{root}/lib/pricing.rb:3:in 'Pricing.call'")

        expect([ model[:category], model[:short_path] ]).to eq([ :app, "app/models/order.rb" ])
        expect([ lib[:category], lib[:short_path] ]).to eq([ :app, "lib/pricing.rb" ])
      end
    end

    it "keeps the path of an app's frame stored relative to Rails.root, and shows Ruby's file name only" do
      shorts = [ "app/models/order.rb:12:in 'Order#total'", "config/initializers/pricing.rb:3:in '<main>'",
                 "bin/rails:4:in '<main>'", "ruby/3.4.0/set.rb:10:in 'Set#add'",
                 "C:/shop/config/initializers/pricing.rb:3:in '<main>'" ].map { frame(_1)[:short_path] }

      expect(shorts).to eq([ "app/models/order.rb", "config/initializers/pricing.rb", "bin/rails", "set.rb", "pricing.rb" ])
    end

    it "calls the app's a frame stored before T50 under a folder named gems/" do
      stored = frame("gems/shop/app/models/order.rb:12:in 'Order#total'")

      expect([ stored[:category], stored[:short_path] ]).to eq([ :app, "app/models/order.rb" ])
    end

    it "never calls Ruby's frames the app's, in full or as stored" do
      lines = FrameCorpus::RUBY + FrameCorpus::RUBY.map { FrameCorpus.stored(_1) } + [ FrameCorpus::INTERNAL, FrameCorpus::SOURCE_TREE ]

      expect(lines.map { frame(_1)[:category] }.uniq).to eq([ :ruby_core ])
    end

    it "never calls gems' frames the app's, in full or as stored" do
      lines = FrameCorpus::GEMS + FrameCorpus::GEMS.map { FrameCorpus.stored(_1) }
      categories = lines.to_h { [ _1, frame(_1)[:category] ] }

      expect(categories.values.uniq - [ :gem, :framework ]).to eq([]), categories.reject { _2 == :gem }.inspect
    end

    it "labels Rails' own frames Rails', and other gems' a gem's" do
      expect(frame("gems/activerecord-8.1.3/lib/active_record/base.rb:10:in 'find'")[:category]).to eq(:framework)
      expect(frame("gems/activemodel-8.1.3/lib/active_model/validations.rb:10:in 'valid?'")[:category]).to eq(:framework)
      expect(frame("/usr/local/bundle/gems/railties-8.1.3/lib/rails/engine.rb:10:in 'call'")[:category]).to eq(:framework)
      expect(frame("gems/rails-abc123def456/activerecord/lib/active_record/base.rb:10:in 'find'")[:category]).to eq(:framework)
      expect(frame("gems/rails-html-sanitizer-1.6.2/lib/rails/html/sanitizer.rb:1:in 'sanitize'")[:category]).to eq(:gem)
      expect(frame("gems/rack-3.1.8/lib/rack/head.rb:15:in 'call'")[:category]).to eq(:gem)
    end

    {
      "rails-html-sanitizer-1.6.2/lib/rails/html/sanitizer.rb" => "rails-html-sanitizer/lib/rails/html/sanitizer.rb",
      "aws-sdk-s3-1.170.0/lib/aws-sdk-s3/client.rb" => "aws-sdk-s3/lib/aws-sdk-s3/client.rb",
      "nokogiri-1.18.0-arm64-darwin/lib/nokogiri.rb" => "nokogiri/lib/nokogiri.rb",
      "rails-abc123def456/actionpack/lib/action_controller.rb" => "rails/actionpack/lib/action_controller.rb",
      "rails-0a1b2c3d4e5f/actionpack/lib/action_controller.rb" => "rails/actionpack/lib/action_controller.rb"
    }.each do |in_gems, short|
      it "names the gem without its version in #{in_gems}'s short path, in full and as stored" do
        gems_dir = in_gems.match?(%r{\A[^/]+-\h{12}/}) ? "/usr/local/bundle/bundler/gems" : "/usr/local/bundle/gems"
        full = frame("#{gems_dir}/#{in_gems}:1:in 'x'")
        stored = frame("gems/#{in_gems}:1:in 'x'")

        expect([ full[:short_path], stored[:short_path] ]).to eq([ short, short ])
      end
    end
  end

  describe ".from_locations" do
    # Use caller_locations to get real Location objects
    def capture_locations
      caller_locations(1, 10)
    end

    it "converts Location objects to frame hashes" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      expect(result).to be_an(Array)
      expect(result).not_to be_empty

      frame = result.first
      expect(frame).to have_key(:index)
      expect(frame).to have_key(:file_path)
      expect(frame).to have_key(:line_number)
      expect(frame).to have_key(:method_name)
      expect(frame).to have_key(:category)
      expect(frame).to have_key(:full_line)
      expect(frame).to have_key(:short_path)
    end

    it "extracts file path from Location objects" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      frame = result.first
      # Should contain this spec file path
      expect(frame[:file_path]).to include("backtrace_parser_spec.rb")
    end

    it "extracts line number as integer" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      expect(result.first[:line_number]).to be_a(Integer)
      expect(result.first[:line_number]).to be > 0
    end

    it "extracts method name from label" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      expect(result.first[:method_name]).to be_a(String)
      expect(result.first[:method_name]).not_to be_empty
    end

    it "uses absolute_path when available" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      # absolute_path should be an absolute path
      frame = result.first
      expect(frame[:file_path]).to start_with("/")
    end

    it "categorizes frames correctly" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      # Categories should be valid symbols
      valid_categories = [ :app, :gem, :framework, :ruby_core ]
      result.each do |frame|
        expect(valid_categories).to include(frame[:category])
      end
    end

    it "returns empty array for nil input" do
      expect(described_class.from_locations(nil)).to eq([])
    end

    it "returns empty array for empty input" do
      expect(described_class.from_locations([])).to eq([])
    end

    it "produces same hash structure as .parse" do
      locations = capture_locations
      location_result = described_class.from_locations(locations)

      # Reconstruct a backtrace string from the locations
      backtrace_string = locations.map(&:to_s).join("\n")
      parse_result = described_class.parse(backtrace_string)

      # Both should have the same keys
      location_keys = location_result.first.keys.sort
      parse_keys = parse_result.first.keys.sort
      expect(location_keys).to eq(parse_keys)
    end

    it "sets sequential index values" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      result.each_with_index do |frame, i|
        expect(frame[:index]).to eq(i)
      end
    end

    it "generates full_line in standard backtrace format" do
      locations = capture_locations
      result = described_class.from_locations(locations)

      frame = result.first
      # full_line should look like: /path/to/file.rb:123:in `method_name' or 'method_name'
      expect(frame[:full_line]).to match(%r{.+:\d+:in [`'].+['`]})
    end
  end
end
