#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
destination=${1:?Pass a new directory for the source checkouts}

# The pinned moqserver's server package declares this swift-tools-version. Move both together.
required_swift=6.4.4
swift_version=$(swift --version 2>&1 | sed -nE 's/.*Swift version ([0-9]+(\.[0-9]+)*).*/\1/p' | head -n 1)
if [ -z "$swift_version" ]; then
    echo "error: can't read a version from 'swift --version'; install Swift $required_swift or later" >&2
    exit 1
fi
if ! printf '%s\n%s\n' "$required_swift" "$swift_version" | sort -V -C; then
    echo "error: the pinned moqserver needs Swift $required_swift or later, but 'swift' is $swift_version;" \
        "select a newer toolchain with xcode-select or DEVELOPER_DIR" >&2
    exit 1
fi

mkdir "$destination"
destination=$(cd "$destination" && pwd)

checkout_tool() {
    git clone --no-checkout "https://github.com/ArjangConsulting/$1.git" "$destination/$1"
    git -C "$destination/$1" checkout --detach "$2"
}

checkout_tool amoo-ai f437f453943ee37ce0f7f0a26dafd871664f2e72
checkout_tool moqserver 8abac9c8e694f28d0f16d5dbf5c523935cf4d922
swift build --package-path "$destination/amoo-ai" --product amoo
swift build --package-path "$destination/moqserver/server" --product moqserver
swift build --package-path "$destination/moqserver/server" --product moq-author
swift build --package-path "$root"
export AMOO_EXTENSION_PATH="$root/.build/debug"
export PATH="$AMOO_EXTENSION_PATH:$destination/amoo-ai/.build/debug:$destination/moqserver/server/.build/debug:$PATH"
amoo --version
uita --version
cd "$root/examples"
uita lint flows/*/*.amoo.json --for-generation --bundle mocks/example.moqproj
printf 'export AMOO_EXTENSION_PATH=%q\n' "$AMOO_EXTENSION_PATH"
printf 'export PATH=%q:$PATH\n' "$AMOO_EXTENSION_PATH:$destination/amoo-ai/.build/debug:$destination/moqserver/server/.build/debug"
