#!/bin/sh
# One-line bootstrap for a fresh Raspberry Pi:
#
#   curl -fsSL https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
#
# Downloads the repository into /opt/cgo3-bridge-src and runs setup.sh.
set -eu

REPO=${REPO:-350d/st16-cgo3-bridge}
BRANCH=${BRANCH:-main}
DEST=/opt/cgo3-bridge-src
URL="https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz"

[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }

command -v tar >/dev/null 2>&1 || { echo "tar is missing" >&2; exit 1; }
if ! command -v curl >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq curl >/dev/null
fi

echo "downloading $URL"
rm -rf "$DEST"
mkdir -p "$DEST"
curl -fsSL "$URL" | tar -xz -C "$DEST" --strip-components=1

cd "$DEST"
sh ./setup.sh "$@"
