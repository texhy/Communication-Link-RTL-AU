#!/usr/bin/env python3
# balloon_tracker_hailo -- balloon_tracker.py's camera-motion-compensated tracker,
# driven by the INT8 HEF on a Raspberry Pi + Hailo-8 AI HAT+ (26 TOPS).
#
# THIS RUNS ON THE PI, not the laptop. The laptop compiles (quantize_hailo8.sh, x86
# + Dataflow Compiler); the Pi only has the HailoRT runtime and executes the HEF.
#
# WHAT IS AND IS NOT INSIDE THE HEF
#   Inside : the /255 normalization (baked in by balloon_aug.alls, so we feed raw
#            uint8), the backbone, and the 6 raw detect heads.
#   Outside: (a) the FOVEATION WARP -- stripped at export, so we apply it host-side
#                here with the cv2.remap LUTs in telescope_foveation.npz, exactly as
#                training/calibration did;
#            (b) the YOLOv8 DECODE -- the graph was deliberately cut at the 6 conv
#                heads, so DFL softmax + class sigmoid + NMS all happen here.
#
#   Frame path:  letterbox -> BGR2RGB -> remap(foveate) -> HEF -> decode_v8 -> NMS
#                -> unwarp boxes -> undo letterbox -> tracker
#
#   The unwarp is not optional. The detector sees a magnified centre, so every box
#   it returns is in WARPED coordinates; feeding those to the tracker un-inverted
#   puts boxes in the wrong place, increasingly so away from the centre.
#
# The detection/decode/unwarp helpers below are the proven ones from this project's
# telescope_iter3/detect.py (which already drives a Hailo HEF built from a
# byte-identical export), kept inline so the Pi bundle stays self-contained.
# The tracker/GMC/CLI are imported from balloon_tracker.py so they cannot drift.
#
# DEPLOY BUNDLE (copy all of these to the Pi, same directory):
#   balloon_tracker_hailo.py      this file
#   balloon_tracker.py            tracker + GMC + shared CLI args
#   egomotion_dot2_laptop.py      prep_frame()
#   balloon_aug.hef               the INT8 model
#   telescope_foveation.npz       the host-side foveation LUTs
#
# Usage (on the Pi):
#   python3 balloon_tracker_hailo.py --video 0 --display
#   python3 balloon_tracker_hailo.py --video clip.mp4 --hef balloon_aug.hef
#   python3 balloon_tracker_hailo.py --video 0 --no-video --csv run.csv
#
# FC TELEMETRY (camera runs): reads ArduPilot on /dev/ttyAMA0 (fc_link.py, one-way FC -> Pi is enough),
# draws a DJI/Caddx-style OSD (battery, mode, altitude, speed, horizon, timer) on the HDMI view and the
# recorded video, and writes <stem>_frames.csv: one row per frame with the capture time on the Pi clock
# (time.monotonic()), the best track and the telemetry at that moment (FC sample time mapped onto the Pi
# clock). Full telemetry: <stem>_telemetry/ (flight.tlog + csv/<MSG>.csv; sync_fc_time.py <dir> refines
# the clock fit). --no-fc turns it off, --no-osd hides the overlay.
from __future__ import annotations

import argparse
import math
import contextlib
import os
import subprocess
import csv
import sys
import time
from pathlib import Path

import cv2
import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from balloon_tracker import (add_common_args, make_ego, make_tracker,  # noqa: E402
                             box_brightness, draw_ego, draw_tracks, Track, open_capture)
from egomotion_dot2_laptop import prep_frame  # noqa: E402

DEFAULT_HEF = HERE / "balloon_aug.hef"
DEFAULT_FOV = HERE / "telescope_foveation.npz"

WIN = "balloon_tracker_hailo -- INT8 HEF + camera-motion compensation"

DFL_BINS = 16       # YOLOv8 distribution-focal-loss bins per box side
_EPS = 1e-6


# ------------------------------------------------------------------ foveation math
def _radial_M(r, alpha, beta):
    """The hyperbolic radial profile (telescope/hyperbolic_warp.py::_radial_M).
    Applying it to a WARPED radius returns the ORIGINAL radius, which is what makes
    it the box un-warp."""
    r = np.clip(r, 0.0, 1.0 - _EPS)
    beta = min(max(beta, 0.05), 0.98)
    alpha = min(max(alpha, 0.0), 1.0)
    poincare = np.arctanh(beta * r) / np.arctanh(beta)
    return (1.0 - alpha) * r + alpha * poincare


def unwarp_boxes(boxes_xyxy, alpha, beta, size, n_edge=8):
    """Map xyxy boxes from the model's warped view back to letterboxed frame coords.

    A straight box edge becomes curved under a radial warp, so each edge is sampled
    at n_edge points, every point is un-warped, and a fresh axis-aligned box is
    fitted around the result -- rather than just moving the two corners."""
    if len(boxes_xyxy) == 0:
        return boxes_xyxy
    out = np.empty_like(boxes_xyxy, dtype=np.float32)
    t = np.linspace(0.0, 1.0, n_edge, dtype=np.float32)
    for i, (x1, y1, x2, y2) in enumerate(boxes_xyxy):
        xs = np.concatenate([x1 + t * (x2 - x1), x1 + t * (x2 - x1),
                             np.full(n_edge, x1), np.full(n_edge, x2)])
        ys = np.concatenate([np.full(n_edge, y1), np.full(n_edge, y2),
                             y1 + t * (y2 - y1), y1 + t * (y2 - y1)])
        xn = xs / (size - 1) * 2.0 - 1.0          # pixel -> [-1,1]
        yn = ys / (size - 1) * 2.0 - 1.0
        r = np.sqrt(xn * xn + yn * yn)
        r_safe = np.clip(r, _EPS, None)
        r_new = _radial_M(np.clip(r, 0.0, 1.0), alpha, beta)
        # outside the inscribed unit disk the warp is identity -- match that here
        scale = np.where(r <= 1.0, r_new / r_safe, 1.0)
        xp = (xn * scale + 1.0) * 0.5 * (size - 1)
        yp = (yn * scale + 1.0) * 0.5 * (size - 1)
        out[i] = [xp.min(), yp.min(), xp.max(), yp.max()]
    return out


def letterbox(img, size):
    """Aspect-preserving resize onto a 114-filled square. Returns (canvas, ratio,
    pad_left, pad_top) so boxes can be mapped back afterwards."""
    h, w = img.shape[:2]
    r = min(size / h, size / w)
    nh, nw = int(round(h * r)), int(round(w * r))
    resized = cv2.resize(img, (nw, nh), interpolation=cv2.INTER_LINEAR)
    canvas = np.full((size, size, 3), 114, dtype=np.uint8)
    left, top = (size - nw) // 2, (size - nh) // 2
    canvas[top:top + nh, left:left + nw] = resized
    return canvas, r, left, top


# ------------------------------------------------------------------ v8 decode
def _softmax(x, axis=-1):
    x = x - x.max(axis=axis, keepdims=True)
    e = np.exp(x)
    return e / e.sum(axis=axis, keepdims=True)


def _sigmoid(x):
    return 1.0 / (1.0 + np.exp(-x))


def decode_v8(outputs, conf_thres, model_size):
    """The 6 raw heads -> (boxes_xyxy, scores) in model-input pixel coords.

    Outputs are paired by feature-map size; the 64-channel tensor of each pair is
    the DFL box branch and the 1-channel one is the class branch. Dict order from
    HailoRT is not guaranteed, hence the pairing by shape rather than by name."""
    feats = {}
    for arr in outputs.values():
        a = np.squeeze(arr)
        if a.ndim == 2:
            a = a[..., None]
        h, _, c = a.shape
        feats.setdefault(h, {})[("box" if c == DFL_BINS * 4 else "cls")] = a

    bins = np.arange(DFL_BINS, dtype=np.float32)
    boxes_all, scores_all = [], []
    for size, fc in sorted(feats.items()):
        if "box" not in fc or "cls" not in fc:
            raise RuntimeError(f"feature size {size} missing box/cls output")
        stride = model_size // size

        box = fc["box"].reshape(-1, 4, DFL_BINS).astype(np.float32)
        dist = (_softmax(box, axis=-1) * bins).sum(-1)        # (N,4) l,t,r,b

        gy, gx = np.meshgrid(np.arange(size), np.arange(size), indexing="ij")
        ax = gx.reshape(-1).astype(np.float32) + 0.5
        ay = gy.reshape(-1).astype(np.float32) + 0.5

        x1 = (ax - dist[:, 0]) * stride
        y1 = (ay - dist[:, 1]) * stride
        x2 = (ax + dist[:, 2]) * stride
        y2 = (ay + dist[:, 3]) * stride

        score = _sigmoid(fc["cls"].reshape(-1).astype(np.float32))
        keep = score >= conf_thres
        boxes_all.append(np.stack([x1, y1, x2, y2], axis=1)[keep])
        scores_all.append(score[keep])

    if not boxes_all or all(len(b) == 0 for b in boxes_all):
        return np.zeros((0, 4), np.float32), np.zeros((0,), np.float32)
    return (np.concatenate(boxes_all).astype(np.float32),
            np.concatenate(scores_all).astype(np.float32))


def nms(boxes, scores, iou_thres):
    if len(boxes) == 0:
        return []
    x1, y1, x2, y2 = boxes.T
    areas = (x2 - x1).clip(0) * (y2 - y1).clip(0)
    order = scores.argsort()[::-1]
    keep = []
    while order.size > 0:
        i = order[0]
        keep.append(i)
        xx1 = np.maximum(x1[i], x1[order[1:]])
        yy1 = np.maximum(y1[i], y1[order[1:]])
        xx2 = np.minimum(x2[i], x2[order[1:]])
        yy2 = np.minimum(y2[i], y2[order[1:]])
        inter = np.maximum(0, xx2 - xx1) * np.maximum(0, yy2 - yy1)
        iou = inter / (areas[i] + areas[order[1:]] - inter + 1e-9)
        order = order[1:][iou <= iou_thres]
    return keep


# ---- overscan calibration ------------------------------------------------------
# FPV goggles fed over an HDMI VTX almost never show the whole frame: the link
# overscans, so a band around the edge is simply never displayed. There is no way to
# query how wide that band is, so measure it -- show rings at known insets and let the
# pilot report the innermost one they can see whole.
_CAL_RINGS = ((0.0,   (0, 0, 255)),      # red    -- the true panel edge
              (2.5,   (0, 165, 255)),    # orange
              (5.0,   (0, 255, 0)),      # green  -- typical goggle overscan
              (7.5,   (255, 255, 0)),    # cyan
              (10.0,  (255, 255, 255)))  # white


def overscan_pattern(w, h, src_aspect=4 / 3):
    """Nested labelled rings at known insets, for measuring goggle overscan."""
    img = np.full((h, w, 3), 40, np.uint8)   # grey, so "black" still reads as no-signal
    f = cv2.FONT_HERSHEY_SIMPLEX
    for pct, col in _CAL_RINGS:
        m = pct / 100.0
        x0, y0 = int(round(w * m)), int(round(h * m))
        x1, y1 = w - 1 - x0, h - 1 - y0
        cv2.rectangle(img, (x0, y0), (x1, y1), col, 2)
        lbl = f"{pct:g}%"
        cv2.putText(img, lbl, (x0 + 8, y0 + 26), f, 0.7, col, 2, cv2.LINE_AA)
        (tw, _), _ = cv2.getTextSize(lbl, f, 0.7, 2)
        cv2.putText(img, lbl, (x1 - tw - 8, y1 - 12), f, 0.7, col, 2, cv2.LINE_AA)

    # One reference box only: where a 4:3 feed lands at the usual 5% setting. Drawing
    # one per ring was unreadable -- they are all nearly full height, so their vertical
    # edges cut straight through the rings the pilot is trying to read.
    m = 0.05
    sc = min(w * (1 - 2 * m) / src_aspect, h * (1 - 2 * m))
    dw, dh = int(round(sc * src_aspect)), int(round(sc))
    bx, by = (w - dw) // 2, (h - dh) // 2
    cv2.rectangle(img, (bx, by), (bx + dw, by + dh), (200, 0, 200), 1)
    cv2.putText(img, "4:3 feed @5%", (bx + 8, by + dh - 10), f, 0.5,
                (200, 0, 200), 1, cv2.LINE_AA)

    cx, cy = w // 2, h // 2
    cv2.line(img, (cx - 50, cy), (cx + 50, cy), (255, 255, 255), 1)
    cv2.line(img, (cx, cy - 50), (cx, cy + 50), (255, 255, 255), 1)
    lines = ["OVERSCAN CALIBRATION", f"HDMI mode {w}x{h}", "",
             "innermost ring you can see WHOLE", "= your --hdmi-underscan value",
             "", "magenta box = the 4:3 feed at 5%", "q / ESC to quit"]
    for i, t in enumerate(lines):
        (tw, th), _ = cv2.getTextSize(t, f, 0.6, 1)
        cv2.putText(img, t, (cx - tw // 2, cy + 90 + i * 26), f, 0.6,
                    (230, 230, 230), 1, cv2.LINE_AA)
    return img


# ------------------------------------------------------------------ direct HDMI
def _force_kmsdrm_env(env):
    """Point SDL at the HDMI connector, overriding whatever the shell already set.

    Deliberately not setdefault: ~/.bashrc on this Pi exports SDL_VIDEODRIVER=fbcon,
    and inheriting that sent SDL to a framebuffer device that no longer exists -- a
    segfault that landed AFTER the preflight (which forced kmsdrm) had already
    reported the display free. Both paths call this, so they cannot disagree again.
    """
    env["SDL_VIDEODRIVER"] = "kmsdrm"
    env["SDL_VIDEO_DOUBLE_BUFFER"] = "1"
    for stale in ("SDL_FBDEV", "SDL_VIDEO_FBCON_DEV", "DISPLAY", "WAYLAND_DISPLAY"):
        env.pop(stale, None)
    return env


def _display_manager_running():
    """Which login/display manager is holding the screen, if any."""
    for unit in ("lightdm", "gdm3", "gdm", "sddm", "greetd"):
        try:
            if subprocess.run(["systemctl", "is-active", "--quiet", unit],
                              timeout=5).returncode == 0:
                return unit
        except Exception:
            pass
    return None


def hdmi_preflight():
    """Can SDL actually take the display? Find out in a CHILD process.

    When a compositor holds DRM master, SDL's KMSDRM backend does not raise -- it
    SEGFAULTS. In-process that kills everything, including an already-open Hailo
    VDevice, and all the user sees is "Segmentation fault" with no hint of the cause.
    Probing in a child turns that crash into a return code we can explain.
    """
    code = "import pygame;pygame.display.init();pygame.display.quit()"
    try:
        r = subprocess.run([sys.executable, "-c", code], capture_output=True,
                           text=True, timeout=40,
                           env=_force_kmsdrm_env(dict(os.environ)))
    except Exception as e:
        return False, f"probe failed to run: {e}"
    if r.returncode == 0:
        return True, ""
    if r.returncode < 0:
        return False, f"SDL crashed with signal {-r.returncode} (DRM master is taken)"
    return False, (r.stderr or "").strip().splitlines()[-1] if r.stderr else "unknown"


class HDMIOut:
    """Put frames on the HDMI connector directly, with no desktop in the way.

    WHY NOT THE FRAMEBUFFER
      The classic trick is to write raw pixels to /dev/fb0. This Pi has no /dev/fb*
      at all -- Bookworm on a Pi 5 drives the display through DRM/KMS and ships no
      fbdev emulation -- so there is nothing to write to. SDL's KMSDRM backend is the
      modern equivalent: it talks to the same kernel interface the compositor does,
      and scans the buffer out to the connector itself.

    WHY THE DESKTOP MUST BE STOPPED
      DRM master is exclusive. While labwc (or any compositor) is running it owns
      /dev/dri/card1, and this will fail to initialise. Stop the desktop first --
      see the note printed on failure.

    WHAT THIS BUYS over a fullscreen desktop window: no compositor in the path, so
    one less buffer copy and one less frame of latency, no desktop furniture that a
    capture device would otherwise transmit, and nothing to go wrong if the session
    locks or a dialog opens on top.
    """

    def __init__(self, size=None, fit="contain", underscan=0.0, offset=(0, 0)):
        _force_kmsdrm_env(os.environ)
        import pygame
        self.pg = pygame
        pygame.display.init()
        info = pygame.display.Info()
        self.w, self.h = size or (info.current_w, info.current_h)
        self.screen = pygame.display.set_mode((self.w, self.h), pygame.FULLSCREEN)
        try:
            pygame.mouse.set_visible(False)
        except Exception:
            pass
        self.fit = fit
        self.underscan = min(max(underscan, 0.0), 25.0) / 100.0
        self.offset = offset
        self.canvas = np.zeros((self.h, self.w, 3), np.uint8)
        self._src = None            # source shape the cached rect was computed for
        self._dst = None            # (x, y, w, h) on the panel
        self._view = None           # canvas slice the frame is written into
        self._sub = None            # matching region of the scaled frame
        print(f"HDMI (kmsdrm): {self.w}x{self.h}  fit={fit} "
              f"underscan={underscan:g}% offset={offset[0]},{offset[1]}")

    def _rect(self, sw, sh):
        """Where a sw x sh frame lands on the panel.

        The safe area is the panel inset by `underscan` on every side -- the part a
        goggle that overscans will actually show. `contain` then fits the frame inside
        it whole (letterboxing rather than distorting a 4:3 feed on a 16:9 panel),
        `cover` fills it and lets the overflow clip, `stretch` just distorts.
        """
        m = self.underscan
        aw, ah = self.w * (1 - 2 * m), self.h * (1 - 2 * m)
        if self.fit == "stretch":
            dw, dh = aw, ah
        else:
            s = min(aw / sw, ah / sh) if self.fit == "contain" else max(aw / sw, ah / sh)
            dw, dh = sw * s, sh * s
        dw, dh = max(1, int(round(dw))), max(1, int(round(dh)))
        return ((self.w - dw) // 2 + self.offset[0],
                (self.h - dh) // 2 + self.offset[1], dw, dh)

    def _prepare(self, sw, sh):
        """Work out where the frame lands, and paint the letterbox bars -- once.

        The naive version memset the whole 1280x720x3 panel every frame to repaint
        bars that never change, then made two more full-panel copies (a cvtColor
        allocation and a .tobytes()). Three avoidable passes over 2.76 MB, which cost
        2.4 ms/frame measured. The bars are painted here instead, the colour convert
        writes straight into its destination slice, and pygame is handed the array
        itself -- it takes the buffer protocol, so no bytes copy.
        """
        self._src = (sw, sh)
        x, y, dw, dh = self._dst = self._rect(sw, sh)
        px0, py0 = max(0, x), max(0, y)
        px1, py1 = min(self.w, x + dw), min(self.h, y + dh)
        self.canvas[:] = 0                       # bars, painted once
        if px1 > px0 and py1 > py0:
            self._view = self.canvas[py0:py1, px0:px1]
            self._sub = (py0 - y, py1 - y, px0 - x, px1 - x)
        else:
            self._view = self._sub = None        # entirely off-panel
        print(f"HDMI: {sw}x{sh} -> {dw}x{dh} at ({x},{y}) on {self.w}x{self.h}")

    def show(self, bgr):
        sh, sw = bgr.shape[:2]
        if (sw, sh) != self._src:
            self._prepare(sw, sh)
        _, _, dw, dh = self._dst
        # INTER_AREA is the correct kernel when shrinking; INTER_LINEAR aliases.
        img = cv2.resize(bgr, (dw, dh),
                         interpolation=cv2.INTER_AREA if dw < sw else cv2.INTER_LINEAR)
        if self._view is not None:
            sy0, sy1, sx0, sx1 = self._sub
            cv2.cvtColor(img[sy0:sy1, sx0:sx1], cv2.COLOR_BGR2RGB, dst=self._view)
        surf = self.pg.image.frombuffer(self.canvas, (self.w, self.h), "RGB")
        self.screen.blit(surf, (0, 0))
        self.pg.display.flip()

    def show_native(self, bgr):
        """Blit at panel resolution with no scaling -- for the calibration pattern,
        whose whole point is that its rings sit on exact pixel insets."""
        rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
        surf = self.pg.image.frombuffer(rgb.tobytes(), (self.w, self.h), "RGB")
        self.screen.blit(surf, (0, 0))
        self.pg.display.flip()

    def should_quit(self):
        """q or ESC, read through SDL's evdev input -- there is no window manager
        here to deliver key events any other way."""
        for e in self.pg.event.get():
            if e.type == self.pg.QUIT:
                return True
            if e.type == self.pg.KEYDOWN and e.key in (self.pg.K_q, self.pg.K_ESCAPE):
                return True
        return False

    def close(self):
        try:
            self.pg.quit()
        except Exception:
            pass


# ------------------------------------------------------------------ FC telemetry OSD
def _osd_text(img, text, org, scale, color, thick=1, anchor="l"):
    """Outlined text (readable on sky and grass). anchor l / r / c on org's x."""
    (tw, th), _ = cv2.getTextSize(text, cv2.FONT_HERSHEY_SIMPLEX, scale, thick)
    x = org[0] - (tw if anchor == "r" else tw // 2 if anchor == "c" else 0)
    cv2.putText(img, text, (x, org[1]), cv2.FONT_HERSHEY_SIMPLEX, scale, (0, 0, 0), thick + 2, cv2.LINE_AA)
    cv2.putText(img, text, (x, org[1]), cv2.FONT_HERSHEY_SIMPLEX, scale, color, thick, cv2.LINE_AA)
    return tw


def draw_osd(img, s, vfov_deg=33.4, warn_cell=3.5, crit_cell=3.3):
    """DJI/Caddx-style flight OSD from fc_link.FCLink.snapshot()."""
    h, w = img.shape[:2]
    k = w / 640.0
    WHITE, GREEN, YELLOW, RED, CYAN = (255, 255, 255), (80, 230, 80), (0, 220, 255), (40, 40, 255), (255, 220, 80)
    big, med, sm = 0.75 * k, 0.55 * k, 0.45 * k
    t1, t2 = max(1, int(round(k))), max(2, int(round(2 * k)))
    blink = int(time.monotonic() * 2) % 2 == 0

    ok = s.get("connected") and s.get("age_ms") is not None and s["age_ms"] < 1500
    if not ok:
        _osd_text(img, "NO TELEMETRY", (w // 2, int(h * 0.62)), big, RED if blink else WHITE, t2, "c")
        if s.get("error"):
            _osd_text(img, str(s["error"])[:48], (w // 2, int(h * 0.62 + 24 * k)), sm, WHITE, t1, "c")

    # top centre: mode, armed, heading
    mode = s.get("mode", "---")
    armed = s.get("armed")
    _osd_text(img, f"{mode}  {'ARMED' if armed else 'DISARMED'}", (w // 2, int(24 * k)), med,
              RED if armed else WHITE, t1, "c")
    if s.get("heading") is not None:
        _osd_text(img, f"{s['heading']:03d}", (w // 2, int(46 * k)), sm, WHITE, t1, "c")

    # top right: flight timer, telemetry rate
    at = int(s.get("armed_time") or 0)
    _osd_text(img, f"{at // 60:02d}:{at % 60:02d}", (w - int(8 * k), int(24 * k)), med, WHITE, t1, "r")
    _osd_text(img, f"TLM {s.get('rate', 0):.0f}/s", (w - int(8 * k), int(44 * k)), sm,
              GREEN if ok else RED, t1, "r")

    # centre: artificial horizon (roll + pitch) and a fixed aircraft symbol
    cx, cy = w // 2, h // 2
    cv2.line(img, (cx - int(18 * k), cy), (cx - int(6 * k), cy), WHITE, t2)
    cv2.line(img, (cx + int(6 * k), cy), (cx + int(18 * k), cy), WHITE, t2)
    cv2.circle(img, (cx, cy), max(2, int(3 * k)), WHITE, -1)
    if s.get("roll") is not None:
        r = math.radians(s["roll"])
        py = cy + s["pitch"] * h / vfov_deg                 # nose up -> horizon goes down
        L = 0.22 * w
        dx, dy = L * math.cos(r), -L * math.sin(r)
        gap = 0.06 * w
        gx, gy = gap * math.cos(r), -gap * math.sin(r)
        for sg in (-1, 1):
            p0 = (int(cx + sg * gx), int(py + sg * gy))
            p1 = (int(cx + sg * dx), int(py + sg * dy))
            cv2.line(img, p0, p1, (0, 0, 0), t2 + 2, cv2.LINE_AA)
            cv2.line(img, p0, p1, CYAN, t2, cv2.LINE_AA)

    # bottom left: battery
    y0 = h - int(40 * k)
    vb, vc = s.get("vbat"), s.get("vcell")
    if vb is not None:
        col = GREEN if vc >= warn_cell else YELLOW if vc >= crit_cell else (RED if blink else WHITE)
        tw = _osd_text(img, f"{vb:4.1f}V", (int(8 * k), y0), big, col, t2)
        pct = s.get("bat_pct")
        bx, by, bw, bh = int(14 * k) + tw, y0 - int(18 * k), int(34 * k), int(16 * k)
        cv2.rectangle(img, (bx, by), (bx + bw, by + bh), WHITE, t1)
        cv2.rectangle(img, (bx + bw, by + bh // 4), (bx + bw + int(3 * k), by + 3 * bh // 4), WHITE, -1)
        if pct is not None:
            cv2.rectangle(img, (bx + 2, by + 2), (bx + 2 + int((bw - 4) * pct / 100), by + bh - 2), col, -1)
        line2 = f"{vc:4.2f}V/c"
        if s.get("ibat") is not None:
            line2 += f"  {s['ibat']:5.1f}A"
        if s.get("mah") is not None:
            line2 += f"  {s['mah']:4d}mAh"
        _osd_text(img, line2, (int(8 * k), h - int(14 * k)), sm, WHITE, t1)
        if vc < warn_cell:
            _osd_text(img, "LOW BATTERY", (w // 2, h - int(60 * k)), med, col, t2, "c")

    # bottom right: altitude, climb, speed, GPS
    xr = w - int(8 * k)
    if s.get("alt") is not None:
        _osd_text(img, f"ALT {s['alt']:5.1f}m", (xr, y0 - int(22 * k)), med, WHITE, t1, "r")
    if s.get("climb") is not None:
        _osd_text(img, f"VS {s['climb']:+4.1f}m/s", (xr, y0), sm, WHITE, t1, "r")
    sp = f"{s['gspeed'] * 3.6:3.0f}km/h" if s.get("gspeed") is not None else ""
    if s.get("sats") is not None:
        sp += f"  SAT {s['sats']}"
    if sp:
        _osd_text(img, sp, (xr, h - int(14 * k)), sm, WHITE if (s.get("fix") or 0) >= 3 else YELLOW, t1, "r")


FRAME_COLS = ["frame", "t_read_mono", "t_read_wall", "t_v4l2_ms", "infer_ms", "n_tracks",
              "best_id", "best_x1", "best_y1", "best_x2", "best_y2", "best_conf",
              "tlm_ok", "tlm_age_ms", "mode", "armed", "att_t_fc", "att_t_pi_mono", "att_age_ms",
              "roll", "pitch", "yaw", "p", "q", "r", "alt", "climb", "gspeed", "heading",
              "vbat", "vcell", "ibat", "mah", "sats", "rc1", "rc2", "rc3", "rc4", "m1", "m2", "m3", "m4"]


def frame_row(proc, t_read, t_wall, t_v4l2, infer_ms, tracks, s):
    best = max(tracks, key=lambda t: t.conf) if tracks else None
    f = lambda v, n=4: "" if v is None else (round(v, n) if isinstance(v, float) else v)
    row = [proc, f"{t_read:.6f}", f"{t_wall:.6f}", f(t_v4l2, 3), f(infer_ms, 2), len(tracks)]
    row += ([best.id, *[round(float(v), 1) for v in best.box], round(float(best.conf), 3)] if best else [""] * 6)
    if s is None:
        return row + [""] * (len(FRAME_COLS) - len(row))
    ok = bool(s.get("connected")) and s.get("age_ms") is not None and s["age_ms"] < 1500
    row += [int(ok), f(s.get("age_ms"), 1), s.get("mode", ""), "" if s.get("armed") is None else int(s["armed"]),
            f(s.get("att_t_fc"), 4), f(s.get("att_t_pi"), 6), f(s.get("att_age_ms"), 1)]
    row += [f(s.get(k), 3) for k in ("roll", "pitch", "yaw")] + [f(s.get(k), 5) for k in ("p", "q", "r")]
    row += [f(s.get(k), 3) for k in ("alt", "climb", "gspeed")] + [s.get("heading", "")]
    row += [f(s.get(k), 3) for k in ("vbat", "vcell", "ibat")] + [s.get(k, "") for k in
                                                                ("mah", "sats", "rc1", "rc2", "rc3", "rc4",
                                                                 "m1", "m2", "m3", "m4")]
    return row


# ------------------------------------------------------------------ power-cut-safe video recording
class SegmentedWriter:
    """cv2.VideoWriter that starts a new file every `segment_s` seconds: base.mp4 -> base_000.mp4, base_001.mp4...

    WHY: an MP4's index ('moov') is written only when the file is closed. Pulling the battery mid-run used
    to leave the whole recording unplayable. Now every finished segment is closed AND flushed to the SD card
    (fsync, in a background thread so the tracker never waits on the card), so a power cut can only cut the
    segment being written -- at most `segment_s` seconds -- and even that one can be rebuilt with untrunc.
    Join segments:  ffmpeg -f concat -safe 0 -i <(for f in base_*.mp4; do echo "file '$PWD/$f'"; done) -c copy all.mp4
    """

    def __init__(self, path, fps, segment_s=20.0, fourcc="mp4v"):
        p = Path(path)
        self.stem, self.suffix = str(p.with_suffix("")), p.suffix or ".mp4"
        self.fps, self.segment_s = fps, segment_s
        self.fourcc = cv2.VideoWriter_fourcc(*fourcc)
        self.writer, self.size, self.index, self.t0 = None, None, 0, 0.0
        self.paths = []

    def _open(self, size):
        path = f"{self.stem}_{self.index:03d}{self.suffix}"
        self.writer = cv2.VideoWriter(path, self.fourcc, self.fps, size)
        self.size, self.t0 = size, time.monotonic()
        self.paths.append(path)
        self.index += 1

    @staticmethod
    def _fsync(path):
        try:
            fd = os.open(path, os.O_RDONLY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        except OSError:
            pass

    def _close(self, background=True):
        if self.writer is None:
            return
        self.writer.release()                    # writes the MP4 index: the segment is now playable
        self.writer = None
        path = self.paths[-1]
        if background:
            import threading
            threading.Thread(target=self._fsync, args=(path,), daemon=True).start()
        else:
            self._fsync(path)

    def write(self, frame):
        size = (frame.shape[1], frame.shape[0])
        if self.writer is not None and (time.monotonic() - self.t0 >= self.segment_s or size != self.size):
            self._close()
        if self.writer is None:
            self._open(size)
        self.writer.write(frame)

    def release(self):
        self._close(background=False)

    def describe(self):
        if not self.paths:
            return "(nothing recorded)"
        return f"{self.paths[0]} ... {Path(self.paths[-1]).name}  ({len(self.paths)} x {self.segment_s:g} s segments)"


class FFmpegWriter:
    """ONE power-cut-safe MP4 per recording: frames are piped to ffmpeg, which writes a FRAGMENTED MP4
    (H.264, a fragment per keyframe = every second). The file is playable up to the last fragment even when
    the battery is pulled mid-flight -- no index at the end is needed. Frames are stamped with the wall clock,
    so the video plays at the real speed whatever the actual tracker frame rate was."""

    def __init__(self, path):
        self.path, self.proc, self.size, self.failed = str(path), None, None, False

    def _start(self, size):
        w, h = size
        cmd = ["ffmpeg", "-loglevel", "error", "-y",
               "-use_wallclock_as_timestamps", "1", "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{w}x{h}",
               "-i", "-",
               "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
               "-pix_fmt", "yuv420p", "-g", "20", "-fps_mode", "vfr"]
        # ONLY DIFFERENCE FROM balloon_tracker_hailo.py
        #
        # Fragmented MP4 cuts a fragment per keyframe, so with -g 20 at 25 fps
        # each fragment holds 800 ms of video. A reader cannot emit ANY frame
        # until the whole fragment arrives, so frames leave in clumps of 20
        # with ~0 ms between them and an 800 ms pause after. Measured on the
        # live link: p50 gap 0.0 ms, p95 15.9 ms, max 832.5 ms. That is the
        # latency, and it is structural -- no amount of tuning downstream
        # removes it.
        #
        # Writing to a pipe instead, emit a raw Annex-B elementary stream: no
        # container, no fragments, each frame leaves as it is encoded. Files
        # keep the original fragmented-MP4 behaviour, which is what makes the
        # recording survive a power cut.
        import stat as _stat
        _is_fifo = False
        try:
            _is_fifo = _stat.S_ISFIFO(os.stat(self.path).st_mode)
        except OSError:
            pass
        if _is_fifo:
            # RADIO PATH -- capped CBR, never CRF.
            #
            # CRF holds QUALITY constant and lets the bitrate float; CBR holds
            # the BITRATE and lets quality float. A radio has a hard ceiling,
            # so CBR is the only correct choice here: a link that stays up at
            # lower quality beats one that breaks at high quality.
            #
            # CRF 23 measured 7.4 Mbit/s average, which after FEC 12/8 is
            # 11.2 Mbit/s on air against MCS 3's 11.3 Mbit/s ceiling -- 99%
            # utilisation, with motion spiking straight through it. At MCS 1
            # the ceiling is 5.6 Mbit/s, so uncapped CRF would overrun it
            # twice over. wfb-ng's author states the rule as: video bandwidth
            # < 0.5 of radio bandwidth.
            #
            # -b:v    average target
            # -maxrate ceiling the encoder may never exceed
            # -bufsize window the rate is averaged over. 600k at 3300k is a
            #          ~180 ms window: short enough that an overshoot cannot
            #          outlast the radio's buffer, long enough that quality
            #          does not visibly pump on every pan.
            #
            # Overridable so a test does not need a code edit:
            #   WFB_VIDEO_BITRATE / WFB_VIDEO_MAXRATE / WFB_VIDEO_BUFSIZE
            cmd += ["-b:v", os.environ.get("WFB_VIDEO_BITRATE", "3000k"),
                    "-maxrate", os.environ.get("WFB_VIDEO_MAXRATE", "3300k"),
                    "-bufsize", os.environ.get("WFB_VIDEO_BUFSIZE", "600k"),
                    "-f", "h264", "-bsf:v", "dump_extra", self.path]
        else:
            # DISK PATH -- unchanged. Nothing rate-limits a file, and the
            # flight footage is the deliverable, so it keeps CRF 23.
            cmd += ["-crf", "23",
                    "-movflags", "+frag_keyframe+empty_moov+default_base_moof", self.path]
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
        self.size = size

    def write(self, frame):
        if self.failed:
            return
        size = (frame.shape[1], frame.shape[0])
        try:
            if self.proc is None:
                self._start(size)
            if size != self.size:                        # ffmpeg is fixed to one size
                frame = cv2.resize(frame, self.size)
            self.proc.stdin.write(np.ascontiguousarray(frame).tobytes())
        except (BrokenPipeError, OSError) as e:
            print(f"video {self.path}: ffmpeg stopped ({e}); recording off")
            self.failed = True

    def release(self):
        if self.proc is None:
            return
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=15)
        except Exception:
            self.proc.kill()
        SegmentedWriter._fsync(self.path)

    def describe(self):
        return self.path if self.proc is not None else "(nothing recorded)"


def make_video_writer(path, fps, segment_s):
    """One fragmented MP4 via ffmpeg if available (power-cut safe, real-time speed); else 20 s OpenCV segments."""
    import shutil
    if shutil.which("ffmpeg"):
        return FFmpegWriter(path)
    print(f"ffmpeg not found: recording {path} as {segment_s:g} s segments instead")
    return SegmentedWriter(path, fps, segment_s)


class LatestFrame:
    """Live camera only: read on a background thread and hand the loop the NEWEST
    frame, discarding any it was too slow for.

    Without this, cap.read() returns the OLDEST of OpenCV's 4 queued V4L2 buffers.
    The camera runs far faster than this loop (~25 fps), so every buffer is full
    and each frame waits ~4 loop cycles before it is processed. Measured on swift2
    with the driver's own capture timestamps (640x480 MJPG, 40 ms per loop):
    frame age at read 165 ms plain, 39 ms with BUFFERSIZE=1, 9 ms with this --
    for ~18% of one core, spent decoding frames that are then dropped.

    Same idea as CaptureThread (lossy=True) in ~/balloon_hailo_thread. Drop-in for
    the calls main() makes: isOpened(), read(), get(), release()."""

    def __init__(self, cap):
        import threading
        self.cap = cap
        self._cond = threading.Condition()
        self._item = None            # (ok, frame, ts) not yet handed to the loop
        self._ts = 0.0               # V4L2 capture time (ms, CLOCK_MONOTONIC) of last read()
        self._stop = False
        self._t = threading.Thread(target=self._run, daemon=True, name="latest-frame")
        self._t.start()

    def _run(self):
        while not self._stop:
            ok, frame = self.cap.read()
            ts = self.cap.get(cv2.CAP_PROP_POS_MSEC)
            with self._cond:
                self._item = (ok, frame, ts)
                self._cond.notify()
            if not ok:
                break

    def isOpened(self):
        return self.cap.isOpened()

    def get(self, prop):
        # POS_MSEC must describe the frame the loop actually got, not whatever the
        # reader thread grabbed since
        return self._ts if prop == cv2.CAP_PROP_POS_MSEC else self.cap.get(prop)

    def read(self):
        with self._cond:
            while self._item is None:
                self._cond.wait()
            (ok, frame, self._ts), self._item = self._item, None
        return ok, frame

    def release(self):
        # stop and join BEFORE releasing: releasing under a blocked read() in the
        # other thread is what aborts the process ("exception not rethrown")
        self._stop = True
        self._t.join(timeout=2.0)
        self.cap.release()


# LatestFrame copied 27 Oct 2026 from ~/link_lowlat/balloon_hailo (frame age in flight logs 194 ms -> ~10 ms)


def new_flight_dir(root):
    """<root>/<YYYYMMDD>_flightNN: the next free flight number, counted over ALL dates (27 Oct 2026: the Pi
    clock is wrong in the field -- no internet, no GPS -- so per-date numbering could repeat a folder name)."""
    import re
    root = Path(root)
    root.mkdir(parents=True, exist_ok=True)
    date = time.strftime("%Y%m%d")
    nums = [int(m.group(1)) for p in root.glob("*_flight*")
            if (m := re.fullmatch(r"\d{8}_flight(\d+)", p.name))]
    d = root / f"{date}_flight{max(nums, default=0) + 1:02d}"
    d.mkdir()
    return d


# ------------------------------------------------------------------ Hailo runtime
class HailoYOLOv8:
    """Minimal synchronous HailoRT wrapper: uint8 in, dequantized float32 out."""

    def __init__(self, hef_path):
        from hailo_platform import (HEF, VDevice, ConfigureParams, HailoStreamInterface,
                                    InferVStreams, InputVStreamParams, OutputVStreamParams,
                                    FormatType)
        self._stack = contextlib.ExitStack()
        self.hef = HEF(str(hef_path))
        self.target = self._stack.enter_context(VDevice())
        cfg = ConfigureParams.create_from_hef(self.hef, interface=HailoStreamInterface.PCIe)
        self.ng = self.target.configure(self.hef, cfg)[0]
        ng_params = self.ng.create_params()
        self.in_info = self.hef.get_input_vstream_infos()[0]
        self.out_infos = self.hef.get_output_vstream_infos()
        in_params = InputVStreamParams.make(self.ng, format_type=FormatType.UINT8)
        # FLOAT32 out: HailoRT dequantizes for us, so decode_v8 gets real logits.
        out_params = OutputVStreamParams.make(self.ng, format_type=FormatType.FLOAT32)
        self.pipe = self._stack.enter_context(InferVStreams(self.ng, in_params, out_params))
        self._stack.enter_context(self.ng.activate(ng_params))
        self.input_hw = tuple(self.in_info.shape[:2])

    def infer(self, rgb_uint8):
        return self.pipe.infer({self.in_info.name: rgb_uint8[np.newaxis, ...]})

    def close(self):
        self._stack.close()


def detect(model, frame_bgr, fov, conf, iou):
    """Full detect for one frame -> (N,5) xyxy+conf in frame_bgr pixel coords."""
    map_x, map_y, alpha, beta, imgsz = fov
    lb, ratio, pad_l, pad_t = letterbox(frame_bgr, imgsz)
    rgb = cv2.cvtColor(lb, cv2.COLOR_BGR2RGB)
    # The model only ever saw foveated frames; the HEF does not contain the warp.
    foveated = cv2.remap(rgb, map_x, map_y, cv2.INTER_LINEAR,
                         borderMode=cv2.BORDER_REPLICATE)

    t0 = time.perf_counter()
    outputs = model.infer(np.ascontiguousarray(foveated))
    infer_ms = (time.perf_counter() - t0) * 1000.0

    boxes, scores = decode_v8(outputs, conf, imgsz)
    keep = nms(boxes, scores, iou)
    boxes, scores = boxes[keep], scores[keep]

    if len(boxes):
        boxes = unwarp_boxes(boxes, alpha, beta, imgsz)     # warped -> letterboxed
        boxes[:, [0, 2]] = (boxes[:, [0, 2]] - pad_l) / ratio   # -> frame coords
        boxes[:, [1, 3]] = (boxes[:, [1, 3]] - pad_t) / ratio
        h, w = frame_bgr.shape[:2]
        boxes[:, [0, 2]] = boxes[:, [0, 2]].clip(0, w - 1)
        boxes[:, [1, 3]] = boxes[:, [1, 3]].clip(0, h - 1)

    dets = np.hstack([boxes, scores[:, None]]).astype(np.float32) if len(boxes) \
        else np.zeros((0, 5), np.float32)
    return dets, infer_ms


def filter_dets_np(dets, args, frame, w, h):
    """balloon_tracker.filter_dets, for plain numpy dets instead of an ultralytics
    Results object. Same aspect / area / brightness sanity gates."""
    if not len(dets):
        return dets
    bw, bh = dets[:, 2] - dets[:, 0], dets[:, 3] - dets[:, 1]
    asp = np.maximum(bw, bh) / (np.minimum(bw, bh) + 1e-6)
    dets = dets[(asp <= args.max_aspect) & ((bw * bh) <= args.max_area_frac * (w * h))]
    if args.min_value > 0 and len(dets):
        dets = dets[box_brightness(frame, dets) >= args.min_value]
    return dets


def load_fov(path):
    f = np.load(path)
    return (f["map_x"], f["map_y"], float(f["alpha"]), float(f["beta"]), int(f["imgsz"]))


def parse_args():
    p = argparse.ArgumentParser(
        description="Hailo-8 INT8 balloon detector + camera-motion-compensated tracker (Pi)")
    # Not required at parse time because --hdmi-cal needs no camera; main() enforces
    # it for every other mode.
    p.add_argument("--video", default=None,
                   help="video path or camera index (e.g. 0). Required except with "
                        "--hdmi-cal.")
    add_common_args(p)
    p.add_argument("--hef", default=str(DEFAULT_HEF))
    p.add_argument("--fov", default=str(DEFAULT_FOV),
                   help="foveation LUT npz (host-side warp; not baked into the HEF)")
    p.add_argument("--iou", type=float, default=0.45, help="NMS IoU threshold")
    p.add_argument("--out", default=None)
    p.add_argument("--no-video", action="store_true")
    p.add_argument("--csv", default=None, help="per-frame track rows (camera: on by default)")
    p.add_argument("--record", default=None,
                   help="save the RAW input frames to this mp4 (camera: on by default; 'none' disables)")
    p.add_argument("--flip", action="store_true",
                   help="flip the feed about the X axis (top-bottom). Applied to the "
                        "frame as it is read, BEFORE the raw recording and everything "
                        "else, so the detector, the tracker, the display and both mp4s "
                        "all share one orientation -- and replaying the raw file "
                        "reproduces the run without needing --flip again.")
    p.add_argument("--window", choices=("fullscreen", "fit", "auto"), default="fullscreen",
                   help="how the preview is SHOWN. This only scales what reaches the "
                        "screen -- the capture resolution, the detector and both mp4s are "
                        "untouched. fullscreen (default) fills the display; fit = a "
                        "resizable window scaled to the screen; auto = the old behaviour, "
                        "a window pinned to the frame's own pixel size, which is what "
                        "leaves blank desktop around a small frame.")
    p.add_argument("--keep-aspect", action="store_true",
                   help="letterbox instead of stretching, so a 4:3 frame is not distorted "
                        "on a 16:9 screen. The bars are drawn in the window background.")
    p.add_argument("--hdmi", action="store_true",
                   help="send the annotated frames STRAIGHT to the HDMI connector via "
                        "SDL/KMSDRM, with no desktop. Needs the compositor stopped, "
                        "because DRM master is exclusive. Use instead of --display.")
    p.add_argument("--hdmi-size", default=None, metavar="WxH",
                   help="force the HDMI mode (e.g. 1280x720); default is the "
                        "connector's current mode")
    p.add_argument("--hdmi-fit", choices=("contain", "stretch", "cover"),
                   default="contain",
                   help="how the frame maps onto the HDMI panel. contain = keep aspect "
                        "and letterbox (default; a 4:3 feed is not distorted on a 16:9 "
                        "panel), cover = keep aspect and crop to fill, stretch = fill "
                        "and distort (the old behaviour).")
    p.add_argument("--hdmi-underscan", type=float, default=0.0, metavar="PCT",
                   help="inset the picture by PCT%% on every side, so FPV goggles that "
                        "overscan the HDMI link do not crop it. 5 suits most goggles; "
                        "run --hdmi-cal to measure yours exactly.")
    p.add_argument("--hdmi-offset", default="0,0", metavar="X,Y",
                   help="shift the picture X,Y pixels, for goggles whose crop is not "
                        "centred.")
    p.add_argument("--hdmi-cal", action="store_true",
                   help="show an overscan calibration pattern on HDMI instead of the "
                        "feed: labelled rings at 0/2.5/5/7.5/10%%. The innermost ring "
                        "you can see whole in the goggles is your --hdmi-underscan.")
    p.add_argument("--max-frames", type=int, default=0)
    p.add_argument("--no-latest", action="store_true",
                   help="read frames with plain cap.read() (oldest of 4 queued, ~190 ms old) instead of LatestFrame")
    p.add_argument("--flights-dir", default=str(HERE / "flights"),
                   help="camera runs: one folder per flight here, <YYYYMMDD>_flightNN/ (flight.csv, flight.mp4, "
                        "raw.mp4, tracks.csv, telemetry/)")
    p.add_argument("--segment-s", type=float, default=20.0,
                   help="only without ffmpeg: record video in segments of this many seconds (each closed + "
                        "flushed, so pulling the power loses at most this much)")
    p.add_argument("--no-fc", action="store_true", help="no FC telemetry (OSD, frames.csv telemetry columns)")
    p.add_argument("--fc-device", default="/dev/ttyAMA0", help="FC serial port (Pi 5 GPIO14/15 = /dev/ttyAMA0)")
    p.add_argument("--fc-baud", type=int, default=921600)
    p.add_argument("--fc-request", action="store_true",
                   help="ask the FC for stream rates (needs the Pi->FC wire; otherwise set MAVn_* on the FC)")
    p.add_argument("--cells", type=int, default=6, help="main pack cells (OSD volts per cell)")
    p.add_argument("--no-osd", action="store_true", help="telemetry is logged but not drawn")
    p.add_argument("--osd-vfov", type=float, default=33.4, help="camera vertical FOV, deg (horizon scale)")
    return p.parse_args()


def main():
    args = parse_args()

    # Check the display BEFORE opening the Hailo: a KMSDRM segfault here would
    # otherwise take the accelerator down with it and leave it locked.
    if args.hdmi or args.hdmi_cal:
        ok, why = hdmi_preflight()
        if not ok:
            dm = _display_manager_running()
            msg = [f"cannot take over HDMI via KMSDRM: {why}",
                   "DRM master is exclusive -- a compositor currently owns the screen."]
            if dm:
                msg += [f"",
                        f"  sudo systemctl stop {dm}            <-- STOP, not start",
                        f"",
                        f"Killing labwc alone is not enough: {dm} restarts it as the",
                        f"login greeter within a second, and it takes the display again.",
                        f"Afterwards, bring the desktop back with:",
                        f"  sudo systemctl start {dm}",
                        f"Or boot to console permanently:",
                        f"  sudo systemctl set-default multi-user.target"]
            else:
                msg += ["", "  sudo fuser -v /dev/dri/card*     # see who holds it"]
            raise SystemExit("\n".join(msg))
        print("HDMI: DRM master is free")

    if not args.video and not args.hdmi_cal:
        raise SystemExit("--video is required (e.g. --video 0). "
                         "Only --hdmi-cal runs without it.")

    if args.hdmi_cal:
        # Nothing else is needed for this -- not the camera, not the accelerator.
        size = None
        if args.hdmi_size:
            wx, hx = args.hdmi_size.lower().split("x")
            size = (int(wx), int(hx))
        out = HDMIOut(size)
        pat = overscan_pattern(out.w, out.h)
        print("calibration pattern up. Look in the goggles: the innermost ring you can "
              "see WHOLE is your --hdmi-underscan value.\n"
              "quit with q/ESC on a keyboard attached to the Pi, or Ctrl+C here.")
        try:
            while not out.should_quit():
                out.show_native(pat)
                time.sleep(0.05)
        except KeyboardInterrupt:
            print()
        out.close()
        return
    for f in (args.hef, args.fov):
        if not Path(f).exists():
            raise SystemExit(f"not found: {f}")

    fov = load_fov(args.fov)
    print(f"foveation: alpha={fov[2]:.4f} beta={fov[3]:.4f} imgsz={fov[4]}  (applied host-side)")
    print(f"hef: {args.hef}")
    model = HailoYOLOv8(args.hef)
    if model.input_hw != (fov[4], fov[4]):
        print(f"WARNING: HEF input {model.input_hw} != foveation imgsz {fov[4]} -- "
              f"the warp LUT and the model disagree; boxes will be wrong")
    print(f"hef input: {model.input_hw}  outputs: {[o.name for o in model.out_infos]}")

    cap, is_cam = open_capture(args.video, args.cam_width, args.cam_height, args.cam_fps)
    if not cap.isOpened():
        raise SystemExit(f"cannot open {args.video}")
    if is_cam and not args.no_latest:
        cap = LatestFrame(cap)          # newest frame, not the oldest of 4 queued (27 Oct: 194 ms frame age)
        print("camera: newest-frame reader on (--no-latest to disable)")
    src_fps = args.cam_fps if is_cam else (cap.get(cv2.CAP_PROP_FPS) or 30.0)
    # camera runs: one folder per flight, <flights-dir>/<YYYYMMDD>_flightNN/, holding
    #   flight.csv (tracker + FC telemetry merged, one row per frame), flight.mp4 (tracker view + OSD),
    #   raw.mp4 (camera), tracks.csv (all tracks), telemetry/ (full FC log)
    flight_dir = new_flight_dir(args.flights_dir) if is_cam else None
    stem = str(flight_dir / "flight") if is_cam else Path(args.video).stem
    out_path = args.out or (str(flight_dir / "flight.mp4") if is_cam else f"{stem}_hailo_track.mp4")
    frames_path = str(flight_dir / "flight.csv") if is_cam else None
    tlm_dir = str(flight_dir / "telemetry") if is_cam else None
    if is_cam:
        args.record = args.record or str(flight_dir / "raw.mp4")
        args.csv = args.csv or str(flight_dir / "tracks.csv")
        print(f"flight folder: {flight_dir}")
    if args.record and args.record.lower() == "none":
        args.record = None

    hdmi = None
    if args.hdmi:
        size = None
        if args.hdmi_size:
            wx, hx = args.hdmi_size.lower().split("x")
            size = (int(wx), int(hx))
        try:
            ox, oy = (int(v) for v in args.hdmi_offset.lower().split(","))
            hdmi = HDMIOut(size, fit=args.hdmi_fit,
                           underscan=args.hdmi_underscan, offset=(ox, oy))
        except Exception as e:
            raise SystemExit(
                f"could not take over HDMI via KMSDRM: {type(e).__name__}: {e}\n"
                f"A compositor almost certainly holds DRM master. Either:\n"
                f"  sudo systemctl stop lightdm 2>/dev/null; "
                f"pkill -u $USER labwc wayfire 2>/dev/null   # stop it for now\n"
                f"  sudo systemctl set-default multi-user.target && sudo reboot "
                f"# boot to console permanently\n"
                f"Check with:  sudo fuser -v /dev/dri/card*")

    fc = None
    if is_cam and not args.no_fc:
        from fc_link import FCLink
        fc = FCLink(args.fc_device, args.fc_baud, log_dir=tlm_dir, cells=args.cells,
                    request=args.fc_request)
        print(f"FC telemetry: {args.fc_device} @ {args.fc_baud} -> {tlm_dir}/")
    frames_f = frames_w = None
    if is_cam:
        frames_f = open(frames_path, "w", newline="")
        frames_w = csv.writer(frames_f)
        frames_w.writerow(FRAME_COLS)

    tracker, ego = make_tracker(args), make_ego(args)
    writer = raw_writer = None
    csv_f = csv_w = None
    if args.csv:
        csv_f = open(args.csv, "w", newline="")
        csv_w = csv.writer(csv_f)
        csv_w.writerow(["frame", "track_id", "x1", "y1", "x2", "y2", "conf", "hits", "misses",
                        "vx", "vy", "obj_corners", "moving", "cam_vx", "cam_vy", "gmc_reliable"])

    proc = 0
    t0 = time.perf_counter()
    gmc_ok = 0
    infer_ms_avg = 0.0
    win_ready = False
    try:
        while True:
            ok, frame = cap.read()
            t_read, t_wall = time.monotonic(), time.time()      # Pi clock, same as the telemetry
            if not ok:
                break
            t_v4l2 = cap.get(cv2.CAP_PROP_POS_MSEC) if is_cam else None   # driver capture stamp, ms
            snap = fc.snapshot() if fc is not None else None     # telemetry at frame read, not after inference
            if args.flip:
                frame = cv2.flip(frame, 0)      # 0 = about the X axis (top-bottom)
            if args.record:
                if raw_writer is None:
                    raw_writer = make_video_writer(args.record, src_fps, args.segment_s)
                raw_writer.write(frame)
            frame = prep_frame(frame, args.crop, args.proc_width)
            gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
            vis = frame.copy()
            h, w = gray.shape

            exclude = [t.box for t in tracker.tracks] if (tracker.tracks and args.gmc_exclude > 0) else None
            eg = ego.step(gray, static=args.static, exclude_boxes=exclude, exclude_expand=args.gmc_exclude)
            if eg.reliable:
                gmc_ok += 1

            run_det = (proc % args.det_every == 0)
            dets = np.zeros((0, 5), np.float32)
            if run_det:
                dets, infer_ms = detect(model, frame, fov, min(args.conf, args.conf_low), args.iou)
                infer_ms_avg = infer_ms if proc == 0 else 0.9 * infer_ms_avg + 0.1 * infer_ms
                dets = filter_dets_np(dets, args, frame, w, h)
            tracks = tracker.step(dets, proc, eg, have_dets=run_det, new_conf=args.conf, img_wh=(w, h))

            draw_ego(vis, eg, eg.adaptive_thresh if eg.adaptive_thresh is not None else args.thresh)
            draw_tracks(vis, tracks)
            if snap is not None and not args.no_osd:
                draw_osd(vis, snap, vfov_deg=args.osd_vfov)
                cv2.putText(vis, f"balloons: {len(tracks)}  hailo {infer_ms_avg:.1f}ms",
                            (8, vis.shape[0] - int(70 * vis.shape[1] / 640)), cv2.FONT_HERSHEY_SIMPLEX,
                            0.5, (0, 0, 255), 1, cv2.LINE_AA)
            else:
                cv2.putText(vis, f"balloons: {len(tracks)}  frame {proc}  hailo {infer_ms_avg:.1f}ms",
                            (8, 22), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (0, 0, 255), 2)
            if frames_w is not None:
                frames_w.writerow(frame_row(proc, t_read, t_wall, t_v4l2, infer_ms if run_det else None,
                                            tracks, snap))
                if proc % 30 == 0:
                    frames_f.flush()
            if csv_w:
                cv = eg.cam_vel(w, h)
                for t in tracks:
                    csv_w.writerow([proc, t.id, *[f"{v:.1f}" for v in t.box], f"{t.conf:.3f}",
                                    t.hits, t.misses, f"{t.vel[0]:.2f}", f"{t.vel[1]:.2f}",
                                    t.n_obj, int(t.moving), f"{cv[0]:.2f}", f"{cv[1]:.2f}",
                                    int(eg.reliable)])

            if not args.no_video:
                if writer is None:
                    writer = make_video_writer(out_path, src_fps, args.segment_s)
                writer.write(vis)
            if hdmi is not None:
                hdmi.show(vis)
                if hdmi.should_quit():
                    break
            if args.display:
                if not win_ready:
                    # WINDOW_NORMAL lets the window be resized and the image scaled to
                    # it. The default AUTOSIZE pins the window to the frame's pixel
                    # size, so a 640x480 frame sits in a 640x480 window with the
                    # desktop showing around it -- the blank area being complained of.
                    cv2.namedWindow(WIN, cv2.WINDOW_NORMAL)
                    if args.keep_aspect:
                        cv2.setWindowProperty(WIN, cv2.WND_PROP_ASPECT_RATIO,
                                              cv2.WINDOW_KEEPRATIO)
                    if args.window == "fullscreen":
                        cv2.setWindowProperty(WIN, cv2.WND_PROP_FULLSCREEN,
                                              cv2.WINDOW_FULLSCREEN)
                    elif args.window == "fit":
                        hh, ww = vis.shape[:2]
                        sc = min(1920.0 / ww, 1080.0 / hh)
                        cv2.resizeWindow(WIN, int(ww * sc), int(hh * sc))
                    win_ready = True
                cv2.imshow(WIN, vis)
                if (cv2.waitKey(1) & 0xFF) in (ord("q"), 27):
                    break

            proc += 1
            if proc % 60 == 0:
                print(f"  {proc} frames  {proc / (time.perf_counter() - t0):4.1f} fps  "
                      f"hailo {infer_ms_avg:4.1f}ms  tracks={len(tracker.tracks)}  "
                      f"gmc_reliable={gmc_ok}/{proc}"
                      + (f"  fc {'ok' if fc.connected else 'NO LINK'} {fc.rate:.0f} msg/s" if fc else ""))
            if args.max_frames and proc >= args.max_frames:
                break
    except KeyboardInterrupt:
        print("\nstopped")
    finally:
        # The Hailo-8 admits ONE owner: a leaked VDevice makes every later run
        # (hailortcli included) fail with HAILO_OUT_OF_PHYSICAL_DEVICES.
        model.close()
        cap.release()
        if writer is not None:
            writer.release()
        if raw_writer is not None:
            raw_writer.release()
        if hdmi is not None:
            hdmi.close()
        if csv_f:
            csv_f.close()
        if frames_f:
            frames_f.close()
        if fc is not None:
            fc.close()
        if args.display:
            cv2.destroyAllWindows()
    print(f"\ndone: {proc} frames in {time.perf_counter() - t0:.1f}s  "
          f"({proc / max(time.perf_counter() - t0, 1e-6):.1f} fps end-to-end, "
          f"hailo {infer_ms_avg:.1f}ms/frame)  total track ids: {Track._next_id - 1}")
    if writer is not None:
        print(f"saved: {writer.describe()}")
    if args.csv:
        print(f"csv:   {args.csv}")
    if is_cam:
        print(f"flight: {frames_path}   telemetry: {tlm_dir}/")
    if raw_writer is not None:
        print(f"raw:   {raw_writer.describe()}")


if __name__ == "__main__":
    main()
