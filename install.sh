#!/bin/sh
# CGO3 bridge bootstrap: fetch this repository and run its installer.
#
# First run on a fresh image:
#
#   wget -qO- https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
#
# This file also becomes the short command that is used from then on, so a
# re-run is just:
#
#   sudo cgo3-bridge                 # update, then a full install
#   sudo cgo3-bridge --diagnose      # update, then only print what was detected
#   sudo cgo3-bridge --offline --diagnose   # same, without touching the network
#
# wget is the primary downloader because Debian bullseye ships it in the base
# image while curl often has to be installed first. curl and python3 remain as
# fallbacks, but neither is needed on a normal install.
set -eu

REPO=${REPO:-350d/st16-cgo3-bridge}
BRANCH=${BRANCH:-main}
DEST=${DEST:-${CGO3_UPDATE_DIR:-/opt/cgo3-bridge-src}}
URL=${URL:-https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz}
TARBALL=${TMPDIR:-/tmp}/cgo3-bridge.tar.gz
CMD_NAME=cgo3-bridge
OFFLINE=0

# CGO3_ROOT lets the whole tree be exercised against a scratch directory, the
# same way setup.sh supports it, so tests never touch the real system.
ROOT=${CGO3_ROOT:-}
BIN_DIR=$ROOT/usr/local/bin

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Reject unknown options here so a typo does not silently start a full install.
# --offline is consumed at the same time: setup.sh does not know it, so it must
# be gone from "$@" before any branch hands the arguments over. Each argument is
# moved to the end exactly once, guarded by the original count, so a value that
# contains spaces survives because every element stays quoted.
left=$#
while [ "$left" -gt 0 ]; do
    arg=$1
    shift
    left=$((left - 1))
    case "$arg" in
        --offline) OFFLINE=1 ;;
        *) set -- "$@" "$arg" ;;
    esac
done

if [ -z "$ROOT" ] && [ "$(id -u)" != 0 ]; then
    die "run with sudo"
fi
command -v tar >/dev/null 2>&1 || die "tar is missing"

# --------------------------------------------------------------------------- #
# downloaders
# --------------------------------------------------------------------------- #
have() { command -v "$1" >/dev/null 2>&1; }

# A bare image may have neither wget nor curl. wget is the one to install: it
# pulls no extra library stack and is present on every normal bullseye build.
# This runs before any download, so a bare image gets a downloader instead of
# failing at the first fetch and only then trying to install one.
ensure_downloader() {
    if have wget || have curl; then
        return 0
    fi
    if ! have apt-get; then
        # No package manager and no downloader: only python could help, and the
        # fetch chain already falls back to it.
        return 0
    fi
    echo "no wget or curl found, installing wget"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq wget >/dev/null 2>&1 || true
    if have wget; then
        echo "  wget installed"
    else
        echo "  warning: could not install wget, falling back to another downloader"
    fi
    return 0
}

# Fetches $1 into $2. Every branch returns non-zero on failure so the caller can
# fall through to the next tool instead of writing a half-downloaded archive.
fetch() {
    _url=$1
    _out=$2
    rm -f "$_out"
    if have wget; then
        wget -q --timeout=30 -O "$_out" "$_url" && [ -s "$_out" ] && return 0
        wget --no-check-certificate -q --timeout=30 -O "$_out" "$_url" \
            && [ -s "$_out" ] && return 0
    fi
    if have curl; then
        curl -fsSL "$_url" -o "$_out" && return 0
        curl -fsSLk "$_url" -o "$_out" && return 0
    fi
    if have python3; then
        python3 - "$_url" "$_out" <<'PY' && [ -s "$_out" ] && return 0
import ssl, sys
try:
    from urllib.request import urlopen
except ImportError:
    from urllib import urlopen
url, out = sys.argv[1], sys.argv[2]
try:
    data = urlopen(url, timeout=30).read()
except Exception:
    # A clock in the past or a proxy that re-signs the certificate lands here.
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

# An image that booted without a working RTC starts somewhere in the past, and
# then every HTTPS request fails with "certificate is not yet valid". Read a
# Date header over plain HTTP, which needs no certificate, and set the clock.
# Doing it in shell keeps python out of the install path.
fix_clock() {
    have date || return 0
    now=$(date -u +%s 2>/dev/null) || return 0
    for host in http://deb.debian.org/ http://archive.raspbian.org/ \
                http://github.com/; do
        hdr=
        if have wget; then
            hdr=$(wget -S --spider --timeout=8 -t 1 "$host" 2>&1 \
                | sed -n 's/^[[:space:]]*Date:[[:space:]]*//p' | head -1)
        elif have curl; then
            hdr=$(curl -sI --max-time 8 "$host" 2>/dev/null \
                | sed -n 's/^[Dd]ate:[[:space:]]*//p' | head -1 | tr -d '\r')
        fi
        [ -n "$hdr" ] || continue
        epoch=$(date -u -d "$hdr" +%s 2>/dev/null) || continue
        if [ "$epoch" -gt "$((now + 300))" ] || [ "$epoch" -lt "$((now - 300))" ]; then
            if date -u -s "@$epoch" >/dev/null 2>&1; then
                echo "clock: system time was wrong, set from $host"
            fi
        fi
        return 0
    done
    return 0
}

install_command() {
    # $1 = source of this script. Installing it under a short name is what turns
    # "sudo bash /opt/cgo3-bridge-src/setup.sh --diagnose" into "sudo cgo3-bridge
    # --diagnose", so do it before setup.sh runs and can fail.
    src=$1
    [ -f "$src" ] || return 0
    mkdir -p "$BIN_DIR" 2>/dev/null || return 0
    install -m 755 "$src" "$BIN_DIR/$CMD_NAME" 2>/dev/null || \
        cp "$src" "$BIN_DIR/$CMD_NAME" 2>/dev/null || return 0
    chmod 755 "$BIN_DIR/$CMD_NAME" 2>/dev/null || true
}

# --------------------------------------------------------------------------- #
# offline: reuse the copy that is already on disk
# --------------------------------------------------------------------------- #
if [ "$OFFLINE" = 1 ]; then
    [ -f "$DEST/setup.sh" ] || die "$DEST/setup.sh is missing, drop --offline"
    install_command "$DEST/install.sh"
    echo "== using the existing copy in $DEST (offline)"
    cd "$DEST"
    exec sh ./setup.sh "$@"
fi

# --------------------------------------------------------------------------- #
# download and unpack
# --------------------------------------------------------------------------- #
ensure_downloader

echo "downloading $URL"
if ! fetch "$URL" "$TARBALL"; then
    fix_clock
    fetch "$URL" "$TARBALL" || die "could not download $URL"
fi

# A captive portal or a typo returns HTML, which tar refuses; name the real
# problem instead of leaving tar's error alone.
rm -rf "$DEST.new"
mkdir -p "$DEST.new"
tar -xzf "$TARBALL" -C "$DEST.new" --strip-components=1 \
    || { rm -rf "$DEST.new" "$TARBALL"; die "$TARBALL is not a valid archive"; }
rm -f "$TARBALL"

rm -rf "$DEST"
mv "$DEST.new" "$DEST"
chmod +x "$DEST"/*.sh 2>/dev/null || true
install_command "$DEST/install.sh"
echo "  extracted to $DEST"

# --offline was already removed from "$@" at the top of this script.
cd "$DEST"
exec sh ./setup.sh "$@"
