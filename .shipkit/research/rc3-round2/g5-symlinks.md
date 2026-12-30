# G5: one error, two groups, through a symlink (2026-12-30)

Reproduced from a checkout under /tmp (macOS: /tmp -> /private/tmp): `bin/pre-release-test full_sync` 678 of 685,
7 failed, all in G5 (resolve, then recur, opened a new group). Same files from /private/tmp: 685 of 685.

| Capture | v2 frame hashed | Stored hash |
|---|---|---|
| live, via /tmp | /private/tmp/g5work/inputs.rb#<top (required)> | b4e0c05bd53bea88 |
| text backtrace, via /tmp | /tmp/g5work/inputs.rb#<top (required)> | 401d7938a1442dd4 |
| both, via /private/tmp | /private/tmp/g5work/inputs.rb#<top (required)> | b4e0c05bd53bea88 (one row) |

Mechanism: `app_frame_v2` uses `Location#absolute_path` (real path) for a live exception and the printed text
(`Location#path`) for a text backtrace; `relative_to_root` strips only paths under `Rails.root`. v1 splits too
(f2faf74e... / 7cd263ce...). Not a regression: rc.2 ships it.

Host reach, a real Rails 8.1 app with releases/1, releases/2, shared, current -> (railties 7.1.6 to 8.1.4.1 all
resolve Rails.root with File.realpath):

| Code location | Live vs text | Across deploys |
|---|---|---|
| app/ (autoload), lib/, config/initializers | same | same |
| symlinked folder inside the app (packs -> shared/packs) | split | each side stable |
| script loaded by absolute path through current/ | split | each side stable |
| code outside Rails.root, no symlink (releases/<ts>/engines) | same | splits every deploy (T139) |

Alternatives: A realpath on the text frame (string side changes; 11.5 us uncached); B live by `path` (live side
changes, orphans live groups); E boot PWD as a root alias (script case only); A+E (both, holds when current moves
while PWD is the current path); F A+E plus a lookup slot for the old text hash (no regroup, one more lookup on
sync, async and storm paths); C `pwd -P` in the script (hides it). Chosen: A+E.
