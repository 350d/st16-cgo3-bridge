#!/bin/sh
# Run hostapd in the foreground so systemd can supervise and restart it.
set -eu

. /etc/cgo3-bridge/config

# OpenHD may try to configure the card on boot; make sure it is not in a state
# hostapd refuses to take over.
rfkill unblock wlan 2>/dev/null || true
iw dev "$IFACE" set type __ap 2>/dev/null || true
iw reg set "$COUNTRY" 2>/dev/null || true

exec /usr/sbin/hostapd -dd /etc/cgo3-bridge/hostapd.conf
