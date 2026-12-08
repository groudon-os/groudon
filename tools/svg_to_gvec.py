#!/usr/bin/env python3
"""
tools/svg_to_gvec.py — High-Fidelity SVG -> GVEC 2 Importer.

Translates real-world SVG artwork (WhiteSur, McMojave, arbitrary illustrations)
into compliant GVEC 2 UTF-8 text (.gvec) and GvecDocument objects, faithfully
preserving CSS cascade, gradientTransform, objectBoundingBox gradients,
xlink:href inheritance, native Bezier curves, strokes/caps/joins/dashes,
isolated group opacity (layer), nested clips, luminance->alpha masks,
blur/drop-shadow filters, patterns, blend modes, and deduplicated PNG rasters.
"""

import base64
import hashlib
import math
import re
import xml.etree.ElementTree as ET
from pathlib import Path

import gvec

NAMED_COLORS = {
    "black": (0, 0, 0, 255), "white": (255, 255, 255, 255),
    "red": (255, 0, 0, 255), "green": (0, 128, 0, 255), "blue": (0, 0, 255, 255),
    "yellow": (255, 255, 0, 255), "cyan": (0, 255, 255, 255), "aqua": (0, 255, 255, 255),
    "magenta": (255, 0, 255, 255), "fuchsia": (255, 0, 255, 255),
    "gray": (128, 128, 128, 255), "grey": (128, 128, 128, 255),
    "silver": (192, 192, 192, 255), "maroon": (128, 0, 0, 255),
    "olive": (128, 128, 0, 255), "lime": (0, 255, 0, 255),
    "teal": (0, 128, 128, 255), "navy": (0, 0, 128, 255),
    "purple": (128, 0, 128, 255), "orange": (255, 165, 0, 255),
    "darkgray": (169, 169, 169, 255), "darkgrey": (169, 169, 169, 255),
    "lightgray": (211, 211, 211, 255), "lightgrey": (211, 211, 211, 255),
    "dimgray": (105, 105, 105, 255), "dimgrey": (105, 105, 105, 255),
    "whitesmoke": (245, 245, 245, 255), "transparent": (0, 0, 0, 0),
}

_NUM_RE = re.compile(r'[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?')
_PATH_TOK_RE = re.compile(r'([MmZzLlHhVvCcSsQqTtAa])|([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)')


def _parse_num(s, default=0.0):
    if s is None:
        return default
    s = s.strip()
    if not s:
        return default
    m = _NUM_RE.match(s)
    if not m:
        return default
    v = float(m.group(0))
    rest = s[m.end():].strip().lower()
    if rest == "pt":
        v *= 1.3333333333333333
    elif rest == "mm":
        v *= 3.7795275590551185
    elif rest == "cm":
        v *= 37.795275590551185
    elif rest == "in":
        v *= 96.0
    return v


def _parse_style(s):
    out = {}
    if not s:
        return out
    for part in s.split(";"):
        if ":" in part:
            k, v = part.split(":", 1)
            k = k.strip().lower()
            v = v.strip()
            if k:
                out[k] = v
    return out


def _parse_color_rgba(s, current_color=(0, 0, 0, 255)):
    if not s:
        return None
    s = s.strip()
    sl = s.lower()
    if sl == "none":
        return None
    if sl == "currentcolor":
        return current_color
    if sl in NAMED_COLORS:
        return NAMED_COLORS[sl]
    if s.startswith("#"):
        hx = s[1:]
        try:
            if len(hx) == 3:
                return (int(hx[0] * 2, 16), int(hx[1] * 2, 16), int(hx[2] * 2, 16), 255)
            if len(hx) == 4:
                return (int(hx[0] * 2, 16), int(hx[1] * 2, 16), int(hx[2] * 2, 16), int(hx[3] * 2, 16))
            if len(hx) == 6:
                return (int(hx[0:2], 16), int(hx[2:4], 16), int(hx[4:6], 16), 255)
            if len(hx) == 8:
                return (int(hx[0:2], 16), int(hx[2:4], 16), int(hx[4:6], 16), int(hx[6:8], 16))
        except ValueError:
            return None
    m = re.match(r'rgba?\s*\(([^)]+)\)', sl)
    if m:
        parts = [p.strip() for p in re.split(r'[,\s/]+', m.group(1).strip()) if p.strip()]
        if len(parts) >= 3:
            rgb = []
            for p in parts[:3]:
                if p.endswith("%"):
                    rgb.append(max(0, min(255, int(round(float(p[:-1]) * 2.55)))))
                else:
                    rgb.append(max(0, min(255, int(round(float(p))))))
            a = 255
            if len(parts) >= 4:
                ap = parts[3]
                if ap.endswith("%"):
                    a = max(0, min(255, int(round(float(ap[:-1]) * 2.55))))
                else:
                    av = float(ap)
                    a = max(0, min(255, int(round(av * 255.0 if av <= 1.0 else av))))
            return (rgb[0], rgb[1], rgb[2], a)
    return None


def _extract_url_id(s):
    if not s:
        return None
    m = re.search(r'url\s*\(\s*["\']?#([^"\')\s]+)["\']?\s*\)', s)
    return m.group(1) if m else None


def _mat_id():
    return [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]


def _mat_mul(m1, m2):
    a1, b1, c1, d1, e1, f1 = m1
    a2, b2, c2, d2, e2, f2 = m2
    return [
        a1 * a2 + c1 * b2,
        b1 * a2 + d1 * b2,
        a1 * c2 + c1 * d2,
        b1 * c2 + d1 * d2,
        a1 * e2 + c1 * f2 + e1,
        b1 * e2 + d1 * f2 + f1,
    ]


def _mat_apply(m, x, y):
    return (m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5])


def _mat_inv(m):
    a, b, c, d, e, f = m
    det = a * d - b * c
    if abs(det) < 1e-18:
        return None
    id_ = 1.0 / det
    return [d * id_, -b * id_, -c * id_, a * id_, (c * f - d * e) * id_, (b * e - a * f) * id_]


def _parse_transform(s):
    m = _mat_id()
    if not s:
        return m
    for kind, args_s in re.findall(r'([a-zA-Z]+)\s*\(([^)]*)\)', s):
        nums = [float(x) for x in _NUM_RE.findall(args_s)]
        if kind == "matrix" and len(nums) >= 6:
            tm = nums[:6]
        elif kind == "translate" and len(nums) >= 1:
            tm = [1.0, 0.0, 0.0, 1.0, nums[0], nums[1] if len(nums) > 1 else 0.0]
        elif kind == "scale" and len(nums) >= 1:
            sx = nums[0]
            sy = nums[1] if len(nums) > 1 else sx
            tm = [sx, 0.0, 0.0, sy, 0.0, 0.0]
        elif kind == "rotate" and len(nums) >= 1:
            rad = math.radians(nums[0])
            cs, sn = math.cos(rad), math.sin(rad)
            if len(nums) >= 3:
                cx, cy = nums[1], nums[2]
                tm = _mat_mul([1.0, 0.0, 0.0, 1.0, cx, cy],
                              _mat_mul([cs, sn, -sn, cs, 0.0, 0.0],
                                       [1.0, 0.0, 0.0, 1.0, -cx, -cy]))
            else:
                tm = [cs, sn, -sn, cs, 0.0, 0.0]
        elif kind == "skewX" and len(nums) >= 1:
            tm = [1.0, 0.0, math.tan(math.radians(nums[0])), 1.0, 0.0, 0.0]
        elif kind == "skewY" and len(nums) >= 1:
            tm = [1.0, math.tan(math.radians(nums[0])), 0.0, 1.0, 0.0, 0.0]
        else:
            continue
        m = _mat_mul(m, tm)
    return m


def _arc_to_cubics(x1, y1, rx, ry, rot_deg, large_arc, sweep, x2, y2):
    """Exact SVG endpoint elliptical arc -> list of cubic Bezier (c1x,c1y,c2x,c2y,ex,ey)."""
    if abs(x1 - x2) < 1e-12 and abs(y1 - y2) < 1e-12:
        return []
    rx, ry = abs(rx), abs(ry)
    if rx <= 1e-12 or ry <= 1e-12:
        return [("L", x2, y2)]
    phi = math.radians(rot_deg)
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
    coef = math.sqrt(num / den) if den > 1e-18 else 0.0
    if bool(large_arc) == bool(sweep):
        coef = -coef
    cxp = coef * (rx * y1p / ry)
    cyp = coef * (-ry * x1p / rx)
    cx = cp * cxp - sp * cyp + (x1 + x2) * 0.5
    cy = sp * cxp + cp * cyp + (y1 + y2) * 0.5

    def vang(ux, uy, vx, vy):
        dot = ux * vx + uy * vy
        ln = math.hypot(ux, uy) * math.hypot(vx, vy)
        c = max(-1.0, min(1.0, dot / ln if ln > 1e-18 else 1.0))
        a = math.acos(c)
        return -a if (ux * vy - uy * vx) < 0 else a

    t1 = vang(1.0, 0.0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    dt = vang((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
    if not sweep and dt > 0:
        dt -= 2.0 * math.pi
    elif sweep and dt < 0:
        dt += 2.0 * math.pi

    nseg = max(1, int(math.ceil(abs(dt) / (math.pi * 0.5))))
    d = dt / nseg
    alpha = (4.0 / 3.0) * math.tan(d * 0.25)

    def pt_at(t):
        ex, ey = rx * math.cos(t), ry * math.sin(t)
        return (cp * ex - sp * ey + cx, sp * ex + cp * ey + cy)

    def deriv_at(t):
        ex, ey = -rx * math.sin(t), ry * math.cos(t)
        return (cp * ex - sp * ey, sp * ex + cp * ey)

    out = []
    for k in range(nseg):
        ta = t1 + k * d
        tb = t1 + (k + 1) * d
        pa = pt_at(ta)
        pb = pt_at(tb)
        da = deriv_at(ta)
        db = deriv_at(tb)
        out.append((
            "C",
            pa[0] + alpha * da[0], pa[1] + alpha * da[1],
            pb[0] - alpha * db[0], pb[1] - alpha * db[1],
            pb[0], pb[1],
        ))
    return out


def _parse_svg_path_verbs(d_str):
    """Parse SVG path 'd' into normalized float verbs: ('M',x,y), ('L',x,y), ('Q',cx,cy,x,y), ('C',...), ('Z',)."""
    # Careful with SVG arc flag syntax where '0' or '1' can be concatenated without spaces!
    verbs = []
    pos = 0
    n = len(d_str)
    cmd = None
    prev_cmd = ""
    x = y = sx = sy = 0.0
    cpx = cpy = 0.0

    def skip_ws_comma():
        nonlocal pos
        while pos < n and d_str[pos] in " \t\r\n,":
            pos += 1

    def read_num():
        nonlocal pos
        skip_ws_comma()
        m = _NUM_RE.match(d_str, pos)
        if not m:
            raise ValueError("expected number")
        pos = m.end()
        return float(m.group(0))

    def read_flag():
        nonlocal pos
        skip_ws_comma()
        if pos >= n or d_str[pos] not in "01":
            raise ValueError("expected arc flag")
        v = int(d_str[pos])
        pos += 1
        return v

    def has_next_num():
        skip_ws_comma()
        if pos >= n:
            return False
        ch = d_str[pos]
        return ch in "0123456789+-."

    while pos < n:
        skip_ws_comma()
        if pos >= n:
            break
        if d_str[pos].isalpha():
            cmd = d_str[pos]
            pos += 1
        elif cmd is None:
            break
        try:
            if cmd in ("M", "m"):
                nx, ny = read_num(), read_num()
                if cmd == "m":
                    nx += x; ny += y
                x, y = sx, sy = nx, ny
                verbs.append(("M", x, y))
                prev_cmd = cmd
                cmd = "L" if cmd == "M" else "l"
            elif cmd in ("L", "l"):
                nx, ny = read_num(), read_num()
                if cmd == "l":
                    nx += x; ny += y
                x, y = nx, ny
                verbs.append(("L", x, y))
                prev_cmd = cmd
            elif cmd in ("H", "h"):
                nx = read_num()
                if cmd == "h":
                    nx += x
                x = nx
                verbs.append(("L", x, y))
                prev_cmd = cmd
            elif cmd in ("V", "v"):
                ny = read_num()
                if cmd == "v":
                    ny += y
                y = ny
                verbs.append(("L", x, y))
                prev_cmd = cmd
            elif cmd in ("C", "c"):
                x1, y1 = read_num(), read_num()
                x2, y2 = read_num(), read_num()
                nx, ny = read_num(), read_num()
                if cmd == "c":
                    x1 += x; y1 += y; x2 += x; y2 += y; nx += x; ny += y
                verbs.append(("C", x1, y1, x2, y2, nx, ny))
                cpx, cpy = x2, y2
                x, y = nx, ny
                prev_cmd = cmd
            elif cmd in ("S", "s"):
                x1 = (2.0 * x - cpx) if prev_cmd in ("C", "c", "S", "s") else x
                y1 = (2.0 * y - cpy) if prev_cmd in ("C", "c", "S", "s") else y
                x2, y2 = read_num(), read_num()
                nx, ny = read_num(), read_num()
                if cmd == "s":
                    x2 += x; y2 += y; nx += x; ny += y
                verbs.append(("C", x1, y1, x2, y2, nx, ny))
                cpx, cpy = x2, y2
                x, y = nx, ny
                prev_cmd = cmd
            elif cmd in ("Q", "q"):
                qx, qy = read_num(), read_num()
                nx, ny = read_num(), read_num()
                if cmd == "q":
                    qx += x; qy += y; nx += x; ny += y
                verbs.append(("Q", qx, qy, nx, ny))
                cpx, cpy = qx, qy
                x, y = nx, ny
                prev_cmd = cmd
            elif cmd in ("T", "t"):
                qx = (2.0 * x - cpx) if prev_cmd in ("Q", "q", "T", "t") else x
                qy = (2.0 * y - cpy) if prev_cmd in ("Q", "q", "T", "t") else y
                nx, ny = read_num(), read_num()
                if cmd == "t":
                    nx += x; ny += y
                verbs.append(("Q", qx, qy, nx, ny))
                cpx, cpy = qx, qy
                x, y = nx, ny
                prev_cmd = cmd
            elif cmd in ("A", "a"):
                rx, ry = read_num(), read_num()
                rot = read_num()
                la = read_flag()
                sw = read_flag()
                nx, ny = read_num(), read_num()
                if cmd == "a":
                    nx += x; ny += y
                verbs.extend(_arc_to_cubics(x, y, rx, ry, rot, la, sw, nx, ny))
                x, y = nx, ny
                prev_cmd = cmd
            elif cmd in ("Z", "z"):
                verbs.append(("Z",))
                x, y = sx, sy
                prev_cmd = cmd
                cmd = None
            else:
                break
        except ValueError:
            break
    return verbs


def _elem_local_verbs(el):
    """Convert any SVG basic shape or <path> into normalized float path verbs in element-local coordinates."""
    tag = el.tag.split("}")[-1]
    if tag == "path":
        d = el.get("d", "")
        return _parse_svg_path_verbs(d) if d else []
    elif tag == "rect":
        x = _parse_num(el.get("x"), 0.0)
        y = _parse_num(el.get("y"), 0.0)
        w = _parse_num(el.get("width"), 0.0)
        h = _parse_num(el.get("height"), 0.0)
        if w <= 0 or h <= 0:
            return []
        rx_s, ry_s = el.get("rx"), el.get("ry")
        rx = _parse_num(rx_s, 0.0) if rx_s is not None else None
        ry = _parse_num(ry_s, 0.0) if ry_s is not None else None
        if rx is None and ry is None:
            rx = ry = 0.0
        elif rx is None:
            rx = ry
        elif ry is None:
            ry = rx
        rx = min(max(0.0, rx), w * 0.5)
        ry = min(max(0.0, ry), h * 0.5)
        if rx <= 1e-9 or ry <= 1e-9:
            return [("M", x, y), ("L", x + w, y), ("L", x + w, y + h), ("L", x, y + h), ("Z",)]
        k = 0.5522847498307936
        kx, ky = rx * k, ry * k
        return [
            ("M", x + rx, y),
            ("L", x + w - rx, y),
            ("C", x + w - rx + kx, y, x + w, y + ry - ky, x + w, y + ry),
            ("L", x + w, y + h - ry),
            ("C", x + w, y + h - ry + ky, x + w - rx + kx, y + h, x + w - rx, y + h),
            ("L", x + rx, y + h),
            ("C", x + rx - kx, y + h, x, y + h - ry + ky, x, y + h - ry),
            ("L", x, y + ry),
            ("C", x, y + ry - ky, x + rx - kx, y, x + rx, y),
            ("Z",),
        ]
    elif tag == "circle":
        cx, cy, r = _parse_num(el.get("cx"), 0.0), _parse_num(el.get("cy"), 0.0), _parse_num(el.get("r"), 0.0)
        if r <= 0:
            return []
        k = r * 0.5522847498307936
        return [
            ("M", cx + r, cy),
            ("C", cx + r, cy + k, cx + k, cy + r, cx, cy + r),
            ("C", cx - k, cy + r, cx - r, cy + k, cx - r, cy),
            ("C", cx - r, cy - k, cx - k, cy - r, cx, cy - r),
            ("C", cx + k, cy - r, cx + r, cy - k, cx + r, cy),
            ("Z",),
        ]
    elif tag == "ellipse":
        cx, cy = _parse_num(el.get("cx"), 0.0), _parse_num(el.get("cy"), 0.0)
        rx, ry = _parse_num(el.get("rx"), 0.0), _parse_num(el.get("ry"), 0.0)
        if rx <= 0 or ry <= 0:
            return []
        kx, ky = rx * 0.5522847498307936, ry * 0.5522847498307936
        return [
            ("M", cx + rx, cy),
            ("C", cx + rx, cy + ky, cx + kx, cy + ry, cx, cy + ry),
            ("C", cx - kx, cy + ry, cx - rx, cy + ky, cx - rx, cy),
            ("C", cx - rx, cy - ky, cx - kx, cy - ry, cx, cy - ry),
            ("C", cx + kx, cy - ry, cx + rx, cy - ky, cx + rx, cy),
            ("Z",),
        ]
    elif tag in ("polygon", "polyline"):
        nums = [float(x) for x in _NUM_RE.findall(el.get("points", ""))]
        if len(nums) < 4:
            return []
        vs = [("M", nums[0], nums[1])]
        for i in range(2, len(nums) - 1, 2):
            vs.append(("L", nums[i], nums[i + 1]))
        if tag == "polygon":
            vs.append(("Z",))
        return vs
    elif tag == "line":
        return [
            ("M", _parse_num(el.get("x1"), 0.0), _parse_num(el.get("y1"), 0.0)),
            ("L", _parse_num(el.get("x2"), 0.0), _parse_num(el.get("y2"), 0.0)),
        ]
    return []


def _verbs_bbox(verbs):
    """Exact local bounding box (x0, y0, x1, y1) of float verbs (sampling curves)."""
    xs, ys = [], []
    cx = cy = 0.0
    for v in verbs:
        t = v[0]
        if t in ("M", "L"):
            cx, cy = v[1], v[2]
            xs.append(cx); ys.append(cy)
        elif t == "Q":
            p0x, p0y, p1x, p1y, p2x, p2y = cx, cy, v[1], v[2], v[3], v[4]
            for k in range(9):
                u = k / 8.0; iu = 1.0 - u
                xs.append(iu*iu*p0x + 2*iu*u*p1x + u*u*p2x)
                ys.append(iu*iu*p0y + 2*iu*u*p1y + u*u*p2y)
            cx, cy = p2x, p2y
        elif t == "C":
            p0x, p0y, p1x, p1y, p2x, p2y, p3x, p3y = cx, cy, v[1], v[2], v[3], v[4], v[5], v[6]
            for k in range(9):
                u = k / 8.0; iu = 1.0 - u
                xs.append(iu**3*p0x + 3*iu*iu*u*p1x + 3*iu*u*u*p2x + u**3*p3x)
                ys.append(iu**3*p0y + 3*iu*iu*u*p1y + 3*iu*u*u*p2y + u**3*p3y)
            cx, cy = p3x, p3y
    if not xs:
        return (0.0, 0.0, 0.0, 0.0)
    return (min(xs), min(ys), max(xs), max(ys))


def _transform_verbs(verbs, m):
    """Affine-transform float path verbs -> GVEC 2 Q32.16 verb tuples."""
    out = []
    for v in verbs:
        t = v[0]
        if t == "M":
            px, py = _mat_apply(m, v[1], v[2])
            out.append((gvec.VERB_MOVE, gvec.float_to_q16(px), gvec.float_to_q16(py)))
        elif t == "L":
            px, py = _mat_apply(m, v[1], v[2])
            out.append((gvec.VERB_LINE, gvec.float_to_q16(px), gvec.float_to_q16(py)))
        elif t == "Q":
            qx, qy = _mat_apply(m, v[1], v[2])
            px, py = _mat_apply(m, v[3], v[4])
            out.append((gvec.VERB_QUAD, gvec.float_to_q16(qx), gvec.float_to_q16(qy),
                        gvec.float_to_q16(px), gvec.float_to_q16(py)))
        elif t == "C":
            x1, y1 = _mat_apply(m, v[1], v[2])
            x2, y2 = _mat_apply(m, v[3], v[4])
            px, py = _mat_apply(m, v[5], v[6])
            out.append((gvec.VERB_CUBIC,
                        gvec.float_to_q16(x1), gvec.float_to_q16(y1),
                        gvec.float_to_q16(x2), gvec.float_to_q16(y2),
                        gvec.float_to_q16(px), gvec.float_to_q16(py)))
        elif t == "Z":
            out.append((gvec.VERB_CLOSE,))
    # Sanitize: ensure valid GVEC 2 path (must start with MOVE, no drawing after CLOSE without MOVE)
    clean = []
    has_move = False
    after_close = False
    last_m = (0, 0)
    for v in out:
        vt = v[0]
        if vt == gvec.VERB_MOVE:
            clean.append(v)
            last_m = (v[1], v[2])
            has_move = True
            after_close = False
        elif vt == gvec.VERB_CLOSE:
            if has_move and not after_close:
                clean.append(v)
                after_close = True
        else:
            if not has_move:
                clean.append((gvec.VERB_MOVE, 0, 0))
                last_m = (0, 0)
                has_move = True
                after_close = False
            elif after_close:
                clean.append((gvec.VERB_MOVE, last_m[0], last_m[1]))
                after_close = False
            clean.append(v)
    return tuple(clean)


def _luma_mask_rgba(rgba):
    """Convert SVG luminance mask RGBA -> white + alpha = a * Rec.709 luma."""
    r, g, b, a = rgba
    luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
    ea = max(0, min(255, int(round(a * luma))))
    return (255, 255, 255, ea)


def import_svg_to_gvec_doc(svg_path, png_pool=None, use_pack_blobs=False):
    """
    Import an SVG file into a validated GvecDocument.
    If use_pack_blobs=True and png_pool is a dict (sha12 -> (blob_id, png_bytes)),
    rasters reference the shared pack blob table for compact .gvp deduplication.
    """
    raw = Path(svg_path).read_bytes()
    root = ET.fromstring(raw)

    vb = root.get("viewBox")
    if vb:
        nums = [float(x) for x in _NUM_RE.findall(vb)]
        if len(nums) == 4 and nums[2] > 0 and nums[3] > 0:
            vx, vy, vw, vh = nums
        else:
            vx, vy, vw, vh = 0.0, 0.0, 64.0, 64.0
    else:
        vw = _parse_num(root.get("width"), 64.0) or 64.0
        vh = _parse_num(root.get("height"), 64.0) or 64.0
        vx, vy = 0.0, 0.0

    # Normalize canvas to positive (vw, vh), translating by (-vx, -vy)
    doc = gvec.GvecDocument(gvec.float_to_q16(vw), gvec.float_to_q16(vh))
    base_m = [1.0, 0.0, 0.0, 1.0, -vx, -vy]

    # Collect CSS rules, defs by ID, gradients, filters, patterns, masks, clipPaths
    css_classes = {}
    defs_by_id = {}
    raw_grads = {}
    filters = {}
    patterns = {}

    for el in root.iter():
        eid = el.get("id")
        if eid:
            defs_by_id[eid] = el
        tag = el.tag.split("}")[-1]
        if tag == "style" and el.text:
            for cls, body in re.findall(r'\.([A-Za-z0-9_-]+)\s*\{([^}]*)\}', el.text):
                css_classes[cls] = _parse_style(body)
        elif tag in ("linearGradient", "radialGradient") and eid:
            stops = []
            for ch in el:
                if ch.tag.split("}")[-1] == "stop":
                    st = _parse_style(ch.get("style", ""))
                    # CSS precedence: inline style overrides presentation attributes!
                    sc_s = st.get("stop-color") or ch.get("stop-color") or "#000000"
                    so_s = st.get("stop-opacity") or ch.get("stop-opacity")
                    col = _parse_color_rgba(sc_s) or (0, 0, 0, 255)
                    op = _parse_num(so_s, 1.0)
                    off_s = (ch.get("offset") or "0").strip()
                    off = float(off_s[:-1]) / 100.0 if off_s.endswith("%") else _parse_num(off_s, 0.0)
                    off = max(0.0, min(1.0, off))
                    a = max(0, min(255, int(round(col[3] * max(0.0, min(1.0, op))))))
                    stops.append((off, (col[0], col[1], col[2], a)))
            href = el.get("{http://www.w3.org/1999/xlink}href") or el.get("href") or ""
            raw_grads[eid] = {
                "kind": tag, "el": el, "stops": stops,
                "href": href[1:] if href.startswith("#") else None,
            }
        elif tag == "filter" and eid:
            # Analyze filter chain: pure blur OR outer drop shadow (never misclassify Figma inner shadows!)
            blurs = []
            dx_off = dy_off = 0.0
            has_offset = False
            shadow_color = None
            has_inner_shadow = False
            has_source_graphic_blend = False
            for ch in el:
                ct = ch.tag.split("}")[-1]
                if ct == "feGaussianBlur":
                    sd_s = ch.get("stdDeviation") or "0"
                    sd_nums = [float(x) for x in _NUM_RE.findall(sd_s)]
                    if sd_nums:
                        blurs.append(sum(sd_nums) / len(sd_nums))
                elif ct == "feOffset":
                    dx_off = _parse_num(ch.get("dx"), 0.0)
                    dy_off = _parse_num(ch.get("dy"), 0.0)
                    has_offset = True
                elif ct == "feDropShadow":
                    dx_off = _parse_num(ch.get("dx"), 0.0)
                    dy_off = _parse_num(ch.get("dy"), 0.0)
                    sd_nums = [float(x) for x in _NUM_RE.findall(ch.get("stdDeviation") or "0")]
                    if sd_nums:
                        blurs.append(sum(sd_nums) / len(sd_nums))
                    fc = _parse_color_rgba(ch.get("flood-color") or "#000000") or (0, 0, 0, 255)
                    fo = _parse_num(ch.get("flood-opacity"), 1.0)
                    shadow_color = (fc[0], fc[1], fc[2], max(0, min(255, int(round(fc[3] * fo)))))
                elif ct == "feFlood":
                    fc = _parse_color_rgba(ch.get("flood-color") or "#000000") or (0, 0, 0, 255)
                    fo = _parse_num(ch.get("flood-opacity"), 1.0)
                    if fo > 0.0:
                        shadow_color = (fc[0], fc[1], fc[2], max(0, min(255, int(round(fc[3] * fo)))))
                elif ct == "feColorMatrix":
                    vals = [float(x) for x in _NUM_RE.findall(ch.get("values") or "")]
                    if len(vals) == 20 and ch.get("result") != "hardAlpha":
                        a_sc = max(0.0, min(1.0, vals[18]))
                        sr = max(0, min(255, int(round(vals[4] * 255.0))))
                        sg = max(0, min(255, int(round(vals[9] * 255.0))))
                        sb = max(0, min(255, int(round(vals[14] * 255.0))))
                        if shadow_color is None:
                            shadow_color = (sr, sg, sb, int(round(a_sc * 255.0)))
                elif ct == "feComposite":
                    if ch.get("operator") == "arithmetic":
                        has_inner_shadow = True
                    if ch.get("in") == "SourceGraphic" or ch.get("in2") == "SourceGraphic":
                        has_source_graphic_blend = True
                elif ct == "feBlend":
                    if ch.get("in") == "SourceGraphic" or ch.get("in2") == "shape":
                        has_source_graphic_blend = True
            if shadow_color is not None and has_offset and not has_inner_shadow:
                sd = blurs[0] if blurs else 0.0
                filters[eid] = ("shadow", dx_off, dy_off, sd, shadow_color)
            elif blurs and not has_inner_shadow and not has_source_graphic_blend:
                filters[eid] = ("blur", blurs[0])
        elif tag == "pattern" and eid:
            href = el.get("{http://www.w3.org/1999/xlink}href") or el.get("href") or ""
            patterns[eid] = {"el": el, "href": href[1:] if href.startswith("#") else None}

    def resolve_grad(gid, depth=0):
        if gid not in raw_grads or depth > 12:
            return None
        g = raw_grads[gid]
        el = g["el"]
        parent = resolve_grad(g["href"], depth + 1) if g["href"] else None
        stops = g["stops"] if g["stops"] else (parent["stops"] if parent else [])
        if not stops:
            return None
        def pick(attr):
            v = el.get(attr)
            if v is not None:
                return v
            return parent[attr] if parent else None
        gt_s = el.get("gradientTransform")
        gmat = _parse_transform(gt_s) if gt_s else (parent["gmat"] if parent else _mat_id())
        units = el.get("gradientUnits") or (parent["units"] if parent else "objectBoundingBox")
        interp = el.get("color-interpolation") or (parent["interp"] if parent else "sRGB")
        return {
            "kind": g["kind"], "stops": stops, "units": units, "gmat": gmat, "interp": interp,
            "x1": pick("x1"), "y1": pick("y1"), "x2": pick("x2"), "y2": pick("y2"),
            "cx": pick("cx"), "cy": pick("cy"), "r": pick("r"),
        }

    def resolve_pattern(pid, depth=0):
        if pid not in patterns or depth > 8:
            return None
        p = patterns[pid]
        el = p["el"]
        parent = resolve_pattern(p["href"], depth + 1) if p["href"] else None
        children = list(el) if len(el) > 0 else (parent["children"] if parent else [])
        pt_s = el.get("patternTransform")
        pmat = _parse_transform(pt_s) if pt_s else (parent["pmat"] if parent else _mat_id())
        units = el.get("patternUnits") or (parent["units"] if parent else "objectBoundingBox")
        return {
            "children": children, "pmat": pmat, "units": units,
            "w": _parse_num(el.get("width"), parent["w"] if parent else 0.0),
            "h": _parse_num(el.get("height"), parent["h"] if parent else 0.0),
        }

    def register_grad(kind, space, p0, p1, p2, p3, stops_raw, luma_mask=False):
        # Normalize stops: sort nondecreasing, ensure 0 and 1 endpoints, <= 256 stops
        st = sorted(stops_raw, key=lambda s: s[0])
        norm = []
        for off, rgba in st:
            if luma_mask:
                rgba = _luma_mask_rgba(rgba)
            norm.append((gvec.float_to_q16(max(0.0, min(1.0, off))), rgba))
        if norm[0][0] > 0:
            norm.insert(0, (0, norm[0][1]))
        if norm[-1][0] < gvec.Q16_ONE:
            norm.append((gvec.Q16_ONE, norm[-1][1]))
        if len(norm) > gvec.MAX_STOPS:
            norm = norm[:gvec.MAX_STOPS - 1] + [norm[-1]]
        gidx = len(doc.gradients)
        doc.gradients.append({
            "kind": kind, "space": space,
            "p0": gvec.float_to_q16(p0), "p1": gvec.float_to_q16(p1),
            "p2": gvec.float_to_q16(p2), "p3": gvec.float_to_q16(p3),
            "stops": norm,
        })
        return gidx

    local_raster_by_hash = {}

    def register_png(png_bytes):
        h = hashlib.sha256(png_bytes).hexdigest()[:12]
        if h in local_raster_by_hash:
            return local_raster_by_hash[h]
        ridx = len(doc.rasters)
        if use_pack_blobs and png_pool is not None:
            if h not in png_pool:
                png_pool[h] = (len(png_pool), png_bytes)
            doc.rasters.append({"mode": "pack", "data": png_pool[h][0]})
        else:
            doc.rasters.append({"mode": "png", "data": png_bytes})
        local_raster_by_hash[h] = ridx
        return ridx

    def get_prop(node, st, name, inherited):
        # SVG CSS cascade: inline style > class rule > attribute > inherited
        if name in st and st[name] != "inherit":
            return st[name]
        v = node.get(name)
        if v is not None and v != "inherit":
            return v
        return inherited

    def emit_shape_pass(out_cmds, local_verbs, m_elem, paint_str, eff_op, rule, is_stroke,
                        sw, cap, join, miter, dash_off, dash_lens, flt_info, blend_mode,
                        cur_color, luma_mask):
        if not paint_str or paint_str.strip().lower() == "none" or eff_op <= 1e-4:
            return
        if not local_verbs:
            return

        # Pattern fill (e.g. user-trash.svg)
        pid = _extract_url_id(paint_str)
        if pid and pid in patterns and not is_stroke:
            pat = resolve_pattern(pid)
            if pat and pat["children"]:
                qverbs = _transform_verbs(local_verbs, m_elem)
                if qverbs:
                    out_cmds.append(("push",))
                    out_cmds.append(("clip", rule, qverbs))
                    pm = _mat_mul(m_elem, pat["pmat"])
                    for pch in pat["children"]:
                        walk(pch, out_cmds, pm, "#000000", "none", 1.0, "butt", "miter", 4.0,
                             0.0, (), "nonzero", (0, 0, 0, 255), luma_mask, 0)
                    out_cmds.append(("unclip",))
                    out_cmds.append(("pop",))
            return

        # Determine paint + space
        out_cmds.append(("push",))
        if blend_mode != gvec.BLEND_SRC_OVER:
            out_cmds.append(("blend", blend_mode))
        out_cmds.append(("opacity", gvec.float_to_q16(max(0.0, min(1.0, eff_op)))))
        out_cmds.append(("winding", rule))

        # Handle filter (blur or shadow) in element-local units (adjusted if we switch to grad space)
        use_m = m_elem
        shape_verbs = local_verbs
        paint_cmd = None
        fallback_solid = None

        if pid and pid in raw_grads:
            gr = resolve_grad(pid)
            if gr is None:
                out_cmds.pop()
                return
            if len(gr["stops"]) == 1:
                rgba = gr["stops"][0][1]
                if luma_mask:
                    rgba = _luma_mask_rgba(rgba)
                fallback_solid = rgba
            else:
                bx0, by0, bx1, by1 = _verbs_bbox(local_verbs)
                bw, bh = bx1 - bx0, by1 - by0
                def pb(s, d):
                    if s is None:
                        return d
                    s = s.strip()
                    return float(s[:-1]) / 100.0 if s.endswith("%") else _parse_num(s, d)

                if gr["units"] == "userSpaceOnUse":
                    m_grad = _mat_mul(m_elem, gr["gmat"])
                    if gr["kind"] == "linearGradient":
                        p0, p1 = _parse_num(gr["x1"], 0.0), _parse_num(gr["y1"], 0.0)
                        p2, p3 = _parse_num(gr["x2"], vw), _parse_num(gr["y2"], 0.0)
                    else:
                        p0, p1 = _parse_num(gr["cx"], vw * 0.5), _parse_num(gr["cy"], vh * 0.5)
                        p2, p3 = _parse_num(gr["r"], vw * 0.5), 0.0
                else:
                    if bw <= 1e-9 or bh <= 1e-9:
                        rgba = gr["stops"][-1][1]
                        if luma_mask:
                            rgba = _luma_mask_rgba(rgba)
                        fallback_solid = rgba
                        m_grad = m_elem
                        p0 = p1 = p2 = p3 = 0.0
                    else:
                        bm = [bw, 0.0, 0.0, bh, bx0, by0]
                        m_grad = _mat_mul(m_elem, _mat_mul(bm, gr["gmat"]))
                        if gr["kind"] == "linearGradient":
                            p0, p1 = pb(gr["x1"], 0.0), pb(gr["y1"], 0.0)
                            p2, p3 = pb(gr["x2"], 1.0), pb(gr["y2"], 0.0)
                        else:
                            p0, p1 = pb(gr["cx"], 0.5), pb(gr["cy"], 0.5)
                            p2, p3 = pb(gr["r"], 0.5), 0.0

                if fallback_solid is None:
                    # Check degenerate gradient
                    if gr["kind"] == "linearGradient" and abs(p2 - p0) < 1e-6 and abs(p3 - p1) < 1e-6:
                        rgba = gr["stops"][-1][1]
                        fallback_solid = _luma_mask_rgba(rgba) if luma_mask else rgba
                    elif gr["kind"] == "radialGradient" and p2 <= 1e-6:
                        rgba = gr["stops"][-1][1]
                        fallback_solid = _luma_mask_rgba(rgba) if luma_mask else rgba
                    else:
                        # Check CTM coefficient limits in GVEC 2 (<= 4096)
                        inv_mg = _mat_inv(m_grad)
                        max_c = max(abs(c) for c in m_grad[:4])
                        max_t = max(abs(c) for c in m_grad[4:])
                        if inv_mg is None or max_c > 4000.0 or max_t > 1000000.0 or is_stroke:
                            # Fallback for extreme singular/stroke gradients: transform grad endpoints directly into canvas space!
                            space = gvec.GRAD_SPACE_LINEAR if gr["interp"].lower() == "linearrgb" else gvec.GRAD_SPACE_SRGB
                            if gr["kind"] == "linearGradient":
                                gp0 = _mat_apply(m_grad, p0, p1)
                                gp1 = _mat_apply(m_grad, p2, p3)
                                if abs(gp1[0] - gp0[0]) < 1e-5 and abs(gp1[1] - gp0[1]) < 1e-5:
                                    rgba = gr["stops"][-1][1]
                                    fallback_solid = _luma_mask_rgba(rgba) if luma_mask else rgba
                                else:
                                    gidx = register_grad(gvec.GRAD_LINEAR, space, gp0[0], gp0[1], gp1[0], gp1[1], gr["stops"], luma_mask)
                                    paint_cmd = (gvec.PAINT_GRADIENT, gidx)
                                    use_m = _mat_id()
                                    # Transform geometry into canvas space (so stroke width scaled by m_elem)
                                    shape_verbs = None
                                    qverbs_direct = _transform_verbs(local_verbs, m_elem)
                            else:
                                gc = _mat_apply(m_grad, p0, p1)
                                gr_s = p2 * math.sqrt(max(1e-12, abs(m_grad[0] * m_grad[3] - m_grad[1] * m_grad[2])))
                                gidx = register_grad(gvec.GRAD_RADIAL, space, gc[0], gc[1], max(1e-4, gr_s), 0.0, gr["stops"], luma_mask)
                                paint_cmd = (gvec.PAINT_GRADIENT, gidx)
                                use_m = _mat_id()
                                shape_verbs = None
                                qverbs_direct = _transform_verbs(local_verbs, m_elem)
                        else:
                            # Exact affine gradient via CTM = m_grad, geometry in inv(m_grad)*m_elem space!
                            space = gvec.GRAD_SPACE_LINEAR if gr["interp"].lower() == "linearrgb" else gvec.GRAD_SPACE_SRGB
                            gkind = gvec.GRAD_LINEAR if gr["kind"] == "linearGradient" else gvec.GRAD_RADIAL
                            gidx = register_grad(gkind, space, p0, p1, p2, p3, gr["stops"], luma_mask)
                            paint_cmd = (gvec.PAINT_GRADIENT, gidx)
                            use_m = m_grad
                            rel_m = _mat_mul(inv_mg, m_elem)
                            shape_verbs = None
                            qverbs_direct = _transform_verbs(local_verbs, rel_m)
        else:
            rgba = _parse_color_rgba(paint_str, cur_color)
            if rgba is None:
                # Unknown url(#...) or invalid color
                while out_cmds and out_cmds[-1] != ("push",):
                    out_cmds.pop()
                if out_cmds:
                    out_cmds.pop()
                return
            if luma_mask:
                rgba = _luma_mask_rgba(rgba)
            fallback_solid = rgba

        if fallback_solid is not None:
            paint_cmd = (gvec.PAINT_COLOR, fallback_solid)
            # For solid color, keep element transform in CTM if well-behaved (preserves stroke width!)
            max_c = max(abs(c) for c in m_elem[:4])
            max_t = max(abs(c) for c in m_elem[4:])
            det = abs(m_elem[0] * m_elem[3] - m_elem[1] * m_elem[2])
            if det > 1e-12 and max_c <= 4000.0 and max_t <= 1000000.0:
                use_m = m_elem
                qverbs_direct = _transform_verbs(local_verbs, _mat_id())
            else:
                use_m = _mat_id()
                qverbs_direct = _transform_verbs(local_verbs, m_elem)

        if not qverbs_direct:
            while out_cmds and out_cmds[-1] != ("push",):
                out_cmds.pop()
            if out_cmds:
                out_cmds.pop()
            return

        # Apply CTM (if non-identity)
        if any(abs(use_m[k] - _mat_id()[k]) > 1e-6 for k in range(6)):
            out_cmds.append(("matrix", *[gvec.float_to_q16(c) for c in use_m]))

        # Apply filter (convert blur radius into use_m's local units so blur * s(use_m) == blur_svg * s(m_elem)!)
        if flt_info is not None:
            s_elem = gvec._mat_max_singular(m_elem)
            s_use = max(1e-6, gvec._mat_max_singular(use_m))
            # Scale into normalized 64px reference units to detect sub-pixel Inkscape micro-blurs (< 0.45px)
            ref_scale = 64.0 / max(vw, vh, 1e-6)
            if flt_info[0] == "blur":
                sd_ref = flt_info[1] * s_elem * ref_scale
                if sd_ref >= 0.45:
                    # Variance-matched box radius = sqrt(3) * stdDeviation
                    r_canvas = flt_info[1] * 1.4142135 * s_elem
                    r_local = r_canvas / s_use
                    if r_local > 1e-4:
                        out_cmds.append(("blur", gvec.float_to_q16(r_local)))
            elif flt_info[0] == "shadow":
                _, sdx, sdy, sd, srgba = flt_info
                r_local = (sd * 1.4142135 * s_elem) / s_use if (sd * s_elem * ref_scale) >= 0.45 else 0.0
                # Convert (sdx, sdy) from m_elem linear space to use_m linear space
                dx_c = m_elem[0] * sdx + m_elem[2] * sdy
                dy_c = m_elem[1] * sdx + m_elem[3] * sdy
                inv_u = _mat_inv([use_m[0], use_m[1], use_m[2], use_m[3], 0.0, 0.0])
                if inv_u:
                    ldx, ldy = inv_u[0] * dx_c + inv_u[2] * dy_c, inv_u[1] * dx_c + inv_u[3] * dy_c
                else:
                    ldx, ldy = sdx, sdy
                out_cmds.append(("shadow", True, gvec.float_to_q16(ldx), gvec.float_to_q16(ldy),
                                 gvec.float_to_q16(max(0.0, r_local)), srgba))

        if is_stroke:
            # Adjust stroke width if geometry was pre-transformed to canvas space
            sw_eff = sw
            if use_m == _mat_id() and m_elem != _mat_id():
                sw_eff = sw * math.sqrt(max(1e-12, abs(m_elem[0] * m_elem[3] - m_elem[1] * m_elem[2])))
            if sw_eff <= 1e-5:
                while out_cmds and out_cmds[-1] != ("push",):
                    out_cmds.pop()
                if out_cmds:
                    out_cmds.pop()
                return
            out_cmds.append(("fill", gvec.PAINT_NONE, None))
            out_cmds.append(("stroke", paint_cmd[0], paint_cmd[1]))
            out_cmds.append(("width", gvec.float_to_q16(sw_eff)))
            out_cmds.append(("cap", cap))
            out_cmds.append(("join", join))
            out_cmds.append(("miter", gvec.float_to_q16(max(1.0, miter))))
            if dash_lens:
                scale_d = (sw_eff / sw) if sw > 1e-9 else 1.0
                out_cmds.append(("dash", gvec.float_to_q16(dash_off * scale_d),
                                 tuple(gvec.float_to_q16(max(1e-4, d * scale_d)) for d in dash_lens[:gvec.MAX_DASH])))
            else:
                out_cmds.append(("dash", 0, ()))
        else:
            out_cmds.append(("fill", paint_cmd[0], paint_cmd[1]))
            out_cmds.append(("stroke", gvec.PAINT_NONE, None))

        out_cmds.append(("path", qverbs_direct))
        out_cmds.append(("pop",))

    def walk(node, out_cmds, cur_m, inh_fill, inh_stroke, inh_sw, inh_cap, inh_join, inh_miter,
             inh_dash_off, inh_dash_lens, inh_rule, inh_color, luma_mask, depth):
        if depth > 24:
            return
        tag = node.tag.split("}")[-1]
        if tag in ("defs", "clipPath", "mask", "filter", "linearGradient", "radialGradient",
                   "pattern", "metadata", "title", "desc", "style", "namedview"):
            return

        # Merge CSS class rules + inline style (inline style wins over class)
        st = {}
        for cls in (node.get("class") or "").split():
            if cls in css_classes:
                st.update(css_classes[cls])
        st.update(_parse_style(node.get("style", "")))

        if get_prop(node, st, "display", "") == "none" or get_prop(node, st, "visibility", "") == "hidden":
            return

        m = _mat_mul(cur_m, _parse_transform(node.get("transform", "")))
        node_op = max(0.0, min(1.0, _parse_num(get_prop(node, st, "opacity", None), 1.0)))
        if node_op <= 1e-4:
            return

        col_s = get_prop(node, st, "color", None)
        cur_color = _parse_color_rgba(col_s, inh_color) if col_s else inh_color
        if cur_color is None:
            cur_color = inh_color

        fill = get_prop(node, st, "fill", inh_fill)
        stroke = get_prop(node, st, "stroke", inh_stroke)
        sw = _parse_num(get_prop(node, st, "stroke-width", None), inh_sw)
        fill_op = max(0.0, min(1.0, _parse_num(get_prop(node, st, "fill-opacity", None), 1.0)))
        stroke_op = max(0.0, min(1.0, _parse_num(get_prop(node, st, "stroke-opacity", None), 1.0)))
        rule_s = get_prop(node, st, "fill-rule", inh_rule)
        rule = gvec.WIND_EVENODD if rule_s == "evenodd" else gvec.WIND_NONZERO

        cap_s = get_prop(node, st, "stroke-linecap", inh_cap)
        cap = {"butt": gvec.CAP_BUTT, "round": gvec.CAP_ROUND, "square": gvec.CAP_SQUARE}.get(cap_s, gvec.CAP_BUTT)
        join_s = get_prop(node, st, "stroke-linejoin", inh_join)
        join = {"miter": gvec.JOIN_MITER, "round": gvec.JOIN_ROUND, "bevel": gvec.JOIN_BEVEL}.get(join_s, gvec.JOIN_MITER)
        miter = _parse_num(get_prop(node, st, "stroke-miterlimit", None), inh_miter)

        dash_s = get_prop(node, st, "stroke-dasharray", None)
        if dash_s is not None:
            if dash_s.strip().lower() == "none":
                dash_lens = ()
            else:
                dl = [float(x) for x in _NUM_RE.findall(dash_s)]
                dl = [v for v in dl if v > 0]
                if len(dl) % 2 == 1:
                    dl = dl + dl
                dash_lens = tuple(dl[:gvec.MAX_DASH])
        else:
            dash_lens = inh_dash_lens
        dash_off = _parse_num(get_prop(node, st, "stroke-dashoffset", None), inh_dash_off)

        bm_s = get_prop(node, st, "mix-blend-mode", "normal").strip().lower()
        blend_mode = {"multiply": gvec.BLEND_MULTIPLY, "screen": gvec.BLEND_SCREEN}.get(bm_s, gvec.BLEND_SRC_OVER)

        flt_s = get_prop(node, st, "filter", "")
        flt_id = _extract_url_id(flt_s)
        flt_info = filters.get(flt_id) if flt_id else None

        # Optional clip-path
        pushed_clip = False
        cp_id = _extract_url_id(get_prop(node, st, "clip-path", ""))
        if cp_id and cp_id in defs_by_id:
            cel = defs_by_id[cp_id]
            c_verbs = []
            c_rule = gvec.WIND_NONZERO
            for ch in cel:
                cm = _mat_mul(m, _parse_transform(ch.get("transform", "")))
                cst = _parse_style(ch.get("style", ""))
                if (cst.get("clip-rule") or ch.get("clip-rule")) == "evenodd":
                    c_rule = gvec.WIND_EVENODD
                vs = _elem_local_verbs(ch)
                if vs:
                    c_verbs.extend(_transform_verbs(vs, cm))
            if c_verbs:
                out_cmds.append(("clip", c_rule, tuple(c_verbs)))
                pushed_clip = True

        # Optional mask -> GVEC 2 `mask 0 0 vw vh ... content ... end`
        mask_id = _extract_url_id(get_prop(node, st, "mask", ""))
        target_cmds = out_cmds
        mask_wrap = None
        if mask_id and mask_id in defs_by_id:
            mel = defs_by_id[mask_id]
            m_type = (_parse_style(mel.get("style", "")).get("mask-type") or mel.get("mask-type") or "luminance").lower()
            use_luma = (m_type != "alpha")
            mask_cmds = []
            for mch in mel:
                walk(mch, mask_cmds, m, "#000000", "none", 1.0, "butt", "miter", 4.0,
                     0.0, (), "nonzero", (0, 0, 0, 255), use_luma, depth + 1)
            content_cmds = []
            mask_wrap = (mask_cmds, content_cmds)
            target_cmds = content_cmds

        # Isolated group opacity (<g opacity < 1>) -> GVEC 2 `layer`!
        layer_wrap = None
        if tag in ("svg", "g", "a", "use") and node_op < 0.999:
            lcmds = []
            layer_wrap = (node_op, lcmds)
            target_cmds = lcmds
            elem_op = 1.0
        else:
            elem_op = node_op

        if tag in ("svg", "g", "a"):
            # If filter is on a <g>, propagate blur/shadow to children
            for ch in node:
                if flt_info is not None and not ch.get("filter") and "filter:" not in (ch.get("style") or ""):
                    # Apply group filter to child if child has none
                    prev_f = ch.get("filter")
                    ch.set("filter", f"url(#{flt_id})")
                    walk(ch, target_cmds, m, fill, stroke, sw, cap_s, join_s, miter,
                         dash_off, dash_lens, rule_s, cur_color, luma_mask, depth + 1)
                    if prev_f is None:
                        del ch.attrib["filter"]
                else:
                    walk(ch, target_cmds, m, fill, stroke, sw, cap_s, join_s, miter,
                         dash_off, dash_lens, rule_s, cur_color, luma_mask, depth + 1)
        elif tag == "use":
            href = node.get("{http://www.w3.org/1999/xlink}href") or node.get("href") or ""
            if href.startswith("#") and href[1:] in defs_by_id:
                ux, uy = _parse_num(node.get("x"), 0.0), _parse_num(node.get("y"), 0.0)
                um = _mat_mul(m, [1.0, 0.0, 0.0, 1.0, ux, uy])
                walk(defs_by_id[href[1:]], target_cmds, um, fill, stroke, sw, cap_s, join_s, miter,
                     dash_off, dash_lens, rule_s, cur_color, luma_mask, depth + 1)
        elif tag == "image":
            href = node.get("{http://www.w3.org/1999/xlink}href") or node.get("href") or ""
            if "data:image/png;base64," in href:
                b64 = re.sub(r'\s+', '', href.split("data:image/png;base64,", 1)[1])
                try:
                    png_bytes = base64.b64decode(b64)
                    # Validate PNG before embedding
                    gvec.decode_png_rgba(png_bytes)
                    ridx = register_png(png_bytes)
                    ix = _parse_num(node.get("x"), 0.0)
                    iy = _parse_num(node.get("y"), 0.0)
                    iw = _parse_num(node.get("width"), vw)
                    ih = _parse_num(node.get("height"), vh)
                    if iw > 0 and ih > 0:
                        target_cmds.append(("push",))
                        if blend_mode != gvec.BLEND_SRC_OVER:
                            target_cmds.append(("blend", blend_mode))
                        if elem_op < 0.999:
                            target_cmds.append(("opacity", gvec.float_to_q16(elem_op)))
                        if any(abs(m[k] - _mat_id()[k]) > 1e-6 for k in range(6)):
                            target_cmds.append(("matrix", *[gvec.float_to_q16(c) for c in m]))
                        target_cmds.append(("image", ridx,
                                            gvec.float_to_q16(ix), gvec.float_to_q16(iy),
                                            gvec.float_to_q16(iw), gvec.float_to_q16(ih)))
                        target_cmds.append(("pop",))
                except Exception:
                    pass
        else:
            local_verbs = _elem_local_verbs(node)
            if local_verbs:
                po = get_prop(node, st, "paint-order", "normal").strip().lower()
                stroke_first = po.startswith("stroke")
                passes = [True, False] if stroke_first else [False, True]
                for is_st in passes:
                    if not is_st:
                        emit_shape_pass(target_cmds, local_verbs, m, fill, elem_op * fill_op, rule,
                                        False, sw, cap, join, miter, dash_off, dash_lens,
                                        flt_info, blend_mode, cur_color, luma_mask)
                    else:
                        emit_shape_pass(target_cmds, local_verbs, m, stroke, elem_op * stroke_op, rule,
                                        True, sw, cap, join, miter, dash_off, dash_lens,
                                        flt_info, blend_mode, cur_color, luma_mask)

        # Unwind layer & mask & clip wrappers
        if layer_wrap is not None:
            lop, lcmds = layer_wrap
            dest = mask_wrap[1] if mask_wrap is not None else out_cmds
            if lcmds:
                dest.append(("layer", 0, 0, gvec.float_to_q16(vw), gvec.float_to_q16(vh),
                             gvec.float_to_q16(lop), lcmds))
        if mask_wrap is not None:
            mcmds, ccmds = mask_wrap
            if mcmds and ccmds:
                out_cmds.append(("mask", 0, 0, gvec.float_to_q16(vw), gvec.float_to_q16(vh),
                                 mcmds, ccmds))
        if pushed_clip:
            out_cmds.append(("unclip",))

    walk(root, doc.commands, base_m, "#000000", "none", 1.0, "butt", "miter", 4.0,
         0.0, (), "nonzero", (0, 0, 0, 255), False, 0)
    return doc


def serialize_gvec_text(doc: gvec.GvecDocument) -> str:
    """Serialize any GvecDocument to canonical human-readable GVEC 2 UTF-8 text."""
    fq = gvec.format_q16

    def fmt_rgba(c):
        if c[3] == 255:
            return f"#{c[0]:02X}{c[1]:02X}{c[2]:02X}"
        return f"#{c[0]:02X}{c[1]:02X}{c[2]:02X}{c[3]:02X}"

    def fmt_paint(pk, pv):
        if pk == gvec.PAINT_NONE:
            return "none"
        if pk == gvec.PAINT_COLOR:
            return fmt_rgba(pv)
        return f"@g{pv}"

    lines = [
        "gvec 2",
        f"canvas {fq(doc.canvas_w)} {fq(doc.canvas_h)}",
    ]

    for i, g in enumerate(doc.gradients):
        if g["kind"] == gvec.GRAD_LINEAR:
            lines.append(f"linear g{i} {fq(g['p0'])} {fq(g['p1'])} {fq(g['p2'])} {fq(g['p3'])}")
        elif g["kind"] == gvec.GRAD_RADIAL:
            lines.append(f"radial g{i} {fq(g['p0'])} {fq(g['p1'])} {fq(g['p2'])}")
        else:
            lines.append(f"conic g{i} {fq(g['p0'])} {fq(g['p1'])} {fq(g['p2'])}")
        if g["space"] == gvec.GRAD_SPACE_SRGB:
            lines.append("    space srgb")
        for off, rgba in g["stops"]:
            lines.append(f"    stop {fq(off)} {fmt_rgba(rgba)}")
        lines.append("end")

    for i, r in enumerate(doc.rasters):
        if r["mode"] == "png":
            lines.append(f"raster r{i} png")
            b64 = base64.b64encode(r["data"]).decode("ascii")
            for pos in range(0, len(b64), 76):
                lines.append("    " + b64[pos:pos + 76])
            lines.append("end")

    def emit_verbs(verbs, ind):
        for v in verbs:
            vt = v[0]
            if vt == gvec.VERB_MOVE:
                lines.append(f"{ind}M {fq(v[1])} {fq(v[2])}")
            elif vt == gvec.VERB_LINE:
                lines.append(f"{ind}L {fq(v[1])} {fq(v[2])}")
            elif vt == gvec.VERB_QUAD:
                lines.append(f"{ind}Q {fq(v[1])} {fq(v[2])} {fq(v[3])} {fq(v[4])}")
            elif vt == gvec.VERB_CUBIC:
                lines.append(f"{ind}C {fq(v[1])} {fq(v[2])} {fq(v[3])} {fq(v[4])} {fq(v[5])} {fq(v[6])}")
            elif vt == gvec.VERB_ARC:
                lines.append(f"{ind}A {fq(v[1])} {fq(v[2])} {fq(v[3])} {v[4]} {v[5]} {fq(v[6])} {fq(v[7])}")
            elif vt == gvec.VERB_CLOSE:
                lines.append(f"{ind}Z")

    def emit_cmds(cmds, ind=""):
        cap_m = {0: "butt", 1: "round", 2: "square"}
        join_m = {0: "miter", 1: "round", 2: "bevel"}
        blend_m = {0: "source-over", 1: "multiply", 2: "screen"}
        for c in cmds:
            op = c[0]
            if op == "fill":
                lines.append(f"{ind}fill {fmt_paint(c[1], c[2])}")
            elif op == "stroke":
                lines.append(f"{ind}stroke {fmt_paint(c[1], c[2])}")
            elif op == "width":
                lines.append(f"{ind}width {fq(c[1])}")
            elif op == "cap":
                lines.append(f"{ind}cap {cap_m[c[1]]}")
            elif op == "join":
                lines.append(f"{ind}join {join_m[c[1]]}")
            elif op == "miter":
                lines.append(f"{ind}miter {fq(c[1])}")
            elif op == "dash":
                if not c[2]:
                    lines.append(f"{ind}dash none")
                else:
                    lines.append(f"{ind}dash {fq(c[1])} " + " ".join(fq(v) for v in c[2]))
            elif op == "winding":
                lines.append(f"{ind}winding {'evenodd' if c[1] else 'nonzero'}")
            elif op == "opacity":
                lines.append(f"{ind}opacity {fq(c[1])}")
            elif op == "translate":
                lines.append(f"{ind}translate {fq(c[1])} {fq(c[2])}")
            elif op == "rotate":
                lines.append(f"{ind}rotate {fq(c[1])}")
            elif op == "scale":
                lines.append(f"{ind}scale {fq(c[1])} {fq(c[2])}")
            elif op == "matrix":
                lines.append(f"{ind}matrix " + " ".join(fq(v) for v in c[1:7]))
            elif op == "push":
                lines.append(f"{ind}push")
            elif op == "pop":
                lines.append(f"{ind}pop")
            elif op == "rect":
                lines.append(f"{ind}rect {fq(c[1])} {fq(c[2])} {fq(c[3])} {fq(c[4])}")
            elif op in ("roundrect", "squircle"):
                lines.append(f"{ind}{op} {fq(c[1])} {fq(c[2])} {fq(c[3])} {fq(c[4])} {fq(c[5])}")
            elif op == "circle":
                lines.append(f"{ind}circle {fq(c[1])} {fq(c[2])} {fq(c[3])}")
            elif op == "ellipse":
                lines.append(f"{ind}ellipse {fq(c[1])} {fq(c[2])} {fq(c[3])} {fq(c[4])}")
            elif op == "polygon":
                lines.append(f"{ind}polygon " + " ".join(f"{fq(x)} {fq(y)}" for x, y in c[1]))
            elif op == "path":
                lines.append(f"{ind}path")
                emit_verbs(c[1], ind + "    ")
                lines.append(f"{ind}end")
            elif op == "clip":
                lines.append(f"{ind}clip {'evenodd' if c[1] else 'nonzero'}")
                emit_verbs(c[2], ind + "    ")
                lines.append(f"{ind}end")
            elif op == "unclip":
                lines.append(f"{ind}unclip")
            elif op == "layer":
                lines.append(f"{ind}layer {fq(c[1])} {fq(c[2])} {fq(c[3])} {fq(c[4])} {fq(c[5])}")
                emit_cmds(c[6], ind + "    ")
                lines.append(f"{ind}end")
            elif op == "draw":
                lines.append(f"{ind}draw @d{c[1]}")
            elif op == "shadow":
                if not c[1]:
                    lines.append(f"{ind}shadow none")
                else:
                    lines.append(f"{ind}shadow {fq(c[2])} {fq(c[3])} {fq(c[4])} {fmt_rgba(c[5])}")
            elif op == "blur":
                lines.append(f"{ind}blur {fq(c[1])}")
            elif op == "blend":
                lines.append(f"{ind}blend {blend_m[c[1]]}")
            elif op == "mask":
                lines.append(f"{ind}mask {fq(c[1])} {fq(c[2])} {fq(c[3])} {fq(c[4])}")
                emit_cmds(c[5], ind + "    ")
                lines.append(f"{ind}content")
                emit_cmds(c[6], ind + "    ")
                lines.append(f"{ind}end")
            elif op == "image":
                lines.append(f"{ind}image @r{c[1]} {fq(c[2])} {fq(c[3])} {fq(c[4])} {fq(c[5])}")

    for i, dcmds in enumerate(doc.defines):
        lines.append(f"define d{i}")
        emit_cmds(dcmds, "    ")
        lines.append("end")
    emit_cmds(doc.commands, "")
    return "\n".join(lines) + "\n"
