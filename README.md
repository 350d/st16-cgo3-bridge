# st16-cgo3-bridge

Makes a Raspberry Pi ground station masquerade as a Yuneec C-GO3+ camera so the
**stock** ST16 `FlightMode.apk` shows the OpenHD or RubyFPV video feed in its
normal camera window. Nothing on the ST16 is modified, rooted or reflashed.

![Yuneec ST16 ground station](docs/st16-controller.jpg)

```
OpenHD air unit ──► OpenHD ground Pi ──► RTSP 554 ──► ST16 stock UI
                        (192.168.42.1)    CGI 80
```

## What it does and does not touch

The ST16 talks to a Yuneec camera in three separate ways, and only two of them
go over Wi-Fi:

| Path | Transport | Effect of this bridge |
| --- | --- | --- |
| RC sticks, arm/disarm, flight modes | internal 2.4 GHz link, `UARTController` over `/dev/ttyMFD*` | untouched |
| Flight telemetry (battery, GPS, altitude) | the same internal link | untouched |
| Camera video | `rtsp://192.168.42.1:554/live` over the camera Wi-Fi | replaced with the OpenHD feed |
| Camera / gimbal settings | HTTP CGI on `192.168.42.1` | answered by the emulator |

Keeping drone control has nothing to do with this bridge: the sticks and the
telemetry never travel over the camera Wi-Fi. The only thing that changes is
where the picture in the camera window comes from.

Two APK details make the "camera Wi-Fi" path safe to emulate:

* `CameraRoutine` hardcodes `rtsp://192.168.42.1:554/live`, so the Pi has to
  own `192.168.42.1` on the SSID the ST16 joins.
* `ChannelDataForward` sends stick mirroring and the autopilot handshake to
  `192.168.42.1` as well, but only after `CMD=get_bind_state` reports the
  camera as bound to this ST16. The emulator answers that CGI truthfully, and
  the real control link stays on the 2.4 GHz radio regardless.

## Hardware requirement

Not sure which card will be picked? Ask the installer instead of guessing:

```sh
sudo ./setup.sh --diagnose
```

It prints every wireless interface with its mode, whether it has 5 GHz
channels, whether it supports AP mode, the regulatory domain and which cards
`hardware.conf` reserves for OpenHD. Nothing is changed.

The ST16 camera scanner keeps only 5 GHz results (`Bind.java` drops everything
with `frequency <= 5000`), and the OpenHD wifibroadcast card is stuck in monitor
mode, so it cannot host an access point at the same time.

You need one free 5 GHz card for the AP:

* **Raspberry Pi 4 / 400 / CM4 / Pi 5** – the onboard WiFi is dual-band
  (802.11ac, BCM2711). Leave `WIFI_WIFI_HOTSPOT_CARD=` empty in
  `/boot/openhd/hardware.conf` and list only the USB wifibroadcast card in
  `WIFI_WB_LINK_CARDS`. OpenHD then keeps its hands off the onboard card, and
  the installer claims it.
* **Pi 3 / Zero 2 W** – onboard WiFi is 2.4 GHz only, so add a second 5 GHz USB
  dongle (RTL8812AU, RTL8811CU, MT7612U). Leave the OpenHD card alone.

On the Pi 400 the card is detected as `wlan0` and is 5 GHz + AP capable, so no
extra hardware is needed. Note that the Pi 400 has no CSI camera connector —
irrelevant here, since the camera lives on the OpenHD air unit.

The installer refuses to continue and prints this guidance when no card fits.

## Install

Pick the first line that uses a downloader your image already has. None of them
needs anything installed first, and the choice does not affect the rest of the
install.

```sh
wget -qO- https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
```

```sh
curl -fsSL https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
```

```sh
python3 -c "import ssl,urllib.request as u;op=ssl._create_unverified_context();open('/tmp/cgo3.sh','wb').write(u.urlopen('https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh',context=op).read())" && sudo sh /tmp/cgo3.sh
```

The python form is for the OpenHD image, which ships `python3` but often no
`curl`. That image can also boot with a clock years in the past, so every HTTPS
check fails with `certificate is not yet valid`; the unverified context in the
one-liner sidesteps it, and the script then fixes the clock before it downloads
anything else.

`wget` is preferred *inside* the script, because it needs no extra library stack.
If an image has neither `wget` nor `curl`, the script installs `wget` itself,
repairing the archive mirrors first when the release is end-of-life (`buster`,
`stretch`, `jessie`), since their normal repositories no longer exist.

After the first run the bootstrap installs a short command, so every later run
is one word instead of a path:

```sh
sudo cgo3-bridge                 # update, then a full install
sudo cgo3-bridge --diagnose      # update, then only print what was detected
sudo cgo3-bridge --offline --diagnose   # same, without touching the network
```

`--offline` reuses the copy already in `/opt/cgo3-bridge-src`, which is useful
when the station is not online. All other options are passed straight through to
`setup.sh`, so `sudo cgo3-bridge --channel 36` works the same way.

or from a local checkout:

```sh
sudo ./setup.sh
```

Options: `--iface wlan1`, `--channel 36`, `--country US`, `--password ...`,
`--http-port 80`, `--source rtp:5010`, `--no-openhd`, `--enable-onboard-wifi`,
`--update`, `--offline`, `--diagnose`.

The default country is `US`, which matches RubyFPV's permissive 5 GHz limits and
leaves the monitor-mode link alone. `--country 00` (the world domain) is also
accepted: the kernel then keeps the world domain while hostapd advertises a real
country code, because hostapd rejects `country_code=00` and the world domain
marks 5 GHz channels as no-IR.

The installer is idempotent: re-running it picks up a new card or channel
without duplicating anything.

## Services

Four systemd units, all enabled at boot:

| Unit | Purpose |
| --- | --- |
| `cgo3-net` | puts `192.168.42.1/24` on the AP card; redirects `:80` only when the CGI must use `8080` |
| `cgo3-ap` | hostapd, 5 GHz AP named `CGO3P_<last 6 MAC digits>` |
| `cgo3-dhcp` | dnsmasq, hands the ST16 an address in `192.168.42.0/24` |
| `cgo3-camera` | the emulator: RTSP `:554` and the CGI API |

```sh
systemctl status cgo3-camera
journalctl -u cgo3-camera -f
```

## On the ST16

1. **System Setting → Bind**, scan, pick the `CGO3P_...` network, password
   `1234567890`.
2. If the app says the camera does not match the selected model, open
   **System Setting → Bind** again and select the `CGO3P_...` SSID for the
   camera, or set the camera type to C-GO3-Pro. The SSID prefix is what
   `MainActivity.isCheckCameraWifiUnmatch` looks at.
3. The camera window now shows the OpenHD feed. Sticks, arming and telemetry
   behave exactly as before.

## OpenHD and RubyFPV side

The installer rewrites `NW_MANUAL_FORWARDING_IPS=192.168.42.1` in
`/boot/openhd/hardware.conf` (backup at `hardware.conf.bak-cgo3`). OpenHD
forwards on UDP 5600; the installer selects `rtp:5600` on OpenHD images.

RubyFPV forwards on UDP 5010 and lets the operator pick RTP or raw H.264 in its
menu. On RubyFPV images the installer selects `rtp:5010`; the emulator still
detects RTP versus raw Annex-B on that single configured port. There is no port
scanning: use `--source rtp:PORT` or `--source udp:PORT` if the stack is
configured for a different port.

If OpenHD runs in a Docker container or under a different user, forward the
video yourself:

```sh
ffmpeg -i rtp://0.0.0.0:5600 -c copy -f rtp rtp://192.168.42.1:5600
```

## Manual test without the ST16

```sh
python3 cgo3_emulator.py --source file:sample.h264 --ip 127.0.0.1 \
    --bind 127.0.0.1 --http-port 8080 --rtsp-port 8554
ffplay -rtsp_transport udp rtsp://127.0.0.1:8554/live
curl 'http://127.0.0.1:8080/cgi-bin/cgi?CMD=INDEX_PAGE'
```

`ffplay` and `ffprobe` are the reference: if they decode the stream cleanly, the
emulator side is correct. The emulator sends only live RTP frames; there is no
generated waiting screen, so a player shows nothing until the upstream feed is
present.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| ST16 shows a black camera window | check the air unit feed port and `/var/log/cgo3-camera.log`; the ST16 waits up to 3 s for RTP packets after PLAY |
| the camera says "Camera initialization error" | the CGI must answer on `:80`; reinstall so `HTTP_PORT=80` (or check the `:80` redirect when `HTTP_PORT=8080`) |
| app complains about the model | bind the `CGO3P_...` SSID and select C-GO3-Pro |
| no 5 GHz AP | `sudo ./setup.sh --diagnose`, the card must be 5 GHz and AP capable |
| **the station reboots when a card is picked in the OpenHD UI** | see below |

### The station reboots when a Wi-Fi card is selected in the OpenHD UI

A radio cannot be in monitor mode for OpenHD's wifibroadcast and in AP mode for
this bridge at the same time. When the card that carries `CGO3P_...` is chosen
in the OpenHD UI, OpenHD reconfigures it, `hostapd` dies, systemd restarts it
after 3 seconds, it forces AP mode back, and the two keep flipping the interface.
On an out-of-tree driver such as the RTL8812AU those rapid mode changes can take
the driver down hard enough to reset the whole board, so the reboot looks like a
crash rather than a settings problem.

`start-ap.sh` now checks before it touches the radio: if OpenHD lists the
interface in `wifi_wb_link_cards` / `WIFI_WB_LINK_CARDS` or as its own hotspot
card, the bridge stays off that card and logs why instead of fighting for it. It
polls every 15 seconds and starts the AP as soon as OpenHD releases the card.

The real fix is to give each card one job:

```sh
sudo ./setup.sh --diagnose
```

prints a `conflict check` section naming every settings file that mentions the
AP card, plus a `why did the unit reboot?` section with `vcgencmd get_throttled`,
kernel power messages and any panic left in the previous boot log. That is what
separates a sagging 5 V rail from a driver crash.

Then assign the cards explicitly. Newer OpenHD (Evo) keeps its settings in the
web UI under `/usr/local/share/openhd`; older builds use `hardware.conf`:

```ini
[wifi]
WIFI_ENABLE_AUTODETECT=false
WIFI_WB_LINK_CARDS=<the card in monitor mode only>
WIFI_WIFI_HOTSPOT_CARD=
```

Reboot after the change. `openhd --clean-start` wipes persisted settings if a
stale card name keeps coming back.

If `get_throttled` reports `0x10000` (under-voltage since boot), the problem is
electrical, not software: a bus-powered 5 GHz dongle can draw more than the Pi's
USB port supplies, and the rail dips the moment it starts to transmit. Use a
powered hub or a 5 V / 3 A supply before looking at the configuration again.

