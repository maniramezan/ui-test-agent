#!/bin/bash
# Builds the universal macOS tarball of the committed checkout and its checksum in a new directory outside
# it, then runs the tools from the unpacked tarball. It publishes nothing.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
version=${1:?Pass the version}
destination=${2:?Pass a new directory for the build and the tarball}
tools=(uita amoo-ext-moq amoo-ext-auth)
archs=(arm64 x86_64)

fail() {
    echo "error: $*" >&2
    exit 1
}

[ -z "$(git -C "$root" status --porcelain)" ] || fail "commit or remove the checkout's changes first"
mkdir "$destination"
destination=$(cd "$destination" && pwd -P)
case "$destination/" in
    "$(cd "$root" && pwd -P)"/*) fail "$destination is inside the checkout" ;;
esac
stage=$destination/stage
share=$stage/share/ui-test-agent
mkdir -p "$stage/bin" "$share"

# One build per architecture, each in a scratch directory of its own: the products directory of a universal
# build differs between Swift versions, and this works the same on all of them.
for arch in "${archs[@]}"; do
    options=(--package-path "$root" --scratch-path "$destination/build-$arch" --configuration release --arch "$arch")
    swift build "${options[@]}"
    products=$(swift build "${options[@]}" --show-bin-path)
    mkdir "$destination/$arch"
    for tool in "${tools[@]}"; do
        cp "$products/$tool" "$destination/$arch/$tool"
    done
done

rpaths() {
    otool -l "$1" | sed -nE '/cmd LC_RPATH/,/path /s/^ *path (.*) \(offset [0-9]+\)$/\1/p'
}

for tool in "${tools[@]}"; do
    slices=()
    for arch in "${archs[@]}"; do
        slice=$destination/$arch/$tool
        # The build adds the toolchain's own library directory, which exists only on the build machine.
        while IFS= read -r rpath; do
            case "$rpath" in
                /usr/lib/swift | @*) ;;
                *) xcrun install_name_tool -delete_rpath "$rpath" "$slice" ;;
            esac
        done < <(rpaths "$slice")
        xcrun strip -S -x "$slice"
        slices+=("$slice")
    done
    lipo -create "${slices[@]}" -output "$stage/bin/$tool"
    codesign --force --sign - "$stage/bin/$tool"
done

# The marketplace files name the plugin relative to their root, so the plugin keeps its path in the repo.
git -C "$root" archive HEAD -- LICENSE schemas/app-config.schema.json .claude-plugin .agents/plugins \
    plugins/ui-test-agent | tar -xf - -C "$share"

tarball=ui-test-agent-$version-macos-universal.tar.gz
COPYFILE_DISABLE=1 tar -czf "$destination/$tarball" --no-xattrs --uid 0 --gid 0 --uname root --gname wheel \
    -C "$stage" bin share
(cd "$destination" && shasum -a 256 "$tarball" > "$tarball.sha256")

unpacked=$destination/unpacked
mkdir "$unpacked"
cd "$unpacked"
(cd "$destination" && shasum -a 256 -c "$tarball.sha256")
tar -xzf "$destination/$tarball"

for tool in "${tools[@]}"; do
    codesign --verify --strict "bin/$tool"
    for arch in "${archs[@]}"; do
        lipo "bin/$tool" -verify_arch "$arch" || fail "$tool has no $arch slice"
        found=$(arch "-$arch" "bin/$tool" --version)
        [ "$found" = "$version" ] || fail "$tool on $arch reports version '$found', not '$version'"
        outside=$(otool -arch "$arch" -L "bin/$tool" | sed -nE 's/^[[:space:]]+(.*) \(compat.*/\1/p' \
            | grep -vE '^(/usr/lib|/System/Library)/' || true)
        [ -z "$outside" ] || fail "$tool on $arch links libraries macOS doesn't have: $outside"
    done
    left=$(rpaths "bin/$tool" | grep -vE '^(/usr/lib/swift$|@)' || true)
    [ -z "$left" ] || fail "$tool still has the build machine's library paths: $left"
done

bin/uita config schema | diff - share/ui-test-agent/schemas/app-config.schema.json
bin/amoo-ext-moq config check --config "$root/examples/moq.json"

cd share/ui-test-agent
[ -s LICENSE ] || fail "the tarball has no LICENSE"
claude_source=$(plutil -extract plugins.0.source raw -o - .claude-plugin/marketplace.json)
codex_source=$(plutil -extract plugins.0.source.path raw -o - .agents/plugins/marketplace.json)
[ -f "$claude_source/.claude-plugin/plugin.json" ] || fail "Claude Code's marketplace names $claude_source"
[ -f "$codex_source/plugin.json" ] || fail "Codex's marketplace names $codex_source"

echo "$destination/$tarball"
