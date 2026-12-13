#!/bin/sh
# One-line bootstrap for a fresh Raspberry Pi:
#
#   curl -fsSL https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
#
# Downloads the repository and runs setup.sh. Works with curl, wget or python3,
# because older OpenHD images ship none of them consistently.
set -eu

REPO=${REPO:-350d/st16-cgo3-bridge}
BRANCH=${BRANCH:-main}
DEST=/opt/cgo3-bridge-src
URL="https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz"
TARBALL=/tmp/cgo3-bridge.tar.gz

[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }

command -v tar >/dev/null 2>&1 || { echo "tar is missing" >&2; exit 1; }

# --------------------------------------------------------------------------- #
# download the tarball with whatever is actually available
# --------------------------------------------------------------------------- #
fetch() {
    url=$1
    out=$2
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url" -o "$out" && return 0
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -qO "$out" "$url" && return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$url" "$out" <<'PY' && return 0
import sys
try:
    from urllib.request import urlretrieve
except ImportError:
    from urllib import urlretrieve
urlretrieve(sys.argv[1], sys.argv[2])
PY
    fi
    return 1
}

echo "downloading $URL"
rm -f "$TARBALL"
if ! fetch "$URL" "$TARBALL"; then
    # last resort: try to install curl, then retry once
    if command -v apt-get >/dev/null 2>&1; then
        echo "no downloader found, installing curl"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl >/dev/null || true
    fi
    fetch "$URL" "$TARBALL" \
        || { echo "error: could not download $URL" >&2; exit 1; }
fi

# a captive portal or a typo returns HTML, which tar rejects with a clear error
rm -rf "$DEST"
mkdir -p "$DEST"
tar -xzf "$TARBALL" -C "$DEST" --strip-components=1 \
    || { echo "error: $TARBALL is not a valid archive" >&2; exit 1; }
rm -f "$TARBALL"

cd "$DEST"
sh ./setup.sh "$@"
