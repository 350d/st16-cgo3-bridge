#!/bin/sh
# Assign the camera address to the access-point interface and make sure the
# ST16 reaches the emulator CGI on port 8080 while OpenHD keeps the real :80
# for its own web UI.
set -eu

. /etc/cgo3-bridge/config

# A freshly enabled onboard radio stays soft-blocked until something unblocks
# it, and hostapd refuses a blocked card.
rfkill unblock wifi 2>/dev/null || true
rfkill unblock all 2>/dev/null || true

ip link set "$IFACE" up
ip addr flush dev "$IFACE" scope global || true
ip addr add "$IP/$PREFIX" dev "$IFACE"

if [ -n "$COUNTRY" ]; then
    # brcmfmac takes its regulatory domain from the firmware, so set it in both
    # places: the kernel now, and /etc/default/crda for the next boot.
    iw reg set "$COUNTRY" 2>/dev/null || true
    if [ -f /etc/default/crda ]; then
        sed -i "s|^REGDOMAIN=.*|REGDOMAIN=$COUNTRY|" /etc/default/crda 2>/dev/null || true
    else
        printf 'REGDOMAIN=%s\n' "$COUNTRY" > /etc/default/crda 2>/dev/null || true
    fi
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
