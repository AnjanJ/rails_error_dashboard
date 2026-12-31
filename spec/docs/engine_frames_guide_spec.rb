# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-175. An engine's frames keep its name, but for two
# cases. spec/integration/engine_frames_spec.rb proves the rule.
RSpec.describe "What the source code guide says about frames that keep their old form" do
  def guide(file)
    RailsErrorDashboard::Engine.root.join(file).read[/^### Step 1.*?(?=^### Step 2)/m].to_s.squish
  end

  %w[docs/SOURCE_CODE_INTEGRATION.md _features/source-code-integration.md].each do |file|
    it "names code loaded only by require_relative or load, in #{file} (hardening-1-0-rc2/REQ-175)" do
      expect(guide(file)).to include("Code outside `Rails.root` and its release directory that is loaded only by `require_relative` or " \
        "`load`, and is in no gem, engine or autoloaded directory")
      expect(guide(file)).to include("still stored from their last `app/` or `lib/` on, so View Source can show your app's file of the same name")
    end

    it "names a config.root set to a symlink, and what to do, in #{file} (hardening-1-0-rc2/REQ-175)" do
      expect(guide(file)).to include("An engine's file outside `Rails.root`, when you set `config.root` to a symlink yourself. Set it to the real path")
    end
  end
end
