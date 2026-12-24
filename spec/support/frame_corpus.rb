# frozen_string_literal: true

# Frames from typical Ruby and gem installs, for hardening-1-0-rc2/REQ-82.
# Each one is Ruby's or a gem's: the error page must never call it the app's,
# whether it reads as Ruby gives it (in full) or as BacktraceProcessor stores
# it. (rc.1's significant frames kept the bin/ ones that have no "/ruby/" in
# their path, such as rbenv's; T50 keeps them as rc.1 did.)
#
# FrameCorpus::Rc1 copies rc.1's rules (v1.0.0.pre.rc.1), so a spec can show
# the new rules give the same answers as rc.1's for these frames.
module FrameCorpus
  RUBY = [
    "/home/me/.rbenv/versions/3.4.5/lib/ruby/3.4.0/json/common.rb:220:in 'JSON.parse'",
    "/home/me/.rbenv/versions/3.4.5/bin/bundle:25:in 'Kernel#load'",
    "/home/me/.rvm/rubies/ruby-3.4.5/lib/ruby/3.4.0/set.rb:10:in 'Set#add'",
    "/home/me/.asdf/installs/ruby/3.4.5/lib/ruby/3.4.0/set.rb:10:in 'Set#add'",
    "/home/me/.local/share/mise/installs/ruby/3.4.5/lib/ruby/3.4.0/set.rb:10:in 'Set#add'",
    "/home/me/.local/share/mise/installs/ruby/3.4.5/bin/bundle:25:in 'Kernel#load'",
    "/opt/rubies/ruby-3.4.5/lib/ruby/3.4.0/set.rb:10:in 'Set#add'", # chruby
    "/opt/homebrew/Cellar/ruby/3.4.5/lib/ruby/3.4.0/set.rb:10:in 'Set#add'",
    "/opt/homebrew/opt/ruby/bin/bundle:25:in 'Kernel#load'",
    "/usr/local/lib/ruby/3.4.0/set.rb:10:in 'Set#add'", # Docker's ruby image
    "/usr/local/lib/ruby/site_ruby/3.4.0/site_patch.rb:1:in '<top (required)>'",
    "/usr/lib/ruby/3.1.0/set.rb:10:in `add'", # Debian
    "/usr/lib/ruby/vendor_ruby/rubygems/defaults/operating_system.rb:1:in `<top (required)>'",
    "/usr/share/ruby/set.rb:10:in `add'", # Fedora
    "C:/Ruby34-x64/lib/ruby/3.4.0/set.rb:10:in 'Set#add'", # Windows
    "uri:classloader:/META-INF/jruby.home/lib/ruby/stdlib/set.rb:10:in 'add'", # JRuby
    "/app/vendor/ruby-3.4.5/lib/ruby/3.4.0/set.rb:10:in 'Set#add'", # Heroku
    "/opt/rubies/ruby-head/lib/ruby/3.5.0+1/set.rb:10:in 'Set#add'", # a development build
    "/home/me/.gem/ruby/3.4.0/bin/rails:25:in 'Kernel#load'"
  ].freeze

  GEMS = [
    "/home/me/.rbenv/versions/3.4.5/lib/ruby/gems/3.4.0/gems/actionpack-8.1.3/lib/action_controller/metal.rb:252:in 'dispatch'",
    "/home/me/.rvm/gems/ruby-3.4.5/gems/rake-13.2.1/lib/rake/task.rb:281:in 'Rake::Task#execute'",
    "/home/me/.rvm/gems/ruby-3.4.5@shop/bin/rails:25:in 'Kernel#load'",
    "/home/me/.gem/ruby/3.4.0/gems/rack-3.1.8/lib/rack/head.rb:15:in 'Rack::Head#call'",
    "/home/me/.local/share/mise/installs/ruby/3.4.5/lib/ruby/gems/3.4.0/gems/nokogiri-1.18.0-arm64-darwin/lib/nokogiri.rb:1:in '<top (required)>'",
    "/home/me/.local/share/mise/installs/ruby/3.4.5/lib/ruby/gems/3.4.0/gems/aws-sdk-s3-1.170.0/lib/aws-sdk-s3/client.rb:1:in 'Aws::S3::Client#put_object'",
    "/home/me/.local/share/mise/installs/ruby/3.4.5/lib/ruby/gems/3.4.0/bin/rails:25:in 'Kernel#load'", # a gem home's bin
    "/usr/local/bundle/gems/puma-6.4.3/lib/puma/thread_pool.rb:1:in 'Puma::ThreadPool#spawn_thread'", # Docker
    "/usr/local/bundle/gems/rails-html-sanitizer-1.6.2/lib/rails/html/sanitizer.rb:1:in 'sanitize'",
    "/usr/local/bundle/bundler/gems/rails-abc123def456/actionpack/lib/action_controller.rb:1:in '<top (required)>'",
    "/usr/local/bundle/bundler/gems/rails-0a1b2c3d4e5f/actionpack/lib/action_controller.rb:1:in '<top (required)>'",
    "/srv/shop/vendor/bundle/ruby/3.4.0/gems/rack-3.1.8/lib/rack.rb:1:in '<top (required)>'",
    "/srv/shop/vendor/bundle/ruby/3.4.0/bin/rails:25:in 'Kernel#load'",
    "/var/lib/gems/3.1.0/gems/rack-2.2.4/lib/rack.rb:1:in `<top (required)>'", # Debian
    "/usr/share/rubygems-integration/all/gems/rake-13.0.6/lib/rake.rb:1:in `<top (required)>'", # Debian
    "/usr/share/gems/gems/rack-2.2.4/lib/rack.rb:1:in `<top (required)>'", # Fedora
    "C:/Ruby34-x64/lib/ruby/gems/3.4.0/gems/rack-3.1.8/lib/rack.rb:1:in '<top (required)>'" # Windows
  ].freeze

  INTERNAL = "<internal:kernel>:91:in 'Kernel#tap'"

  # A Ruby run from its source tree. In full only: rc.1 stores it as
  # lib/set.rb, which no rule can tell from the app's own lib/.
  SOURCE_TREE = "/home/me/src/ruby-3.4.5/lib/set.rb:10:in 'Set#add'"

  # rc.1's code, copied.
  module Rc1
    # BacktraceProcessor.shorten_gem_path, with root as rails_root_prefix.
    def self.shorten_gem_path(line, root)
      if line.include?("/gems/")
        line.sub(%r{^.*/gems/}, "gems/")
      elsif line.include?("/lib/ruby/")
        line.sub(%r{^.*/lib/ruby/}, "ruby/")
      elsif root && line.start_with?(root)
        line.delete_prefix(root)
      elsif line.include?("/app/")
        line.sub(%r{^.*/app/}, "app/")
      elsif line.include?("/lib/")
        line.sub(%r{^.*/lib/}, "lib/")
      else
        line
      end
    end

    # ErrorNormalizer.extract_significant_frames.
    def self.extract_significant_frames(backtrace, count: 3)
      return nil if backtrace.blank?

      frames = backtrace.split("\n")
        .map(&:strip)
        .reject { |line| line.include?("vendor/bundle") || line.include?("gems/") || line.include?(".gem/ruby") }
        .reject { |line| line.include?("/ruby/") || line.include?("/lib/ruby/") || line.match?(%r{ruby-\d+\.\d+\.\d+/lib}) }
        .first(count)
        .map { |line| extract_file_and_method(line) }
        .compact

      frames.empty? ? nil : frames.join("|")
    end

    def self.extract_file_and_method(line)
      match = line.match(%r{^(.+\.rb):(\d+)(?::in `(.+)')?})
      return nil unless match

      file = match[1].sub(%r{.*/(?=app/)}, "")
      match[3] ? "#{file}:#{match[3]}" : file
    end
  end

  # A frame as BacktraceProcessor stores it, with no Rails.root in play.
  def self.stored(line)
    Rc1.shorten_gem_path(line, nil)
  end
end
