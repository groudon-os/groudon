#!/usr/bin/env python3
"""Groudon / Rayquaza Font Pack Compiler (GFNT1) & Reference Verifier.

Compiles static TrueType/OpenType (`glyf` + `GPOS`) fonts into a compact, dual-arch
deterministic binary pack (`assets/rayquaza/fonts/fonts.gfnt`) designed for Rayquaza's
FontService (Inter 400/500/600/700 + Roboto Mono 400):

  1. Exact isotropic design-space metrics (upem, ascent, descent, xHeight, capHeight)
     + vertical blue zones & horizontal stem anchors for vertical-only grid fitting.
  2. Full GPOS PairPos (Format 1 + Format 2 + LookupType 9 Extension) kerning flattened
     into an O(1) dense class-pair matrix per face.
  3. Exact unpacked quadratic contours (simple + compound glyphs) + miter-clamped Q14
     outward normals for exact signed-area integer rasterization & optical stem darkening.
  4. Tightly-cropped 4-channel linear RGBA8 MTSDF tiles (Chlumsky edge-colored MSDF RGB
     + true Euclidean SDF A, 32 texels/em, pxRange=4, zlib-compressed 32 KiB chunks)
     for arbitrary-scale display typography (>= 28 ppem), smooth zoom & SDF effects.

Zero external Python dependencies (Python 3 stdlib only; uses host C compiler with OpenMP
if available to accelerate MTSDF generation, with pure-Python fallback).
"""

from __future__ import annotations

import argparse
import atexit
import ctypes
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

GFNT_MAGIC = b"GFNT"
GFNT_VERSION = 1

# Repertoire: ASCII 0x20..0x7E + Latin-1 0xA0..0xFF (includes '×' U+00D7) + Pantheon/UI symbols
def build_repertoire() -> list[int]:
    cps = [0]  # slot 0 = .notdef / tofu
    cps.extend(range(0x20, 0x7F))
    cps.extend(range(0xA0, 0x100))
    extras = [
        0x02B8, 0x03C0,
        0x2013, 0x2014, 0x2018, 0x2019, 0x201C, 0x201D,
        0x2022, 0x2026, 0x2039, 0x203A,
        0x207B, 0x2080, 0x2081,
        0x2190, 0x2191, 0x2192, 0x2193,
        0x2212, 0x221A, 0x2318, 0x25B6, 0x25BC, 0x2713,
    ]
    for cp in extras:
        if cp not in cps:
            cps.append(cp)
    return cps


# ---- Minimal Bounds-Checked SFNT Reader (Zero External Dependencies) ----

class SfntFont:
    def __init__(self, path: str | Path):
        self.path = Path(path)
        self.data = self.path.read_bytes()
        d = self.data
        sfnt, ntbl = struct.unpack_from(">IH", d, 0)
        self.tables: dict[str, tuple[int, int]] = {}
        for i in range(ntbl):
            tag, _, off, ln = struct.unpack_from(">4sIII", d, 12 + i * 16)
            self.tables[tag.decode("latin1")] = (off, ln)
        if "glyf" not in self.tables or "loca" not in self.tables:
            raise ValueError(f"{self.path}: not a TrueType glyf/loca SFNT font")
        if "fvar" in self.tables:
            raise ValueError(f"{self.path}: variable font (fvar) is not supported; provide a static TTF")

        head_off = self.tables["head"][0]
        self.upem = struct.unpack_from(">H", d, head_off + 18)[0]
        self.loca_fmt = struct.unpack_from(">h", d, head_off + 50)[0]

        hhea_off = self.tables["hhea"][0]
        self.ascent, self.descent, self.line_gap = struct.unpack_from(">hhh", d, hhea_off + 4)
        self.num_hmetrics = struct.unpack_from(">H", d, hhea_off + 34)[0]

        maxp_off = self.tables["maxp"][0]
        self.num_glyphs = struct.unpack_from(">H", d, maxp_off + 4)[0]

        os2_off, os2_len = self.tables["OS/2"]
        os2_ver = struct.unpack_from(">H", d, os2_off)[0]
        self.weight = struct.unpack_from(">H", d, os2_off + 4)[0]
        self.x_height = struct.unpack_from(">h", d, os2_off + 86)[0] if os2_ver >= 2 and os2_len >= 90 else int(self.upem * 0.52)
        self.cap_height = struct.unpack_from(">h", d, os2_off + 88)[0] if os2_ver >= 2 and os2_len >= 90 else int(self.upem * 0.70)

        self.cmap = self._parse_cmap()
        self.hmtx = self._parse_hmtx()
        self.loca = self._parse_loca()
        self.gpos_kern = self._parse_gpos_kern()

    def _parse_cmap(self) -> dict[int, int]:
        d = self.data
        off, _ = self.tables["cmap"]
        _, nsub = struct.unpack_from(">HH", d, off)
        best_fmt12 = None
        best_fmt4 = None
        for i in range(nsub):
            pid, eid, sub_rel = struct.unpack_from(">HHI", d, off + 4 + i * 8)
            sub_off = off + sub_rel
            fmt = struct.unpack_from(">H", d, sub_off)[0]
            if fmt == 12 and (pid == 0 or (pid == 3 and eid == 10)):
                best_fmt12 = sub_off
            elif fmt == 4 and (pid == 0 or (pid == 3 and eid == 1)):
                best_fmt4 = sub_off

        mp: dict[int, int] = {}
        if best_fmt12 is not None:
            ngrp = struct.unpack_from(">I", d, best_fmt12 + 12)[0]
            for i in range(ngrp):
                sc, ec, sg = struct.unpack_from(">III", d, best_fmt12 + 16 + i * 12)
                for cp in range(sc, min(ec + 1, 0x110000)):
                    g = sg + (cp - sc)
                    if g < self.num_glyphs:
                        mp[cp] = g
        elif best_fmt4 is not None:
            segx2 = struct.unpack_from(">H", d, best_fmt4 + 6)[0]
            segcnt = segx2 // 2
            end_off = best_fmt4 + 14
            start_off = end_off + segx2 + 2
            delta_off = start_off + segx2
            range_off = delta_off + segx2
            for i in range(segcnt):
                ec = struct.unpack_from(">H", d, end_off + i * 2)[0]
                sc = struct.unpack_from(">H", d, start_off + i * 2)[0]
                if sc == 0xFFFF:
                    break
                dl = struct.unpack_from(">h", d, delta_off + i * 2)[0]
                ro = struct.unpack_from(">H", d, range_off + i * 2)[0]
                for cp in range(sc, ec + 1):
                    if ro == 0:
                        gid = (cp + dl) & 0xFFFF
                    else:
                        ptr = range_off + i * 2 + ro + (cp - sc) * 2
                        raw = struct.unpack_from(">H", d, ptr)[0]
                        gid = ((raw + dl) & 0xFFFF) if raw != 0 else 0
                    if gid < self.num_glyphs:
                        mp[cp] = gid
        return mp

    def _parse_hmtx(self) -> list[tuple[int, int]]:
        d = self.data
        off, _ = self.tables["hmtx"]
        res: list[tuple[int, int]] = []
        last_adv = 0
        for i in range(self.num_hmetrics):
            adv, lsb = struct.unpack_from(">Hh", d, off + i * 4)
            res.append((adv, lsb))
            last_adv = adv
        rem = self.num_glyphs - self.num_hmetrics
        base = off + self.num_hmetrics * 4
        for i in range(rem):
            lsb = struct.unpack_from(">h", d, base + i * 2)[0]
            res.append((last_adv, lsb))
        return res

    def _parse_loca(self) -> list[int]:
        d = self.data
        off, _ = self.tables["loca"]
        if self.loca_fmt == 0:
            return [struct.unpack_from(">H", d, off + i * 2)[0] * 2 for i in range(self.num_glyphs + 1)]
        return [struct.unpack_from(">I", d, off + i * 4)[0] for i in range(self.num_glyphs + 1)]

    def _parse_coverage(self, cov_off: int) -> dict[int, int]:
        d = self.data
        fmt = struct.unpack_from(">H", d, cov_off)[0]
        out: dict[int, int] = {}
        if fmt == 1:
            cnt = struct.unpack_from(">H", d, cov_off + 2)[0]
            for i in range(cnt):
                out[struct.unpack_from(">H", d, cov_off + 4 + i * 2)[0]] = i
        elif fmt == 2:
            cnt = struct.unpack_from(">H", d, cov_off + 2)[0]
            for i in range(cnt):
                sg, eg, scov = struct.unpack_from(">HHH", d, cov_off + 4 + i * 6)
                for g in range(sg, eg + 1):
                    out[g] = scov + (g - sg)
        return out

    def _parse_class_def(self, cls_off: int) -> dict[int, int]:
        d = self.data
        fmt = struct.unpack_from(">H", d, cls_off)[0]
        out: dict[int, int] = {}
        if fmt == 1:
            sg, cnt = struct.unpack_from(">HH", d, cls_off + 2)
            for i in range(cnt):
                c = struct.unpack_from(">H", d, cls_off + 6 + i * 2)[0]
                if c != 0:
                    out[sg + i] = c
        elif fmt == 2:
            cnt = struct.unpack_from(">H", d, cls_off + 2)[0]
            for i in range(cnt):
                sg, eg, c = struct.unpack_from(">HHH", d, cls_off + 4 + i * 6)
                if c != 0:
                    for g in range(sg, eg + 1):
                        out[g] = c
        return out

    @staticmethod
    def _val_rec_size(vf: int) -> int:
        return bin(vf & 0xFF).count("1") * 2

    def _read_xadvance(self, pos: int, vf: int) -> int:
        # Bit 0=xPlacement, 1=yPlacement, 2=xAdvance, 3=yAdvance
        if not (vf & 0x04):
            return 0
        shift = (1 if (vf & 0x01) else 0) + (1 if (vf & 0x02) else 0)
        return struct.unpack_from(">h", self.data, pos + shift * 2)[0]

    def _parse_gpos_kern(self) -> dict[tuple[int, int], int]:
        """Extract all GPOS 'kern' LookupType 2 (PairPos Format 1 & 2, + LookupType 9 ext)."""
        if "GPOS" not in self.tables:
            return {}
        d = self.data
        gpos_off, _ = self.tables["GPOS"]
        _, _, _, feat_rel, lookup_rel = struct.unpack_from(">HHhhh", d, gpos_off)
        feat_off = gpos_off + (feat_rel & 0xFFFF)
        lookup_off = gpos_off + (lookup_rel & 0xFFFF)

        # Find all lookup indices belonging to 'kern' feature
        kern_lookups: set[int] = set()
        f_cnt = struct.unpack_from(">H", d, feat_off)[0]
        for i in range(f_cnt):
            tag = d[feat_off + 2 + i * 6 : feat_off + 6 + i * 6].decode("latin1")
            f_rel = struct.unpack_from(">H", d, feat_off + 6 + i * 6)[0]
            if tag == "kern":
                ft = feat_off + f_rel
                l_cnt = struct.unpack_from(">H", d, ft + 2)[0]
                for j in range(l_cnt):
                    kern_lookups.add(struct.unpack_from(">H", d, ft + 4 + j * 2)[0])

        pairs: dict[tuple[int, int], int] = {}
        l_total = struct.unpack_from(">H", d, lookup_off)[0]

        def process_pairpos(sub_off: int):
            pfmt = struct.unpack_from(">H", d, sub_off)[0]
            cov_rel, vf1, vf2 = struct.unpack_from(">HHH", d, sub_off + 2)
            sz1 = self._val_rec_size(vf1)
            sz2 = self._val_rec_size(vf2)
            cov = self._parse_coverage(sub_off + cov_rel)
            if pfmt == 1:
                ps_cnt = struct.unpack_from(">H", d, sub_off + 8)[0]
                cov_inv = {idx: g for g, idx in cov.items()}
                for i in range(ps_cnt):
                    g1 = cov_inv.get(i)
                    if g1 is None:
                        continue
                    ps_off = sub_off + struct.unpack_from(">H", d, sub_off + 10 + i * 2)[0]
                    pv_cnt = struct.unpack_from(">H", d, ps_off)[0]
                    cur = ps_off + 2
                    rec_sz = 2 + sz1 + sz2
                    for _ in range(pv_cnt):
                        g2 = struct.unpack_from(">H", d, cur)[0]
                        dx = self._read_xadvance(cur + 2, vf1)
                        if dx != 0 and (g1, g2) not in pairs:
                            pairs[(g1, g2)] = dx
                        cur += rec_sz
            elif pfmt == 2:
                cd1_rel, cd2_rel, c1_cnt, c2_cnt = struct.unpack_from(">HHHH", d, sub_off + 8)
                cd1 = self._parse_class_def(sub_off + cd1_rel)
                cd2 = self._parse_class_def(sub_off + cd2_rel)
                # Group glyphs by class (only covered glyphs for class1!)
                g1_by_c1: dict[int, list[int]] = {}
                for g1 in cov.keys():
                    c1 = cd1.get(g1, 0)
                    g1_by_c1.setdefault(c1, []).append(g1)
                g2_by_c2: dict[int, list[int]] = {}
                for g2 in range(self.num_glyphs):
                    c2 = cd2.get(g2, 0)
                    g2_by_c2.setdefault(c2, []).append(g2)
                base = sub_off + 16
                rec_sz = sz1 + sz2
                row_sz = c2_cnt * rec_sz
                for c1, g1s in g1_by_c1.items():
                    if c1 >= c1_cnt:
                        continue
                    r_off = base + c1 * row_sz
                    for c2 in range(c2_cnt):
                        dx = self._read_xadvance(r_off + c2 * rec_sz, vf1)
                        if dx == 0:
                            continue
                        g2s = g2_by_c2.get(c2)
                        if not g2s:
                            continue
                        for g1 in g1s:
                            for g2 in g2s:
                                if (g1, g2) not in pairs:
                                    pairs[(g1, g2)] = dx

        for lidx in sorted(kern_lookups):
            if lidx >= l_total:
                continue
            l_off = lookup_off + struct.unpack_from(">H", d, lookup_off + 2 + lidx * 2)[0]
            ltype, _, scnt = struct.unpack_from(">HHH", d, l_off)
            for s in range(scnt):
                s_off = l_off + struct.unpack_from(">H", d, l_off + 6 + s * 2)[0]
                if ltype == 2:
                    process_pairpos(s_off)
                elif ltype == 9:
                    ext_fmt, ext_type, ext_rel = struct.unpack_from(">HHI", d, s_off)
                    if ext_fmt == 1 and ext_type == 2:
                        process_pairpos(s_off + ext_rel)
        return pairs

    def extract_glyph_contours(self, gid: int, depth: int = 0) -> list[list[tuple[float, float, int]]]:
        """Return list of contours, each contour is list of (x_fu, y_fu, on_curve_0_or_1)."""
        if depth > 8 or gid >= self.num_glyphs:
            return []
        g_base = self.tables["glyf"][0]
        off0, off1 = self.loca[gid], self.loca[gid + 1]
        if off1 <= off0:
            return []
        d = self.data
        p = g_base + off0
        ncont = struct.unpack_from(">h", d, p)[0]
        if ncont == 0:
            return []
        if ncont > 0:
            end_pts = [struct.unpack_from(">H", d, p + 10 + i * 2)[0] for i in range(ncont)]
            npts = end_pts[-1] + 1
            cur = p + 10 + ncont * 2
            inst_len = struct.unpack_from(">H", d, cur)[0]
            cur += 2 + inst_len
            flags: list[int] = []
            while len(flags) < npts:
                fl = d[cur]
                cur += 1
                flags.append(fl)
                if fl & 0x08:
                    rep = d[cur]
                    cur += 1
                    flags.extend([fl] * rep)
            flags = flags[:npts]
            xs: list[int] = []
            rx = 0
            for fl in flags:
                if fl & 0x02:
                    dx = d[cur]; cur += 1
                    rx += dx if (fl & 0x10) else -dx
                elif not (fl & 0x10):
                    rx += struct.unpack_from(">h", d, cur)[0]; cur += 2
                xs.append(rx)
            ys: list[int] = []
            ry = 0
            for fl in flags:
                if fl & 0x04:
                    dy = d[cur]; cur += 1
                    ry += dy if (fl & 0x20) else -dy
                elif not (fl & 0x20):
                    ry += struct.unpack_from(">h", d, cur)[0]; cur += 2
                ys.append(ry)
            contours = []
            s0 = 0
            for e0 in end_pts:
                pts = [(float(xs[i]), float(ys[i]), 1 if (flags[i] & 1) else 0) for i in range(s0, e0 + 1)]
                if len(pts) >= 2:
                    contours.append(pts)
                s0 = e0 + 1
            return contours
        else:
            # Compound glyph
            contours = []
            cur = p + 10
            while True:
                flags, c_gid = struct.unpack_from(">HH", d, cur)
                cur += 4
                if flags & 0x01:
                    arg1, arg2 = struct.unpack_from(">hh", d, cur); cur += 4
                else:
                    arg1, arg2 = struct.unpack_from(">bb", d, cur); cur += 2
                a, b, c_m, d_m = 1.0, 0.0, 0.0, 1.0
                if flags & 0x08:
                    s = struct.unpack_from(">h", d, cur)[0] / 16384.0; cur += 2
                    a = d_m = s
                elif flags & 0x40:
                    a = struct.unpack_from(">h", d, cur)[0] / 16384.0
                    d_m = struct.unpack_from(">h", d, cur + 2)[0] / 16384.0
                    cur += 4
                elif flags & 0x80:
                    a, b, c_m, d_m = [v / 16384.0 for v in struct.unpack_from(">hhhh", d, cur)]
                    cur += 8
                dx = float(arg1) if (flags & 0x02) else 0.0
                dy = float(arg2) if (flags & 0x02) else 0.0
                sub = self.extract_glyph_contours(c_gid, depth + 1)
                for sc in sub:
                    contours.append([(a * x + c_m * y + dx, b * x + d_m * y + dy, oc) for x, y, oc in sc])
                if not (flags & 0x20):
                    break
            return contours


def contours_to_quad_segments(contours: list[list[tuple[float, float, int]]]):
    """Convert TrueType contours into exact quadratic/linear Bezier segments per contour.
    Each segment: (x0, y0, cx, cy, x1, y1, is_quad) where for line cx,cy = midpoint."""
    all_c = []
    for pts in contours:
        n = len(pts)
        if n < 2:
            continue
        # Build explicit start on-curve point
        if pts[0][2]:
            st = (pts[0][0], pts[0][1])
            seq = pts[1:]
        elif pts[-1][2]:
            st = (pts[-1][0], pts[-1][1])
            seq = pts[:-1]
        else:
            st = (0.5 * (pts[-1][0] + pts[0][0]), 0.5 * (pts[-1][1] + pts[0][1]))
            seq = pts[:]
        segs = []
        cx0, cy0 = st
        off = None
        for px, py, oc in seq:
            if not oc:
                if off is not None:
                    mx, my = 0.5 * (off[0] + px), 0.5 * (off[1] + py)
                    segs.append((cx0, cy0, off[0], off[1], mx, my, 1))
                    cx0, cy0 = mx, my
                off = (px, py)
            else:
                if off is not None:
                    segs.append((cx0, cy0, off[0], off[1], px, py, 1))
                    off = None
                else:
                    if abs(px - cx0) > 1e-4 or abs(py - cy0) > 1e-4:
                        segs.append((cx0, cy0, 0.5 * (cx0 + px), 0.5 * (cy0 + py), px, py, 0))
                cx0, cy0 = px, py
        if off is not None:
            segs.append((cx0, cy0, off[0], off[1], st[0], st[1], 1))
        elif abs(st[0] - cx0) > 1e-4 or abs(st[1] - cy0) > 1e-4:
            segs.append((cx0, cy0, 0.5 * (cx0 + st[0]), 0.5 * (cy0 + st[1]), st[0], st[1], 0))
        if segs:
            all_c.append(segs)
    return all_c


def compute_vertex_normals(contours: list[list[tuple[float, float, int]]]) -> list[list[tuple[int, int]]]:
    """Compute miter-clamped outward unit normals in Q14 (-16384..16384) per vertex.
    TrueType outer contours are clockwise in Y-up space, so outward normal of edge (dx,dy) is (-dy, dx)."""
    out_n = []
    for pts in contours:
        n = len(pts)
        ns = []
        for i in range(n):
            p_prev = pts[(i - 1) % n]
            p_cur = pts[i]
            p_next = pts[(i + 1) % n]
            dx0, dy0 = p_cur[0] - p_prev[0], p_cur[1] - p_prev[1]
            dx1, dy1 = p_next[0] - p_cur[0], p_next[1] - p_cur[1]
            l0 = math.hypot(dx0, dy0)
            l1 = math.hypot(dx1, dy1)
            n0x, n0y = (-dy0 / l0, dx0 / l0) if l0 > 1e-4 else (0.0, 0.0)
            n1x, n1y = (-dy1 / l1, dx1 / l1) if l1 > 1e-4 else (0.0, 0.0)
            bx, by = n0x + n1x, n0y + n1y
            bl = math.hypot(bx, by)
            if bl > 1e-4:
                bx /= bl
                by /= bl
                # Miter factor clamped to 1.4x to avoid spikes at acute vertices (A, V, W, M)
                dot = max(0.7, bx * n0x + by * n0y) if l0 > 1e-4 else 1.0
                scale = min(1.4, 1.0 / dot)
                bx *= scale
                by *= scale
            else:
                bx, by = n0x, n0y
            qx = max(-24000, min(24000, int(round(bx * 16384.0))))
            qy = max(-24000, min(24000, int(round(by * 16384.0))))
            ns.append((qx, qy))
        out_n.append(ns)
    return out_n


def detect_hstems(contours: list[list[tuple[float, float, int]]], cap_height: int) -> list[tuple[int, int]]:
    """Detect up to 3 interior horizontal crossbars/stems (e.g. 'e','H','E','F','A','t','=') for crisp vertical snapping.
    Explicitly excludes baseline (y<=30) and cap-height (y>=cap_height-35) bars already snapped by blue zones."""
    top_edges: list[tuple[float, float]] = []
    bot_edges: list[tuple[float, float]] = []
    for pts in contours:
        n = len(pts)
        for i in range(n):
            x0, y0, oc0 = pts[i]
            x1, y1, oc1 = pts[(i + 1) % n]
            if oc0 and oc1 and abs(y1 - y0) <= 2.0 and abs(x1 - x0) >= 60.0:
                dx = x1 - x0
                if dx > 0:
                    top_edges.append((0.5 * (y0 + y1), dx))
                else:
                    bot_edges.append((0.5 * (y0 + y1), -dx))
    cands: list[tuple[float, int, int]] = []
    for yt, lt in top_edges:
        for yb, lb in bot_edges:
            w = yt - yb
            if 40.0 <= w <= 170.0 and yb > 30.0 and yt < cap_height - 35.0:
                cands.append((min(lt, lb), int(round(yb)), int(round(yt))))
    cands.sort(key=lambda t: -t[0])
    chosen: list[tuple[int, int]] = []
    for _, yb, yt in cands:
        # Avoid overlapping/duplicate bands within 24 fu
        if all(yt < cy0 - 24 or yb > cy1 + 24 for cy0, cy1 in chosen):
            chosen.append((yb, yt))
            if len(chosen) >= 3:
                break
    chosen.sort()
    return chosen


def color_contour_edges(seg_contours: list[list[tuple[float, float, float, float, float, float, int]]]) -> list[list[int]]:
    """Chlumsky edge-coloring (simple + sharp-corner / ink-trap aware) returning channel masks (3=Y, 5=M, 6=C, 7=W)."""
    ANGLE_SIN = math.sin(math.radians(3.0))  # ~3 deg threshold -> sharp corner
    colors_all = []
    for segs in seg_contours:
        n = len(segs)
        if n == 0:
            colors_all.append([])
            continue

        def tan_start(s):
            x0, y0, cx, cy, x1, y1, iq = s
            dx, dy = (cx - x0, cy - y0) if iq else (x1 - x0, y1 - y0)
            if math.hypot(dx, dy) < 1e-4:
                dx, dy = x1 - x0, y1 - y0
            l = math.hypot(dx, dy)
            return (dx / l, dy / l) if l > 1e-6 else (1.0, 0.0)

        def tan_end(s):
            x0, y0, cx, cy, x1, y1, iq = s
            dx, dy = (x1 - cx, y1 - cy) if iq else (x1 - x0, y1 - y0)
            if math.hypot(dx, dy) < 1e-4:
                dx, dy = x1 - x0, y1 - y0
            l = math.hypot(dx, dy)
            return (dx / l, dy / l) if l > 1e-6 else (1.0, 0.0)

        corners = []
        for i in range(n):
            a = tan_end(segs[(i - 1) % n])
            b = tan_start(segs[i])
            cross = abs(a[0] * b[1] - a[1] * b[0])
            dot = a[0] * b[0] + a[1] * b[1]
            if dot <= 0.0 or cross > ANGLE_SIN:
                corners.append(i)

        if len(corners) == 0:
            colors_all.append([7] * n)  # Smooth closed loop (e.g. 'o') -> white (all channels)
        elif len(corners) == 1:
            # Teardrop with 1 corner -> split across 3 colors (M, W, Y)
            c0 = corners[0]
            cols = [5] * n
            for k in range(n):
                idx = (c0 + k) % n
                if k == 0:
                    cols[idx] = 5  # Magenta
                elif k == n - 1:
                    cols[idx] = 3  # Yellow
                else:
                    cols[idx] = 7 if n >= 3 else 6
            colors_all.append(cols)
        else:
            # Multiple sharp corners -> cycle Cyan(6), Magenta(5), Yellow(3) across edge groups!
            palette = [6, 5, 3]  # C, M, Y (each pair shares exactly 1 channel, differs on 2)
            cols = [7] * n
            nc = len(corners)
            for ci in range(nc):
                s_idx = corners[ci]
                e_idx = corners[(ci + 1) % nc]
                col = palette[ci % 3]
                if ci == nc - 1 and col == palette[0]:
                    col = palette[1]
                k = s_idx
                while True:
                    cols[k] = col
                    k = (k + 1) % n
                    if k == e_idx:
                        break
            colors_all.append(cols)
    return colors_all


# ---- Native C OpenMP Exact Analytic Quadratic-Bezier MTSDF Kernel ----
MTSDF_C_SRC = r"""
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <omp.h>

typedef struct {
    double x0, y0, cx, cy, x1, y1;
    int is_quad;
    int color; // bit0=R, bit1=G, bit2=B
} Seg;

typedef struct {
    double dist;   // signed distance (positive inside)
    double orth;   // orthogonality tie-breaker
} Sdist;

static inline double clampd(double x, double lo, double hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static inline int sdist_better(Sdist a, Sdist b) {
    double aa = fabs(a.dist), ba = fabs(b.dist);
    if (fabs(aa - ba) > 1e-7) return aa < ba;
    return a.orth > b.orth;
}

static int solve_cubic_real(double a, double b, double c, double d, double roots[3]) {
    if (fabs(a) < 1e-12) {
        if (fabs(b) < 1e-12) {
            if (fabs(c) < 1e-12) return 0;
            roots[0] = -d / c;
            return 1;
        }
        double disc = c * c - 4.0 * b * d;
        if (disc < 0.0) return 0;
        double sq = sqrt(disc);
        roots[0] = (-c - sq) / (2.0 * b);
        roots[1] = (-c + sq) / (2.0 * b);
        return 2;
    }
    b /= a; c /= a; d /= a;
    double q = (b * b - 3.0 * c) / 9.0;
    double r = (2.0 * b * b * b - 9.0 * b * c + 27.0 * d) / 54.0;
    double q3 = q * q * q;
    double r2 = r * r;
    if (r2 < q3) {
        double t = clampd(r / sqrt(q3), -1.0, 1.0);
        double th = acos(t);
        double sq = -2.0 * sqrt(q);
        roots[0] = sq * cos(th / 3.0) - b / 3.0;
        roots[1] = sq * cos((th + 2.0 * M_PI) / 3.0) - b / 3.0;
        roots[2] = sq * cos((th - 2.0 * M_PI) / 3.0) - b / 3.0;
        return 3;
    } else {
        double A = -copysign(cbrt(fabs(r) + sqrt(r2 - q3)), r);
        double B = (fabs(A) > 1e-14) ? (q / A) : 0.0;
        roots[0] = (A + B) - b / 3.0;
        return 1;
    }
}

static void seg_eval(const Seg *s, double t, double *px, double *py, double *tx, double *ty) {
    if (!s->is_quad) {
        *px = s->x0 + t * (s->x1 - s->x0);
        *py = s->y0 + t * (s->y1 - s->y0);
        *tx = s->x1 - s->x0;
        *ty = s->y1 - s->y0;
    } else {
        double u = 1.0 - t;
        *px = u*u*s->x0 + 2.0*u*t*s->cx + t*t*s->x1;
        *py = u*u*s->y0 + 2.0*u*t*s->cy + t*t*s->y1;
        *tx = 2.0*u*(s->cx - s->x0) + 2.0*t*(s->x1 - s->cx);
        *ty = 2.0*u*(s->cy - s->y0) + 2.0*t*(s->y1 - s->cy);
    }
}

static Sdist seg_signed_dist(const Seg *s, double px, double py, double *out_pseudo) {
    double best_d2 = 1e30;
    double best_t = 0.0;
    double best_cross = 0.0;
    double best_orth = 0.0;

    double cands[5];
    int nc = 2;
    cands[0] = 0.0;
    cands[1] = 1.0;

    if (!s->is_quad) {
        double abx = s->x1 - s->x0, aby = s->y1 - s->y0;
        double denom = abx*abx + aby*aby;
        if (denom > 1e-12) {
            double t = ((px - s->x0)*abx + (py - s->y0)*aby) / denom;
            if (t > 0.0 && t < 1.0) cands[nc++] = t;
        }
    } else {
        double qax = s->x0 - px, qay = s->y0 - py;
        double abx = s->cx - s->x0, aby = s->cy - s->y0;
        double brx = s->x1 - 2.0*s->cx + s->x0;
        double bry = s->y1 - 2.0*s->cy + s->y0;
        double a = brx*brx + bry*bry;
        double b = 3.0 * (abx*brx + aby*bry);
        double c = 2.0 * (abx*abx + aby*aby) + (qax*brx + qay*bry);
        double d = qax*abx + qay*aby;
        double rts[3];
        int nr = solve_cubic_real(a, b, c, d, rts);
        for (int i = 0; i < nr; i++) {
            if (rts[i] > 0.0 && rts[i] < 1.0) cands[nc++] = rts[i];
        }
    }

    for (int i = 0; i < nc; i++) {
        double t = cands[i];
        double ex, ey, tx, ty;
        seg_eval(s, t, &ex, &ey, &tx, &ty);
        double dx = px - ex, dy = py - ey;
        double d2 = dx*dx + dy*dy;
        double tl = hypot(tx, ty);
        double dl = sqrt(d2);
        double cross = tx*dy - ty*dx;
        double orth = (tl > 1e-9 && dl > 1e-9) ? fabs(cross) / (tl * dl) : 0.0;
        if (d2 < best_d2 - 1e-9 || (fabs(d2 - best_d2) <= 1e-9 && orth > best_orth)) {
            best_d2 = d2;
            best_t = t;
            best_cross = cross;
            best_orth = orth;
        }
    }

    // In TrueType CW outer contours (Y-up), interior is to the RIGHT of tangent: tx*dy - ty*dx < 0 -> inside (+)!
    double sign = (best_cross <= 0.0) ? 1.0 : -1.0;
    double d_signed = sign * sqrt(best_d2);

    // Pseudo-distance extension past endpoints for clean MSDF corners!
    double pseudo = d_signed;
    if (best_t <= 0.0 || best_t >= 1.0) {
        double ex, ey, tx, ty;
        seg_eval(s, best_t, &ex, &ey, &tx, &ty);
        double tl = hypot(tx, ty);
        if (tl > 1e-9) {
            tx /= tl; ty /= tl;
            double dx = px - ex, dy = py - ey;
            double proj = dx*tx + dy*ty;
            if ((best_t <= 0.0 && proj < 0.0) || (best_t >= 1.0 && proj > 0.0)) {
                double perp = -(tx*dy - ty*dx); // signed perpendicular distance
                if (fabs(perp) < fabs(pseudo)) {
                    pseudo = perp;
                }
            }
        }
    }
    *out_pseudo = pseudo;
    Sdist r = { d_signed, best_orth };
    return r;
}

static inline double med3(double a, double b, double c) {
    return fmax(fmin(a, b), fmin(fmax(a, b), c));
}

void gen_mtsdf_tile(
    const Seg *segs, int nsegs,
    int w, int h,
    double tx0_fu, double ty0_fu, double fu_per_texel, double range_fu,
    uint8_t *out_rgba
) {
    double inv_range = 1.0 / range_fu;
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < h; y++) {
        double py = ty0_fu - (double)y * fu_per_texel;
        for (int x = 0; x < w; x++) {
            double px = tx0_fu + (double)x * fu_per_texel;
            Sdist bR = { -1e30, 0.0 }, bG = { -1e30, 0.0 }, bB = { -1e30, 0.0 }, bA = { -1e30, 0.0 };
            double pR = -1e30, pG = -1e30, pB = -1e30;
            for (int i = 0; i < nsegs; i++) {
                double ps = 0.0;
                Sdist sd = seg_signed_dist(&segs[i], px, py, &ps);
                if (sdist_better(sd, bA)) bA = sd;
                if ((segs[i].color & 1) && sdist_better(sd, bR)) { bR = sd; pR = ps; }
                if ((segs[i].color & 2) && sdist_better(sd, bG)) { bG = sd; pG = ps; }
                if ((segs[i].color & 4) && sdist_better(sd, bB)) { bB = sd; pB = ps; }
            }
            // Fallback if any channel had no edges
            if (pR < -1e20) pR = bA.dist;
            if (pG < -1e20) pG = bA.dist;
            if (pB < -1e20) pB = bA.dist;

            // Clamp pseudo-distance far from any contour to true SDF so rays never leak into empty air!
            double ta = bA.dist;
            if (fabs(ta) > range_fu * 0.42) {
                pR = pG = pB = ta;
            } else {
                // Single-texel sign error correction
                double m = med3(pR, pG, pB);
                if ((m > 0.0) != (ta > 0.0) && fabs(ta) > fu_per_texel * 0.12) {
                    pR = pG = pB = ta;
                }
            }

            int r8 = (int)lround(clampd(0.5 + pR * inv_range, 0.0, 1.0) * 255.0);
            int g8 = (int)lround(clampd(0.5 + pG * inv_range, 0.0, 1.0) * 255.0);
            int b8 = (int)lround(clampd(0.5 + pB * inv_range, 0.0, 1.0) * 255.0);
            int a8 = (int)lround(clampd(0.5 + ta * inv_range, 0.0, 1.0) * 255.0);
            size_t o = ((size_t)y * (size_t)w + (size_t)x) * 4;
            out_rgba[o + 0] = (uint8_t)r8;
            out_rgba[o + 1] = (uint8_t)g8;
            out_rgba[o + 2] = (uint8_t)b8;
            out_rgba[o + 3] = (uint8_t)a8;
        }
    }

    // Chlumsky bilinear-clash artifact error-correction pass!
    // Detects adjacent texels where two color channels jump past 0.5 in opposite directions
    // (which causes bilinear median interpolation to invent stray pixels or checkerboard mottling)
    // and collapses clashing texels cleanly to the true Euclidean SDF stored in A!
    uint8_t *clash = (uint8_t *)calloc((size_t)w * (size_t)h, 1);
    const double clash_thr = 255.0 * (1.05 * fu_per_texel * inv_range);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            size_t i0 = ((size_t)y * (size_t)w + (size_t)x) * 4;
            const int dxs[4] = {-1, 1, 0, 0};
            const int dys[4] = {0, 0, -1, 1};
            for (int k = 0; k < 4; k++) {
                int nx = x + dxs[k], ny = y + dys[k];
                if (nx < 0 || nx >= w || ny < 0 || ny >= h) continue;
                size_t i1 = ((size_t)ny * (size_t)w + (size_t)nx) * 4;
                int a0[3] = { out_rgba[i0], out_rgba[i0+1], out_rgba[i0+2] };
                int a1[3] = { out_rgba[i1], out_rgba[i1+1], out_rgba[i1+2] };
                int opp = 0;
                for (int c1 = 0; c1 < 3; c1++) {
                    for (int c2 = c1 + 1; c2 < 3; c2++) {
                        double d1 = (double)(a1[c1] - a0[c1]);
                        double d2 = (double)(a1[c2] - a0[c2]);
                        if (fabs(d1) > clash_thr && fabs(d2) > clash_thr && (d1 * d2 < 0.0)) {
                            // Opposite-direction large jumps across two channels -> bilinear clash!
                            int b0 = (a0[c1] > 127) != (a0[c2] > 127);
                            int b1 = (a1[c1] > 127) != (a1[c2] > 127);
                            if (b0 || b1) opp = 1;
                        }
                    }
                }
                if (opp) {
                    clash[(size_t)y * (size_t)w + (size_t)x] = 1;
                    break;
                }
            }
        }
    }
    for (int i = 0; i < w * h; i++) {
        if (clash[i]) {
            uint8_t ta8 = out_rgba[(size_t)i * 4 + 3];
            out_rgba[(size_t)i * 4 + 0] = ta8;
            out_rgba[(size_t)i * 4 + 1] = ta8;
            out_rgba[(size_t)i * 4 + 2] = ta8;
        }
    }
    free(clash);
}
"""


class CSeg(ctypes.Structure):
    _fields_ = [
        ("x0", ctypes.c_double), ("y0", ctypes.c_double),
        ("cx", ctypes.c_double), ("cy", ctypes.c_double),
        ("x1", ctypes.c_double), ("y1", ctypes.c_double),
        ("is_quad", ctypes.c_int), ("color", ctypes.c_int),
    ]


def load_mtsdf_lib() -> ctypes.CDLL | None:
    cc = shutil.which("gcc") or shutil.which("clang") or shutil.which("cc")
    if not cc:
        return None
    opencode_tmp = Path("/tmp/opencode")
    base_tmp = str(opencode_tmp) if opencode_tmp.is_dir() and os.access(opencode_tmp, os.W_OK) else tempfile.gettempdir()
    td = tempfile.TemporaryDirectory(prefix="gfnt_mtsdf_", dir=base_tmp)
    tmp = Path(td.name)
    c_path = tmp / "gfnt_mtsdf_v2.c"
    so_path = tmp / "libgfnt_mtsdf_v2.so"
    try:
        c_path.write_text(MTSDF_C_SRC)
        flags = ["-O3", "-shared", "-fPIC", "-fopenmp", str(c_path), "-o", str(so_path), "-lm"]
        res = subprocess.run([cc, *flags], capture_output=True, text=True)
        if res.returncode != 0:
            # Retry without -fopenmp (e.g., Apple clang)
            flags = ["-O3", "-shared", "-fPIC", str(c_path), "-o", str(so_path), "-lm"]
            res = subprocess.run([cc, *flags], capture_output=True, text=True)
            if res.returncode != 0:
                print(f"[mkfonts WARN] C MTSDF compile failed: {res.stderr}", file=sys.stderr)
                td.cleanup()
                return None
        lib = ctypes.CDLL(str(so_path))
    except Exception:
        td.cleanup()
        raise
    atexit.register(td.cleanup)
    lib.gen_mtsdf_tile.argtypes = [
        ctypes.POINTER(CSeg), ctypes.c_int,
        ctypes.c_int, ctypes.c_int,
        ctypes.c_double, ctypes.c_double, ctypes.c_double, ctypes.c_double,
        ctypes.POINTER(ctypes.c_uint8),
    ]
    lib.gen_mtsdf_tile.restype = None
    return lib


def build_kern_classes(num_g: int, pairs: dict[tuple[int, int], int]):
    """Compress sparse (g1, g2) -> dx_fu into minimal dense class-pair matrix!"""
    # Group left glyphs with identical right-row signatures, and right glyphs with identical left-col signatures
    left_sigs: dict[tuple[tuple[int, int], ...], int] = {(): 0}
    classL = [0] * num_g
    rows_by_g1: dict[int, list[tuple[int, int]]] = {}
    for (g1, g2), dx in pairs.items():
        if dx != 0:
            rows_by_g1.setdefault(g1, []).append((g2, dx))
    for g1, lst in rows_by_g1.items():
        sig = tuple(sorted(lst))
        if sig not in left_sigs:
            left_sigs[sig] = len(left_sigs)
        classL[g1] = left_sigs[sig]
    nL = len(left_sigs)

    # Now compress right classes using classL!
    cols_by_g2: dict[int, dict[int, int]] = {}
    for (g1, g2), dx in pairs.items():
        if dx != 0:
            cols_by_g2.setdefault(g2, {})[classL[g1]] = dx
    right_sigs: dict[tuple[tuple[int, int], ...], int] = {(): 0}
    classR = [0] * num_g
    for g2, mp in cols_by_g2.items():
        sig = tuple(sorted(mp.items()))
        if sig not in right_sigs:
            right_sigs[sig] = len(right_sigs)
        classR[g2] = right_sigs[sig]
    nR = len(right_sigs)

    mat = [0] * (nL * nR)
    for (g1, g2), dx in pairs.items():
        mat[classL[g1] * nR + classR[g2]] = dx
    return nL, nR, classL, classR, mat


def pad4(b: bytearray) -> None:
    rem = len(b) & 3
    if rem:
        b.extend(b"\x00" * (4 - rem))


def compile_face(
    ttf_path: Path,
    family_id: int,
    weight_override: int,
    style_flags: int,
    repertoire: list[int],
    mtsdf_lib: ctypes.CDLL | None,
    msdf_density: int = 48,
    msdf_pxrange: int = 4,
    enable_msdf: bool = True,
) -> tuple[bytes, dict]:
    sf = SfntFont(ttf_path)
    num_g = len(repertoire)
    cp_to_pgid: dict[int, int] = {}
    pgid_to_orig: list[int] = []
    orig_to_pgid: dict[int, int] = {}

    for pgid, cp in enumerate(repertoire):
        og = 0 if cp == 0 else sf.cmap.get(cp, 0)
        cp_to_pgid[cp] = pgid
        pgid_to_orig.append(og)
        if og not in orig_to_pgid:
            orig_to_pgid[og] = pgid

    # Compute round overshoot from 'O' / 'o' if available
    o_og = sf.cmap.get(ord("o"), 0)
    o_ctrs = sf.extract_glyph_contours(o_og) if o_og else []
    blue_overshoot = 14
    if o_ctrs:
        ymax_o = max(y for c in o_ctrs for _, y, _ in c)
        ov = int(round(ymax_o - sf.x_height))
        if 4 <= ov <= 32:
            blue_overshoot = ov

    # Flatten GPOS kerning restricted to our repertoire (disabled for monospace)
    rep_pairs: dict[tuple[int, int], int] = {}
    if not (style_flags & 2):
        for (og1, og2), dx in sf.gpos_kern.items():
            p1 = orig_to_pgid.get(og1)
            p2 = orig_to_pgid.get(og2)
            if p1 is not None and p2 is not None and dx != 0:
                rep_pairs[(p1, p2)] = dx
    nL, nR, classL, classR, kern_mat = build_kern_classes(num_g, rep_pairs)
    assert nL <= 255 and nR <= 255, f"kerning classes overflow u8: nL={nL}, nR={nR}"

    outline_blob = bytearray()
    metrics_rows: list[bytes] = []
    # MTSDF chunk packer (~32 KiB raw per chunk -> fast on-OS zlib decompress into scratch!)
    CHUNK_TARGET = 32768
    msdf_chunks_raw: list[bytearray] = [bytearray()]
    msdf_glyph_count = 0
    fu_per_texel = sf.upem / float(msdf_density)
    range_fu = msdf_pxrange * fu_per_texel
    pad_tex = (msdf_pxrange // 2) + 1  # half-range + 1 bilinear guard texel

    for pgid, cp in enumerate(repertoire):
        og = pgid_to_orig[pgid]
        adv_fu, lsb_fu = sf.hmtx[og]
        ctrs = sf.extract_glyph_contours(og)
        if not ctrs:
            row_e = struct.pack(
                "<HhhhhhIHBBIhhhh",
                adv_fu, lsb_fu, 0, 0, 0, 0,
                0xFFFFFFFF, 0xFFFF, 0, 0,
                0, 0, 0, -32768, -32768,
            )
            assert len(row_e) == 32
            metrics_rows.append(row_e)
            continue

        xs = [x for c in ctrs for x, _, _ in c]
        ys = [y for c in ctrs for _, y, _ in c]
        xmin_fu = int(math.floor(min(xs)))
        xmax_fu = int(math.ceil(max(xs)))
        ymin_fu = int(math.floor(min(ys)))
        ymax_fu = int(math.ceil(max(ys)))

        # Pack exact quadratic outline + miter-clamped Q14 normals + up to 3 interior h-stems!
        normals = compute_vertex_normals(ctrs)
        hstems = detect_hstems(ctrs, sf.cap_height)
        hstem_y0 = hstems[0][0] if hstems else -32768
        hstem_y1 = hstems[0][1] if hstems else -32768

        pad4(outline_blob)
        out_off = len(outline_blob)
        ncont = len(ctrs)
        npts = sum(len(c) for c in ctrs)
        nhst = len(hstems)
        outline_blob.extend(struct.pack("<HHHH", ncont, npts, nhst, 0))
        for hy0, hy1 in hstems:
            outline_blob.extend(struct.pack("<hh", hy0, hy1))
        acc = 0
        for c in ctrs:
            acc += len(c)
            outline_blob.extend(struct.pack("<H", acc - 1))
        for ci, c in enumerate(ctrs):
            for pi, (px, py, _) in enumerate(c):
                nx, ny = normals[ci][pi]
                outline_blob.extend(struct.pack(
                    "<hhhh",
                    int(round(px)), int(round(py)), nx, ny
                ))
        for c in ctrs:
            for _, _, oc in c:
                outline_blob.append(1 if oc else 0)
        pad4(outline_blob)

        # Generate MTSDF tile for printable ASCII (0x21..0x7E)
        msdf_chunk = 0xFFFF
        msdf_w = 0
        msdf_h = 0
        msdf_off = 0
        msdf_tx0_fu = 0
        msdf_ty0_fu = 0

        if enable_msdf and mtsdf_lib is not None and (0x21 <= cp <= 0x7E):
            seg_ctrs = contours_to_quad_segments(ctrs)
            col_ctrs = color_contour_edges(seg_ctrs)
            c_segs = []
            for sc, cc in zip(seg_ctrs, col_ctrs):
                for (x0, y0, cx, cy, x1, y1, iq), col in zip(sc, cc):
                    c_segs.append(CSeg(x0, y0, cx, cy, x1, y1, iq, col))
            if c_segs:
                ink_w_tex = (xmax_fu - xmin_fu) / fu_per_texel
                ink_h_tex = (ymax_fu - ymin_fu) / fu_per_texel
                tw = min(96, max(10, int(math.ceil(ink_w_tex)) + 2 * pad_tex))
                th = min(96, max(10, int(math.ceil(ink_h_tex)) + 2 * pad_tex))
                # Center ink box cleanly inside tile texel centers [0..tw-1], [0..th-1]
                cx_fu = 0.5 * (xmin_fu + xmax_fu)
                cy_fu = 0.5 * (ymin_fu + ymax_fu)
                tx0_fu = cx_fu - 0.5 * (tw - 1) * fu_per_texel
                ty0_fu = cy_fu + 0.5 * (th - 1) * fu_per_texel

                arr = (CSeg * len(c_segs))(*c_segs)
                out_buf = (ctypes.c_uint8 * (tw * th * 4))()
                mtsdf_lib.gen_mtsdf_tile(arr, len(c_segs), tw, th, tx0_fu, ty0_fu, fu_per_texel, range_fu, out_buf)
                tile_bytes = bytes(out_buf)

                if len(msdf_chunks_raw[-1]) > 0 and len(msdf_chunks_raw[-1]) + len(tile_bytes) > CHUNK_TARGET:
                    msdf_chunks_raw.append(bytearray())
                msdf_chunk = len(msdf_chunks_raw) - 1
                msdf_off = len(msdf_chunks_raw[-1])
                msdf_chunks_raw[-1].extend(tile_bytes)
                msdf_w = tw
                msdf_h = th
                msdf_tx0_fu = int(round(tx0_fu))
                msdf_ty0_fu = int(round(ty0_fu))
                msdf_glyph_count += 1

        # Exact 32-byte GfntGlyphMetric:
        # +0 adv:u16, +2 lsb:i16, +4 xmin:i16, +6 ymin:i16, +8 xmax:i16, +10 ymax:i16,
        # +12 outline_off:u32, +16 msdf_chunk:u16, +18 msdf_w:u8, +19 msdf_h:u8,
        # +20 msdf_off:u32, +24 msdf_tx0:i16, +26 msdf_ty0:i16, +28 hstem_y0:i16, +30 hstem_y1:i16
        row = struct.pack(
            "<HhhhhhIHBBIhhhh",
            adv_fu, lsb_fu, xmin_fu, ymin_fu, xmax_fu, ymax_fu,
            out_off, msdf_chunk, msdf_w, msdf_h,
            msdf_off, msdf_tx0_fu, msdf_ty0_fu, hstem_y0, hstem_y1,
        )
        assert len(row) == 32
        metrics_rows.append(row)

    # Build cmap: direct u16[256] for Latin-1 (0..255) + u16 ext_cnt + {u32 cp, u16 pgid, u16 pad}[ext_cnt]
    cmap_buf = bytearray()
    for cp in range(256):
        cmap_buf.extend(struct.pack("<H", cp_to_pgid.get(cp, 0)))
    ext_cps = sorted((cp, pg) for cp, pg in cp_to_pgid.items() if cp >= 256)
    cmap_buf.extend(struct.pack("<HH", len(ext_cps), 0))
    for cp, pg in ext_cps:
        cmap_buf.extend(struct.pack("<IHH", cp, pg, 0))
    pad4(cmap_buf)

    # Build kern block: classL[num_g] (pad4) + classR[num_g] (pad4) + i16 mat[nL*nR] (pad4)
    kern_buf = bytearray()
    kern_buf.extend(bytes(classL))
    pad4(kern_buf)
    kern_buf.extend(bytes(classR))
    pad4(kern_buf)
    for v in kern_mat:
        kern_buf.extend(struct.pack("<h", v))
    pad4(kern_buf)

    # Compress MTSDF chunks with zlib level 9 (directory: u32 nchunks + {u32 off, u32 clen, u32 rlen}[nchunks])
    msdf_blob = bytearray()
    if msdf_glyph_count > 0:
        comp_chunks = [zlib.compress(bytes(ch), 9) for ch in msdf_chunks_raw]
        nch = len(comp_chunks)
        msdf_blob.extend(struct.pack("<I", nch))
        dir_start = len(msdf_blob)
        msdf_blob.extend(b"\x00" * (nch * 12))
        for ci, (raw_ch, cmp_ch) in enumerate(zip(msdf_chunks_raw, comp_chunks)):
            pad4(msdf_blob)
            doff = len(msdf_blob)
            msdf_blob.extend(cmp_ch)
            struct.pack_into("<III", msdf_blob, dir_start + ci * 12, doff, len(cmp_ch), len(raw_ch))
        pad4(msdf_blob)

    # Assemble Face payload (64-byte FaceHeader + sections)
    face_buf = bytearray(64)
    cmap_off = len(face_buf)
    face_buf.extend(cmap_buf)
    metrics_off = len(face_buf)
    for r in metrics_rows:
        face_buf.extend(r)
    pad4(face_buf)
    kern_off = len(face_buf)
    face_buf.extend(kern_buf)
    outline_off = len(face_buf)
    face_buf.extend(outline_blob)
    pad4(face_buf)
    msdf_off_sec = len(face_buf) if len(msdf_blob) > 0 else 0
    face_buf.extend(msdf_blob)
    pad4(face_buf)

    struct.pack_into(
        "<HHHHhhhhhhHHHHHHIIIIIIII",
        face_buf, 0,
        family_id, weight_override, style_flags, sf.upem,
        sf.ascent, sf.descent, sf.line_gap, sf.x_height, sf.cap_height, blue_overshoot,
        num_g, msdf_density, msdf_pxrange, nL, nR, 0,
        cmap_off, metrics_off, kern_off, outline_off,
        msdf_off_sec, len(msdf_blob), len(face_buf), 0,
    )

    # Spot-check famous kerning pairs!
    spots = {}
    for pair in ["AV", "To", "Wa", "Fi", "Ve", "Te", "ry"]:
        p1, p2 = cp_to_pgid.get(ord(pair[0]), 0), cp_to_pgid.get(ord(pair[1]), 0)
        spots[pair] = kern_mat[classL[p1] * nR + classR[p2]]

    stats = {
        "file": ttf_path.name,
        "glyphs": num_g,
        "outlines_kb": len(outline_blob) / 1024.0,
        "kern_pairs": len(rep_pairs),
        "kern_classes": (nL, nR),
        "kern_kb": len(kern_buf) / 1024.0,
        "msdf_glyphs": msdf_glyph_count,
        "msdf_kb": len(msdf_blob) / 1024.0,
        "total_kb": len(face_buf) / 1024.0,
        "spots": spots,
        "overshoot": blue_overshoot,
    }
    return bytes(face_buf), stats


def build_gamma_luts() -> bytes:
    """Build exact IEC 61966-2-1 12-bit linear-light LUTs + 8-bucket perceptual contrast table (6,656 B):
      +0x0000: S2L[256]    u16 (512 B)  — sRGB [0..255] -> linear [0..4095]
      +0x0200: L2S[4096]   u8  (4096 B) — linear [0..4095] -> sRGB [0..255]
      +0x1200: CC[8][256]  u8  (2048 B) — text-luminance contrast compensation for linear-light AA
    """
    def srgb_to_lin(u: float) -> float:
        return u / 12.92 if u <= 0.04045 else ((u + 0.055) / 1.055) ** 2.4

    def lin_to_srgb(l: float) -> float:
        return 12.92 * l if l <= 0.0031308 else 1.055 * (l ** (1.0 / 2.4)) - 0.055

    s2l = [min(4095, max(0, int(round(4095.0 * srgb_to_lin(i / 255.0))))) for i in range(256)]
    l2s = [min(255, max(0, int(round(255.0 * lin_to_srgb(i / 4095.0))))) for i in range(4096)]

    # Verify exact 0..255 round-trip!
    for i in range(256):
        assert l2s[s2l[i]] == i, f"sRGB round-trip failed at {i}: {l2s[s2l[i]]}"

    # Verify golden 50% black-on-white linear blend (~188)
    mid50 = l2s[(s2l[0] * 128 + s2l[255] * 128 + 128) >> 8]
    assert 186 <= mid50 <= 189, f"unexpected 50% linear blend: {mid50}"

    # Symmetric polarity perceptual contrast compensation across 8 text-luminance buckets:
    # Dark text on light gets positive boost; light text on dark gets gentle attenuation
    # so Light and Dark themes achieve balanced optical weight under linear-light blending!
    k_buckets = [215, 172, 124, 70, 10, -58, -110, -150]
    cc = bytearray()
    for k in k_buckets:
        for a in range(256):
            if a == 0:
                cc.append(0)
            elif a == 255:
                cc.append(255)
            else:
                delta = int(round((a * (255 - a) * k) / (255.0 * 256.0)))
                cc.append(max(1, min(255, a + delta)))

    out = bytearray()
    for v in s2l:
        out.extend(struct.pack("<H", v))
    out.extend(bytes(l2s))
    out.extend(cc)
    assert len(out) == 512 + 4096 + 2048
    return bytes(out)


def build_pack(out_path: Path, enable_msdf: bool = True) -> None:
    t0 = time.monotonic()
    rep = build_repertoire()
    mtsdf_lib = load_mtsdf_lib() if enable_msdf else None
    if enable_msdf and mtsdf_lib is None:
        print("[mkfonts WARN] no C compiler found; omitting MTSDF block (outlines still exact)", file=sys.stderr)

    face_specs = [
        (Path("assets/rayquaza/fonts/Inter-Regular.ttf"),      0, 400, 0),  # 0: Sans Regular 400
        (Path("assets/rayquaza/fonts/Inter-Medium.ttf"),       0, 500, 0),  # 1: Sans Medium 500
        (Path("assets/rayquaza/fonts/Inter-SemiBold.ttf"),     0, 600, 0),  # 2: Sans SemiBold 600
        (Path("assets/rayquaza/fonts/Inter-Bold.ttf"),         0, 700, 0),  # 3: Sans Bold 700
        (Path("assets/rayquaza/fonts/RobotoMono-Regular.ttf"), 2, 400, 2),  # 4: Mono Regular 400 (monospace=bit1)
    ]

    faces_bytes: list[bytes] = []
    all_stats = []
    for path, fam, wt, flg in face_specs:
        fb, st = compile_face(path, fam, wt, flg, rep, mtsdf_lib, enable_msdf=enable_msdf)
        faces_bytes.append(fb)
        all_stats.append(st)

    lut_bytes = build_gamma_luts()

    # Assemble GFNT1 file: 32-byte header + FaceDir[n] (16 B each) + 6.5 KiB Gamma LUT block + face payloads
    nfaces = len(faces_bytes)
    buf = bytearray(32 + nfaces * 16)
    pad4(buf)
    lut_off = len(buf)
    buf.extend(lut_bytes)
    for idx, fb in enumerate(faces_bytes):
        pad4(buf)
        off = len(buf)
        buf.extend(fb)
        _, fam, wt, flg = face_specs[idx]
        struct.pack_into("<IIII", buf, 32 + idx * 16, off, len(fb), fam | (wt << 16), flg)
    pad4(buf)

    struct.pack_into(
        "<4sHHIIIIII",
        buf, 0,
        GFNT_MAGIC, GFNT_VERSION, nfaces, len(buf), 32, lut_off, 0, 0, 0,
    )

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(bytes(buf))
    dt = (time.monotonic() - t0) * 1000.0
    print(f"[GFNT1] wrote {out_path} ({nfaces} faces, {len(buf):,} B / {len(buf)/1024:.1f} KiB in {dt:.0f} ms)")
    for st in all_stats:
        print(
            f"  | {st['file']:24s}: {st['glyphs']}g | outlines={st['outlines_kb']:5.1f}K | "
            f"GPOS kern={st['kern_pairs']:4d} pairs ({st['kern_classes'][0]}x{st['kern_classes'][1]}, {st['kern_kb']:4.1f}K) | "
            f"MTSDF={st['msdf_glyphs']}g ({st['msdf_kb']:5.1f}K) | total={st['total_kb']:5.1f}K | "
            f"spots={st['spots']}"
        )
    verify_pack(out_path, expect_msdf=enable_msdf and mtsdf_lib is not None)


def verify_pack(pack_path: Path, expect_msdf: bool | None = None) -> None:
    """Parse back a compiled GFNT1 font pack and verify structural, cmap, outline, kern, and MTSDF integrity."""
    data = pack_path.read_bytes()
    if len(data) < 32:
        raise ValueError(f"{pack_path}: file too small ({len(data)} B)")
    magic, version, nfaces, total_bytes, dir_off, lut_off, _, _, _ = struct.unpack_from("<4sHHIIIIII", data, 0)
    if magic != GFNT_MAGIC or version != GFNT_VERSION:
        raise ValueError(f"{pack_path}: invalid header magic={magic!r} version={version}")
    if total_bytes != len(data):
        raise ValueError(f"{pack_path}: total_bytes mismatch ({total_bytes} != {len(data)})")
    if nfaces != 5:
        raise ValueError(f"{pack_path}: expected 5 faces, found {nfaces}")
    if dir_off != 32:
        raise ValueError(f"{pack_path}: unexpected dir_off {dir_off}")
    if lut_off + 6656 > len(data):
        raise ValueError(f"{pack_path}: truncated gamma LUT block")

    # Verify sRGB <-> linear round-trip in embedded LUT
    s2l = struct.unpack_from("<256H", data, lut_off)
    l2s = data[lut_off + 512 : lut_off + 512 + 4096]
    for i in range(256):
        if l2s[s2l[i]] != i:
            raise ValueError(f"{pack_path}: LUT round-trip mismatch at {i}")

    expected_faces = [
        (0, 400, 0),
        (0, 500, 0),
        (0, 600, 0),
        (0, 700, 0),
        (2, 400, 2),
    ]
    rep = build_repertoire()
    required_ui_cps = [
        0x00D7, 0x02B8, 0x03C0, 0x207B, 0x2080, 0x2081,
        0x2212, 0x221A, 0x2713, 0x2039, 0x203A, 0x2022, 0x2026,
        0x2190, 0x2191, 0x2192, 0x2193, 0x2318,
    ]

    for idx, (exp_fam, exp_wt, exp_flg) in enumerate(expected_faces):
        foff, flen, fam_wt, flg = struct.unpack_from("<IIII", data, dir_off + idx * 16)
        if foff + flen > len(data) or flen < 64:
            raise ValueError(f"{pack_path}: face {idx} out of bounds")
        if (fam_wt & 0xFFFF) != exp_fam or (fam_wt >> 16) != exp_wt or flg != exp_flg:
            raise ValueError(
                f"{pack_path}: face {idx} dir mismatch: got fam={fam_wt & 0xFFFF} wt={fam_wt >> 16} flg={flg}"
            )
        fb = data[foff : foff + flen]
        (
            fam, wt, sflg, upem,
            ascent, descent, _lg, xh, ch, _ov,
            num_g, _md, _mpr, nL, nR, _pad,
            cmap_off, metrics_off, kern_off, outline_off,
            msdf_off, msdf_len, face_len, _res,
        ) = struct.unpack_from("<HHHHhhhhhhHHHHHHIIIIIIII", fb, 0)
        if (fam, wt, sflg) != (exp_fam, exp_wt, exp_flg):
            raise ValueError(f"{pack_path}: face {idx} header mismatch")
        if face_len != flen or num_g != len(rep) or upem <= 0 or ascent <= 0 or descent >= 0 or xh <= 0 or ch <= 0:
            raise ValueError(f"{pack_path}: face {idx} invalid font metrics")

        # Parse cmap
        cmap_map: dict[int, int] = {}
        for cp in range(256):
            pg = struct.unpack_from("<H", fb, cmap_off + cp * 2)[0]
            if pg != 0 or cp == 0:
                cmap_map[cp] = pg
        ext_cnt = struct.unpack_from("<H", fb, cmap_off + 512)[0]
        for ei in range(ext_cnt):
            cp, pg, _ = struct.unpack_from("<IHH", fb, cmap_off + 516 + ei * 8)
            cmap_map[cp] = pg

        for cp in [ord("A"), ord("g"), ord("0"), 0x00D7, 0x03C0, 0x2212, 0x221A, 0x2022, 0x2026]:
            pg = cmap_map.get(cp, 0)
            if pg == 0 or pg >= num_g:
                raise ValueError(f"{pack_path}: face {idx} missing U+{cp:04X} in cmap")
        if fam == 0:
            for cp in required_ui_cps:
                pg = cmap_map.get(cp, 0)
                if pg == 0 or pg >= num_g:
                    raise ValueError(f"{pack_path}: Inter face {idx} missing UI glyph U+{cp:04X}")
                out_rel = struct.unpack_from("<I", fb, metrics_off + pg * 32 + 12)[0]
                if out_rel == 0xFFFFFFFF:
                    raise ValueError(f"{pack_path}: Inter face {idx} UI glyph U+{cp:04X} has empty outline")

        # Verify glyph metrics & outline records
        outline_end = msdf_off if msdf_off > 0 else flen
        msdf_chunks_raw: list[bytes] = []
        if msdf_off > 0 and msdf_len > 0:
            nch = struct.unpack_from("<I", fb, msdf_off)[0]
            for ci in range(nch):
                doff, clen, rlen = struct.unpack_from("<III", fb, msdf_off + 4 + ci * 12)
                raw = zlib.decompress(fb[msdf_off + doff : msdf_off + doff + clen])
                if len(raw) != rlen:
                    raise ValueError(f"{pack_path}: face {idx} MTSDF chunk {ci} length mismatch")
                msdf_chunks_raw.append(raw)
        elif expect_msdf:
            raise ValueError(f"{pack_path}: face {idx} missing expected MTSDF section")

        nonempty_outlines = 0
        msdf_tiles = 0
        for pg in range(num_g):
            (
                adv, _lsb, xmin, ymin, xmax, ymax,
                out_rel, mchunk, mw, mh, moff, _tx0, _ty0, _h0, _h1,
            ) = struct.unpack_from("<HhhhhhIHBBIhhhh", fb, metrics_off + pg * 32)
            if out_rel != 0xFFFFFFFF:
                p = outline_off + out_rel
                if p + 8 > outline_end:
                    raise ValueError(f"{pack_path}: face {idx} glyph {pg} outline out of range")
                ncont, npts, nhst, _ = struct.unpack_from("<HHHH", fb, p)
                if ncont == 0 or npts < 2 or xmax < xmin or ymax < ymin:
                    raise ValueError(f"{pack_path}: face {idx} glyph {pg} malformed outline header")
                rec_sz = 8 + nhst * 4 + ncont * 2 + npts * 8 + npts
                if p + rec_sz > outline_end:
                    raise ValueError(f"{pack_path}: face {idx} glyph {pg} outline record truncated")
                nonempty_outlines += 1
            if mchunk != 0xFFFF:
                if mchunk >= len(msdf_chunks_raw):
                    raise ValueError(f"{pack_path}: face {idx} glyph {pg} bad MTSDF chunk {mchunk}")
                tile_sz = mw * mh * 4
                if tile_sz == 0 or moff + tile_sz > len(msdf_chunks_raw[mchunk]):
                    raise ValueError(f"{pack_path}: face {idx} glyph {pg} bad MTSDF tile slice")
                msdf_tiles += 1

        if nonempty_outlines < 100:
            raise ValueError(f"{pack_path}: face {idx} unexpectedly few outlines ({nonempty_outlines})")
        if expect_msdf and msdf_tiles < 90:
            raise ValueError(f"{pack_path}: face {idx} unexpectedly few MTSDF tiles ({msdf_tiles})")

        # Verify kerning table bounds & sanity
        k_len = (num_g + 3) & ~3
        mat_off = kern_off + 2 * k_len
        if mat_off + nL * nR * 2 > outline_off:
            raise ValueError(f"{pack_path}: face {idx} kerning table truncated")
        if fam == 0 and (nL <= 1 or nR <= 1):
            raise ValueError(f"{pack_path}: Inter face {idx} missing expected kerning classes")
        if (sflg & 2) and (nL != 1 or nR != 1):
            raise ValueError(f"{pack_path}: Mono face {idx} should not have kerning")

    print(f"[GFNT1] verified {pack_path} ({nfaces} faces, {len(rep)} glyphs/face, LUT+cmap+outlines+kern+MTSDF OK)")


def main() -> int:
    ap = argparse.ArgumentParser(description="Compile Groudon / Rayquaza GFNT1 unified outline + MTSDF font pack")
    ap.add_argument("-o", "--output", default="assets/rayquaza/fonts/fonts.gfnt")
    ap.add_argument("--no-msdf", action="store_true")
    ap.add_argument("--verify", action="store_true", help="Verify an existing GFNT1 pack without rebuilding")
    args = ap.parse_args()
    out = Path(args.output)
    if args.verify:
        verify_pack(out)
        return 0
    build_pack(out, enable_msdf=not args.no_msdf)
    return 0


if __name__ == "__main__":
    sys.exit(main())
