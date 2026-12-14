#!/bin/sh
# Generate a small H.264 clip and point the emulator at it.
#
# This proves the whole ST16 side (access point, DHCP, CGI, RTSP, SPS/PPS
# handling) independently of the OpenHD air unit, so a missing picture can be
# attributed to the right half of the chain.
set -eu

OUT=${1:-/opt/cgo3-bridge/test.h264}

if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "ffmpeg is not installed, trying to add it"
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
            -o Acquire::AllowInsecureRepositories=true --allow-unauthenticated \
            --no-install-recommends ffmpeg >/dev/null 2>&1 || true
    fi
fi

if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "error: ffmpeg is unavailable, so no clip can be generated" >&2
    echo "       the AP, DHCP, CGI and RTSP can still be tested without it:" >&2
    echo "         http://192.168.42.1/cgi-bin/cgi?CMD=INDEX_PAGE" >&2
    echo "       for a picture, provide any H.264 file and run:" >&2
    echo "         sudo bash /opt/cgo3-bridge-src/setup.sh --source file:/path/to/file.h264" >&2
    exit 1
fi

mkdir -p "$(dirname "$OUT")" || {
    echo "error: cannot create $(dirname "$OUT")" >&2
    exit 1
}

echo "building a 20 s test clip at $OUT"
# Keep ffmpeg's own message for the failure path: silencing it once hid a
# missing output directory behind a misleading "ffmpeg missing" report.
FFLOG=$(mktemp 2>/dev/null || echo /tmp/cgo3-ff.$$)
if ! ffmpeg -y -f lavfi -i "testsrc=size=1280x720:rate=30" \
    -t 20 -c:v libx264 -profile:v baseline -level 4.0 \
    -pix_fmt yuv420p -g 30 -bf 0 -f h264 "$OUT" >/dev/null 2>"$FFLOG"; then
    echo "error: ffmpeg failed to write $OUT" >&2
    tail -5 "$FFLOG" >&2
    rm -f "$FFLOG"
    exit 1
fi
rm -f "$FFLOG"

[ -s "$OUT" ] || { echo "error: ffmpeg produced no output" >&2; exit 1; }

# The emulator replays a file source in a loop, so this keeps showing moving
# bars on the ST16 without any air unit attached.
echo "$OUT"
