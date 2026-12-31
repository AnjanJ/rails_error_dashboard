# T139 / REQ-147: groups that change on every deploy, and stored deploy paths (2026-12-31)

Status: research done, no product code changed. The choice is the maintainer's, before 1.0.0 freezes the recipe.
Measured on 2a744282 with prototypes, on SQLite and Ruby 3.4.5. Probes: `/tmp/t139` (`proto.rb` has every option;
`matrix2.log` and `matrix3.log` have the grouping numbers; ignore `matrix.log`'s "next deploy" column, which went back to a
directory that already had rows).

## Reproduction

A Rails 8.1.4.1 app in production mode, real `LogError.call`, one database shared by the releases. Rails.root is
`<release>/apps/web`; beside it are `engines/bill` and `libs/paylib` (path gems), `scripts/` and `lib/`. Six errors:
five outside Rails.root, one control inside.

| Error | releases/20261230101010 | releases/20261231101010 | Stored first frame |
|---|---|---|---|
| engine lib/ | e54b1cf749aca949 | 480db873576d3e2c | `lib/bill/invoicer.rb` |
| engine app/ | 04a6635d1d78bbdb | ed3e5e688211bbb5 | `app/models/bill/charge.rb` |
| path gem | 40d0fa89d6216df6 | b067a3d6b894580e | `lib/paylib.rb` |
| scripts/ | 1b07427d70440c40 | b1e8c0b81352b682 | `/private/tmp/.../releases/<ts>/scripts/nightly.rb` |
| release's lib/ | 66e674c427db8c4f | 50598dc10ef2c5e1 | `lib/sync.rb` |
| Rails.root's lib/ (control) | c007197672663ef9 | the same, occurrence 2 | `lib/sync.rb` |

- 5 of 6 open a new group on every deploy. The rc.1 fallback doesn't help: its hash holds the full path too.
- **Who is hit:** only an app whose Rails.root is below the release directory (a monorepo). With the app at the release's
  root and engines inside it (the usual Capistrano shape) both engine errors kept one group across two releases.
- **Stored frames have two faults.** `scripts/` (and an engine's `config/`) keep the deploy path. `lib/` and `app/`
  frames lose the engine's name instead (`BacktraceProcessor`'s `/app/` and `/lib/` rules), so the release's
  `lib/sync.rb` is stored as the host's. Asked for `lib/sync.rb`, `SourceCodeReader` returned the host's file: View Source can
  show the wrong code today.

## Options

New groups out of 6. cap = `releases/<timestamp>`, mina = `releases/<n>`, sha = `app-<commit>`, fixed = one path for every
deploy (Docker, Kamal, Heroku).

| Option | Every later deploy: cap / mina / sha | On upgrade, fixed path | False merges | v2 identity, µs | Stored frame |
|---|---|---|---|---|---|
| 0. Nothing; document `custom_fingerprint` | 5 / 5 / 5 | 0 | 0 | 2.1 | as above |
| 1. Under the `releases/<name>/` in Rails.root, relative to Rails.root | 0 / 0 / **5** | 0 | 0 | 2.8 | `../../engines/bill/lib/...` |
| 1b. The same, relative to the release | 0 / 0 / **5** | 0 | **1** | 2.3 to 2.5 (none: 2.0 to 2.2) | `engines/bill/lib/...` |
| **2. Option 1, and a directory named by a timestamp or a commit** | 0 / 0 / 0 | 0 | 0 | 2.8 to 2.9 | as option 1 |
| 3. Timestamp segment -> `*` | 0 / **5** / **5** | 0 | 0 here | 2.6 to 2.8 | full path with `*` |
| 4. Path gem's name + path in it | **2 / 2 / 2** | **3** | 0 | 2.8 to 2.9 | `bill/lib/...`; scripts/ unchanged |
| 5. Relative to Bundler.root (Gemfile in apps/web) | **5 / 5 / 5** | 0 | 0 | 11.5 to 12.0 (not cached) | unchanged |
| 6. Relative to Rails.root from any shared ancestor | 0 / 0 / 0 | **5** | 0 | 3.1 to 3.4 | as option 1 |
| 7. A setting listing the roots, basename kept | 0 / 0 / 0 | **4** once set | **1** | 43 to 46 (not cached) | `bill/lib/...` |

- **The upgrade itself.** On cap, mina and sha the upgrade is a deploy, so today's 5 groups are lost to it whatever is
  chosen (4 with 1b and 7 on cap, where the fifth is the false merge). No option makes it worse for a live capture.
- **rc.1 and older rows.** On a fixed path every option found all 6 through the rc.1 fallback. The "fixed" column is
  rows written by rc.2 or later.
- **Live and text agree** (T141) in every run, 6 of 6.
- **Cost.** The storm gate's per-event key is unchanged (0.7 to 0.8 µs, all options). Option 2 adds about 0.7 µs to an
  identity, and about 5 µs (33 -> 38) to storing 50 lines with 5 outside the root. Options 5 and 7 call `realpath` on every
  capture in the prototype; cached, they should cost what the others do (not measured).
- **The false merge** is `<release>/lib/sync.rb` with `<Rails.root>/lib/sync.rb`. The `../../` form can't collide.
  Option 3 would also merge dated folders (`/data/20260101/x.rb`); by reading, not measured.
- **Option 5** works only if the Gemfile is at the release's root; then it is option 1b.
- **Option 6 reaches past monorepos.** An error with only gem frames is identified by its binstub, and
  `<app>/shared/bundle/ruby/3.4.0/bin/rake`, stable across deploys today, changed hash (3d5d8b9ea00e2031 ->
  28f05488fe3489eb). Options 1 and 2 left it alone.
- **Option 0:** `custom_fingerprint` replaces the whole recipe, so the host has to rebuild the message
  normalisation and frame choice for one path. It can't fix the stored frame.

### The app-<sha> gap

Option 1 knows a release directory only by its parent's name, so `app-1a2b3c4d/apps/web` still splits 5 of 6 on every
deploy. Option 2 takes the outermost directory above Rails.root that is a child of `releases/`, or whose name has a
12 to 14 digit timestamp or a 7 to 40 character commit id (hex, with a digit and a letter). Checked by name:

| Found | Not found |
|---|---|
| `releases/<ts>`, `releases/12`, `app-1a2b3c4d`, `20261230101010-1a2b3c4` | `build-412`, `blue`, `v1.2.3`, a Nix store hash, `/app`, `/usr/src/app`, `shop-2024`, `facade`, `12345678` |

- A miss is today's behaviour. A wrong hit (`/home/ab12cd34/`) costs one regroup and never a merge.
- A 7-character commit id that is all digits is missed: (10/16)^7, about 3.7% of deploys, and each such deploy splits.
  Counting any run of 7 or more digits closes it and makes `12345678` a hit. Recommended; not prototyped.
- Names still missed (`build-412`, blue/green, Nix) can get an opt-in setting inside 1.x: it changes nothing for a host
  that doesn't set it. Only option 6 covers them with no setting.

## How the readers treat a `../../` frame

| Reader | `../../engines/bill/lib/...` | `../../scripts/nightly.rb` | Against today |
|---|---|---|---|
| Category | app | ruby_core | same |
| Short path | `lib/bill/invoicer.rb` | `../../scripts/nightly.rb` | the engine's name still lost |
| View Source | "Invalid or unsafe file path" | the same | no wrong file any more, but no source either |
| Repository link | `blob/abc/lib/bill/invoicer.rb` (wrong) | `blob/abc/../../scripts/nightly.rb` (wrong) | wrong today too |

So the fix needs reader work, or it leaves known gaps: a `../` frame is the app's; its short path keeps the engine; View
Source may read inside the release directory; the link drops the `../`. The link is then right for an engine when the
repository's root is the release. An app frame's link lacks `apps/web/` in a monorepo today, which is a separate gap (by reading).

## Crash import

Real `build_crash_data` and `import!`, written in one release and imported in another:

| Frame | Today | Option 2 |
|---|---|---|
| engine app/ | one group (f841896568d46a1b) | the same group |
| engine lib/ | one group (ee03134090d0ce63) | **new group once** (d7cfdc648d9938b9), then stable |
| scripts/ | a new group every deploy | new once (ddd04f179c879c7d), then stable |

- The release directory must come from the crash file's `root`, not the importing process's.
- The engine `lib/` regroup is the one place option 2 costs a group a deploy wouldn't. It is avoidable: hash
  the crash's old short form for `/lib/` frames and store the new one. Not prototyped.

## Recommendation

**Option 2**, for the identity and for stored frames, with the reader work above. It is the only option that measured 0 on all
three deploy layouts, 0 regrouped on a fixed path and 0 false merges. Its price is a naming rule, where option 6 needs none but
regroups fixed-path hosts and binstub-only errors. Settle it before 1.0.0: `docs/PUBLIC_API.md` promises no 1.x release
changes the recipe.

**Reverse if** an issue shows a host whose release directory changes per deploy under a name the rule misses: add the
opt-in setting on the first, and go to option 6 in 2.0 on the third. Also reverse if any fixed-path install's live hash
changes on the upgrade that ships this.

## Other gems, read in source

- **sentry-ruby 7.3.0** `lib/sentry/utils/filename_cache.rb:13-46`: strips `project_root` for in-app frames, else the longest
  `$LOAD_PATH` entry; `project_root` is Rails.root (sentry-rails `railtie.rb:87`). A path gem's `lib/` frame thus becomes
  `bill/invoicer.rb`, free of the deploy path; a `scripts/` frame not on the load path stays absolute. `abs_path` is still
  sent whole (`interfaces/stacktrace.rb`).
- **honeybadger 6.10.3** `lib/honeybadger/notice.rb:168-187`: replaces `Gem.path` with `[GEM_ROOT]` and `config.root` with
  `[PROJECT_ROOT]`; other paths stay.
- **bugsnag 6.30.0** `lib/bugsnag/stacktrace.rb:34-54`: `File.realpath`, then strips `project_root` and `Gem.path`; other
  paths stay.
- None looks for a release directory. How their servers group wasn't checked.

## Also found

- **Deploy window, async.** A backtrace queued by the previous release and stored by a worker on the new one is shortened
  against the new root: `config/x.rb` was stored as `<old release>/apps/web/config/x.rb`, under every option (with option 6 as
  `../../../<old ts>/...`). It hits ordinary Capistrano apps too. The identity travels with the job, so grouping holds. Fix:
  send the root with the job, as REQ-86 does for crash files. Simulated through `shorten_gem_path`, not through a real queue.
- `/gems/` in a release (`releases/<ts>/gems/pay`) makes a path gem's frames a gem's, so its caller is hashed (by reading).

## Questions for the maintainer

1. Option 2, or option 6 (no naming rule; rc.2+ hosts on a fixed path with code outside Rails.root, and binstub-only errors under a shared ancestor, regroup once)?
2. Is the reader work part of REQ-147, before 1.0.0? Recommended: yes.
3. Engine `lib/` crashes: keep their groups by hashing the old form? Recommended: yes.
4. Add a requirement for the async deploy window? Recommended: yes, before 1.0.0.
5. The opt-in setting for other names: now, or on the first report? Recommended: on the first report.

## Not verified

PostgreSQL and MySQL (the change is in path strings, before the database), Rubies other than 3.4.5, a real Capistrano or
Mina deploy, a real queue across a deploy, storm flushes with an option on, Windows paths.
