# frozen_string_literal: true

# Gives the dummy app a host content security policy for one block, the way a
# host's config/initializers/content_security_policy.rb would: Rails merges
# these into every request's env (Rails::Application#env_config), so request
# specs and the system specs' server both see them.
module HostCsp
  KEYS = %w[
    action_dispatch.content_security_policy
    action_dispatch.content_security_policy_nonce_generator
    action_dispatch.content_security_policy_nonce_directives
  ].freeze

  # The policy docs/SOURCE_CODE_INTEGRATION.md gives, with the nonce on
  # script-src and style-src that Rails' generated initializer suggests.
  def with_host_csp
    env = Rails.application.env_config
    saved = KEYS.to_h { |key| [ key, env.fetch(key, :absent) ] }
    begin
      env[KEYS[0]] = ActionDispatch::ContentSecurityPolicy.new do |policy|
        policy.default_src :self
        policy.script_src :self, "https://cdn.jsdelivr.net"
        policy.style_src :self, "https://cdn.jsdelivr.net", "https://fonts.googleapis.com"
        policy.font_src :self, :data, "https://cdn.jsdelivr.net", "https://fonts.gstatic.com"
        policy.img_src :self, :data, :https
      end
      env[KEYS[1]] = ->(_request) { SecureRandom.base64(16) }
      env[KEYS[2]] = %w[script-src style-src]
      yield
    ensure
      saved.each { |key, value| value == :absent ? env.delete(key) : env[key] = value }
    end
  end
end

RSpec.configure do |config|
  config.include HostCsp, type: :request
  config.include HostCsp, type: :system
end
