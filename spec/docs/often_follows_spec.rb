# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-129. A cascade is one error often following another. The
# initializer the generator writes said "A causes B causes C", and guides,
# comments and locale strings said the like. Only Ruby's exception cause is a
# cause. jekyll_copies_spec keeps the site's copies equal to the docs/ pages.
RSpec.describe "A cascade is one error often following another, everywhere RED says so" do
  root = RailsErrorDashboard::Engine.root

  # Ways of saying one error causes another. "Caused by:" for Ruby's exception
  # cause, and a trigger for a notification or a job, match none of them.
  claims = [
    /\b[Cc]aus(es|ing) (another|others|child|the child|[A-Z]\w*Error)\b/,
    /\b[A-Z] causes [A-Z]\b/,
    /\bcausal(ity)?\b/i,
    /\berrors? (that )?causes? (this|it)\b/i,
    /\bthis (error|one) causes\b/i,
    /\bwhat causes (it|this error)\b/i,
    /\bcaused by (this|target|the parent|the earlier|\w*API)\b/i,
    /\bpotential (cause|effect)\b/i,
    /\b[Ll]eads? to (another|child|the child|[A-Z]\w*Error)\b/,
    /\b[Tt]riggers? (another|others|many others|[A-Z]\w*Error)\b/,
    /\bissues cause\b/i,
    /\bcascading (failure|error)s?\b/i
  ]
  files = Dir[root.join("{lib,app,docs,_getting_started,_guides,_features,_reference}/**/*.{rb,erb,rake,md}")] +
    %w[README.md index.md].map { |name| root.join(name).to_s }

  # A comment or a paragraph wraps, so a claim is looked for across lines too.
  claims_in = lambda do |text|
    flat = text.gsub(/\s*\n[ \t]*(#(?!#)[ \t]*)?/, " ")
    claims.filter_map { |claim| flat[claim] }
  end

  it "recognises each of the old wordings, and leaves Ruby's exception cause alone (hardening-1-0-rc2/REQ-129)" do
    old = [
      "one error causes another", "A causes B causes C", "a causal relationship", "errors that cause this error",
      "errors this error causes", "what causes it", "Errors caused by this error", "(potential effect)",
      "% of time parent leads to child", "One error triggers many others", "DatabaseError leads to TimeoutError",
      "Database issues cause cache to fail", "Cascading failures", "is caused by ExternalAPI issues",
      "  # one error\n  # causes another"
    ]
    expect(old.select { |text| claims_in.call(text).empty? }).to be_empty

    kept = "caused by: SocketError: Connection refused. The exit is caused by an unhandled exception. " \
      "It triggers a notification. A sequence in time, not a cause."
    expect(claims_in.call(kept)).to be_empty
  end

  it "says nowhere in the code or the guides that one error causes another (hardening-1-0-rc2/REQ-129)" do
    expect(files.size).to be > 300
    expect(files).to include(root.join("lib/generators/rails_error_dashboard/install/templates/initializer.rb").to_s)

    found = files.sort.filter_map do |file|
      claimed = claims_in.call(File.read(file))
      "#{Pathname(file).relative_path_from(root)}: #{claimed.join(' | ')}" if claimed.any?
    end
    expect(found).to be_empty, "a cascade \"often follows\"; it isn't a cause:\n#{found.join("\n")}"
  end

  it "tells a new app so in its initializer, with the detector's window (hardening-1-0-rc2/REQ-129)" do
    template = root.join("lib/generators/rails_error_dashboard/install/templates/initializer.rb").read
    comment = template[/# Error Cascade Detection - ENABLED\n(.*?)^\s*config\./m, 1].to_s
    window = RailsErrorDashboard::Services::CascadeDetector::DETECTION_WINDOW.to_i

    expect(comment).to include("Find errors that often follow another within #{window} seconds")
  end

  # Each language's stem for following, and its words for a cause or for a
  # failure that spreads.
  words = {
    "en" => [ /often follow/, /caus|cascading|chain/i ],
    "de" => [ /oft aufeinander folgen/, /ursach|ausgelöst|Folgefehler|Fehlerkette/i ],
    "es" => [ /suelen sucederse/, /causa|provoca|en cascada|a partir de|cadena/i ],
    "fr" => [ /se suivent souvent/, /cause|provoqu|en cascade|issues d|chaîne/i ],
    "it" => [ /spesso si susseguono/, /causa|a cascata|catene/i ],
    "ja" => [ /続けて発生することが多い/, /原因|による|連鎖/ ],
    "pl" => [ /często następują po sobie/, /przyczyn|wynikając|kaskadow|łańcuch/i ],
    "pt-BR" => [ /costumam ocorrer em sequência/, /causa|em cascata|a partir de|cadeia/i ],
    "ru" => [ /часто следуют друг за другом/, /причин|из-за|каскадн|цепочк/i ],
    "uk" => [ /часто йдуть одна за одною/, /причин|через|каскадн|ланцюг/i ],
    "zh-CN" => [ /经常相继出现/, /引发|导致|级联|错误链/ ]
  }
  keys = %w[red.errors.patterns.bursts_hint red.errors.patterns.recommendation_cascades
            red.settings.options.enable_error_cascades]

  it "covers every language the dashboard ships (hardening-1-0-rc2/REQ-129)" do
    expect(words.keys).to match_array(RailsErrorDashboard::I18nStore.available_locales.map(&:to_s))
  end

  words.each do |locale, (follows, cause)|
    it "says so in #{locale} (hardening-1-0-rc2/REQ-129)" do
      keys.each do |key|
        text = RailsErrorDashboard::I18nStore.translate(key, locale: locale)
        expect(text).to match(follows), "#{locale} #{key}: #{text}"
        expect(text).not_to match(cause), "#{locale} #{key}: #{text}"
      end
    end
  end
end
