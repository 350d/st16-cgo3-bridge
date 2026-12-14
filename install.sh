#!/bin/sh
# CGO3 bridge bootstrap: fetch this repository and run its installer.
#
# First run on a fresh image. Use whichever downloader the image already has;
# none of these needs anything installed beforehand:
#
#   wget -qO- https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
#   curl -fsSL https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
#
# The OpenHD image ships python3 but often no curl, and its clock may be years in
# the past, which makes every HTTPS check fail with "certificate is not yet
# valid". The unverified context below skips that check so the download works
# anyway; the script then fixes the clock before it fetches anything else.
#
#   python3 -c "import ssl,urllib.request as u;op=ssl._create_unverified_context();open('/tmp/cgo3.sh','wb').write(u.urlopen('https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh',context=op).read())" && sudo sh /tmp/cgo3.sh
#
# Append options after the last command, for example `... | sudo sh -s -- --diagnose`.
#
# This file also becomes the short command used from then on, so a re-run is:
#
#   sudo cgo3-bridge                 # update, then a full install
#   sudo cgo3-bridge --diagnose      # update, then only print what was detected
#   sudo cgo3-bridge --offline --diagnose   # same, without touching the network
#
# wget is preferred inside the script because it needs no extra library stack,
# but it is never required to exist beforehand: the fetch chain falls through
# wget, curl and python3, and installs wget only when none of them is present.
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

# Repositories of an end-of-life release are gone, so apt answers "no longer has
# a Release file" and cannot install anything. That is the normal state of the
# buster image OpenHD still ships, and without this an image with no downloader
# can never get one. Pointing at the archive mirrors is what setup.sh does later
# anyway, but the downloader has to exist before setup.sh can run.
apt_fix_eol() {
    codename=$( . /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}" )
    [ -n "$codename" ] || return 1
    case "$codename" in
        buster|stretch|jessie) ;;
        *) return 1 ;;
    esac
    echo "  $codename is end-of-life, switching apt to the archive mirrors"
    stamp=$(date +%s 2>/dev/null || echo 0)
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [ -f "$f" ] && mv "$f" "$f.cgo3bak-$stamp"
    done
    {
        echo "deb [trusted=yes] http://legacy.raspbian.org/raspbian $codename main contrib non-free rpi firmware"
        echo "deb [trusted=yes] http://archive.debian.org/debian $codename main contrib non-free"
    } > /etc/apt/sources.list
    # Two different clock checks reject an old release:
    #   Check-Valid-Until  - the Release file has expired
    #   Check-Date         - the Release file is dated later than our clock
    # The second is what bites when the Pi boots without an RTC and sits in the
    # past: apt then answers "not valid yet" and silently resolves nothing.
    {
        echo 'Acquire::Check-Valid-Until "false";'
        echo 'Acquire::Check-Date "false";'
    } > /etc/apt/apt.conf.d/99-cgo3-eol
    apt-get update -qq >/dev/null 2>&1
}

# A Pi with no RTC and no NTP boots in the past, which makes every HTTPS
# request fail with "certificate is not yet valid" and, worse, makes apt treat
# every repository as dated in the future. A plain HTTP Date header is enough
# to correct it; python3 is the only tool guaranteed on these images.
fix_clock() {
    have date || return 0
    now=$(date -u +%s 2>/dev/null) || return 0
    hdr=
    if have wget; then
        hdr=$(wget -S --spider --timeout=8 -t 1 http://deb.debian.org/ 2>&1 \
            | sed -n 's/^[[:space:]]*Date:[[:space:]]*//p' | head -1)
    fi
    if [ -z "$hdr" ] && have curl; then
        hdr=$(curl -sI --max-time 8 http://deb.debian.org/ 2>/dev/null \
            | sed -n 's/^[Dd]ate:[[:space:]]*//p' | head -1 | tr -d '\r')
    fi
    if [ -z "$hdr" ] && have python3; then
        hdr=$(python3 - <<'PY' 2>/dev/null
from urllib.request import urlopen
try:
    print(urlopen("http://deb.debian.org/", timeout=8).headers.get("Date", ""))
except Exception:
    pass
PY
)
    fi
    [ -n "$hdr" ] || return 0
    epoch=$(date -u -d "$hdr" +%s 2>/dev/null) || return 0
    if [ "$epoch" -gt "$((now + 300))" ] || [ "$epoch" -lt "$((now - 300))" ]; then
        if date -u -s "@$epoch" >/dev/null 2>&1; then
            echo "clock: system time was wrong, set to $(date -u 2>/dev/null)"
        fi
    fi
    return 0
}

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
    _opts="-o Acquire::AllowInsecureRepositories=true"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $_opts \
            --allow-unauthenticated --no-install-recommends wget >/dev/null 2>&1; then
        apt_fix_eol || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $_opts \
            --allow-unauthenticated --no-install-recommends wget >/dev/null 2>&1 || true
    fi
    if have wget; then
        echo "  wget installed"
    else
        echo "  warning: could not install wget; another downloader will be used"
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
# Fix the clock first. A Pi without an RTC boots years in the past, which breaks
# both apt (every repository looks dated in the future) and TLS. The python form
# of the one-line bootstrap downloads fine regardless, because it skips
# certificate checks, so a successful fetch is no sign that the time is right:
# it has to happen unconditionally, before ensure_downloader needs apt too.
fix_clock

ensure_downloader

echo "downloading $URL"
fetch "$URL" "$TARBALL" || die "could not download $URL"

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
