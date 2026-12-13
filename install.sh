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

# An old image boots with a clock in the past, which makes every HTTPS request
# fail with "certificate is not yet valid". Plain HTTP still works, so take the
# date from a Date: header and set the clock before touching TLS.
fix_clock() {
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - <<'PY' || true
import email.utils, subprocess, sys, time
try:
    from urllib.request import urlopen
except ImportError:
    from urllib import urlopen
for host in ("http://deb.debian.org/", "http://archive.raspbian.org/",
             "http://github.com/"):
    try:
        resp = urlopen(host, timeout=8)
        raw = resp.headers.get("Date")
        if not raw:
            continue
        epoch = int(email.utils.parsedate_to_datetime(raw).timestamp())
    except Exception:
        continue
    if abs(time.time() - epoch) > 300:
        subprocess.call(["date", "-u", "-s", "@%d" % epoch])
        print("clock: system time was wrong, set to %s" % time.ctime(epoch))
    else:
        print("clock: looks correct")
    sys.exit(0)
PY
}

fetch() {
    url=$1
    out=$2
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url" -o "$out" && return 0
        curl -fsSLk "$url" -o "$out" && return 0
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -qO "$out" "$url" && return 0
        wget --no-check-certificate -qO "$out" "$url" && return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$url" "$out" <<'PY' && return 0
import ssl, sys
try:
    from urllib.request import urlopen
except ImportError:
    from urllib import urlopen
url, out = sys.argv[1], sys.argv[2]
try:
    data = urlopen(url, timeout=30).read()
except Exception:
    # the clock is still wrong or a proxy re-signs the certificate
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    data = urlopen(url, timeout=30, context=ctx).read()
with open(out, "wb") as fh:
    fh.write(data)
PY
    fi
    return 1
}

fix_clock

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
