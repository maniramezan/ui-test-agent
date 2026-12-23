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

echo "$version: the tools, both plugin manifests and the release notes agree"
