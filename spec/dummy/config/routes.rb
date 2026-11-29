# frozen_string_literal: true

Rails.application.routes.draw do
  mount RailsErrorDashboard::Engine => '/error_dashboard'

  # A page of the host's own, outside the engine: csp_compatibility_spec checks
  # it keeps the host's policy after a dashboard request.
  get "/host_page", to: ->(_env) { [ 200, { "content-type" => "text/html" }, [ "<p>host page</p>" ] ] }
end
