#!/usr/bin/env python3
"""Deterministic elementary-OS-inspired atmospheric mountain wallpaper generator.

License: MIT
Python 3 stdlib only (struct + zlib PNG encoder, zero external dependencies).
Generates 1920x1080 24-bit RGB PNGs with antialiased ridgelines, aerial mist
perspective, and deterministic subtle film grain to prevent 8-bit banding:
  - assets/rayquaza/wallpapers/default_light.png (cool slate-blue / teal day)
  - assets/rayquaza/wallpapers/default_dark.png  (deep twilight slate / indigo)
"""

from __future__ import annotations

import argparse
import dataclasses
import math
import struct
import sys
import time
import zlib
from pathlib import Path

WIDTH = 1920
HEIGHT = 1080

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


@dataclasses.dataclass(frozen=True)
class RidgeLayer:
    base_y: float        # vertical anchor as fraction of height (0=top, 1=bottom)
    amp: float           # height amplitude as fraction of height
    freqs: tuple[tuple[float, float, float], ...]  # (cycles_across_width, phase, weight)
    crest_rgb: tuple[float, float, float]
    base_rgb: tuple[float, float, float]
    mist_rgb: tuple[float, float, float]
    mist_height: float   # vertical mist fade distance in pixels


@dataclasses.dataclass(frozen=True)
class WallpaperTheme:
    name: str
    filename: str
    sky_top: tuple[float, float, float]
    sky_mid: tuple[float, float, float]
    sky_horizon: tuple[float, float, float]
    glow_center: tuple[float, float]  # (fx, fy) in [0..1]
    glow_rgb: tuple[float, float, float]
    glow_strength: float
    ridges: tuple[RidgeLayer, ...]
    seed: int


LIGHT_THEME = WallpaperTheme(
    name="Rayquaza Day (Slate-Blue / Teal)",
    filename="default_light.png",
    sky_top=(72.0, 106.0, 134.0),       # calm slate-blue top (high legibility for Wingull white text)
    sky_mid=(134.0, 174.0, 198.0),      # cool misty cerulean
    sky_horizon=(212.0, 229.0, 236.0),  # pale silver-teal horizon
    glow_center=(0.64, 0.44),
    glow_rgb=(242.0, 246.0, 244.0),
    glow_strength=0.38,
    ridges=(
        # Distant alpine silhouette
        RidgeLayer(
            base_y=0.47,
            amp=0.075,
            freqs=((1.0, 0.6, 0.50), (2.3, 2.1, 0.28), (4.7, 0.9, 0.14), (8.5, 4.2, 0.08)),
            crest_rgb=(122.0, 158.0, 178.0),
            base_rgb=(170.0, 198.0, 210.0),
            mist_rgb=(196.0, 217.0, 226.0),
            mist_height=210.0,
        ),
        # Mid-far teal-slate range
        RidgeLayer(
            base_y=0.58,
            amp=0.068,
            freqs=((0.85, 2.4, 0.52), (1.95, 0.4, 0.28), (3.8, 3.3, 0.13), (7.1, 1.7, 0.07)),
            crest_rgb=(79.0, 120.0, 144.0),
            base_rgb=(122.0, 158.0, 176.0),
            mist_rgb=(162.0, 191.0, 204.0),
            mist_height=190.0,
        ),
        # Mid-near deep coastal ridge
        RidgeLayer(
            base_y=0.71,
            amp=0.062,
            freqs=((0.75, 4.1, 0.56), (1.7, 1.5, 0.27), (3.4, 5.2, 0.11), (6.4, 2.8, 0.06)),
            crest_rgb=(46.0, 82.0, 106.0),
            base_rgb=(66.0, 105.0, 128.0),
            mist_rgb=(112.0, 148.0, 166.0),
            mist_height=165.0,
        ),
        # Calm foreground slope
        RidgeLayer(
            base_y=0.85,
            amp=0.048,
            freqs=((0.65, 1.2, 0.60), (1.45, 3.8, 0.26), (2.9, 0.5, 0.10), (5.3, 4.9, 0.04)),
            crest_rgb=(26.0, 50.0, 68.0),
            base_rgb=(18.0, 35.0, 50.0),
            mist_rgb=(54.0, 84.0, 104.0),
            mist_height=120.0,
        ),
    ),
    seed=0x52415951,
)

DARK_THEME = WallpaperTheme(
    name="Rayquaza Twilight (Slate / Indigo)",
    filename="default_dark.png",
    sky_top=(14.0, 22.0, 40.0),         # deep midnight indigo
    sky_mid=(28.0, 42.0, 70.0),         # twilight slate-indigo
    sky_horizon=(54.0, 76.0, 110.0),    # serene twilight horizon
    glow_center=(0.64, 0.44),
    glow_rgb=(98.0, 134.0, 178.0),
    glow_strength=0.34,
    ridges=(
        # Distant alpine silhouette
        RidgeLayer(
            base_y=0.47,
            amp=0.075,
            freqs=((1.0, 0.6, 0.50), (2.3, 2.1, 0.28), (4.7, 0.9, 0.14), (8.5, 4.2, 0.08)),
            crest_rgb=(36.0, 52.0, 80.0),
            base_rgb=(48.0, 68.0, 100.0),
            mist_rgb=(58.0, 80.0, 114.0),
            mist_height=210.0,
        ),
        # Mid-far twilight range
        RidgeLayer(
            base_y=0.58,
            amp=0.068,
            freqs=((0.85, 2.4, 0.52), (1.95, 0.4, 0.28), (3.8, 3.3, 0.13), (7.1, 1.7, 0.07)),
            crest_rgb=(25.0, 38.0, 62.0),
            base_rgb=(34.0, 50.0, 78.0),
            mist_rgb=(44.0, 62.0, 92.0),
            mist_height=190.0,
        ),
        # Mid-near indigo ridge
        RidgeLayer(
            base_y=0.71,
            amp=0.062,
            freqs=((0.75, 4.1, 0.56), (1.7, 1.5, 0.27), (3.4, 5.2, 0.11), (6.4, 2.8, 0.06)),
            crest_rgb=(17.0, 26.0, 44.0),
            base_rgb=(22.0, 34.0, 56.0),
            mist_rgb=(30.0, 45.0, 72.0),
            mist_height=165.0,
        ),
        # Calm foreground twilight valley
        RidgeLayer(
            base_y=0.85,
            amp=0.048,
            freqs=((0.65, 1.2, 0.60), (1.45, 3.8, 0.26), (2.9, 0.5, 0.10), (5.3, 4.9, 0.04)),
            crest_rgb=(11.0, 17.0, 30.0),
            base_rgb=(8.0, 12.0, 22.0),
            mist_rgb=(18.0, 28.0, 46.0),
            mist_height=120.0,
        ),
    ),
    seed=0x4441524B,
)


def _png_chunk(tag: bytes, payload: bytes) -> bytes:
    crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
    return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)


def _encode_png_rgb(width: int, height: int, scanlines: list[bytes]) -> bytes:
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = b"".join(scanlines)
    idat = zlib.compress(raw, level=6)
    return (
        PNG_SIGNATURE
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", idat)
        + _png_chunk(b"IEND", b"")
    )


def _precompute_ridge_profile(layer: RidgeLayer, width: int, height: int) -> list[float]:
    prof = [0.0] * width
    two_pi = 2.0 * math.pi
    base_px = layer.base_y * height
    amp_px = layer.amp * height
    inv_w = 1.0 / float(width)
    for x in range(width):
        u = x * inv_w
        h = 0.0
        for cyc, phase, weight in layer.freqs:
            h += math.sin(u * cyc * two_pi + phase) * weight
        # Gentle broad arch toward sides for balanced composition
        arch = -0.18 * math.cos((u - 0.5) * math.pi)
        prof[x] = base_px + (h + arch) * amp_px
    return prof


def render_wallpaper(theme: WallpaperTheme, width: int = WIDTH, height: int = HEIGHT) -> bytes:
    t0 = time.monotonic()
    profiles = [_precompute_ridge_profile(r, width, height) for r in theme.ridges]
    # Precompute horizontal glow decay along X (aspect-corrected ellipse)
    gx_px = theme.glow_center[0] * width
    gy_px = theme.glow_center[1] * height
    inv_rx2 = 1.0 / ((width * 0.44) ** 2)
    inv_ry2 = 1.0 / ((height * 0.36) ** 2)
    dx2_arr = [((x - gx_px) ** 2) * inv_rx2 for x in range(width)]

    # Precompute small deterministic grain LUT (triangular PDF in [-1.5, +1.5] for smooth dithering)
    grain_lut = [0.0] * 4096
    s = theme.seed & 0xFFFFFFFF
    for i in range(4096):
        s = (s * 1664525 + 1013904223) & 0xFFFFFFFF
        u1 = ((s >> 16) & 0xFFFF) / 65535.0
        s = (s * 1664525 + 1013904223) & 0xFFFFFFFF
        u2 = ((s >> 16) & 0xFFFF) / 65535.0
        grain_lut[i] = (u1 - u2) * 1.5

    st_r, st_g, st_b = theme.sky_top
    sm_r, sm_g, sm_b = theme.sky_mid
    sh_r, sh_g, sh_b = theme.sky_horizon
    gl_r, gl_g, gl_b = theme.glow_rgb
    gl_s = theme.glow_strength

    # Unpack ridge constants locally for fast scanline rendering
    ridges_info = []
    for idx, layer in enumerate(theme.ridges):
        ridges_info.append((
            profiles[idx],
            layer.crest_rgb[0], layer.crest_rgb[1], layer.crest_rgb[2],
            layer.base_rgb[0], layer.base_rgb[1], layer.base_rgb[2],
            layer.mist_rgb[0], layer.mist_rgb[1], layer.mist_rgb[2],
            1.0 / layer.mist_height,
            min(profiles[idx]) - 1.5,
        ))

    scanlines: list[bytes] = []
    inv_h = 1.0 / float(height - 1)
    row_len = width * 3

    for y in range(height):
        v = y * inv_h
        # Smooth 2-stage sky gradient (top -> mid -> horizon)
        if v < 0.38:
            t = v / 0.38
            t = t * t * (3.0 - 2.0 * t)
            sky_r = st_r + (sm_r - st_r) * t
            sky_g = st_g + (sm_g - st_g) * t
            sky_b = st_b + (sm_b - st_b) * t
        else:
            t = min(1.0, (v - 0.38) / 0.32)
            t = t * t * (3.0 - 2.0 * t)
            sky_r = sm_r + (sh_r - sm_r) * t
            sky_g = sm_g + (sh_g - sm_g) * t
            sky_b = sm_b + (sh_b - sm_b) * t

        dy2 = ((y - gy_px) ** 2) * inv_ry2
        # Active ridges whose minimum y is <= y + 1.5
        active = [ri for ri in ridges_info if y >= ri[11]]

        row = bytearray(row_len)
        g_row_off = (y * 197 + 31) & 4095
        yf = float(y)

        if not active:
            # Pure sky + horizon glow scanline (fast path for top ~40% of image)
            for x in range(width):
                d2 = dx2_arr[x] + dy2
                if d2 < 4.5:
                    g = math.exp(-d2 * 1.45) * gl_s
                    r = sky_r + (gl_r - sky_r) * g
                    gr = sky_g + (gl_g - sky_g) * g
                    b = sky_b + (gl_b - sky_b) * g
                else:
                    r, gr, b = sky_r, sky_g, sky_b
                n = grain_lut[(x + g_row_off) & 4095]
                ri_i = int(r + n + 0.5)
                gi_i = int(gr + n + 0.5)
                bi_i = int(b + n + 0.5)
                o = x * 3
                row[o] = 0 if ri_i < 0 else (255 if ri_i > 255 else ri_i)
                row[o + 1] = 0 if gi_i < 0 else (255 if gi_i > 255 else gi_i)
                row[o + 2] = 0 if bi_i < 0 else (255 if bi_i > 255 else bi_i)
        else:
            for x in range(width):
                d2 = dx2_arr[x] + dy2
                if d2 < 4.5:
                    g = math.exp(-d2 * 1.45) * gl_s
                    r = sky_r + (gl_r - sky_r) * g
                    gr = sky_g + (gl_g - sky_g) * g
                    b = sky_b + (gl_b - sky_b) * g
                else:
                    r, gr, b = sky_r, sky_g, sky_b

                for prof, cr, cg, cb, br, bg, bb, mr, mg, mb, inv_mh, _ in active:
                    dy = yf - prof[x]
                    if dy > -0.5:
                        # Smooth 1.2px antialiased ridge boundary
                        cov = 1.0 if dy >= 0.7 else (dy + 0.5) / 1.2
                        # Vertical body gradient + gentle aerial mist at lower depth
                        depth_t = 1.0 - math.exp(-max(0.0, dy) * inv_mh)
                        lr = cr + (br - cr) * depth_t
                        lg = cg + (bg - cg) * depth_t
                        lb = cb + (bb - cb) * depth_t
                        # Subtle atmospheric mist veil increasing slightly toward valley base
                        mist_a = 0.22 * (depth_t * depth_t)
                        lr += (mr - lr) * mist_a
                        lg += (mg - lg) * mist_a
                        lb += (mb - lb) * mist_a
                        if cov >= 1.0:
                            r, gr, b = lr, lg, lb
                        else:
                            r += (lr - r) * cov
                            gr += (lg - gr) * cov
                            b += (lb - b) * cov

                n = grain_lut[(x + g_row_off) & 4095]
                ri_i = int(r + n + 0.5)
                gi_i = int(gr + n + 0.5)
                bi_i = int(b + n + 0.5)
                o = x * 3
                row[o] = 0 if ri_i < 0 else (255 if ri_i > 255 else ri_i)
                row[o + 1] = 0 if gi_i < 0 else (255 if gi_i > 255 else gi_i)
                row[o + 2] = 0 if bi_i < 0 else (255 if bi_i > 255 else bi_i)

        # PNG filter type 1 (Sub) gives crisp compression on smooth horizontal gradients
        filt = bytearray(1 + row_len)
        filt[0] = 1
        filt[1] = row[0]
        filt[2] = row[1]
        filt[3] = row[2]
        for i in range(3, row_len):
            filt[1 + i] = (row[i] - row[i - 3]) & 0xFF
        scanlines.append(bytes(filt))

    png_bytes = _encode_png_rgb(width, height, scanlines)
    dt = (time.monotonic() - t0) * 1000.0
    print(f"[mkwallpapers] rendered {theme.filename} ({width}x{height} RGB8, {len(png_bytes):,} B / {len(png_bytes)/1024:.1f} KiB in {dt:.0f} ms)")
    return png_bytes


def verify_png(path: Path, expected_w: int = WIDTH, expected_h: int = HEIGHT) -> None:
    data = path.read_bytes()
    if not data.startswith(PNG_SIGNATURE):
        raise ValueError(f"{path}: bad PNG signature")
    pos = 8
    idat_parts: list[bytes] = []
    seen_ihdr = False
    seen_iend = False
    while pos + 12 <= len(data):
        ln = struct.unpack_from(">I", data, pos)[0]
        tag = data[pos + 4 : pos + 8]
        payload = data[pos + 8 : pos + 8 + ln]
        stored_crc = struct.unpack_from(">I", data, pos + 8 + ln)[0]
        calc_crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        if stored_crc != calc_crc:
            raise ValueError(f"{path}: PNG chunk {tag!r} CRC mismatch")
        if tag == b"IHDR":
            w, h, bd, ct, cm, fm, im = struct.unpack(">IIBBBBB", payload)
            if (w, h, bd, ct, cm, fm, im) != (expected_w, expected_h, 8, 2, 0, 0, 0):
                raise ValueError(f"{path}: unexpected IHDR {(w, h, bd, ct, cm, fm, im)}")
            seen_ihdr = True
        elif tag == b"IDAT":
            idat_parts.append(payload)
        elif tag == b"IEND":
            seen_iend = True
            pos += 12 + ln
            break
        pos += 12 + ln
    if not seen_ihdr or not seen_iend or pos != len(data):
        raise ValueError(f"{path}: malformed PNG chunk sequence")
    raw = zlib.decompress(b"".join(idat_parts))
    expected_raw = expected_h * (1 + expected_w * 3)
    if len(raw) != expected_raw:
        raise ValueError(f"{path}: decompressed length mismatch ({len(raw)} != {expected_raw})")
    print(f"[mkwallpapers] verified {path} ({expected_w}x{expected_h} RGB8 PNG, CRC+IDAT OK)")


def _decode_png_rgb(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    if not data.startswith(PNG_SIGNATURE):
        raise ValueError(f"{path}: bad PNG signature")
    pos = 8
    idat_parts: list[bytes] = []
    w = h = 0
    while pos + 12 <= len(data):
        ln = struct.unpack_from(">I", data, pos)[0]
        tag = data[pos + 4 : pos + 8]
        payload = data[pos + 8 : pos + 8 + ln]
        pos += 12 + ln
        if tag == b"IHDR":
            w, h, bd, ct, cm, fm, im = struct.unpack(">IIBBBBB", payload)
            if (bd, ct, cm, fm, im) != (8, 2, 0, 0, 0):
                raise ValueError(f"{path}: unsupported PNG format {(bd, ct, cm, fm, im)}")
        elif tag == b"IDAT":
            idat_parts.append(payload)
        elif tag == b"IEND":
            break
    raw = zlib.decompress(b"".join(idat_parts))
    stride = w * 3
    out = bytearray(h * stride)
    prev = bytearray(stride)
    p = 0
    for y in range(h):
        ft = raw[p]
        p += 1
        row = bytearray(raw[p : p + stride])
        p += stride
        if ft == 1:
            for i in range(3, stride):
                row[i] = (row[i] + row[i - 3]) & 0xFF
        elif ft == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ft == 3:
            for i in range(stride):
                a = row[i - 3] if i >= 3 else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ft == 4:
            for i in range(stride):
                a = row[i - 3] if i >= 3 else 0
                b = prev[i]
                c = prev[i - 3] if i >= 3 else 0
                pa = abs(b - c)
                pb = abs(a - c)
                pc = abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        out[y * stride : (y + 1) * stride] = row
        prev = row
    return w, h, bytes(out)


def encode_qoi_rgb(width: int, height: int, rgb: bytes) -> bytes:
    """Lossless QOI encoder (3-channel RGB, sRGB) for fast boot-time wallpaper decode."""
    out = bytearray(struct.pack(">4sIIBB", b"qoif", width, height, 3, 0))
    index = [(0, 0, 0, 0)] * 64
    pr = pg = pb = 0
    run = 0
    n = width * height
    last_off = (n - 1) * 3
    for off in range(0, n * 3, 3):
        r = rgb[off]
        g = rgb[off + 1]
        b = rgb[off + 2]
        if r == pr and g == pg and b == pb:
            run += 1
            if run == 62 or off == last_off:
                out.append(0xC0 | (run - 1))
                run = 0
        else:
            if run > 0:
                out.append(0xC0 | (run - 1))
                run = 0
            hidx = (r * 3 + g * 5 + b * 7 + 255 * 11) & 63
            if index[hidx] == (r, g, b, 255):
                out.append(hidx)
            else:
                index[hidx] = (r, g, b, 255)
                dr = ((r - pr + 128) & 255) - 128
                dg = ((g - pg + 128) & 255) - 128
                db = ((b - pb + 128) & 255) - 128
                dgr = dr - dg
                dgb = db - dg
                if -2 <= dr <= 1 and -2 <= dg <= 1 and -2 <= db <= 1:
                    out.append(0x40 | ((dr + 2) << 4) | ((dg + 2) << 2) | (db + 2))
                elif -32 <= dg <= 31 and -8 <= dgr <= 7 and -8 <= dgb <= 7:
                    out.append(0x80 | (dg + 32))
                    out.append(((dgr + 8) << 4) | (dgb + 8))
                else:
                    out.extend((0xFE, r, g, b))
            pr, pg, pb = r, g, b
    out.extend(b"\x00\x00\x00\x00\x00\x00\x00\x01")
    return bytes(out)


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate deterministic Rayquaza 1920x1080 wallpapers")
    ap.add_argument("-o", "--outdir", type=Path, default=Path("assets/rayquaza/wallpapers"))
    ap.add_argument("--png-to-qoi", nargs=2, metavar=("SRC_PNG", "DST_QOI"),
                    help="Losslessly transcode an RGB8 PNG wallpaper into a fast-decode QOI file")
    args = ap.parse_args()
    if args.png_to_qoi:
        src = Path(args.png_to_qoi[0])
        dst = Path(args.png_to_qoi[1])
        w, h, rgb = _decode_png_rgb(src)
        qoi = encode_qoi_rgb(w, h, rgb)
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(qoi)
        return 0
    args.outdir.mkdir(parents=True, exist_ok=True)
    for theme in (LIGHT_THEME, DARK_THEME):
        out_path = args.outdir / theme.filename
        out_path.write_bytes(render_wallpaper(theme))
        verify_png(out_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
