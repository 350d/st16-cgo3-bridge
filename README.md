# st16-cgo3-bridge

Makes a Raspberry Pi ground station masquerade as a Yuneec C-GO3+ camera so the
**stock** ST16 `FlightMode.apk` shows the OpenHD video feed in its normal camera
window. Nothing on the ST16 is modified, rooted or reflashed.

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

On the ground Pi, with the OpenHD card already working:

```sh
curl -fsSL https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/install.sh | sudo sh
```

OpenHD images usually ship no `curl`. When that fails, use Python, which is
always present because OpenHD itself needs it:

```sh
wget -qO- https://raw.githubusercontent.com/350d/st16-cgo3-bridge/main/scripts/fetch.py | sudo python3 - --diagnose
```

Both accept the same options, for example `... | sudo python3 - --enable-onboard-wifi`.
Keep the arguments after the script, not after `sh`, or they are dropped.

or from a local checkout:

```sh
sudo ./setup.sh
```

Options: `--iface wlan1`, `--channel 36`, `--country DE`, `--password ...`,
`--http-port 8080`, `--source rtp:5600`, `--no-openhd`, `--enable-onboard-wifi`,
`--update`, `--diagnose`.

The installer is idempotent: re-running it picks up a new card or channel
without duplicating anything.

## Services

Four systemd units, all enabled at boot:

| Unit | Purpose |
| --- | --- |
| `cgo3-net` | puts `192.168.42.1/24` on the AP card, redirects `:80` to the CGI port when needed |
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

## OpenHD side

The installer rewrites `NW_MANUAL_FORWARDING_IPS=192.168.42.1` in
`/boot/openhd/hardware.conf` (backup at `hardware.conf.bak-cgo3`). Older builds
always use UDP 5600; newer ones may also mirror to 5800, so the emulator listens
on both by default (`--source rtp:5600,5800`) and follows whichever starts
carrying video.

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
emulator side is correct.
