#!/bin/sh
# CGO3 bridge installer: makes a Raspberry Pi masquerade as a C-GO3+ camera so
# the stock Yuneec ST16 UI shows the OpenHD video feed on rtsp://<pi>:554/live.
#
# Idempotent and non-interactive: safe to re-run after a network or card change.
#
#   sudo ./setup.sh                  # detect everything, install, enable
#   sudo ./setup.sh --iface wlan1    # force the access-point card
#   sudo ./setup.sh --channel 36     # 5 GHz channel (149 by default)
#   sudo ./setup.sh --no-openhd      # do not touch /boot/openhd/hardware.conf
set -eu

IFACE=${IFACE:-}
CHANNEL=${CHANNEL:-}
COUNTRY=${COUNTRY:-}
PASS=${PASS:-1234567890}
HTTP_PORT=${HTTP_PORT:-}
SOURCE=${SOURCE:-rtp:5600,5800}
FPS=${FPS:-30}
TOUCH_OPENHD=${TOUCH_OPENHD:-1}

HERE=$(cd "$(dirname "$0")" && pwd)
ETC=${CGO3_ROOT:-}/etc/cgo3-bridge
LIB=${CGO3_ROOT:-}/usr/local/lib/cgo3-bridge
SYSD=${CGO3_ROOT:-}/etc/systemd/system
HARDWARE_CONF=${CGO3_ROOT:-}/boot/openhd/hardware.conf
SYSFS=${SYSFS_ROOT:-/sys}
DRY=${DRY_RUN:-0}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --iface)     IFACE=$2; shift 2 ;;
        --channel)   CHANNEL=$2; shift 2 ;;
        --country)   COUNTRY=$2; shift 2 ;;
        --password)  PASS=$2; shift 2 ;;
        --http-port) HTTP_PORT=$2; shift 2 ;;
        --source)    SOURCE=$2; shift 2 ;;
        --no-openhd) TOUCH_OPENHD=0; shift ;;
        -h|--help)   sed -n '2,12p' "$0"; exit 0 ;;
        *)           die "unknown option $1" ;;
    esac
done

if [ "$DRY" = 1 ]; then
    echo "== dry run: skipping root check"
else
    [ "$(id -u)" = 0 ] || die "run with sudo"
fi
[ -f "$HERE/cgo3_emulator.py" ] || die "run this from the repository directory"

# --------------------------------------------------------------------------- #
# 1. packages
# --------------------------------------------------------------------------- #
if [ "$DRY" = 1 ]; then
    echo "== skipping apt-get (dry run)"
else
    say "installing packages"
    export DEBIAN_FRONTEND=noninteractive

    apt_ok() {
        apt-get update -qq >/dev/null 2>&1
    }

    # Raspbian/Debian buster and older are end-of-life: their normal mirrors are
    # gone, so apt reports "no longer has a Release file" and cannot install
    # anything. Point such a system at the archive mirrors instead.
    apt_repair_eol() {
        codename=$( . /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}" )
        [ -n "$codename" ] || return 1
        case "$codename" in
            buster|stretch|jessie) ;;
            *) return 1 ;;
        esac
        echo "  $codename is end-of-life, switching to archive mirrors"
        stamp=$(date +%s)
        for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
            [ -f "$f" ] && mv "$f" "$f.cgo3bak-$stamp"
        done
        rm -f /etc/apt/sources.list.d/*.sources 2>/dev/null || true
        {
            echo "deb [trusted=yes] http://legacy.raspbian.org/raspbian $codename main contrib non-free rpi firmware"
            echo "deb [trusted=yes] http://archive.debian.org/debian $codename main contrib non-free"
        } > /etc/apt/sources.list
        # buster Release files are long past their Valid-Until date
        echo 'Acquire::Check-Valid-Until "false";' \
            > /etc/apt/apt.conf.d/99-cgo3-eol
        apt-get update -qq >/dev/null 2>&1
    }

    if command -v apt-get >/dev/null 2>&1; then
        if ! apt_ok; then
            apt_repair_eol || true
        fi
        APT_OPTS="-o Acquire::AllowInsecureRepositories=true"
        if ! apt-get install -y -qq $APT_OPTS --allow-unauthenticated \
                --no-install-recommends \
                hostapd dnsmasq iptables iw python3 rfkill >/dev/null 2>&1; then
            apt_repair_eol || true
            apt-get install -y -qq $APT_OPTS --allow-unauthenticated \
                --no-install-recommends \
                hostapd dnsmasq iptables iw python3 rfkill >/dev/null \
                || die "could not install packages; check: apt-get update"
        fi
    else
        echo "warning: no apt-get, assuming hostapd/dnsmasq/iw/python3 are present"
    fi
    for bin in hostapd dnsmasq iw python3; do
        command -v "$bin" >/dev/null 2>&1 || die "$bin is missing"
    done

    # ThreadingHTTPServer (used by the emulator) only exists from Python 3.7 on.
    if ! python3 -c 'import http.server, sys; sys.exit(0 if hasattr(http.server, "ThreadingHTTPServer") else 1)' 2>/dev/null; then
        die "python3 is too old ($(python3 -V 2>&1)), need 3.7+ for ThreadingHTTPServer"
    fi
fi

# --------------------------------------------------------------------------- #
# 2. which card becomes the 5 GHz access point
# --------------------------------------------------------------------------- #
say "looking for a 5 GHz access-point card"

phy_of() { iw dev "$1" info 2>/dev/null | awk '/wiphy/ {print "phy" $2; exit}'; }
supports_5g() {
    phy=$(phy_of "$1")
    [ -n "$phy" ] || return 1
    iw phy "$phy" info 2>/dev/null \
        | grep -Eq '^[[:space:]]*5[0-9]{3}(\.[0-9]+)? MHz'
}
supports_ap() {
    phy=$(phy_of "$1")
    [ -n "$phy" ] || return 1
    iw phy "$phy" info 2>/dev/null | grep -A 20 'Supported interface modes' \
        | grep -qw AP
}
is_monitor() {
    [ "$(iw dev "$1" info 2>/dev/null | awk '/type/ {print $2}')" = monitor ]
}

# cards OpenHD owns for the air link must never be repurposed
openhd_cards() {
    [ -f "$HARDWARE_CONF" ] || return 0
    sed -n 's/^WIFI_WB_LINK_CARDS=//p' "$HARDWARE_CONF" 2>/dev/null | tr ', ' '\n\n'
}

if [ -z "$IFACE" ]; then
    reserved=" $(openhd_cards | tr '\n' ' ') "
    for dev in "$SYSFS"/class/net/*; do
        name=$(basename "$dev")
        [ -d "$dev/wireless" ] || continue
        case "$reserved" in *" $name "*) continue ;; esac
        is_monitor "$name" && continue
        supports_5g "$name" || continue
        supports_ap "$name" || continue
        IFACE=$name
        break
    done
fi

if [ -z "$IFACE" ]; then
    cat >&2 <<'EOF'
error: no wireless card is both 5 GHz capable and free for an access point.

The ST16 scanner only lists 5 GHz networks (Bind.java keeps frequency > 5000),
so the camera AP cannot be 2.4 GHz, and the OpenHD wifibroadcast card is locked
in monitor mode and cannot host an AP at the same time.

Options:
  * Raspberry Pi 4 / CM4 / Pi 5: use the onboard WiFi as the AP.
    In /boot/openhd/hardware.conf set  WIFI_WIFI_HOTSPOT_CARD=
    and list only the USB card in WIFI_WB_LINK_CARDS, then re-run this script.
  * Any other board: plug a second 5 GHz USB dongle (RTL8812AU, 8811CU,
    MT7612U) and re-run, or pass --iface wlanX explicitly.
EOF
    exit 1
fi

[ -n "$CHANNEL" ] || CHANNEL=149
if [ -z "$COUNTRY" ]; then
    # `iw reg get` prints "country DE:" on the line after the global header
    COUNTRY=$(iw reg get 2>/dev/null \
        | sed -n 's/^country \([A-Z][A-Z]\):.*/\1/p' | head -1)
fi
[ -n "$COUNTRY" ] || COUNTRY=US

SSID=${SSID:-}
if [ -z "$SSID" ]; then
    mac=$(cat "$SYSFS/class/net/$IFACE/address" 2>/dev/null | tr -d ':' | tr -d '\n')
    [ -n "$mac" ] || mac=a1b2c3
    SSID="CGO3P_$(printf '%s' "$mac" | tail -c 6)"
fi

if [ -z "$HTTP_PORT" ]; then
    # The stock camera answers on :80, and OpenHD's web UI usually holds :80 on
    # this same host. Always bind the CGI to 8080 and redirect :80 for traffic
    # arriving on the AP card, so the two never fight over one port.
    HTTP_PORT=8080
fi
if [ "$HTTP_PORT" = 80 ]; then
    REDIRECT=0
else
    REDIRECT=1
fi

echo "  interface : $IFACE"
echo "  ssid      : $SSID"
echo "  5 GHz     : channel $CHANNEL, country $COUNTRY"
echo "  address   : 192.168.42.1"
echo "  cgi port  : $HTTP_PORT$([ "$REDIRECT" = 1 ] && echo ' (redirect from :80)')"
echo "  video in  : $SOURCE"

# --------------------------------------------------------------------------- #
# 3. keep the OS network managers away from the AP card
# --------------------------------------------------------------------------- #
say "detaching $IFACE from system network managers"
if [ -d /etc/NetworkManager/conf.d ]; then
    cat > /etc/NetworkManager/conf.d/99-cgo3-unmanaged.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:$IFACE
EOF
fi
if [ -f /etc/dhcpcd.conf ] && ! grep -q "^denyinterfaces $IFACE" /etc/dhcpcd.conf; then
    printf '\ndenyinterfaces %s\n' "$IFACE" >> /etc/dhcpcd.conf
fi

# --------------------------------------------------------------------------- #
# 4. configuration + files
# --------------------------------------------------------------------------- #
say "writing $ETC/config"
install -d "$ETC" "$LIB" "$SYSD"
cat > "$ETC/config" <<EOF
# Generated by setup.sh - re-run the installer instead of editing by hand.
IFACE=$IFACE
IP=192.168.42.1
PREFIX=24
SSID=$SSID
PASS=$PASS
CHANNEL=$CHANNEL
COUNTRY=$COUNTRY
HTTP_PORT=$HTTP_PORT
REDIRECT=$REDIRECT
RTSP_PORT=554
SOURCE=$SOURCE
FPS=$FPS
EOF
chmod 600 "$ETC/config"

sed -e "s|^interface=.*|interface=$IFACE|" \
    -e "s|^ssid=.*|ssid=$SSID|" \
    -e "s|^channel=.*|channel=$CHANNEL|" \
    -e "s|^country_code=.*|country_code=$COUNTRY|" \
    -e "s|^wpa_passphrase=.*|wpa_passphrase=$PASS|" \
    "$HERE/hostapd.conf" > "$ETC/hostapd.conf"
chmod 600 "$ETC/hostapd.conf"

cat > "$ETC/dnsmasq.conf" <<EOF
# DHCP only, no DNS: the ST16 only needs an address in 192.168.42.0/24.
interface=$IFACE
bind-dynamic
port=0
dhcp-range=192.168.42.10,192.168.42.100,255.255.255.0,12h
dhcp-option=3,192.168.42.1
dhcp-option=6,192.168.42.1
dhcp-authoritative
log-dhcp
EOF

install -m 755 "$HERE/cgo3_emulator.py" "$LIB/cgo3_emulator.py"
for s in net-up.sh net-down.sh start-camera.sh start-ap.sh start-dhcp.sh; do
    install -m 755 "$HERE/scripts/$s" "$LIB/$s"
done
for u in cgo3-net.service cgo3-ap.service cgo3-dhcp.service cgo3-camera.service; do
    install -m 644 "$HERE/systemd/$u" "$SYSD/$u"
done

# --------------------------------------------------------------------------- #
# 5. OpenHD: forward the decoded video to this host
# --------------------------------------------------------------------------- #
if [ "$TOUCH_OPENHD" = 1 ] && [ -f "$HARDWARE_CONF" ]; then
    say "pointing OpenHD video forwarding at 192.168.42.1"
    cp "$HARDWARE_CONF" "$HARDWARE_CONF.bak-cgo3" 2>/dev/null || true
    if [ "$DRY" = 1 ]; then
        echo "  (dry run, not editing $HARDWARE_CONF)"
    elif grep -q '^NW_MANUAL_FORWARDING_IPS=' "$HARDWARE_CONF"; then
        sed -i 's|^NW_MANUAL_FORWARDING_IPS=.*|NW_MANUAL_FORWARDING_IPS=192.168.42.1|' \
            "$HARDWARE_CONF"
        echo "  (backup: $HARDWARE_CONF.bak-cgo3)"
    else
        printf '\n[network]\nNW_MANUAL_FORWARDING_IPS=192.168.42.1\n' >> "$HARDWARE_CONF"
        echo "  (backup: $HARDWARE_CONF.bak-cgo3)"
    fi
elif [ "$TOUCH_OPENHD" = 1 ]; then
    echo
    echo "note: $HARDWARE_CONF not found, so OpenHD was not reconfigured."
    echo "      Make OpenHD send its video to 192.168.42.1:5600 yourself."
fi

# --------------------------------------------------------------------------- #
# 6. enable and start
# --------------------------------------------------------------------------- #
say "enabling services"
install -d "$SYSD"
if [ "$DRY" = 1 ]; then
    echo "  (dry run, not touching systemd)"
else
    systemctl daemon-reload
    systemctl enable cgo3-net.service cgo3-ap.service cgo3-dhcp.service \
        cgo3-camera.service >/dev/null 2>&1 || true
    systemctl restart cgo3-net.service || die "cgo3-net failed: journalctl -u cgo3-net"
    systemctl restart cgo3-ap.service || die "cgo3-ap failed: journalctl -u cgo3-ap"
    systemctl restart cgo3-dhcp.service || die "cgo3-dhcp failed: journalctl -u cgo3-dhcp"
    systemctl restart cgo3-camera.service || die "cgo3-camera failed: journalctl -u cgo3-camera"
    sleep 2
fi
say "status"
for u in cgo3-net cgo3-ap cgo3-dhcp cgo3-camera; do
    state=$(systemctl is-active "$u" 2>/dev/null || echo "not checked")
    printf '  %-14s %s\n' "$u" "$state"
done
printf '  address        %s\n' "$(ip -4 addr show "$IFACE" 2>/dev/null | awk '/inet / {print $2; exit}')"
printf '  video          rtsp://192.168.42.1:554/live\n'
printf '  cgi            http://192.168.42.1/cgi-bin/cgi?CMD=INDEX_PAGE\n'
printf '  wifi           "%s" / "%s" (5 GHz, channel %s)\n' "$SSID" "$PASS" "$CHANNEL"
cat <<EOF

Next steps on the ST16:
  1. System Setting -> Bind -> scan -> pick "$SSID" -> password "$PASS".
  2. If a "camera does not match" dialog appears, open System Setting -> Bind
     and select "$SSID" for the camera, or set the camera model to C-GO3-Pro.
  3. The camera preview then shows the OpenHD feed.
     RC sticks, arm/disarm and the 2.4 GHz telemetry keep working as before,
     because they never go through the camera Wi-Fi link.

Logs:  journalctl -u cgo3-camera -f
       journalctl -u cgo3-ap -f
EOF
