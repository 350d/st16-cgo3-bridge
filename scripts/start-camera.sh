#!/bin/sh
# Start the CGO3 emulator in the foreground so systemd supervises it.
set -eu

. /etc/cgo3-bridge/config

# -u is required: without it python buffers stdout when systemd redirects to a
# file, so the log stays empty and every failure looks like silence.
exec /usr/bin/python3 -u /usr/local/lib/cgo3-bridge/cgo3_emulator.py \
    --source "$SOURCE" \
    --ip "$IP" \
    --bind 0.0.0.0 \
    --http-port "$HTTP_PORT" \
    --rtsp-port "$RTSP_PORT" \
    --fps "$FPS" \
    $( [ "${PLACEHOLDER:-1}" = "0" ] && echo --no-placeholder ) \
    --quiet
