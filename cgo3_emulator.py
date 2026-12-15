#!/usr/bin/env python3
"""
CGO3 / CGO3+ camera emulator for Yuneec ST16 ground stations.

Emulates everything FlightMode.apk (com.yuneec.flightmode) expects from a real
Yuneec camera sitting on 192.168.42.1:

  1. HTTP CGI API   http://192.168.42.1/cgi-bin/cgi?CMD=...   (port 80)
  2. RTSP server    rtsp://192.168.42.1:554/live              (port 554, UDP RTP)
  3. H.264 source   raw Annex-B (udp:PORT), RTP (rtp:PORT),
                    a file (file:PATH) or stdin

Constraints taken from the decompiled app itself, not from guesses:
  * RtspClient.sendRequestSetup() requires the SETUP reply to contain
    "client_port=A-B ... server_port=C-D"  (Response.rexegTransport).
  * SdpParser.getVideoTrack() requires an "a=control" attribute.
  * RtspClient reads the SDP body by Content-Length (no chunked body).
  * VideoRenderer binds RTP on its local port and RTCP on local port + 1.
  * sprop-parameter-sets in the SDP are parsed but never installed into the
    decoder, so SPS/PPS must be repeated in-band before every IDR slice.
  * ChannelDataForward polls CMD=get_bind_state and compares
    binded_client_address with /sys/class/net/wlan0/address of the ST16.

Usage:
  sudo python3 cgo3_emulator.py --source rtp:5010 --ip 192.168.42.1
  python3 cgo3_emulator.py --source file:sample.h264 --http-port 8080 \
      --rtsp-port 8554 --ip 127.0.0.1
"""

import argparse
import functools
import json
import random
import re
import socket
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# --------------------------------------------------------------------------- #
# camera state shared by the HTTP and the RTSP side
# --------------------------------------------------------------------------- #


class CameraState:
    def __init__(self):
        self.lock = threading.RLock()
        self.client_mac = "00:00:00:00:00:00"
        self.status = "vf"                  # "vf" or "record"
        self.cam_mode = 1                   # 0 = photo, 1 = video
        self.record_time = 0
        self.video_mode = "1920x1080F30"
        self.photo_mode = 0
        self.photo_format = "jpg"
        self.sd_free = 28000                # MB
        self.sd_total = 32000
        self.rtsp_res = "720P"
        self.audio_sw = 0
        self.wifi_rate = 9
        self.pano = 0

    def snapshot(self):
        with self.lock:
            return {
                "cam_mode": self.cam_mode,
                "status": self.status,
                "record_time": self.record_time,
                "video_mode": self.video_mode,
                "sdfree": self.sd_free,
                "sdtotal": self.sd_total,
                "iq_type": 0,
                "white_balance": 0,
                "exposure_value": "0.0",
                "ae_enable": 1,
                "audio_sw": self.audio_sw,
                "iso_value": "100",
                "shutter_time": "60",
                "photo_format": self.photo_format,
                "audio_enable": 0,
                "awb_lock": 0,
                "rtsp_res": self.rtsp_res,
                "photo_mode": self.photo_mode,
                "photo_num": 0,
                "photo_times": 0,
                "ev_step": 0.0,
                "interval_ms": 0,
                "cam_scene": 0,
                "left_time": 0,
                "metering_mode": 1,
                "x_ratio": 0.5,
                "y_ratio": 0.5,
                "layers": 0,
                "pitch": 0,
                "yaw": 0,
                "timer_photo_sta": 0,
            }


STATE = CameraState()

# --------------------------------------------------------------------------- #
# HTTP CGI API
# --------------------------------------------------------------------------- #

OK = {"rval": 0, "msg_id": 1}

FW_VERSION = "CGO3_EMU_1.0.0"
SERVER_MAC = "c0:ff:ee:00:00:01"


def cgi_handle(cmd, query):
    with STATE.lock:
        if cmd in ("INDEX_PAGE", "GET_STATUS"):
            body = dict(OK)
            body.update(STATE.snapshot())
            return body
        if cmd == "GET_FW_VERSION":
            return {"rval": 0, "YUNEEC_ver": FW_VERSION, "soft_ver": 1000}
        if cmd == "GET_FW_VERSION_IN_DEVICES":
            return {"rval": 0, "camera_ver": FW_VERSION, "soft_ver": 1000}
        if cmd == "get_bind_state":
            # the ST16 compares this with its own wlan0 MAC, so echo whatever
            # was actually bound: "yes" only after request_bind arrived
            bound = STATE.client_mac != "00:00:00:00:00:00"
            return {
                "rval": 0,
                "isbinded": "yes" if bound else "no",
                "binded_client_address": STATE.client_mac,
            }
        if cmd == "request_bind":
            mac = query.get("client_mac_address", "")
            if mac:
                STATE.client_mac = mac.lower()
            return {"rval": 0, "result": "ok", "server_mac_address": SERVER_MAC}
        if cmd in ("SET_RTSP_VID", "SET_SETTING"):
            for key in ("Reslution", "Resolution", "resolution", "value"):
                if key in query:
                    STATE.rtsp_res = query[key]
                    break
            return dict(OK)
        if cmd == "GET_RTSP_VID":
            return {"rval": 0, "param": STATE.rtsp_res}
        if cmd == "GET_VIDEO_MODE":
            return {"rval": 0, "video_mode": STATE.video_mode}
        if cmd == "SET_VIDEO_MODE":
            STATE.video_mode = query.get("video_mode", STATE.video_mode)
            return dict(OK)
        if cmd == "GET_CAM_MODE":
            return {"rval": 0, "cam_mode": STATE.cam_mode}
        if cmd == "SET_CAM_MODE":
            try:
                STATE.cam_mode = int(query.get("mode", STATE.cam_mode))
            except ValueError:
                pass
            return dict(OK)
        if cmd == "GET_PHOTO_MODE":
            return {"rval": 0, "photo_mode": STATE.photo_mode}
        if cmd == "SET_PHOTO_MODE":
            try:
                STATE.photo_mode = int(query.get("MODE", STATE.photo_mode))
            except ValueError:
                pass
            return dict(OK)
        if cmd == "GET_PHOTO_FORMAT":
            return {"rval": 0, "param": STATE.photo_format}
        if cmd == "SET_PHOTO_FORMAT":
            STATE.photo_format = query.get("format", query.get("value", STATE.photo_format))
            return dict(OK)
        if cmd == "START_RECORD":
            STATE.status = "record"
            STATE.record_time = 0
            return dict(OK)
        if cmd == "STOP_RECORD":
            STATE.status = "vf"
            return dict(OK)
        if cmd in ("TAKE_PHOTO", "STOP_SHUTTER", "STOP_VF", "REST_VF",
                   "START_CAMERA", "STOP_CAMERA", "SET_TIME", "RESET_DEFAULT",
                   "RESET_STATUS", "SET_WIFI_SPEED"):
            if cmd == "SET_WIFI_SPEED":
                STATE.wifi_rate = query.get("speed_rate", STATE.wifi_rate)
            return dict(OK)
        if cmd == "GET_SPACE":
            return {"rval": 0, "param": STATE.sd_total}
        if cmd == "GET_SPACE_FREE":
            return {"rval": 0, "param": STATE.sd_free}
        if cmd == "GET_BATTERY_LEVEL":
            return {"rval": 0, "param": 100}
        if cmd == "GET_REC_TIME":
            return {"rval": 0, "param": STATE.record_time}
        if cmd == "DETECT_CARD":
            return {"rval": 0, "param": 1}
        if cmd == "GET_PANORAMA_STATUS":
            return {"rval": 0, "param": STATE.pano, "status": 0}
        if cmd == "GET_WIFI_SPEED":
            return {"rval": 0, "param": STATE.wifi_rate}
        if cmd == "GET_CARD_FORMAT":
            return {"rval": 0, "param": 0}
        if cmd == "GET_AUDIO_SW":
            return {"rval": 0, "param": STATE.audio_sw}
        if cmd == "GET_AE_ENABLE":
            return {"rval": 0, "param": 1}
        if cmd == "GET_IQ_TYPE":
            return {"rval": 0, "param": 0}
        if cmd == "GET_WHITEBLANCE_MODE":
            return {"rval": 0, "param": 0}
        if cmd == "GET_METERING_MODE":
            return {"rval": 0, "param": 1}
        if cmd == "GET_FOV":
            return {"rval": 0, "param": 0}
        if cmd == "GET_EXPOSURE_VALUE":
            return {"rval": 0, "param": "0.0"}
        if cmd == "GET_SH_TM_ISO":
            return {"rval": 0, "param": "100"}
        if cmd == "GET_PHOTO_SIZE":
            return {"rval": 0, "param": "4000x3000"}
        if cmd == "GET_VIDEO_STANDARD":
            return {"rval": 0, "param": 0}
        if cmd == "GET_PHOTOMODE":
            return {"rval": 0, "param": STATE.photo_mode}
        if cmd == "GET_SETTING":
            # merged response used by the C-GO3+ settings page
            body = {"rval": 0}
            body.update({
                "ae_enable": 1,
                "white_balance": 0,
                "exposure_value": "0.0",
                "iq_type": 0,
                "metering_mode": 1,
                "shutter_time": "60",
                "iso_value": "100",
                "photo_size": "4000x3000",
                "video_standard": 0,
                "audio_sw": STATE.audio_sw,
            })
            return body
        if cmd == "FORMAT_CARD":
            return dict(OK)
    # every remaining SET_* command: acknowledge and keep the UI responsive
    return dict(OK)


class CgiHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "Yuneec-CGO3-EMU/1.0"
    verbose = True

    def log_message(self, fmt, *args):
        if self.verbose:
            sys.stderr.write("[cgi] %s\n" % (fmt % args))

    def _send(self, code, body, ctype="application/json"):
        raw = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Server", "Ambarella")
        # the app authenticates with Basic YWRtaW46OTk5OQ== (admin:9999) but a
        # real camera only challenges when the header is missing; answering 200
        # keeps HttpClient happy either way
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        path, _, qs = self.path.partition("?")
        query = {}
        for pair in qs.split("&"):
            if "=" in pair:
                k, _, v = pair.partition("=")
                query[k] = v
        if path.startswith("/cgi-bin/cgi"):
            self._send(200, json.dumps(cgi_handle(query.get("CMD", ""), query),
                                       separators=(",", ":")))
            return
        if path.startswith("/DCIM"):
            # media listing is parsed with a filename regex, empty is fine
            self._send(200, "<html><body></body></html>", "text/html")
            return
        self._send(200, "<html><body>CGO3 emulator</body></html>", "text/html")

    def do_POST(self):
        self.do_GET()

    def do_HEAD(self):
        self._send(200, b"", "text/html")


# --------------------------------------------------------------------------- #
# H.264 source
# --------------------------------------------------------------------------- #

SPS_NAL = 7
PPS_NAL = 8
AUD_NAL = 9
IDR_NAL = 5
SLICE_NAL = 1


def _rbsp(nal):
    """Strip emulation prevention bytes (00 00 03 -> 00 00) from a NAL body."""
    data = nal[1:]
    out = bytearray()
    i = 0
    n = len(data)
    while i < n:
        if i + 2 < n and data[i] == 0 and data[i + 1] == 0 and data[i + 2] == 3:
            out += b"\x00\x00"
            i += 3
        else:
            out.append(data[i])
            i += 1
    return bytes(out)


def read_ue(data):
    """Read the first exp-Golomb ue(v) value of a bitstream."""
    total = len(data) * 8
    pos = 0
    zeros = 0
    while pos < total and not ((data[pos >> 3] >> (7 - (pos & 7))) & 1):
        zeros += 1
        pos += 1
        if zeros > 31:
            return None
    pos += 1                                   # skip the '1' stop bit
    value = 0
    for _ in range(zeros):
        if pos >= total:
            return None
        value = (value << 1) | ((data[pos >> 3] >> (7 - (pos & 7))) & 1)
        pos += 1
    return (1 << zeros) - 1 + value


def first_mb_in_slice(nal):
    """first_mb_in_slice of a slice NAL, or None if it cannot be parsed.

    Raw Annex-B carries no frame boundary info, so this is how access units
    are found: a slice starting at macroblock 0 opens a new picture, later
    slices of the same picture report first_mb_in_slice > 0.
    """
    v = read_ue(_rbsp(nal))
    return v


# High profile and friends carry extra chroma/scaling fields before the
# fields shared with baseline/main.
_HIGH_PROFILES = {44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 244}


class _BitReader:
    def __init__(self, data):
        self.data = data
        self.pos = 0
        self.total = len(data) * 8

    def read_bits(self, count):
        if self.pos + count > self.total:
            raise ValueError("truncated SPS")
        value = 0
        for _ in range(count):
            value = (value << 1) | ((self.data[self.pos >> 3] >>
                                     (7 - (self.pos & 7))) & 1)
            self.pos += 1
        return value

    def read_ue(self):
        zeros = 0
        while self.read_bits(1) == 0:
            zeros += 1
            if zeros > 31:
                raise ValueError("bad exp-Golomb")
        return ((1 << zeros) - 1) + self.read_bits(zeros)

    def read_se(self):
        value = self.read_ue()
        return (value + 1) // 2 if value & 1 else -(value // 2)


def _skip_scaling_list(reader, size):
    last_scale = 8
    next_scale = 8
    for _ in range(size):
        if next_scale != 0:
            next_scale = (last_scale + reader.read_se() + 256) % 256
        if next_scale != 0:
            last_scale = next_scale


def _escape_rbsp(data):
    """Insert H.264 emulation prevention bytes into an RBSP byte string."""
    out = bytearray()
    zeros = 0
    for byte in data:
        if zeros >= 2 and byte <= 3:
            out.append(3)
            zeros = 0
        out.append(byte)
        if byte == 0:
            zeros += 1
        else:
            zeros = 0
    return bytes(out)


@functools.lru_cache(maxsize=16)
def strip_sps_vui(nal):
    """Return the SPS with VUI timing information removed.

    FlightMode.apk's H264Decoder reads VUI timing from the SPS and then
    deliberately sleeps between slices (Thread.sleep(offset * ...)) in
    EnqueueInputThread. Without timing_info_present_flag frameInterval stays
    0 and that artificial delay is skipped entirely. The SPS fields up to
    vui_parameters_present_flag are kept bit-for-bit; the VUI block is
    dropped and replaced with vui_parameters_present_flag=0 + rbsp stop bit.
    """
    if len(nal) < 4 or (nal[0] & 0x1F) != SPS_NAL:
        return nal
    try:
        rbsp = _rbsp(nal)
        reader = _BitReader(rbsp)
        profile = reader.read_bits(8)
        reader.read_bits(8)                     # constraint flags
        reader.read_bits(8)                     # level_idc
        reader.read_ue()                        # seq_parameter_set_id
        if profile in _HIGH_PROFILES:
            chroma_format = reader.read_ue()
            if chroma_format == 3:
                reader.read_bits(1)             # separate_colour_plane_flag
            reader.read_ue()                    # bit_depth_luma_minus8
            reader.read_ue()                    # bit_depth_chroma_minus8
            reader.read_bits(1)                 # qpprime_y_zero_transform_bypass
            if reader.read_bits(1):             # seq_scaling_matrix_present_flag
                count = 12 if chroma_format == 3 else 8
                for i in range(count):
                    if reader.read_bits(1):
                        _skip_scaling_list(reader, 16 if i < 6 else 64)
        reader.read_ue()                        # log2_max_frame_num_minus4
        poc_type = reader.read_ue()
        if poc_type == 0:
            reader.read_ue()                    # log2_max_pic_order_cnt_lsb_minus4
        elif poc_type == 1:
            reader.read_bits(1)                 # delta_pic_order_always_zero
            reader.read_se()                    # offset_for_non_ref_pic
            reader.read_se()                    # offset_for_top_to_bottom_field
            cycle_len = reader.read_ue()
            if cycle_len > 255:
                raise ValueError("bad POC cycle")
            for _ in range(cycle_len):
                reader.read_se()
        reader.read_ue()                        # max_num_ref_frames
        reader.read_bits(1)                     # gaps_in_frame_num_value_allowed
        reader.read_ue()                        # pic_width_in_mbs_minus1
        reader.read_ue()                        # pic_height_in_map_units_minus1
        frame_mbs_only = reader.read_bits(1)
        if not frame_mbs_only:
            reader.read_bits(1)                 # mb_adaptive_frame_field_flag
        reader.read_bits(1)                     # direct_8x8_inference_flag
        if reader.read_bits(1):                 # frame_cropping_flag
            for _ in range(4):
                reader.read_ue()
        cut = reader.pos                        # position of vui flag
        bits = []
        for i in range(cut):
            bits.append((rbsp[i >> 3] >> (7 - (i & 7))) & 1)
        bits.append(0)                          # vui_parameters_present_flag = 0
        bits.append(1)                          # rbsp_stop_one_bit
        while len(bits) % 8:
            bits.append(0)
        out = bytearray()
        for i in range(0, len(bits), 8):
            value = 0
            for bit in bits[i:i + 8]:
                value = (value << 1) | bit
            out.append(value)
        return bytes([nal[0]]) + _escape_rbsp(bytes(out))
    except (IndexError, ValueError):
        return nal


class FrameSubscriber:
    """Single-slot latest-frame mailbox with event-driven wakeup."""

    __slots__ = ("_cond", "_frame", "_closed")

    def __init__(self):
        self._cond = threading.Condition()
        self._frame = None
        self._closed = False

    def push(self, frame):
        with self._cond:
            self._frame = frame                  # drop older frame, keep latest
            self._cond.notify()

    def get(self, timeout=0.05):
        with self._cond:
            if self._frame is None and not self._closed:
                self._cond.wait(timeout)
            frame = self._frame
            self._frame = None
            return frame

    def close(self):
        with self._cond:
            self._closed = True
            self._frame = None
            self._cond.notify_all()


class AnnexBSplitter:
    """Incremental Annex-B splitter, returns only complete NAL units."""

    def __init__(self):
        self.buf = b""

    def feed(self, data):
        self.buf += data
        nals = []
        while True:
            i = self.buf.find(b"\x00\x00\x01")
            if i < 0:
                if len(self.buf) > 2:
                    self.buf = self.buf[-2:]
                return nals
            start = i + 3
            j = self.buf.find(b"\x00\x00\x01", start)
            if j < 0:
                return nals
            end = j
            if end > start and self.buf[end - 1] == 0:
                end -= 1                            # 4-byte start code
            nal = self.buf[start:end]
            if nal:
                nals.append(nal)
            self.buf = self.buf[end:]


class H264Source(threading.Thread):
    """Reads H.264 once and fans whole access units out to RTSP sessions."""

    def __init__(self, spec, fps=25.0):
        super().__init__(daemon=True)
        self.kind, _, arg = spec.partition(":")
        self.arg = arg
        self.fps = fps
        self.sps = None
        self.pps = None
        self.splitter = AnnexBSplitter()
        self.udp_sock = None
        self.file_data = b""
        self.fu_buf = None
        self.last_seq = None
        self.raw_mode = None
        self.pending_frame = []
        self.pending_bytes = 0
        self.file_nals = []
        self.file_index = 0
        self.subs = []
        self.subs_lock = threading.Lock()
        self.running = True

        if self.kind in ("udp", "rtp"):
            # One configured video port, no port scanning or switching.
            try:
                port = int((arg or ("5010" if self.kind == "rtp" else "5000")).strip())
            except ValueError:
                raise SystemExit("invalid video port %r; pass a single port, e.g. rtp:5010" % arg)
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 21)
            try:
                s.bind(("0.0.0.0", port))
            except OSError as e:
                raise SystemExit("cannot listen on udp/%d: %s" % (port, e))
            self.udp_sock = s
            self.active_port = port
            what = "RTP/H.264" if self.kind == "rtp" else "raw H.264"
            print("[src] listening for %s on udp/%d" % (what, port))
        elif self.kind == "file":
            with open(arg, "rb") as f:
                self.file_data = f.read()
            print("[src] replaying %s in a loop" % arg)
        elif self.kind == "stdin":
            print("[src] reading raw H.264 from stdin")
        else:
            raise ValueError("unknown source %r" % spec)

    # ---- fan-out --------------------------------------------------------- #
    def subscribe(self):
        sub = FrameSubscriber()
        with self.subs_lock:
            self.subs.append(sub)
        return sub

    def unsubscribe(self, sub):
        with self.subs_lock:
            if sub in self.subs:
                self.subs.remove(sub)
        sub.close()

    def _publish(self, frame):
        with self.subs_lock:
            for sub in self.subs:
                sub.push(frame)

    # ---- RTP depacketizer (payload type 96) ------------------------------ #
    def _rtp_to_nals(self, pkt):
        if len(pkt) < 12:
            return []
        cc = pkt[0] & 0x0F
        off = 12 + cc * 4
        if pkt[0] & 0x10:                        # extension header
            if len(pkt) < off + 4:
                return []
            ext_len = struct.unpack("!H", pkt[off + 2:off + 4])[0]
            off += 4 + ext_len * 4
        if off >= len(pkt):
            return []
        nal = pkt[off:]
        if not nal:
            return []
        t = nal[0] & 0x1F
        if t == 28:                              # FU-A
            if len(nal) < 2:
                return []
            start = nal[1] & 0x80
            end = nal[1] & 0x40
            piece = nal[2:]
            if start:
                # the indicator byte only exists on the first fragment; the
                # reconstructed NAL header takes its place exactly once
                self.fu_buf = bytes([(nal[0] & 0xE0) | (nal[1] & 0x1F)]) + piece
            elif self.fu_buf:
                self.fu_buf += piece
            if end and self.fu_buf:
                out, self.fu_buf = self.fu_buf, None
                return [out]
            return []
        if t == 24:                              # STAP-A
            out = []
            i = 1
            while i + 2 <= len(nal):
                size = struct.unpack("!H", nal[i:i + 2])[0]
                i += 2
                if size == 0 or i + size > len(nal):
                    break
                out.append(nal[i:i + size])
                i += size
            return out
        return [nal]

    # ---- access-unit assembly ------------------------------------------- #
    def _append(self, nals):
        for nal in nals:
            nal_type = nal[0] & 0x1F
            if nal_type == SPS_NAL:
                nal = strip_sps_vui(nal)
                self.sps = nal
            elif nal_type == PPS_NAL:
                self.pps = nal
            self.pending_frame.append((nal, nal_type in (SLICE_NAL, IDR_NAL)))
            self.pending_bytes += len(nal)

    def _flush(self):
        if self.pending_frame:
            self._publish(self.pending_frame)
            self.pending_frame = []
            self.pending_bytes = 0

    @staticmethod
    def _starts_new_access_unit(nal):
        """Annex-B has no marker bit, so slice headers decide the boundary."""
        nal_type = nal[0] & 0x1F
        if nal_type == AUD_NAL:
            return True
        if nal_type == SPS_NAL:
            # SPS/PPS in front of an IDR belong to that picture
            return bool(nal)
        if nal_type in (SLICE_NAL, IDR_NAL):
            return first_mb_in_slice(nal) == 0
        return False

    def _append_annexb(self, data):
        count = 0
        for nal in self.splitter.feed(data):
            if self._starts_new_access_unit(nal):
                sliced = any(t in (SLICE_NAL, IDR_NAL) for _, t in self.pending_frame)
                if sliced:
                    self._flush()
                    count += 1
            self._append([nal])
        if self.pending_bytes > 4 * 1024 * 1024:
            self._flush()
        return count

    @staticmethod
    def _looks_like_rtp(data):
        """Distinguish an RTP datagram from raw Annex-B on the same port."""
        if len(data) < 12:
            return False
        return (data[0] & 0xC0) == 0x80

    def _recv_one(self):
        data, _ = self.udp_sock.recvfrom(65535)
        return data

    def _read_once(self):
        if self.kind == "udp":
            data = self._recv_one()
            return self._append_annexb(data)
        if self.kind == "rtp":
            data = self._recv_one()
            if self.raw_mode is None:
                self.raw_mode = not self._looks_like_rtp(data)
                print("[src] detected %s on udp/%d"
                      % ("raw Annex-B" if self.raw_mode else "RTP",
                         self.active_port))
            if self.raw_mode:
                return self._append_annexb(data)
            seq = struct.unpack("!H", data[2:4])[0]
            marker = bool(data[1] & 0x80)
            if self.last_seq is not None and ((seq - self.last_seq) & 0xFFFF) > 100:
                self.fu_buf = None               # link glitch, drop the partial NAL
                self.pending_frame = []
                self.pending_bytes = 0
            self.last_seq = seq
            nals = self._rtp_to_nals(data)
            if nals:
                self._append(nals)
            if marker and self.pending_frame:
                self._flush()
                return 1
            if self.pending_bytes > 4 * 1024 * 1024:
                self._flush()
                return 1
            return 0
        if self.kind == "file":
            if not self.file_nals:
                sp = AnnexBSplitter()
                self.file_nals = sp.feed(self.file_data + b"\x00\x00\x00\x01")
                self.file_index = 0
                if not self.file_nals:
                    time.sleep(0.2)
                    return 0
            # emit exactly one access unit per call, run() paces the result
            while self.file_index < len(self.file_nals):
                nal = self.file_nals[self.file_index]
                self.file_index += 1
                if self._starts_new_access_unit(nal):
                    sliced = any(t in (SLICE_NAL, IDR_NAL)
                                 for _, t in self.pending_frame)
                    if sliced:
                        self._flush()
                        self._append([nal])
                        return 1
                self._append([nal])
            self._flush()
            self.file_nals = []
            return 1
        chunk = sys.stdin.buffer.read(65536)
        if not chunk:
            time.sleep(0.05)
            return 0
        return self._append_annexb(chunk)

    def run(self):
        while self.running:
            try:
                frames = self._read_once()
            except OSError:
                time.sleep(0.01)
                continue
            # only file/stdin need pacing, live network sources are already
            # clocked by the sender and must not be throttled
            if frames and self.kind in ("file", "stdin"):
                time.sleep(frames / max(self.fps, 1.0))



# --------------------------------------------------------------------------- #
# RTSP server
# --------------------------------------------------------------------------- #

PT = 96
CLOCK = 90000
SSRC = 0x1A2B3C4D
MTU_PAYLOAD = 1400


def build_sdp(ip):
    lines = [
        "v=0",
        "o=- 0 0 IN IP4 %s" % ip,
        "s=Yuneec CGO3",
        "c=IN IP4 %s" % ip,
        "t=0 0",
        "m=video 0 RTP/AVP %d" % PT,
        "a=rtpmap:%d H264/90000" % PT,
        "a=fmtp:%d packetization-mode=1;profile-level-id=42c01f" % PT,
        "a=control:trackID=0",
    ]
    return "\r\n".join(lines) + "\r\n"


class RtspSession(threading.Thread):
    def __init__(self, conn, addr, server):
        super().__init__(daemon=True)
        self.conn = conn
        self.addr = addr
        self.server = server
        self.session_id = "%08d" % random.randint(10000000, 99999999)
        self.client_host = addr[0]
        self.client_rtp_port = None
        self.server_rtp_sock = None
        self.server_rtcp_sock = None
        self.server_rtp_port = None
        self.seq = 0
        self.playing = False
        self.stop_flag = False

    # ---- request parsing ------------------------------------------------- #
    def read_request(self):
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = self.conn.recv(4096)
            if not chunk:
                return None, None
            data += chunk
        head, _, _ = data.partition(b"\r\n\r\n")
        lines = head.decode("utf-8", "replace").split("\r\n")
        if not lines or len(lines[0].split(" ")) < 2:
            return None, None
        parts = lines[0].split(" ")
        method, url = parts[0], parts[1]
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                k, _, v = line.partition(":")
                headers[k.strip().lower()] = v.strip()
        return method, (url, headers)

    def reply(self, cseq, extra=None, body="", status="200 OK"):
        out = "RTSP/1.0 %s\r\nCSeq: %s\r\nServer: Yuneec-CGO3-EMU\r\n" % (status, cseq)
        for k, v in extra or []:
            out += "%s: %s\r\n" % (k, v)
        if body:
            out += "Content-Type: application/sdp\r\nContent-Length: %d\r\n" % len(body)
        out += "\r\n" + body
        self.conn.sendall(out.encode())

    # ---- RTP ------------------------------------------------------------ #
    def ensure_rtp_socket(self):
        if self.server_rtp_sock is None:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            # Ask the kernel to keep these packets on the low-delay path and
            # give the send queue enough headroom for a full IDR burst.
            try:
                s.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 0x10)
            except OSError:
                pass
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 18)
            except OSError:
                pass
            s.bind(("0.0.0.0", 0))
            self.server_rtp_sock = s
            self.server_rtp_port = s.getsockname()[1]
            # the app sends RTCP to server_port + 1 (RtspClient passes group(3)
            # to RtcpPacketTransmitter as remotePort + 1); open it so the ST16
            # does not collect ICMP unreachable errors
            r = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            r.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                r.bind(("0.0.0.0", self.server_rtp_port + 1))
            except OSError:
                r = None
            self.server_rtcp_sock = r
            if r is not None:
                threading.Thread(target=self._drain_rtcp, args=(r,), daemon=True).start()

    def _drain_rtcp(self, sock):
        while not self.stop_flag:
            try:
                sock.recvfrom(2048)
            except OSError:
                return

    def rtp_send(self, payload, marker, timestamp):
        header = struct.pack("!BBHII", 0x80,
                             (0x80 if marker else 0) | PT,
                             self.seq & 0xFFFF, timestamp, SSRC)
        self.seq = (self.seq + 1) & 0xFFFF
        try:
            self.server_rtp_sock.sendto(header + payload,
                                        (self.client_host, self.client_rtp_port))
        except OSError:
            pass

    def send_nal(self, nal, ts, marker):
        if len(nal) <= MTU_PAYLOAD:
            self.rtp_send(nal, marker, ts)
            return
        indicator = (nal[0] & 0xE0) | 28          # FU-A
        nal_type = nal[0] & 0x1F
        body = nal[1:]
        offset = 0
        while offset < len(body):
            chunk = body[offset:offset + MTU_PAYLOAD]
            end = offset + len(chunk) >= len(body)
            head = bytes([indicator,
                          nal_type | (0x80 if offset == 0 else 0) | (0x40 if end else 0)])
            self.rtp_send(head + chunk, marker and end, ts)
            offset += len(chunk)

    def stream_loop(self):
        src = self.server.source
        queue = src.subscribe()
        self.seq = random.randint(0, 0xFFFF)
        # put the parameter sets on the wire immediately: the ST16 starts
        # decoding as soon as PLAY returns and ignores the SDP ones
        ts = int(time.monotonic() * CLOCK) & 0xFFFFFFFF
        if src.sps:
            self.send_nal(src.sps, ts, False)
        if src.pps:
            self.send_nal(src.pps, ts, False)
        try:
            started = False
            while self.playing and not self.stop_flag:
                frame = queue.get(0.05)
                if not frame:
                    continue
                ts = int(time.monotonic() * CLOCK) & 0xFFFFFFFF
                has_idr = any(nal[0] & 0x1F == IDR_NAL for nal, _ in frame)
                if not started:
                    # never hand a partial GOP to MediaCodec: wait for an IDR
                    if not has_idr:
                        continue
                    started = True
                    if src.sps:
                        self.send_nal(src.sps, ts, False)
                    if src.pps:
                        self.send_nal(src.pps, ts, False)
                elif has_idr:
                    # the ST16 ignores sprop-parameter-sets from the SDP, so
                    # repeat the parameter sets in-band right before every IDR
                    if src.sps:
                        self.send_nal(src.sps, ts, False)
                    if src.pps:
                        self.send_nal(src.pps, ts, False)
                last = len(frame) - 1
                for i, (nal, _) in enumerate(frame):
                    self.send_nal(nal, ts, i == last)
        finally:
            src.unsubscribe(queue)

    # ---- main ----------------------------------------------------------- #
    def run(self):
        try:
            while not self.stop_flag:
                method, params = self.read_request()
                if method is None:
                    break
                url, headers = params
                cseq = headers.get("cseq", "0")
                if method == "OPTIONS":
                    self.reply(cseq, [("Public", "OPTIONS, DESCRIBE, SETUP, PLAY, "
                                                 "TEARDOWN, GET_PARAMETER")])
                elif method == "DESCRIBE":
                    self.reply(cseq, [("Content-Base", url + "/")],
                               build_sdp(self.server.advertise_ip))
                elif method == "SETUP":
                    m = re.search(r"client_port=(\d+)-(\d+)",
                                  headers.get("transport", ""))
                    if not m:
                        self.reply(cseq, status="461 Unsupported Transport")
                        continue
                    self.client_rtp_port = int(m.group(1))
                    self.ensure_rtp_socket()
                    transport = (
                        "RTP/AVP;unicast;client_port=%d-%d;server_port=%d-%d;ssrc=%08X"
                        % (self.client_rtp_port, self.client_rtp_port + 1,
                           self.server_rtp_port, self.server_rtp_port + 1, SSRC))
                    self.reply(cseq, [("Transport", transport),
                                      ("Session", self.session_id + ";timeout=60")])
                elif method == "PLAY":
                    if not self.playing and self.client_rtp_port:
                        self.playing = True
                        self.reply(cseq, [("Session", self.session_id),
                                          ("Range", "npt=0.000-")])
                        print("[rtsp] PLAY %s -> rtp/%d"
                              % (self.client_host, self.client_rtp_port))
                        threading.Thread(target=self.stream_loop, daemon=True).start()
                    else:
                        self.reply(cseq, [("Session", self.session_id)])
                elif method == "GET_PARAMETER":
                    self.reply(cseq, [("Session", self.session_id)])
                elif method == "TEARDOWN":
                    self.playing = False
                    self.reply(cseq, [("Session", self.session_id)])
                    break
                else:
                    self.reply(cseq)
        except (ConnectionResetError, BrokenPipeError, OSError, ValueError):
            pass
        finally:
            self.playing = False
            self.stop_flag = True
            for sock in (self.conn, self.server_rtp_sock, self.server_rtcp_sock):
                try:
                    sock.close()
                except (OSError, AttributeError):
                    pass
            print("[rtsp] session closed (%s)" % self.addr[0])


class RtspServer(threading.Thread):
    def __init__(self, ip, port, source, bind="0.0.0.0"):
        super().__init__(daemon=True)
        self.advertise_ip = ip
        self.source = source
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            self.sock.bind((bind, port))
        except OSError as e:
            raise SystemExit("cannot bind RTSP %s:%d: %s" % (bind, port, e))
        self.sock.listen(8)
        print("[rtsp] rtsp://%s:%d/live (bound to %s)" % (ip, port, bind))

    def run(self):
        while True:
            conn, addr = self.sock.accept()
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            RtspSession(conn, addr, self).start()


# --------------------------------------------------------------------------- #

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", default="rtp:5010",
                    help="rtp:PORT (RubyFPV 5010, OpenHD 5600; RTP or raw "
                         "detected), udp:PORT (raw Annex-B), file:PATH, stdin")
    ap.add_argument("--fps", type=float, default=25.0,
                    help="RTP timestamp pacing, only used for file/stdin sources")
    ap.add_argument("--http-port", type=int, default=80)
    ap.add_argument("--rtsp-port", type=int, default=554)
    ap.add_argument("--ip", default="192.168.42.1",
                    help="IP address advertised in the SDP")
    ap.add_argument("--bind", default="0.0.0.0",
                    help="local address for the RTSP/HTTP listeners; use the AP "
                         "address so the OpenHD web UI keeps its own HTTP port")
    ap.add_argument("--no-http", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    source = H264Source(args.source, fps=args.fps)
    source.start()
    RtspServer(args.ip, args.rtsp_port, source, bind=args.bind).start()
    if args.no_http:
        while True:
            time.sleep(3600)
    CgiHandler.verbose = not args.quiet
    srv = ThreadingHTTPServer((args.bind, args.http_port), CgiHandler)
    print("[cgi] http://%s:%d/cgi-bin/cgi?CMD=..." % (args.ip, args.http_port))
    srv.serve_forever()


if __name__ == "__main__":
    main()
