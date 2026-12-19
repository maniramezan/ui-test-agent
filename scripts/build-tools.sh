#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
destination=${1:?Pass a new directory for the source checkouts}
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
