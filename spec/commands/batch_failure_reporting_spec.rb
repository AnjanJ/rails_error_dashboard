# frozen_string_literal: true

require "rails_helper"

# audit-fixes-0-16-0/REQ-11: a row that failed in a batch action was logged
# only through RED's own logger, silent by default then, and the flash said
# "Failed to mute 1 error" without saying which one or why. RED's logger writes
# errors by default now; at :silent the result still says why
# (hardening-1-0-rc2/REQ-210).
RSpec.describe "Batch failure reporting" do
  {
    RailsErrorDashboard::Commands::BatchMuteErrors => { muted_by: "ops" },
    RailsErrorDashboard::Commands::BatchUnmuteErrors => {},
    RailsErrorDashboard::Commands::BatchResolveErrors => {}
  }.each do |command, options|
    it "#{command.name.demodulize} names the failed errors, and logs why, with the default log_level" do
      good, bad = create_list(:error_log, 2)
      allow_any_instance_of(RailsErrorDashboard::ErrorLog).to receive(:update!).and_wrap_original do |original, *args, **kwargs|
        raise "disk full" if original.receiver.id == bad.id

        original.call(*args, **kwargs)
      end
      allow(Rails.logger).to receive(:error)

      result = command.call([ good.id, bad.id ], **options)

      expect(result[:failures]).to eq(bad.id => "RuntimeError: disk full")
      expect(result[:errors].join).to include("##{bad.id}")
      expect(Rails.logger).to have_received(:error).with(/error #{bad.id}: RuntimeError: disk full/)
    end
  end
end
