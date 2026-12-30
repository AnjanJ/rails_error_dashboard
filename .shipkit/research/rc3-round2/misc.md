# misc: items 10, 14, 15, 16 (at 5e1e4efa)

## Item 10 / T127: chaos ports
**Verdict: a free port per run, yes, but let the OS assign it, and stop killing by port. No lock.**

### Problem
- bin/pre-release-test uses 3096 (async, Phase F), 3098 (http, F then D), 3097 (api, P then D). bin/full-integration-test uses 3100 and 3101 the same way.
- Three places act on whoever holds the port: before the start (`lsof -ti | xargs kill -9`, lines 406, 710), after the stop (450, 741) and the EXIT trap (66).
- `lsof -ti :PORT` lists clients too. Probe: server 22245 and a plain TCP client 22279 were both listed; `-sTCP:LISTEN` listed only the server. So today's kill also hits another run's phase script, or a browser tab open on the port.
- By reading, not reproduced: wait_for_server accepts any server that answers /up on the port. If B replaces A's server between phases, A's assertions run against B's code, so a run could pass on the wrong code.
- CLAUDE.md's gotcha dates from Feb 2026 (fd6514d3), when `kill $!` killed only the subshell and Puma leaked. 0.16.0 (REQ-19) fixed that with `exec` + trap. With a fresh port, a leftover server is harmless to the next run.
- CI: test.yml runs full_host_conditions, ci.yml and upgrade-matrix.yml run full_upgrade; none of these starts a server. ci.yml also runs full-integration-test (one run per machine). lefthook pre-commit runs `all`: this is where runs collide.

### Alternatives
1. `rails server -p 0`, read the port from Puma's log. No gap between choosing and binding. CHOSEN.
2. Ruby binds :0, closes, passes the number. Simple, but another process can take the port in between.
3. Ruby binds :0 and hands Puma the socket (PUMA_INHERIT_0). No race, but depends on Puma's restart internals.
4. Range from the PID. Collides by modulo and with unrelated programs; still needs a busy check.
5. Lock in the shared git dir. Correct, but each waiting commit adds ~5 min per run ahead; no `flock` command on macOS (needs Ruby File#flock or lockf); doesn't protect unrelated programs on the port.
6. Keep ports, kill only own PIDs. Stops the killing, then the second run fails with EADDRINUSE.
7. Free port + lock. Only needed if parallel load breaks the timing assertions (below).

### Evidence
Two Rails 8.1.4.1 / Puma 8.2.1 production apps started at once with `-p 0`: ports 61850 and 61849, both /up 200. Killing app1's pid freed its port, app2 still 200. After both kills nothing was listening. Log line: `* Listening on http://0.0.0.0:61850`.

### Decision record
- Context: above.
- Decision: one `start_server app_dir` used by both run_http_* functions (and the same in full-integration-test):
  - truncate or use a fresh log per start (full_http starts two servers appending to one server.log, so an old "Listening" line would be read);
  - `exec bin/rails server -p 0`, keep `$!`;
  - wait, within SERVER_BOOT_TIMEOUT and while the pid lives, for `^\* Listening on http://.*:([0-9]+)$`, then poll /up as now;
  - pass PORT to the phases as now (all read ENV["PORT"]; no phase edits needed);
  - stop with `kill $pid; wait $pid`; the EXIT trap kills STARTED_PIDS, removing each pid once waited for. Delete every lsof line.
  - Per-run files: /tmp/red_chaos_*.log are shared too (a failure can print another run's log): move them under TEST_DIR. TEST_DIR is /tmp/..._$$ with `mkdir -p`; 23 old ones are on this machine, so a reused PID could reuse one: use mktemp -d.
  - Rewrite the CLAUDE.md gotcha and .claude/skills/chaos/SKILL.md line 65.
- Case for: nothing is shared, so nothing has to be coordinated; removes code.
- Case against: relies on Puma's log wording (a change fails loudly at the boot timeout). A run killed with SIGKILL leaves a server on a random port. Parallel runs load the machine, and three assertions are timed: M4 p99 < 5 ms, G10 snapshot < 10 ms, 50 errors < 5 s.
- I would reverse this (add alternative 5's lock) if M4, G10 or the 50-error check fails once in overlapping runs and passes alone.
- Test: two `full_http` runs at once in two worktrees both pass (fails today); a listener on 3098 survives a run.

## Items 14 and 15: separators
**Verdict: do both together, with RED's own number format. The per-call number_with_delimiter approach and Rails' :locale option are not the best.**

### How locale works now
- RED never sets I18n.locale. An around_action sets RailsErrorDashboard::Current.locale (session, then config, then "en"); red_t reads RED's PrivateBackend. application_controller.rb 163 rejects I18n.with_locale on purpose (#148).
- number_with_delimiter reads the host's I18n.locale through the host's backend.
- Specs pinning today's behaviour, all in spec/requests/errors_search_count_spec.rb: "uses the separator of the host's locale" (from 6c5460b0; its comment: RED leaves I18n.locale alone "and ships no number format of its own"), "says 1,000+ in every language" (96262d89) and "writes an exact total as 1,000 in every language". They record a limitation, not a requirement; all three must change.
- Live-update rows render during a capture, so by reading they take the locale of the host request that raised the error. Not measured.

### Probe results (number_probe_spec.rb, 5 examples, 0 failures, SQLite)
| Option | Result |
|---|---|
| number_with_delimiter(n, locale: :de), host lists only :en | raises I18n::InvalidLocale |
| same, :de allowed but no rails-i18n | "1,234" |
| I18n.with_locale(:de), host lists only :en | raises I18n::InvalidLocale |
| number_with_delimiter(n, delimiter: ".") | "1.234", but still calls the host's I18n backend each time |
| number_with_delimiter, host backend failing (e.g. translations in a database) | raises into the page |
| own grouping + RED's store | same grouping as Rails for 10 values; 5.4-7.9 us per call, Rails 9.0-10.2 |

### Alternatives
1. number_with_delimiter everywhere: host's locale, host's backend.
2. `:locale` option: raises or does nothing in ordinary hosts.
3. I18n.with_locale around the render: same raise, and changes the host's I18n state for host code run in the render.
4. Depend on rails-i18n: new runtime dependency (invariant 7), and still the host's backend.
5. Browser Intl.NumberFormat: nothing in emails, Slack, or without JS.
6. red_number with the delimiter in RED's locale files, plus formatted %{count}. CHOSEN.

### Decision record
- Decision:
  - `red.number.delimiter` in all 11 files: en ja zh-CN ","; de es it pt-BR "."; fr U+202F; pl ru uk U+00A0 (written as "\u202F" / "\u00A0"). Source: CLDR 48 via Node's Intl. rails-i18n uses a plain space for fr/pl/ru/uk, which can wrap mid-number.
  - `I18nStore.number(n, locale:)`: groups Integers, returns anything else as to_s, never raises. `red_number` in I18nHelper, Translation and the mailer helper.
  - PrivateBackend#interpolate formats an Integer `:count` only. The plural form is chosen before interpolation, so it still sees the number (ru 1021/1022/1025 gave three forms). This separates all 134 key entries using %{count} in en.yml, including flash messages, email subjects and the spike banner, with no call-site edits. Not other Integers: `%{id}` is used by 10 keys and "#1,234" would be wrong.
  - Replace the existing number_with_delimiter calls (views and errors_controller.rb 289), so one page has one separator.
  - `@pagy.info_tag` (15 pages) prints a raw total: a small helper calling Pagy::I18n.translate with separated from/to/count and the numeric count for item_name.
  - A static spec that fails when a view uses number_with_delimiter. A complete "no raw count" check isn't possible by grep; use a request spec with 1,234 on each listed page.
- Case for: independent of the host by construction; one place to change.
- Case against: RED owns 11 more strings and a grouping rule (3 digits; wrong for Hindi if ever shipped). es, it and pl usually write 1234 without a separator below 10,000 (CLDR); this always groups, as rails-i18n does.
- Not covered: decimals and percentages (12.5 stays "12.5" in German) and number_to_human_size, which still follow the host or nothing. Chart.js axis numbers follow the browser unless Chart.defaults.locale is set to RED's existing intl_locale: one line, worth adding.
- I would reverse this if RED takes on rails-i18n or ships a locale that doesn't group by three.

### Every unformatted count
The brief's five are part of a much larger set. Full lists from a script plus my filter: misc-raw-counts.txt (147 output expressions in 32 files) and misc-interpolated-counts.txt (72 lines passing counts to red_t/red_tp), in /tmp/red-research/misc/. Treat them as the worklist, not a proof of completeness.
- Fixed by count interpolation alone: misc-interpolated-counts.txt lines with `count:`.
- Need red_number, main ones: layout 1069; overview 83, 121, 282; analytics 51, 55, 346, 352, 354, 400, 443, 595; boot_errors 48, 56, 64, 76, 104; _sidebar_metadata 9; _timeline 64; _user_errors_table 37, 45; platform_comparison 77-85, 155-179, 222, 250, 254, 288; correlation 36-262; releases 54-219; user_impact 49, 57, 86; every *_health_summary, deprecations, n_plus_one, swallowed (47, 75), missing_translations, rack_attack, diagnostic_dumps; both digest emails.
- Also need it, passed under another name: show 65 and _pattern_insights 176 (`value: tag.strong(n)`), index 108 (`avg:`), overview 108 and 220, _pattern_insights 197, correlation 248 and 309, _error_info 98, digest `delta:`.
- Leave raw: index 459 (a JavaScript number), CSS widths, percentages, versions, ids, max_utilization.

## Item 16: causal wording (list and wording only)
### Describes cascades or co-occurrence: change
| Where | Now | Proposed |
|---|---|---|
| queries/error_cascades.rb 5 | what causes it, what it causes | which errors it often follows, which often follow it |
| same, 7-8 | one error leads to another within a time window. This helps identify root causes vs symptoms. | one error often follows another within 60 seconds. A sequence in time, not a cause: a lead to check. |
| same, 12, 13 | Errors that cause this one / this one causes | Errors this one often follows / Errors that often follow this one |
| same, 40, 57 | Errors that cause this error / caused by this error | Errors this error follows (it is the child) / Errors that follow this error (it is the parent) |
| queries/co_occurring_errors.rb 9 | Cascading failures (one error causes another) | Cascades (one error often follows another) |
| services/cascade_detector.rb 8 | indicating a causal relationship | a sequence in time, which may or may not be cause and effect |
| same, 16 | % of time parent leads to child | share of the parent's occurrences the child followed (match T115's final definition) |
| models/error_log.rb 66, 69 | errors that cause this error / this error causes | errors this one follows / errors that follow this one |
| same, 441 | what causes this error, what this error causes | errors this one often follows, and errors that often follow it |
| models/cascade_pattern.rb 4, 6 | one error causes another / a causal relationship | one error often follows another / a sequence in time, not proof of a cause |
| same, 9-11 | the DatabaseConnectionError example, "causing NoMethodError" | keep the example, ending: "and NoMethodError follows" |
| same, 13, 14 | (potential cause) / (potential effect) | drop both |
| same, 17 | Likelihood that parent causes child | How often the child followed, as a share of the parent's occurrences (T115) |
| **install template initializer.rb 333** (not in the brief; written into users' apps) | Identify error chains (A causes B causes C) | Find errors that often follow another within 60 seconds |
| ERROR_CORRELATION.md 258 | cascading errors (one error causes another) | errors that affect the same users (one may lead to the other) |
| same, 286 | suggesting shared root causes or triggers | which can point to a shared cause |
| same, 318, 320 | Likely shared root cause: database issues trigger NoMethodError / Both probably caused by | Possible shared cause: check whether database issues come first / Check for network problems behind both |
| same, 366-370 | Identify Cascading Failures; Database issues cause cache to fail; Fix database to resolve both | Find Errors That Rise Together; The cache may depend on the database; Check the database first |
| same, 383 | Nightly backup job causing resource contention | Check what runs then, such as a nightly backup |
| same, 523-527 | triggers / causes / leads to; Fix DatabaseError to resolve all | One explanation to check: all three depend on the database. Fix DatabaseError first, then see whether the others drop. |
| same, 688, 698 | That's likely your root cause / is caused by ExternalAPI issues | Check that first / check ExternalAPI first |
| OCCURRENCE_PATTERNS.md 361 | One error triggers many others | Several errors follow one another |
| FEATURES.md 708 | a failing job queue often causes cascading errors | a failing job queue can lead to other errors |
| ADVANCED_ERROR_GROUPING.md 370 | Can you fix parent errors to prevent children? | Do the child errors stop when the parent is fixed? |

Each docs line has a copy: _features/error-correlation.md, occurrence-patterns.md, advanced-error-grouping.md (same line numbers for the listed lines grep showed), _getting_started/features.md 708.

`recommendation_cascades` ("Investigate: Cascading failures from related errors") is a lead, not a claim; mildest case. Proposed: en "Errors that often follow one another"; de "Fehler, die oft aufeinander folgen"; es "Errores que suelen sucederse unos a otros"; fr "Les erreurs qui se suivent souvent"; it "Errori che spesso si susseguono"; pt-BR "Erros que costumam ocorrer em sequência"; pl "Błędy, które często następują po sobie"; ru "Ошибки, которые часто следуют друг за другом"; uk "Помилки, які часто йдуть одна за одною"; ja "続けて発生することが多いエラー"; zh-CN "经常相继出现的错误". My translations, not checked by a native speaker. ru, zh-CN, pl and ja are the ones that state cause today ("из-за", "引发", "wynikające z", "による").

### Genuinely causal: keep
- Ruby's exception cause: exception_cause, cause_chain, CauseChainExtractor, crash_capture, log_error, formatters, "Caused by:" strings, FEATURES.md 1309-1310.
- Things RED or the host does: "trigger" for notifications, callbacks, jobs, PagerDuty's API value, baseline alerts, DOM events; error_reporter.rb 28 and 72, log_error.rb 894 and 1183, engine.rb 107, event_volume.rb 153, error_occurrence.rb 7, llm_health_summary.rb 11.
- "Root cause" as the reader's goal (GLOSSARY 99 and 164, AI prompt, use-case headings), and the **Cause**: lines in troubleshooting sections.
- Already right: en.yml 682, README 474, CONFIGURATION 907, ADVANCED_ERROR_GROUPING 36 and 196, FEATURES 1254.

### Decision
Rule: a cascade "often follows"; only Ruby's exception cause "causes". Do it with T120, which edits the same files, after T115 fixes what probability means. Add a docs spec rejecting "causes another", "A causes B" and "causal relationship" in lib, app and docs. Reverse if the detector ever tests more than order in time.

## Not run
bin/pre-release-test (as told), so the port design is proven on small apps, not in the script. No PostgreSQL needed; no database created.
