#!/bin/bash
# Checks that this checkout is ready to be released as the given version. It reads and refuses; it never
# rewrites a version.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
version=${1:?Pass the version, which is also the tag}

fail() {
    echo "error: $*" >&2
    exit 1
}

number='(0|[1-9][0-9]*)'
if ! [[ "$version" =~ ^$number\.$number\.$number$ ]]; then
    fail "'$version' isn't a bare MAJOR.MINOR.PATCH version; a 'v' prefix and a pre-release suffix are refused"
fi

tools=$(sed -nE 's/^ *public static let version = "([^"]*)"$/\1/p' "$root/Sources/TelemetryKit/Vocabulary.swift")
[ "$tools" = "$version" ] || fail "ToolInfo.version is '$tools', not '$version'"

for manifest in plugins/ui-test-agent/plugin.json plugins/ui-test-agent/.claude-plugin/plugin.json; do
    found=$(plutil -extract version raw -o - "$root/$manifest")
    [ "$found" = "$version" ] || fail "$manifest has version '$found', not '$version'"
done

notes=.github/release-notes/$version.md
[ -f "$root/$notes" ] || fail "write the release notes in $notes first"
grep -q '[^[:space:]]' "$root/$notes" || fail "$notes is empty"

# The tarball ships the plugin's README, and the tag shows the other two. Line breaks and backticks are
# flattened first, so a phrase that wraps is found too. A tool other than this repo's may have no release yet.
stale='not yet released|there is no release|no release or homebrew formula|nothing has been tagged|on hold'
for doc in plugins/ui-test-agent/README.md README.md AGENTS.md; do
    found=$(tr -s '[:space:]`*' ' ' < "$root/$doc" | grep -oiE "$stale" | sort -u | paste -sd ';' - || true)
    [ -z "$found" ] || fail "$doc still says nothing is released: $found"
done

echo "$version: the tools, both plugin manifests, the release notes and the docs agree"
