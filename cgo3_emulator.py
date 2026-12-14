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
  sudo python3 cgo3_emulator.py --source rtp:5600 --ip 192.168.42.1
  python3 cgo3_emulator.py --source file:sample.h264 --http-port 8080 \
      --rtsp-port 8554 --ip 127.0.0.1
"""

import argparse
import collections
import hashlib
import json
import os
import random
import re
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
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


def sps_dimensions(nal):
    """Width and height from an H.264 SPS NAL, or None when unparsable.

    The waiting screen must match the resolution of the real stream: the ST16
    MediaCodec is handed new SPS/PPS in-band, but a resolution change mid-session
    makes it log "error while decoding MB" until the next keyframe boundary. So
    the placeholder is rendered at the size the camera actually uses.
    """
    if not nal or (nal[0] & 0x1F) != SPS_NAL:
        return None
    data = _rbsp(nal)
    if len(data) < 4:
        return None
    profile_idc = data[1]
    try:
        # bit position helper over the RBSP, starting after profile/constraints
        pos = 24                                 # skip profile_idc, constraint, level
        total = len(data) * 8

        def bit():
            nonlocal pos
            if pos >= total:
                raise IndexError
            val = (data[pos >> 3] >> (7 - (pos & 7))) & 1
            pos += 1
            return val

        def ue():
            zeros = 0
            while bit() == 0:
                zeros += 1
                if zeros > 31:
                    raise ValueError
            val = 0
            for _ in range(zeros):
                val = (val << 1) | bit()
            return (1 << zeros) - 1 + val

        def se():
            k = ue()
            return -(k // 2) if k % 2 == 0 else (k + 1) // 2

        ue()                                     # seq_parameter_set_id
        chroma_format_idc = 1
        if profile_idc in (100, 110, 122, 244, 44, 83, 86, 118, 128, 138,
                           139, 134, 135):
            chroma_format_idc = ue()
            if chroma_format_idc == 3:
                bit()                            # separate_colour_plane_flag
            ue()                                 # bit_depth_luma_minus8
            ue()                                 # bit_depth_chroma_minus8
            bit()                                # qpprime_y_zero_transform_bypass
            if bit():                            # seq_scaling_matrix_present
                for i in range(8 if chroma_format_idc != 3 else 12):
                    if bit():                    # seq_scaling_list_present
                        size = 16 if i < 6 else 64
                        last = 8
                        for _ in range(size):
                            if last != 0:
                                last = (last + se() + 256) % 256
        ue()                                     # log2_max_frame_num_minus4
        poc_type = ue()
        if poc_type == 0:
            ue()                                 # log2_max_pic_order_cnt_lsb_minus4
        elif poc_type == 1:
            bit()                                # delta_pic_order_always_zero
            se()                                 # offset_for_non_ref_pic
            se()                                 # offset_for_top_to_bottom_field
            for _ in range(ue()):                # offset_for_ref_frame
                se()
        ue()                                     # max_num_ref_frames
        bit()                                    # gaps_in_frame_num_allowed
        width_mbs = ue() + 1
        height_map = ue() + 1
        frame_mbs_only = bit()
        if not frame_mbs_only:
            bit()                                # mb_adaptive_frame_field
        bit()                                    # direct_8x8_inference
        crop = [0, 0, 0, 0]
        if bit():                                # frame_cropping_flag
            for i in range(4):
                crop[i] = ue()
        width = width_mbs * 16
        height = (height_map * 16 * (2 - frame_mbs_only))
        if chroma_format_idc and frame_mbs_only:
            sub_w = 2 if chroma_format_idc in (1, 2) else 1
            sub_h = 2 if chroma_format_idc == 1 else 1
            crop_unit_x = sub_w
            crop_unit_y = sub_h * (2 - frame_mbs_only)
            width -= crop_unit_x * (crop[0] + crop[1])
            height -= crop_unit_y * (crop[2] + crop[3])
        if width <= 0 or height <= 0:
            return None
        return width, height
    except (IndexError, ValueError):
        return None


def first_mb_in_slice(nal):
    """first_mb_in_slice of a slice NAL, or None if it cannot be parsed.

    Raw Annex-B carries no frame boundary info, so this is how access units
    are found: a slice starting at macroblock 0 opens a new picture, later
    slices of the same picture report first_mb_in_slice > 0.
    """
    v = read_ue(_rbsp(nal))
    return v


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


# --------------------------------------------------------------------------- #
# placeholder frames for "no video yet" and other idle states
# --------------------------------------------------------------------------- #
# drawtext is not an option: a stock ffmpeg can be built without libfreetype
# (ffmpeg 9.0.2 here has no filter at all) and from ffmpeg 7 on the filter also
# needs libharfbuzz, so Debian shipped builds that quietly lost it. Instead the
# text is drawn here with a built in 5x7 font and handed to libx264 as raw
# frames, which every build of ffmpeg supports.

PIXEL_FONT = {
    "A": ("01110", "10001", "10001", "11111", "10001", "10001", "10001"),
    "B": ("11110", "10001", "10001", "11110", "10001", "10001", "11110"),
    "C": ("01110", "10001", "10000", "10000", "10000", "10001", "01110"),
    "D": ("11110", "10001", "10001", "10001", "10001", "10001", "11110"),
    "E": ("11111", "10000", "10000", "11110", "10000", "10000", "11111"),
    "F": ("11111", "10000", "10000", "11110", "10000", "10000", "10000"),
    "G": ("01110", "10001", "10000", "10111", "10001", "10001", "01111"),
    "H": ("10001", "10001", "10001", "11111", "10001", "10001", "10001"),
    "I": ("11111", "00100", "00100", "00100", "00100", "00100", "11111"),
    "J": ("00111", "00010", "00010", "00010", "00010", "10010", "01100"),
    "K": ("10001", "10010", "10100", "11000", "10100", "10010", "10001"),
    "L": ("10000", "10000", "10000", "10000", "10000", "10000", "11111"),
    "M": ("10001", "11011", "10101", "10101", "10001", "10001", "10001"),
    "N": ("10001", "11001", "10101", "10011", "10001", "10001", "10001"),
    "O": ("01110", "10001", "10001", "10001", "10001", "10001", "01110"),
    "P": ("11110", "10001", "10001", "11110", "10000", "10000", "10000"),
    "Q": ("01110", "10001", "10001", "10001", "10101", "10010", "01101"),
    "R": ("11110", "10001", "10001", "11110", "10100", "10010", "10001"),
    "S": ("01111", "10000", "10000", "01110", "00001", "00001", "11110"),
    "T": ("11111", "00100", "00100", "00100", "00100", "00100", "00100"),
    "U": ("10001", "10001", "10001", "10001", "10001", "10001", "01110"),
    "V": ("10001", "10001", "10001", "10001", "10001", "01010", "00100"),
    "W": ("10001", "10001", "10001", "10101", "10101", "11011", "10001"),
    "X": ("10001", "10001", "01010", "00100", "01010", "10001", "10001"),
    "Y": ("10001", "10001", "01010", "00100", "00100", "00100", "00100"),
    "Z": ("11111", "00001", "00010", "00100", "01000", "10000", "11111"),
    "0": ("01110", "10001", "10011", "10101", "11001", "10001", "01110"),
    "1": ("00100", "01100", "00100", "00100", "00100", "00100", "01110"),
    "2": ("01110", "10001", "00001", "00010", "00100", "01000", "11111"),
    "3": ("11110", "00001", "00001", "01110", "00001", "00001", "11110"),
    "4": ("00010", "00110", "01010", "10010", "11111", "00010", "00010"),
    "5": ("11111", "10000", "11110", "00001", "00001", "10001", "01110"),
    "6": ("00110", "01000", "10000", "11110", "10001", "10001", "01110"),
    "7": ("11111", "00001", "00010", "00100", "01000", "01000", "01000"),
    "8": ("01110", "10001", "10001", "01110", "10001", "10001", "01110"),
    "9": ("01110", "10001", "10001", "01111", "00001", "00010", "01100"),
    " ": ("00000",) * 7,
    "-": ("00000", "00000", "00000", "11111", "00000", "00000", "00000"),
    "_": ("00000", "00000", "00000", "00000", "00000", "00000", "11111"),
    ".": ("00000", "00000", "00000", "00000", "00000", "01100", "01100"),
    ":": ("00000", "01100", "01100", "00000", "01100", "01100", "00000"),
    "/": ("00001", "00010", "00010", "00100", "01000", "01000", "10000"),
    "(": ("00010", "00100", "01000", "01000", "01000", "00100", "00010"),
    ")": ("01000", "00100", "00010", "00010", "00010", "00100", "01000"),
    "%": ("11001", "11010", "00010", "00100", "01000", "01011", "10011"),
    "+": ("00000", "00100", "00100", "11111", "00100", "00100", "00000"),
    "!": ("00100", "00100", "00100", "00100", "00100", "00000", "00100"),
    "?": ("01110", "10001", "00001", "00110", "00100", "00000", "00100"),
    ">": ("01000", "00100", "00010", "00001", "00010", "00100", "01000"),
    "<": ("00010", "00100", "01000", "10000", "01000", "00100", "00010"),
    "=": ("00000", "00000", "11111", "00000", "11111", "00000", "00000"),
    "'": ("00100", "00100", "00000", "00000", "00000", "00000", "00000"),
}

# 0.16 black, 0.66 grey: a dark screen with readable light text, which keeps
# the placeholder compact in H.264 and does not look like camera footage.
PLACEHOLDER_BG = (18, 22, 28)
PLACEHOLDER_FG = (235, 235, 235)
PLACEHOLDER_DIM = (140, 148, 158)
PLACEHOLDER_ACCENT = (235, 170, 60)


def glyph_runs(bits, scale):
    """Horizontal runs of set pixels in one glyph row, in pixels."""
    runs = []
    start = None
    for i, bit in enumerate(bits + "0"):
        if bit == "1" and start is None:
            start = i
        elif bit != "1" and start is not None:
            runs.append((start * scale, i * scale))
            start = None
    return runs


def draw_text_into(buf, width, height, lines, scale=3, colour=PLACEHOLDER_FG,
                   top=0, spacing=6, align="centre"):
    """Draw 5x7 pixel-font text into a raw RGB buffer in place.

    The previous version looped over every pixel of every glyph in Python,
    which cost about 0.2 s per frame here and far more on a Pi Zero. Each
    glyph row is now painted as horizontal runs with slice assignment, so a
    full line is a few hundred operations instead of hundreds of thousands.
    Everything is clipped, so a long message cannot corrupt the image.
    """
    glyph_w, glyph_h = 5, 7
    adv = (glyph_w + 1) * scale
    line_h = glyph_h * scale + spacing
    rgb = bytes(colour)
    for row, text in enumerate(lines):
        text = text.upper()
        text_w = max(1, len(text)) * adv - scale
        if align == "centre":
            x = (width - text_w) // 2
        elif align == "left":
            x = 24
        else:
            x = width - text_w - 24
        y = top + row * line_h
        for pos, char in enumerate(text):
            glyph = PIXEL_FONT.get(char, PIXEL_FONT["?"])
            gx = x + pos * adv
            if gx >= width or gx + glyph_w * scale <= 0:
                continue
            for gy, bits in enumerate(glyph):
                py0 = y + gy * scale
                if py0 >= height or py0 + scale <= 0:
                    continue
                for rx0, rx1 in glyph_runs(bits, scale):
                    left = max(0, gx + rx0)
                    right = min(width, gx + rx1)
                    if right <= left:
                        continue
                    chunk = rgb * (right - left)
                    for yy in range(max(0, py0), min(py0 + scale, height)):
                        off = (yy * width + left) * 3
                        buf[off:off + (right - left) * 3] = chunk


class PlaceholderFrames:
    """Builds placeholder H.264 once and replays it while there is no video.

    The clip is generated with libx264 from raw RGB frames, so no ffmpeg filter
    library is involved and the result decodes on the ST16 exactly like camera
    video.

    Two things made the first version slow. Raw frames were written to a
    temporary file first, which is 960x540x3 bytes per frame times the frame
    count - about 186 MB of disk traffic for a six second clip, and the SD card
    on a Pi Zero is the slowest part of the system. They are now streamed into
    ffmpeg's stdin through a pipe, so nothing touches the disk. The finished
    clip is still cached, because a decoded H.264 clip is what the RTSP side
    needs and encoding it once is enough.
    """

    WIDTH = 960
    HEIGHT = 540
    FPS = 4
    SECONDS = 6
    CACHE_DIR = "/var/cache/cgo3-bridge"
    CACHE_VERSION = 3
    SIZE_FILE = "stream-size"

    def __init__(self, ffmpeg="ffmpeg"):
        self.ffmpeg = ffmpeg
        self.error = None
        # the size of the real stream, learned from its SPS; the waiting screen
        # uses it so a resolution change never breaks the ST16 decoder. None
        # means "not known yet": the screen then falls back to the default size.
        # The size is remembered on disk because the placeholder is shown before
        # the camera ever appears, and after a reboot it must already match.
        self.size = None
        self._load_size()

    def _size_paths(self):
        for directory in (self.CACHE_DIR, tempfile.gettempdir()):
            yield os.path.join(directory, self.SIZE_FILE)

    def _load_size(self):
        for path in self._size_paths():
            try:
                with open(path, "r") as f:
                    text = f.read(32)
            except OSError:
                continue
            parts = text.strip().split()
            if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                w, h = int(parts[0]), int(parts[1])
                if w >= 128 and h >= 96:
                    self.size = (w - w % 2, h - h % 2)
                return

    def _store_size(self, size):
        self.size = size
        for path in self._size_paths():
            try:
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w") as f:
                    f.write("%d %d\n" % size)
                return
            except OSError:
                continue

    def available(self):
        return shutil.which(self.ffmpeg) is not None

    def set_size(self, width, height):
        """Follow the real stream's resolution, within sane encoder bounds."""
        if not width or not height:
            return
        width -= width % 2                        # yuv420p needs even sizes
        height -= height % 2
        if width < 128 or height < 96:
            return
        if self.size != (width, height):
            self._store_size((width, height))
            self.error = None

    def current_size(self):
        """Size to render at: the camera's own, or the default until known."""
        return self.size or (self.WIDTH, self.HEIGHT)

    # ---- prepared frames ------------------------------------------------- #
    def _layout(self, title, detail, footer):
        """Draw the static picture once and return it with the band geometry."""
        w, h = self.current_size()
        # The scales below were tuned for 960x540; other resolutions keep the
        # same look by scaling with the picture instead of using fixed pixels.
        k = max(1.0, min(w / 960.0, h / 540.0))
        gap = int(18 * k)
        title_scale = max(2, int(round(5 * k)))
        detail_scale = max(1, int(round(3 * k)))
        footer_scale = max(1, int(round(2 * k)))
        title_h = 7 * title_scale
        detail_h = len(detail) * (7 * detail_scale + int(8 * k)) if detail else 0
        footer_h = len(footer) * (7 * footer_scale + int(8 * k)) if footer else 0
        content_h = title_h + gap + detail_h + gap + footer_h
        top = max(int(24 * k), (h - content_h) // 2)

        base = bytearray(bytes(PLACEHOLDER_BG) * (w * h))
        y = top
        draw_text_into(base, w, h, [title] if isinstance(title, str) else title,
                       scale=title_scale, colour=PLACEHOLDER_FG, top=y)
        y += title_h + gap
        for line in detail:
            draw_text_into(base, w, h, [line], scale=detail_scale,
                           colour=PLACEHOLDER_DIM, top=y)
            y += 7 * detail_scale + int(8 * k)
        y += gap
        for line in footer:
            draw_text_into(base, w, h, [line], scale=footer_scale,
                           colour=PLACEHOLDER_ACCENT, top=y)
            y += 7 * footer_scale + int(8 * k)
        return base

    def _frames(self, base):
        """Yield the raw RGB frame sequence, band offset growing by the frame."""
        w, h = self.current_size()
        row_stride = w * 3
        block = max(16, w // 10)
        step = max(1, w // 120)
        band_col = bytes(PLACEHOLDER_ACCENT)
        for i in range(self.FPS * self.SECONDS):
            buf = bytearray(base)
            x0 = (i * step) % (w + block) - block
            left = max(0, x0)
            right = min(w, x0 + block)
            if right > left:
                chunk = band_col * (right - left)
                span = (right - left) * 3
                for yy in range(h):
                    off = yy * row_stride + left * 3
                    buf[off:off + span] = chunk
            yield buf

    # ---- cache ----------------------------------------------------------- #
    def _cache_key(self, title, detail, footer):
        h = hashlib.sha1()
        for part in (str(self.CACHE_VERSION),
                     "%dx%d" % self.current_size(),
                     str(self.FPS), str(self.SECONDS), title, *detail, *footer):
            h.update(part.encode("utf-8", "replace"))
            h.update(b"\x00")
        return h.hexdigest()[:16]

    def _cache_read(self, key):
        for directory in (self.CACHE_DIR, tempfile.gettempdir()):
            path = os.path.join(directory, "placeholder-%s.h264" % key)
            try:
                with open(path, "rb") as f:
                    data = f.read()
            except OSError:
                continue
            if data:
                return data
        return None

    def _cache_write(self, key, data):
        for directory in (self.CACHE_DIR, tempfile.gettempdir()):
            path = os.path.join(directory, "placeholder-%s.h264" % key)
            try:
                os.makedirs(directory, exist_ok=True)
                tmp = path + ".part"
                with open(tmp, "wb") as f:
                    f.write(data)
                os.replace(tmp, path)
                return
            except OSError:
                continue

    # ---- build ----------------------------------------------------------- #
    def build(self, title, detail=(), footer=()):
        """Render a placeholder clip and return its raw Annex-B bytes.

        The result is cached, so the second time the same screen is needed the
        whole render is a single file read.
        """
        if not self.available():
            self.error = "ffmpeg is not installed"
            return None
        detail = list(detail)[:6]
        footer = list(footer)[:2]
        key = self._cache_key(title, detail, footer)
        cached = self._cache_read(key)
        if cached is not None:
            return cached
        w, h = self.current_size()
        base = self._layout(title, detail, footer)
        # level 3.1 covers 720p30; higher resolutions need a higher level or the
        # ST16 decoder rejects the stream outright
        level = "3.1" if w * h <= 1280 * 720 else "4.0"
        cmd = [self.ffmpeg, "-y", "-v", "error",
               "-f", "rawvideo", "-pix_fmt", "rgb24",
               "-s", "%dx%d" % (w, h), "-r", str(self.FPS), "-i", "-",
               "-c:v", "libx264", "-profile:v", "baseline", "-level", level,
               "-preset", "ultrafast", "-tune", "stillimage",
               "-pix_fmt", "yuv420p", "-g", str(self.FPS), "-bf", "0",
               "-f", "h264", "-"]
        try:
            proc = subprocess.Popen(cmd, stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE)
        except OSError as e:
            self.error = str(e)
            return None
        # Frames are written with one blocking write per frame; the clip is a
        # few dozen small frames, so the pipe never fills and no wait is needed
        # beyond collecting the encoder's own output.
        try:
            try:
                for buf in self._frames(base):
                    proc.stdin.write(buf)
            except (BrokenPipeError, ValueError):
                pass            # encoder stopped early; its stderr says why
            finally:
                try:
                    proc.stdin.close()
                except (OSError, ValueError):
                    pass
            data = proc.stdout.read()
            err = proc.stderr.read()
            proc.wait(timeout=120)
        except (OSError, subprocess.SubprocessError) as e:
            self.error = str(e)
            try:
                proc.kill()
            except OSError:
                pass
            return None
        if proc.returncode != 0 or not data:
            self.error = (err.decode("utf-8", "replace").strip().splitlines()
                          or ["ffmpeg failed"])[-1]
            return None
        self._cache_write(key, data)
        return data


class Diagnostics:
    """Gathers the facts the placeholder screen reports about this bridge.

    Everything here is best effort: a missing file or an unusual image only
    drops one line from the screen, it never stops the bridge. The static part
    (OS, stack, versions, addresses) is cached because it cannot change while
    the process runs, and the dynamic part (counters, uptime, sessions) is read
    on demand.
    """

    STACK_FILES = (
        ("OPENHD", "/usr/local/share/openhd/version.txt"),
        ("OPENHD", "/etc/openhd/version.txt"),
        ("OPENHD", "/boot/openhd/version.txt"),
        ("OPENHD", "/boot/firmware/openhd/version.txt"),
        ("RUBYFPV", "/home/pi/ruby/version.txt"),
        ("RUBYFPV", "/home/pi/ruby/ruby_version.txt"),
        ("RUBYFPV", "/root/ruby/version.txt"),
    )
    STACK_DIRS = (
        ("OPENHD", ("/usr/local/share/openhd", "/etc/openhd", "/boot/openhd")),
        ("RUBYFPV", ("/home/pi/ruby", "/root/ruby", "/usr/local/ruby",
                     "/opt/ruby")),
    )

    def __init__(self, ip):
        self.ip = ip
        self.started = time.monotonic()
        self._static = None
        self._lock = threading.Lock()

    # ---- small helpers --------------------------------------------------- #
    @staticmethod
    def _read(path, limit=8192):
        try:
            with open(path, "r", errors="replace") as f:
                return f.read(limit)
        except OSError:
            return ""

    @staticmethod
    def _iface_ip(name):
        """IPv4 address of one interface, or None when it has none."""
        try:
            import fcntl
        except ImportError:
            return None
        SIOCGIFADDR = 0x8915
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                raw = fcntl.ioctl(s.fileno(), SIOCGIFADDR,
                                  struct.pack("256s", name[:15].encode()))
                return socket.inet_ntoa(raw[20:24])
            finally:
                s.close()
        except OSError:
            return None

    def _interfaces(self):
        """Map interface name -> IPv4, skipping loopback and empty ones."""
        out = []
        try:
            names = sorted(os.listdir("/sys/class/net"))
        except OSError:
            return out
        for name in names:
            if name == "lo":
                continue
            addr = self._iface_ip(name)
            if addr:
                out.append((name, addr))
        out.sort(key=lambda item: (item[0].startswith(("wl", "en")), item[0]))
        return out

    def _uptime(self):
        text = self._read("/proc/uptime", 64).split()
        try:
            return int(float(text[0]))
        except (IndexError, ValueError):
            return int(time.monotonic() - self.started)

    # ---- static picture -------------------------------------------------- #
    def static(self):
        """Collect the details that cannot change at runtime, once."""
        with self._lock:
            if self._static is not None:
                return self._static
            stack, version = None, ""
            for name, path in self.STACK_FILES:
                text = self._read(path).strip()
                if text:
                    stack = name
                    version = text.splitlines()[0].strip()
                    break
            if stack is None:
                for name, paths in self.STACK_DIRS:
                    if any(os.path.isdir(p) for p in paths):
                        stack = name
                        break
            os_name = ""
            for line in self._read("/etc/os-release").splitlines():
                if line.startswith("PRETTY_NAME="):
                    os_name = line.split("=", 1)[1].strip().strip('"')
                    break
            if not os_name:
                os_name = self._read("/etc/issue", 80).strip().splitlines()
                os_name = os_name[0] if os_name else "LINUX"
            self._static = {
                "stack": stack or "STANDALONE",
                "stack_version": version,
                "os": os_name,
                "kernel": self._read("/proc/sys/kernel/osrelease", 64).strip(),
                "board": self._board(),
                "interfaces": self._interfaces(),
            }
            return self._static

    def _board(self):
        text = self._read("/proc/device-tree/model", 128).replace("\x00", "")
        if not text.strip():
            return ""
        # "Raspberry Pi Zero 2 W Rev 1.0" is too long for one screen line
        text = text.strip()
        for junk in (" Rev 1.0", " Rev 1.1", " Rev 1.2"):
            text = text.replace(junk, "")
        return text

    # ---- screen text ----------------------------------------------------- #
    @staticmethod
    def _stamp(seconds):
        seconds = max(0, int(seconds))
        return "%02d:%02d:%02d" % (seconds // 3600, (seconds // 60) % 60,
                                   seconds % 60)

    def screen(self, source, rtsp_clients=0):
        """Return (title, detail, footer) for the current waiting state.

        The title names the state, the detail lines carry the diagnostics and
        the footer is the one action the operator should take.
        """
        info = self.static()
        # idle_since is stamped with time.time(), so measure the silence on the
        # same clock; mixing it with monotonic produced negative ages and kept
        # the link-lost state from ever being chosen.
        quiet = max(0, int(time.time() - source.idle_since))

        title, footer = source.idle_state
        if source.kind == "file" and not source.file_data:
            title = "NO VIDEO SOURCE"
            footer = "SET A SOURCE IN /ETC/CGO3-BRIDGE/CONFIG"
        elif source.had_video and quiet >= int(source.IDLE_TIMEOUT):
            title = "LINK LOST"
            footer = "VIDEO STOPPED %ds AGO - WAITING FOR IT TO RETURN" % quiet

        detail = []
        # where this bridge can be reached
        nets = " ".join("%s %s" % (n.upper().replace("WLAN", "WL"), a)
                        for n, a in info["interfaces"][:2])
        detail.append("IP %s  %s" % (self.ip, nets or "NO ADDRESS"))
        # what this unit runs
        stack = info["stack"]
        if info["stack_version"]:
            stack = "%s %s" % (stack, info["stack_version"])
        detail.append("UNIT %s  %s" % (stack, info["os"]))
        detail.append("BRIDGE %s  BOARD %s" % (FW_VERSION,
                                              info["board"] or "UNKNOWN"))
        # live counters
        detail.append("UPTIME %s  RX %d PKT  %s"
                      % (self._stamp(self._uptime()),
                         source.rx_packets_total,
                         self._bytes(source.rx_bytes_total)))
        detail.append("FRAMES %d  RTSP %d  PORT %s"
                      % (source.frames_published, rtsp_clients,
                         source.locked_port or "-"))
        if source.rx_packets_total and not source.had_video:
            detail.append("PACKETS ARRIVE BUT NO PICTURE - CHECK THE STACK")
        elif source.had_video:
            detail.append("NO PACKETS FOR %ds ON UDP %s"
                          % (quiet, source.locked_port or "-"))
        else:
            detail.append("LAST PACKET %s" % source.last_rx_text())
        return title, detail[:6], [footer[:70]]

    @staticmethod
    def _bytes(count):
        for unit, size in (("GB", 1 << 30), ("MB", 1 << 20), ("KB", 1 << 10)):
            if count >= size:
                return "%.1f %s" % (count / float(size), unit)
        return "%d B" % count


class _Channel:
    """Per-port decoding state.

    Each listening port gets one, because RTP and raw streams from different
    stacks must not share a fragment buffer or a pending access unit.
    """

    __slots__ = ("port", "fu_buf", "last_seq", "raw_mode", "pending_frame",
                 "pending_bytes", "splitter", "frames")

    def __init__(self, port):
        self.port = port
        self.reset()

    def reset(self):
        self.fu_buf = None
        self.last_seq = None
        self.raw_mode = None
        self.pending_frame = []
        self.pending_bytes = 0
        self.splitter = AnnexBSplitter()
        self.frames = 0


class H264Source(threading.Thread):
    """Reads H.264 once and fans whole access units out to RTSP sessions."""

    MAX_FRAMES = 60                              # ~2 s at 30 fps
    IDLE_TIMEOUT = 3.0                           # no data for this long = idle
    SCREEN_REFRESH = 10.0                        # refresh counters this often

    def __init__(self, spec, fps=25.0, placeholder=None, diagnostics=None):
        super().__init__(daemon=True)
        self.kind, _, arg = spec.partition(":")
        self.arg = arg
        self.fps = fps
        self.placeholder = placeholder
        self.diagnostics = diagnostics
        self.idle_since = time.time()
        self.idle_units = []
        self.idle_index = 0
        self.idle_reason = None
        self.placeholder_active = False
        self.idle_build = None
        self.idle_built = None
        self.idle_build_lock = threading.Lock()
        self.idle_build_key = None
        self.idle_built_key = None
        self.idle_units_key = None
        self.idle_screen_since = 0.0
        self._clip_size = None
        self.next_frame_at = time.monotonic()
        self.epoch = 0
        self.rtsp_clients = 0
        # diagnostics and link state for the waiting screen
        self.rx_packets_total = 0
        self.rx_bytes_total = 0
        self.frames_published = 0
        self.had_video = False
        self.last_rx_wall = 0.0
        self.idle_state = ("WAITING FOR VIDEO", "CHECK THE CAMERA AND THE LINK")
        # What to tell the operator when nothing at all arrives. The state is
        # chosen here, once, from how this bridge was started, so the waiting
        # screen follows the real configuration instead of a fixed message.
        if self.kind in ("udp", "rtp"):
            ports = (arg or "5010,5600,5800").replace(" ", "")
            self.idle_state = (
                "WAITING FOR VIDEO",
                "NO STREAM ON UDP %s - START THE AIR UNIT" % ports)
        elif self.kind == "file":
            self.idle_state = (
                "NO VIDEO SOURCE",
                "THE FILE IN /ETC/CGO3-BRIDGE/CONFIG CANNOT BE READ")
        self.sps = None
        self.pps = None
        self.splitter = AnnexBSplitter()
        self.udp_sock = None
        self.file_data = b""
        self.ch = _Channel(0)
        self.channels = {}
        self.locked_port = None
        self.silent_ticks = 0
        self.file_nals = []
        self.file_index = 0
        self.subs = []
        self.subs_lock = threading.Lock()
        self.running = True

        if self.kind in ("udp", "rtp"):
            # Listen on every port the two supported stacks use by default and
            # keep whichever one actually carries video:
            #   5010 - RubyFPV, both its RTP and its Raw forward (one setting
            #          holds the port, the type only picks the packet layout)
            #   5600/5800 - OpenHD ground station output
            # Binding all of them means a correct feed is never missed just
            # because the port was not passed on the command line.
            ports = [int(p) for p in
                     (arg or "5010,5600,5800").replace(" ", "").split(",") if p]
            self.udp_socks = []
            for port in ports:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 21)
                s.setblocking(False)
                try:
                    s.bind(("0.0.0.0", port))
                except OSError as e:
                    print("[src] cannot listen on udp/%d: %s" % (port, e))
                    continue
                self.udp_socks.append((s, port))
            if not self.udp_socks:
                raise SystemExit("no usable video input port")
            self.udp_sock = self.udp_socks[0][0]
            what = "RTP/H.264" if self.kind == "rtp" else "raw H.264"
            print("[src] listening for %s on udp/%s"
                  % (what, ",".join(str(p) for _, p in self.udp_socks)))
        elif self.kind == "file":
            try:
                with open(arg, "rb") as f:
                    self.file_data = f.read()
                print("[src] replaying %s in a loop" % arg)
            except OSError as e:
                # A missing clip used to kill the process and leave the ST16
                # with nothing at all. Keep serving and let the placeholder
                # explain what is wrong.
                self.file_data = b""
                print("[src] cannot read %s: %s" % (arg, e))
        elif self.kind == "stdin":
            print("[src] reading raw H.264 from stdin")
        else:
            raise ValueError("unknown source %r" % spec)

    # ---- fan-out --------------------------------------------------------- #
    def subscribe(self):
        q = collections.deque()
        with self.subs_lock:
            self.subs.append(q)
        return q

    def unsubscribe(self, q):
        with self.subs_lock:
            if q in self.subs:
                self.subs.remove(q)

    def _publish(self, frame):
        self.frames_published += 1
        with self.subs_lock:
            for q in self.subs:
                q.append(frame)
                while len(q) > self.MAX_FRAMES:
                    q.popleft()

    def _purge_subscribers(self):
        """Throw away every queued frame, used when the source switches kind.

        Placeholder frames and camera frames are encoded at their own SPS/PPS.
        If a session sends the tail of the waiting screen and then the camera
        stream in one RTP stream, the ST16 decoder logs "error while decoding
        MB" for every macroblock it reads before the next keyframe. Dropping the
        stale queue makes the switch a clean IDR boundary instead.
        """
        with self.subs_lock:
            for q in self.subs:
                q.clear()

    def last_rx_text(self):
        """Human readable time since the last datagram, for the waiting screen."""
        if not self.last_rx_wall:
            return "NEVER"
        age = max(0, int(time.time() - self.last_rx_wall))
        if age < 2:
            return "NOW"
        if age < 120:
            return "%ds AGO" % age
        return "%dm AGO" % (age // 60)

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
                self.ch.fu_buf = bytes([(nal[0] & 0xE0) | (nal[1] & 0x1F)]) + piece
            elif self.ch.fu_buf:
                self.ch.fu_buf += piece
            if end and self.ch.fu_buf:
                out, self.ch.fu_buf = self.ch.fu_buf, None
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
                self.sps = nal
                # Learn the real resolution so the waiting screen is rendered at
                # the same size; a mismatch made the ST16 decoder log errors on
                # every switch back to camera video.
                if self.placeholder is not None:
                    dims = sps_dimensions(nal)
                    if dims:
                        self.placeholder.set_size(*dims)
            elif nal_type == PPS_NAL:
                self.pps = nal
            self.ch.pending_frame.append(
                (nal, nal_type in (SLICE_NAL, IDR_NAL)))
            self.ch.pending_bytes += len(nal)

    def _flush(self):
        if self.ch.pending_frame:
            was_placeholder = self.placeholder_active
            self.placeholder_active = False
            if was_placeholder:
                # Live video is back. Frames of the waiting screen are still
                # queued in every RTSP session; sending them ahead of the camera
                # stream mixed two different SPS/PPS in one RTP session and made
                # the ST16 report "error while decoding MB". Drop them.
                self._purge_subscribers()
                self.epoch += 1
            self._publish(self.ch.pending_frame)
            self.ch.pending_frame = []
            self.ch.pending_bytes = 0
            self.ch.frames += 1
            # real video is flowing again: drop the idle placeholder state so
            # the next silence rebuilds the right message
            self.idle_since = time.time()
            self.idle_units = []
            self.had_video = True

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
        for nal in self.ch.splitter.feed(data):
            if self._starts_new_access_unit(nal):
                sliced = any(t in (SLICE_NAL, IDR_NAL)
                             for _, t in self.ch.pending_frame)
                if sliced:
                    self._flush()
                    count += 1
            self._append([nal])
        if self.ch.pending_bytes > 4 * 1024 * 1024:
            self._flush()
            count += 1
        return count

    def _process_datagram(self, ch, data):
        """Decode one datagram and return the number of frames it completed.

        All mutable assembly state lives in ``ch`` - one channel per listening
        port. That is what makes several ports harmless: packets from one port
        never disturb the half-built frame of another.
        """
        self.ch = ch
        self.rx_packets_total += 1
        self.rx_bytes_total += len(data)
        self.last_rx_wall = time.time()
        if self.kind == "udp" or (self.kind == "rtp" and ch.raw_mode):
            ch.raw_mode = True
            return self._append_annexb(data)
        if ch.raw_mode is None:
            ch.raw_mode = not self._looks_like_rtp(data)
            print("[src] detected %s on udp/%d"
                  % ("raw Annex-B" if ch.raw_mode else "RTP", ch.port))
        if ch.raw_mode:
            return self._append_annexb(data)
        if len(data) < 12:
            return 0
        seq = struct.unpack("!H", data[2:4])[0]
        marker = bool(data[1] & 0x80)
        if ch.last_seq is not None and ((seq - ch.last_seq) & 0xFFFF) > 100:
            ch.fu_buf = None                 # link glitch, drop the partial NAL
            ch.pending_frame = []
            ch.pending_bytes = 0
        ch.last_seq = seq
        nals = self._rtp_to_nals(data)
        if nals:
            self._append(nals)
        if marker and ch.pending_frame:
            self._flush()
            return 1
        if ch.pending_bytes > 4 * 1024 * 1024:
            self._flush()
            return 1
        return 0

    def _recv_any(self):
        """Wait for a datagram on any configured port and decode it.

        One video port is expected, but the bridge listens on several so that
        RubyFPV (5010) and OpenHD (5600/5800) both work untouched. The first
        port that completes real frames is locked: afterwards only that socket
        is read, so stray traffic on the other ports is never decoded and cannot
        interrupt the live feed. The lock is released when that port goes quiet;
        the leftover queue is drained at that point so stale packets are not
        mistaken for the new stream. That is what makes switching stacks work.
        """
        socks = [s for s, _ in self.udp_socks]
        locked_sock = None
        if self.locked_port is not None:
            locked_sock = dict((p, s) for s, p in self.udp_socks).get(
                self.locked_port)
            if locked_sock is None:
                self.locked_port = None
            else:
                ready, _, _ = select.select([locked_sock], [], [], 0.5)
                if not ready:
                    # Feed paused. Release the lock quickly so another port
                    # can take over instead of waiting for seconds.
                    self.silent_ticks += 1
                    if self.silent_ticks < 2:
                        raise socket.timeout()
                    print("[src] udp/%s went quiet, looking again"
                          % self.locked_port)
                    self.locked_port = None
                    self.channels = {}
                    locked_sock = None
                    # Drop whatever queued up while the feed was unlocked,
                    # otherwise stale datagrams from the old port are decoded
                    # as if they were the new stream.
                    for s in socks:
                        s.setblocking(False)
                        try:
                            while True:
                                s.recvfrom(65535)
                        except (BlockingIOError, OSError):
                            pass
                else:
                    self.silent_ticks = 0

        if locked_sock is not None:
            try:
                data = locked_sock.recvfrom(65535)[0]
            except (BlockingIOError, OSError):
                raise socket.timeout()
            return self._process_datagram(self.channels[self.locked_port], data)

        ready, _, _ = select.select(socks, [], [], self._idle_wait())
        if not ready:
            raise socket.timeout()
        done = 0
        for sock, port in self.udp_socks:
            if sock not in ready:
                continue
            try:
                data = sock.recvfrom(65535)[0]
            except (BlockingIOError, OSError):
                continue
            ch = self.channels.get(port)
            if ch is None:
                ch = _Channel(port)
                self.channels[port] = ch
            ch.port = port
            done += self._process_datagram(ch, data)
            if self.locked_port is None and ch.frames >= 2:
                self.locked_port = port
                self.silent_ticks = 0
                print("[src] locking on udp/%d" % port)
            elif self.locked_port is not None and port != self.locked_port:
                ch.reset()
        return done

    @staticmethod
    def _looks_like_rtp(data):
        """Distinguish an RTP datagram from raw Annex-B.

        Ruby forwards on one port and the type is only a menu choice, so a
        Raw selection sends Annex-B to the same port an RTP selection uses.
        Getting this wrong once meant a silent black screen. RTP version bits
        are 10 in the first byte; Annex-B starts with 00 00 01, whose top bits
        are 00, so the two never collide.
        """
        if len(data) < 12:
            return False
        return (data[0] & 0xC0) == 0x80

    def _idle_wait(self):
        """Timeout for the socket poll, never a sleep.

        While the waiting screen is being shown the poll has to return often
        enough to emit its next frame on time, so the timeout is the time left
        until that frame. When real video flows the poll can wait a full second;
        an arriving datagram wakes select immediately anyway, so the long wait
        never delays a live stream.
        """
        if self.placeholder is None:
            return 1.0
        if not (self.placeholder_active or
                time.time() - self.idle_since >= self.IDLE_TIMEOUT):
            return 1.0
        left = self.next_frame_at - time.monotonic()
        return min(1.0, max(0.005, left))

    def _idle_pause(self):
        """Wait a moment without blocking the waiting screen.

        A file source with no data has nothing to read, but the placeholder still
        has to advance. Sleeping a fixed interval would stall its animation, so
        this waits only until the next frame is due.
        """
        if self.placeholder is None:
            time.sleep(0.2)
            return
        left = self.next_frame_at - time.monotonic()
        if left > 0:
            time.sleep(min(left, 1.0))

    def _read_once(self):
        if self.kind in ("udp", "rtp"):
            return self._recv_any()
        if self.kind == "file":
            if not self.file_nals:
                sp = AnnexBSplitter()
                self.file_nals = sp.feed(self.file_data + b"\x00\x00\x00\x01")
                self.file_index = 0
                if not self.file_nals:
                    self._idle_pause()
                    return 0
            while self.file_index < len(self.file_nals):
                nal = self.file_nals[self.file_index]
                self.file_index += 1
                if self._starts_new_access_unit(nal):
                    sliced = any(t in (SLICE_NAL, IDR_NAL)
                                 for _, t in self.ch.pending_frame)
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
            self._idle_pause()
            return 0
        return self._append_annexb(chunk)

    def run(self):
        while self.running:
            try:
                frames = self._read_once()
            except socket.timeout:
                # A quiet socket is the normal idle case: fall through so the
                # waiting placeholder can be shown instead of a frozen picture.
                frames = 0
            except OSError:
                frames = 0
            # only file/stdin need pacing, live network sources are already
            # clocked by the sender and must not be throttled
            if frames and self.kind in ("file", "stdin"):
                time.sleep(frames / max(self.fps, 1.0))
            self._maybe_show_placeholder()

    # ---- placeholder while the camera side is quiet ---------------------- #
    def _screen_text(self):
        """Text for the waiting screen, picked from the current link state."""
        if self.diagnostics is not None:
            return self.diagnostics.screen(
                self, rtsp_clients=self.rtsp_clients)
        return self.idle_state[0], [self.idle_state[1]], []

    def _build_placeholder(self, title, detail, footer):
        """Render the clip off the main loop and hand it back via idle_built.

        The key is stored in the same shape the caller compares against, a
        tuple of tuples; keeping the raw lists here made the comparison fail and
        the finished clip was never installed.
        """
        clip = self.placeholder.build(title, detail, footer)
        with self.idle_build_lock:
            self.idle_build = None
            if clip:
                self.idle_built = clip
                self.idle_built_key = (title, tuple(detail), tuple(footer))

    def _install_clip(self, clip):
        """Turn an encoded clip into replayable access units."""
        splitter = AnnexBSplitter()
        nals = splitter.feed(clip + b"\x00\x00\x00\x01")
        # Group into access units. A unit must contain a picture: SPS/PPS alone
        # is not one, and sending it separately made ffmpeg warn "missing picture
        # in access unit". x264 also emits the next IDR's parameter sets after
        # the previous slice, so an SPS that arrives mid-frame has to open a new
        # unit and be attached to the picture that follows it, not to the one
        # already assembled.
        units, current = [], []
        for nal in nals:
            t = nal[0] & 0x1F
            # Keep parameter sets out of the units. The RTSP layer already
            # repeats src.sps/src.pps in-band before every IDR, so leaving the
            # clip's own copies here sent them twice and the demuxer read a whole
            # extra unit, which produced duplicate dts.
            if t in (SPS_NAL, PPS_NAL, AUD_NAL):
                continue
            if current and t in (SLICE_NAL, IDR_NAL):
                units.append(current)
                current = []
            current.append(nal)
        if current:
            units.append(current)
        if not units:
            self.idle_reason = self.placeholder.error or "empty clip"
            return False
        self.idle_units = units
        self.idle_index = 0
        self.idle_reason = None
        # The RTSP layer repeats src.sps/src.pps in-band before every IDR, and
        # the placeholder bypasses _append, so take them from the clip itself.
        # Otherwise the ST16 reports "non-existing PPS 0".
        for nal in nals:
            t = nal[0] & 0x1F
            if t == SPS_NAL:
                self.sps = nal
            elif t == PPS_NAL:
                self.pps = nal
        return True

    def _maybe_show_placeholder(self):
        """Emit placeholder frames when the real feed has gone quiet.

        Without this the ST16 keeps showing the last decoded picture over a
        frozen decoder, which looks exactly like a camera fault. A moving
        placeholder with the actual diagnostics makes the state obvious.

        Nothing here blocks. The clip is rendered in a worker thread and swapped
        in only once it is ready, so the animation never stops while the
        counters are being refreshed. The only wait is the socket poll in
        _recv_any, which is short enough to keep the animation moving and still
        catch the real stream immediately.
        """
        if self.placeholder is None or self.kind not in ("rtp", "udp", "file"):
            return
        if time.time() - self.idle_since < self.IDLE_TIMEOUT:
            return
        title, detail, footer = self._screen_text()
        key = (title, tuple(detail), tuple(footer))
        # The counters and uptime change every second, so the whole key is never
        # stable. A screen is rebuilt when its title changes, or when the same
        # title has been up long enough to be worth refreshing; that keeps the
        # counters moving without restarting ffmpeg on every pass.
        same_title = (self.idle_units_key is not None and
                      self.idle_units_key[0] == title)
        stale = (same_title and time.monotonic() - self.idle_screen_since
                 >= self.SCREEN_REFRESH)
        # A finished clip that has not been installed yet must not be replaced by
        # a second build; without this guard the loop restarted the render every
        # pass and the clip never made it onto the screen.
        have_pending = (self.idle_built is not None and
                        self.idle_built_key is not None and
                        self.idle_built_key != self.idle_units_key)
        need_build = ((not same_title or stale or not self.idle_units)
                      and not have_pending)
        with self.idle_build_lock:
            if need_build and self.idle_build is None:
                self.idle_build_key = key
                self.idle_build = threading.Thread(
                    target=self._build_placeholder,
                    args=(title, detail, footer), daemon=True)
                self.idle_build.start()
            clip = self.idle_built
            ready_key = self.idle_built_key
            # The freshly built key is compared against itself, not against the
            # current line set: uptime and the counters change every second, so
            # a comparison with live text would never match and the finished
            # clip would never be installed.
            ready = (clip is not None and self.idle_build is None and
                     ready_key is not None and ready_key[0] == title)
        if ready and ready_key != self.idle_units_key:
            # Swap the clip only at the start of its own loop, so a viewer never
            # sees the animation jump backwards mid-clip while the counters are
            # being refreshed.
            at_cycle_start = (not self.idle_units or self.idle_index == 0)
            if at_cycle_start and self._install_clip(clip):
                self.idle_units_key = ready_key
                self.idle_screen_since = time.monotonic()
                # Only a resolution change needs a clean RTP boundary; a refresh
                # with the same size is the same encoder set and can cut over
                # in place.
                if self._clip_size != self.placeholder.current_size():
                    self._clip_size = self.placeholder.current_size()
                    self.epoch += 1
                    self._purge_subscribers()
                print("[src] showing the %s screen" % title.lower())
        if not self.idle_units:
            if self.placeholder.error and \
                    self.idle_reason != self.placeholder.error:
                self.idle_reason = self.placeholder.error
                print("[src] placeholder unavailable: %s"
                      % (self.placeholder.error,))
            return
        frame = [(nal, nal[0] & 0x1F in (SLICE_NAL, IDR_NAL))
                 for nal in self.idle_units[self.idle_index]]
        self.idle_index = (self.idle_index + 1) % len(self.idle_units)
        if not self.placeholder_active:
            self.epoch += 1
            self._purge_subscribers()
        self.placeholder_active = True
        self._publish(frame)
        # Pace from this side without sleeping: the next socket poll simply
        # waits until this deadline, so live video is still picked up the
        # moment it reappears.
        self.next_frame_at = (time.monotonic() +
                              1.0 / max(self.placeholder.FPS, 1.0))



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
        # The placeholder plays at its own frame rate, so the RTP timestamp
        # step has to follow the speed of the frames actually being sent. The
        # rate is re-read per frame: after a switch back to the camera stream a
        # step left over from the 4 fps waiting screen would stretch time.
        ts = random.randint(0, 0x7FFFFFFF)
        self.seq = random.randint(0, 0xFFFF)
        epoch = src.epoch
        # put the parameter sets on the wire immediately: the ST16 starts
        # decoding as soon as PLAY returns and ignores the SDP ones
        if src.sps:
            self.send_nal(src.sps, ts, False)
        if src.pps:
            self.send_nal(src.pps, ts, False)
        try:
            started = False
            while self.playing and not self.stop_flag:
                if not queue:
                    time.sleep(0.002)
                    continue
                # A new epoch means the source changed from placeholder to
                # camera or back. Start again from a keyframe so the decoder
                # never mixes the two encodings inside one stream.
                if src.epoch != epoch:
                    epoch = src.epoch
                    started = False
                frame = queue.popleft()
                if not frame:
                    continue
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
                rate = src.fps
                if src.placeholder_active and src.placeholder:
                    rate = src.placeholder.FPS
                ts = (ts + int(CLOCK / max(rate, 1.0))) & 0xFFFFFFFF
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
                        self.server.source.rtsp_clients += 1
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
            if self.server.source.rtsp_clients > 0:
                self.server.source.rtsp_clients -= 1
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
    ap.add_argument("--source", default="rtp:5010,5600,5800",
                    help="rtp:PORT (RubyFPV forwards on 5010, OpenHD on "
                         "5600/5800; both RTP and raw are detected), "
                         "udp:PORT (raw Annex-B), file:PATH, stdin")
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
    ap.add_argument("--no-placeholder", action="store_true",
                    help="do not show an explaining screen when no video arrives")
    ap.add_argument("--ffmpeg", default="ffmpeg",
                    help="ffmpeg binary used to build the placeholder clip")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    placeholder = None
    if not args.no_placeholder:
        placeholder = PlaceholderFrames(args.ffmpeg)
        if not placeholder.available():
            print("[src] ffmpeg not found, the waiting screen is disabled")
            placeholder = None

    diagnostics = Diagnostics(args.ip)
    source = H264Source(args.source, fps=args.fps, placeholder=placeholder,
                        diagnostics=diagnostics)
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
