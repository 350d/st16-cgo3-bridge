#!/bin/sh
# Assign the camera address to the access-point interface and configure the
# optional :80 -> HTTP_PORT redirect when the CGI could not bind port 80.
set -eu

. /etc/cgo3-bridge/config

# The service runs with a short PATH, and on buster the iptables binary lives
# in /usr/sbin, which is not always on it. Put the usual sbin directories back
# before calling ip/iw/iptables.
PATH=$PATH:/usr/sbin:/sbin:/usr/local/sbin:/usr/local/bin:/bin:/usr/bin
export PATH

# A freshly enabled onboard radio stays soft-blocked until something unblocks
# it, and hostapd refuses a blocked card.
rfkill unblock wifi 2>/dev/null || true
rfkill unblock all 2>/dev/null || true

if ! ip link set "$IFACE" up; then
    echo "cgo3-net: cannot bring $IFACE up (does the interface exist?)" >&2
    exit 1
fi
# The BCM43455 powers the radio down between beacons when power save is on,
# which shows up as periodic 30-100 ms latency spikes on the video stream.
# Not every driver implements the setter (and AP mode may reject it), so this
# is best effort: never fail the network setup over it.
if command -v iw >/dev/null 2>&1; then
    iw dev "$IFACE" set power_save off 2>/dev/null || true
fi
ip addr flush dev "$IFACE" scope global || true
if ! ip addr add "$IP/$PREFIX" dev "$IFACE" 2>/dev/null; then
    # A previous run may have left the same address on the card; that is not a
    # failure. Anything else is.
    if ip -4 addr show dev "$IFACE" 2>/dev/null | grep -q " $IP/"; then
        :
    else
        echo "cgo3-net: cannot assign $IP/$PREFIX to $IFACE" >&2
        exit 1
    fi
fi

if [ -n "$COUNTRY" ]; then
    # The kernel regulatory domain is global: setting a real country here also
    # throttles the RubyFPV monitor card. RubyFPV itself pins it to "00" (world)
    # on start, so only apply a real country when one was explicitly configured.
    # Under "00" the AP is still allowed to beacon for the ST16 on its own card
    # because hostapd advertises the AP country from hostapd.conf.
    if [ "$COUNTRY" != "00" ]; then
        iw reg set "$COUNTRY" 2>/dev/null || true
        if [ -d /etc/default ]; then
            if [ -f /etc/default/crda ]; then
                sed -i "s|^REGDOMAIN=.*|REGDOMAIN=$COUNTRY|" /etc/default/crda 2>/dev/null || true
            else
                printf 'REGDOMAIN=%s\n' "$COUNTRY" > /etc/default/crda 2>/dev/null || true
            fi
        fi
    fi
fi

# The stock camera answers on http://<ip>:80. When OpenHD's web UI already owns
# :80 the CGI port moves, so redirect only the traffic that arrives on the AP
# interface for our own address.
#
# The redirect is a convenience for the ST16, not a prerequisite for the bridge:
# on an image whose kernel has no nat table (or with odd iptables builds) this
# must not leave the whole service failed and the address unassigned. Report the
# failure and keep going.
if [ "${REDIRECT:-0}" = 1 ]; then
    if ! command -v iptables >/dev/null 2>&1; then
        echo "cgo3-net: iptables not found, :80 redirect skipped; the ST16 will need :$HTTP_PORT" >&2
        exit 0
    fi
    iptables -t nat -D PREROUTING -i "$IFACE" -p tcp -d "$IP" --dport 80 \
        -j REDIRECT --to-ports "$HTTP_PORT" 2>/dev/null || true
    if iptables -t nat -A PREROUTING -i "$IFACE" -p tcp -d "$IP" --dport 80 \
            -j REDIRECT --to-ports "$HTTP_PORT" 2>/dev/null; then
        echo "cgo3-net: $IP/$PREFIX on $IFACE, :80 -> :$HTTP_PORT"
    else
        echo "cgo3-net: $IP/$PREFIX on $IFACE, but :80 redirect failed (see iptables)" >&2
    fi
else
    echo "cgo3-net: $IP/$PREFIX on $IFACE, CGI on :$HTTP_PORT"
fi
