#!/bin/sh
# Assign the camera address to the access-point interface and make sure the
# ST16 reaches the emulator CGI on port 8080 while OpenHD keeps the real :80
# for its own web UI.
set -eu

. /etc/cgo3-bridge/config

ip link set "$IFACE" up
ip addr flush dev "$IFACE" scope global || true
ip addr add "$IP/$PREFIX" dev "$IFACE"

if [ -n "$COUNTRY" ]; then
    iw reg set "$COUNTRY" 2>/dev/null || true
fi

# The stock camera answers on http://<ip>:80. When OpenHD's web UI already owns
# :80 the CGI port moves, so redirect only the traffic that arrives on the AP
# interface for our own address.
iptables -t nat -D PREROUTING -i "$IFACE" -p tcp -d "$IP" --dport 80 \
    -j REDIRECT --to-ports "$HTTP_PORT" 2>/dev/null || true
if [ "${REDIRECT:-0}" = 1 ]; then
    iptables -t nat -A PREROUTING -i "$IFACE" -p tcp -d "$IP" --dport 80 \
        -j REDIRECT --to-ports "$HTTP_PORT"
    echo "cgo3-net: $IP/$PREFIX on $IFACE, :80 -> :$HTTP_PORT"
else
    echo "cgo3-net: $IP/$PREFIX on $IFACE, CGI on :$HTTP_PORT"
fi
