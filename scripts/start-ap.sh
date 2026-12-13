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
    if [ -n "$COUNTRY" ]; then
        iw reg set "$COUNTRY" 2>/dev/null || true
    fi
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
