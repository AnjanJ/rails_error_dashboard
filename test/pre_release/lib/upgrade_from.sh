# shellcheck shell=bash
# ============================================================================
# The published version an upgrade test starts from. Sourced by
# bin/pre-release-test.
#
# An upgrade test proves the upgrade users take: from the release they run to
# this working copy. Most run the newest stable release. While a release
# candidate is out, its testers run that, and they upgrade from it to the next
# candidate or to the release (hardening-1-0-rc2/REQ-178). `gem list -r` lists
# stable releases only, so the newest prerelease is looked up on its own, and
# is a start only while it is newer than the newest stable release.
#
# `gem list -r` exits 0 and prints nothing when it can't reach RubyGems, so an
# empty listing is a failed lookup. The gem has had prereleases since
# 1.0.0.pre.rc.1, so that holds for the prerelease listing too.
# ============================================================================

# The first version `gem list -r --exact` lists, which is the newest; any
# extra arguments (--prerelease) go to `gem list`.
newest_listed_version() {
  gem list -r --exact "$@" rails_error_dashboard 2>/dev/null \
    | sed -n 's/^rails_error_dashboard (\([^,)]*\).*/\1/p' | head -1
}

# The newest stable release. Prints nothing when the lookup fails.
#
# The upgrade test used to hardcode a from-version, which silently rotted: it
# kept proving an upgrade path no user would ever take (and one that predated
# most of the schema). Resolved at runtime, it needs no bumping by hand.
latest_published_version() {
  newest_listed_version
}

# The newest prerelease, when it is newer than the newest stable release.
# Prints nothing when none is (after 1.0.0, rc.3 is behind it, and no one
# upgrades from it). Fails when either lookup fails.
latest_prerelease_version() {
  local stable prerelease
  stable="$(newest_listed_version)"
  prerelease="$(newest_listed_version --prerelease)"
  [ -n "$stable" ] && [ -n "$prerelease" ] || return 1

  if ruby -e 'exit(Gem::Version.new(ARGV[0]) > Gem::Version.new(ARGV[1]))' "$prerelease" "$stable"; then
    echo "$prerelease"
  fi
}

# A version an upgrade can start from, as RubyGems spells it: a release such
# as 0.1.38, or a prerelease such as 1.0.0.pre.rc.3.
valid_upgrade_from_version() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.pre\.[a-z]+\.[0-9]+)?$ ]]
}
