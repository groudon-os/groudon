#!/usr/bin/env python3
"""Groudon Native Vector Icon Compiler (GVEC v1 / GVP1 Pack Builder) & Integer Reference Rasterizer.

Compiles the full upstream WhiteSur-icon-theme and McMojave-circle SVG sets into:
  1. Deduplicated canonical u32 Icon IDs (apps consume u32 IDs, never paths or duplicated files!)
  2. Unified content-addressed GVEC v1 integer vector bytecode (0..4096 i16 space, zero XML/FPU on-OS)
  3. Compact GVP1 packs:
     - Core boot pack (`assets/icons/core_icons.gvp`): 32 canonical desktop/system Icon IDs for both themes
     - Full sharded catalog (`build/icons/00.gvp .. NN.gvp`): ALL ~6,786 canonical IDs (~8,290 unique vectors)

Zero external dependencies (Python 3 standard library only). MIT-licensed compiler & format;
compiled WhiteSur / McMojave packs remain separate GPL-3.0 artwork data packs.
"""

import argparse
import base64
import hashlib
import math
import os
import re
import struct
import sys
import time
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gvec as gvec2
import svg_to_gvec

# ---- GVEC v1 Opcodes ----
OP_SOLID_PATH      = 1   # rule:u8, eff_op:u8, blur_u8:u8, r,g,b,a:u8[4], contours...
OP_LIN_GRAD_PATH   = 2   # rule:u8, eff_op:u8, n_stops:u8, x0,y0,x1,y1:i16[4], stops..., contours...
OP_RAD_GRAD_PATH   = 3   # rule:u8, eff_op:u8, n_stops:u8, cx,cy,rx,ry:i16[4], stops..., contours...
OP_PNG_BLOB        = 4   # eff_op:u8, blob_id:u16, x0,y0,x1,y1:i16[4]
OP_PUSH_CLIP_PATH  = 5   # rule:u8, pad:u8, contours...
OP_POP_CLIP        = 6   # pad:u8, pad:u8, pad:u8
OP_SHADOW_SQUIRCLE = 7   # eff_op:u8, pad:u8, pad:u8
OP_SHADOW_CIRCLE   = 8   # eff_op:u8, pad:u8, pad:u8

GVP_MAGIC = b"GVP1"
GVEC_MAGIC = b"GVEC"

# Repeated WhiteSur 251x251 squircle drop-shadow PNG (duplicated 1,357x upstream!)
WHITESUR_SQUIRCLE_SHADOW_HASHES = {"cdb77bedf33e"}

# Canonical System Icon IDs (1..32): stable u32 IDs consumed by Groudon desktop & isolated GUI apps!
# Each tuple: (icon_id, canonical_name, candidate_keys_in_priority_order)
CANONICAL_ICONS = [
    (1,  "terminal",      ["apps/terminal", "apps/utilities-terminal", "apps/org.gnome.Terminal"]),
    (2,  "files",         ["apps/file-manager", "apps/system-file-manager", "apps/org.gnome.Nautilus"]),
    (3,  "info",          ["apps/utilities-system-monitor", "apps/hwinfo", "apps/userinfo", "apps/preferences-desktop-display"]),
    (4,  "clock",         ["apps/preferences-system-time", "apps/clock", "apps/gnome-clocks", "apps/org.gnome.clocks"]),
    (5,  "notes",         ["apps/text-editor", "apps/accessories-text-editor", "apps/notes", "apps/gnome-notes"]),
    (6,  "settings",      ["apps/preferences-system", "apps/systemsettings", "apps/gnome-control-center"]),
    (7,  "folder",        ["places/default-folder", "places/folder", "places/folder-blue"]),
    (8,  "trash",         ["places/user-trash", "places/trash-empty"]),
    (9,  "trash-full",    ["places/user-trash-full"]),
    (10, "app",           ["mimes/application-x-executable", "apps/application-default-icon", "apps/applications-other"]),
    (11, "text-file",     ["mimes/text-x-generic", "mimes/text-plain", "mimes/text-x-readme"]),
    (12, "script",        ["mimes/text-x-script", "mimes/application-x-shellscript", "mimes/text-x-python"]),
    (13, "home",          ["places/default-user-home", "places/user-home"]),
    (14, "documents",     ["places/default-folder-documents", "places/folder-documents"]),
    (15, "downloads",     ["places/default-folder-download", "places/folder-download"]),
    (16, "network",       ["apps/preferences-system-network", "places/network-workgroup"]),
    (17, "search",        ["apps/preferences-system-search", "actions/system-search"]),
    (18, "calculator",    ["apps/calc", "apps/accessories-calculator", "apps/calculator", "apps/gnome-calculator"]),
    (19, "calendar",      ["apps/calendar", "apps/office-calendar", "apps/gnome-calendar"]),
    (20, "browser",       ["apps/firefox", "apps/safari", "apps/web-browser", "apps/chromium"]),
    (21, "music",         ["apps/gnome-music", "apps/rhythmbox", "apps/music", "apps/spotify"]),
    (22, "photos",        ["apps/photos", "apps/eog", "apps/gthumb", "apps/shotwell"]),
    (23, "mail",          ["apps/thunderbird", "apps/geary", "apps/mail-client", "apps/internet-mail"]),
    (24, "store",         ["apps/system-software-install", "apps/software-store", "apps/gnome-software"]),
    (25, "icons",         ["preferences/preferences-desktop-icons", "apps/applications-graphics", "apps/preferences-desktop-wallpaper"]),
    (26, "code",          ["apps/vscode", "apps/code", "apps/sublime-text"]),
    (27, "camera",        ["apps/camera", "apps/cheese", "devices/camera-photo"]),
    (28, "weather",       ["apps/weather", "apps/org.gnome.Weather"]),
    (29, "maps",          ["apps/maps", "apps/gnome-maps"]),
    (30, "archive",       ["mimes/application-x-archive", "apps/file-roller"]),
    (31, "disk",          ["apps/gnome-disks", "devices/drive-harddisk"]),
    (32, "power",         ["apps/system-shutdown", "actions/system-shutdown"]),
]

NAMED_COLORS = {
    "black": (0, 0, 0), "white": (255, 255, 255), "red": (255, 0, 0), "green": (0, 128, 0),
    "blue": (0, 0, 255), "yellow": (255, 255, 0), "cyan": (0, 255, 255), "magenta": (255, 0, 255),
    "gray": (128, 128, 128), "grey": (128, 128, 128), "silver": (192, 192, 192),
    "orange": (255, 165, 0), "purple": (128, 0, 128), "navy": (0, 0, 128), "teal": (0, 128, 128),
    "lime": (0, 255, 0), "maroon": (128, 0, 0), "olive": (128, 128, 0), "aqua": (0, 255, 255),
    "fuchsia": (255, 0, 255),
}

PRIO_DIRS = ["scalable", "32", "24", "22", "16", "symbolic", "symbolic-budgie"]
PATH_TOK_RE = re.compile(r'[MmLlHhVvCcSsQqTtAaZz]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?')


def parse_color_rgb(s):
    if not s:
        return None
    s = s.strip().lower()
    if s in ("none", "transparent"):
        return None
    if s == "currentcolor":
        return (54, 58, 66)
    if s in NAMED_COLORS:
        return NAMED_COLORS[s]
    if s.startswith("#"):
        h = s[1:]
        if len(h) == 3:
            try:
                return (int(h[0] * 2, 16), int(h[1] * 2, 16), int(h[2] * 2, 16))
            except ValueError:
                return None
        if len(h) >= 6:
            try:
                return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))
            except ValueError:
                return None
    m = re.match(r'rgba?\(\s*([0-9.]+%?)\s*,\s*([0-9.]+%?)\s*,\s*([0-9.]+%?)', s)
    if m:
        vals = []
        for g in m.groups():
            vals.append(int(round(float(g[:-1]) * 2.55)) if g.endswith("%") else int(round(float(g))))
        return tuple(max(0, min(255, v)) for v in vals)
    return None


def parse_num(s, default=0.0):
    if s is None:
        return default
    m = re.match(r'\s*([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)', str(s))
    return float(m.group(1)) if m else default


def parse_style(s):
    d = {}
    if not s:
        return d
    for part in s.split(";"):
        if ":" in part:
            k, v = part.split(":", 1)
            d[k.strip().lower()] = v.strip()
    return d


def mat_mul(m1, m2):
    a1, b1, c1, d1, e1, f1 = m1
    a2, b2, c2, d2, e2, f2 = m2
    return [a1 * a2 + c1 * b2, b1 * a2 + d1 * b2, a1 * c2 + c1 * d2, b1 * c2 + d1 * d2, a1 * e2 + c1 * f2 + e1, b1 * e2 + d1 * f2 + f1]


def mat_apply(m, x, y):
    return (m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5])


def parse_transform(s):
    m = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
    if not s:
        return m
    for cmd, args in re.findall(r'([a-zA-Z]+)\s*\(([^)]*)\)', s):
        nums = [float(x) for x in re.findall(r'[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?', args)]
        if cmd == "matrix" and len(nums) >= 6:
            m = mat_mul(m, nums[:6])
        elif cmd == "translate" and len(nums) >= 1:
            m = mat_mul(m, [1.0, 0.0, 0.0, 1.0, nums[0], nums[1] if len(nums) > 1 else 0.0])
        elif cmd == "scale" and len(nums) >= 1:
            sx = nums[0]
            sy = nums[1] if len(nums) > 1 else sx
            m = mat_mul(m, [sx, 0.0, 0.0, sy, 0.0, 0.0])
        elif cmd == "rotate" and len(nums) >= 1:
            ang = math.radians(nums[0])
            ca, sa = math.cos(ang), math.sin(ang)
            if len(nums) >= 3:
                cx, cy = nums[1], nums[2]
                m = mat_mul(m, [1.0, 0.0, 0.0, 1.0, cx, cy])
                m = mat_mul(m, [ca, sa, -sa, ca, 0.0, 0.0])
                m = mat_mul(m, [1.0, 0.0, 0.0, 1.0, -cx, -cy])
            else:
                m = mat_mul(m, [ca, sa, -sa, ca, 0.0, 0.0])
        elif cmd == "skewX" and len(nums) >= 1:
            m = mat_mul(m, [1.0, 0.0, math.tan(math.radians(nums[0])), 1.0, 0.0, 0.0])
        elif cmd == "skewY" and len(nums) >= 1:
            m = mat_mul(m, [1.0, math.tan(math.radians(nums[0])), 0.0, 1.0, 0.0, 0.0])
    return m


def arc_pts(x1, y1, rx, ry, phi_deg, fa, fs, x2, y2):
    if rx == 0 or ry == 0 or (abs(x1 - x2) < 1e-9 and abs(y1 - y2) < 1e-9):
        return [(x2, y2)]
    rx, ry = abs(rx), abs(ry)
    phi = math.radians(phi_deg)
    cp, sp = math.cos(phi), math.sin(phi)
    dx2, dy2 = (x1 - x2) * 0.5, (y1 - y2) * 0.5
    x1p = cp * dx2 + sp * dy2
    y1p = -sp * dx2 + cp * dy2
    lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lam > 1.0:
        s = math.sqrt(lam)
        rx *= s
        ry *= s
    num = max(0.0, rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p)
    den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
    coef = math.sqrt(num / den) if den > 1e-12 else 0.0
    if fa == fs:
        coef = -coef
    cxp = coef * (rx * y1p / ry)
    cyp = coef * (-ry * x1p / rx)
    cx = cp * cxp - sp * cyp + (x1 + x2) * 0.5
    cy = sp * cxp + cp * cyp + (y1 + y2) * 0.5

    def ang(ux, uy, vx, vy):
        dot = ux * vx + uy * vy
        ln = math.hypot(ux, uy) * math.hypot(vx, vy)
        a = math.acos(max(-1.0, min(1.0, dot / max(1e-12, ln))))
        return -a if (ux * vy - uy * vx) < 0 else a

    ux, uy = (x1p - cxp) / rx, (y1p - cyp) / ry
    vx, vy = (-x1p - cxp) / rx, (-y1p - cyp) / ry
    t1 = ang(1.0, 0.0, ux, uy)
    dt = ang(ux, uy, vx, vy)
    if fs == 0 and dt > 0:
        dt -= 2.0 * math.pi
    if fs == 1 and dt < 0:
        dt += 2.0 * math.pi
    n = max(4, min(28, int(math.ceil(abs(dt) / (math.pi / 10.0)))))
    pts = []
    for i in range(1, n + 1):
        t = t1 + dt * (i / n)
        pts.append((cx + cp * rx * math.cos(t) - sp * ry * math.sin(t),
                    cy + sp * rx * math.cos(t) + cp * ry * math.sin(t)))
    return pts


def flatten_cubic(x0, y0, x1, y1, x2, y2, x3, y3, tol_sq, out, depth=0):
    if depth >= 5:
        out.append((x3, y3))
        return
    dx, dy = x3 - x0, y3 - y0
    d2 = abs((x1 - x3) * dy - (y1 - y3) * dx)
    d3 = abs((x2 - x3) * dy - (y2 - y3) * dx)
    if (d2 + d3) ** 2 <= tol_sq * (dx * dx + dy * dy + 1e-9):
        out.append((x3, y3))
        return
    x01, y01 = (x0 + x1) * 0.5, (y0 + y1) * 0.5
    x12, y12 = (x1 + x2) * 0.5, (y1 + y2) * 0.5
    x23, y23 = (x2 + x3) * 0.5, (y2 + y3) * 0.5
    x012, y012 = (x01 + x12) * 0.5, (y01 + y12) * 0.5
    x123, y123 = (x12 + x23) * 0.5, (y12 + y23) * 0.5
    xm, ym = (x012 + x123) * 0.5, (y012 + y123) * 0.5
    flatten_cubic(x0, y0, x01, y01, x012, y012, xm, ym, tol_sq, out, depth + 1)
    flatten_cubic(xm, ym, x123, y123, x23, y23, x3, y3, tol_sq, out, depth + 1)


def flatten_quad(x0, y0, x1, y1, x2, y2, tol_sq, out, depth=0):
    if depth >= 5:
        out.append((x2, y2))
        return
    mx, my = (x0 + x2) * 0.5, (y0 + y2) * 0.5
    if (x1 - mx) ** 2 + (y1 - my) ** 2 <= tol_sq:
        out.append((x2, y2))
        return
    x01, y01 = (x0 + x1) * 0.5, (y0 + y1) * 0.5
    x12, y12 = (x1 + x2) * 0.5, (y1 + y2) * 0.5
    xm, ym = (x01 + x12) * 0.5, (y01 + y12) * 0.5
    flatten_quad(x0, y0, x01, y01, xm, ym, tol_sq, out, depth + 1)
    flatten_quad(xm, ym, x12, y12, x2, y2, tol_sq, out, depth + 1)


def parse_svg_path(d, m, tol_norm=7.0):
    toks = PATH_TOK_RE.findall(d)
    contours = []
    cur = []
    x = y = sx = sy = 0.0
    lx2 = ly2 = 0.0
    prev_cmd = ""
    i = 0
    n = len(toks)
    cmd = ""
    tol_sq = tol_norm * tol_norm

    def nf():
        nonlocal i
        if i >= n:
            return 0.0
        v = float(toks[i])
        i += 1
        return v

    def nflag():
        nonlocal i
        if i >= n:
            return 0
        t = toks[i]
        if len(t) > 1 and t[0] in "01":
            toks[i] = t[1:]
            return int(t[0])
        i += 1
        return int(float(t))

    while i < n:
        if toks[i].isalpha():
            cmd = toks[i]
            i += 1
        if not cmd:
            break
        try:
            if cmd in ("M", "m"):
                if len(cur) >= 2:
                    contours.append((cur, False))
                nx, ny = nf(), nf()
                if cmd == "m":
                    nx += x
                    ny += y
                x, y = sx, sy = nx, ny
                cur = [mat_apply(m, x, y)]
                prev_cmd = cmd
                cmd = "L" if cmd == "M" else "l"
            elif cmd in ("L", "l"):
                nx, ny = nf(), nf()
                if cmd == "l":
                    nx += x
                    ny += y
                x, y = nx, ny
                cur.append(mat_apply(m, x, y))
                prev_cmd = cmd
            elif cmd in ("H", "h"):
                nx = nf()
                if cmd == "h":
                    nx += x
                x = nx
                cur.append(mat_apply(m, x, y))
                prev_cmd = cmd
            elif cmd in ("V", "v"):
                ny = nf()
                if cmd == "v":
                    ny += y
                y = ny
                cur.append(mat_apply(m, x, y))
                prev_cmd = cmd
            elif cmd in ("C", "c"):
                x1, y1, x2, y2, x3, y3 = nf(), nf(), nf(), nf(), nf(), nf()
                if cmd == "c":
                    x1 += x; y1 += y; x2 += x; y2 += y; x3 += x; y3 += y
                p0 = mat_apply(m, x, y); p1 = mat_apply(m, x1, y1)
                p2 = mat_apply(m, x2, y2); p3 = mat_apply(m, x3, y3)
                flatten_cubic(p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], p3[0], p3[1], tol_sq, cur)
                lx2, ly2 = x2, y2
                x, y = x3, y3
                prev_cmd = cmd
            elif cmd in ("S", "s"):
                x2, y2, x3, y3 = nf(), nf(), nf(), nf()
                if cmd == "s":
                    x2 += x; y2 += y; x3 += x; y3 += y
                if prev_cmd in ("C", "c", "S", "s"):
                    x1, y1 = 2.0 * x - lx2, 2.0 * y - ly2
                else:
                    x1, y1 = x, y
                p0 = mat_apply(m, x, y); p1 = mat_apply(m, x1, y1)
                p2 = mat_apply(m, x2, y2); p3 = mat_apply(m, x3, y3)
                flatten_cubic(p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], p3[0], p3[1], tol_sq, cur)
                lx2, ly2 = x2, y2
                x, y = x3, y3
                prev_cmd = cmd
            elif cmd in ("Q", "q"):
                x1, y1, x2, y2 = nf(), nf(), nf(), nf()
                if cmd == "q":
                    x1 += x; y1 += y; x2 += x; y2 += y
                p0 = mat_apply(m, x, y); p1 = mat_apply(m, x1, y1); p2 = mat_apply(m, x2, y2)
                flatten_quad(p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], tol_sq, cur)
                lx2, ly2 = x1, y1
                x, y = x2, y2
                prev_cmd = cmd
            elif cmd in ("T", "t"):
                x2, y2 = nf(), nf()
                if cmd == "t":
                    x2 += x; y2 += y
                if prev_cmd in ("Q", "q", "T", "t"):
                    x1, y1 = 2.0 * x - lx2, 2.0 * y - ly2
                else:
                    x1, y1 = x, y
                p0 = mat_apply(m, x, y); p1 = mat_apply(m, x1, y1); p2 = mat_apply(m, x2, y2)
                flatten_quad(p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], tol_sq, cur)
                lx2, ly2 = x1, y1
                x, y = x2, y2
                prev_cmd = cmd
            elif cmd in ("A", "a"):
                rx, ry, phi, fa, fs, nx, ny = nf(), nf(), nf(), nflag(), nflag(), nf(), nf()
                if cmd == "a":
                    nx += x; ny += y
                for px, py in arc_pts(x, y, rx, ry, phi, fa, fs, nx, ny):
                    cur.append(mat_apply(m, px, py))
                x, y = nx, ny
                prev_cmd = cmd
            elif cmd in ("Z", "z"):
                if len(cur) >= 2:
                    contours.append((cur, True))
                cur = []
                x, y = sx, sy
                prev_cmd = cmd
                cmd = ""
            else:
                break
        except Exception:
            break
    if len(cur) >= 2:
        contours.append((cur, False))
    return contours


def stroke_polylines_to_contours(polylines, half_w):
    """Expand stroked open/closed polylines into filled polygon contours (clean miter/bevel + round cap!)."""
    out = []
    if half_w < 1.0:
        half_w = 1.0
    for pts, closed in polylines:
        if len(pts) < 2:
            continue
        segs = len(pts) if closed else len(pts) - 1
        for k in range(segs):
            x0, y0 = pts[k]
            x1, y1 = pts[(k + 1) % len(pts)]
            dx, dy = x1 - x0, y1 - y0
            ln = math.hypot(dx, dy)
            if ln < 1e-4:
                continue
            nx, ny = -dy / ln * half_w, dx / ln * half_w
            # Segment quad
            out.append([(x0 + nx, y0 + ny), (x1 + nx, y1 + ny), (x1 - nx, y1 - ny), (x0 - nx, y0 - ny)])
            # Octagonal round join/cap at endpoint
            if k == 0 or True:
                cap = []
                for j in range(8):
                    a = j * math.pi * 0.25
                    cap.append((x1 + half_w * math.cos(a), y1 + half_w * math.sin(a)))
                out.append(cap)
        if not closed:
            x0, y0 = pts[0]
            cap = []
            for j in range(8):
                a = j * math.pi * 0.25
                cap.append((x0 + half_w * math.cos(a), y0 + half_w * math.sin(a)))
            out.append(cap)
    return out


def rect_contours(x, y, w, h, rx, ry, m):
    if w <= 0 or h <= 0:
        return []
    rx = min(rx, w * 0.5)
    ry = min(ry, h * 0.5)
    if rx <= 1e-6 and ry <= 1e-6:
        pts = [(x, y), (x + w, y), (x + w, y + h), (x, y + h)]
    else:
        if ry <= 1e-6:
            ry = rx
        if rx <= 1e-6:
            rx = ry
        pts = [(x + rx, y), (x + w - rx, y)]
        pts.extend(arc_pts(x + w - rx, y, rx, ry, 0, 0, 1, x + w, y + ry))
        pts.append((x + w, y + h - ry))
        pts.extend(arc_pts(x + w, y + h - ry, rx, ry, 0, 0, 1, x + w - rx, y + h))
        pts.append((x + rx, y + h))
        pts.extend(arc_pts(x + rx, y + h, rx, ry, 0, 0, 1, x, y + h - ry))
        pts.append((x, y + ry))
        pts.extend(arc_pts(x, y + ry, rx, ry, 0, 0, 1, x + rx, y))
    return [([mat_apply(m, px, py) for px, py in pts], True)]


def ellipse_contours(cx, cy, rx, ry, m, n=32):
    if rx <= 0 or ry <= 0:
        return []
    pts = []
    for i in range(n):
        t = 2.0 * math.pi * i / n
        pts.append(mat_apply(m, cx + rx * math.cos(t), cy + ry * math.sin(t)))
    return [(pts, True)]


def clamp_i16(v):
    return max(-32768, min(32767, int(round(v))))


def pack_contours(ctrs):
    valid = []
    for pts in ctrs:
        q = []
        for x, y in pts:
            ix, iy = clamp_i16(x), clamp_i16(y)
            if not q or q[-1] != (ix, iy):
                q.append((ix, iy))
        if len(q) >= 2 and q[0] == q[-1]:
            q.pop()
        if len(q) >= 3:
            valid.append(q)
    if not valid or len(valid) > 255:
        if len(valid) > 255:
            valid = valid[:255]
        else:
            return None
    out = bytearray(struct.pack("<H", len(valid)))
    for q in valid:
        if len(q) > 2048:
            q = q[:2048]
        out.extend(struct.pack("<H", len(q)))
        for ix, iy in q:
            out.extend(struct.pack("<hh", ix, iy))
    return bytes(out)


def compile_svg_to_gvec(svg_path, png_pool):
    raw = open(svg_path, "rb").read()
    try:
        root = ET.fromstring(raw)
    except Exception:
        return None
    vb = root.get("viewBox")
    if vb:
        nums = [float(x) for x in re.findall(r'[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?', vb)]
        if len(nums) == 4 and nums[2] > 0 and nums[3] > 0:
            vx, vy, vw, vh = nums
        else:
            vx, vy, vw, vh = 0.0, 0.0, 64.0, 64.0
    else:
        vw = parse_num(root.get("width"), 64.0) or 64.0
        vh = parse_num(root.get("height"), 64.0) or 64.0
        vx, vy = 0.0, 0.0
    sc = 4096.0 / max(vw, vh)
    ox = (4096.0 - vw * sc) * 0.5 - vx * sc
    oy = (4096.0 - vh * sc) * 0.5 - vy * sc
    base_m = [sc, 0.0, 0.0, sc, ox, oy]

    css_classes = {}
    raw_grads = {}
    blurs = {}
    defs_by_id = {}
    for el in root.iter():
        eid = el.get("id")
        if eid:
            defs_by_id[eid] = el
        tag = el.tag.split("}")[-1]
        if tag == "style" and el.text:
            for cls, body in re.findall(r'\.([A-Za-z0-9_-]+)\s*\{([^}]*)\}', el.text):
                css_classes[cls] = parse_style(body)
        elif tag in ("linearGradient", "radialGradient") and eid:
            stops = []
            for ch in el:
                if ch.tag.split("}")[-1] == "stop":
                    st = parse_style(ch.get("style", ""))
                    col = parse_color_rgb(ch.get("stop-color") or st.get("stop-color") or "#000")
                    op = parse_num(ch.get("stop-opacity") or st.get("stop-opacity"), 1.0)
                    off_s = ch.get("offset", "0").strip()
                    off = float(off_s[:-1]) / 100.0 if off_s.endswith("%") else parse_num(off_s, 0.0)
                    if col:
                        stops.append((max(0.0, min(1.0, off)), col[0], col[1], col[2], int(round(max(0.0, min(1.0, op)) * 255))))
            href = el.get("{http://www.w3.org/1999/xlink}href") or el.get("href") or ""
            raw_grads[eid] = {"kind": tag, "el": el, "stops": stops, "href": href[1:] if href.startswith("#") else None}
        elif tag == "filter" and eid:
            for ch in el:
                if ch.tag.split("}")[-1] == "feGaussianBlur":
                    blurs[eid] = parse_num(ch.get("stdDeviation"), 0.0)

    def resolve_grad(gid, depth=0):
        if gid not in raw_grads or depth > 8:
            return None
        g = raw_grads[gid]
        el = g["el"]
        stops = g["stops"]
        if not stops and g["href"]:
            pg = resolve_grad(g["href"], depth + 1)
            if pg:
                stops = pg["stops"]
        if not stops:
            return None
        return {
            "kind": g["kind"], "stops": stops,
            "units": el.get("gradientUnits", "objectBoundingBox"),
            "gmat": parse_transform(el.get("gradientTransform", "")),
            "x1": el.get("x1"), "y1": el.get("y1"), "x2": el.get("x2"), "y2": el.get("y2"),
            "cx": el.get("cx"), "cy": el.get("cy"), "r": el.get("r"),
        }

    ops = []

    def emit_paint(ctrs_pts, paint_str, eff_op, rule, blur_u8, m):
        if not paint_str or paint_str == "none" or eff_op <= 0:
            return
        cbytes = pack_contours(ctrs_pts)
        if not cbytes:
            return
        if paint_str.startswith("url(#"):
            gid = paint_str[5:].split(")", 1)[0]
            gr = resolve_grad(gid)
            if gr is None:
                return
            xs = [p[0] for c in ctrs_pts for p in c]
            ys = [p[1] for c in ctrs_pts for p in c]
            bx0, by0, bx1, by1 = min(xs), min(ys), max(xs), max(ys)
            bw, bh = max(1.0, bx1 - bx0), max(1.0, by1 - by0)
            stops = gr["stops"][:8]
            st_bytes = bytearray()
            for off, sr, sg, sb, sa in stops:
                st_bytes.extend(struct.pack("<HBBBB", int(round(off * 65535)), sr, sg, sb, sa))

            def pb(s, d):
                if s is None:
                    return d
                s = s.strip()
                return float(s[:-1]) / 100.0 if s.endswith("%") else parse_num(s, d)

            if gr["kind"] == "linearGradient":
                if gr["units"] == "userSpaceOnUse":
                    gm = mat_mul(m, gr["gmat"])
                    gx1, gy1 = mat_apply(gm, parse_num(gr["x1"], 0.0), parse_num(gr["y1"], 0.0))
                    gx2, gy2 = mat_apply(gm, parse_num(gr["x2"], vw), parse_num(gr["y2"], 0.0))
                else:
                    gx1 = bx0 + pb(gr["x1"], 0.0) * bw
                    gy1 = by0 + pb(gr["y1"], 0.0) * bh
                    gx2 = bx0 + pb(gr["x2"], 1.0) * bw
                    gy2 = by0 + pb(gr["y2"], 0.0) * bh
                hdr = struct.pack("<BBBBhhhh", OP_LIN_GRAD_PATH, rule, eff_op, len(stops),
                                  clamp_i16(gx1), clamp_i16(gy1), clamp_i16(gx2), clamp_i16(gy2))
                ops.append(hdr + bytes(st_bytes) + cbytes)
            else:
                if gr["units"] == "userSpaceOnUse":
                    gm = mat_mul(m, gr["gmat"])
                    cx, cy = mat_apply(gm, parse_num(gr["cx"], vw * 0.5), parse_num(gr["cy"], vh * 0.5))
                    r = parse_num(gr["r"], vw * 0.5)
                    rx = r * math.hypot(gm[0], gm[1])
                    ry = r * math.hypot(gm[2], gm[3])
                else:
                    cx = bx0 + pb(gr["cx"], 0.5) * bw
                    cy = by0 + pb(gr["cy"], 0.5) * bh
                    r = pb(gr["r"], 0.5)
                    rx = r * bw
                    ry = r * bh
                hdr = struct.pack("<BBBBhhhh", OP_RAD_GRAD_PATH, rule, eff_op, len(stops),
                                  clamp_i16(cx), clamp_i16(cy), clamp_i16(max(1.0, rx)), clamp_i16(max(1.0, ry)))
                ops.append(hdr + bytes(st_bytes) + cbytes)
        else:
            rgb = parse_color_rgb(paint_str)
            if rgb is None:
                return
            hdr = struct.pack("<BBBBBBBB", OP_SOLID_PATH, rule, eff_op, blur_u8, rgb[0], rgb[1], rgb[2], 255)
            ops.append(hdr + cbytes)

    def elem_polylines(el, m):
        tag = el.tag.split("}")[-1]
        if tag == "path":
            d = el.get("d", "")
            return parse_svg_path(d, m) if d else []
        elif tag == "rect":
            return rect_contours(parse_num(el.get("x")), parse_num(el.get("y")),
                                 parse_num(el.get("width")), parse_num(el.get("height")),
                                 parse_num(el.get("rx"), 0.0), parse_num(el.get("ry"), 0.0), m)
        elif tag == "circle":
            r = parse_num(el.get("r"))
            return ellipse_contours(parse_num(el.get("cx")), parse_num(el.get("cy")), r, r, m)
        elif tag == "ellipse":
            return ellipse_contours(parse_num(el.get("cx")), parse_num(el.get("cy")),
                                    parse_num(el.get("rx")), parse_num(el.get("ry")), m)
        elif tag in ("polygon", "polyline"):
            nums = [float(x) for x in re.findall(r'[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?', el.get("points", ""))]
            if len(nums) >= 4:
                pts = [mat_apply(m, nums[j], nums[j + 1]) for j in range(0, len(nums) - 1, 2)]
                return [(pts, tag == "polygon")]
        elif tag == "line":
            p0 = mat_apply(m, parse_num(el.get("x1")), parse_num(el.get("y1")))
            p1 = mat_apply(m, parse_num(el.get("x2")), parse_num(el.get("y2")))
            return [([p0, p1], False)]
        return []

    def walk(node, cur_m, inh_fill, inh_stroke, inh_sw, inh_op, inh_rule, depth=0):
        if depth > 16 or len(ops) >= 240:
            return
        tag = node.tag.split("}")[-1]
        if tag in ("defs", "clipPath", "mask", "filter", "linearGradient", "radialGradient", "metadata", "title", "desc", "style"):
            return
        st = parse_style(node.get("style", ""))
        for cls in (node.get("class") or "").split():
            if cls in css_classes:
                for k, v in css_classes[cls].items():
                    st.setdefault(k, v)
        if st.get("display") == "none" or st.get("visibility") == "hidden":
            return
        m = mat_mul(cur_m, parse_transform(node.get("transform", "")))
        op = inh_op * parse_num(node.get("opacity") or st.get("opacity"), 1.0)
        if op <= 0.005:
            return
        fill = node.get("fill") or st.get("fill") or inh_fill
        stroke = node.get("stroke") or st.get("stroke") or inh_stroke
        sw = parse_num(node.get("stroke-width") or st.get("stroke-width"), inh_sw)
        fill_op = parse_num(node.get("fill-opacity") or st.get("fill-opacity"), 1.0)
        stroke_op = parse_num(node.get("stroke-opacity") or st.get("stroke-opacity"), 1.0)
        rule = 1 if (node.get("fill-rule") or st.get("fill-rule") or inh_rule) == "evenodd" else 0
        flt = node.get("filter") or st.get("filter") or ""
        blur_std = blurs.get(flt[5:].split(")", 1)[0], 0.0) if flt.startswith("url(#") else 0.0

        # Optional clip-path support
        pushed_clip = False
        cp = node.get("clip-path") or st.get("clip-path") or ""
        if cp.startswith("url(#"):
            cid = cp[5:].split(")", 1)[0]
            cel = defs_by_id.get(cid)
            if cel is not None:
                c_pts = []
                for ch in cel:
                    cm = mat_mul(m, parse_transform(ch.get("transform", "")))
                    for pts, _ in elem_polylines(ch, cm):
                        if len(pts) >= 3:
                            c_pts.append(pts)
                cb = pack_contours(c_pts)
                if cb:
                    ops.append(struct.pack("<BB", OP_PUSH_CLIP_PATH, 0) + cb)
                    pushed_clip = True

        if tag in ("svg", "g", "a"):
            for ch in node:
                walk(ch, m, fill, stroke, sw, op, "evenodd" if rule else "nonzero", depth + 1)
        elif tag == "use":
            href = node.get("{http://www.w3.org/1999/xlink}href") or node.get("href") or ""
            if href.startswith("#") and href[1:] in defs_by_id:
                ux, uy = parse_num(node.get("x"), 0.0), parse_num(node.get("y"), 0.0)
                um = mat_mul(m, [1.0, 0.0, 0.0, 1.0, ux, uy])
                walk(defs_by_id[href[1:]], um, fill, stroke, sw, op, "evenodd" if rule else "nonzero", depth + 1)
        elif tag == "image":
            href = node.get("{http://www.w3.org/1999/xlink}href") or node.get("href") or ""
            if "data:image/png;base64," in href:
                b64 = re.sub(r'\s+', '', href.split("data:image/png;base64,", 1)[1])
                h = hashlib.sha256(b64.encode()).hexdigest()[:12]
                if h in WHITESUR_SQUIRCLE_SHADOW_HASHES:
                    ops.append(struct.pack("<BBBB", OP_SHADOW_SQUIRCLE, int(round(op * 255)), 0, 0))
                else:
                    if h not in png_pool:
                        png_pool[h] = (len(png_pool), base64.b64decode(b64))
                    bid = png_pool[h][0]
                    ix = parse_num(node.get("x"), 0.0)
                    iy = parse_num(node.get("y"), 0.0)
                    iw = parse_num(node.get("width"), vw)
                    ih = parse_num(node.get("height"), vh)
                    p0 = mat_apply(m, ix, iy)
                    p1 = mat_apply(m, ix + iw, iy + ih)
                    ops.append(struct.pack("<BBHhhhh", OP_PNG_BLOB, int(round(op * 255)), bid,
                                           clamp_i16(p0[0]), clamp_i16(p0[1]), clamp_i16(p1[0]), clamp_i16(p1[1])))
        else:
            pls = elem_polylines(node, m)
            if pls:
                m_scale = math.hypot(m[0], m[1])
                blur_u8 = min(255, int(round((blur_std * m_scale) / 16.0))) if blur_std > 0.01 else 0
                fill_ctrs = [pts for pts, _ in pls if len(pts) >= 3]
                if fill_ctrs and fill != "none":
                    eff_op = max(0, min(255, int(round(op * fill_op * 255))))
                    emit_paint(fill_ctrs, fill, eff_op, rule, blur_u8, m)
                if stroke and stroke != "none" and sw > 0.001:
                    eff_sop = max(0, min(255, int(round(op * stroke_op * 255))))
                    st_ctrs = stroke_polylines_to_contours(pls, max(12.0, sw * m_scale * 0.5))
                    if st_ctrs:
                        emit_paint(st_ctrs, stroke, eff_sop, 0, blur_u8, m)

        if pushed_clip:
            ops.append(struct.pack("<BBBB", OP_POP_CLIP, 0, 0, 0))

    walk(root, base_m, "#000000", "none", 1.0, 1.0, "nonzero")
    body = b"".join(ops)
    return struct.pack("<4sHH", GVEC_MAGIC, 0, len(ops)) + body


def collect_theme_svgs(root):
    best = {}
    for cat in sorted(os.listdir(root)):
        cdir = os.path.join(root, cat)
        if not os.path.isdir(cdir):
            continue
        for sub in sorted(os.listdir(cdir)):
            sdir = os.path.join(cdir, sub)
            if not os.path.isdir(sdir):
                continue
            pidx = PRIO_DIRS.index(sub) if sub in PRIO_DIRS else 99
            for fn in sorted(os.listdir(sdir)):
                if not fn.endswith(".svg"):
                    continue
                fp = os.path.join(sdir, fn)
                if os.path.islink(fp) or not os.path.isfile(fp):
                    continue
                stem = fn[:-4]
                if stem.endswith("-symbolic"):
                    stem = stem[:-9]
                key = f"{cat}/{stem}"
                if key not in best or pidx < best[key][0]:
                    best[key] = (pidx, fp)
    return {k: v[1] for k, v in best.items()}


def build_gvp_pack(ws_root, mj_root, out_path, core_only=False, shard_dir=None, shard_max=1900000, text_pack=False):
    """Build a unified GVP1 v2 pack mapping canonical u32 Icon IDs -> deduplicated WhiteSur + McMojave GVEC v2 glyphs!"""
    ws_svgs = collect_theme_svgs(ws_root)
    mj_svgs = collect_theme_svgs(mj_root)

    # 1. Assign Icon IDs: 0 = reserved/fallback, 1..32 = canonical system IDs, 33..N-1 = full catalog!
    id_names = ["fallback"]
    id_ws_path = [None]
    id_mj_path = [None]
    used_keys = set()

    for cid, cname, cands in CANONICAL_ICONS:
        assert cid == len(id_names)
        wfp = next((ws_svgs[k] for k in cands if k in ws_svgs), None)
        mfp = next((mj_svgs[k] for k in cands if k in mj_svgs), None)
        for k in cands:
            if k in ws_svgs or k in mj_svgs:
                used_keys.add(k)
        id_names.append(cname)
        id_ws_path.append(wfp)
        id_mj_path.append(mfp)

    if not core_only:
        all_keys = sorted((set(ws_svgs.keys()) | set(mj_svgs.keys())) - used_keys)
        # Put apps & places first so Icon Gallery opens immediately onto colorful macOS app icons!
        cat_order = {"apps": 0, "places": 1, "devices": 2, "mimes": 3, "preferences": 4, "categories": 5, "emotes": 6, "status": 7, "emblems": 8, "actions": 9, "animations": 10}
        all_keys.sort(key=lambda k: (cat_order.get(k.split("/", 1)[0], 99), k))
        for k in all_keys:
            id_names.append(k)
            id_ws_path.append(ws_svgs.get(k))
            id_mj_path.append(mj_svgs.get(k))

    # 2. Content-deduplicate SVGs across BOTH themes into ONE unified GVEC v2 glyph pool!
    glyph_by_hash = {}
    glyph_gvecs = []
    png_pool = {}
    num_ids = len(id_names)
    ws_map = [0xFFFF] * num_ids
    mj_map = [0xFFFF] * num_ids

    def intern_svg(fp):
        if fp is None:
            return 0xFFFF
        h = hashlib.sha256(open(fp, "rb").read()).hexdigest()
        if h not in glyph_by_hash:
            try:
                if text_pack:
                    doc = svg_to_gvec.import_svg_to_gvec_doc(fp)
                    gv = svg_to_gvec.serialize_gvec_text(doc).encode("utf-8")
                else:
                    doc = svg_to_gvec.import_svg_to_gvec_doc(fp, png_pool=png_pool, use_pack_blobs=True)
                    gv = gvec2.encode_gv2b(doc)
            except Exception:
                return 0xFFFF
            glyph_by_hash[h] = len(glyph_gvecs)
            glyph_gvecs.append(gv)
        return glyph_by_hash[h]

    for i in range(1, num_ids):
        ws_map[i] = intern_svg(id_ws_path[i])
        mj_map[i] = intern_svg(id_mj_path[i])
    # Fallback ID 0 -> app icon
    ws_map[0] = ws_map[10] if ws_map[10] != 0xFFFF else ws_map[1]
    mj_map[0] = mj_map[10] if mj_map[10] != 0xFFFF else mj_map[1]

    num_glyphs = len(glyph_gvecs)

    # 3. Pack glyphs into independently zlib-compressed 256 KiB chunks (u32 offsets, zero truncation!)
    CHUNK_MAX = 262144
    chunks_comp = []
    chunks_raw_len = []
    glyph_locs = []  # (chunk_id:u32, off_in_chunk:u32, len:u32)
    cur = bytearray()
    cur_cid = 0
    for gv in glyph_gvecs:
        if len(gv) > CHUNK_MAX:
            # Oversized glyph gets its own dedicated chunk
            if cur:
                chunks_raw_len.append(len(cur))
                chunks_comp.append(zlib.compress(bytes(cur), 9))
                cur = bytearray()
                cur_cid += 1
            chunks_raw_len.append(len(gv))
            chunks_comp.append(zlib.compress(gv, 9))
            glyph_locs.append((cur_cid, 0, len(gv)))
            cur_cid += 1
            continue
        if len(cur) + len(gv) > CHUNK_MAX and cur:
            chunks_raw_len.append(len(cur))
            chunks_comp.append(zlib.compress(bytes(cur), 9))
            cur = bytearray()
            cur_cid += 1
        off = len(cur)
        cur.extend(gv)
        glyph_locs.append((cur_cid, off, len(gv)))
    if cur:
        chunks_raw_len.append(len(cur))
        chunks_comp.append(zlib.compress(bytes(cur), 9))

    # 4. Pack deduplicated PNG blobs (already PNG-compressed!)
    blobs_sorted = sorted(png_pool.values(), key=lambda x: x[0])
    blob_data_list = [b for _, b in blobs_sorted]
    num_blobs = len(blob_data_list)
    num_chunks = len(chunks_comp)

    # 5. Pack NUL-terminated short names table (for Icon Gallery display!)
    names_raw = bytearray()
    name_offs = []
    for nm in id_names:
        short_nm = nm.split("/", 1)[-1][:31]
        name_offs.append(len(names_raw))
        names_raw.extend(short_nm.encode("ascii", errors="replace") + b"\x00")

    # GVP1 v2 Binary Layout (64 B header + tables + chunk/blob payloads):
    #   +0x00 magic 'GVP1', ver u16=2, flags u16=0
    #   +0x08 num_ids u32, num_glyphs u32, num_chunks u32, num_blobs u32
    #   +0x18 ws_map_off u32 (u16[num_ids])
    #   +0x1C mj_map_off u32 (u16[num_ids])
    #   +0x20 glyph_loc_off u32 ({chunk:u32, off:u32, len:u32}[num_glyphs])  <-- 12 B in v2!
    #   +0x24 chunk_dir_off u32 ({data_off:u32, comp_len:u32, raw_len:u32}[num_chunks])
    #   +0x28 blob_dir_off  u32 ({data_off:u32, byte_len:u32}[num_blobs])
    #   +0x2C name_off_tbl  u32 (u32[num_ids])
    #   +0x30 names_str_off u32
    #   +0x34 names_str_len u32
    #   +0x38 total_bytes   u32
    #   +0x3C reserved      u32
    def align4(n):
        return (n + 3) & ~3

    pos = 64
    ws_map_off = pos
    pos = align4(pos + num_ids * 2)
    mj_map_off = pos
    pos = align4(pos + num_ids * 2)
    glyph_loc_off = pos
    pos = align4(pos + num_glyphs * 12)
    chunk_dir_off = pos
    pos = align4(pos + num_chunks * 12)
    blob_dir_off = pos
    pos = align4(pos + num_blobs * 8)
    name_off_tbl = pos
    pos = align4(pos + num_ids * 4)
    names_str_off = pos
    names_str_len = len(names_raw)
    pos = align4(pos + names_str_len)

    chunk_dir = []
    payload = bytearray()
    for cdata, rlen in zip(chunks_comp, chunks_raw_len):
        chunk_dir.append((pos + len(payload), len(cdata), rlen))
        payload.extend(cdata)
        while len(payload) & 3:
            payload.append(0)

    blob_dir = []
    for bdata in blob_data_list:
        blob_dir.append((pos + len(payload), len(bdata)))
        payload.extend(bdata)
        while len(payload) & 3:
            payload.append(0)

    total_bytes = pos + len(payload)
    buf = bytearray(total_bytes)
    struct.pack_into(
        "<4sHHIIIIIIIIIIII",
        buf, 0,
        GVP_MAGIC, 2, 0,
        num_ids, num_glyphs, num_chunks, num_blobs,
        ws_map_off, mj_map_off, glyph_loc_off, chunk_dir_off, blob_dir_off,
        name_off_tbl, names_str_off, names_str_len,
    )
    struct.pack_into("<II", buf, 56, total_bytes, 0)

    for i, g in enumerate(ws_map):
        struct.pack_into("<H", buf, ws_map_off + i * 2, g)
    for i, g in enumerate(mj_map):
        struct.pack_into("<H", buf, mj_map_off + i * 2, g)
    for i, (cid, off, ln) in enumerate(glyph_locs):
        struct.pack_into("<III", buf, glyph_loc_off + i * 12, cid, off, ln)
    for i, (doff, clen, rlen) in enumerate(chunk_dir):
        struct.pack_into("<III", buf, chunk_dir_off + i * 12, doff, clen, rlen)
    for i, (doff, blen) in enumerate(blob_dir):
        struct.pack_into("<II", buf, blob_dir_off + i * 8, doff, blen)
    for i, noff in enumerate(name_offs):
        struct.pack_into("<I", buf, name_off_tbl + i * 4, noff)
    buf[names_str_off:names_str_off + names_str_len] = names_raw
    buf[pos:pos + len(payload)] = payload

    out_p = Path(out_path)
    out_p.parent.mkdir(parents=True, exist_ok=True)
    out_p.write_bytes(buf)
    kind_s = "GVEC2-text" if text_pack else "GV2B"
    print(f"[GVP1 v2/{kind_s}] wrote {out_path}: {num_ids} IDs, {num_glyphs} unique vectors, {num_chunks} chunks, {num_blobs} blobs, {len(buf)} B ({len(buf)/1024:.1f} KiB)")

    if shard_dir:
        sdir = Path(shard_dir)
        sdir.mkdir(parents=True, exist_ok=True)
        for old in sdir.glob("*.gvp"):
            old.unlink()
        n_shards = (len(buf) + shard_max - 1) // shard_max
        for s in range(n_shards):
            part = buf[s * shard_max:(s + 1) * shard_max]
            sp = sdir / f"{s:02d}.gvp"
            sp.write_bytes(part)
            print(f"  shard {sp}: {len(part)} B")
    return bytes(buf)


# ---- Exact Integer GVEC Reference Rasterizer (mirrors Groudon on-OS Hydro rasterizer!) ----
def isqrt32(n):
    if n <= 0:
        return 0
    return math.isqrt(n)


def rasterize_gvec_int(gvec_bytes, size_px):
    """100% integer GVEC v1 rasterizer -> premultiplied 0xAARRGGBB list[int] of size_px * size_px."""
    buf = [0] * (size_px * size_px)
    if len(gvec_bytes) < 8 or gvec_bytes[:4] != GVEC_MAGIC:
        return buf
    _, flags, op_cnt = struct.unpack_from("<4sHH", gvec_bytes, 0)
    pos = 8
    clip_mask = None

    def read_contours(p):
        if p + 2 > len(gvec_bytes):
            return [], len(gvec_bytes)
        nc = struct.unpack_from("<H", gvec_bytes, p)[0]
        p += 2
        ctrs = []
        for _ in range(nc):
            if p + 2 > len(gvec_bytes):
                return ctrs, len(gvec_bytes)
            np = struct.unpack_from("<H", gvec_bytes, p)[0]
            p += 2
            pts = []
            for _ in range(np):
                if p + 4 > len(gvec_bytes):
                    return ctrs, len(gvec_bytes)
                x, y = struct.unpack_from("<hh", gvec_bytes, p)
                p += 4
                pts.append((x, y))
            ctrs.append(pts)
        return ctrs, p

    def fill_contours_cov(ctrs, rule):
        # 4x vertical sub-scanline analytic AA (Q8 X coordinates, exact match to ttf_scanline_fill!)
        edges = []
        max_sy = size_px * 4
        for pts in ctrs:
            n = len(pts)
            for i in range(n):
                x0_n, y0_n = pts[i]
                x1_n, y1_n = pts[(i + 1) % n]
                # Map 0..4096 -> x in Q8 pixels ((x * size_px) >> 4), y in Q2 sub-rows ((y * size_px) >> 10)
                x0 = (x0_n * size_px) >> 4
                y0 = (y0_n * size_px) >> 10
                x1 = (x1_n * size_px) >> 4
                y1 = (y1_n * size_px) >> 10
                if y0 == y1:
                    continue
                if y0 < y1:
                    edges.append((y0, y1, x0, x1, 1))
                else:
                    edges.append((y1, y0, x1, x0, -1))
        cov = [0] * (size_px * size_px)
        if not edges:
            return cov, 0, 0, -1, -1
        min_py = max(0, min(e[0] for e in edges) >> 2)
        max_py = min(size_px - 1, (max(e[1] for e in edges) + 3) >> 2)
        max_x8 = size_px << 8
        for py in range(min_py, max_py + 1):
            row_off = py * size_px
            for sub in range(4):
                sy = (py << 2) + sub
                xs = []
                for y0, y1, x0, x1, d in edges:
                    if y0 <= sy < y1:
                        xi = x0 + ((x1 - x0) * (sy - y0)) // (y1 - y0)
                        xs.append((xi, d))
                if not xs:
                    continue
                xs.sort(key=lambda t: t[0])
                wind = 0
                inside = False
                xa = 0
                for xi, d in xs:
                    wind += d
                    now_in = ((wind & 1) != 0) if rule else (wind != 0)
                    if not inside and now_in:
                        xa = xi
                        inside = True
                    elif inside and not now_in:
                        xb = xi
                        inside = False
                        c0 = max(0, xa)
                        c1 = min(max_x8, xb)
                        if c1 > c0:
                            px0 = c0 >> 8
                            px1 = (c1 - 1) >> 8
                            if px0 == px1:
                                cov[row_off + px0] += (c1 - c0) >> 2
                            else:
                                cov[row_off + px0] += (256 - (c0 & 255)) >> 2
                                for px in range(px0 + 1, px1):
                                    cov[row_off + px] += 64
                                cov[row_off + px1] += (((c1 - 1) & 255) + 1) >> 2
        return cov, min_py, max_py, 0, size_px - 1

    def build_ramp(stops):
        ramp = [0] * 256
        if not stops:
            return ramp
        stops = sorted(stops, key=lambda s: s[0])
        for i in range(256):
            t = i * 257  # 0..65535
            if t <= stops[0][0]:
                _, r, g, b, a = stops[0]
            elif t >= stops[-1][0]:
                _, r, g, b, a = stops[-1]
            else:
                r = g = b = a = 0
                for k in range(len(stops) - 1):
                    p0, r0, g0, b0, a0 = stops[k]
                    p1, r1, g1, b1, a1 = stops[k + 1]
                    if p0 <= t <= p1:
                        span = max(1, p1 - p0)
                        f = ((t - p0) * 256) // span
                        r = (r0 * (256 - f) + r1 * f) >> 8
                        g = (g0 * (256 - f) + g1 * f) >> 8
                        b = (b0 * (256 - f) + b1 * f) >> 8
                        a = (a0 * (256 - f) + a1 * f) >> 8
                        break
            ramp[i] = (a << 24) | (r << 16) | (g << 8) | b
        return ramp

    def blend_px(idx, sr, sg, sb, sa):
        if sa <= 0:
            return
        if sa > 255:
            sa = 255
        pr = (sr * sa + 127) // 255
        pg = (sg * sa + 127) // 255
        pb = (sb * sa + 127) // 255
        dp = buf[idx]
        da = (dp >> 24) & 255
        dr = (dp >> 16) & 255
        dg = (dp >> 8) & 255
        db = dp & 255
        inv = 255 - sa
        oa = sa + ((da * inv + 128) >> 8)
        or_ = pr + ((dr * inv + 128) >> 8)
        og = pg + ((dg * inv + 128) >> 8)
        ob = pb + ((db * inv + 128) >> 8)
        buf[idx] = (min(255, oa) << 24) | (min(255, or_) << 16) | (min(255, og) << 8) | min(255, ob)

    def blur_a8(cov, rad):
        if rad <= 0:
            return cov
        tmp = [0] * (size_px * size_px)
        diam = rad * 2 + 1
        for y in range(size_px):
            ro = y * size_px
            s = cov[ro] * (rad + 1) + sum(cov[ro + min(size_px - 1, k)] for k in range(1, rad + 1))
            for x in range(size_px):
                tmp[ro + x] = s // diam
                s += cov[ro + min(size_px - 1, x + rad + 1)] - cov[ro + max(0, x - rad)]
        out = [0] * (size_px * size_px)
        for x in range(size_px):
            s = tmp[x] * (rad + 1) + sum(tmp[min(size_px - 1, k) * size_px + x] for k in range(1, rad + 1))
            for y in range(size_px):
                out[y * size_px + x] = s // diam
                s += tmp[min(size_px - 1, y + rad + 1) * size_px + x] - tmp[max(0, y - rad) * size_px + x]
        return out

    for _ in range(op_cnt):
        if pos >= len(gvec_bytes):
            break
        tag = gvec_bytes[pos]
        if tag == OP_SOLID_PATH:
            _, rule, eff_op, blur_u8, r, g, b, a = struct.unpack_from("<BBBBBBBB", gvec_bytes, pos)
            pos += 8
            ctrs, pos = read_contours(pos)
            cov, y0, y1, _, _ = fill_contours_cov(ctrs, rule)
            if blur_u8 > 0:
                rad = max(1, (blur_u8 * size_px) >> 8)
                cov = blur_a8(blur_a8(cov, rad), rad)
                y0, y1 = 0, size_px - 1
            eff_a = (eff_op * a + 127) // 255
            for y in range(y0, y1 + 1):
                ro = y * size_px
                for x in range(size_px):
                    c = min(255, cov[ro + x])
                    if c == 0:
                        continue
                    if clip_mask is not None:
                        c = (c * clip_mask[ro + x]) >> 8
                    sa = (c * eff_a + 127) // 255
                    blend_px(ro + x, r, g, b, sa)
        elif tag == OP_LIN_GRAD_PATH:
            _, rule, eff_op, ns, x0, y0, x1, y1 = struct.unpack_from("<BBBBhhhh", gvec_bytes, pos)
            pos += 12
            stops = []
            for _ in range(ns):
                stops.append(struct.unpack_from("<HBBBB", gvec_bytes, pos))
                pos += 6
            ctrs, pos = read_contours(pos)
            ramp = build_ramp(stops)
            cov, py0, py1, _, _ = fill_contours_cov(ctrs, rule)
            dx, dy = x1 - x0, y1 - y0
            den = dx * dx + dy * dy
            if den < 1:
                den = 1
            for y in range(py0, py1 + 1):
                ro = y * size_px
                ny = ((y * 2 + 1) * 2048) // size_px
                for x in range(size_px):
                    c = min(255, cov[ro + x])
                    if c == 0:
                        continue
                    if clip_mask is not None:
                        c = (c * clip_mask[ro + x]) >> 8
                    nx = ((x * 2 + 1) * 2048) // size_px
                    t = (((nx - x0) * dx + (ny - y0) * dy) * 255) // den
                    t = max(0, min(255, t))
                    col = ramp[t]
                    sa = (c * ((col >> 24) & 255) * eff_op) // 65025
                    blend_px(ro + x, (col >> 16) & 255, (col >> 8) & 255, col & 255, sa)
        elif tag == OP_RAD_GRAD_PATH:
            _, rule, eff_op, ns, cx, cy, rx, ry = struct.unpack_from("<BBBBhhhh", gvec_bytes, pos)
            pos += 12
            stops = []
            for _ in range(ns):
                stops.append(struct.unpack_from("<HBBBB", gvec_bytes, pos))
                pos += 6
            ctrs, pos = read_contours(pos)
            ramp = build_ramp(stops)
            cov, py0, py1, _, _ = fill_contours_cov(ctrs, rule)
            rx = max(1, rx); ry = max(1, ry)
            for y in range(py0, py1 + 1):
                ro = y * size_px
                ny = ((y * 2 + 1) * 2048) // size_px
                vy = ((ny - cy) * 255) // ry
                for x in range(size_px):
                    c = min(255, cov[ro + x])
                    if c == 0:
                        continue
                    if clip_mask is not None:
                        c = (c * clip_mask[ro + x]) >> 8
                    nx = ((x * 2 + 1) * 2048) // size_px
                    vx = ((nx - cx) * 255) // rx
                    t = min(255, isqrt32(vx * vx + vy * vy))
                    col = ramp[t]
                    sa = (c * ((col >> 24) & 255) * eff_op) // 65025
                    blend_px(ro + x, (col >> 16) & 255, (col >> 8) & 255, col & 255, sa)
        elif tag == OP_PNG_BLOB:
            pos += 12  # skipped in pure-vector preview
        elif tag == OP_PUSH_CLIP_PATH:
            _, rule = struct.unpack_from("<BB", gvec_bytes, pos)
            pos += 2
            ctrs, pos = read_contours(pos)
            cm, _, _, _, _ = fill_contours_cov(ctrs, rule)
            clip_mask = [min(255, v) for v in cm]
        elif tag == OP_POP_CLIP:
            pos += 4
            clip_mask = None
        elif tag == OP_SHADOW_SQUIRCLE:
            _, eff_op, _, _ = struct.unpack_from("<BBBB", gvec_bytes, pos)
            pos += 4
            # Soft procedural macOS squircle drop shadow (4 bytes in GVEC!)
            rad = max(2, size_px // 14)
            sh = [0] * (size_px * size_px)
            m0 = (size_px * 3) // 32
            m1 = size_px - m0
            dy_off = max(1, size_px // 28)
            cr = max(2, (size_px * 7) // 32)
            for y in range(size_px):
                ly = y - dy_off
                if m0 <= ly < m1:
                    for x in range(m0, m1):
                        in_s = True
                        if x < m0 + cr and ly < m0 + cr:
                            in_s = (m0 + cr - x) ** 2 + (m0 + cr - ly) ** 2 <= cr * cr
                        elif x >= m1 - cr and ly < m0 + cr:
                            in_s = (x - (m1 - cr - 1)) ** 2 + (m0 + cr - ly) ** 2 <= cr * cr
                        elif x < m0 + cr and ly >= m1 - cr:
                            in_s = (m0 + cr - x) ** 2 + (ly - (m1 - cr - 1)) ** 2 <= cr * cr
                        elif x >= m1 - cr and ly >= m1 - cr:
                            in_s = (x - (m1 - cr - 1)) ** 2 + (ly - (m1 - cr - 1)) ** 2 <= cr * cr
                        if in_s:
                            sh[y * size_px + x] = 92
            sh = blur_a8(blur_a8(sh, rad), rad)
            for idx in range(size_px * size_px):
                sa = (sh[idx] * eff_op) >> 8
                if sa > 0:
                    blend_px(idx, 0, 0, 0, sa)
        elif tag == OP_SHADOW_CIRCLE:
            pos += 4
        else:
            break
    return buf


def render_preview_sheet(gvp_bytes, out_png, size_px=64):
    """Render 12 WhiteSur icons (row 0) + 12 McMojave icons (row 1) via exact integer GVEC rasterizer!"""
    magic, ver, flags, num_ids, num_glyphs, num_chunks, num_blobs, ws_off, mj_off, gloc_off, cdir_off, bdir_off, *_ = struct.unpack_from("<4sHHIIIIIIIIII", gvp_bytes, 0)
    assert magic == GVP_MAGIC
    chunk_cache = {}
    pack_blobs = []
    for bi in range(num_blobs):
        boff, blen = struct.unpack_from("<II", gvp_bytes, bdir_off + bi * 8)
        pack_blobs.append(gvp_bytes[boff:boff + blen])

    def get_gvec(gidx):
        if gidx >= num_glyphs:
            return b""
        if ver >= 2:
            cid, off, ln = struct.unpack_from("<III", gvp_bytes, gloc_off + gidx * 12)
        else:
            cid, off, ln, _ = struct.unpack_from("<HHHH", gvp_bytes, gloc_off + gidx * 8)
        if cid not in chunk_cache:
            doff, clen, rlen = struct.unpack_from("<III", gvp_bytes, cdir_off + cid * 12)
            chunk_cache[cid] = zlib.decompress(gvp_bytes[doff:doff + clen])
        return chunk_cache[cid][off:off + ln]

    show_ids = [1, 2, 3, 4, 5, 6, 7, 8, 18, 19, 20, 21]
    cols = len(show_ids)
    pad = 8
    cell = size_px + pad
    w = cols * cell + pad
    h = 2 * cell + pad
    rgba = bytearray(w * h * 4)
    for y in range(h):
        bg = (232, 238, 246) if y < h // 2 else (28, 34, 48)
        for x in range(w):
            o = (y * w + x) * 4
            rgba[o:o + 4] = bytes([bg[0], bg[1], bg[2], 255])

    for row, tbl_off in enumerate([ws_off, mj_off]):
        for col, iid in enumerate(show_ids):
            gidx = struct.unpack_from("<H", gvp_bytes, tbl_off + iid * 2)[0]
            gv = get_gvec(gidx)
            if gv.startswith(b"GV2B"):
                pxs = gvec2.render_gv2b(gv, size_px, size_px, pack_blobs=pack_blobs).to_srgb_premul_u32()
            elif gv.startswith(b"GVEC"):
                pxs = rasterize_gvec_int(gv, size_px)
            else:
                pxs = gvec2.render_gvec_text(gv, size_px, size_px).to_srgb_premul_u32()
            ox = pad + col * cell
            oy = pad + row * cell
            for y in range(size_px):
                for x in range(size_px):
                    sp = pxs[y * size_px + x]
                    sa = (sp >> 24) & 255
                    if sa == 0:
                        continue
                    pr, pg, pb = (sp >> 16) & 255, (sp >> 8) & 255, sp & 255
                    inv = 255 - sa
                    o = ((oy + y) * w + (ox + x)) * 4
                    rgba[o + 0] = min(255, pr + ((rgba[o + 0] * inv + 128) >> 8))
                    rgba[o + 1] = min(255, pg + ((rgba[o + 1] * inv + 128) >> 8))
                    rgba[o + 2] = min(255, pb + ((rgba[o + 2] * inv + 128) >> 8))

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    raw = bytearray()
    rb = w * 4
    for y in range(h):
        row_b = rgba[y * rb:(y + 1) * rb]
        raw.append(1)
        raw.extend(row_b[:4])
        for i in range(4, rb):
            raw.append((row_b[i] - row_b[i - 4]) & 0xFF)
    Path(out_png).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b""))
    print(f"[PREVIEW] wrote {out_png} ({w}x{h}, {os.path.getsize(out_png)} B)")


def main():
    ap = argparse.ArgumentParser(description="Build Groudon GVEC v1 / GVP1 WhiteSur + McMojave Icon Packs")
    ap.add_argument("--whitesur", default="/tmp/opencode/icon_audit/whitesur/src")
    ap.add_argument("--mcmojave", default="/tmp/opencode/icon_audit/mcmojave/src")
    ap.add_argument("--core-out", default="assets/icons/core_icons.gvp")
    ap.add_argument("--full-out", default="build/icons/full_icons.gvp")
    ap.add_argument("--shard-dir", default="build/icons/shards")
    ap.add_argument("--preview", default="")
    ap.add_argument("--text-pack", action="store_true", help="Store UTF-8 GVEC 2 text glyphs directly instead of GV2B binary")
    args = ap.parse_args()

    t0 = time.monotonic()
    core = build_gvp_pack(args.whitesur, args.mcmojave, args.core_out, core_only=True, text_pack=args.text_pack)
    if args.full_out:
        build_gvp_pack(args.whitesur, args.mcmojave, args.full_out, core_only=False, shard_dir=args.shard_dir, text_pack=args.text_pack)
    if args.preview:
        render_preview_sheet(core, args.preview, size_px=48)
    print(f"[DONE] built GVEC packs in {time.monotonic() - t0:.2f}s")


if __name__ == "__main__":
    main()
