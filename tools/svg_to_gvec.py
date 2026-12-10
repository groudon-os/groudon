#!/usr/bin/env python3
"""SVG -> GVEC v1 (`gvec 1`) offline converter and strict Spec 13 validator.

Conforms strictly to `docs/spec/13-gvec-vector-format.md`.
Python 3 stdlib only (zero external dependencies).
"""

from __future__ import annotations

import argparse
import base64
import dataclasses
import json
import math
import re
import struct
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Iterable

# ---- Spec 13 Lexical & Resource Constants ----

IDENT_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]{0,62}$")
NUMBER_RE = re.compile(r"^-?[0-9]{1,10}(?:\.[0-9]{1,6})?$")
INT_RE = re.compile(r"^[0-9]{1,10}$")
COLOR_RE = re.compile(r"^#(?:[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$")

MAX_CANVAS = 65536.0
MAX_COORD = 1048576.0
MAX_CTM_LINEAR = 4096.0
MAX_NESTING = 32
MAX_DEFS = 4096
MAX_STOPS = 256
MAX_DASHES = 32
MAX_BLUR_RADIUS = 128.0
MAX_RASTER_PIXELS = 16_777_216
MAX_FRAMES = 256
MIN_FRAME_MS = 16
MAX_DURATION_MS = 3_600_000
MIN_LOOP_COUNT = 1
MAX_LOOP_COUNT = 10_000
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

# Elementary / GTK symbolic foreground colors mapped to GVEC `current` in symbolic mode
SYMBOLIC_MONO_RGB: set[tuple[int, int, int]] = {
    (0x55, 0x57, 0x61),  # elementary slate #555761
    (0x66, 0x66, 0x66),  # #666 / #666666
    (0xBE, 0xBE, 0xBE),  # #bebebe (Adwaita/GNOME symbolic)
    (0x00, 0x00, 0x00),  # #000000
    (0x2E, 0x34, 0x36),  # #2e3436 (GTK symbolic)
    (0x47, 0x47, 0x47),  # #474747
    (0x33, 0x33, 0x33),  # #333333
}

NAMED_COLORS: dict[str, str] = {
    "aliceblue": "#F0F8FF", "antiquewhite": "#FAEBD7", "aqua": "#00FFFF", "aquamarine": "#7FFFD4",
    "azure": "#F0FFFF", "beige": "#F5F5DC", "bisque": "#FFE4C4", "black": "#000000",
    "blanchedalmond": "#FFEBCD", "blue": "#0000FF", "blueviolet": "#8A2BE2", "brown": "#A52A2A",
    "burlywood": "#DEB887", "cadetblue": "#5F9EA0", "chartreuse": "#7FFF00", "chocolate": "#D2691E",
    "coral": "#FF7F50", "cornflowerblue": "#6495ED", "cornsilk": "#FFF8DC", "crimson": "#DC143C",
    "cyan": "#00FFFF", "darkblue": "#00008B", "darkcyan": "#008B8B", "darkgoldenrod": "#B8860B",
    "darkgray": "#A9A9A9", "darkgreen": "#006400", "darkgrey": "#A9A9A9", "darkkhaki": "#BDB76B",
    "darkmagenta": "#8B008B", "darkolivegreen": "#556B2F", "darkorange": "#FF8C00", "darkorchid": "#9932CC",
    "darkred": "#8B0000", "darksalmon": "#E9967A", "darkseagreen": "#8FBC8F", "darkslateblue": "#483D8B",
    "darkslategray": "#2F4F4F", "darkslategrey": "#2F4F4F", "darkturquoise": "#00CED1", "darkviolet": "#9400D3",
    "deeppink": "#FF1493", "deepskyblue": "#00BFFF", "dimgray": "#696969", "dimgrey": "#696969",
    "dodgerblue": "#1E90FF", "firebrick": "#B22222", "floralwhite": "#FFFAF0", "forestgreen": "#228B22",
    "fuchsia": "#FF00FF", "gainsboro": "#DCDCDC", "ghostwhite": "#F8F8FF", "gold": "#FFD700",
    "goldenrod": "#DAA520", "gray": "#808080", "green": "#008000", "greenyellow": "#ADFF2F",
    "grey": "#808080", "honeydew": "#F0FFF0", "hotpink": "#FF69B4", "indianred": "#CD5C5C",
    "indigo": "#4B0082", "ivory": "#FFFFF0", "khaki": "#F0E68C", "lavender": "#E6E6FA",
    "lavenderblush": "#FFF0F5", "lawngreen": "#7CFC00", "lemonchiffon": "#FFFACD", "lightblue": "#ADD8E6",
    "lightcoral": "#F08080", "lightcyan": "#E0FFFF", "lightgoldenrodyellow": "#FAFAD2", "lightgray": "#D3D3D3",
    "lightgreen": "#90EE90", "lightgrey": "#D3D3D3", "lightpink": "#FFB6C1", "lightsalmon": "#FFA07A",
    "lightseagreen": "#20B2AA", "lightskyblue": "#87CEFA", "lightslategray": "#778899", "lightslategrey": "#778899",
    "lightsteelblue": "#B0C4DE", "lightyellow": "#FFFFE0", "lime": "#00FF00", "limegreen": "#32CD32",
    "linen": "#FAF0E6", "magenta": "#FF00FF", "maroon": "#800000", "mediumaquamarine": "#66CDAA",
    "mediumblue": "#0000CD", "mediumorchid": "#BA55D3", "mediumpurple": "#9370DB", "mediumseagreen": "#3CB371",
    "mediumslateblue": "#7B68EE", "mediumspringgreen": "#00FA9A", "mediumturquoise": "#48D1CC", "mediumvioletred": "#C71585",
    "midnightblue": "#191970", "mintcream": "#F5FFFA", "mistyrose": "#FFE4E1", "moccasin": "#FFE4B5",
    "navajowhite": "#FFDEAD", "navy": "#000080", "oldlace": "#FDF5E6", "olive": "#808000",
    "olivedrab": "#6B8E23", "orange": "#FFA500", "orangered": "#FF4500", "orchid": "#DA70D6",
    "palegoldenrod": "#EEE8AA", "palegreen": "#98FB98", "paleturquoise": "#AFEEEE", "palevioletred": "#DB7093",
    "papayawhip": "#FFEFD5", "peachpuff": "#FFDAB9", "peru": "#CD853F", "pink": "#FFC0CB",
    "plum": "#DDA0DD", "powderblue": "#B0E0E6", "purple": "#800080", "rebeccapurple": "#663399",
    "red": "#FF0000", "rosybrown": "#BC8F8F", "royalblue": "#4169E1", "saddlebrown": "#8B4513",
    "salmon": "#FA8072", "sandybrown": "#F4A460", "seagreen": "#2E8B57", "seashell": "#FFF5EE",
    "sienna": "#A0522D", "silver": "#C0C0C0", "skyblue": "#87CEEB", "slateblue": "#6A5ACD",
    "slategray": "#708090", "slategrey": "#708090", "snow": "#FFFAFA", "springgreen": "#00FF7F",
    "steelblue": "#4682B4", "tan": "#D2B48C", "teal": "#008080", "thistle": "#D8BFD8",
    "tomato": "#FF6347", "transparent": "#00000000", "turquoise": "#40E0D0", "violet": "#EE82EE",
    "wheat": "#F5DEB3", "white": "#FFFFFF", "whitesmoke": "#F5F5F5", "yellow": "#FFFF00",
    "yellowgreen": "#9ACD32",
}


def validate_png_bytes(data: bytes) -> tuple[int, int]:
    """Validate static PNG header + IHDR chunk and return (width, height)."""
    if len(data) < 24 or not data.startswith(PNG_SIGNATURE):
        raise ValueError("embedded raster is not a valid PNG (bad signature)")
    ihdr_len = struct.unpack_from(">I", data, 8)[0]
    ihdr_type = data[12:16]
    if ihdr_type != b"IHDR" or ihdr_len < 13 or len(data) < 29:
        raise ValueError("embedded PNG missing valid IHDR chunk")
    w, h = struct.unpack_from(">II", data, 16)
    if w == 0 or h == 0 or w > 8192 or h > 8192:
        raise ValueError(f"embedded PNG dimensions out of range: {w}x{h}")
    return w, h


def parse_css_stylesheet(css_text: str) -> dict[str, dict[str, str]]:
    """Parse simple `.class { prop: value; }` CSS rules from SVG <style> elements."""
    cleaned = re.sub(r"/\*.*?\*/", "", css_text, flags=re.S)
    rules: dict[str, dict[str, str]] = {}
    for m in re.finditer(r"([^{}]+)\{([^{}]*)\}", cleaned):
        selectors = [s.strip() for s in m.group(1).split(",") if s.strip()]
        decls = parse_inline_style(m.group(2))
        if not decls:
            continue
        for sel in selectors:
            if sel.startswith(".") and " " not in sel and ">" not in sel and ":" not in sel:
                cls = sel[1:]
                rules.setdefault(cls, {}).update(decls)
    return rules


# ---- Numeric Formatting ----

def fmt_num(val: float, decimals: int = 4) -> str:
    """Format a finite float strictly matching GVEC v1 number grammar."""
    if not math.isfinite(val):
        raise ValueError(f"Non-finite GVEC number: {val}")
    if abs(val) > MAX_COORD:
        raise ValueError(f"GVEC number exceeds coordinate bound: {val}")
    decimals = max(0, min(6, decimals))
    rounded = round(val, decimals)
    if abs(rounded) < 10 ** (-(decimals + 1)):
        rounded = 0.0
    s = f"{rounded:.{decimals}f}"
    if "." in s:
        s = s.rstrip("0").rstrip(".")
    if s in ("-0", ""):
        s = "0"
    if not NUMBER_RE.match(s):
        raise ValueError(f"Formatted number violates GVEC grammar: {s!r} (from {val})")
    return s


def clamp(v: float, lo: float, hi: float) -> float:
    return lo if v < lo else (hi if v > hi else v)


def parse_length(raw: str | None, ref: float = 100.0, default: float = 0.0) -> float:
    if raw is None:
        return default
    s = raw.strip()
    if not s:
        return default
    if s.endswith("%"):
        return float(s[:-1]) * 0.01 * ref
    for unit, scale in (("px", 1.0), ("pt", 96.0 / 72.0), ("pc", 16.0), ("mm", 96.0 / 25.4), ("cm", 96.0 / 2.54), ("in", 96.0)):
        if s.endswith(unit):
            return float(s[:-len(unit)]) * scale
    return float(s)


def parse_number_list(raw: str) -> list[float]:
    return [float(m.group(0)) for m in re.finditer(r"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?", raw)]


# ---- 2D Affine Matrix (a b c d e f) where x' = a*x + c*y + e, y' = b*x + d*y + f ----

Matrix = tuple[float, float, float, float, float, float]
IDENTITY: Matrix = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)


def mat_mul(m1: Matrix, m2: Matrix) -> Matrix:
    a1, b1, c1, d1, e1, f1 = m1
    a2, b2, c2, d2, e2, f2 = m2
    return (
        a1 * a2 + c1 * b2,
        b1 * a2 + d1 * b2,
        a1 * c2 + c1 * d2,
        b1 * c2 + d1 * d2,
        a1 * e2 + c1 * f2 + e1,
        b1 * e2 + d1 * f2 + f1,
    )


def mat_apply(m: Matrix, x: float, y: float) -> tuple[float, float]:
    a, b, c, d, e, f = m
    return (a * x + c * y + e, b * x + d * y + f)


def mat_det(m: Matrix) -> float:
    return m[0] * m[3] - m[1] * m[2]


def mat_is_identity(m: Matrix, eps: float = 1e-6) -> bool:
    return (
        abs(m[0] - 1.0) < eps and abs(m[1]) < eps
        and abs(m[2]) < eps and abs(m[3] - 1.0) < eps
        and abs(m[4]) < eps and abs(m[5]) < eps
    )


def mat_invert(m: Matrix) -> Matrix | None:
    a, b, c, d, e, f = m
    det = a * d - b * c
    if abs(det) < 1e-12:
        return None
    inv_det = 1.0 / det
    ia = d * inv_det
    ib = -b * inv_det
    ic = -c * inv_det
    id_ = a * inv_det
    ie = -(ia * e + ic * f)
    if_ = -(ib * e + id_ * f)
    return (ia, ib, ic, id_, ie, if_)


def mat_singular_values(m: Matrix) -> tuple[float, float]:
    """Return (s1, s2) with s1 >= s2 >= 0 for the 2x2 linear part of m."""
    a, b, c, d, _, _ = m
    p = a * a + c * c
    q = a * b + c * d
    s = b * b + d * d
    tr = p + s
    disc = math.hypot(p - s, 2.0 * q)
    s1 = math.sqrt(max(0.0, 0.5 * (tr + disc)))
    s2 = math.sqrt(max(0.0, 0.5 * (tr - disc)))
    return s1, s2


def mat_radial_spd_decomp(m: Matrix) -> tuple[tuple[float, float, float, float], float, float] | None:
    """Decompose 2x2 linear part L of m into symmetric positive-definite M_sym with
    M_sym * M_sym^T = (L * L^T) / s1^2, eigenvalues (1, s2/s1), det = s2/s1 > 0.
    Returns ((m00, m01, m10, m11), s1, s2) or None if singular.
    """
    a, b, c, d, _, _ = m
    p = a * a + c * c
    q = a * b + c * d
    s = b * b + d * d
    tr = p + s
    disc = math.hypot(p - s, 2.0 * q)
    s1 = math.sqrt(max(0.0, 0.5 * (tr + disc)))
    s2 = math.sqrt(max(0.0, 0.5 * (tr - disc)))
    if s1 <= 1e-12 or s2 <= 1e-12:
        return None
    inv_s1_sq = 1.0 / (s1 * s1)
    p_n = p * inv_s1_sq
    q_n = q * inv_s1_sq
    s_n = s * inv_s1_sq
    k = s2 / s1
    denom = 1.0 + k
    m00 = (p_n + k) / denom
    m01 = q_n / denom
    m11 = (s_n + k) / denom
    return (m00, m01, m01, m11), s1, s2


def parse_transform(raw: str | None) -> Matrix:
    if not raw or not raw.strip():
        return IDENTITY
    mat = IDENTITY
    for m in re.finditer(r"([a-zA-Z]+)\s*\(([^)]*)\)", raw):
        fn = m.group(1)
        args = parse_number_list(m.group(2))
        if fn == "matrix" and len(args) == 6:
            op: Matrix = (args[0], args[1], args[2], args[3], args[4], args[5])
        elif fn == "translate" and len(args) >= 1:
            tx = args[0]
            ty = args[1] if len(args) >= 2 else 0.0
            op = (1.0, 0.0, 0.0, 1.0, tx, ty)
        elif fn == "scale" and len(args) >= 1:
            sx = args[0]
            sy = args[1] if len(args) >= 2 else sx
            op = (sx, 0.0, 0.0, sy, 0.0, 0.0)
        elif fn == "rotate" and len(args) >= 1:
            rad = math.radians(args[0])
            ca, sa = math.cos(rad), math.sin(rad)
            rot: Matrix = (ca, sa, -sa, ca, 0.0, 0.0)
            if len(args) >= 3:
                cx, cy = args[1], args[2]
                op = mat_mul(mat_mul((1.0, 0.0, 0.0, 1.0, cx, cy), rot), (1.0, 0.0, 0.0, 1.0, -cx, -cy))
            else:
                op = rot
        elif fn == "skewX" and len(args) >= 1:
            op = (1.0, 0.0, math.tan(math.radians(args[0])), 1.0, 0.0, 0.0)
        elif fn == "skewY" and len(args) >= 1:
            op = (1.0, math.tan(math.radians(args[0])), 0.0, 1.0, 0.0, 0.0)
        else:
            continue
        mat = mat_mul(mat, op)
    return mat


def emit_transform_cmd(m: Matrix) -> str | None:
    if mat_is_identity(m):
        return None
    a, b, c, d, e, f = m
    eps = 1e-5
    if abs(a - 1.0) < eps and abs(b) < eps and abs(c) < eps and abs(d - 1.0) < eps:
        es, fs = fmt_num(e), fmt_num(f)
        if es == "0" and fs == "0":
            return None
        return f"translate {es} {fs}"
    if abs(b) < eps and abs(c) < eps and abs(e) < eps and abs(f) < eps:
        as_, ds_ = fmt_num(a), fmt_num(d)
        if float(as_) != 0.0 and float(ds_) != 0.0:
            if as_ == "1" and ds_ == "1":
                return None
            return f"scale {as_} {ds_}"
    if abs(e) < eps and abs(f) < eps and abs(a - d) < eps and abs(b + c) < eps and abs(a * a + b * b - 1.0) < eps:
        deg = math.degrees(math.atan2(b, a))
        ds = fmt_num(deg)
        if ds == "0":
            return None
        return f"rotate {ds}"
    a_s, b_s, c_s, d_s = fmt_num(a, 6), fmt_num(b, 6), fmt_num(c, 6), fmt_num(d, 6)
    if abs(float(a_s) * float(d_s) - float(b_s) * float(c_s)) < 1e-12:
        return None
    return f"matrix {a_s} {b_s} {c_s} {d_s} {fmt_num(e)} {fmt_num(f)}"


# ---- Color & Style Helpers ----

def parse_color_rgba(raw: str, current_color: tuple[int, int, int, float] = (0, 0, 0, 1.0)) -> tuple[int, int, int, float] | None:
    s = raw.strip().lower()
    if not s or s == "none":
        return None
    if s == "currentcolor":
        return current_color
    if s in NAMED_COLORS:
        s = NAMED_COLORS[s].lower()
    if s.startswith("#"):
        h = s[1:]
        if len(h) == 3:
            return (int(h[0] * 2, 16), int(h[1] * 2, 16), int(h[2] * 2, 16), 1.0)
        if len(h) == 4:
            return (int(h[0] * 2, 16), int(h[1] * 2, 16), int(h[2] * 2, 16), int(h[3] * 2, 16) / 255.0)
        if len(h) == 6:
            return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16), 1.0)
        if len(h) == 8:
            return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16), int(h[6:8], 16) / 255.0)
        return None
    m = re.match(r"^rgba?\s*\(([^)]+)\)$", s)
    if m:
        parts = [p.strip() for p in re.split(r"[,/\s]+", m.group(1).strip()) if p.strip()]
        if len(parts) >= 3:
            def ch(p: str) -> int:
                if p.endswith("%"):
                    return int(round(clamp(float(p[:-1]) * 2.55, 0.0, 255.0)))
                return int(round(clamp(float(p), 0.0, 255.0)))
            r, g, b = ch(parts[0]), ch(parts[1]), ch(parts[2])
            a = 1.0
            if len(parts) >= 4:
                a_raw = parts[3]
                a = float(a_raw[:-1]) * 0.01 if a_raw.endswith("%") else float(a_raw)
                a = clamp(a, 0.0, 1.0)
            return (r, g, b, a)
    return None


def rgba_to_hex(r: int, g: int, b: int, a: float) -> str:
    a8 = int(round(clamp(a, 0.0, 1.0) * 255.0))
    if a8 >= 255:
        return f"#{r:02X}{g:02X}{b:02X}"
    return f"#{r:02X}{g:02X}{b:02X}{a8:02X}"


def parse_inline_style(raw: str | None) -> dict[str, str]:
    out: dict[str, str] = {}
    if not raw:
        return out
    for decl in raw.split(";"):
        if ":" not in decl:
            continue
        k, v = decl.split(":", 1)
        k = k.strip().lower()
        v = v.strip()
        if v.endswith("!important"):
            v = v[:-10].strip()
        if k:
            out[k] = v
    return out


def local_tag(el: ET.Element) -> str:
    return el.tag.split("}")[-1] if "}" in el.tag else el.tag


def get_href(el: ET.Element) -> str | None:
    for k, v in el.attrib.items():
        lk = k.split("}")[-1]
        if lk == "href":
            return v.strip()
    return None


# ---- SVG Path Parser -> Explicit GVEC v1 Path Commands ----

PATH_CMD_SET = set("MmLlHhVvCcSsQqTtAaZz")
PATH_TOKEN_RE = re.compile(r"[MmLlHhVvCcSsQqTtAaZz]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?")


def tokenize_svg_path(d: str) -> list[str]:
    """Tokenize SVG path data, properly splitting packed arc flag digits in A/a commands."""
    tokens: list[str] = []
    i = 0
    n = len(d)
    cmd = ""
    arg_idx = 0

    def skip_ws():
        nonlocal i
        while i < n and d[i] in " \t\r\n,":
            i += 1

    while i < n:
        skip_ws()
        if i >= n:
            break
        ch = d[i]
        if ch in PATH_CMD_SET:
            tokens.append(ch)
            cmd = ch
            arg_idx = 0
            i += 1
            continue
        # Inside A/a, arguments 3 and 4 (0-indexed mod 7) are single-bit flags ('0' or '1')
        if cmd in ("A", "a") and (arg_idx % 7) in (3, 4):
            if ch in ("0", "1"):
                tokens.append(ch)
                arg_idx += 1
                i += 1
                continue
        m = re.match(r"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?", d[i:])
        if not m:
            raise ValueError(f"Unexpected character in SVG path at offset {i}: {d[i:i+20]!r}")
        tokens.append(m.group(0))
        arg_idx += 1
        i += m.end()
    return tokens


PathOp = tuple


def parse_svg_path_ops(d: str) -> tuple[list[PathOp], tuple[float, float, float, float] | None]:
    """Parse an SVG path `d` attribute into absolute typed path ops + approximate bbox."""
    toks = tokenize_svg_path(d)
    if not toks:
        return [], None

    ops: list[PathOp] = []
    idx = 0
    n = len(toks)
    cx = cy = 0.0
    sx = sy = 0.0
    last_cmd = ""
    last_c2x = last_c2y = 0.0
    last_qcx = last_qcy = 0.0
    need_move = True

    min_x = min_y = float("inf")
    max_x = max_y = float("-inf")

    def track(x: float, y: float) -> None:
        nonlocal min_x, min_y, max_x, max_y
        if x < min_x: min_x = x
        if x > max_x: max_x = x
        if y < min_y: min_y = y
        if y > max_y: max_y = y

    def ensure_move() -> None:
        nonlocal need_move
        if need_move:
            ops.append(("move", cx, cy))
            track(cx, cy)
            need_move = False

    def take_float() -> float:
        nonlocal idx
        v = float(toks[idx])
        idx += 1
        return v

    def has_num() -> bool:
        return idx < n and toks[idx] not in PATH_CMD_SET

    cur_cmd = ""
    while idx < n:
        if toks[idx] in PATH_CMD_SET:
            cur_cmd = toks[idx]
            idx += 1
        elif not cur_cmd:
            raise ValueError("SVG path must start with a command")

        if cur_cmd in ("M", "m"):
            rel = (cur_cmd == "m")
            first = True
            while has_num():
                x = take_float()
                y = take_float()
                if rel:
                    x += cx
                    y += cy
                cx, cy = x, y
                if first:
                    sx, sy = cx, cy
                    ops.append(("move", cx, cy))
                    track(cx, cy)
                    need_move = False
                    first = False
                else:
                    ensure_move()
                    ops.append(("line", cx, cy))
                    track(cx, cy)
                last_cmd = "L" if not first else "M"
            cur_cmd = "l" if rel else "L"
        elif cur_cmd in ("L", "l"):
            rel = (cur_cmd == "l")
            while has_num():
                ensure_move()
                x = take_float()
                y = take_float()
                if rel:
                    x += cx
                    y += cy
                cx, cy = x, y
                ops.append(("line", cx, cy))
                track(cx, cy)
                last_cmd = "L"
        elif cur_cmd in ("H", "h"):
            rel = (cur_cmd == "h")
            while has_num():
                ensure_move()
                x = take_float()
                cx = (cx + x) if rel else x
                ops.append(("line", cx, cy))
                track(cx, cy)
                last_cmd = "L"
        elif cur_cmd in ("V", "v"):
            rel = (cur_cmd == "v")
            while has_num():
                ensure_move()
                y = take_float()
                cy = (cy + y) if rel else y
                ops.append(("line", cx, cy))
                track(cx, cy)
                last_cmd = "L"
        elif cur_cmd in ("C", "c"):
            rel = (cur_cmd == "c")
            while has_num():
                ensure_move()
                x1, y1 = take_float(), take_float()
                x2, y2 = take_float(), take_float()
                x, y = take_float(), take_float()
                if rel:
                    x1 += cx; y1 += cy
                    x2 += cx; y2 += cy
                    x += cx; y += cy
                ops.append(("cubic", x1, y1, x2, y2, x, y))
                track(x1, y1); track(x2, y2); track(x, y)
                last_c2x, last_c2y = x2, y2
                cx, cy = x, y
                last_cmd = "C"
        elif cur_cmd in ("S", "s"):
            rel = (cur_cmd == "s")
            while has_num():
                ensure_move()
                if last_cmd in ("C", "S"):
                    x1 = 2.0 * cx - last_c2x
                    y1 = 2.0 * cy - last_c2y
                else:
                    x1, y1 = cx, cy
                x2, y2 = take_float(), take_float()
                x, y = take_float(), take_float()
                if rel:
                    x2 += cx; y2 += cy
                    x += cx; y += cy
                ops.append(("cubic", x1, y1, x2, y2, x, y))
                track(x1, y1); track(x2, y2); track(x, y)
                last_c2x, last_c2y = x2, y2
                cx, cy = x, y
                last_cmd = "S"
        elif cur_cmd in ("Q", "q"):
            rel = (cur_cmd == "q")
            while has_num():
                ensure_move()
                qx, qy = take_float(), take_float()
                x, y = take_float(), take_float()
                if rel:
                    qx += cx; qy += cy
                    x += cx; y += cy
                ops.append(("quad", qx, qy, x, y))
                track(qx, qy); track(x, y)
                last_qcx, last_qcy = qx, qy
                cx, cy = x, y
                last_cmd = "Q"
        elif cur_cmd in ("T", "t"):
            rel = (cur_cmd == "t")
            while has_num():
                ensure_move()
                if last_cmd in ("Q", "T"):
                    qx = 2.0 * cx - last_qcx
                    qy = 2.0 * cy - last_qcy
                else:
                    qx, qy = cx, cy
                x, y = take_float(), take_float()
                if rel:
                    x += cx; y += cy
                ops.append(("quad", qx, qy, x, y))
                track(qx, qy); track(x, y)
                last_qcx, last_qcy = qx, qy
                cx, cy = x, y
                last_cmd = "T"
        elif cur_cmd in ("A", "a"):
            rel = (cur_cmd == "a")
            while has_num():
                ensure_move()
                rx = abs(take_float())
                ry = abs(take_float())
                rot = take_float()
                large = 1 if int(round(take_float())) != 0 else 0
                sweep = 1 if int(round(take_float())) != 0 else 0
                x = take_float()
                y = take_float()
                if rel:
                    x += cx; y += cy
                if abs(x - cx) < 1e-6 and abs(y - cy) < 1e-6:
                    # Zero-length arc contributes no segment
                    last_cmd = "A"
                    continue
                if rx < 1e-6 or ry < 1e-6:
                    ops.append(("line", x, y))
                else:
                    ops.append(("arc", rx, ry, rot, large, sweep, x, y))
                track(x, y)
                cx, cy = x, y
                last_cmd = "A"
        elif cur_cmd in ("Z", "z"):
            if ops and not need_move:
                ops.append(("close",))
                cx, cy = sx, sy
                need_move = True
            last_cmd = "Z"
            cur_cmd = ""

    bbox = (min_x, min_y, max_x, max_y) if math.isfinite(min_x) else None
    return ops, bbox


def transform_path_ops(ops: list[PathOp], m: Matrix) -> list[PathOp]:
    """Transform absolute path ops by affine matrix m (including exact elliptical arcs)."""
    if mat_is_identity(m):
        return list(ops)
    a, b, c, d, _, _ = m
    det = a * d - b * c
    flip_sweep = det < 0.0
    out: list[PathOp] = []
    cx = cy = 0.0
    sx = sy = 0.0
    for op in ops:
        kind = op[0]
        if kind == "move":
            cx, cy = op[1], op[2]
            sx, sy = cx, cy
            nx, ny = mat_apply(m, cx, cy)
            out.append(("move", nx, ny))
        elif kind == "line":
            cx, cy = op[1], op[2]
            nx, ny = mat_apply(m, cx, cy)
            out.append(("line", nx, ny))
        elif kind == "quad":
            qx, qy = mat_apply(m, op[1], op[2])
            nx, ny = mat_apply(m, op[3], op[4])
            cx, cy = op[3], op[4]
            out.append(("quad", qx, qy, nx, ny))
        elif kind == "cubic":
            x1, y1 = mat_apply(m, op[1], op[2])
            x2, y2 = mat_apply(m, op[3], op[4])
            nx, ny = mat_apply(m, op[5], op[6])
            cx, cy = op[5], op[6]
            out.append(("cubic", x1, y1, x2, y2, nx, ny))
        elif kind == "arc":
            rx, ry, rot_deg, large, sweep, x, y = op[1], op[2], op[3], op[4], op[5], op[6], op[7]
            x0p, y0p = mat_apply(m, cx, cy)
            x1p, y1p = mat_apply(m, x, y)
            cx, cy = x, y
            if abs(x1p - x0p) < 1e-6 and abs(y1p - y0p) < 1e-6:
                continue
            rad = math.radians(rot_deg)
            cr, sr = math.cos(rad), math.sin(rad)
            # B = L * R(rot) * diag(rx, ry)
            b00 = (a * cr + c * sr) * rx
            b01 = (-a * sr + c * cr) * ry
            b10 = (b * cr + d * sr) * rx
            b11 = (-b * sr + d * cr) * ry
            # Semi-axes & rotation from eigendecomposition of B * B^T
            p = b00 * b00 + b01 * b01
            q = b00 * b10 + b01 * b11
            s = b10 * b10 + b11 * b11
            tr = p + s
            disc = math.hypot(p - s, 2.0 * q)
            rx_p = math.sqrt(max(0.0, 0.5 * (tr + disc)))
            ry_p = math.sqrt(max(0.0, 0.5 * (tr - disc)))
            rot_p = 0.0 if disc < 1e-12 else 0.5 * math.degrees(math.atan2(2.0 * q, p - s))
            sweep_p = (1 - sweep) if flip_sweep else sweep
            if rx_p < 1e-6 or ry_p < 1e-6:
                out.append(("line", x1p, y1p))
            else:
                out.append(("arc", rx_p, ry_p, rot_p, large, sweep_p, x1p, y1p))
        elif kind == "close":
            cx, cy = sx, sy
            out.append(("close",))
    return out


def format_path_ops(ops: list[PathOp]) -> list[str]:
    """Format typed absolute path ops into GVEC v1 path command lines."""
    cmds: list[str] = []
    for op in ops:
        kind = op[0]
        if kind == "move":
            cmds.append(f"move {fmt_num(op[1])} {fmt_num(op[2])}")
        elif kind == "line":
            cmds.append(f"line {fmt_num(op[1])} {fmt_num(op[2])}")
        elif kind == "quad":
            cmds.append(f"quad {fmt_num(op[1])} {fmt_num(op[2])} {fmt_num(op[3])} {fmt_num(op[4])}")
        elif kind == "cubic":
            cmds.append(
                f"cubic {fmt_num(op[1])} {fmt_num(op[2])} {fmt_num(op[3])} {fmt_num(op[4])} {fmt_num(op[5])} {fmt_num(op[6])}"
            )
        elif kind == "arc":
            cmds.append(
                f"arc {fmt_num(op[1])} {fmt_num(op[2])} {fmt_num(op[3])} {op[4]} {op[5]} {fmt_num(op[6])} {fmt_num(op[7])}"
            )
        elif kind == "close":
            cmds.append("close")
    return cmds


def rect_to_path_ops(x: float, y: float, w: float, h: float, rx: float = 0.0, ry: float = 0.0) -> list[PathOp]:
    """Convert an axis-aligned rectangle (with optional rounded corners) into path ops."""
    rx = clamp(rx, 0.0, w * 0.5)
    ry = clamp(ry, 0.0, h * 0.5)
    if rx <= 1e-5 or ry <= 1e-5:
        return [
            ("move", x, y),
            ("line", x + w, y),
            ("line", x + w, y + h),
            ("line", x, y + h),
            ("close",),
        ]
    ops: list[PathOp] = [("move", x + rx, y)]
    if w - 2.0 * rx > 1e-6:
        ops.append(("line", x + w - rx, y))
    ops.append(("arc", rx, ry, 0.0, 0, 1, x + w, y + ry))
    if h - 2.0 * ry > 1e-6:
        ops.append(("line", x + w, y + h - ry))
    ops.append(("arc", rx, ry, 0.0, 0, 1, x + w - rx, y + h))
    if w - 2.0 * rx > 1e-6:
        ops.append(("line", x + rx, y + h))
    ops.append(("arc", rx, ry, 0.0, 0, 1, x, y + h - ry))
    if h - 2.0 * ry > 1e-6:
        ops.append(("line", x, y + ry))
    ops.append(("arc", rx, ry, 0.0, 0, 1, x + rx, y))
    ops.append(("close",))
    return ops


def ellipse_to_path_ops(cx: float, cy: float, rx: float, ry: float) -> list[PathOp]:
    """Convert an axis-aligned ellipse into two closed half-arcs."""
    return [
        ("move", cx + rx, cy),
        ("arc", rx, ry, 0.0, 1, 0, cx - rx, cy),
        ("arc", rx, ry, 0.0, 1, 0, cx + rx, cy),
        ("close",),
    ]


def convert_svg_path(d: str) -> tuple[list[str], tuple[float, float, float, float] | None]:
    """Convert an SVG path `d` attribute into absolute GVEC path command lines + approximate bbox."""
    ops, bbox = parse_svg_path_ops(d)
    return format_path_ops(ops), bbox


# ---- Gradient Definitions & Resolution ----

@dataclasses.dataclass
class SvgGradient:
    kind: str  # "linear" or "radial"
    gid: str
    href: str | None
    units: str | None
    transform: str | None
    spread: str | None
    attrs: dict[str, str]
    stops: list[tuple[float, tuple[int, int, int, float]]]


@dataclasses.dataclass
class DrawState:
    fill: str = "#000000"
    stroke: str = "none"
    width: str = "1"
    cap: str = "butt"
    join: str = "miter"
    miter: str = "4"
    dash: str = "none"
    winding: str = "nonzero"
    opacity: str = "1"
    blur: str = "0"
    blend: str = "source-over"


@dataclasses.dataclass
class ResolvedPaint:
    paint: str
    current_alpha: float = 1.0
    grad_matrix: Matrix | None = None
    grad_cmd: str | None = None


@dataclasses.dataclass
class SvgStyle:
    fill: str = "#000000"
    fill_opacity: float = 1.0
    fill_rule: str = "nonzero"
    stroke: str = "none"
    stroke_opacity: float = 1.0
    stroke_width: float = 1.0
    stroke_linecap: str = "butt"
    stroke_linejoin: str = "miter"
    stroke_miterlimit: float = 4.0
    stroke_dasharray: str = "none"
    stroke_dashoffset: float = 0.0
    color: tuple[int, int, int, float] = (0, 0, 0, 1.0)
    visibility: str = "visible"


class SvgToGvecConverter:
    def __init__(
        self,
        symbolic: bool = False,
        *,
        shared_grads: dict[tuple, str] | None = None,
        shared_grad_defs: list[str] | None = None,
        shared_rasters: dict[bytes, str] | None = None,
        shared_raster_defs: list[str] | None = None,
        def_prefix: str = "",
    ):
        self.symbolic = symbolic
        self.warnings: list[str] = []
        self.svg_grads: dict[str, SvgGradient] = {}
        self.svg_meshes: dict[str, list[tuple[int, int, int, float]]] = {}
        self.svg_filters: dict[str, float | None] = {}
        self.svg_masks: dict[str, ET.Element] = {}
        self.css_rules: dict[str, dict[str, str]] = {}
        self.clip_paths: dict[str, ET.Element] = {}
        self.id_map: dict[str, ET.Element] = {}
        self.emitted_grads: dict[tuple, str] = shared_grads if shared_grads is not None else {}
        self.grad_defs: list[str] = shared_grad_defs if shared_grad_defs is not None else []
        self.emitted_rasters: dict[bytes, str] = shared_rasters if shared_rasters is not None else {}
        self.raster_defs: list[str] = shared_raster_defs if shared_raster_defs is not None else []
        self._def_prefix = def_prefix
        self._local_grad_idx = 0
        self._local_raster_idx = 0
        self.body_lines: list[str] = []
        self.state_stack: list[DrawState] = [DrawState()]
        self.ctm_stack: list[Matrix] = [IDENTITY]
        self._block_depth = 0
        self._mask_luminance_mode = False
        self._active_masks: set[str] = set()
        self.canvas_w = 16.0
        self.canvas_h = 16.0

    def _alloc_grad_name(self) -> str:
        name = f"{self._def_prefix}g{self._local_grad_idx}"
        self._local_grad_idx += 1
        return name

    def _alloc_raster_name(self) -> str:
        name = f"{self._def_prefix}r{self._local_raster_idx}"
        self._local_raster_idx += 1
        return name

    def warn(self, msg: str) -> None:
        if msg not in self.warnings:
            self.warnings.append(msg)

    def _collect_defs(self, root: ET.Element) -> None:
        for el in root.iter():
            eid = el.attrib.get("id")
            if eid:
                self.id_map[eid] = el
            tag = local_tag(el)
            if tag == "style" and el.text:
                for cls, decls in parse_css_stylesheet(el.text).items():
                    self.css_rules.setdefault(cls, {}).update(decls)
            elif tag in ("linearGradient", "radialGradient") and eid:
                stops: list[tuple[float, tuple[int, int, int, float]]] = []
                for child in el:
                    if local_tag(child) != "stop":
                        continue
                    st = parse_inline_style(child.attrib.get("style"))
                    raw_off = child.attrib.get("offset", "0").strip()
                    off = float(raw_off[:-1]) * 0.01 if raw_off.endswith("%") else float(raw_off)
                    off = clamp(off, 0.0, 1.0)
                    sc = st.get("stop-color", child.attrib.get("stop-color", "#000000"))
                    so = float(st.get("stop-opacity", child.attrib.get("stop-opacity", "1")))
                    rgba = parse_color_rgba(sc) or (0, 0, 0, 1.0)
                    stops.append((off, (rgba[0], rgba[1], rgba[2], clamp(rgba[3] * so, 0.0, 1.0))))
                href = get_href(el)
                if href and href.startswith("#"):
                    href = href[1:]
                attrs = {k: v for k, v in el.attrib.items() if k in ("x1", "y1", "x2", "y2", "cx", "cy", "r", "fx", "fy")}
                self.svg_grads[eid] = SvgGradient(
                    kind="linear" if tag == "linearGradient" else "radial",
                    gid=eid,
                    href=href,
                    units=el.attrib.get("gradientUnits"),
                    transform=el.attrib.get("gradientTransform"),
                    spread=el.attrib.get("spreadMethod"),
                    attrs=attrs,
                    stops=stops,
                )
            elif tag == "meshgradient" and eid:
                m_stops: list[tuple[int, int, int, float]] = []
                for desc in el.iter():
                    if local_tag(desc) == "stop":
                        st = parse_inline_style(desc.attrib.get("style"))
                        sc = st.get("stop-color", desc.attrib.get("stop-color", "#000000"))
                        so = float(st.get("stop-opacity", desc.attrib.get("stop-opacity", "1")))
                        rgba = parse_color_rgba(sc) or (0, 0, 0, 1.0)
                        col = (rgba[0], rgba[1], rgba[2], clamp(rgba[3] * so, 0.0, 1.0))
                        if not m_stops or m_stops[-1] != col:
                            m_stops.append(col)
                if m_stops:
                    self.svg_meshes[eid] = m_stops
            elif tag == "filter" and eid:
                prims = [c for c in el if local_tag(c).startswith("fe")]
                if len(prims) == 1 and local_tag(prims[0]) == "feGaussianBlur":
                    sd_vals = parse_number_list(prims[0].attrib.get("stdDeviation", "0"))
                    r_blur = (sum(sd_vals) / len(sd_vals)) if sd_vals else 0.0
                    self.svg_filters[eid] = clamp(r_blur, 0.0, MAX_BLUR_RADIUS)
                else:
                    self.svg_filters[eid] = None
            elif tag == "mask" and eid:
                self.svg_masks[eid] = el
            elif tag == "clipPath" and eid:
                self.clip_paths[eid] = el

    def _resolve_gradient(self, gid: str) -> tuple[str, str, Matrix, dict[str, str], list[tuple[float, tuple[int, int, int, float]]]] | None:
        if gid not in self.svg_grads:
            return None
        chain: list[SvgGradient] = []
        seen: set[str] = set()
        cur: str | None = gid
        while cur and cur in self.svg_grads and cur not in seen:
            seen.add(cur)
            g = self.svg_grads[cur]
            chain.append(g)
            cur = g.href

        kind = chain[0].kind
        units = "objectBoundingBox"
        transform_str: str | None = None
        attrs: dict[str, str] = {}
        stops: list[tuple[float, tuple[int, int, int, float]]] = []
        spread = "pad"

        # Walk from base ancestor down to derived child
        for g in reversed(chain):
            if g.units:
                units = g.units
            if g.transform:
                transform_str = g.transform
            if g.spread:
                spread = g.spread
            attrs.update(g.attrs)
            if g.stops:
                stops = list(g.stops)

        if not stops:
            return None
        if spread == "reflect":
            self.warn(f"gradient '{gid}' uses spreadMethod='reflect' (GVEC v1 pads endpoint stops)")
        mat = parse_transform(transform_str)
        return (kind, units, mat, attrs, stops)

    def _map_rgba(self, r: int, g: int, b: int, a: float) -> tuple[int, int, int, float]:
        """In SVG mask luminance mode, map sRGB luminance * alpha to white alpha mask."""
        if not self._mask_luminance_mode:
            return (r, g, b, a)
        lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
        return (255, 255, 255, clamp(lum * a, 0.0, 1.0))

    def _materialize_meshgradient(
        self,
        gid: str,
        alpha_mul: float,
        bbox: tuple[float, float, float, float] | None,
    ) -> str | None:
        m_stops = self.svg_meshes.get(gid)
        if not m_stops:
            return None
        self.warn(f"meshgradient '#{gid}' approximated as linear gradient")
        mapped = [self._map_rgba(r, g, b, clamp(a * alpha_mul, 0.0, 1.0)) for r, g, b, a in m_stops]
        hex_cols = [rgba_to_hex(r, g, b, a) for r, g, b, a in mapped]
        if len(hex_cols) == 1 or len(set(hex_cols)) == 1:
            return hex_cols[0]
        if len(hex_cols) > MAX_STOPS:
            step = (len(hex_cols) - 1) / (MAX_STOPS - 1)
            hex_cols = [hex_cols[int(round(i * step))] for i in range(MAX_STOPS)]
        bx0, by0, bx1, by1 = bbox if bbox is not None else (0.0, 0.0, self.canvas_w, self.canvas_h)
        if math.hypot(bx1 - bx0, by1 - by0) < 1e-5:
            return hex_cols[0]
        n_s = len(hex_cols)
        stops_t = tuple((fmt_num(i / (n_s - 1), 6), hex_cols[i]) for i in range(n_s))
        key = ("linear", fmt_num(bx0), fmt_num(by0), fmt_num(bx1), fmt_num(by1), stops_t)
        if key in self.emitted_grads:
            return f"@{self.emitted_grads[key]}"
        name = self._alloc_grad_name()
        self.emitted_grads[key] = name
        lines = [f"linear {name} {key[1]} {key[2]} {key[3]} {key[4]}"]
        for o_s, col in key[5]:
            lines.append(f"    stop {o_s} {col}")
        lines.append("end")
        self.grad_defs.extend(lines)
        return f"@{name}"

    def _materialize_gradient(
        self,
        gid: str,
        alpha_mul: float,
        bbox: tuple[float, float, float, float] | None,
        *,
        allow_nonuniform: bool = False,
    ) -> ResolvedPaint | None:
        if gid in self.svg_meshes and gid not in self.svg_grads:
            mg = self._materialize_meshgradient(gid, alpha_mul, bbox)
            return ResolvedPaint(mg) if mg is not None else None
        resolved = self._resolve_gradient(gid)
        if not resolved:
            self.warn(f"unresolved gradient reference '#{gid}'")
            return None
        kind, units, gmat, attrs, raw_stops = resolved

        # Normalize stops: sort nondecreasing, ensure first == 0 and last == 1, max 256
        norm_stops: list[tuple[float, str]] = []
        prev_off = 0.0
        for off, (r, g, b, a) in raw_stops:
            off_c = clamp(off, prev_off, 1.0)
            prev_off = off_c
            mr, mg, mb, ma = self._map_rgba(r, g, b, a * alpha_mul)
            norm_stops.append((off_c, rgba_to_hex(mr, mg, mb, ma)))

        if len(norm_stops) == 1:
            return ResolvedPaint(norm_stops[0][1])

        if norm_stops[0][0] > 0.0:
            norm_stops.insert(0, (0.0, norm_stops[0][1]))
        if norm_stops[-1][0] < 1.0:
            norm_stops.append((1.0, norm_stops[-1][1]))

        if len(norm_stops) > MAX_STOPS:
            norm_stops = norm_stops[: MAX_STOPS - 1] + [norm_stops[-1]]

        # Compute gradient coordinates
        bx0, by0, bx1, by1 = bbox if bbox is not None else (0.0, 0.0, self.canvas_w, self.canvas_h)
        bw = max(1e-4, bx1 - bx0)
        bh = max(1e-4, by1 - by0)

        def parse_gcoord(key: str, default_str: str, axis_len: float) -> float:
            raw = attrs.get(key, default_str).strip()
            if units == "objectBoundingBox":
                if raw.endswith("%"):
                    return float(raw[:-1]) * 0.01
                return float(raw)
            return parse_length(raw, ref=axis_len)

        if units == "objectBoundingBox":
            # Map [0..1] bbox space -> local space via bbox matrix
            bbox_mat: Matrix = (bw, 0.0, 0.0, bh, bx0, by0)
            eff_mat = mat_mul(bbox_mat, gmat)
        else:
            eff_mat = gmat

        stops_tuple = tuple((fmt_num(o, 6), col) for o, col in norm_stops)

        if kind == "linear":
            x1 = parse_gcoord("x1", "0%", self.canvas_w)
            y1 = parse_gcoord("y1", "0%", self.canvas_h)
            x2 = parse_gcoord("x2", "100%", self.canvas_w)
            y2 = parse_gcoord("y2", "0%", self.canvas_h)
            dx = x2 - x1
            dy = y2 - y1
            v_len2 = dx * dx + dy * dy
            det = mat_det(eff_mat)
            if v_len2 < 1e-12 or abs(det) < 1e-12:
                return ResolvedPaint(norm_stops[-1][1])
            tx1, ty1 = mat_apply(eff_mat, x1, y1)
            # True gradient normal under arbitrary affine eff_mat:
            # t(P) = ((L^-1)^T * (v / |v|^2)) . (P - M(p1)), so w = n / |n|^2 preserves exact iso-lines.
            a, b, c, d, _, _ = eff_mat
            vx = dx / v_len2
            vy = dy / v_len2
            nx = (d * vx - b * vy) / det
            ny = (-c * vx + a * vy) / det
            n_len2 = nx * nx + ny * ny
            if n_len2 < 1e-12:
                return ResolvedPaint(norm_stops[-1][1])
            tx2 = tx1 + nx / n_len2
            ty2 = ty1 + ny / n_len2
            if abs(tx2) > MAX_COORD * 0.9 or abs(ty2) > MAX_COORD * 0.9:
                tx2, ty2 = mat_apply(eff_mat, x2, y2)
            # Degenerate zero-length linear gradient -> solid last stop
            if math.hypot(tx2 - tx1, ty2 - ty1) < 1e-5:
                return ResolvedPaint(norm_stops[-1][1])
            key = ("linear", fmt_num(tx1), fmt_num(ty1), fmt_num(tx2), fmt_num(ty2), stops_tuple)
            if key in self.emitted_grads:
                return ResolvedPaint(f"@{self.emitted_grads[key]}")
            name = self._alloc_grad_name()
            self.emitted_grads[key] = name
            lines = [f"linear {name} {key[1]} {key[2]} {key[3]} {key[4]}"]
            for o_s, col in key[5]:
                lines.append(f"    stop {o_s} {col}")
            lines.append("end")
            self.grad_defs.extend(lines)
            return ResolvedPaint(f"@{name}")
        else:
            cx = parse_gcoord("cx", "50%", self.canvas_w)
            cy = parse_gcoord("cy", "50%", self.canvas_h)
            r = parse_gcoord("r", "50%", math.hypot(self.canvas_w, self.canvas_h) / math.sqrt(2.0))
            tcx, tcy = mat_apply(eff_mat, cx, cy)
            decomp = mat_radial_spd_decomp(eff_mat)
            if decomp is not None:
                (m00, m01, m10, m11), s1, s2 = decomp
                ratio = s1 / s2
                r_major = abs(r) * s1
                if (
                    allow_nonuniform
                    and ratio > 1.03
                    and (s2 / s1) >= 0.002
                    and 1e-4 <= r_major <= MAX_COORD * 0.5
                    and abs(tcx) <= MAX_COORD * 0.5
                    and abs(tcy) <= MAX_COORD * 0.5
                ):
                    a_s, b_s = fmt_num(m00, 6), fmt_num(m01, 6)
                    c_s, d_s = fmt_num(m10, 6), fmt_num(m11, 6)
                    e_s, f_s = fmt_num(tcx), fmt_num(tcy)
                    g_emitted: Matrix = (float(a_s), float(b_s), float(c_s), float(d_s), float(e_s), float(f_s))
                    inv_g = mat_invert(g_emitted)
                    if inv_g is not None and abs(mat_det(g_emitted)) >= 1e-4:
                        corners = ((bx0, by0), (bx1, by0), (bx0, by1), (bx1, by1))
                        coords_ok = True
                        for px, py in corners:
                            gx, gy = mat_apply(inv_g, px, py)
                            if abs(gx) > MAX_COORD * 0.5 or abs(gy) > MAX_COORD * 0.5:
                                coords_ok = False
                                break
                        if coords_ok:
                            if g_emitted[1] == 0.0 and g_emitted[2] == 0.0 and g_emitted[4] == 0.0 and g_emitted[5] == 0.0:
                                g_cmd = f"scale {a_s} {d_s}"
                            else:
                                g_cmd = f"matrix {a_s} {b_s} {c_s} {d_s} {e_s} {f_s}"
                            key = ("radial", "0", "0", fmt_num(r_major), stops_tuple)
                            if key in self.emitted_grads:
                                name = self.emitted_grads[key]
                            else:
                                name = self._alloc_grad_name()
                                self.emitted_grads[key] = name
                                lines = [f"radial {name} 0 0 {key[3]}"]
                                for o_s, col in key[4]:
                                    lines.append(f"    stop {o_s} {col}")
                                lines.append("end")
                                self.grad_defs.extend(lines)
                            return ResolvedPaint(f"@{name}", grad_matrix=g_emitted, grad_cmd=g_cmd)

            det = abs(mat_det(eff_mat))
            tr = abs(r) * math.sqrt(det) if det > 1e-12 else 0.0
            if tr < 1e-4:
                return ResolvedPaint(norm_stops[-1][1])
            key = ("radial", fmt_num(tcx), fmt_num(tcy), fmt_num(tr), stops_tuple)
            if key in self.emitted_grads:
                return ResolvedPaint(f"@{self.emitted_grads[key]}")
            name = self._alloc_grad_name()
            self.emitted_grads[key] = name
            lines = [f"radial {name} {key[1]} {key[2]} {key[3]}"]
            for o_s, col in key[4]:
                lines.append(f"    stop {o_s} {col}")
            lines.append("end")
            self.grad_defs.extend(lines)
            return ResolvedPaint(f"@{name}")

    def _resolve_paint(
        self,
        raw: str,
        paint_opacity: float,
        current_color: tuple[int, int, int, float],
        bbox: tuple[float, float, float, float] | None,
        *,
        allow_nonuniform: bool = False,
    ) -> ResolvedPaint:
        s = raw.strip()
        if not s or s.lower() == "none":
            return ResolvedPaint("none")

        # GTK4 GPA symbolic paint syntax: `url(#gpa:foreground) #555761`
        gpa_m = re.match(r"^url\(\s*['\"]?#gpa:([a-zA-Z0-9_-]+)['\"]?\s*\)\s*(.*)$", s)
        if gpa_m:
            gpa_role = gpa_m.group(1).lower()
            fallback = gpa_m.group(2).strip()
            if self.symbolic and gpa_role == "foreground":
                fb_rgba = parse_color_rgba(fallback, current_color) if fallback else None
                fb_a = fb_rgba[3] if fb_rgba is not None else 1.0
                eff_a = clamp(fb_a * paint_opacity, 0.0, 1.0)
                return ResolvedPaint("none") if eff_a <= 0.0 else ResolvedPaint("current", current_alpha=eff_a)
            if fallback:
                s = fallback
            else:
                if self.symbolic:
                    eff_a = clamp(paint_opacity, 0.0, 1.0)
                    return ResolvedPaint("none") if eff_a <= 0.0 else ResolvedPaint("current", current_alpha=eff_a)
                return ResolvedPaint("#000000")

        # Gradient reference `url(#id)`
        url_m = re.match(r"^url\(\s*['\"]?#([^)'\"]+)['\"]?\s*\)\s*(.*)$", s)
        if url_m:
            ref_id = url_m.group(1)
            fallback = url_m.group(2).strip()
            can_push_grad = allow_nonuniform and (len(self.state_stack) + self._block_depth < MAX_NESTING - 2)
            g = self._materialize_gradient(ref_id, paint_opacity, bbox, allow_nonuniform=can_push_grad)
            if g is not None:
                return g
            if fallback:
                s = fallback
            else:
                return ResolvedPaint("none")

        if self.symbolic and s.lower() == "currentcolor":
            eff_a = clamp(current_color[3] * paint_opacity, 0.0, 1.0)
            return ResolvedPaint("none") if eff_a <= 0.0 else ResolvedPaint("current", current_alpha=eff_a)

        rgba = parse_color_rgba(s, current_color)
        if rgba is None:
            self.warn(f"unrecognized paint value {raw!r}")
            return ResolvedPaint("none")

        r, g, b, a = rgba
        r, g, b, eff_a = self._map_rgba(r, g, b, clamp(a * paint_opacity, 0.0, 1.0))
        if eff_a <= 0.0:
            return ResolvedPaint("none")
        if not self._mask_luminance_mode and self.symbolic and (r, g, b) in SYMBOLIC_MONO_RGB:
            return ResolvedPaint("current", current_alpha=eff_a)
        return ResolvedPaint(rgba_to_hex(r, g, b, eff_a))

    # ---- State Emitter (avoids redundant state lines) ----

    def _st(self) -> DrawState:
        return self.state_stack[-1]

    def _push(self) -> None:
        self.body_lines.append("push")
        self.state_stack.append(dataclasses.replace(self.state_stack[-1]))
        self.ctm_stack.append(self.ctm_stack[-1])

    def _pop(self) -> None:
        self.body_lines.append("pop")
        self.state_stack.pop()
        self.ctm_stack.pop()

    def _canvas_bounds_in_local(self) -> tuple[float, float, float, float]:
        """Return (x, y, w, h) in current local space whose image under CTM covers the canvas [0..W]x[0..H]."""
        cur = self.ctm_stack[-1]
        if mat_is_identity(cur):
            return (0.0, 0.0, self.canvas_w, self.canvas_h)
        inv = mat_invert(cur)
        if inv is None:
            return (0.0, 0.0, self.canvas_w, self.canvas_h)
        corners = (
            mat_apply(inv, 0.0, 0.0),
            mat_apply(inv, self.canvas_w, 0.0),
            mat_apply(inv, self.canvas_w, self.canvas_h),
            mat_apply(inv, 0.0, self.canvas_h),
        )
        xs = [p[0] for p in corners]
        ys = [p[1] for p in corners]
        x0, x1 = min(xs), max(xs)
        y0, y1 = min(ys), max(ys)
        w = max(1e-3, x1 - x0)
        h = max(1e-3, y1 - y0)
        if max(abs(x0), abs(y0), abs(w), abs(h)) > MAX_COORD * 0.5:
            return (0.0, 0.0, self.canvas_w, self.canvas_h)
        return (x0, y0, w, h)

    def _count_painted_descendants(self, el: ET.Element, depth: int = 0) -> int:
        """Count visible painted leaf shapes inside container `el` (capped at 2 once >1 is established)."""
        if depth > 12:
            return 0
        count = 0
        for child in el:
            ctag = local_tag(child)
            if ctag in ("defs", "metadata", "title", "desc", "namedview", "style", "script", "filter", "clipPath", "mask", "linearGradient", "radialGradient", "meshgradient", "path-effect", "symbol"):
                continue
            css = self._merged_css(child)
            disp = css.get("display", child.attrib.get("display"))
            if disp and disp.strip().lower() == "none":
                continue
            op_s = css.get("opacity", child.attrib.get("opacity"))
            if op_s is not None and op_s.strip().lower() != "inherit":
                try:
                    if float(op_s) <= 0.0:
                        continue
                except ValueError:
                    pass
            if ctag in ("rect", "circle", "ellipse", "line", "polygon", "polyline", "path", "image"):
                vis = css.get("visibility", child.attrib.get("visibility"))
                if vis and vis.strip().lower() in ("hidden", "collapse"):
                    continue
                count += 1
            elif ctag == "use":
                href = get_href(child)
                if href and href.startswith("#") and href[1:] in self.id_map:
                    target = self.id_map[href[1:]]
                    ttag = local_tag(target)
                    if ttag in ("rect", "circle", "ellipse", "line", "polygon", "polyline", "path", "image"):
                        count += 1
                    else:
                        count += self._count_painted_descendants(target, depth + 1)
            elif ctag in ("svg", "g", "a", "switch"):
                count += self._count_painted_descendants(child, depth + 1)
            if count >= 2:
                return count
        return count

    def _set_state(
        self,
        *,
        fill: str | None = None,
        stroke: str | None = None,
        width: str | None = None,
        cap: str | None = None,
        join: str | None = None,
        miter: str | None = None,
        dash: str | None = None,
        winding: str | None = None,
        opacity: str | None = None,
        blur: str | None = None,
        blend: str | None = None,
    ) -> None:
        st = self._st()
        if fill is not None and fill != st.fill:
            self.body_lines.append(f"fill {fill}")
            st.fill = fill
        if stroke is not None and stroke != st.stroke:
            self.body_lines.append(f"stroke {stroke}")
            st.stroke = stroke
        if width is not None and width != st.width:
            self.body_lines.append(f"width {width}")
            st.width = width
        if cap is not None and cap != st.cap:
            self.body_lines.append(f"cap {cap}")
            st.cap = cap
        if join is not None and join != st.join:
            self.body_lines.append(f"join {join}")
            st.join = join
        if miter is not None and miter != st.miter:
            self.body_lines.append(f"miter {miter}")
            st.miter = miter
        if dash is not None and dash != st.dash:
            self.body_lines.append(f"dash {dash}")
            st.dash = dash
        if winding is not None and winding != st.winding:
            self.body_lines.append(f"winding {winding}")
            st.winding = winding
        if opacity is not None and opacity != st.opacity:
            self.body_lines.append(f"opacity {opacity}")
            st.opacity = opacity
        if blur is not None and blur != st.blur:
            self.body_lines.append(f"blur {blur}")
            st.blur = blur
        if blend is not None and blend != st.blend:
            self.body_lines.append(f"blend {blend}")
            st.blend = blend

    def _merged_css(self, el: ET.Element) -> dict[str, str]:
        merged: dict[str, str] = {}
        cls_attr = el.attrib.get("class")
        if cls_attr and self.css_rules:
            for cls in cls_attr.split():
                if cls in self.css_rules:
                    merged.update(self.css_rules[cls])
        merged.update(parse_inline_style(el.attrib.get("style")))
        return merged

    def _inherit_style(self, el: ET.Element, parent: SvgStyle) -> tuple[SvgStyle, float, bool]:
        st = dataclasses.replace(parent)
        css = self._merged_css(el)

        def prop(name: str) -> str | None:
            if name in css:
                return css[name]
            return el.attrib.get(name)

        disp = prop("display")
        if disp and disp.strip().lower() == "none":
            return st, 0.0, False

        vis = prop("visibility")
        if vis:
            st.visibility = vis.strip().lower()

        col = prop("color")
        if col and col.lower() != "inherit":
            c = parse_color_rgba(col, st.color)
            if c is not None:
                st.color = c

        fill = prop("fill")
        if fill is not None and fill.lower() != "inherit":
            st.fill = fill
        fo = prop("fill-opacity")
        if fo is not None and fo.lower() != "inherit":
            st.fill_opacity = clamp(float(fo), 0.0, 1.0)
        fr = prop("fill-rule")
        if fr is not None and fr.lower() in ("nonzero", "evenodd"):
            st.fill_rule = fr.lower()

        stroke = prop("stroke")
        if stroke is not None and stroke.lower() != "inherit":
            st.stroke = stroke
        so = prop("stroke-opacity")
        if so is not None and so.lower() != "inherit":
            st.stroke_opacity = clamp(float(so), 0.0, 1.0)
        sw = prop("stroke-width")
        if sw is not None and sw.lower() != "inherit":
            st.stroke_width = max(0.0, parse_length(sw, ref=self.canvas_w))
        sc = prop("stroke-linecap")
        if sc is not None and sc.lower() in ("butt", "round", "square"):
            st.stroke_linecap = sc.lower()
        sj = prop("stroke-linejoin")
        if sj is not None and sj.lower() in ("miter", "round", "bevel"):
            st.stroke_linejoin = sj.lower()
        sm = prop("stroke-miterlimit")
        if sm is not None and sm.lower() != "inherit":
            st.stroke_miterlimit = max(1.0, float(sm))
        sda = prop("stroke-dasharray")
        if sda is not None and sda.lower() != "inherit":
            st.stroke_dasharray = sda.strip()
        sdo = prop("stroke-dashoffset")
        if sdo is not None and sdo.lower() != "inherit":
            st.stroke_dashoffset = parse_length(sdo, ref=self.canvas_w)

        op_s = prop("opacity")
        elem_opacity = clamp(float(op_s), 0.0, 1.0) if (op_s is not None and op_s.lower() != "inherit") else 1.0

        ve = prop("vector-effect")
        if ve and ve.strip().lower() not in ("none", "inherit"):
            self.warn(f"element uses SVG vector-effect={ve!r} (not translated)")

        return st, elem_opacity, True

    def _format_dash(self, raw_array: str, offset: float) -> str:
        s = raw_array.strip().lower()
        if not s or s == "none":
            return "none"
        vals = [v for v in parse_number_list(s) if float(fmt_num(v)) > 0.0]
        if not vals:
            return "none"
        if len(vals) % 2 == 1:
            vals = vals + vals
        if len(vals) > MAX_DASHES:
            vals = vals[:MAX_DASHES]
        return f"{fmt_num(offset)} " + " ".join(fmt_num(v) for v in vals)

    def _collect_clip_geometry(
        self,
        el: ET.Element,
        ops_out: list[PathOp],
        cur_mat: Matrix,
        clip_rules: list[str],
        depth: int = 0,
    ) -> None:
        if depth > 8:
            return
        for child in el:
            ctag = local_tag(child)
            if ctag in ("defs", "metadata", "title", "desc", "namedview", "style", "script"):
                continue
            css = self._merged_css(child)
            disp = css.get("display", child.attrib.get("display"))
            if disp and disp.strip().lower() == "none":
                continue
            cr = css.get("clip-rule", child.attrib.get("clip-rule"))
            if cr and cr.strip().lower() in ("nonzero", "evenodd"):
                clip_rules.append(cr.strip().lower())
            t_mat = parse_transform(child.attrib.get("transform"))
            child_mat = mat_mul(cur_mat, t_mat)
            if abs(mat_det(child_mat)) < 1e-12:
                continue

            if ctag in ("g", "a", "switch"):
                self._collect_clip_geometry(child, ops_out, child_mat, clip_rules, depth + 1)
            elif ctag == "path":
                d = child.attrib.get("d", "")
                if d.strip():
                    ops, _ = parse_svg_path_ops(d)
                    if ops:
                        ops_out.extend(transform_path_ops(ops, child_mat))
            elif ctag == "rect":
                x = parse_length(child.attrib.get("x"), self.canvas_w)
                y = parse_length(child.attrib.get("y"), self.canvas_h)
                w = parse_length(child.attrib.get("width"), self.canvas_w)
                h = parse_length(child.attrib.get("height"), self.canvas_h)
                if w > 1e-5 and h > 1e-5:
                    rx_raw = child.attrib.get("rx")
                    ry_raw = child.attrib.get("ry")
                    rx = parse_length(rx_raw, self.canvas_w) if rx_raw is not None else None
                    ry = parse_length(ry_raw, self.canvas_h) if ry_raw is not None else None
                    if rx is None and ry is None:
                        rx = ry = 0.0
                    elif rx is None:
                        rx = ry
                    elif ry is None:
                        ry = rx
                    assert rx is not None and ry is not None
                    ops = rect_to_path_ops(x, y, w, h, rx, ry)
                    ops_out.extend(transform_path_ops(ops, child_mat))
            elif ctag == "circle":
                cx = parse_length(child.attrib.get("cx"), self.canvas_w)
                cy = parse_length(child.attrib.get("cy"), self.canvas_h)
                r = parse_length(child.attrib.get("r"), self.canvas_w)
                if r > 1e-5:
                    ops_out.extend(transform_path_ops(ellipse_to_path_ops(cx, cy, r, r), child_mat))
            elif ctag == "ellipse":
                cx = parse_length(child.attrib.get("cx"), self.canvas_w)
                cy = parse_length(child.attrib.get("cy"), self.canvas_h)
                rx = parse_length(child.attrib.get("rx"), self.canvas_w)
                ry = parse_length(child.attrib.get("ry"), self.canvas_h)
                if rx > 1e-5 and ry > 1e-5:
                    ops_out.extend(transform_path_ops(ellipse_to_path_ops(cx, cy, rx, ry), child_mat))
            elif ctag in ("polygon", "polyline"):
                nums = parse_number_list(child.attrib.get("points", ""))
                pts = [(nums[i], nums[i + 1]) for i in range(0, len(nums) - 1, 2)]
                if len(pts) >= 2:
                    ops: list[PathOp] = [("move", pts[0][0], pts[0][1])]
                    for px, py in pts[1:]:
                        ops.append(("line", px, py))
                    ops.append(("close",))
                    ops_out.extend(transform_path_ops(ops, child_mat))
            elif ctag == "use":
                href = get_href(child)
                if href and href.startswith("#") and href[1:] in self.id_map:
                    ux = parse_length(child.attrib.get("x"), self.canvas_w)
                    uy = parse_length(child.attrib.get("y"), self.canvas_h)
                    use_mat = mat_mul(child_mat, (1.0, 0.0, 0.0, 1.0, ux, uy)) if (abs(ux) > 1e-6 or abs(uy) > 1e-6) else child_mat
                    wrapper = ET.Element("g")
                    wrapper.append(self.id_map[href[1:]])
                    self._collect_clip_geometry(wrapper, ops_out, use_mat, clip_rules, depth + 1)

    def _emit_clip_open(self, clip_id: str) -> bool:
        clip_el = self.clip_paths.get(clip_id)
        if clip_el is None:
            self.warn(f"unresolved clip-path '#{clip_id}'")
            return False
        clip_mat = parse_transform(clip_el.attrib.get("transform"))
        if abs(mat_det(clip_mat)) < 1e-12:
            return False
        clip_rules: list[str] = []
        css = self._merged_css(clip_el)
        cr = css.get("clip-rule", clip_el.attrib.get("clip-rule"))
        if cr and cr.strip().lower() in ("nonzero", "evenodd"):
            clip_rules.append(cr.strip().lower())
        ops: list[PathOp] = []
        self._collect_clip_geometry(clip_el, ops, clip_mat, clip_rules)
        path_lines = format_path_ops(ops)
        if not path_lines:
            self.warn(f"clip-path '#{clip_id}' has no supported path geometry")
            return False
        rule = "evenodd" if "evenodd" in clip_rules else "nonzero"
        self.body_lines.append(f"clip {rule}")
        for ln in path_lines:
            self.body_lines.append(f"    {ln}")
        self.body_lines.append("end")
        return True

    def _emit_shape_with_style(
        self,
        style: SvgStyle,
        elem_opacity: float,
        bbox: tuple[float, float, float, float] | None,
        emit_geom_fn,
    ) -> None:
        if style.visibility != "visible" or elem_opacity <= 0.0:
            return
        fill_res = self._resolve_paint(style.fill, style.fill_opacity, style.color, bbox, allow_nonuniform=True)
        stroke_res = ResolvedPaint("none")
        stroke_w_str = fmt_num(style.stroke_width) if style.stroke_width > 1e-6 else "0"
        if float(stroke_w_str) > 0.0:
            stroke_res = self._resolve_paint(style.stroke, style.stroke_opacity, style.color, bbox, allow_nonuniform=False)
        if fill_res.paint == "none" and stroke_res.paint == "none":
            return

        # For symbolic `current` paint, fold its effective alpha (rgba[3] * paint_opacity) into element opacity
        fill_op = clamp(elem_opacity * (fill_res.current_alpha if fill_res.paint == "current" else 1.0), 0.0, 1.0)
        stroke_op = clamp(elem_opacity * (stroke_res.current_alpha if stroke_res.paint == "current" else 1.0), 0.0, 1.0)
        if fill_res.paint != "none" and fill_op <= 0.0:
            fill_res = ResolvedPaint("none")
        if stroke_res.paint != "none" and stroke_op <= 0.0:
            stroke_res = ResolvedPaint("none")
        if fill_res.paint == "none" and stroke_res.paint == "none":
            return

        def emit_fill_pass() -> None:
            if fill_res.grad_matrix is not None:
                inv_g = mat_invert(fill_res.grad_matrix)
                assert inv_g is not None and fill_res.grad_cmd is not None
                self._push()
                self.body_lines.append(fill_res.grad_cmd)
                self.ctm_stack[-1] = mat_mul(self.ctm_stack[-1], fill_res.grad_matrix)
                self._set_state(
                    fill=fill_res.paint,
                    stroke="none",
                    winding=style.fill_rule,
                    opacity=fmt_num(fill_op),
                )
                emit_geom_fn(inv_g)
                self._pop()
            else:
                self._set_state(
                    fill=fill_res.paint,
                    stroke="none",
                    winding=style.fill_rule,
                    opacity=fmt_num(fill_op),
                )
                emit_geom_fn(None)

        def emit_stroke_pass() -> None:
            self._set_state(
                fill="none",
                stroke=stroke_res.paint,
                width=stroke_w_str,
                cap=style.stroke_linecap,
                join=style.stroke_linejoin,
                miter=fmt_num(style.stroke_miterlimit),
                dash=self._format_dash(style.stroke_dasharray, style.stroke_dashoffset),
                opacity=fmt_num(stroke_op),
            )
            emit_geom_fn(None)

        # Non-uniform elliptical radial fill uses a pushed gradient CTM; always separate from stroke
        if fill_res.grad_matrix is not None:
            emit_fill_pass()
            if stroke_res.paint != "none":
                emit_stroke_pass()
            return

        # If both fill and stroke are present with differing `current` opacities, split passes
        if fill_res.paint != "none" and stroke_res.paint != "none" and abs(fill_op - stroke_op) > 1e-4:
            emit_fill_pass()
            emit_stroke_pass()
            return

        eff_opacity = fill_op if fill_res.paint != "none" else stroke_op
        kwargs: dict[str, str | None] = {
            "fill": fill_res.paint,
            "stroke": stroke_res.paint,
            "opacity": fmt_num(eff_opacity),
        }
        if fill_res.paint != "none":
            kwargs["winding"] = style.fill_rule
        if stroke_res.paint != "none":
            kwargs["width"] = stroke_w_str
            kwargs["cap"] = style.stroke_linecap
            kwargs["join"] = style.stroke_linejoin
            kwargs["miter"] = fmt_num(style.stroke_miterlimit)
            kwargs["dash"] = self._format_dash(style.stroke_dasharray, style.stroke_dashoffset)
        self._set_state(**kwargs)
        emit_geom_fn(None)

    def _emit_embedded_image(self, el: ET.Element, elem_opacity: float) -> None:
        href = get_href(el) or ""
        m = re.match(r"^data:image/png;base64,(.+)$", href.strip(), flags=re.S | re.I)
        if not m:
            self.warn("unsupported SVG <image> (not an embedded base64 PNG) skipped")
            return
        b64_clean = re.sub(r"\s+", "", m.group(1))
        try:
            png_bytes = base64.b64decode(b64_clean, validate=True)
            validate_png_bytes(png_bytes)
        except Exception as exc:
            self.warn(f"invalid embedded PNG in <image> skipped ({exc})")
            return

        x = parse_length(el.attrib.get("x"), self.canvas_w)
        y = parse_length(el.attrib.get("y"), self.canvas_h)
        w = parse_length(el.attrib.get("width"), self.canvas_w)
        h = parse_length(el.attrib.get("height"), self.canvas_h)
        if w <= 1e-5 or h <= 1e-5:
            return

        rname = self.emitted_rasters.get(png_bytes)
        if rname is None:
            rname = self._alloc_raster_name()
            self.emitted_rasters[png_bytes] = rname
            encoded = base64.b64encode(png_bytes).decode("ascii")
            self.raster_defs.append(f"raster {rname} png")
            for pos in range(0, len(encoded), 76):
                self.raster_defs.append(f"    {encoded[pos : pos + 76]}")
            self.raster_defs.append("end")

        self._set_state(opacity=fmt_num(elem_opacity))
        self.body_lines.append(f"image @{rname} {fmt_num(x)} {fmt_num(y)} {fmt_num(w)} {fmt_num(h)}")

    def _visit(
        self,
        el: ET.Element,
        parent_style: SvgStyle,
        group_opacity: float,
        depth: int,
        *,
        allow_symbol: bool = False,
        skip_mask: bool = False,
    ) -> None:
        tag = local_tag(el)
        if tag in ("defs", "metadata", "title", "desc", "namedview", "style", "script", "filter", "clipPath", "mask", "linearGradient", "radialGradient", "meshgradient", "path-effect"):
            return
        if tag == "symbol" and not allow_symbol:
            return
        if tag in ("text", "flowRoot"):
            self.warn(f"unsupported SVG element <{tag}> skipped")
            return

        style, local_op, visible = self._inherit_style(el, parent_style)
        if not visible:
            return
        eff_op = clamp(group_opacity * local_op, 0.0, 1.0)
        if eff_op <= 0.0:
            return

        css = self._merged_css(el)

        def elem_prop(name: str) -> str | None:
            if name in css:
                return css[name]
            return el.attrib.get(name)

        # Handle SVG <mask> via Spec 13 §9 `mask X Y W H ... content ... end`
        if not skip_mask:
            mask_raw = elem_prop("mask")
            if mask_raw and mask_raw.strip().lower() != "none":
                mm = re.match(r"^url\(\s*['\"]?#([^)'\"]+)['\"]?\s*\)$", mask_raw.strip())
                mask_id = mm.group(1) if mm else None
                if mask_id and mask_id in self.svg_masks and mask_id not in self._active_masks:
                    if len(self.state_stack) + self._block_depth < MAX_NESTING - 4:
                        mask_el = self.svg_masks[mask_id]
                        self._active_masks.add(mask_id)
                        self._block_depth += 1
                        prev_lum = self._mask_luminance_mode
                        mx, my, mw, mh = self._canvas_bounds_in_local()
                        self.body_lines.append(f"mask {fmt_num(mx)} {fmt_num(my)} {fmt_num(mw)} {fmt_num(mh)}")
                        # Match vector_parse.asm: mask and content blocks inherit a copy of parent DrawState & CTM
                        self.state_stack.append(dataclasses.replace(self.state_stack[-1]))
                        self.ctm_stack.append(self.ctm_stack[-1])
                        self._mask_luminance_mode = True
                        try:
                            for mchild in mask_el:
                                self._visit(mchild, SvgStyle(), 1.0, depth + 1)
                        finally:
                            self._mask_luminance_mode = prev_lum
                            self.state_stack.pop()
                            self.ctm_stack.pop()
                        self.body_lines.append("content")
                        self.state_stack.append(dataclasses.replace(self.state_stack[-1]))
                        self.ctm_stack.append(self.ctm_stack[-1])
                        try:
                            self._visit(el, parent_style, group_opacity, depth, allow_symbol=allow_symbol, skip_mask=True)
                        finally:
                            self.state_stack.pop()
                            self.ctm_stack.pop()
                            self.body_lines.append("end")
                            self._block_depth -= 1
                            self._active_masks.discard(mask_id)
                        return
                    else:
                        self.warn(f"nesting depth limit prevented translating mask '#{mask_id}'")
                else:
                    self.warn(f"element uses unresolved/unsupported SVG mask={mask_raw!r} (not translated)")

        t_mat = parse_transform(el.attrib.get("transform"))
        if abs(mat_det(t_mat)) < 1e-12:
            return  # Singular transform has zero area
        t_cmd = emit_transform_cmd(t_mat)

        clip_raw = elem_prop("clip-path") or ""
        clip_id = None
        if clip_raw and clip_raw.strip().lower() != "none":
            cm = re.match(r"^url\(\s*['\"]?#([^)'\"]+)['\"]?\s*\)$", clip_raw.strip())
            if cm:
                clip_id = cm.group(1)

        # Handle SVG <filter> -> Spec 13 §9 `blur R` for pure feGaussianBlur
        blur_val: str | None = None
        filt_raw = elem_prop("filter")
        if filt_raw and filt_raw.strip().lower() != "none":
            fm = re.match(r"^url\(\s*['\"]?#([^)'\"]+)['\"]?\s*\)$", filt_raw.strip())
            fid = fm.group(1) if fm else None
            if fid and fid in self.svg_filters and self.svg_filters[fid] is not None:
                r_blur = self.svg_filters[fid]
                assert r_blur is not None
                if r_blur > 1e-4:
                    blur_val = fmt_num(r_blur)
            else:
                self.warn(f"element uses unsupported SVG filter={filt_raw!r} (not translated)")

        # Handle CSS mix-blend-mode -> Spec 13 §9 `blend MODE`
        blend_val: str | None = None
        bm_raw = elem_prop("mix-blend-mode")
        if bm_raw:
            bm = bm_raw.strip().lower()
            if bm in ("multiply", "screen"):
                blend_val = bm
            elif bm not in ("normal", "inherit"):
                self.warn(f"element uses unsupported mix-blend-mode={bm_raw!r} (not translated)")

        # Emit an isolated GVEC `layer` for multi-child translucent <g> to avoid overlap double-darkening
        alpha_s = fmt_num(eff_op)
        use_group_layer = (
            tag == "g"
            and 0.0 < float(alpha_s) < 1.0
            and self._count_painted_descendants(el) > 1
            and (len(self.state_stack) + self._block_depth < MAX_NESTING - 4)
        )

        # When <g> needs a layer and has no clip/blur/blend, wrap directly in `layer` (no extra push needed)
        if use_group_layer and clip_id is None and blur_val is None and blend_val is None:
            lx, ly, lw, lh = self._canvas_bounds_in_local()
            self._block_depth += 1
            self.body_lines.append(f"layer {fmt_num(lx)} {fmt_num(ly)} {fmt_num(lw)} {fmt_num(lh)} {alpha_s}")
            self.state_stack.append(dataclasses.replace(self.state_stack[-1]))
            self.ctm_stack.append(self.ctm_stack[-1])
            try:
                if t_cmd is not None:
                    self.body_lines.append(t_cmd)
                    self.ctm_stack[-1] = mat_mul(self.ctm_stack[-1], t_mat)
                for child in el:
                    self._visit(child, style, 1.0, depth + 1)
            finally:
                self.state_stack.pop()
                self.ctm_stack.pop()
                self.body_lines.append("end")
                self._block_depth -= 1
            return

        need_push = (t_cmd is not None) or (clip_id is not None) or (blur_val is not None) or (blend_val is not None)
        if need_push:
            if len(self.state_stack) + self._block_depth >= MAX_NESTING - 2:
                self.warn("nesting depth approached GVEC limit; flattening subtree")
                need_push = False
            else:
                self._push()
                if t_cmd is not None:
                    self.body_lines.append(t_cmd)
                    self.ctm_stack[-1] = mat_mul(self.ctm_stack[-1], t_mat)
                if blur_val is not None:
                    self._set_state(blur=blur_val)
                if blend_val is not None:
                    self._set_state(blend=blend_val)

        did_clip = False
        if clip_id is not None:
            did_clip = self._emit_clip_open(clip_id)

        try:
            if tag in ("svg", "g", "a", "switch", "symbol"):
                if use_group_layer and (len(self.state_stack) + self._block_depth < MAX_NESTING - 4):
                    lx, ly, lw, lh = self._canvas_bounds_in_local()
                    self._block_depth += 1
                    self.body_lines.append(f"layer {fmt_num(lx)} {fmt_num(ly)} {fmt_num(lw)} {fmt_num(lh)} {alpha_s}")
                    self.state_stack.append(dataclasses.replace(self.state_stack[-1]))
                    self.ctm_stack.append(self.ctm_stack[-1])
                    try:
                        for child in el:
                            self._visit(child, style, 1.0, depth + 1)
                    finally:
                        self.state_stack.pop()
                        self.ctm_stack.pop()
                        self.body_lines.append("end")
                        self._block_depth -= 1
                else:
                    for child in el:
                        self._visit(child, style, eff_op, depth + 1)
            elif tag == "image":
                if style.visibility == "visible":
                    self._emit_embedded_image(el, eff_op)
            elif tag == "use":
                href = get_href(el)
                if href and href.startswith("#") and href[1:] in self.id_map and depth < 16:
                    ux = parse_length(el.attrib.get("x"), self.canvas_w)
                    uy = parse_length(el.attrib.get("y"), self.canvas_h)
                    target = self.id_map[href[1:]]
                    is_sym_target = local_tag(target) == "symbol"
                    if abs(ux) > 1e-6 or abs(uy) > 1e-6:
                        self._push()
                        self.body_lines.append(f"translate {fmt_num(ux)} {fmt_num(uy)}")
                        self.ctm_stack[-1] = mat_mul(self.ctm_stack[-1], (1.0, 0.0, 0.0, 1.0, ux, uy))
                        self._visit(target, style, eff_op, depth + 1, allow_symbol=is_sym_target)
                        self._pop()
                    else:
                        self._visit(target, style, eff_op, depth + 1, allow_symbol=is_sym_target)
            elif tag == "rect":
                x = parse_length(el.attrib.get("x"), self.canvas_w)
                y = parse_length(el.attrib.get("y"), self.canvas_h)
                w = parse_length(el.attrib.get("width"), self.canvas_w)
                h = parse_length(el.attrib.get("height"), self.canvas_h)
                if w <= 1e-5 or h <= 1e-5:
                    return
                rx_raw = el.attrib.get("rx")
                ry_raw = el.attrib.get("ry")
                rx = parse_length(rx_raw, self.canvas_w) if rx_raw is not None else None
                ry = parse_length(ry_raw, self.canvas_h) if ry_raw is not None else None
                if rx is None and ry is None:
                    rx = ry = 0.0
                elif rx is None:
                    rx = ry
                elif ry is None:
                    ry = rx
                assert rx is not None and ry is not None
                rx = clamp(rx, 0.0, w * 0.5)
                ry = clamp(ry, 0.0, h * 0.5)
                bbox = (x, y, x + w, y + h)
                w_s, h_s = fmt_num(w), fmt_num(h)
                if float(w_s) <= 0.0 or float(h_s) <= 0.0:
                    return

                def emit_rect(inv_m: Matrix | None) -> None:
                    if inv_m is None:
                        if rx <= 1e-5 or ry <= 1e-5:
                            self.body_lines.append(f"rect {fmt_num(x)} {fmt_num(y)} {w_s} {h_s}")
                        elif abs(rx - ry) <= 1e-4:
                            r_max = min(float(w_s), float(h_s)) * 0.5
                            r = min(rx, ry, r_max)
                            r_s = fmt_num(r)
                            if float(r_s) > r_max:
                                r_s = fmt_num(math.floor(r_max * 10000.0) / 10000.0)
                            self.body_lines.append(f"roundrect {fmt_num(x)} {fmt_num(y)} {w_s} {h_s} {r_s}")
                        else:
                            p_lines = format_path_ops(rect_to_path_ops(x, y, w, h, rx, ry))
                            self.body_lines.append("path")
                            for ln in p_lines:
                                self.body_lines.append(f"    {ln}")
                            self.body_lines.append("end")
                    elif (rx <= 1e-5 or ry <= 1e-5) and abs(inv_m[1]) < 1e-9 and abs(inv_m[2]) < 1e-9 and inv_m[0] > 0 and inv_m[3] > 0:
                        nx, ny = mat_apply(inv_m, x, y)
                        nw, nh = w * inv_m[0], h * inv_m[3]
                        self.body_lines.append(f"rect {fmt_num(nx)} {fmt_num(ny)} {fmt_num(nw)} {fmt_num(nh)}")
                    else:
                        p_lines = format_path_ops(transform_path_ops(rect_to_path_ops(x, y, w, h, rx, ry), inv_m))
                        self.body_lines.append("path")
                        for ln in p_lines:
                            self.body_lines.append(f"    {ln}")
                        self.body_lines.append("end")

                self._emit_shape_with_style(style, eff_op, bbox, emit_rect)
            elif tag == "circle":
                cx = parse_length(el.attrib.get("cx"), self.canvas_w)
                cy = parse_length(el.attrib.get("cy"), self.canvas_h)
                r = parse_length(el.attrib.get("r"), self.canvas_w)
                if r <= 1e-5:
                    return
                bbox = (cx - r, cy - r, cx + r, cy + r)

                def emit_circle(inv_m: Matrix | None) -> None:
                    if inv_m is None:
                        self.body_lines.append(f"circle {fmt_num(cx)} {fmt_num(cy)} {fmt_num(r)}")
                    elif abs(inv_m[1]) < 1e-9 and abs(inv_m[2]) < 1e-9 and inv_m[0] > 0 and inv_m[3] > 0:
                        ncx, ncy = mat_apply(inv_m, cx, cy)
                        nrx, nry = r * inv_m[0], r * inv_m[3]
                        if abs(nrx - nry) <= 1e-4:
                            self.body_lines.append(f"circle {fmt_num(ncx)} {fmt_num(ncy)} {fmt_num(nrx)}")
                        else:
                            self.body_lines.append(f"ellipse {fmt_num(ncx)} {fmt_num(ncy)} {fmt_num(nrx)} {fmt_num(nry)}")
                    else:
                        p_lines = format_path_ops(transform_path_ops(ellipse_to_path_ops(cx, cy, r, r), inv_m))
                        self.body_lines.append("path")
                        for ln in p_lines:
                            self.body_lines.append(f"    {ln}")
                        self.body_lines.append("end")

                self._emit_shape_with_style(style, eff_op, bbox, emit_circle)
            elif tag == "ellipse":
                cx = parse_length(el.attrib.get("cx"), self.canvas_w)
                cy = parse_length(el.attrib.get("cy"), self.canvas_h)
                rx = parse_length(el.attrib.get("rx"), self.canvas_w)
                ry = parse_length(el.attrib.get("ry"), self.canvas_h)
                if rx <= 1e-5 or ry <= 1e-5:
                    return
                bbox = (cx - rx, cy - ry, cx + rx, cy + ry)

                def emit_ellipse(inv_m: Matrix | None) -> None:
                    if inv_m is None:
                        self.body_lines.append(f"ellipse {fmt_num(cx)} {fmt_num(cy)} {fmt_num(rx)} {fmt_num(ry)}")
                    elif abs(inv_m[1]) < 1e-9 and abs(inv_m[2]) < 1e-9 and inv_m[0] > 0 and inv_m[3] > 0:
                        ncx, ncy = mat_apply(inv_m, cx, cy)
                        nrx, nry = rx * inv_m[0], ry * inv_m[3]
                        if abs(nrx - nry) <= 1e-4:
                            self.body_lines.append(f"circle {fmt_num(ncx)} {fmt_num(ncy)} {fmt_num(nrx)}")
                        else:
                            self.body_lines.append(f"ellipse {fmt_num(ncx)} {fmt_num(ncy)} {fmt_num(nrx)} {fmt_num(nry)}")
                    else:
                        p_lines = format_path_ops(transform_path_ops(ellipse_to_path_ops(cx, cy, rx, ry), inv_m))
                        self.body_lines.append("path")
                        for ln in p_lines:
                            self.body_lines.append(f"    {ln}")
                        self.body_lines.append("end")

                self._emit_shape_with_style(style, eff_op, bbox, emit_ellipse)
            elif tag == "line":
                x1 = parse_length(el.attrib.get("x1"), self.canvas_w)
                y1 = parse_length(el.attrib.get("y1"), self.canvas_h)
                x2 = parse_length(el.attrib.get("x2"), self.canvas_w)
                y2 = parse_length(el.attrib.get("y2"), self.canvas_h)
                bbox = (min(x1, x2), min(y1, y2), max(x1, x2), max(y1, y2))

                def emit_line(inv_m: Matrix | None) -> None:
                    p1 = mat_apply(inv_m, x1, y1) if inv_m is not None else (x1, y1)
                    p2 = mat_apply(inv_m, x2, y2) if inv_m is not None else (x2, y2)
                    self.body_lines.append("path")
                    self.body_lines.append(f"    move {fmt_num(p1[0])} {fmt_num(p1[1])}")
                    self.body_lines.append(f"    line {fmt_num(p2[0])} {fmt_num(p2[1])}")
                    self.body_lines.append("end")

                self._emit_shape_with_style(style, eff_op, bbox, emit_line)
            elif tag in ("polygon", "polyline"):
                nums = parse_number_list(el.attrib.get("points", ""))
                pts = [(nums[i], nums[i + 1]) for i in range(0, len(nums) - 1, 2)]
                if len(pts) < 2:
                    return
                xs = [p[0] for p in pts]
                ys = [p[1] for p in pts]
                bbox = (min(xs), min(ys), max(xs), max(ys))

                def emit_poly(inv_m: Matrix | None) -> None:
                    use_pts = [mat_apply(inv_m, px, py) for px, py in pts] if inv_m is not None else pts
                    if tag == "polygon" and len(use_pts) >= 3:
                        coords = " ".join(f"{fmt_num(px)} {fmt_num(py)}" for px, py in use_pts)
                        self.body_lines.append(f"polygon {coords}")
                    else:
                        self.body_lines.append("path")
                        self.body_lines.append(f"    move {fmt_num(use_pts[0][0])} {fmt_num(use_pts[0][1])}")
                        for px, py in use_pts[1:]:
                            self.body_lines.append(f"    line {fmt_num(px)} {fmt_num(py)}")
                        if tag == "polygon":
                            self.body_lines.append("    close")
                        self.body_lines.append("end")

                self._emit_shape_with_style(style, eff_op, bbox, emit_poly)
            elif tag == "path":
                d = el.attrib.get("d", "")
                if not d.strip():
                    return
                ops, bbox = parse_svg_path_ops(d)
                if not ops:
                    return

                def emit_path(inv_m: Matrix | None) -> None:
                    use_ops = transform_path_ops(ops, inv_m) if inv_m is not None else ops
                    p_lines = format_path_ops(use_ops)
                    if not p_lines:
                        return
                    self.body_lines.append("path")
                    for ln in p_lines:
                        self.body_lines.append(f"    {ln}")
                    self.body_lines.append("end")

                self._emit_shape_with_style(style, eff_op, bbox, emit_path)
            else:
                self.warn(f"ignored unknown SVG element <{tag}>")
        finally:
            if did_clip:
                self.body_lines.append("unclip")
            if need_push:
                self._pop()

    def convert_frame_body(self, svg_text: str) -> tuple[float, float, list[str]]:
        """Convert an SVG document into (canvas_w, canvas_h, body_lines), populating grad_defs/raster_defs."""
        root = ET.fromstring(svg_text)
        if local_tag(root) != "svg":
            raise ValueError(f"Expected <svg> root element, got <{local_tag(root)}>")

        vb_raw = root.attrib.get("viewBox")
        vb = parse_number_list(vb_raw) if vb_raw else []
        w_raw = root.attrib.get("width")
        h_raw = root.attrib.get("height")

        if w_raw and not w_raw.strip().endswith("%"):
            self.canvas_w = parse_length(w_raw)
        elif len(vb) == 4:
            self.canvas_w = vb[2]
        if h_raw and not h_raw.strip().endswith("%"):
            self.canvas_h = parse_length(h_raw)
        elif len(vb) == 4:
            self.canvas_h = vb[3]

        if self.canvas_w <= 0 or self.canvas_h <= 0:
            raise ValueError(f"Invalid SVG dimensions: {self.canvas_w}x{self.canvas_h}")

        self._collect_defs(root)

        # Apply viewBox transform if it differs from (0, 0, canvas_w, canvas_h)
        vb_push = False
        if len(vb) == 4 and vb[2] > 0 and vb[3] > 0:
            vx, vy, vw, vh = vb
            sx = self.canvas_w / vw
            sy = self.canvas_h / vh
            if abs(vx) > 1e-5 or abs(vy) > 1e-5 or abs(sx - 1.0) > 1e-5 or abs(sy - 1.0) > 1e-5:
                self._push()
                vb_push = True
                if abs(sx - 1.0) > 1e-5 or abs(sy - 1.0) > 1e-5:
                    self.body_lines.append(f"scale {fmt_num(sx, 6)} {fmt_num(sy, 6)}")
                    self.ctm_stack[-1] = mat_mul(self.ctm_stack[-1], (sx, 0.0, 0.0, sy, 0.0, 0.0))
                if abs(vx) > 1e-5 or abs(vy) > 1e-5:
                    self.body_lines.append(f"translate {fmt_num(-vx)} {fmt_num(-vy)}")
                    self.ctm_stack[-1] = mat_mul(self.ctm_stack[-1], (1.0, 0.0, 0.0, 1.0, -vx, -vy))

        root_style, root_op, visible = self._inherit_style(root, SvgStyle())
        if visible and root_op > 0.0:
            for child in root:
                self._visit(child, root_style, root_op, 0)

        if vb_push:
            self._pop()

        # Trim empty push/pop pairs produced by invisible/degenerate groups
        cleaned = self._prune_empty_pushes(self.body_lines)
        return self.canvas_w, self.canvas_h, cleaned

    def convert(self, svg_text: str, *, hotspot: tuple[float, float] | None = None) -> str:
        cw, ch, cleaned = self.convert_frame_body(svg_text)

        out_lines = [
            "gvec 1",
            f"canvas {fmt_num(cw)} {fmt_num(ch)}",
        ]
        if hotspot is not None:
            out_lines.append(f"hotspot {fmt_num(hotspot[0])} {fmt_num(hotspot[1])}")
        if self.grad_defs:
            out_lines.append("")
            out_lines.extend(self.grad_defs)
        if self.raster_defs:
            out_lines.append("")
            out_lines.extend(self.raster_defs)
        if cleaned:
            out_lines.append("")
            out_lines.extend(cleaned)
        return "\n".join(out_lines) + "\n"

    @staticmethod
    def _prune_empty_pushes(lines: list[str]) -> list[str]:
        """Remove push/pop blocks that contain no draw commands (only state/transforms)."""
        changed = True
        cur = list(lines)
        while changed:
            changed = False
            out: list[str] = []
            i = 0
            while i < len(cur):
                if cur[i] == "push":
                    # Find matching pop without inner push/draw
                    j = i + 1
                    has_draw = False
                    depth = 1
                    while j < len(cur) and depth > 0:
                        tok = cur[j].strip().split()[0] if cur[j].strip() else ""
                        if tok == "push":
                            depth += 1
                        elif tok == "pop":
                            depth -= 1
                            if depth == 0:
                                break
                        elif tok in ("rect", "roundrect", "circle", "ellipse", "polygon", "path", "squircle", "draw", "image", "mask", "layer"):
                            has_draw = True
                        j += 1
                    if depth == 0 and not has_draw:
                        i = j + 1
                        changed = True
                        continue
                out.append(cur[i])
                i += 1
            cur = out
        return cur


# ---- Strict GVEC v1 Validator (Spec 13) ----

@dataclasses.dataclass
class GvecInfo:
    canvas_w: float
    canvas_h: float
    gradients: int
    shapes: int
    path_segments: int
    uses_current: bool
    rasters: int = 0
    hotspot: tuple[float, float] | None = None
    loop: str | None = None
    duration_ms: int | None = None
    frames: int = 0
    total_frame_ms: int = 0
    uses_continuous_anim: bool = False


def _strip_comment(line: str) -> str:
    tokens = line.split()
    out = []
    for tok in tokens:
        if tok.startswith("//"):
            break
        out.append(tok)
    return " ".join(out)


def _check_num(tok: str, lineno: int) -> float:
    if not NUMBER_RE.match(tok):
        raise ValueError(f"line {lineno}: invalid GVEC number {tok!r}")
    v = float(tok)
    if abs(v) > MAX_COORD:
        raise ValueError(f"line {lineno}: number out of range {tok!r}")
    return v


def _check_int(tok: str, lineno: int, lo: int, hi: int, label: str) -> int:
    if not INT_RE.match(tok):
        raise ValueError(f"line {lineno}: invalid {label} integer {tok!r}")
    v = int(tok)
    if not (lo <= v <= hi):
        raise ValueError(f"line {lineno}: {label} out of [{lo},{hi}]: {v}")
    return v


def _check_paint(tok: str, defined_grads: set[str], lineno: int) -> bool:
    """Validate paint token; returns True if paint is `current`."""
    if tok == "none":
        return False
    if tok == "current":
        return True
    if tok.startswith("@"):
        name = tok[1:]
        if not IDENT_RE.match(name) or name not in defined_grads:
            raise ValueError(f"line {lineno}: undefined gradient reference {tok!r}")
        return False
    if COLOR_RE.match(tok):
        return False
    raise ValueError(f"line {lineno}: invalid paint token {tok!r}")


def validate_gvec(text: str) -> GvecInfo:
    """Strictly validate GVEC v1 text against docs/spec/13-gvec-vector-format.md."""
    raw_bytes = text.encode("utf-8")
    if raw_bytes.startswith(b"\xEF\xBB\xBF"):
        raise ValueError("UTF-8 BOM is not permitted in GVEC v1")
    if b"\r" in raw_bytes.replace(b"\r\n", b""):
        raise ValueError("bare CR is not permitted in GVEC v1")

    lines = text.splitlines()
    idx = 0
    n = len(lines)

    def next_tokens() -> tuple[int, list[str]] | None:
        nonlocal idx
        while idx < n:
            lineno = idx + 1
            raw = lines[idx]
            idx += 1
            stripped = _strip_comment(raw)
            if stripped:
                return lineno, stripped.split()
        return None

    first = next_tokens()
    if first is None or first[1] != ["gvec", "1"]:
        raise ValueError("file must begin with 'gvec 1'")

    second = next_tokens()
    if second is None or len(second[1]) != 3 or second[1][0] != "canvas":
        raise ValueError("second logical line must be 'canvas W H'")
    cw = _check_num(second[1][1], second[0])
    ch = _check_num(second[1][2], second[0])
    if not (0.0 < cw <= MAX_CANVAS and 0.0 < ch <= MAX_CANVAS):
        raise ValueError(f"line {second[0]}: invalid canvas dimensions {cw}x{ch}")

    defined_names: set[str] = set()
    defined_grads: set[str] = set()
    defined_blocks: set[str] = set()
    defined_rasters: set[str] = set()

    shapes = 0
    path_segments = 0
    uses_current = False
    cumulative_raster_pixels = 0
    hotspot_xy: tuple[float, float] | None = None
    loop_mode: str | None = None
    duration_ms: int | None = None
    frame_count = 0
    total_frame_ms = 0
    uses_continuous_anim = False

    def validate_path_block(start_lineno: int) -> int:
        segs = 0
        started = False
        closed = False
        while True:
            item = next_tokens()
            if item is None:
                raise ValueError(f"line {start_lineno}: unterminated path/clip block")
            ln, t = item
            op = t[0]
            if op == "end":
                if len(t) != 1:
                    raise ValueError(f"line {ln}: unexpected arguments after 'end'")
                if not started:
                    raise ValueError(f"line {ln}: empty path block")
                return segs
            if op in ("move", "M", "m"):
                if len(t) != 3:
                    raise ValueError(f"line {ln}: {op} expects 2 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                started = True
                closed = False
            elif op in ("close", "Z", "z"):
                if len(t) != 1:
                    raise ValueError(f"line {ln}: {op} takes no args")
                if not started:
                    raise ValueError(f"line {ln}: close before move")
                closed = True
            else:
                if not started or closed:
                    raise ValueError(f"line {ln}: path command {op!r} requires move first")
                if op == "line":
                    if len(t) != 3: raise ValueError(f"line {ln}: line expects 2 args")
                    _check_num(t[1], ln); _check_num(t[2], ln); segs += 1
                elif op in ("L", "l"):
                    if len(t) < 3 or (len(t) - 1) % 2 != 0: raise ValueError(f"line {ln}: {op} bad arg count")
                    for a in t[1:]: _check_num(a, ln)
                    segs += (len(t) - 1) // 2
                elif op == "quad":
                    if len(t) != 5: raise ValueError(f"line {ln}: quad expects 4 args")
                    for a in t[1:]: _check_num(a, ln)
                    segs += 1
                elif op in ("Q", "q"):
                    if len(t) < 5 or (len(t) - 1) % 4 != 0: raise ValueError(f"line {ln}: {op} bad arg count")
                    for a in t[1:]: _check_num(a, ln)
                    segs += (len(t) - 1) // 4
                elif op == "cubic":
                    if len(t) != 7: raise ValueError(f"line {ln}: cubic expects 6 args")
                    for a in t[1:]: _check_num(a, ln)
                    segs += 1
                elif op in ("C", "c"):
                    if len(t) < 7 or (len(t) - 1) % 6 != 0: raise ValueError(f"line {ln}: {op} bad arg count")
                    for a in t[1:]: _check_num(a, ln)
                    segs += (len(t) - 1) // 6
                elif op in ("arc", "A", "a"):
                    if op == "arc" and len(t) != 8:
                        raise ValueError(f"line {ln}: arc expects 7 args")
                    if len(t) < 8 or (len(t) - 1) % 7 != 0:
                        raise ValueError(f"line {ln}: {op} bad arg count")
                    for off in range(1, len(t), 7):
                        rx = _check_num(t[off], ln)
                        ry = _check_num(t[off + 1], ln)
                        if rx < 0.0 or ry < 0.0:
                            raise ValueError(f"line {ln}: negative arc radius")
                        _check_num(t[off + 2], ln)
                        if t[off + 3] not in ("0", "1") or t[off + 4] not in ("0", "1"):
                            raise ValueError(f"line {ln}: arc flags must be literal 0 or 1")
                        _check_num(t[off + 5], ln); _check_num(t[off + 6], ln)
                        segs += 1
                else:
                    raise ValueError(f"line {ln}: invalid path command {op!r}")

    def validate_gradient(kind: str, name: str, start_lineno: int) -> None:
        if not IDENT_RE.match(name):
            raise ValueError(f"line {start_lineno}: invalid gradient name {name!r}")
        if name in defined_names:
            raise ValueError(f"line {start_lineno}: duplicate definition name {name!r}")
        if len(defined_names) >= MAX_DEFS:
            raise ValueError(f"line {start_lineno}: exceeds max definitions ({MAX_DEFS})")
        stops: list[float] = []
        first_line = True
        while True:
            item = next_tokens()
            if item is None:
                raise ValueError(f"line {start_lineno}: unterminated {kind} block")
            ln, t = item
            if t == ["end"]:
                break
            if first_line and t == ["space", "srgb"]:
                first_line = False
                continue
            first_line = False
            if len(t) != 3 or t[0] != "stop":
                raise ValueError(f"line {ln}: expected 'stop OFFSET COLOR' inside {kind}")
            off = _check_num(t[1], ln)
            if not (0.0 <= off <= 1.0):
                raise ValueError(f"line {ln}: stop offset out of [0,1]: {off}")
            if stops and off < stops[-1]:
                raise ValueError(f"line {ln}: stops not nondecreasing ({off} < {stops[-1]})")
            if not COLOR_RE.match(t[2]):
                raise ValueError(f"line {ln}: invalid stop color {t[2]!r}")
            stops.append(off)
        if len(stops) < 2 or len(stops) > MAX_STOPS:
            raise ValueError(f"line {start_lineno}: gradient must have 2..{MAX_STOPS} stops (got {len(stops)})")
        if stops[0] != 0.0 or stops[-1] != 1.0:
            raise ValueError(f"line {start_lineno}: gradient stops must start at 0 and end at 1 (got {stops[0]}..{stops[-1]})")
        defined_names.add(name)
        defined_grads.add(name)

    def validate_raster(name: str, fmt: str, start_lineno: int) -> None:
        nonlocal cumulative_raster_pixels
        if fmt != "png":
            raise ValueError(f"line {start_lineno}: unsupported raster format {fmt!r} (only 'png' is valid)")
        if not IDENT_RE.match(name):
            raise ValueError(f"line {start_lineno}: invalid raster name {name!r}")
        if name in defined_names:
            raise ValueError(f"line {start_lineno}: duplicate definition name {name!r}")
        if len(defined_names) >= MAX_DEFS:
            raise ValueError(f"line {start_lineno}: exceeds max definitions ({MAX_DEFS})")
        chunks: list[str] = []
        while True:
            item = next_tokens()
            if item is None:
                raise ValueError(f"line {start_lineno}: unterminated raster block")
            ln, t = item
            if t == ["end"]:
                break
            chunks.extend(t)
        b64_payload = "".join(chunks)
        if not b64_payload:
            raise ValueError(f"line {start_lineno}: empty raster block")
        try:
            raw_png = base64.b64decode(b64_payload, validate=True)
            rw, rh = validate_png_bytes(raw_png)
        except Exception as exc:
            raise ValueError(f"line {start_lineno}: invalid embedded PNG raster: {exc}") from exc
        cumulative_raster_pixels += rw * rh
        if cumulative_raster_pixels > MAX_RASTER_PIXELS:
            raise ValueError(f"line {start_lineno}: cumulative raster pixels exceed {MAX_RASTER_PIXELS}")
        defined_names.add(name)
        defined_rasters.add(name)

    def validate_stream(top_level: bool, base_depth: int, stop_tokens: tuple[str, ...] = ()) -> str | None:
        nonlocal shapes, path_segments, uses_current
        nonlocal hotspot_xy, loop_mode, duration_ms, frame_count, total_frame_ms, uses_continuous_anim
        push_depth = 0
        clip_depths: list[int] = [0]
        seen_draw_or_frame = False
        while True:
            item = next_tokens()
            if item is None:
                if stop_tokens:
                    raise ValueError(f"unterminated block (expected {'/'.join(stop_tokens)})")
                if push_depth != 0:
                    raise ValueError(f"unbalanced push/pop at EOF (depth={push_depth})")
                if clip_depths[-1] != 0:
                    raise ValueError(f"unclosed clip at EOF (clips={clip_depths[-1]})")
                return None
            ln, t = item
            op = t[0]
            if op in ("end", "content"):
                if op not in stop_tokens or len(t) != 1:
                    raise ValueError(f"line {ln}: unexpected {op!r}")
                if push_depth != 0:
                    raise ValueError(f"line {ln}: unbalanced push/pop before {op!r}")
                if clip_depths[-1] != 0:
                    raise ValueError(f"line {ln}: unclosed clip before {op!r}")
                return op
            if top_level and op not in ("hotspot", "loop", "duration", "linear", "radial", "conic", "raster", "define"):
                seen_draw_or_frame = True
            if op == "hotspot":
                if not top_level or push_depth != 0 or clip_depths[-1] != 0:
                    raise ValueError(f"line {ln}: hotspot must be declared at top level")
                if seen_draw_or_frame:
                    raise ValueError(f"line {ln}: hotspot must appear before any drawing or frame command")
                if len(t) != 3:
                    raise ValueError(f"line {ln}: hotspot expects 2 args (X Y)")
                if hotspot_xy is not None:
                    raise ValueError(f"line {ln}: duplicate hotspot directive")
                hotspot_xy = (_check_num(t[1], ln), _check_num(t[2], ln))
            elif op == "loop":
                if not top_level or push_depth != 0 or clip_depths[-1] != 0:
                    raise ValueError(f"line {ln}: loop must be declared at top level")
                if seen_draw_or_frame:
                    raise ValueError(f"line {ln}: loop must appear before any drawing or frame command")
                if len(t) != 2:
                    raise ValueError(f"line {ln}: loop expects 1 arg")
                if loop_mode is not None:
                    raise ValueError(f"line {ln}: duplicate loop directive")
                val = t[1]
                if val in ("infinite", "once", "pingpong"):
                    loop_mode = val
                else:
                    _check_int(val, ln, MIN_LOOP_COUNT, MAX_LOOP_COUNT, "loop count")
                    loop_mode = val
            elif op == "duration":
                if not top_level or push_depth != 0 or clip_depths[-1] != 0:
                    raise ValueError(f"line {ln}: duration must be declared at top level")
                if seen_draw_or_frame:
                    raise ValueError(f"line {ln}: duration must appear before any drawing or frame command")
                if len(t) != 2:
                    raise ValueError(f"line {ln}: duration expects 1 arg")
                if duration_ms is not None:
                    raise ValueError(f"line {ln}: duplicate duration directive")
                duration_ms = _check_int(t[1], ln, MIN_FRAME_MS, MAX_DURATION_MS, "duration")
            elif op == "frame":
                if not top_level or push_depth != 0 or clip_depths[-1] != 0:
                    raise ValueError(f"line {ln}: frame must be declared at top level (cannot nest)")
                if len(t) != 2:
                    raise ValueError(f"line {ln}: frame expects 1 arg (duration ms)")
                fms = _check_int(t[1], ln, MIN_FRAME_MS, MAX_DURATION_MS, "frame duration")
                frame_count += 1
                if frame_count > MAX_FRAMES:
                    raise ValueError(f"line {ln}: exceeds max frames ({MAX_FRAMES})")
                total_frame_ms += fms
                if total_frame_ms > MAX_DURATION_MS:
                    raise ValueError(f"line {ln}: cumulative frame duration exceeds {MAX_DURATION_MS} ms")
                if base_depth + 1 > MAX_NESTING:
                    raise ValueError(f"line {ln}: frame nesting depth exceeds {MAX_NESTING}")
                validate_stream(top_level=False, base_depth=base_depth + 1, stop_tokens=("end",))
            elif op in ("linear", "radial", "conic"):
                if not top_level or push_depth != 0:
                    raise ValueError(f"line {ln}: gradient {op} must be declared at top level")
                if op == "linear":
                    if len(t) != 6: raise ValueError(f"line {ln}: linear expects 5 args")
                    for a in t[2:]: _check_num(a, ln)
                elif op == "radial":
                    if len(t) != 5: raise ValueError(f"line {ln}: radial expects 4 args")
                    _check_num(t[2], ln); _check_num(t[3], ln)
                    if _check_num(t[4], ln) <= 0.0:
                        raise ValueError(f"line {ln}: radial radius must be positive")
                else:
                    if len(t) != 5: raise ValueError(f"line {ln}: conic expects 4 args")
                    for a in t[2:]: _check_num(a, ln)
                validate_gradient(op, t[1], ln)
            elif op == "raster":
                if not top_level or push_depth != 0 or len(t) != 3:
                    raise ValueError(f"line {ln}: raster expects 'raster NAME png' at top level")
                validate_raster(t[1], t[2], ln)
            elif op == "define":
                if not top_level or push_depth != 0 or len(t) != 2:
                    raise ValueError(f"line {ln}: invalid define")
                name = t[1]
                if not IDENT_RE.match(name) or name in defined_names:
                    raise ValueError(f"line {ln}: invalid or duplicate define name {name!r}")
                if base_depth + 1 > MAX_NESTING:
                    raise ValueError(f"line {ln}: nesting depth exceeds {MAX_NESTING}")
                validate_stream(top_level=False, base_depth=base_depth + 1, stop_tokens=("end",))
                defined_names.add(name)
                defined_blocks.add(name)
            elif op == "draw":
                if len(t) != 2 or not t[1].startswith("@") or t[1][1:] not in defined_blocks:
                    raise ValueError(f"line {ln}: invalid draw reference")
                shapes += 1
            elif op == "image":
                if len(t) != 6 or not t[1].startswith("@") or t[1][1:] not in defined_rasters:
                    raise ValueError(f"line {ln}: invalid image reference")
                _check_num(t[2], ln); _check_num(t[3], ln)
                if _check_num(t[4], ln) <= 0.0 or _check_num(t[5], ln) <= 0.0:
                    raise ValueError(f"line {ln}: image dimensions must be positive")
                shapes += 1
            elif op == "blur":
                if len(t) != 2: raise ValueError(f"line {ln}: blur expects 1 arg")
                br = _check_num(t[1], ln)
                if not (0.0 <= br <= MAX_BLUR_RADIUS):
                    raise ValueError(f"line {ln}: blur radius out of [0,{MAX_BLUR_RADIUS}]: {br}")
            elif op == "shadow":
                if t == ["shadow", "none"]:
                    pass
                else:
                    if len(t) != 5: raise ValueError(f"line {ln}: shadow expects 'none' or 4 args")
                    _check_num(t[1], ln); _check_num(t[2], ln)
                    sr = _check_num(t[3], ln)
                    if not (0.0 <= sr <= MAX_BLUR_RADIUS):
                        raise ValueError(f"line {ln}: shadow radius out of [0,{MAX_BLUR_RADIUS}]: {sr}")
                    if not COLOR_RE.match(t[4]):
                        raise ValueError(f"line {ln}: invalid shadow color {t[4]!r}")
            elif op == "blend":
                if len(t) != 2 or t[1] not in ("source-over", "multiply", "screen"):
                    raise ValueError(f"line {ln}: invalid blend mode {t[1:]!r}")
            elif op == "fill":
                if len(t) != 2: raise ValueError(f"line {ln}: fill expects 1 arg")
                if _check_paint(t[1], defined_grads, ln): uses_current = True
            elif op == "stroke":
                if len(t) != 2: raise ValueError(f"line {ln}: stroke expects 1 arg")
                if _check_paint(t[1], defined_grads, ln): uses_current = True
            elif op == "width":
                if len(t) != 2 or _check_num(t[1], ln) <= 0.0:
                    raise ValueError(f"line {ln}: width must be positive")
            elif op == "cap":
                if len(t) != 2 or t[1] not in ("butt", "round", "square"):
                    raise ValueError(f"line {ln}: invalid cap")
            elif op == "join":
                if len(t) != 2 or t[1] not in ("miter", "round", "bevel"):
                    raise ValueError(f"line {ln}: invalid join")
            elif op == "miter":
                if len(t) != 2 or _check_num(t[1], ln) < 1.0:
                    raise ValueError(f"line {ln}: miter must be >= 1")
            elif op == "dash":
                if t == ["dash", "none"]:
                    pass
                else:
                    if len(t) < 4 or (len(t) - 2) % 2 != 0 or (len(t) - 2) > MAX_DASHES:
                        raise ValueError(f"line {ln}: dash requires even count (2..{MAX_DASHES}) of positive lengths")
                    _check_num(t[1], ln)
                    for a in t[2:]:
                        if _check_num(a, ln) <= 0.0:
                            raise ValueError(f"line {ln}: dash length must be positive")
            elif op == "winding":
                if len(t) != 2 or t[1] not in ("nonzero", "evenodd"):
                    raise ValueError(f"line {ln}: invalid winding")
            elif op == "opacity":
                if len(t) != 2: raise ValueError(f"line {ln}: opacity expects 1 arg")
                o = _check_num(t[1], ln)
                if not (0.0 <= o <= 1.0):
                    raise ValueError(f"line {ln}: opacity must be in [0,1]")
            elif op == "rect":
                if len(t) != 5: raise ValueError(f"line {ln}: rect expects 4 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                if _check_num(t[3], ln) <= 0.0 or _check_num(t[4], ln) <= 0.0:
                    raise ValueError(f"line {ln}: rect dimensions must be positive")
                shapes += 1
            elif op in ("roundrect", "squircle"):
                if len(t) != 6: raise ValueError(f"line {ln}: {op} expects 5 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                w = _check_num(t[3], ln); h = _check_num(t[4], ln); r = _check_num(t[5], ln)
                if w <= 0.0 or h <= 0.0 or r < 0.0 or r > min(w, h) * 0.5 + 1e-4:
                    raise ValueError(f"line {ln}: invalid {op} dimensions/radius ({w}, {h}, {r})")
                shapes += 1
            elif op == "circle":
                if len(t) != 4: raise ValueError(f"line {ln}: circle expects 3 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                if _check_num(t[3], ln) <= 0.0:
                    raise ValueError(f"line {ln}: circle radius must be positive")
                shapes += 1
            elif op == "ellipse":
                if len(t) != 5: raise ValueError(f"line {ln}: ellipse expects 4 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                if _check_num(t[3], ln) <= 0.0 or _check_num(t[4], ln) <= 0.0:
                    raise ValueError(f"line {ln}: ellipse radii must be positive")
                shapes += 1
            elif op == "polygon":
                if len(t) < 7 or (len(t) - 1) % 2 != 0:
                    raise ValueError(f"line {ln}: polygon needs at least 3 vertices")
                for a in t[1:]: _check_num(a, ln)
                shapes += 1
            elif op == "path":
                if len(t) != 1: raise ValueError(f"line {ln}: path takes no args")
                path_segments += validate_path_block(ln)
                shapes += 1
            elif op == "translate":
                if len(t) != 3: raise ValueError(f"line {ln}: translate expects 2 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
            elif op == "rotate":
                if len(t) != 2: raise ValueError(f"line {ln}: rotate expects 1 arg")
                _check_num(t[1], ln)
            elif op == "scale":
                if len(t) != 3: raise ValueError(f"line {ln}: scale expects 2 args")
                sx = _check_num(t[1], ln); sy = _check_num(t[2], ln)
                if sx == 0.0 or sy == 0.0 or abs(sx) > MAX_CTM_LINEAR or abs(sy) > MAX_CTM_LINEAR:
                    raise ValueError(f"line {ln}: invalid scale ({sx}, {sy})")
            elif op == "matrix":
                if len(t) != 7: raise ValueError(f"line {ln}: matrix expects 6 args")
                a, b, c, d, e, f = (_check_num(x, ln) for x in t[1:])
                if abs(a * d - b * c) < 1e-12:
                    raise ValueError(f"line {ln}: singular matrix")
                if max(abs(a), abs(b), abs(c), abs(d)) > MAX_CTM_LINEAR:
                    raise ValueError(f"line {ln}: matrix linear coeff exceeds {MAX_CTM_LINEAR}")
            elif op == "rotate_to":
                if len(t) != 3: raise ValueError(f"line {ln}: rotate_to expects 2 args (DEG0 DEG1)")
                _check_num(t[1], ln); _check_num(t[2], ln)
                uses_continuous_anim = True
            elif op == "translate_to":
                if len(t) != 5: raise ValueError(f"line {ln}: translate_to expects 4 args (X0 Y0 X1 Y1)")
                for a in t[1:]: _check_num(a, ln)
                uses_continuous_anim = True
            elif op == "scale_to":
                if len(t) != 5: raise ValueError(f"line {ln}: scale_to expects 4 args (SX0 SY0 SX1 SY1)")
                sx0, sy0, sx1, sy1 = (_check_num(a, ln) for a in t[1:])
                if sx0 == 0.0 or sy0 == 0.0 or sx1 == 0.0 or sy1 == 0.0:
                    raise ValueError(f"line {ln}: scale_to factors must be nonzero")
                if max(abs(sx0), abs(sy0), abs(sx1), abs(sy1)) > MAX_CTM_LINEAR:
                    raise ValueError(f"line {ln}: scale_to factor exceeds {MAX_CTM_LINEAR}")
                uses_continuous_anim = True
            elif op == "opacity_to":
                if len(t) != 3: raise ValueError(f"line {ln}: opacity_to expects 2 args (A0 A1)")
                a0 = _check_num(t[1], ln); a1 = _check_num(t[2], ln)
                if not (0.0 <= a0 <= 1.0 and 0.0 <= a1 <= 1.0):
                    raise ValueError(f"line {ln}: opacity_to values must be in [0,1]")
                uses_continuous_anim = True
            elif op == "push":
                if len(t) != 1: raise ValueError(f"line {ln}: push takes no args")
                push_depth += 1
                if base_depth + push_depth + sum(clip_depths) > MAX_NESTING:
                    raise ValueError(f"line {ln}: nesting depth exceeds {MAX_NESTING}")
                clip_depths.append(0)
            elif op == "pop":
                if len(t) != 1 or push_depth == 0:
                    raise ValueError(f"line {ln}: unmatched pop")
                if clip_depths[-1] != 0:
                    raise ValueError(f"line {ln}: unclosed clip inside push/pop block")
                clip_depths.pop()
                push_depth -= 1
            elif op == "clip":
                if len(t) != 2 or t[1] not in ("nonzero", "evenodd"):
                    raise ValueError(f"line {ln}: invalid clip rule")
                validate_path_block(ln)
                clip_depths[-1] += 1
                if base_depth + push_depth + sum(clip_depths) > MAX_NESTING:
                    raise ValueError(f"line {ln}: clip nesting depth exceeds {MAX_NESTING}")
            elif op == "unclip":
                if len(t) != 1 or clip_depths[-1] == 0:
                    raise ValueError(f"line {ln}: unmatched unclip")
                clip_depths[-1] -= 1
            elif op == "layer":
                if len(t) != 6: raise ValueError(f"line {ln}: layer expects 5 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                if _check_num(t[3], ln) <= 0.0 or _check_num(t[4], ln) <= 0.0:
                    raise ValueError(f"line {ln}: layer dimensions must be positive")
                la = _check_num(t[5], ln)
                if not (0.0 <= la <= 1.0):
                    raise ValueError(f"line {ln}: layer alpha out of [0,1]")
                next_depth = base_depth + push_depth + sum(clip_depths) + 1
                if next_depth > MAX_NESTING:
                    raise ValueError(f"line {ln}: layer nesting depth exceeds {MAX_NESTING}")
                validate_stream(top_level=False, base_depth=next_depth, stop_tokens=("end",))
            elif op == "mask":
                if len(t) != 5: raise ValueError(f"line {ln}: mask expects 4 args")
                _check_num(t[1], ln); _check_num(t[2], ln)
                if _check_num(t[3], ln) <= 0.0 or _check_num(t[4], ln) <= 0.0:
                    raise ValueError(f"line {ln}: mask dimensions must be positive")
                next_depth = base_depth + push_depth + sum(clip_depths) + 1
                if next_depth > MAX_NESTING:
                    raise ValueError(f"line {ln}: mask nesting depth exceeds {MAX_NESTING}")
                validate_stream(top_level=False, base_depth=next_depth, stop_tokens=("content",))
                validate_stream(top_level=False, base_depth=next_depth, stop_tokens=("end",))
            else:
                raise ValueError(f"line {ln}: unknown GVEC v1 command {op!r}")

    validate_stream(top_level=True, base_depth=0, stop_tokens=())
    return GvecInfo(
        canvas_w=cw,
        canvas_h=ch,
        gradients=len(defined_grads),
        shapes=shapes,
        path_segments=path_segments,
        uses_current=uses_current,
        rasters=len(defined_rasters),
        hotspot=hotspot_xy,
        loop=loop_mode,
        duration_ms=duration_ms,
        frames=frame_count,
        total_frame_ms=total_frame_ms,
        uses_continuous_anim=uses_continuous_anim,
    )


# ---- Multi-Frame & Upstream Cursor Directory Conversion ----

_STATE_ATTR_MAP: dict[str, str] = {
    "fill": "fill",
    "stroke": "stroke",
    "width": "width",
    "cap": "cap",
    "join": "join",
    "miter": "miter",
    "dash": "dash",
    "winding": "winding",
    "opacity": "opacity",
    "blur": "blur",
    "blend": "blend",
}

_STATE_FIELDS_ORDER: tuple[str, ...] = (
    "fill", "stroke", "width", "cap", "join", "miter", "dash", "winding", "opacity", "blur", "blend"
)

_TRANSFORM_OPS = frozenset({"translate", "rotate", "scale", "matrix"})
_SHAPE_OPS = frozenset({"rect", "roundrect", "circle", "ellipse", "polygon", "path", "squircle", "draw", "image", "mask", "layer"})


def _apply_state_cmd(st: DrawState, line: str) -> bool:
    parts = line.split(None, 1)
    if len(parts) != 2:
        return False
    op, rest = parts[0], parts[1]
    attr = _STATE_ATTR_MAP.get(op)
    if attr is None:
        return False
    setattr(st, attr, rest)
    return True


def _state_diff_lines(from_st: DrawState, to_st: DrawState) -> list[str]:
    out: list[str] = []
    for field in _STATE_FIELDS_ORDER:
        val = getattr(to_st, field)
        if val != getattr(from_st, field):
            out.append(f"{field} {val}")
    return out


def _prepend_required_state(lines: list[str], initial_state: DrawState) -> list[str]:
    """Prepend only the non-default state lines from `initial_state` not immediately overwritten in `lines`."""
    default_st = DrawState()
    needed = {f: getattr(initial_state, f) for f in _STATE_FIELDS_ORDER if getattr(initial_state, f) != getattr(default_st, f)}
    if not needed:
        return list(lines)
    overwritten: set[str] = set()
    for ln in lines:
        s = ln.strip()
        if not s:
            continue
        op = s.split(None, 1)[0]
        if op in _STATE_ATTR_MAP:
            overwritten.add(_STATE_ATTR_MAP[op])
        else:
            break
    prefix = [f"{f} {needed[f]}" for f in _STATE_FIELDS_ORDER if f in needed and f not in overwritten]
    return prefix + list(lines)


def _is_balanced_body(lines: list[str]) -> bool:
    push_d = 0
    block_d = 0
    clip_stack = [0]
    for ln in lines:
        s = ln.strip()
        if not s:
            continue
        op = s.split(None, 1)[0]
        if block_d > 0:
            if op in ("path", "clip", "layer", "mask"):
                block_d += 1
            elif op == "end":
                block_d -= 1
            continue
        if op == "push":
            push_d += 1
            clip_stack.append(0)
        elif op == "pop":
            if push_d == 0 or clip_stack[-1] != 0:
                return False
            clip_stack.pop()
            push_d -= 1
        elif op == "clip":
            block_d += 1
            clip_stack[-1] += 1
        elif op == "unclip":
            if clip_stack[-1] == 0:
                return False
            clip_stack[-1] -= 1
        elif op in ("path", "layer", "mask"):
            block_d += 1
        elif op == "end":
            return False
    return push_d == 0 and block_d == 0 and clip_stack == [0]


def _unwrap_common_outer_push(frame_bodies: list[list[str]]) -> tuple[list[str], list[list[str]]]:
    """If all frames start with identical `push` + transform line(s) and end with `pop`, peel that wrapper."""
    if not frame_bodies or any(len(b) < 3 or b[0] != "push" or b[-1] != "pop" for b in frame_bodies):
        return [], frame_bodies
    # Ensure the opening `push` matches the final `pop` (doesn't close early) in every frame
    for b in frame_bodies:
        depth = 0
        for idx, ln in enumerate(b):
            op = ln.strip().split(None, 1)[0] if ln.strip() else ""
            if op == "push":
                depth += 1
            elif op == "pop":
                depth -= 1
                if depth == 0 and idx != len(b) - 1:
                    return [], frame_bodies
        if depth != 0:
            return [], frame_bodies

    # Collect common leading transform commands immediately after `push`
    lead: list[str] = []
    pos = 1
    min_len = min(len(b) for b in frame_bodies) - 1
    while pos < min_len:
        cand = frame_bodies[0][pos]
        op = cand.split(None, 1)[0] if cand else ""
        if op in _TRANSFORM_OPS and all(b[pos] == cand for b in frame_bodies):
            lead.append(cand)
            pos += 1
        else:
            break
    if not lead:
        return [], frame_bodies
    return ["push", *lead], [b[pos:-1] for b in frame_bodies]


def _dedup_frame_bodies(
    frame_bodies: list[list[str]],
    used_names: set[str],
) -> tuple[list[str], list[list[str]]]:
    """Hoist identical static prefixes & repeated per-frame sub-blocks into top-level `define`s.

    Preserves exact CTM and DrawState semantics across every frame: every `draw @name` is
    invoked at default DrawState, and hoisted bodies explicitly emit any non-default DrawState
    they inherited at the split boundary.
    """
    if len(frame_bodies) < 2:
        return [], frame_bodies

    outer_open, inners = _unwrap_common_outer_push(frame_bodies)

    # 1. Find longest state-safe common prefix across all inner bodies (depth=0, clip=0, no depth-0 transform)
    min_len = min(len(b) for b in inners)
    raw_common = 0
    while raw_common < min_len and len({b[raw_common] for b in inners}) == 1:
        raw_common += 1

    st = DrawState()
    push_d = 0
    block_d = 0
    clip_stack = [0]
    has_shape = False
    best_split = 0
    best_state = DrawState()

    for i in range(raw_common):
        ln = inners[0][i]
        s = ln.strip()
        op = s.split(None, 1)[0] if s else ""
        if block_d > 0:
            if op in ("path", "clip", "layer", "mask"):
                block_d += 1
            elif op == "end":
                block_d -= 1
        else:
            if op == "push":
                push_d += 1
                clip_stack.append(0)
            elif op == "pop":
                if push_d == 0 or clip_stack[-1] != 0:
                    break
                clip_stack.pop()
                push_d -= 1
            elif op == "clip":
                block_d += 1
                clip_stack[-1] += 1
            elif op == "unclip":
                if clip_stack[-1] == 0:
                    break
                clip_stack[-1] -= 1
            elif op in ("path", "layer", "mask"):
                block_d += 1
                has_shape = True
            elif op in _SHAPE_OPS:
                has_shape = True
            elif op in _TRANSFORM_OPS and push_d == 0:
                # A bare depth-0 transform would be lost after `draw @base` restores caller state
                break
            elif push_d == 0:
                _apply_state_cmd(st, s)

        if push_d == 0 and block_d == 0 and clip_stack == [0] and has_shape:
            best_split = i + 1
            best_state = dataclasses.replace(st)

    define_defs: list[str] = []

    def alloc_define_name(base: str) -> str:
        name = base
        idx = 0
        while name in used_names:
            name = f"{base}_{idx}"
            idx += 1
        used_names.add(name)
        return name

    base_name: str | None = None
    if best_split >= 8:
        base_name = alloc_define_name("shared_base")
        define_defs.append(f"define {base_name}")
        for ln in inners[0][:best_split]:
            define_defs.append(f"    {ln}")
        define_defs.append("end")
        rems = [b[best_split:] for b in inners]
        rem_init_state = best_state
    else:
        rems = list(inners)
        rem_init_state = DrawState()

    # 2. For each frame's remainder, peel optional single outer `push` + transform + `pop` and count repeated cores
    parsed_rems: list[tuple[str | None, list[str]]] = []
    core_counts: dict[tuple[str, ...], int] = {}

    for rem in rems:
        t_line: str | None = None
        core = rem
        if (
            len(rem) >= 4
            and rem[0] == "push"
            and rem[-1] == "pop"
            and rem[1].split(None, 1)[0] in _TRANSFORM_OPS
            and _is_balanced_body(rem[2:-1])
        ):
            t_line = rem[1]
            core = rem[2:-1]
        norm_core = _prepend_required_state(core, rem_init_state) if (base_name is not None or t_line is not None) else core
        parsed_rems.append((t_line, norm_core))
        if len(norm_core) >= 8 and _is_balanced_body(norm_core):
            key = tuple(norm_core)
            core_counts[key] = core_counts.get(key, 0) + 1

    # Hoist cores shared by >= 2 frames into `define shared_k`
    core_def_map: dict[tuple[str, ...], str] = {}
    shared_idx = 0
    for _t_line, norm_core in parsed_rems:
        key = tuple(norm_core)
        if core_counts.get(key, 0) >= 2 and key not in core_def_map:
            dname = alloc_define_name(f"shared_{shared_idx}")
            shared_idx += 1
            core_def_map[key] = dname
            define_defs.append(f"define {dname}")
            for ln in norm_core:
                define_defs.append(f"    {ln}")
            define_defs.append("end")

    if not define_defs:
        return [], frame_bodies

    out_frames: list[list[str]] = []
    for t_line, norm_core in parsed_rems:
        flines: list[str] = []
        if outer_open:
            flines.extend(outer_open)
        if base_name is not None:
            flines.append(f"draw @{base_name}")
        key = tuple(norm_core)
        if key in core_def_map:
            dname = core_def_map[key]
            if t_line is not None:
                flines.append("push")
                flines.append(t_line)
                flines.append(f"draw @{dname}")
                flines.append("pop")
            else:
                flines.append(f"draw @{dname}")
        else:
            if t_line is not None:
                flines.append("push")
                flines.append(t_line)
                flines.extend(norm_core)
                flines.append("pop")
            else:
                flines.extend(norm_core)
        if outer_open:
            flines.append("pop")
        out_frames.append(flines)

    return define_defs, out_frames


def resolve_cursor_frame_path(cursor_dir: Path, filename: str) -> Path:
    """Resolve an upstream cursor metadata.json filename, handling '-' vs '_' naming quirks."""
    direct = cursor_dir / filename
    if direct.is_file():
        return direct
    for alt_name in (filename.replace("-", "_"), filename.replace("_", "-")):
        alt = cursor_dir / alt_name
        if alt.is_file():
            return alt
    raise FileNotFoundError(f"Cursor frame SVG not found: {direct}")


def convert_cursor_dir(
    cursor_dir: Path,
    dst: Path | None = None,
    *,
    symbolic: bool = False,
    loop: str = "infinite",
) -> tuple[str, list[str], GvecInfo]:
    """Convert an upstream elementary/icons `cursors/cursors_scalable/<name>/` directory into GVEC v1.

    Reads `metadata.json` for exact hotspot coordinates (scaled into the GVEC canvas space if
    `nominal_size` differs from the SVG canvas) and frame delays. Single-frame cursors emit a
    static `.gvec` with `hotspot X Y`; multi-frame cursors emit `hotspot X Y`, `loop infinite`,
    hoisted deduplicated gradients/rasters/defines, and one `frame <delay> ... end` block per frame.
    """
    meta_path = cursor_dir / "metadata.json"
    if not meta_path.is_file():
        raise FileNotFoundError(f"Missing cursor metadata.json in {cursor_dir}")
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    if not isinstance(meta, list) or not meta:
        raise ValueError(f"{meta_path}: expected non-empty JSON frame list")

    first = meta[0]
    raw_hx = float(first["hotspot_x"])
    raw_hy = float(first["hotspot_y"])
    nominal = float(first.get("nominal_size", 0) or 0)

    if len(meta) == 1:
        svg_path = resolve_cursor_frame_path(cursor_dir, str(first["filename"]))
        conv = SvgToGvecConverter(symbolic=symbolic)
        cw, ch, cleaned = conv.convert_frame_body(svg_path.read_text(encoding="utf-8"))
        hx = raw_hx * (cw / nominal) if nominal > 0.0 else raw_hx
        hy = raw_hy * (ch / nominal) if nominal > 0.0 else raw_hy
        out_lines = [
            "gvec 1",
            f"canvas {fmt_num(cw)} {fmt_num(ch)}",
            f"hotspot {fmt_num(hx)} {fmt_num(hy)}",
        ]
        if conv.grad_defs:
            out_lines.append("")
            out_lines.extend(conv.grad_defs)
        if conv.raster_defs:
            out_lines.append("")
            out_lines.extend(conv.raster_defs)
        if cleaned:
            out_lines.append("")
            out_lines.extend(cleaned)
        gvec_text = "\n".join(out_lines) + "\n"
        info = validate_gvec(gvec_text)
        if dst is not None:
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_text(gvec_text, encoding="utf-8", newline="\n")
        return gvec_text, conv.warnings, info

    # Multi-frame animated cursor: hoist & deduplicate all gradients/rasters across frames
    shared_grads: dict[tuple, str] = {}
    shared_grad_defs: list[str] = []
    shared_rasters: dict[bytes, str] = {}
    shared_raster_defs: list[str] = []
    warnings: list[str] = []
    frame_bodies: list[list[str]] = []
    frame_delays: list[int] = []
    canvas_w: float | None = None
    canvas_h: float | None = None

    for fi, entry in enumerate(meta):
        svg_path = resolve_cursor_frame_path(cursor_dir, str(entry["filename"]))
        delay = int(entry.get("delay", 40))
        if not (MIN_FRAME_MS <= delay <= MAX_DURATION_MS):
            raise ValueError(f"{meta_path}: frame {fi} delay {delay} ms out of [{MIN_FRAME_MS},{MAX_DURATION_MS}]")
        conv = SvgToGvecConverter(
            symbolic=symbolic,
            shared_grads=shared_grads,
            shared_grad_defs=shared_grad_defs,
            shared_rasters=shared_rasters,
            shared_raster_defs=shared_raster_defs,
            def_prefix=f"f{fi}_",
        )
        cw, ch, body = conv.convert_frame_body(svg_path.read_text(encoding="utf-8"))
        if canvas_w is None or canvas_h is None:
            canvas_w, canvas_h = cw, ch
        elif abs(cw - canvas_w) > 1e-4 or abs(ch - canvas_h) > 1e-4:
            raise ValueError(
                f"{svg_path}: frame {fi} canvas {cw}x{ch} differs from frame 0 canvas {canvas_w}x{canvas_h}"
            )
        for w in conv.warnings:
            if w not in warnings:
                warnings.append(w)
        frame_bodies.append(body)
        frame_delays.append(delay)

    assert canvas_w is not None and canvas_h is not None
    hx = raw_hx * (canvas_w / nominal) if nominal > 0.0 else raw_hx
    hy = raw_hy * (canvas_h / nominal) if nominal > 0.0 else raw_hy

    used_names: set[str] = set(shared_grads.values()) | set(shared_rasters.values())
    define_defs, final_frames = _dedup_frame_bodies(frame_bodies, used_names)

    out_lines = [
        "gvec 1",
        f"canvas {fmt_num(canvas_w)} {fmt_num(canvas_h)}",
        f"hotspot {fmt_num(hx)} {fmt_num(hy)}",
        f"loop {loop}",
    ]
    if shared_grad_defs:
        out_lines.append("")
        out_lines.extend(shared_grad_defs)
    if shared_raster_defs:
        out_lines.append("")
        out_lines.extend(shared_raster_defs)
    if define_defs:
        out_lines.append("")
        out_lines.extend(define_defs)
    for delay, flines in zip(frame_delays, final_frames):
        out_lines.append("")
        out_lines.append(f"frame {delay}")
        for ln in flines:
            out_lines.append(f"    {ln}")
        out_lines.append("end")

    gvec_text = "\n".join(out_lines) + "\n"
    info = validate_gvec(gvec_text)
    if dst is not None:
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_text(gvec_text, encoding="utf-8", newline="\n")
    return gvec_text, warnings, info


def convert_svg_file(
    src: Path,
    dst: Path | None = None,
    symbolic: bool | None = None,
    *,
    hotspot: tuple[float, float] | None = None,
) -> tuple[str, list[str], GvecInfo]:
    if symbolic is None:
        symbolic = src.stem.endswith(("-symbolic", "-symbolic-rtl"))
    conv = SvgToGvecConverter(symbolic=symbolic)
    gvec_text = conv.convert(src.read_text(encoding="utf-8"), hotspot=hotspot)
    info = validate_gvec(gvec_text)
    if dst is not None:
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_text(gvec_text, encoding="utf-8", newline="\n")
    return gvec_text, conv.warnings, info


def main(argv: Iterable[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Convert SVG (or cursor dir) to GVEC v1 (`gvec 1`) and validate against Spec 13")
    ap.add_argument("input", type=Path, help="Input .svg file, cursor directory (with metadata.json), or .gvec file with --validate")
    ap.add_argument("-o", "--output", type=Path, help="Output .gvec file (default: stdout)")
    ap.add_argument("--symbolic", action="store_true", help="Force symbolic mode (map monochrome fills to `current`)")
    ap.add_argument("--color", action="store_true", help="Force full-color mode (never map to `current`)")
    ap.add_argument("--cursor-dir", action="store_true", help="Convert an upstream elementary/icons cursor directory (metadata.json + SVG frames)")
    ap.add_argument("--validate", action="store_true", help="Validate an existing .gvec file instead of converting SVG")
    args = ap.parse_args(list(argv) if argv is not None else None)

    if args.validate:
        info = validate_gvec(args.input.read_text(encoding="utf-8"))
        extra = ""
        if info.hotspot is not None:
            extra += f" hotspot=({fmt_num(info.hotspot[0])},{fmt_num(info.hotspot[1])})"
        if info.frames > 0:
            extra += f" frames={info.frames} ({info.total_frame_ms}ms)"
        if info.loop is not None:
            extra += f" loop={info.loop}"
        print(
            f"[GVEC1 OK] {args.input}: canvas={fmt_num(info.canvas_w)}x{fmt_num(info.canvas_h)} "
            f"grads={info.gradients} shapes={info.shapes} segs={info.path_segments} current={info.uses_current}{extra}"
        )
        return 0

    if args.cursor_dir or args.input.is_dir():
        text, warnings, info = convert_cursor_dir(args.input, args.output, symbolic=args.symbolic)
        for w in warnings:
            print(f"[svg_to_gvec WARN] {args.input.name}: {w}", file=sys.stderr)
        if args.output is None:
            sys.stdout.write(text)
        else:
            hs_s = f" hotspot=({fmt_num(info.hotspot[0])},{fmt_num(info.hotspot[1])})" if info.hotspot else ""
            fr_s = f" {info.frames} frames" if info.frames else ""
            print(
                f"[svg_to_gvec] {args.input.name} -> {args.output} "
                f"({len(text)} B, {fmt_num(info.canvas_w)}x{fmt_num(info.canvas_h)}, "
                f"{info.gradients} grads, {info.shapes} shapes{hs_s}{fr_s})"
            )
        return 0

    sym: bool | None = True if args.symbolic else (False if args.color else None)
    text, warnings, info = convert_svg_file(args.input, args.output, symbolic=sym)
    for w in warnings:
        print(f"[svg_to_gvec WARN] {args.input.name}: {w}", file=sys.stderr)
    if args.output is None:
        sys.stdout.write(text)
    else:
        print(
            f"[svg_to_gvec] {args.input.name} -> {args.output} "
            f"({len(text)} B, {fmt_num(info.canvas_w)}x{fmt_num(info.canvas_h)}, "
            f"{info.gradients} grads, {info.shapes} shapes)"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
