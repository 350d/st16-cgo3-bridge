#!/bin/sh
# CGO3 bridge installer: makes a Raspberry Pi masquerade as a C-GO3+ camera so
# the stock Yuneec ST16 UI shows the OpenHD video feed on rtsp://<pi>:554/live.
#
# Idempotent and non-interactive: safe to re-run after a network or card change.
#
#   sudo ./setup.sh                  # detect everything, install, enable
#   sudo ./setup.sh --iface wlan1    # force the access-point card
#   sudo ./setup.sh --channel 36     # 5 GHz channel (149 by default)
#   sudo ./setup.sh --country US     # regulatory domain (US by default; 00 also allowed)
#   sudo ./setup.sh --no-openhd      # do not touch /boot/openhd/hardware.conf
#   sudo ./setup.sh --enable-onboard-wifi  # undo dtoverlay=disable-wifi, reboot
#   sudo ./setup.sh --update         # re-download this repo from GitHub, then run
#   sudo ./setup.sh --test-video     # replay a generated clip, no air unit needed
#   sudo ./setup.sh --no-placeholder # disable the "waiting for video" screen
#   sudo ./setup.sh --diagnose       # only print what was detected, change nothing
set -eu

# Start from a clean screen so a long install does not bury the first error.
# Ignored when there is no terminal (piped output, CI, systemd).
[ -t 1 ] && clear 2>/dev/null || true

IFACE=${IFACE:-}
CHANNEL=${CHANNEL:-}
COUNTRY=${COUNTRY:-}
PASS=${PASS:-1234567890}
HTTP_PORT=${HTTP_PORT:-}
SOURCE=${SOURCE:-}
FPS=${FPS:-30}
PLACEHOLDER=${PLACEHOLDER:-1}
TOUCH_OPENHD=${TOUCH_OPENHD:-1}

HERE=$(cd "$(dirname "$0")" && pwd)
ETC=${CGO3_ROOT:-}/etc/cgo3-bridge
LIB=${CGO3_ROOT:-}/usr/local/lib/cgo3-bridge
SYSD=${CGO3_ROOT:-}/etc/systemd/system
HARDWARE_CONF=${CGO3_ROOT:-}/boot/openhd/hardware.conf
# Newer OpenHD images keep the boot partition at /boot/firmware, and some
# builds put hardware.conf next to the OpenHD binaries instead.
find_hardware_conf() {
    for c in "${CGO3_ROOT:-}/boot/openhd/hardware.conf" \
             "${CGO3_ROOT:-}/boot/firmware/openhd/hardware.conf" \
             "${CGO3_ROOT:-}/etc/openhd/hardware.conf" \
             "${CGO3_ROOT:-}/usr/local/etc/openhd/hardware.conf"; do
        [ -f "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    # last resort: whatever the image actually shipped
    found=$(find "${CGO3_ROOT:-}/boot" "${CGO3_ROOT:-}/etc" -maxdepth 4 \
        -name 'hardware.conf' 2>/dev/null | head -1)
    [ -n "$found" ] && printf '%s\n' "$found"
    return 0
}
_found_conf=$(find_hardware_conf)
[ -n "$_found_conf" ] && HARDWARE_CONF=$_found_conf

# OpenHD Evo dropped hardware.conf entirely: its settings live in a JSON file
# under /usr/local/share/openhd, so there is nothing to edit here.
OPENHD_EVO_DIR=
for d in "${CGO3_ROOT:-}/usr/local/share/openhd" "${CGO3_ROOT:-}/etc/openhd"; do
    if [ -d "$d" ] && [ -z "$OPENHD_EVO_DIR" ]; then
        OPENHD_EVO_DIR=$d
    fi
done
# RubyFPV is a different project from OpenHD and is installed differently: it
# keeps everything under /home/pi/ruby, not in /usr/local/share/openhd. Its
# air and ground halves must also match exactly, and a mismatch is reported as
# "Video protocols have changed. You must update your vehicle".
RUBY_DIR=
for d in "${CGO3_ROOT:-}/home/pi/ruby" "${CGO3_ROOT:-}/root/ruby" \
         "${CGO3_ROOT:-}/usr/local/ruby" "${CGO3_ROOT:-}/opt/ruby"; do
    if [ -d "$d" ] && [ -z "$RUBY_DIR" ]; then
        RUBY_DIR=$d
    fi
done
SYSFS=${SYSFS_ROOT:-/sys}
# RubyFPV forwards on 5010, OpenHD on 5600/5800. Listening on all three by
# default means the bridge finds a working feed without the operator having to
# know which stack is in use.
SOURCE_DEFAULT="rtp:5010,5600,5800"
DRY=${DRY_RUN:-0}
# Also accepted from the environment, so --update can re-run this file with the
# same intent without having to re-pass the flags on the command line.
DIAGNOSE=${DIAGNOSE:-0}
ENABLE_ONBOARD=${ENABLE_ONBOARD:-0}
TEST_VIDEO=${TEST_VIDEO:-0}
UPDATE=${UPDATE:-0}

# SETUP_X=1 turns on shell tracing, so a silent stop can be pinned to a line.
[ "${SETUP_X:-0}" = 1 ] && set -x

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# set -e aborts on the first failing command without naming it, which once left
# an installer that "just stopped" with no message. CUR_STEP records where we
# are and on_exit reports it. Exactly one trap for the whole script, because a
# later `trap` call would silently replace an earlier one.
CUR_STEP=startup
say() { CUR_STEP=$*; printf '\n== %s\n' "$*"; }

on_exit() {
    rc=$?
    [ -n "${IW_TMP:-}" ] && rm -rf "$IW_TMP"
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 130 ] && [ "$rc" -ne 143 ]; then
        printf "\nerror: setup.sh stopped during \"%s\" (exit %s)\n" \
            "$CUR_STEP" "$rc" >&2
        printf "       re-run with  sudo SETUP_X=1 sh ./setup.sh ...  for a trace\n" >&2
    fi
}
trap on_exit EXIT
trap 'exit 143' INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --iface)     IFACE=$2; shift 2 ;;
        --channel)   CHANNEL=$2; shift 2 ;;
        --country)   COUNTRY=$2; shift 2 ;;
        --password)  PASS=$2; shift 2 ;;
        --http-port) HTTP_PORT=$2; shift 2 ;;
        --source)    SOURCE=$2; shift 2 ;;
        --no-placeholder) PLACEHOLDER=0; PLACEHOLDER_SET=1; shift ;;
        --no-openhd) TOUCH_OPENHD=0; shift ;;
        --enable-onboard-wifi) ENABLE_ONBOARD=1; shift ;;
        --test-video) TEST_VIDEO=1; shift ;;
        --update)    UPDATE=1; shift ;;
        --diagnose)  DIAGNOSE=1; shift ;;
        -h|--help)   sed -n '2,17p' "$0"; exit 0 ;;
        *)           die "unknown option $1" ;;
    esac
done

if [ "$UPDATE" = 1 ]; then
    say "updating the repository from GitHub"
    [ "$(id -u)" = 0 ] || die "--update needs sudo"
    # install.sh is the single downloader: it owns the wget/curl/python fallback
    # chain and the clock fix. Duplicating that here is how the two copies drift
    # apart, so hand the job over and let it re-run this setup.sh from the fresh
    # tree.
    if [ -f "$HERE/install.sh" ]; then
        BOOTSTRAP=$HERE/install.sh
    else
        # A tree fetched by an older install may not have it; the copy in
        # /usr/local/bin is installed by install.sh and is always current.
        BOOTSTRAP=${CGO3_ROOT:-}/usr/local/bin/cgo3-bridge
    fi
    [ -f "$BOOTSTRAP" ] \
        || die "install.sh not found next to setup.sh; re-run the one-line install"

    # setup.sh cannot pass --update back to itself or it would loop, so rebuild
    # the intent from the values already parsed.
    set --
    [ "$DIAGNOSE" = 1 ] && set -- "$@" --diagnose
    [ "$ENABLE_ONBOARD" = 1 ] && set -- "$@" --enable-onboard-wifi
    [ -n "$IFACE" ] && set -- "$@" --iface "$IFACE"
    [ -n "$CHANNEL" ] && set -- "$@" --channel "$CHANNEL"
    [ -n "$COUNTRY" ] && set -- "$@" --country "$COUNTRY"
    [ -n "$PASS" ] && set -- "$@" --password "$PASS"
    [ -n "$HTTP_PORT" ] && set -- "$@" --http-port "$HTTP_PORT"
    [ -n "$SOURCE" ] && set -- "$@" --source "$SOURCE"
    [ "$TOUCH_OPENHD" = 0 ] && set -- "$@" --no-openhd

    exec sh "$BOOTSTRAP" "$@"
fi

if [ "$DRY" = 1 ] || [ "$DIAGNOSE" = 1 ]; then
    echo "== skipping root check"
else
    [ "$(id -u)" = 0 ] || die "run with sudo"
fi
[ -f "$HERE/cgo3_emulator.py" ] || die "run this from the repository directory"

# --------------------------------------------------------------------------- #
# 0. bring the onboard radio back if the image switched it off
# --------------------------------------------------------------------------- #
if [ "$ENABLE_ONBOARD" = 1 ]; then
    say "re-enabling the onboard WiFi"
    changed=0
    for cfg in "${CGO3_ROOT:-}/boot/firmware/config.txt" "${CGO3_ROOT:-}/boot/config.txt"; do
        [ -f "$cfg" ] || continue
        grep -qE '^[[:space:]]*dtoverlay=(disable-wifi|pi3-disable-wifi)' "$cfg" || continue
        if [ "$DRY" = 1 ]; then
            echo "  (dry run) would drop disable-wifi from $cfg"
            changed=1
            continue
        fi
        cp "$cfg" "$cfg.bak-cgo3"
        sed -i -e '/^[[:space:]]*dtoverlay=disable-wifi[[:space:]]*$/d' \
               -e '/^[[:space:]]*dtoverlay=pi3-disable-wifi[[:space:]]*$/d' "$cfg"
        echo "  removed disable-wifi from $cfg (backup: $cfg.bak-cgo3)"
        changed=1
    done
    # The driver is often blocked in modprobe.d instead of (or in addition to)
    # config.txt, so clear that too or the radio stays invisible after a reboot.
    for f in "${CGO3_ROOT:-}"/etc/modprobe.d/*.conf; do
        [ -f "$f" ] || continue
        grep -qE '^[[:space:]]*blacklist[[:space:]]+(brcmfmac|brcmutil)' "$f" || continue
        changed=1
        if [ "$DRY" = 1 ]; then
            echo "  (dry run) would drop brcmfmac/brcmutil blacklist from $f"
            continue
        fi
        cp "$f" "$f.bak-cgo3"
        sed -i -e '/^[[:space:]]*blacklist[[:space:]]*brcmfmac/d' \
               -e '/^[[:space:]]*blacklist[[:space:]]*brcmutil/d' "$f"
        echo "  removed brcmfmac/brcmutil blacklist from $f (backup: $f.bak-cgo3)"
    done
    if command -v modinfo >/dev/null 2>&1 && ! modinfo brcmfmac >/dev/null 2>&1; then
        cat <<'EOF'

The running kernel has no brcmfmac module. If both config.txt and modprobe.d
are clean and the radio still does not appear, this OpenHD image ships a kernel
built without the onboard WiFi driver, and no setting can bring it back.
In that case a USB 5 GHz dongle is the only option.
EOF
    fi
    if [ "$changed" = 0 ]; then
        echo "  the onboard radio is already enabled, nothing to remove."
        echo "  continuing with the normal install."
    else
        cat <<'EOF'

The onboard radio comes back only after a reboot. Then:
  1. ip link | grep wl           # the new card is usually wlan1
  2. /boot/openhd/hardware.conf  # keep it out of WIFI_WB_LINK_CARDS
  3. sudo ./setup.sh             # installs the AP on that card

Reboot now with:  sudo reboot
EOF
        exit 0
    fi
fi

# --------------------------------------------------------------------------- #
# 1. packages
# --------------------------------------------------------------------------- #
if [ "$DIAGNOSE" = 1 ]; then
    echo "== skipping packages (diagnose)"
elif [ "$DRY" = 1 ]; then
    echo "== skipping apt-get (dry run)"
else
    say "installing packages"
    export DEBIAN_FRONTEND=noninteractive

    apt_ok() {
        apt-get -o Acquire::Check-Date=false -o Acquire::Check-Valid-Until=false \
            update -qq >/dev/null 2>&1
    }

    # A Pi without an RTC boots in the past. apt then treats every repository as
    # dated in the future: it answers "Release file ... is not valid yet", applies
    # none of them, and every install fails with "Unable to locate package".
    # setup.sh is the one that can actually fix the clock (it runs as root), and
    # it has to do so before the first apt call, not after a failure.
    fix_system_clock() {
        now=$(date -u +%s 2>/dev/null) || return 0
        hdr=
        if command -v python3 >/dev/null 2>&1; then
            hdr=$(python3 - <<'PY' 2>/dev/null
from urllib.request import urlopen
for host in ("http://deb.debian.org/", "http://legacy.raspbian.org/",
             "http://archive.debian.org/"):
    try:
        print(urlopen(host, timeout=8).headers.get("Date", ""))
        break
    except Exception:
        continue
PY
)
        fi
        if [ -z "$hdr" ] && command -v wget >/dev/null 2>&1; then
            hdr=$(wget -S --spider --timeout=8 -t 1 http://deb.debian.org/ 2>&1 \
                | sed -n 's/^[[:space:]]*Date:[[:space:]]*//p' | head -1)
        fi
        [ -n "$hdr" ] || return 0
        epoch=$(date -u -d "$hdr" +%s 2>/dev/null) || return 0
        if [ "$epoch" -gt "$((now + 300))" ] || [ "$epoch" -lt "$((now - 300))" ]; then
            if date -u -s "@$epoch" >/dev/null 2>&1; then
                echo "  clock was wrong, set to $(date -u 2>/dev/null)"
            fi
        fi
        return 0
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
        echo "  $codename is end-of-life, switching apt to archive mirrors"
        stamp=$(date +%s)
        for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
            [ -f "$f" ] && mv "$f" "$f.cgo3bak-$stamp"
        done
        rm -f /etc/apt/sources.list.d/*.sources 2>/dev/null || true
        {
            echo "deb [trusted=yes] http://legacy.raspbian.org/raspbian $codename main contrib non-free rpi firmware"
            echo "deb [trusted=yes] http://archive.debian.org/debian $codename main contrib non-free"
        } > /etc/apt/sources.list
        # Two different clock checks reject an old release:
        #   Check-Valid-Until  - the Release file has expired
        #   Check-Date         - the Release file is dated later than our clock
        # The second is what bites when the Pi boots without an RTC and sits in
        # the past: apt then answers "not valid yet" and resolves nothing.
        {
            echo 'Acquire::Check-Valid-Until "false";'
            echo 'Acquire::Check-Date "false";'
        } > /etc/apt/apt.conf.d/99-cgo3-eol
        apt-get update -qq >/dev/null 2>&1
    }

    fix_system_clock

    if command -v apt-get >/dev/null 2>&1; then
        if ! apt_ok; then
            apt_repair_eol || true
        fi
        # AllowInsecureRepositories covers the trusted=yes archive entries, and
        # Check-Date covers a clock that is still behind after the fix above.
        APT_OPTS="-o Acquire::AllowInsecureRepositories=true -o Acquire::Check-Date=false"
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

# The onboard radio comes back from a firmware enable in a soft-blocked state,
# which makes it invisible to a scan even though the device node exists.
if [ "$DIAGNOSE" != 1 ] && [ "$DRY" != 1 ]; then
    if command -v rfkill >/dev/null 2>&1; then
        rfkill unblock wifi 2>/dev/null || true
        rfkill unblock all 2>/dev/null || true
    fi
fi

# Cache `iw phy` output once per phy: it is slow and we query it several times.
IW_TMP=${TMPDIR:-/tmp}/cgo3-iw.$$
mkdir -p "$IW_TMP"

phy_of() {
    iw dev "$1" info 2>/dev/null | awk '/wiphy/ {print "phy" $2; exit}'
}

# onboard (brcmfmac/platform) or USB dongle? useful when deciding what to buy
bus_of() {
    dev_path=$(readlink -f "$SYSFS/class/net/$1/device" 2>/dev/null || true)
    case "$dev_path" in
        *"/usb"*) echo "usb" ;;
        "")       echo "?" ;;
        *)        echo "onboard" ;;
    esac
}

phy_info() {
    # $1 = phyN, prints the cached `iw phy` text
    phy=$1
    [ -n "$phy" ] || return 1
    cache="$IW_TMP/$phy"
    if [ ! -s "$cache" ]; then
        iw phy "$phy" info > "$cache" 2>/dev/null || return 1
    fi
    cat "$cache"
}

# Real output looks like:  "\t\t\t* 5745.0 MHz [149] (20.0 dBm)"
# so the asterisk and the decimals are optional, and the number is what matters.
supports_5g() {
    phy_info "$(phy_of "$1")" \
        | awk '/MHz/ {
                   for (i = 1; i <= NF; i++)
                       if ($i ~ /^[0-9]+(\.[0-9]+)?$/ && $i + 0 > 4900 && $i + 0 < 6000) {
                           found = 1; exit
                       }
               }
               END { exit(found ? 0 : 1) }'
}

supports_ap() {
    phy_info "$(phy_of "$1")" \
        | awk '/Supported interface modes/ {insec = 1; next}
               insec && /^\tBand|^[^\t ]/ {insec = 0}
               insec { for (i = 1; i <= NF; i++) if ($i == "AP") { found = 1; exit } }
               END { exit(found ? 0 : 1) }'
}

is_monitor() {
    [ "$(iw dev "$1" info 2>/dev/null | awk '/type/ {print $2}')" = monitor ]
}

# cards OpenHD owns for the air link must never be repurposed
openhd_cards() {
    [ -f "$HARDWARE_CONF" ] || return 0
    sed -n 's/^WIFI_WB_LINK_CARDS=//p' "$HARDWARE_CONF" 2>/dev/null | tr ', ' '\n\n'
}

describe_card() {
    name=$1
    phy=$(phy_of "$name")
    fiveg=$(supports_5g "$name" && echo yes || echo no)
    ap=$(supports_ap "$name" && echo yes || echo no)
    mode=$(iw dev "$name" info 2>/dev/null | awk '/type/ {print $2}')
    bus=$(bus_of "$name")
    printf '  %-8s phy=%-6s mode=%-10s 5GHz=%-3s AP=%-3s %s\n' \
        "$name" "${phy:-?}" "${mode:-?}" "$fiveg" "$ap" "$bus"
}

# Explain why a card was skipped, so the operator knows what to change.
skip_reason() {
    name=$1
    case "$reserved" in *" $name "*) echo "reserved for OpenHD in hardware.conf"; return;; esac
    is_monitor "$name" && { echo "in monitor mode (OpenHD air link)"; return; }
    supports_5g "$name" || { echo "no 5 GHz channels"; return; }
    supports_ap "$name" || { echo "no AP mode support"; return; }
    echo "usable"
}

if [ "$DIAGNOSE" = 1 ]; then
    echo "=== wireless interfaces ==="
    found=0
    for dev in "$SYSFS"/class/net/*; do
        [ -d "$dev/wireless" ] || continue
        found=1
        describe_card "$(basename "$dev")"
    done
    [ "$found" = 1 ] || echo "  (none - no driver loaded?)"
    echo
    echo "=== rfkill ==="
    if command -v rfkill >/dev/null 2>&1; then
        rfkill list 2>/dev/null | sed 's/^/  /' || echo "  (rfkill returned nothing)"
        if rfkill list wifi 2>/dev/null | grep -q 'Soft blocked: yes'; then
            echo "  WARNING: a radio is soft blocked; hostapd cannot use it."
            echo "           fix: sudo rfkill unblock wifi"
        fi
    else
        echo "  rfkill not installed"
    fi
    echo
    echo "=== regulatory domain ==="
    iw reg get 2>/dev/null | head -6 | sed 's/^/  /'
    echo
    echo "=== cards reserved for OpenHD ($HARDWARE_CONF) ==="
    if [ -f "$HARDWARE_CONF" ]; then
        grep -E '^WIFI_(WB_LINK_CARDS|WIFI_HOTSPOT_CARD)=' "$HARDWARE_CONF" \
            | sed 's/^/  /' || echo "  (no WIFI_* entries)"
    else
        echo "  not found. searched:"
        for c in /boot/openhd/hardware.conf /boot/firmware/openhd/hardware.conf \
                 /etc/openhd/hardware.conf /usr/local/etc/openhd/hardware.conf; do
            echo "    $c"
        done
        echo "  OpenHD will not forward video until this file is found or set by hand."
        echo "  Locate it with:"
        echo "    sudo find / -name hardware.conf -not -path '*/proc/*' 2>/dev/null"
    fi
    echo
    echo "=== board ==="
    printf '  model: '; cat "${CGO3_ROOT:-}/proc/device-tree/model" 2>/dev/null \
        || cat /proc/device-tree/model 2>/dev/null | tr -d '\0'; echo
    printf '  kernel: '; uname -r
    printf '  python: '; python3 -V 2>&1
    echo
    echo "=== why did the unit reboot? ==="
    # A 5 V rail that dips when a USB card starts to transmit and a kernel
    # panic both look the same from outside: the box drops and comes back.
    # These sources tell them apart, and both symptoms were seen here when the
    # USB card was selected while hostapd already held the other one.
    if command -v vcgencmd >/dev/null 2>&1; then
        _thr=$(vcgencmd get_throttled 2>/dev/null || true)
        echo "  ${_thr:-vcgencmd returned nothing}"
        case "$_thr" in
            *throttled=0x0)
                echo "  no undervoltage is latched since boot" ;;
            *)
                echo "  WARNING: throttling bits are set."
                echo "           0x1 / 0x10000 = under-voltage now / since boot"
                echo "           0x2 / 0x20000 = arm frequency capped"
                echo "           0x4 / 0x40000 = currently throttled"
                echo "           A USB card that sags the 5 V rail sets 0x10000 and"
                echo "           the Pi resets the instant the card starts to TX." ;;
        esac
    else
        echo "  vcgencmd not available (not a Raspberry Pi?)"
    fi
    echo "  kernel power / usb messages since boot:"
    _pw=$(dmesg 2>/dev/null \
        | grep -iE 'under-voltage|over-current|voltage|throttl|usb [0-9-]+: *(reset|disconnect)' \
        | tail -8 | sed 's/^/    /')
    [ -n "$_pw" ] && printf '%s\n' "$_pw" || echo "    (none)"
    echo "  how the previous boot ended (panic / oops / watchdog):"
    if command -v journalctl >/dev/null 2>&1; then
        _prev=$(journalctl -b -1 -k --no-pager 2>/dev/null \
            | grep -iE 'kernel panic|Oops|BUG:|watchdog|Unable to handle' \
            | tail -6 | sed 's/^/    /')
        [ -n "$_prev" ] && printf '%s\n' "$_prev" || echo "    (no panic in the previous kernel log)"
        echo "  last lines the previous boot managed to write:"
        _last=$(journalctl -b -1 --no-pager 2>/dev/null | tail -4 | sed 's/^/    /')
        [ -n "$_last" ] && printf '%s\n' "$_last" || echo "    (no previous boot log)"
        echo "  boots on record:"
        _boots=$(journalctl --list-boots --no-pager 2>/dev/null | tail -4 | sed 's/^/    /')
        [ -n "$_boots" ] && printf '%s\n' "$_boots" || echo "    (none)"
    else
        echo "    journald unavailable"
    fi
    echo "  driver loaded for a USB card:"
    _mods=$(lsmod 2>/dev/null | grep -iE '8812|8811|8821|8822|8814|88XX|88x2|mt76' | sed 's/^/    /')
    [ -n "$_mods" ] && printf '%s\n' "$_mods" || echo "    (no out-of-tree realtek/mt76 module)"
    echo
    echo "=== conflict check: does OpenHD claim the access-point card? ==="
    # A card cannot be in monitor mode for wifibroadcast and host an AP at the
    # same time. If OpenHD lists the AP card as a link card it reconfigures the
    # radio underneath hostapd, and that is the moment the unit dies.
    _ap=
    _cfgfile="${CGO3_ROOT:-}/etc/cgo3-bridge/config"
    if [ -f "$_cfgfile" ]; then
        _ap=$(sed -n 's/^IFACE=//p' "$_cfgfile" 2>/dev/null | head -1)
        echo "  bridge access point is on: ${_ap:-unknown}"
    else
        echo "  bridge not installed yet (no $_cfgfile)"
    fi
    _ohd_files=$HARDWARE_CONF
    for _d in "${CGO3_ROOT:-}/usr/local/share/openhd" \
              "${CGO3_ROOT:-}/usr/local/share/OpenHD/SysUtils" \
              "${CGO3_ROOT:-}/etc/openhd"; do
        [ -d "$_d" ] || continue
        for _f in "$_d"/*.json "$_d"/*.conf; do
            [ -f "$_f" ] && _ohd_files="$_ohd_files $_f"
        done
    done
    _clash=
    for _f in $_ohd_files; do
        [ -f "$_f" ] || continue
        echo "  $(basename "$_f"): cards mentioned = $(grep -oE 'wlan[0-9]+' "$_f" 2>/dev/null \
            | sort -u | tr '\n' ' ')"
        if [ -n "$_ap" ] && grep -q "\"*$_ap\"*" "$_f" 2>/dev/null; then
            _clash="$_clash $_f"
        fi
    done
    if [ -n "$_clash" ] && [ -n "$_ap" ]; then
        echo "  CONFLICT: $_ap is named in$_clash"
        echo "  OpenHD will try to drive that radio while hostapd runs on it."
        echo "  Fix it where OpenHD keeps its settings, then reboot:"
        echo "    newer OpenHD (Evo): the web UI owns the card list under"
        echo "      /usr/local/share/openhd - set the wifibroadcast card to the"
        echo "      OTHER interface and leave the hotspot card empty."
        echo "    older OpenHD: edit $HARDWARE_CONF"
        echo "      WIFI_ENABLE_AUTODETECT=false"
        echo "      WIFI_WB_LINK_CARDS=<the monitor card only>"
        echo "      WIFI_WIFI_HOTSPOT_CARD="
    elif [ -n "$_ap" ]; then
        echo "  no conflict: $_ap is not listed in any OpenHD settings file"
    fi
    echo
    echo "=== onboard WiFi disabled by the image? ==="
    showed=0
    for cfg in /boot/firmware/config.txt /boot/config.txt; do
        [ -f "${CGO3_ROOT:-}$cfg" ] || continue
        showed=1
        if grep -qE '^[[:space:]]*dtoverlay=disable-wifi' "${CGO3_ROOT:-}$cfg"; then
            echo "  FOUND  dtoverlay=disable-wifi in $cfg"
            echo "         the onboard radio is switched off in the firmware;"
            echo "         remove that line and reboot to get it back"
        elif grep -qE 'dtoverlay=disable-wifi' "${CGO3_ROOT:-}$cfg"; then
            echo "  FOUND  #dtoverlay=disable-wifi (commented out) in $cfg"
        else
            echo "  no disable-wifi in $cfg"
        fi
    done
    [ "$showed" = 1 ] || echo "  (no config.txt found)"
    echo
    echo "=== driver blacklists / kernel ==="
    found_bl=0
    for f in "${CGO3_ROOT:-}"/etc/modprobe.d/*.conf; do
        [ -f "$f" ] || continue
        if grep -qE '^[[:space:]]*blacklist[[:space:]]+(brcmfmac|brcmutil)' "$f"; then
            echo "  FOUND  driver blacklisted in $f"
            grep -E '^[[:space:]]*blacklist[[:space:]]+(brcmfmac|brcmutil)' "$f" \
                | sed 's/^/         /'
            found_bl=1
        fi
    done
    [ "$found_bl" = 1 ] || echo "  no brcmfmac/brcmutil blacklist"
    if command -v modinfo >/dev/null 2>&1; then
        if modinfo brcmfmac >/dev/null 2>&1; then
            echo "  brcmfmac module present in this kernel"
        else
            echo "  NO brcmfmac module in this kernel (driver not built in)"
        fi
    fi
    echo
    echo "=== usb wireless adapters ==="
    if command -v lsusb >/dev/null 2>&1; then
        lsusb 2>/dev/null | grep -iE 'wireless|wlan|802.11|realtek|ralink|atheros|mediatek' \
            | sed 's/^/  /' || echo "  (no wireless adapter on USB)"
    else
        echo "  lsusb not installed"
    fi
    echo
    echo "=== video source (does anything arrive on 5010/5600/5800?) ==="
    echo "  listening sockets:"
    if command -v ss >/dev/null 2>&1; then
        ss -lunp 2>/dev/null | awk 'NR==1 || /:5010|:5600|:5800|:554 |:8080/ {print "    " $0}'
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lunp 2>/dev/null | awk 'NR==1 || /:5010|:5600|:5800/ {print "    " $0}'
    else
        echo "    (neither ss nor netstat available)"
    fi
    echo "  ALL udp listeners (find the video port here):"
    if command -v ss >/dev/null 2>&1; then
        ss -lunp 2>/dev/null | awk '/udp|UNCONN/ {print "    " $0}' | head -20
    fi
    if [ -n "$RUBY_DIR" ]; then
        echo
        echo "=== RubyFPV detected: $RUBY_DIR ==="
        # Ruby talks to the air unit over its own radio protocol, like OpenHD.
        # For the ST16 it must forward the stream over the LAN as RTP, which is
        # what this bridge listens for.
        for b in ruby_start ruby_controller ruby_rt_station ruby_central; do
            [ -x "$RUBY_DIR/$b" ] && echo "  $b present"
        done
        if [ -x "$RUBY_DIR/ruby_central" ]; then
            echo "  controller version: $("$RUBY_DIR/ruby_central" -ver 2>/dev/null || echo unknown)"
        fi
        echo "  Ruby compares build numbers, and the message names the side to fix:"
        echo "    \"update your vehicle\"    -> the vehicle build is OLDER than this"
        echo "                                controller, so the drone must update"
        echo "    \"update your controller\" -> the vehicle build is NEWER, so the"
        echo "                                controller must update"
        echo "  Either way the fix is the normal Ruby update, not a reflash:"
        echo "    Menu -> Vehicle -> Management -> Update   (OTA, keep it powered)"
        echo "  and the vehicle can only update through this paired controller, so"
        echo "  a weak link aborts it mid-way. Raise the radio power first and do"
        echo "  not stand between the antennas while it runs."
        echo "  then turn on forwarding so this host can receive the feed:"
        echo "    Menu -> Controller -> Network (or Video) -> Video forward to ETH"
        echo "    choose RTP, note the port (Ruby documents 5010 as default)"
        echo "    Raw is not usable here: nothing in this image can repackage it"
        echo "  and point the bridge at that port:"
        echo "    sudo bash /opt/cgo3-bridge-src/setup.sh --source rtp:5010"
    fi
    echo "  FPV stack processes and their sockets:"
    # Match the binary names both stacks actually use: OpenHD ships ohd_video,
    # ohd_interface and wifibroadcast, RubyFPV ships ruby_start, ruby_controller,
    # ruby_rt_station and ruby_central. A narrow pattern once made a live stack
    # look absent.
    _hits=0
    if command -v pgrep >/dev/null 2>&1; then
        for p in $(pgrep -f 'openhd|qopenhd|ohd_|wifibroadcast|wfb-ng|openhd_sys|ruby_start|ruby_controller|ruby_rt_station|ruby_central' \
                    2>/dev/null | head -8); do
            echo "    pid $p: $(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | cut -c1-100)"
            _hits=1
        done
    fi
    [ "$_hits" = 1 ] || echo "    (no FPV stack process is running right now)"
    echo "  FPV stack service units (running):"
    if command -v systemctl >/dev/null 2>&1; then
        _u=$(systemctl list-units --type=service --no-pager --all 2>/dev/null \
             | awk '/openhd|ohd_|qopenhd|wifibroadcast/ {print "    " $1 " " $3 " " $4}')
        [ -n "$_u" ] && printf '%s\n' "$_u" || echo "    (no matching unit)"
    else
        echo "    (no systemctl on this host)"
    fi
    echo "  FPV stack unit files (stopped and failed included):"
    if command -v systemctl >/dev/null 2>&1; then
        _f=$(systemctl list-unit-files --no-pager 2>/dev/null \
             | awk '/openhd|ohd_|qopenhd|wifibroadcast/ {print "    " $1 " " $2}')
        [ -n "$_f" ] && printf '%s\n' "$_f" || echo "    (no matching unit file)"
    else
        echo "    (no systemctl on this host)"
    fi
    echo "  FPV stack binaries on disk:"
    _b=
    for d in "${CGO3_ROOT:-}/usr/local/bin" "${CGO3_ROOT:-}/usr/bin" \
             "${CGO3_ROOT:-}/opt" "${CGO3_ROOT:-}/usr/local/sbin"; do
        for n in openhd openhd_sys_utils ohd_video ohd_interface wifibroadcast; do
            # `[ -e ] && echo` returns non-zero on a miss, which aborts the
            # whole installer under set -e; use an if instead.
            if [ -e "$d/$n" ]; then
                _b="$_b    $d/$n
"
            fi
        done
    done
    [ -n "$_b" ] && printf '%s' "$_b" || echo "    (none in the usual places)"
    if [ -z "$_b" ] && [ "${DIAGNOSE_DEEP:-0}" = 1 ]; then
        echo "  deep search (DIAGNOSE_DEEP=1):"
        find / -maxdepth 6 \( -name 'openhd' -o -name 'ohd_*' -o -name 'openhd_sys_utils' \) \
            -not -path '*/proc/*' -not -path '*/sys/*' 2>/dev/null \
            | head -10 | sed 's/^/    /' || true
    elif [ -z "$_b" ]; then
        echo "    run with DIAGNOSE_DEEP=1 for a filesystem-wide search"
    fi
    echo "  interfaces (is a video stream arriving on any of them?):"
    if command -v ip >/dev/null 2>&1; then
        ip -brief addr 2>/dev/null | sed 's/^/    /'
    fi
    echo "  emitter side (the FPV stack writes video here, should not be 0):"
    if command -v nstat >/dev/null 2>&1; then
        nstat -az 2>/dev/null | awk 'NR==1 || /Udp/ {print "    " $0}'
    else
        echo "    nstat not installed; use: ss -uan | head"
    fi
    echo "  camera service log (last lines):"
    if [ -s "${CGO3_ROOT:-}/var/log/cgo3-camera.log" ]; then
        tail -n 12 "${CGO3_ROOT:-}/var/log/cgo3-camera.log" | sed 's/^/    /'
    elif command -v journalctl >/dev/null 2>&1; then
        journalctl -u cgo3-camera -n 12 --no-pager 2>/dev/null \
            | sed 's/^/    /' || echo "    (journald has no entries, check /var/log/cgo3-camera.log)"
    fi
    echo
    echo "=== installed files (paths must agree) ==="
    if [ -f "${CGO3_ROOT:-}/usr/local/lib/cgo3-bridge/cgo3_emulator.py" ]; then
        echo "  emulator: /usr/local/lib/cgo3-bridge/cgo3_emulator.py (ok)"
    else
        echo "  emulator MISSING at /usr/local/lib/cgo3-bridge/cgo3_emulator.py"
    fi
    if grep -q '/usr/local/lib/cgo3-bridge/cgo3_emulator.py' \
            "${CGO3_ROOT:-}/usr/local/lib/cgo3-bridge/start-camera.sh" 2>/dev/null; then
        echo "  start-camera.sh points at it (ok)"
    else
        echo "  start-camera.sh points somewhere else - service will crash:"
        grep -n 'exec' "${CGO3_ROOT:-}/usr/local/lib/cgo3-bridge/start-camera.sh" \
            2>/dev/null | sed 's/^/    /' || echo "    (start-camera.sh absent)"
    fi
    echo
    if [ -n "$RUBY_DIR" ]; then
        # Everything below this point is OpenHD-specific (hardware.conf, Evo
        # JSON settings, the openhd binary). On a RubyFPV host none of it
        # exists, and printing "OpenHD not found" for each one looks like a
        # fault when it is simply a different project.
        echo "=== OpenHD settings ==="
        echo "  skipped: this host runs RubyFPV ($RUBY_DIR), not OpenHD"
        exit 0
    fi
    echo "=== OpenHD settings (Evo keeps JSON, not hardware.conf) ==="
    if [ -n "$OPENHD_EVO_DIR" ]; then
        echo "  directory: $OPENHD_EVO_DIR"
        ls -1 "$OPENHD_EVO_DIR" 2>/dev/null | sed 's/^/    /'
        # whatever the build calls the file, the card names inside must match
        # the cards that are actually in monitor mode now.
        echo "  card names mentioned in those files:"
        grep -rhoE '"?(WIFI_WB_LINK_CARDS|wifi_wb_link_cards)"?[^,}]*' \
            "$OPENHD_EVO_DIR" 2>/dev/null | sed 's/^/    /' | head -5 \
            || echo "    (none found)"
    else
        echo "  no /usr/local/share/openhd or /etc/openhd on this system"
        echo "  this build predates hardware.conf and Evo settings alike"
    fi
    echo
    echo "=== OpenHD version (the air unit must report the SAME string) ==="
    # A ground/air mismatch shows up as "video protocol was updated": the link
    # still carries telemetry but the video stream is refused. Print whatever
    # the installed build says so it can be compared with QOpenHD's air version.
    _ver=
    # Only OpenHD's own files count. /etc/os-release is Raspbian's version
    # ("10 (buster)") and reporting it as the OpenHD version is misleading.
    for f in "${CGO3_ROOT:-}/usr/local/share/openhd/version.txt" \
             "${CGO3_ROOT:-}/usr/local/share/openhd/openhd_version" \
             "${CGO3_ROOT:-}/etc/openhd/version.txt"; do
        [ -f "$f" ] || continue
        _ver=$(head -1 "$f" 2>/dev/null)
        [ -n "$_ver" ] && { echo "  from $f: $_ver"; break; }
    done
    if [ -z "$_ver" ] && command -v dpkg-query >/dev/null 2>&1; then
        _ver=$(dpkg-query -W -f='${Version}' openhd 2>/dev/null || true)
        [ -n "$_ver" ] && echo "  openhd package: $_ver"
    fi
    if [ -z "$_ver" ]; then
        for b in "${CGO3_ROOT:-}/usr/local/bin/openhd" \
                 "${CGO3_ROOT:-}/usr/bin/openhd"; do
            [ -x "$b" ] || continue
            _ver=$("$b" --version 2>/dev/null | head -1)
            [ -n "$_ver" ] && { echo "  $b --version: $_ver"; break; }
        done
    fi
    [ -n "$_ver" ] || echo "  (version not found; read it from QOpenHD instead)"
    exit 0
fi

# When --iface is given explicitly, trust the operator but say what it looks like.
if [ -n "$IFACE" ]; then
    describe_card "$IFACE"
    case "$IFACE" in
        "") die "empty --iface" ;;
    esac
    if [ ! -d "$SYSFS/class/net/$IFACE/wireless" ]; then
        die "$IFACE is not a wireless interface"
    fi
    supports_5g "$IFACE" || echo "warning: $IFACE does not list any 5 GHz channel; the ST16 will not see the AP"
    supports_ap "$IFACE" || echo "warning: $IFACE does not advertise AP mode; hostapd will likely fail"
    is_monitor "$IFACE" && echo "warning: $IFACE is in monitor mode; it must be managed for hostapd"
fi

first_monitor_card() {
    for dev in "$SYSFS"/class/net/*; do
        name=$(basename "$dev")
        [ -d "$dev/wireless" ] || continue
        is_monitor "$name" && { echo "$name"; return 0; }
    done
    return 0
}

if [ -z "$IFACE" ]; then
    reserved=" $(openhd_cards | tr '\n' ' ') "

    # Interface numbering changes once a second radio appears: the onboard card
    # usually takes wlan0 and pushes the OpenHD dongle to wlan1. The name stored
    # in hardware.conf then points at the wrong card and the video link dies.
    # The mode is what tells them apart - the card in monitor mode is OpenHD's.
    mon=$(first_monitor_card)
    if [ -n "$mon" ]; then
        mismatch=0
        for r in $reserved; do
            [ "$r" = "$mon" ] && continue
            is_monitor "$r" && continue
            mismatch=1
        done
        if [ "$mismatch" = 1 ]; then
            say "OpenHD card name is stale in $HARDWARE_CONF"
            echo "  configured: $(openhd_cards | tr '\n' ' ')"
            echo "  actually in monitor mode: $mon"
            if [ "$TOUCH_OPENHD" = 1 ] && [ -f "$HARDWARE_CONF" ]; then
                if [ "$DRY" = 1 ]; then
                    echo "  (dry run) would set WIFI_WB_LINK_CARDS=$mon"
                else
                    cp "$HARDWARE_CONF" "$HARDWARE_CONF.bak-cgo3" 2>/dev/null || true
                    sed -i "s|^WIFI_WB_LINK_CARDS=.*|WIFI_WB_LINK_CARDS=$mon|" \
                        "$HARDWARE_CONF"
                    echo "  re-pointed WIFI_WB_LINK_CARDS to $mon (backup kept)"
                fi
            else
                echo "  fix it yourself: WIFI_WB_LINK_CARDS=$mon"
            fi
            reserved=" $mon "
        fi
    fi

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
    {
        echo "error: no wireless card is both 5 GHz capable and free for an access point."
        echo
        echo "Cards found on this system:"
        for dev in "$SYSFS"/class/net/*; do
            [ -d "$dev/wireless" ] || continue
            describe_card "$(basename "$dev")" | sed 's/^/ /'
        done

        # Distinguish "one card, already used by OpenHD" from "no card at all":
        # the first case needs a second dongle, the second one needs drivers.
        wireless_count=0
        usable_count=0
        monitor_count=0
        for dev in "$SYSFS"/class/net/*; do
            [ -d "$dev/wireless" ] || continue
            wireless_count=$((wireless_count + 1))
            if is_monitor "$(basename "$dev")"; then
                monitor_count=$((monitor_count + 1))
            elif supports_5g "$(basename "$dev")" && supports_ap "$(basename "$dev")"; then
                usable_count=$((usable_count + 1))
            fi
        done

        echo
        if [ "$wireless_count" = 0 ]; then
            cat <<'EOF'
No wireless interface is present at all. Either the driver is not loaded or
the card is not connected. Check with:
    rfkill list
    dmesg | tail -20
    lsusb
EOF
        elif [ "$monitor_count" -ge 1 ] && [ "$usable_count" = 0 ]; then
            # On Pi 4 / 400 / CM4 the onboard radio is often disabled in the
            # firmware, which is why only the OpenHD dongle shows up.
            onboard_disabled=0
            for cfg in "${CGO3_ROOT:-}/boot/firmware/config.txt" \
                       "${CGO3_ROOT:-}/boot/config.txt"; do
                [ -f "$cfg" ] || continue
                grep -qE '^[[:space:]]*dtoverlay=disable-wifi' "$cfg" \
                    && onboard_disabled=1
            done
            if [ "$onboard_disabled" = 1 ]; then
                cat <<'EOF'
The onboard WiFi is disabled in the firmware: /boot/config.txt (or
/boot/firmware/config.txt) contains  dtoverlay=disable-wifi

On a Pi 4 / 400 / CM4 that line hides the dual-band radio that could serve as
the camera AP. To use it instead of buying a dongle:

    sudo sed -i '/^[[:space:]]*dtoverlay=disable-wifi/d' /boot/config.txt
    sudo reboot

Then make sure OpenHD does not claim it, in /boot/openhd/hardware.conf:
    WIFI_WB_LINK_CARDS=<only the USB card>
    WIFI_WIFI_HOTSPOT_CARD=

and run the installer again. The new card appears as wlan1.
EOF
            else
                cat <<'EOF'
Every wireless card on this system is already used by OpenHD (monitor mode).
A card in monitor mode cannot host an access point at the same time, so this
build needs a SECOND wireless interface for the camera AP.
EOF
            fi
            cat <<'EOF'

  * Raspberry Pi 4 / 400 / CM4: the onboard dual-band radio can host the AP.
      sudo cgo3-bridge --enable-onboard-wifi   # removes disable-wifi, then reboot
      sudo reboot
    If it still does not appear after the reboot, run:
      sudo cgo3-bridge --diagnose
    and check "driver blacklists / kernel" for brcmfmac.
  * Any other board (Pi 3, Zero 2 W): plug in a second 5 GHz USB dongle.
    RTL8812AU, RTL8811CU and MT7612U are known to work in AP mode.

The ST16 only lists 5 GHz networks (Bind.java keeps frequency > 5000), so the
new card must support 5 GHz, not just 2.4 GHz.
EOF
        else
            cat <<'EOF'
A card was found but none qualifies. Check the reasons above, then either free
the card for the access point or plug in a second 5 GHz dongle, and re-run
    sudo ./setup.sh --diagnose
EOF
        fi
    } >&2
    exit 1
fi

# An already installed config remembers the country and channel the operator
# chose. Without this, every re-run falls back to US/149 and silently breaks a
# working access point, which is exactly what happened after --test-video.
PREV_COUNTRY=
PREV_CHANNEL=
PREV_SOURCE=
PREV_PLACEHOLDER=
if [ -f "$ETC/config" ]; then
    PREV_COUNTRY=$(sed -n 's/^COUNTRY=//p' "$ETC/config" 2>/dev/null | head -1)
    PREV_CHANNEL=$(sed -n 's/^CHANNEL=//p' "$ETC/config" 2>/dev/null | head -1)
    PREV_SOURCE=$(sed -n 's/^SOURCE=//p' "$ETC/config" 2>/dev/null | head -1)
    PREV_PLACEHOLDER=$(sed -n 's/^PLACEHOLDER=//p' "$ETC/config" 2>/dev/null | head -1)
fi

[ -n "$COUNTRY" ] || COUNTRY=${PREV_COUNTRY:-US}
[ -n "$CHANNEL" ] || CHANNEL=${PREV_CHANNEL:-}

# hostapd rejects the special world code "00" (only A-Z letters are accepted),
# and the world domain marks every 5 GHz channel NO-IR, so an AP cannot beacon
# there. When the operator asks for "00", keep the kernel on the world domain
# as RubyFPV expects, but let hostapd advertise a real 5 GHz country.
AP_COUNTRY=$COUNTRY
if [ "$AP_COUNTRY" = "00" ]; then
    AP_COUNTRY=US
fi

# A disabled waiting screen must stay disabled across re-runs, otherwise a
# routine installer run silently brings back a screen the operator turned off.
if [ -z "${PLACEHOLDER_SET:-}" ] && [ -n "$PREV_PLACEHOLDER" ]; then
    PLACEHOLDER=$PREV_PLACEHOLDER
fi

# The video source is stack-specific: RubyFPV forwards on 5010, some OpenHD
# builds use 5600, a test clip is a file. A fixed default would silently
# override the operator's choice on every re-run, so keep whatever is installed.
if [ -z "$SOURCE" ]; then
    if [ "$TEST_VIDEO" = 1 ]; then
        # --test-video sets its own SOURCE below, never inherit a stale one.
        SOURCE=$SOURCE_DEFAULT
    else
        SOURCE=${PREV_SOURCE:-$SOURCE_DEFAULT}
    fi
fi

# A card can list 5 GHz channels but still refuse to transmit on them: the
# regulatory domain (or the card's own firmware) may forbid that exact one.
# Channel 149 is often blocked in ETSI countries, so fall back to 36.
channel_enabled_5g() {
    # $1 = channel number. Real iw output: " * 5745 MHz [149] (20.0 dBm)"
    # or "(disabled)" / "(no IR)" when the channel cannot transmit.
    phy_info "$(phy_of "$IFACE")" 2>/dev/null | awk -v want="$1" '
        /MHz/ {
            freq = ""; num = ""
            for (i = 1; i <= NF; i++) {
                if (freq == "" && $i ~ /^[0-9]+(\.[0-9]+)?$/) freq = $i
                if ($i ~ /^\[[0-9]+\]$/) {
                    num = $i
                    gsub(/[\[\]]/, "", num)
                }
            }
            if (freq != "" && freq + 0 >= 4900 && freq + 0 <= 6000) {
                if (num != "" && num + 0 == want) {
                    if ($0 ~ /disabled|no IR|radar/) { print "blocked"; exit }
                    print "ok"; exit
                }
                if (num == "" && want == 0) { print "ok"; exit }
            }
        }'
}
if [ -n "$CHANNEL" ]; then
    verdict=$(channel_enabled_5g "$CHANNEL")
    if [ "$verdict" = "blocked" ]; then
        echo "warning: channel $CHANNEL is not usable in country $AP_COUNTRY"
        echo "         (the card or the regulatory domain forbids it)"
    fi
else
    # In ETSI countries the firmware channel table often drops the upper band
    # (149+) once the country is applied, and hostapd then dies right after
    # "Continue interface setup after channel list update". The lower band is
    # indoor-legal and always present, so start there for those countries.
    case "$AP_COUNTRY" in
        AT|BE|BG|HR|CY|CZ|DK|EE|FI|FR|DE|GR|HU|IE|IT|LV|LT|LU|MT|NL|PL|PT|RO|SK|SI|ES|SE|GB|UK|CH|NO|IS|LI|TR|RU|UA)
            CHANNEL=36
            echo "note: $AP_COUNTRY is an ETSI country, starting on channel 36"
            echo "      (the 149+ band is often dropped by the card's firmware)"
            ;;
        *)
            if [ "$(channel_enabled_5g 149)" = "blocked" ]; then
                CHANNEL=$([ "$(channel_enabled_5g 36)" = "blocked" ] && echo 40 || echo 36)
                echo "note: channel 149 is blocked in country $AP_COUNTRY, using $CHANNEL instead"
            else
                CHANNEL=149
            fi
            ;;
    esac
fi
[ -n "$CHANNEL" ] || CHANNEL=149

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
AP_NOTE=
if [ "$AP_COUNTRY" != "$COUNTRY" ]; then
    AP_NOTE=" (AP advertises $AP_COUNTRY)"
fi
echo "  5 GHz     : channel $CHANNEL, country $COUNTRY$AP_NOTE"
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
# wpa_supplicant keeps the interface in managed mode and fights hostapd for it;
# hostapd then exits cleanly (status=0) and the network never appears.
if [ "$DRY" != 1 ]; then
    if command -v systemctl >/dev/null 2>&1; then
        systemctl stop "wpa_supplicant@$IFACE" 2>/dev/null || true
        systemctl disable "wpa_supplicant@$IFACE" 2>/dev/null || true
        systemctl stop wpa_supplicant 2>/dev/null || true
    fi
    if command -v wpa_cli >/dev/null 2>&1; then
        wpa_cli -i "$IFACE" terminate 2>/dev/null || true
    fi
fi

# --------------------------------------------------------------------------- #
# 4. configuration + files
# --------------------------------------------------------------------------- #
say "writing $ETC/config"
if [ "$DRY" = 1 ]; then
    echo "  (dry run, not writing $ETC/config, $ETC/hostapd.conf or $ETC/dnsmasq.conf)"
else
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
PLACEHOLDER=$PLACEHOLDER
EOF
chmod 600 "$ETC/config"

sed -e "s|^interface=.*|interface=$IFACE|" \
    -e "s|^ssid=.*|ssid=$SSID|" \
    -e "s|^channel=.*|channel=$CHANNEL|" \
    -e "s|^country_code=.*|country_code=$AP_COUNTRY|" \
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
# The waiting screen caches its encoded clip here; the emulator creates the
# directory itself, but doing it now means the first render after boot does not
# have to.
install -d -m 755 /var/cache/cgo3-bridge
for s in net-up.sh net-down.sh start-camera.sh start-ap.sh start-dhcp.sh \
         make-test-clip.sh; do
    install -m 755 "$HERE/scripts/$s" "$LIB/$s"
done
for u in cgo3-net.service cgo3-ap.service cgo3-dhcp.service cgo3-camera.service; do
    install -m 644 "$HERE/systemd/$u" "$SYSD/$u"
done

# A short command is the whole point of a comfortable reinstall: without it every
# later run is "sudo bash /opt/cgo3-bridge-src/setup.sh --diagnose". install.sh
# does this too, but a checkout run directly from the repo would otherwise
# never get it.
if [ -f "$HERE/install.sh" ]; then
    install -d -m 755 "${CGO3_ROOT:-}/usr/local/bin"
    install -m 755 "$HERE/install.sh" "${CGO3_ROOT:-}/usr/local/bin/cgo3-bridge"
    echo "  installed the 'cgo3-bridge' command"
fi
fi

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

    # OpenHD must not grab $IFACE for wifibroadcast: a card cannot be in monitor
    # mode and host an access point at once. Keep it out of the card list and
    # switch autodetect off, otherwise OpenHD re-adds every wireless interface.
    if grep -q '^WIFI_ENABLE_AUTODETECT=true' "$HARDWARE_CONF" 2>/dev/null; then
        if [ "$DRY" = 1 ]; then
            echo "  (dry run) would set WIFI_ENABLE_AUTODETECT=false for $IFACE"
        else
            sed -i 's|^WIFI_ENABLE_AUTODETECT=.*|WIFI_ENABLE_AUTODETECT=false|' \
                "$HARDWARE_CONF"
            echo "  autodetect disabled so OpenHD leaves $IFACE alone"
        fi
    fi
    if grep -q '^WIFI_WB_LINK_CARDS=.*'"$IFACE" "$HARDWARE_CONF" 2>/dev/null; then
        if [ "$DRY" = 1 ]; then
            echo "  (dry run) would drop $IFACE from WIFI_WB_LINK_CARDS"
        else
            kept=$(sed -n 's/^WIFI_WB_LINK_CARDS=//p' "$HARDWARE_CONF" \
                | tr ',' '\n' | tr -d ' ' | grep -v "^$IFACE$" | paste -sd, -)
            sed -i "s|^WIFI_WB_LINK_CARDS=.*|WIFI_WB_LINK_CARDS=$kept|" "$HARDWARE_CONF"
            echo "  removed $IFACE from WIFI_WB_LINK_CARDS (now: ${kept:-empty})"
        fi
    fi
elif [ "$TOUCH_OPENHD" = 1 ]; then
    echo
    if [ -n "$OPENHD_EVO_DIR" ]; then
        cat <<EOF
note: this looks like OpenHD Evo - no hardware.conf, settings in $OPENHD_EVO_DIR
      Evo has no "forward to IP" switch, so the video has to be relayed locally.
      Check what OpenHD already sends on this host, then relay it to the AP:
          ss -lunp | grep -E '5600|5800'
          ffmpeg -i rtp://127.0.0.1:5600 -c copy -f rtp rtp://192.168.42.1:5600

      In the OpenHD web UI enable the wifi hotspot / local network, or set
      NW_MANUAL_FORWARDING_IPS there; the emulator listens on 5600 and 5800.
EOF
    else
        echo "note: $HARDWARE_CONF not found, so OpenHD was not reconfigured."
        echo "      Make OpenHD send its video to 192.168.42.1:5600 yourself."
    fi
fi

# --------------------------------------------------------------------------- #
# 5b. optional: prove the ST16 side works without any air unit
# --------------------------------------------------------------------------- #
if [ "$TEST_VIDEO" = 1 ]; then
    say "preparing a test clip (no air unit needed)"
    if [ "$DRY" = 1 ]; then
        echo "  (dry run, not building the clip)"
    elif [ -x "$LIB/make-test-clip.sh" ]; then
        if clip=$("$LIB/make-test-clip.sh" /opt/cgo3-bridge/test.h264); then
            sed -i "s|^SOURCE=.*|SOURCE=file:/opt/cgo3-bridge/test.h264|" \
                "$ETC/config"
            echo "  emulator now replays $clip in a loop"
            echo "  the ST16 should show colour bars instead of black"
        else
            echo "  could not build the clip, see the error above"
        fi
    else
        echo "  make-test-clip.sh is not installed"
    fi
fi

# --------------------------------------------------------------------------- #
# 6. enable and start
# --------------------------------------------------------------------------- #
say "enabling services"
install -d "$SYSD"
if [ "$DRY" = 1 ]; then
    echo "  (dry run, not touching systemd)"
else
    # On failure show the service's own log line (systemd redirects stdout/stderr
    # of the bridge units there), so the error is visible without asking the
    # operator to dig through journalctl first.
    net_log() {
        _l=/var/log/cgo3-net.log
        case "$1" in
            cgo3-ap*)     _l=/var/log/cgo3-ap.log ;;
            cgo3-camera*) _l=/var/log/cgo3-camera.log ;;
        esac
        if [ -s "$_l" ]; then
            tail -n 3 "$_l" | sed 's/^/  /' >&2
        fi
    }
    start_unit() {
        if ! systemctl restart "$1"; then
            echo "error: $1 failed, last log lines:" >&2
            net_log "$1"
            echo "  full log: journalctl -u $1 or /var/log/cgo3-${1%.service}.log" >&2
            die "$1 failed"
        fi
    }
    systemctl daemon-reload
    systemctl enable cgo3-net.service cgo3-ap.service cgo3-dhcp.service \
        cgo3-camera.service >/dev/null 2>&1 || true
    start_unit cgo3-net.service
    start_unit cgo3-ap.service
    start_unit cgo3-dhcp.service
    start_unit cgo3-camera.service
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

Logs (journald is empty on most OpenHD images, so these files are the source):
  tail -f /var/log/cgo3-camera.log
  tail -f /var/log/cgo3-ap.log
EOF

# Show why a unit died right away instead of leaving the operator with a bare
# "failed" line and an empty journal.
if [ "$DRY" != 1 ]; then
    for pair in cgo3-ap:cgo3-ap cgo3-camera:cgo3-camera; do
        unit=${pair%%:*}; log=/var/log/${pair##*:}.log
        if [ "$(systemctl is-active "$unit" 2>/dev/null)" != "active" ]; then
            say "$unit is not running, last log lines"
            if [ -s "$log" ]; then
                tail -n 15 "$log" | sed 's/^/  /'
            else
                echo "  (no log at $log yet)"
                echo "  try: systemctl status $unit --no-pager"
            fi
        fi
    done
fi

# The last unknown after a clean install is whether video actually reaches the
# emulator, because everything else can look healthy while the port stays empty.
if [ "$DRY" != 1 ]; then
    sleep 3
    say "is video arriving from the FPV stack?"
    log=/var/log/cgo3-camera.log
    if [ -s "$log" ] && grep -q 'video is now arriving' "$log"; then
        echo "  yes: $(grep 'video is now arriving' "$log" | tail -1)"
    elif [ -s "$log" ]; then
        echo "  not yet - nothing has arrived on the video ports."
        if command -v ss >/dev/null 2>&1; then
            echo "  sockets on this host:"
            ss -lunp 2>/dev/null | awk '/:5010|:5600|:5800/ {print "    " $0}'
        fi
        cat <<EOF
  The FPV stack (RubyFPV or OpenHD) is either not feeding this host or is
  using another port. Find its stream, then point the emulator at it:
      ss -lunp | grep -E '5010|5600|5800|OVD|rtsp'
  If it keeps video on a different port, re-run with the real one:
      sudo bash /opt/cgo3-bridge-src/setup.sh --source rtp:PORT
EOF
    else
        echo "  no log yet at $log"
    fi
    rtsp_n=$(ss -ltn 2>/dev/null | grep -c ':554 ' || true)
    echo "  RTSP for the ST16: ${rtsp_n:-0} listener(s) on :554"
fi
