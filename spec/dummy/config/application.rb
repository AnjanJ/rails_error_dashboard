# frozen_string_literal: true

require 'rails/all'
require_relative '../../../lib/rails_error_dashboard'

module Dummy
  class Application < Rails::Application
    # Set root to the dummy app directory so Rails can find config files
    config.root = File.expand_path('..', __dir__)

    config.load_defaults Rails::VERSION::STRING.to_f
    config.eager_load = false
    # Examples run outside the executor, as a host's code runs between
    # requests, so each request gets an executor and a query cache of its own.
    # load_defaults turns this on, and rspec-rails 8.1.1 then wraps every
    # example in one executor (hardening-1-0-rc2/REQ-108).
    config.active_support.executor_around_test_case = false
    config.secret_key_base = 'test_secret_key_base'

    # Configure ActiveJob to use test adapter
    config.active_job.queue_adapter = :test

    # See config/storage.yml: lets ActiveStorage::Blob load and gives the
    # reachability probe a real (Disk) service.
    config.active_storage.service = :test
  end
end
