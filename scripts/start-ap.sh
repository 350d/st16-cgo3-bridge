#!/bin/sh
# Run hostapd in the foreground so systemd can supervise it.
#
# Some cards accept a channel in `iw phy` output but then drop it once the
# regulatory domain is applied, and hostapd dies right after
# "Continue interface setup after channel list update". In that case retrying
# the same channel forever keeps the service in an auto-restart loop and the
# network never appears, so walk a list of candidates instead.
set -u

. /etc/cgo3-bridge/config

CONF=/etc/cgo3-bridge/hostapd.conf
TMP=/run/cgo3-hostapd.conf

prepare() {
    rfkill unblock wlan 2>/dev/null || true
    rfkill unblock all 2>/dev/null || true
    # hostapd refuses to start when the control socket directory is missing.
    mkdir -p /var/run/hostapd 2>/dev/null || true
    # Anything still managing this interface will fight for it; hostapd then
    # exits cleanly and the network never appears.
    systemctl stop "wpa_supplicant@$IFACE" 2>/dev/null || true
    iw dev "$IFACE" set type __ap 2>/dev/null || true
    # A real country here would override RubyFPV's own "00" world domain for
    # every card, including its monitor-mode link. "00" is not sent to iw
    # because the global domain is already the default; hostapd still carries
    # the real country_code from hostapd.conf so the AP can beacon on 5 GHz.
    if [ -n "$COUNTRY" ] && [ "$COUNTRY" != "00" ]; then
        iw reg set "$COUNTRY" 2>/dev/null || true
    fi
}

# OpenHD and this access point cannot share one radio: OpenHD needs the card in
# monitor mode for wifibroadcast, hostapd needs it in AP mode. When the operator
# picks this card in the OpenHD UI, OpenHD reconfigures it underneath hostapd.
# hostapd then dies, systemd restarts it after 3 s, it forces __ap again, and
# the two keep flipping the interface. On an out-of-tree RTL8812AU those rapid
# mode changes can take the driver down hard enough to reset the whole Pi, which
# is exactly what "the station reboots when I select the USB card" looks like.
#
# So rather than fight for the card, yield: if OpenHD lists it, stay out of the
# way and retry slowly. Each retry is cheap and logged, and nothing touches the
# radio while OpenHD owns it.
ohd_claims_card() {
    # Hardware.conf of the pre-Evo builds.
    for conf in /boot/openhd/hardware.conf /boot/firmware/openhd/hardware.conf \
                /etc/openhd/hardware.conf /usr/local/etc/openhd/hardware.conf; do
        [ -f "$conf" ] || continue
        # Only the wifibroadcast list matters. The hotspot key means OpenHD
        # itself wants to run the AP here, which also excludes us.
        if sed -n 's/^WIFI_WB_LINK_CARDS=//p; s/^WIFI_WIFI_HOTSPOT_CARD=//p' "$conf" \
                2>/dev/null | tr ',; ' '\n\n\n' | grep -qx "$IFACE"; then
            return 0
        fi
    done
    # Evo and newer keep the same values in JSON under these directories.
    for dir in /usr/local/share/openhd /usr/local/share/OpenHD/SysUtils \
               /etc/openhd; do
        [ -d "$dir" ] || continue
        for f in "$dir"/*.json; do
            [ -f "$f" ] || continue
            if sed -n 's/.*"wifi_wb_link_cards"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p; s/.*"wifi_hotspot_card"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
                    "$f" 2>/dev/null | tr ',; ' '\n\n\n' | grep -qx "$IFACE"; then
                return 0
            fi
        done
    done
    return 1
}

# Yielding is not the same as giving up: OpenHD may drop the card again when the
# operator changes the setting back, so keep polling, just never touch the radio
# while it is claimed.
wait_while_claimed() {
    [ -d "/sys/class/net/$IFACE" ] || return 0
    if ! ohd_claims_card; then
        return 0
    fi
    printf 'cgo3-ap: %s is claimed by OpenHD, leaving it alone\n' "$IFACE"
    printf 'cgo3-ap: the camera AP is down until OpenHD releases %s\n' "$IFACE"
    printf 'cgo3-ap: pick the OTHER card for wifibroadcast in the OpenHD UI\n'
    while ohd_claims_card; do
        sleep 15
    done
    printf 'cgo3-ap: OpenHD released %s, starting the access point\n' "$IFACE"
}

# A card that refuses the configured channel usually accepts one of these.
# The lower band goes first: it is indoor-legal across ETSI and rarely dropped.
candidates() {
    printf '%s\n' "$CHANNEL" 36 40 44 48 149 153 157 161 | awk '!seen[$0]++'
}

# Skip channels the kernel already marks as unusable, so a doomed attempt does
# not cost a full restart cycle.
channel_usable() {
    iw phy "$(iw dev "$IFACE" info 2>/dev/null | awk '/wiphy/ {print "phy" $2; exit}')" \
        info 2>/dev/null \
        | awk -v want="$1" '
            /MHz/ {
                freq = ""; num = ""
                for (i = 1; i <= NF; i++) {
                    if (freq == "" && $i ~ /^[0-9]+(\.[0-9]+)?$/) freq = $i
                    if ($i ~ /^\[[0-9]+\]$/) { num = $i; gsub(/[\[\]]/, "", num) }
                }
                if (freq != "" && freq + 0 >= 4900 && freq + 0 <= 6000) {
                    if (num != "" && num + 0 == want) {
                        if ($0 ~ /disabled|no IR/) exit 1
                        exit 0
                    }
                }
            }
            END { }'
}

try_channel() {
    ch=$1
    if ! channel_usable "$ch"; then
        printf 'cgo3-ap: channel %s marked unusable, skipping\n' "$ch"
        return 1
    fi
    sed "s|^channel=.*|channel=$ch|" "$CONF" > "$TMP"
    printf 'cgo3-ap: trying channel %s\n' "$ch"
    /usr/sbin/hostapd "$TMP" &
    pid=$!
    sleep 3
    if kill -0 "$pid" 2>/dev/null; then
        # Still alive: this channel works. Hand the process to systemd.
        printf 'cgo3-ap: started on channel %s\n' "$ch"
        wait "$pid"
        exit $?
    fi
    wait "$pid" 2>/dev/null
    printf 'cgo3-ap: channel %s refused, trying the next one\n' "$ch"
    return 1
}

# The claim check must run before anything touches the radio: `prepare` switches
# the interface to AP mode, and doing that while OpenHD holds the card is the
# first half of the tug-of-war that resets the Pi.
wait_while_claimed

prepare

for ch in $(candidates); do
    if try_channel "$ch"; then
        exit 0
    fi
done

# Nothing worked: stay in the foreground with the configured channel so systemd
# restarts the unit and the log keeps showing why.
printf 'cgo3-ap: no usable 5 GHz channel, last attempt was %s\n' "$CHANNEL"
exec /usr/sbin/hostapd -dd "$CONF"
