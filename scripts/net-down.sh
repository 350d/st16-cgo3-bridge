#!/bin/sh
# Remove the port redirect and the address when the bridge is stopped.
set -eu

. /etc/cgo3-bridge/config

iptables -t nat -D PREROUTING -i "$IFACE" -p tcp -d "$IP" --dport 80 \
    -j REDIRECT --to-ports "$HTTP_PORT" 2>/dev/null || true

ip addr del "$IP/$PREFIX" dev "$IFACE" 2>/dev/null || true
