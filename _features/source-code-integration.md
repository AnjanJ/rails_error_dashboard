---
layout: default
title: "Source Code Integration Feature"
order: 3
---

# Source Code Integration

On an error's page, RED can show the source code around each line of your app in the backtrace,
who last changed that line (git blame), and a link to the same line in your repository. It is off by
default.

1. [What you get](#what-you-get)
2. [Setting it up](#setting-it-up)
3. [Configuration reference](#configuration-reference)
4. [How it works](#how-it-works)
5. [Security](#security)
6. [Syntax highlighting](#syntax-highlighting)
7. [Troubleshooting](#troubleshooting)

---

## What you get

In the backtrace on an error's page, each line from your app's `app/`, `lib/`, `config/` and `db/`
directories gets a **View Source** button. Lines from gems (including a gem's own `app/` directory,
such as Devise's), Rails and Ruby don't, and neither does a backtrace a client sent through
`ManualErrorReporter` (see [Security](#security)). The button opens a viewer with:

- **The code around the line**: 5 lines before and after by default, with syntax highlighting and
  the failing line highlighted. The rows carry the file's own line numbers.
- **Git blame**, if you turn it on: the author of the last change to that line, how long ago it was,
  and its commit message.
- **A link to your repository**, if you set its URL: a **View Source** button with an external-link
  icon that opens the line on GitHub, GitLab, Bitbucket, Codeberg, Gitea or Forgejo. Its tooltip
  names the host, for example "View on GitHub" or "View on Codeberg".

The code comes from the file on your server as it is now. After a deploy that changed the file, the
viewer shows the new code, not what ran when the error happened. The repository link can point at
the code as it was; see [Which commit the links use](#which-commit-the-links-use).

With source code integration on, two other features use it:

- **Copy for LLM** on an error's page, and **AI help**, add a few lines of source around the first
  three backtrace lines outside gems and Ruby. AI help sends that text to your configured LLM
  provider. Both read the files each time, without the cache, under the same
  [file rules](#security) as the viewer.
- **Line coverage**: with `enable_coverage_tracking`, the viewer can mark which lines ran.

---

## Setting it up

### Step 1: the source viewer

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_source_code_integration = true
end
```

Restart the app. Then open an error whose backtrace goes through your code, and click **View
Source** next to one of your app's lines.

RED reads the file at the path in the backtrace, starting from your app's root (`Rails.root`). It
also reads a file beside the app in the same [release directory](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/PUBLIC_API.md#grouping), such as a
monorepo's engine, stored as `../../engines/...`, and, from 1.0.0-rc.3, a file of an engine or a path gem
the process loaded from anywhere else outside `Rails.root`. The file has to exist there on the server that
shows the dashboard, and it has to be a source file: Ruby anywhere in the app, or a view template under an
`app/` directory (see [Security](#security)).

Two kinds of file are still stored from their last `app/` or `lib/` on, so View Source can show your
app's file of the same name instead:

- Code outside `Rails.root` and its release directory that is loaded only by `require_relative` or
  `load`, and is in no gem, engine or autoloaded directory.
- An engine's file outside `Rails.root`, when you set `config.root` to a symlink yourself. Set it to the
  real path.

### Step 2: git blame

```ruby
config.enable_git_blame = true
```

Blame runs `git blame` on the server, so it needs:

- `git` installed on the server;
- the app's `.git` directory in the deployed app's root. Most Docker images and Capistrano releases
  don't include it, and there blame shows nothing;
- the file committed.

### Step 3: repository links

```ruby
config.git_repository_url = ENV["GIT_REPOSITORY_URL"] # e.g. "https://github.com/myorg/myapp"
```

`git_repository_url` reads `GIT_REPOSITORY_URL` by default, so setting that variable is enough.
RED links only `http` and `https` URLs. It removes a trailing `.git`, then a trailing `/`, so
`https://github.com/org/app.git/` keeps its `.git`; leave the slash off.

RED knows the repository host from the URL's host name:

| Host | Link format |
|---|---|
| `github.com` (and `*.github.com`) | `https://github.com/org/app/blob/<ref>/app/models/user.rb#L42` |
| `gitlab.com`, or a host containing `gitlab.` | `https://gitlab.com/org/app/-/blob/<ref>/app/models/user.rb#L42` |
| `bitbucket.org`, or a host containing `bitbucket.` | `https://bitbucket.org/org/app/src/<ref>/app/models/user.rb#lines-42` |
| `codeberg.org`, or a host containing `gitea.` or `forgejo.` | `https://codeberg.org/org/app/src/commit/<sha>/app/models/user.rb#L42` (`src/branch/<name>` for a branch) |

Any other host, such as GitHub Enterprise at `github.example.com` or `git.example.com`, gets no
link.

The path in the link is the frame's path relative to `Rails.root`. For a path RED stored relative
(frames under `Rails.root` are stored that way), the link starts at the first `app/`, `lib/`,
`config/`, `db/`, `spec/` or `test/` directory in it; for an absolute path from elsewhere, at the
last one. For a frame beside the app in its [release directory](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/PUBLIC_API.md#grouping), stored as
`../../engines/bill/lib/bill.rb`, the link is the path without the `../`, which is right when a deploy
checks the whole repository out there. So it is for an engine beside the app on any other path. An engine
gets no link when it shares no directory with the app, when a `.git` shows that the app's repository
doesn't hold it, or when it has a release directory of its own. For the app's own files, the link
matches the repository only when the Rails app is at the repository's root. An app in a subdirectory of
its repository gets links that 404.

### Which commit the links use

`config.git_branch_strategy` picks the `<ref>` in each link:

| Strategy | The link points at |
|---|---|
| `:commit_sha` (the default) | The commit RED recorded for the error when it first happened |
| `:current_branch` | The commit the app is running: `config.git_sha`, then `GIT_SHA`, `HEROKU_SLUG_COMMIT` or `RENDER_GIT_COMMIT`, then the `.git` HEAD read once at boot. No `git` command runs while a page renders |
| `:main` | The `main` branch |

When there is no commit to use, the link points at `main`. There is no setting for another branch
name, so a repository whose default branch is `master` gets links that 404 unless a commit is
known.

For `:commit_sha`, RED records each new error's commit from, in order: `config.git_sha`, the
`GIT_SHA` environment variable (which is also `git_sha`'s default), `HEROKU_SLUG_COMMIT`,
`RENDER_GIT_COMMIT`, and the commit in the app's `.git` directory. So on Heroku (with dyno metadata
on) and Render there is nothing to set. Elsewhere, set `GIT_SHA` at deploy time:

- **Docker:** pass it at build time and keep it in the image:

  ```dockerfile
  ARG GIT_SHA
  ENV GIT_SHA=$GIT_SHA
  ```

  `docker build --build-arg GIT_SHA=$(git rev-parse HEAD) .`
- **Kamal:** add `GIT_SHA` to `env:` in `config/deploy.yml`, or bake it into the image as above.
- **Heroku:** `heroku labs:enable runtime-dyno-metadata` sets `HEROKU_SLUG_COMMIT`, which RED reads.
- **systemd or Capistrano:** set `GIT_SHA` in the environment the app server starts with (for
  example `Environment=GIT_SHA=...` in the unit). A line added to `~/.bashrc` doesn't reach it.

An error keeps the commit from its first occurrence. Occurrences after a later deploy don't change
it.

### Check it works

```bash
bin/rails runner 'c = RailsErrorDashboard.configuration; p [ c.enable_source_code_integration, c.git_repository_url, c.git_branch_strategy, ENV["GIT_SHA"] ]'
```

Then trigger an error in one of your controllers, open it in the dashboard, and click **View
Source** on the controller's line.

---

## Configuration reference

| Option | Default | |
|---|---|---|
| `enable_source_code_integration` | `false` | Turns on the viewer, blame and links |
| `source_code_context_lines` | `5` | Lines shown before and after the error line. At least 1, at most 50 |
| `enable_git_blame` | `false` | Shows blame. Needs `enable_source_code_integration` |
| `git_repository_url` | `ENV["GIT_REPOSITORY_URL"]` | Your repository's web URL. Also used by issue tracking |
| `git_branch_strategy` | `:commit_sha` | `:commit_sha`, `:current_branch` or `:main`, as a Symbol or String. Any other value logs a warning at boot and links to `main` |
| `git_sha` | `ENV["GIT_SHA"]` | The deployed commit |
| `source_code_cache_ttl` | `3600` | Seconds RED caches each line's source and blame, and an error page's details section |
| `only_show_app_code_source` | `true` | Refuses to read files under `/gems/`, `/vendor/bundle/`, `/vendor/ruby/` or `/.bundle/` |

Environment variables RED reads for this feature: `GIT_REPOSITORY_URL`, `GIT_SHA`,
`HEROKU_SLUG_COMMIT` and `RENDER_GIT_COMMIT`.

A setup for production, with the variables set by your deploy:

```ruby
RailsErrorDashboard.configure do |config|
  config.enable_source_code_integration = true
  config.enable_git_blame = false # most production images have no .git
  config.git_branch_strategy = :commit_sha
end
```

---

## How it works

- **When:** when an error's page is rendered, RED reads the code for every app line in the
  backtrace, runs blame for each if it is on, and builds each link. The viewers start closed, but
  the work is already done. On a long backtrace, the first view of an error can take a moment.
- **Caching:** each line's source and blame are cached in `Rails.cache` for
  `source_code_cache_ttl` seconds, keyed by the file and line number (`source_code/<RED
  version>/<file>/<line>` and `git_blame/<file>/<line>`). Errors that share a line share the cache
  entry.
- **The page is cached too.** Where fragment caching is on, as it is in production, the error's
  details section, with its backtrace, viewers, blame and links, is cached for
  `source_code_cache_ttl` seconds, and until the error changes (it happens again, or its status,
  assignee or priority changes). Its key includes RED's version and `enable_source_code_integration`,
  `enable_git_blame`, `only_show_app_code_source`, `git_repository_url` and `git_branch_strategy`, so
  changing one of those, or upgrading RED, shows the new result at once. Other changes, such as
  `source_code_context_lines` or an edited file, show on an error you have already opened when its
  cache entries expire. While coverage tracking is active, the section isn't cached. See
  [Clearing the cache](#clearing-the-cache).
- **Reading:** RED reads only the lines it shows, from the file at the backtrace path relative to
  `Rails.root`.
- **Blame:** `git blame -L <line>,<line> --porcelain -- <file>`, run in `Rails.root`, with a 5-second
  timeout.

---

## Security

Anyone who can log in to the dashboard can read the code it shows and the authors' names from blame.
RED limits what it reads:

- Only files under your app's directory (`Rails.root`), checked with the trailing separator, so a
  directory beside it whose name starts the same way (`/app-old` next to `/app`) is outside. When
  `Rails.root` is below a [release directory](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/PUBLIC_API.md#grouping), files in that directory too, by
  the same rules. So too the directories outside it that the process loaded code from: engines, gems with a
  `path:` in the `Gemfile` and autoloaded directories, but not installed gems. No path containing `..`,
  except the leading `../` RED stores for those files.
- Only source files: Ruby (`.rb`, `.rake`, `.ru`) anywhere under `Rails.root`, and view templates
  (`.erb`, `.haml`, `.slim`, `.builder`, `.jbuilder`) only under an `app/` directory (`app/views`,
  `app/components`, an engine's `app/`). Nothing under a dot directory such as `.git/` or `.bundle/`.
  So `config/*.yml`, `config/database.yml.erb`, logs, `Gemfile` and `.env` are never shown.
- Never files whose path matches `.env`, `secrets.yml`, `credentials.yml`, `database.yml`,
  `master.key`, `private_key`, `.pem` or `.key`.
- No files over 10 MB, and no binary files (a NUL byte in the first 8 KB).
- With `only_show_app_code_source` (the default), nothing in a gem's own directory
  (`gems/<name>-<version>/`), `vendor/bundle/`, `vendor/ruby/` or `.bundle/`. A gem of yours in the
  app's `gems/` folder, without a version in its directory's name, is shown.
- `git blame` runs with an argument list, not through a shell, with `--` before the file name.
- Repository links are built only from `http` and `https` URLs.

RED only reads files. It never writes to your app's directory.

The file paths come from the stored backtrace. An error reported with `ManualErrorReporter` carries
the backtrace your client sent, which describes code that ran on the client. Since 0.16.0 RED
records where each backtrace came from, and for one a client sent it reads no file at all:

- no **View Source** button, and so no git blame, on the error's page, which says instead that the
  frames came from a client report
- no source snippets in **Copy for LLM** or in the context sent to **AI help**

This follows the backtrace the page shows. When a later server capture of the same error replaces a
client's one-line backtrace with its full one, the page gets View Source again; a client's full
backtrace is never replaced. RED's own captures (the middleware, `Rails.error`, jobs, crash
import) are unchanged.

RED can't tell which errors recorded before 0.16.0 came from a client, so those still get View
Source. Before 0.16.0, a client report could point the viewer at any Ruby file or view template in
your app, and before 0.15.0 at other files too: see
[GHSA-q7r3-w7p3-95h5](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-q7r3-w7p3-95h5).
Keep secrets out of Ruby source either way; use Rails credentials or environment variables.

---

## Syntax highlighting

The dashboard highlights code in the browser with highlight.js 11.9.0 (its common build, which has
36 languages), loaded from the jsDelivr CDN; RED numbers the lines itself. The language comes from the
file's extension; files RED has no mapping for are shown as plain text. ERB templates have no
grammar in that build, so a view's lines appear with line numbers but no colors.

The viewer needs JavaScript: it opens with Bootstrap's collapse, and the line numbers and the
highlighted error line are added in the browser. The colors are RED's own, in both light and dark
mode.

### With a Content Security Policy

The dashboard's pages load scripts and stylesheets from `cdn.jsdelivr.net` and fonts from Google
Fonts, and use inline styles. When you have a nonce generator, RED adds your nonce to its inline
scripts and its `<style>` blocks. On the dashboard's own pages it adds
`style-src-attr 'unsafe-inline'` to that request's copy of your policy, for its inline style
attributes; your other pages keep your policy as it is, and with no policy RED adds none. A policy
that allows the dashboard:

```ruby
# config/initializers/content_security_policy.rb
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.default_src :self
    policy.script_src  :self, "https://cdn.jsdelivr.net"
    policy.style_src   :self, "https://cdn.jsdelivr.net", "https://fonts.googleapis.com"
    policy.font_src    :self, :data, "https://cdn.jsdelivr.net", "https://fonts.gstatic.com"
    policy.img_src     :self, :data, :https # issue trackers' avatars
  end
  config.content_security_policy_nonce_generator = ->(request) { SecureRandom.base64(16) }
  config.content_security_policy_nonce_directives = %w[script-src style-src]
end
```

RED takes the nonce from Rails (`content_security_policy_nonce`). A header that another tool writes,
a gem or a proxy, gets neither the nonce nor the `style-src-attr` addition.

---

## Troubleshooting

### Source code not showing

- **No View Source button:** check `enable_source_code_integration` is on, and restart the app.
  Only lines in your app's `app/`, `lib/`, `config/` and `db/` get the button. A backtrace a client
  sent through `ManualErrorReporter` never gets it; the page says so (see [Security](#security)).
- **"Could not read source: File not found or not readable":** the file isn't at
  `Rails.root` plus the backtrace path on the server showing the dashboard. A file deleted or moved
  since the error happened shows this too.
- **"Could not read source: Invalid or unsafe file path":** the path is outside `Rails.root` and
  its release directory and isn't in an engine or path gem this process loaded, has `..` after its start,
  isn't a Ruby file or a view template under `app/`, is under a dot directory, matches a sensitive-file pattern, or is gem or vendor code (see
  [Security](#security)).
- **"File too large" or "Binary file cannot be displayed":** the file is over 10 MB, or not text.
- **`lib/` or `config/` lines of an older error say "File not found", on an app whose root is
  `/app`** (Heroku, and many Docker images): before 0.15.0, RED stored `/app/lib/x.rb` as
  `app/lib/x.rb`, then looked for `Rails.root/app/lib/x.rb`. Errors recorded since 0.15.0 store
  paths relative to `Rails.root` and read fine.

With `config.enable_internal_logging = true` and `config.log_level = :debug`, RED logs why it
refused a path. A missing file isn't logged.

### Git Blame Not Working

Source shows but no author line:

1. Check `enable_git_blame` is on.
2. Check `git` is installed on the server: `git --version`.
3. Check the app's `.git` directory is there: run `git rev-parse --git-dir` in the app's root on the
   server. Docker images and Capistrano releases usually leave it out; then blame can't work there.
4. Run what RED runs, from the app's root:

   ```bash
   git blame -L 42,42 --porcelain -- app/controllers/users_controller.rb
   ```

   An uncommitted file, a shallow clone without that line's history, or a file over the 5-second
   timeout makes it fail.

From a console, the reader returns the blame or `nil`, and `error` says why:

```ruby
reader = RailsErrorDashboard::Services::GitBlameReader.new("app/controllers/users_controller.rb", 42)
reader.read_blame # => { sha:, author:, email:, date:, commit_message:, line: }, or nil
reader.error      # => "Git not available", "File not found", "Git blame failed: ...", ...
```

Blame shows the last commit that touched the line, which may be a reformatting commit, and it reads
the working tree on the server, not the commit that raised the error.

### Repository Links Not Generating

1. Check `config.git_repository_url` is set, starts with `http://` or `https://`, and its host is
   one RED knows (see [the host table](#step-3-repository-links)).
2. Check the strategy: with `:commit_sha`, the error needs a recorded commit. An error recorded
   before RED could find one (see [Which commit the links use](#which-commit-the-links-use)) links
   to `main`.
3. Build a link from a console. When there is no link, `error` says why, except when the URL is
   blank: then both are `nil`.

   ```ruby
   generator = RailsErrorDashboard::Services::GithubLinkGenerator.new(
     repository_url: RailsErrorDashboard.configuration.git_repository_url,
     file_path: "app/controllers/users_controller.rb",
     line_number: 42,
     commit_sha: RailsErrorDashboard::ErrorLog.last&.git_sha
   )
   generator.generate_link # => "https://github.com/..." or nil
   generator.error         # => "Unsupported repository type", ...
   ```

### Links open the wrong file or a 404

- The repository's default branch is `master` and no commit is known: links use `main`.
- The commit isn't pushed to the repository.
- The Rails app is in a subdirectory of the repository (see the path rule in
  [Step 3](#step-3-repository-links)).
- `:current_branch` with no `git_sha`, none of those variables and no `.git` falls back to `main`.

### Error pages are slow

Each app line in a backtrace costs a file read, and a `git blame` with blame on, the first time an
error's page is viewed. Later views come from the cache for `source_code_cache_ttl` seconds, or
until the error changes. To make the first view cheaper:

- turn off `enable_git_blame` where it can't work or isn't needed;
- raise `source_code_cache_ttl`;
- use a shared cache store, so every app server reuses the same entries.

### Clearing the cache

Two caches hold what the viewer shows: each error's rendered details section and each line's source
and blame, both for `source_code_cache_ttl` seconds. Changing a setting in the details section's
cache key, or upgrading RED, refreshes it by itself (see [How it works](#how-it-works)). To see any
other change on every error at once, such as `source_code_context_lines` or files changed by a
deploy, clear both:

```ruby
Rails.cache.clear
```

That clears your app's whole cache. To clear only the source and blame entries:

```ruby
Rails.cache.delete_matched("source_code/*")
Rails.cache.delete_matched("git_blame/*")
```

That alone doesn't refresh an error page that is already cached, and it works only with the memory,
file and Redis cache stores: Solid Cache and Memcached don't support `delete_matched`. To turn
caching off in development, use `config.cache_store = :null_store`.

---

## Related Documentation

- [Configuration Guide](/rails_error_dashboard/docs/guides/configuration/) - Every option
- [Settings Dashboard](/rails_error_dashboard/docs/guides/settings/) - Check what the running app loaded
