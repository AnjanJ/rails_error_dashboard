# frozen_string_literal: true

# A file of the dummy app under app/ruby/, for local_variable_capturer_spec. Its
# path contains "/ruby/" and, inside RED's own repository, "rails_error_dashboard",
# and the capturer must still treat it as the app's code.
class LocalCaptureFixture
  def self.fail_with(order_id)
    total = order_id * 2
    raise ArgumentError, "order #{order_id} failed with total #{total}"
  end
end
