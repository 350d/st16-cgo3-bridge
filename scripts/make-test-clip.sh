#!/bin/sh
# Generate a small H.264 clip and point the emulator at it.
#
# This proves the whole ST16 side (access point, DHCP, CGI, RTSP, SPS/PPS
# handling) independently of the OpenHD air unit, so a missing picture can be
# attributed to the right half of the chain.
set -eu

OUT=${1:-/opt/cgo3-bridge/test.h264}

if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "error: ffmpeg is needed to build the test clip" >&2
    echo "       install it with: apt-get install -y ffmpeg" >&2
    exit 1
fi

echo "building a 20 s test clip at $OUT"
ffmpeg -y -f lavfi -i "testsrc=size=1280x720:rate=30" \
    -t 20 -c:v libx264 -profile:v baseline -level 4.0 \
    -pix_fmt yuv420p -g 30 -bf 0 -f h264 "$OUT" 2>/dev/null

[ -s "$OUT" ] || { echo "error: ffmpeg produced no output" >&2; exit 1; }

# The emulator replays a file source in a loop, so this keeps showing moving
# bars on the ST16 without any air unit attached.
echo "$OUT"
