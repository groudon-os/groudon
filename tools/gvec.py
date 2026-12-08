#!/usr/bin/env python3
"""
tools/gvec.py — GVEC 2 Reference Parser, Q32.16 Linear-Light Rasterizer,
and GV2B Binary Codec (conformance reference for docs/spec/GVEC-v2-draft.md).

Zero external dependencies beyond Python standard library (+ zlib/struct/math).
"""

import base64
import math
import struct
import zlib

# =============================================================================
# Constants & Spec Limits (docs/spec/GVEC-v2-draft.md §5, §11)
# =============================================================================

Q16_SHIFT = 16
Q16_ONE = 1 << Q16_SHIFT
Q16_HALF = 1 << (Q16_SHIFT - 1)

MAX_SOURCE_BYTES = 16 * 1024 * 1024
MAX_LINE_BYTES = 1 * 1024 * 1024
MAX_IDENT_BYTES = 63
MAX_CANVAS_Q16 = 65536 * Q16_ONE
MAX_COORD_Q16 = 1048576 * Q16_ONE
MAX_CTM_Q16 = 4096 * Q16_ONE
MAX_TARGET_DIM = 8192
MAX_TARGET_PIXELS = 16 * 1024 * 1024
MAX_DEPTH = 32
MAX_DEFS = 4096
MAX_STOPS = 256
MAX_DASH = 32
MAX_COMMANDS = 1_000_000
MAX_SEGMENTS = 2_000_000
MAX_BLUR_RAD = 128
MAX_RASTER_PIXELS = 16 * 1024 * 1024
MAX_WORK_UNITS = 268_435_456

# Winding / Cap / Join / Blend / Paint kinds
WIND_NONZERO = 0
WIND_EVENODD = 1

CAP_BUTT = 0
CAP_ROUND = 1
CAP_SQUARE = 2

JOIN_MITER = 0
JOIN_ROUND = 1
JOIN_BEVEL = 2

BLEND_SRC_OVER = 0
BLEND_MULTIPLY = 1
BLEND_SCREEN = 2

PAINT_NONE = 0
PAINT_COLOR = 1
PAINT_GRADIENT = 2

GRAD_LINEAR = 0
GRAD_RADIAL = 1
GRAD_CONIC = 2

GRAD_SPACE_LINEAR = 0
GRAD_SPACE_SRGB = 1

# Path verb constants
VERB_MOVE = 0
VERB_LINE = 1
VERB_QUAD = 2
VERB_CUBIC = 3
VERB_ARC = 4
VERB_CLOSE = 5

# GV2B binary opcodes (1:1 lossless wire encoding of GVEC v2 logical ops)
GV2B_MAGIC = b"GV2B"
GV2B_VERSION = 2

OP_END_STREAM   = 0x00
OP_FILL_NONE    = 0x01
OP_FILL_COLOR   = 0x02  # u32 rgba (r,g,b,a)
OP_FILL_GRAD    = 0x03  # u16 grad_idx
OP_STROKE_NONE  = 0x04
OP_STROKE_COLOR = 0x05  # u32 rgba
OP_STROKE_GRAD  = 0x06  # u16 grad_idx
OP_WIDTH        = 0x07  # i64 q16
OP_CAP          = 0x08  # u8
OP_JOIN         = 0x09  # u8
OP_MITER        = 0x0A  # i64 q16
OP_DASH         = 0x0B  # u8 count, [i64 offset, i64*count]
OP_WINDING      = 0x0C  # u8
OP_OPACITY      = 0x0D  # i64 q16
OP_TRANSLATE    = 0x0E  # i64 x, i64 y
OP_ROTATE       = 0x0F  # i64 deg
OP_SCALE        = 0x10  # i64 sx, i64 sy
OP_MATRIX       = 0x11  # i64 a,b,c,d,e,f
OP_PUSH         = 0x12
OP_POP          = 0x13
OP_RECT         = 0x14  # i64 x,y,w,h
OP_ROUNDRECT    = 0x15  # i64 x,y,w,h,r
OP_CIRCLE       = 0x16  # i64 x,y,r
OP_ELLIPSE      = 0x17  # i64 x,y,rx,ry
OP_POLYGON      = 0x18  # u32 npts, (i64 x, i64 y)*npts
OP_PATH         = 0x19  # u32 nverbs, verb records
OP_SQUIRCLE     = 0x1A  # i64 x,y,w,h,r
OP_CLIP         = 0x1B  # u8 rule, u32 nverbs, verb records
OP_UNCLIP       = 0x1C
OP_LAYER_BEGIN  = 0x1D  # i64 x,y,w,h,alpha
OP_LAYER_END    = 0x1E
OP_DRAW_DEF     = 0x1F  # u16 def_idx
OP_SHADOW       = 0x20  # u8 enabled, [i64 dx,dy,r, u32 rgba]
OP_BLUR         = 0x21  # i64 r
OP_BLEND        = 0x22  # u8 mode
OP_MASK_BEGIN   = 0x23  # i64 x,y,w,h
OP_MASK_CONTENT = 0x24
OP_MASK_END     = 0x25
OP_IMAGE        = 0x26  # u16 raster_idx, i64 x,y,w,h
OP_DEF_GRAD     = 0x30  # u8 kind, u8 space, i64 p0..p3, u16 nstops, (i64 off, u32 rgba)*nstops
OP_DEF_RASTER   = 0x31  # u8 mode (0=inline_png, 1=pack_blob), u32 len_or_id, [png_bytes]
OP_DEF_BEGIN    = 0x32  # u32 cmd_byte_len, nested commands...


# =============================================================================
# Error Diagnostics (§11)
# =============================================================================

class GvecError(Exception):
    def __init__(self, kind: str, message: str, line: int = 0, col: int = 0):
        self.kind = kind  # syntax | unsupported | range | resource | cancelled
        self.message = message
        self.line = line
        self.col = col
        loc = f" (line {line}, col {col})" if line > 0 else ""
        super().__init__(f"[{kind}]{loc}: {message}")


# =============================================================================
# Exact sRGB <-> Linear-16 LUTs (§10, IEC 61966-2-1)
# =============================================================================

def _build_srgb_luts():
    s2l = [0] * 256
    for i in range(256):
        c = i / 255.0
        lin = c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
        s2l[i] = int(round(lin * 65535.0))
    l2s = [0] * 4096
    for i in range(4096):
        lin = i / 4095.0
        s = lin * 12.92 if lin <= 0.0031308 else 1.055 * (lin ** (1.0 / 2.4)) - 0.055
        l2s[i] = max(0, min(255, int(round(s * 255.0))))
    return tuple(s2l), tuple(l2s)


SRGB8_TO_LIN16, LIN12_TO_SRGB8 = _build_srgb_luts()


def lin16_to_srgb8(v: int) -> int:
    if v <= 0:
        return 0
    if v >= 65535:
        return 255
    # Map 0..65535 -> 0..4095 with rounding
    idx = (v * 4095 + 32767) // 65535
    return LIN12_TO_SRGB8[idx]


# =============================================================================
# Exact Q32.16 Arithmetic & Decimal Parsing (§4, §5)
# =============================================================================

def parse_q16(tok: str, line: int = 0, col: int = 0) -> int:
    """Exact decimal -> signed Q32.16 round-to-nearest ties-to-even (§4, §5)."""
    if not tok:
        raise GvecError("syntax", "empty number", line, col)
    neg = False
    i = 0
    if tok[0] == "-":
        neg = True
        i = 1
    elif tok[0] == "+":
        raise GvecError("syntax", f"leading '+' not allowed in number: {tok!r}", line, col)
    if i >= len(tok):
        raise GvecError("syntax", f"invalid number: {tok!r}", line, col)
    dot = tok.find(".", i)
    if dot == -1:
        int_s = tok[i:]
        frac_s = ""
    else:
        int_s = tok[i:dot]
        frac_s = tok[dot + 1:]
        if not frac_s or "." in frac_s:
            raise GvecError("syntax", f"invalid fractional part: {tok!r}", line, col)
    if not int_s or len(int_s) > 10 or len(frac_s) > 6:
        raise GvecError("syntax", f"number digit count out of grammar bounds: {tok!r}", line, col)
    if not (int_s.isascii() and int_s.isdigit()):
        raise GvecError("syntax", f"invalid integer digits: {tok!r}", line, col)
    if frac_s and not (frac_s.isascii() and frac_s.isdigit()):
        raise GvecError("syntax", f"invalid fractional digits: {tok!r}", line, col)

    int_val = int(int_s)
    if frac_s:
        scale = 10 ** len(frac_s)
        frac_val = int(frac_s)
        num = (int_val * scale + frac_val) * Q16_ONE
        q, r = divmod(num, scale)
        twice_r = r * 2
        if twice_r > scale or (twice_r == scale and (q & 1)):
            q += 1
    else:
        q = int_val * Q16_ONE

    if neg:
        q = -q
    # Check signed 48-bit Q32.16 range (-2^47 .. 2^47 - 1)
    if q < -(1 << 47) or q >= (1 << 47):
        raise GvecError("range", f"number out of Q32.16 range: {tok!r}", line, col)
    return q


def format_q16(q: int) -> str:
    """Format Q32.16 back to minimal valid GVEC 2 decimal token."""
    if q == 0:
        return "0"
    neg = q < 0
    uq = -q if neg else q
    ip = uq >> 16
    fp = uq & 0xFFFF
    if fp == 0:
        return f"-{ip}" if neg else str(ip)
    # 6 decimal digits exact enough to round-trip every 1/65536 step uniquely
    dec = (fp * 1_000_000 + 32768) // 65536
    if dec == 1_000_000:
        ip += 1
        return f"-{ip}" if neg else str(ip)
    fs = f"{dec:06d}".rstrip("0")
    return f"{'-' if neg else ''}{ip}.{fs}"


def float_to_q16(v: float) -> int:
    q = int(round(v * Q16_ONE))
    return q


def q16_mul(a: int, b: int) -> int:
    prod = a * b
    if prod >= 0:
        return (prod + Q16_HALF) >> Q16_SHIFT
    return -(((-prod) + Q16_HALF) >> Q16_SHIFT)


def q16_div(a: int, b: int) -> int:
    if b == 0:
        raise GvecError("range", "division by zero")
    neg = (a < 0) ^ (b < 0)
    ua = abs(a) << Q16_SHIFT
    ub = abs(b)
    q = (ua + (ub >> 1)) // ub
    return -q if neg else q


def parse_color(tok: str, line: int = 0, col: int = 0):
    if not tok.startswith("#") or len(tok) not in (7, 9):
        raise GvecError("syntax", f"invalid hex color: {tok!r}", line, col)
    hx = tok[1:]
    try:
        r = int(hx[0:2], 16)
        g = int(hx[2:4], 16)
        b = int(hx[4:6], 16)
        a = int(hx[6:8], 16) if len(hx) == 8 else 255
    except ValueError:
        raise GvecError("syntax", f"invalid hex digits in color: {tok!r}", line, col)
    return (r, g, b, a)


def is_valid_ident(s: str) -> bool:
    if not s or len(s) > MAX_IDENT_BYTES or not s.isascii():
        return False
    if not s[0].isalpha():
        return False
    for ch in s[1:]:
        if not (ch.isalnum() or ch in "_-."):
            return False
    return True


# =============================================================================
# Pure-Python PNG Decoder (RFC 2083, zero external deps, strict validation)
# =============================================================================

def decode_png_rgba(data: bytes):
    """Validate and decode a static PNG into (width, height, rgba_bytes)."""
    if len(data) < 33 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise GvecError("syntax", "invalid PNG signature")
    pos = 8
    w = h = bit_depth = color_type = comp = filt = interlace = 0
    seen_ihdr = False
    seen_iend = False
    palette = None
    trns = None
    idat = bytearray()

    while pos < len(data):
        if pos + 12 > len(data):
            raise GvecError("syntax", "truncated PNG chunk")
        clen = struct.unpack_from(">I", data, pos)[0]
        ctype = data[pos + 4:pos + 8]
        if pos + 12 + clen > len(data):
            raise GvecError("syntax", "PNG chunk exceeds buffer")
        cdata = data[pos + 8:pos + 8 + clen]
        crc_got = struct.unpack_from(">I", data, pos + 8 + clen)[0]
        crc_exp = zlib.crc32(ctype + cdata) & 0xFFFFFFFF
        if crc_got != crc_exp:
            raise GvecError("syntax", f"PNG CRC mismatch in {ctype!r}")
        pos += 12 + clen

        if ctype == b"IHDR":
            if seen_ihdr or clen != 13:
                raise GvecError("syntax", "invalid IHDR")
            w, h, bit_depth, color_type, comp, filt, interlace = struct.unpack(">IIBBBBB", cdata)
            if w == 0 or h == 0 or w > MAX_TARGET_DIM or h > MAX_TARGET_DIM or w * h > MAX_RASTER_PIXELS:
                raise GvecError("resource", f"PNG dimensions out of range: {w}x{h}")
            if comp != 0 or filt != 0 or interlace not in (0, 1):
                raise GvecError("unsupported", "unsupported PNG compression/filter/interlace")
            if color_type not in (0, 2, 3, 4, 6):
                raise GvecError("unsupported", f"unsupported PNG color type {color_type}")
            if bit_depth not in (1, 2, 4, 8, 16):
                raise GvecError("unsupported", f"unsupported PNG bit depth {bit_depth}")
            seen_ihdr = True
        elif ctype == b"acTL":
            raise GvecError("unsupported", "animated PNG (APNG) is forbidden")
        elif ctype == b"PLTE":
            if clen % 3 != 0:
                raise GvecError("syntax", "invalid PLTE length")
            palette = [cdata[i:i + 3] for i in range(0, clen, 3)]
        elif ctype == b"tRNS":
            trns = cdata
        elif ctype == b"IDAT":
            if not seen_ihdr:
                raise GvecError("syntax", "IDAT before IHDR")
            idat.extend(cdata)
        elif ctype == b"IEND":
            seen_iend = True
            break

    if not seen_ihdr or not seen_iend:
        raise GvecError("syntax", "incomplete PNG (missing IHDR/IEND)")
    if interlace != 0:
        raise GvecError("unsupported", "interlaced PNG not supported in draft decoder")

    try:
        raw = zlib.decompress(bytes(idat))
    except zlib.error as e:
        raise GvecError("syntax", f"PNG zlib error: {e}")

    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color_type]
    bpp = max(1, (channels * bit_depth + 7) // 8)
    stride = (w * channels * bit_depth + 7) // 8
    if len(raw) < h * (stride + 1):
        raise GvecError("syntax", "PNG decompressed data too short")

    # Unfilter scanlines
    recon = bytearray(h * stride)
    prev = bytes(stride)
    for y in range(h):
        ft = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1: (y + 1) * (stride + 1)])
        if ft == 0:
            pass
        elif ft == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ft == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ft == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ft == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        else:
            raise GvecError("syntax", f"invalid PNG filter type {ft}")
        recon[y * stride:(y + 1) * stride] = row
        prev = bytes(row)

    out = bytearray(w * h * 4)
    if color_type == 6 and bit_depth == 8:
        out[:] = recon[:w * h * 4]
    elif color_type == 2 and bit_depth == 8:
        tk = struct.unpack(">HHH", trns[:6]) if trns and len(trns) >= 6 else None
        for y in range(h):
            ro = y * stride
            do = y * w * 4
            for x in range(w):
                r, g, b = recon[ro + x * 3], recon[ro + x * 3 + 1], recon[ro + x * 3 + 2]
                a = 0 if (tk and (r, g, b) == tk) else 255
                out[do + x * 4:do + x * 4 + 4] = bytes((r, g, b, a))
    elif color_type == 4 and bit_depth == 8:
        for y in range(h):
            ro = y * stride
            do = y * w * 4
            for x in range(w):
                g, a = recon[ro + x * 2], recon[ro + x * 2 + 1]
                out[do + x * 4:do + x * 4 + 4] = bytes((g, g, g, a))
    elif color_type == 3:
        if palette is None:
            raise GvecError("syntax", "indexed PNG missing PLTE")
        mask = (1 << bit_depth) - 1
        ppb = 8 // bit_depth
        for y in range(h):
            ro = y * stride
            do = y * w * 4
            for x in range(w):
                byte = recon[ro + (x // ppb)]
                shift = 8 - bit_depth * ((x % ppb) + 1)
                idx = (byte >> shift) & mask
                if idx >= len(palette):
                    raise GvecError("syntax", "PLTE index out of range")
                rgb = palette[idx]
                a = trns[idx] if (trns and idx < len(trns)) else 255
                out[do + x * 4:do + x * 4 + 4] = bytes((rgb[0], rgb[1], rgb[2], a))
    elif color_type == 0:
        tk = struct.unpack(">H", trns[:2])[0] if trns and len(trns) >= 2 else None
        if bit_depth == 8:
            for y in range(h):
                ro = y * stride
                do = y * w * 4
                for x in range(w):
                    g = recon[ro + x]
                    a = 0 if (tk is not None and g == tk) else 255
                    out[do + x * 4:do + x * 4 + 4] = bytes((g, g, g, a))
        elif bit_depth == 16:
            for y in range(h):
                ro = y * stride
                do = y * w * 4
                for x in range(w):
                    g16 = (recon[ro + x * 2] << 8) | recon[ro + x * 2 + 1]
                    g = g16 >> 8
                    a = 0 if (tk is not None and g16 == tk) else 255
                    out[do + x * 4:do + x * 4 + 4] = bytes((g, g, g, a))
        else:
            mask = (1 << bit_depth) - 1
            ppb = 8 // bit_depth
            mul = 255 // mask
            for y in range(h):
                ro = y * stride
                do = y * w * 4
                for x in range(w):
                    byte = recon[ro + (x // ppb)]
                    shift = 8 - bit_depth * ((x % ppb) + 1)
                    v = (byte >> shift) & mask
                    g = v * mul
                    a = 0 if (tk is not None and v == tk) else 255
                    out[do + x * 4:do + x * 4 + 4] = bytes((g, g, g, a))
    elif bit_depth == 16:
        # 16-bit RGB / GA / RGBA -> downconvert high byte
        for y in range(h):
            ro = y * stride
            do = y * w * 4
            for x in range(w):
                if color_type == 6:
                    r, g, b, a = recon[ro + x * 8], recon[ro + x * 8 + 2], recon[ro + x * 8 + 4], recon[ro + x * 8 + 6]
                elif color_type == 2:
                    r, g, b, a = recon[ro + x * 6], recon[ro + x * 6 + 2], recon[ro + x * 6 + 4], 255
                else:
                    g, a = recon[ro + x * 4], recon[ro + x * 4 + 2]
                    r = b = g
                out[do + x * 4:do + x * 4 + 4] = bytes((r, g, b, a))
    else:
        raise GvecError("unsupported", f"unsupported PNG mode ct={color_type} bd={bit_depth}")

    return w, h, bytes(out)


# =============================================================================
# Parsed Document Model (Logical Operations shared by Text & Binary)
# =============================================================================

class GvecDocument:
    def __init__(self, canvas_w: int, canvas_h: int):
        self.canvas_w = canvas_w  # Q32.16
        self.canvas_h = canvas_h  # Q32.16
        self.gradients = []       # list of dicts
        self.rasters = []         # list of dicts {mode: 'png'|'pack', data: bytes|int}
        self.defines = []         # list of cmd lists
        self.commands = []        # list of logical command tuples


# =============================================================================
# GVEC 2 UTF-8 Text Parser (§4–§9, §11)
# =============================================================================

def _split_tokens(line_str: str, line_no: int):
    """Tokenize one GVEC 2 logical line respecting spaces/tabs and // comments."""
    toks = []
    n = len(line_str)
    i = 0
    while i < n:
        ch = line_str[i]
        if ch == " " or ch == "\t":
            i += 1
            continue
        if ch == "/" and i + 1 < n and line_str[i + 1] == "/":
            break
        start = i
        while i < n and line_str[i] not in (" ", "\t"):
            i += 1
        tok = line_str[start:i]
        if not tok.isascii():
            raise GvecError("syntax", f"non-ASCII token outside comment: {tok!r}", line_no, start + 1)
        toks.append((tok, start + 1))
    return toks


def _parse_path_lines(lines, idx, start_line):
    """Parse path commands until 'end'. Returns (verbs, next_idx)."""
    verbs = []
    cur_x = 0
    cur_y = 0
    start_x = 0
    start_y = 0
    has_move = False
    after_close = False

    def req_move(lno, col):
        if not has_move:
            raise GvecError("syntax", "path must begin with move", lno, col)
        if after_close:
            raise GvecError("syntax", "new contour after close requires move", lno, col)

    def chk_coord(v, lno, col):
        if abs(v) > MAX_COORD_Q16:
            raise GvecError("range", "coordinate exceeds permitted range", lno, col)
        return v

    while idx < len(lines):
        lno, toks = lines[idx]
        idx += 1
        if not toks:
            continue
        cmd, col = toks[0]
        args = toks[1:]
        if cmd == "end":
            if args:
                raise GvecError("syntax", "unexpected arguments after end", lno, args[0][1])
            return verbs, idx

        if cmd in ("move", "M", "m"):
            if len(args) != 2:
                raise GvecError("syntax", f"{cmd} expects 2 args", lno, col)
            x = chk_coord(parse_q16(args[0][0], lno, args[0][1]), lno, args[0][1])
            y = chk_coord(parse_q16(args[1][0], lno, args[1][1]), lno, args[1][1])
            if cmd == "m":
                x = chk_coord(cur_x + x, lno, args[0][1])
                y = chk_coord(cur_y + y, lno, args[1][1])
            cur_x, cur_y = x, y
            start_x, start_y = x, y
            has_move = True
            after_close = False
            verbs.append((VERB_MOVE, x, y))
        elif cmd in ("close", "Z", "z"):
            if args:
                raise GvecError("syntax", f"{cmd} takes no args", lno, args[0][1])
            req_move(lno, col)
            cur_x, cur_y = start_x, start_y
            after_close = True
            verbs.append((VERB_CLOSE,))
        elif cmd in ("line", "L", "l"):
            req_move(lno, col)
            if cmd == "line" and len(args) != 2:
                raise GvecError("syntax", "line expects 2 args", lno, col)
            if len(args) == 0 or len(args) % 2 != 0:
                raise GvecError("syntax", f"{cmd} expects pairs of args", lno, col)
            for j in range(0, len(args), 2):
                x = chk_coord(parse_q16(args[j][0], lno, args[j][1]), lno, args[j][1])
                y = chk_coord(parse_q16(args[j + 1][0], lno, args[j + 1][1]), lno, args[j + 1][1])
                if cmd == "l":
                    x = chk_coord(cur_x + x, lno, args[j][1])
                    y = chk_coord(cur_y + y, lno, args[j + 1][1])
                cur_x, cur_y = x, y
                verbs.append((VERB_LINE, x, y))
        elif cmd in ("quad", "Q", "q"):
            req_move(lno, col)
            if cmd == "quad" and len(args) != 4:
                raise GvecError("syntax", "quad expects 4 args", lno, col)
            if len(args) == 0 or len(args) % 4 != 0:
                raise GvecError("syntax", f"{cmd} expects 4-tuples", lno, col)
            for j in range(0, len(args), 4):
                cx = chk_coord(parse_q16(args[j][0], lno, args[j][1]), lno, args[j][1])
                cy = chk_coord(parse_q16(args[j + 1][0], lno, args[j + 1][1]), lno, args[j + 1][1])
                x = chk_coord(parse_q16(args[j + 2][0], lno, args[j + 2][1]), lno, args[j + 2][1])
                y = chk_coord(parse_q16(args[j + 3][0], lno, args[j + 3][1]), lno, args[j + 3][1])
                if cmd == "q":
                    cx = chk_coord(cur_x + cx, lno, args[j][1])
                    cy = chk_coord(cur_y + cy, lno, args[j + 1][1])
                    x = chk_coord(cur_x + x, lno, args[j + 2][1])
                    y = chk_coord(cur_y + y, lno, args[j + 3][1])
                cur_x, cur_y = x, y
                verbs.append((VERB_QUAD, cx, cy, x, y))
        elif cmd in ("cubic", "C", "c"):
            req_move(lno, col)
            if cmd == "cubic" and len(args) != 6:
                raise GvecError("syntax", "cubic expects 6 args", lno, col)
            if len(args) == 0 or len(args) % 6 != 0:
                raise GvecError("syntax", f"{cmd} expects 6-tuples", lno, col)
            for j in range(0, len(args), 6):
                c1x = chk_coord(parse_q16(args[j][0], lno, args[j][1]), lno, args[j][1])
                c1y = chk_coord(parse_q16(args[j + 1][0], lno, args[j + 1][1]), lno, args[j + 1][1])
                c2x = chk_coord(parse_q16(args[j + 2][0], lno, args[j + 2][1]), lno, args[j + 2][1])
                c2y = chk_coord(parse_q16(args[j + 3][0], lno, args[j + 3][1]), lno, args[j + 3][1])
                x = chk_coord(parse_q16(args[j + 4][0], lno, args[j + 4][1]), lno, args[j + 4][1])
                y = chk_coord(parse_q16(args[j + 5][0], lno, args[j + 5][1]), lno, args[j + 5][1])
                if cmd == "c":
                    c1x = chk_coord(cur_x + c1x, lno, args[j][1])
                    c1y = chk_coord(cur_y + c1y, lno, args[j + 1][1])
                    c2x = chk_coord(cur_x + c2x, lno, args[j + 2][1])
                    c2y = chk_coord(cur_y + c2y, lno, args[j + 3][1])
                    x = chk_coord(cur_x + x, lno, args[j + 4][1])
                    y = chk_coord(cur_y + y, lno, args[j + 5][1])
                cur_x, cur_y = x, y
                verbs.append((VERB_CUBIC, c1x, c1y, c2x, c2y, x, y))
        elif cmd in ("arc", "A", "a"):
            req_move(lno, col)
            if cmd == "arc" and len(args) != 7:
                raise GvecError("syntax", "arc expects 7 args", lno, col)
            if len(args) == 0 or len(args) % 7 != 0:
                raise GvecError("syntax", f"{cmd} expects 7-tuples", lno, col)
            for j in range(0, len(args), 7):
                rx = parse_q16(args[j][0], lno, args[j][1])
                ry = parse_q16(args[j + 1][0], lno, args[j + 1][1])
                if rx < 0 or ry < 0:
                    raise GvecError("range", "arc radii must be non-negative", lno, args[j][1])
                rot = parse_q16(args[j + 2][0], lno, args[j + 2][1])
                if args[j + 3][0] not in ("0", "1") or args[j + 4][0] not in ("0", "1"):
                    raise GvecError("syntax", "arc flags must be literal 0 or 1", lno, args[j + 3][1])
                large = int(args[j + 3][0])
                sweep = int(args[j + 4][0])
                x = chk_coord(parse_q16(args[j + 5][0], lno, args[j + 5][1]), lno, args[j + 5][1])
                y = chk_coord(parse_q16(args[j + 6][0], lno, args[j + 6][1]), lno, args[j + 6][1])
                if cmd == "a":
                    x = chk_coord(cur_x + x, lno, args[j + 5][1])
                    y = chk_coord(cur_y + y, lno, args[j + 6][1])
                cur_x, cur_y = x, y
                verbs.append((VERB_ARC, rx, ry, rot, large, sweep, x, y))
        else:
            raise GvecError("syntax", f"unknown path command: {cmd!r}", lno, col)

    raise GvecError("syntax", "unterminated path block", start_line, 1)


def parse_gvec_text(source: bytes, allow_extended: bool = True) -> GvecDocument:
    """Parse UTF-8 GVEC 2 text into a validated GvecDocument."""
    if isinstance(source, str):
        source = source.encode("utf-8")
    if len(source) > MAX_SOURCE_BYTES:
        raise GvecError("resource", f"source exceeds {MAX_SOURCE_BYTES} bytes")
    if source.startswith(b"\xef\xbb\xbf"):
        raise GvecError("syntax", "UTF-8 BOM is not permitted", 1, 1)
    try:
        text = source.decode("utf-8")
    except UnicodeDecodeError as e:
        raise GvecError("syntax", f"invalid UTF-8: {e}")

    # Validate CRLF / LF (reject bare CR) and line lengths
    raw_lines = []
    pos = 0
    n = len(text)
    lno = 1
    while pos <= n:
        nl = text.find("\n", pos)
        cr = text.find("\r", pos)
        if cr != -1 and (nl == -1 or cr < nl):
            if cr + 1 == nl:
                seg = text[pos:cr]
                nxt = nl + 1
            else:
                raise GvecError("syntax", "bare CR is not permitted", lno, cr - pos + 1)
        elif nl != -1:
            seg = text[pos:nl]
            nxt = nl + 1
        else:
            seg = text[pos:]
            nxt = n + 1
        if len(seg.encode("utf-8")) > MAX_LINE_BYTES:
            raise GvecError("resource", f"line exceeds {MAX_LINE_BYTES} bytes", lno, 1)
        raw_lines.append((lno, _split_tokens(seg, lno)))
        if nxt > n:
            break
        pos = nxt
        lno += 1

    # Skip leading blanks; expect 'gvec 2' then 'canvas W H'
    idx = 0
    while idx < len(raw_lines) and not raw_lines[idx][1]:
        idx += 1
    if idx >= len(raw_lines):
        raise GvecError("syntax", "empty document", 1, 1)
    lno, toks = raw_lines[idx]
    if len(toks) != 2 or toks[0][0] != "gvec" or toks[1][0] != "2":
        raise GvecError("syntax", "expected 'gvec 2' header", lno, 1)
    idx += 1

    while idx < len(raw_lines) and not raw_lines[idx][1]:
        idx += 1
    if idx >= len(raw_lines):
        raise GvecError("syntax", "missing 'canvas W H'", lno, 1)
    lno, toks = raw_lines[idx]
    if len(toks) != 3 or toks[0][0] != "canvas":
        raise GvecError("syntax", "expected 'canvas W H'", lno, 1)
    cw = parse_q16(toks[1][0], lno, toks[1][1])
    ch = parse_q16(toks[2][0], lno, toks[2][1])
    if cw <= 0 or cw > MAX_CANVAS_Q16 or ch <= 0 or ch > MAX_CANVAS_Q16:
        raise GvecError("range", "canvas dimensions out of range", lno, toks[1][1])
    idx += 1

    doc = GvecDocument(cw, ch)
    names = {}  # name -> (kind, index)

    def register_name(name, kind, target_idx, lno, col):
        if not is_valid_ident(name):
            raise GvecError("syntax", f"invalid identifier: {name!r}", lno, col)
        if name in names:
            raise GvecError("syntax", f"duplicate definition name: {name!r}", lno, col)
        if len(names) >= MAX_DEFS:
            raise GvecError("resource", f"exceeded maximum {MAX_DEFS} definitions", lno, col)
        names[name] = (kind, target_idx)

    def parse_paint(tok, lno, col):
        if tok == "none":
            return (PAINT_NONE, None)
        if tok.startswith("#"):
            return (PAINT_COLOR, parse_color(tok, lno, col))
        if tok.startswith("@"):
            ref = tok[1:]
            if ref not in names or names[ref][0] != "grad":
                raise GvecError("syntax", f"unknown gradient reference: {tok!r}", lno, col)
            return (PAINT_GRADIENT, names[ref][1])
        raise GvecError("syntax", f"invalid paint: {tok!r}", lno, col)

    def chk_coord(v, lno, col):
        if abs(v) > MAX_COORD_Q16:
            raise GvecError("range", "coordinate out of range", lno, col)
        return v

    def parse_block(start_idx, stop_tokens, allow_top_defs, depth):
        if depth > MAX_DEPTH:
            raise GvecError("resource", f"nesting depth exceeds {MAX_DEPTH}", raw_lines[min(start_idx, len(raw_lines)-1)][0], 1)
        cmds = []
        push_depth = 0
        clip_depth = 0
        clip_at_push = []
        i = start_idx

        while i < len(raw_lines):
            lno, toks = raw_lines[i]
            i += 1
            if not toks:
                continue
            cmd, col = toks[0]
            args = toks[1:]

            if cmd in stop_tokens:
                if args:
                    raise GvecError("syntax", f"unexpected arguments after {cmd}", lno, args[0][1])
                if push_depth != 0:
                    raise GvecError("syntax", "unbalanced push/pop in block", lno, col)
                if clip_depth != 0:
                    raise GvecError("syntax", "unbalanced clip/unclip in block", lno, col)
                return cmds, cmd, i

            # Top-level declarations
            if cmd in ("linear", "radial", "conic"):
                if not allow_top_defs:
                    raise GvecError("syntax", f"{cmd} gradient must be declared at top level", lno, col)
                if cmd == "linear":
                    if len(args) != 5:
                        raise GvecError("syntax", "linear expects NAME X0 Y0 X1 Y1", lno, col)
                    gname = args[0][0]
                    p0 = chk_coord(parse_q16(args[1][0], lno, args[1][1]), lno, args[1][1])
                    p1 = chk_coord(parse_q16(args[2][0], lno, args[2][1]), lno, args[2][1])
                    p2 = chk_coord(parse_q16(args[3][0], lno, args[3][1]), lno, args[3][1])
                    p3 = chk_coord(parse_q16(args[4][0], lno, args[4][1]), lno, args[4][1])
                    if p0 == p2 and p1 == p3:
                        raise GvecError("range", "linear gradient vector must have nonzero length", lno, col)
                    gkind = GRAD_LINEAR
                elif cmd == "radial":
                    if len(args) != 4:
                        raise GvecError("syntax", "radial expects NAME CX CY R", lno, col)
                    gname = args[0][0]
                    p0 = chk_coord(parse_q16(args[1][0], lno, args[1][1]), lno, args[1][1])
                    p1 = chk_coord(parse_q16(args[2][0], lno, args[2][1]), lno, args[2][1])
                    p2 = parse_q16(args[3][0], lno, args[3][1])
                    p3 = 0
                    if p2 <= 0 or p2 > MAX_COORD_Q16:
                        raise GvecError("range", "radial radius must be positive", lno, args[3][1])
                    gkind = GRAD_RADIAL
                else:
                    if len(args) != 4:
                        raise GvecError("syntax", "conic expects NAME CX CY ANGLE", lno, col)
                    gname = args[0][0]
                    p0 = chk_coord(parse_q16(args[1][0], lno, args[1][1]), lno, args[1][1])
                    p1 = chk_coord(parse_q16(args[2][0], lno, args[2][1]), lno, args[2][1])
                    p2 = parse_q16(args[3][0], lno, args[3][1])
                    p3 = 0
                    gkind = GRAD_CONIC

                space = GRAD_SPACE_LINEAR
                stops = []
                first_line = True
                ended = False
                while i < len(raw_lines):
                    glno, gtoks = raw_lines[i]
                    i += 1
                    if not gtoks:
                        continue
                    gcmd, gcol = gtoks[0]
                    gargs = gtoks[1:]
                    if gcmd == "end":
                        if gargs:
                            raise GvecError("syntax", "unexpected args after end", glno, gargs[0][1])
                        ended = True
                        break
                    if gcmd == "space" and first_line:
                        if len(gargs) != 1 or gargs[0][0] != "srgb":
                            raise GvecError("syntax", "expected 'space srgb'", glno, gcol)
                        space = GRAD_SPACE_SRGB
                        first_line = False
                        continue
                    first_line = False
                    if gcmd != "stop" or len(gargs) != 2:
                        raise GvecError("syntax", "expected 'stop OFFSET COLOR'", glno, gcol)
                    off = parse_q16(gargs[0][0], glno, gargs[0][1])
                    if off < 0 or off > Q16_ONE:
                        raise GvecError("range", "stop offset must be in 0..1", glno, gargs[0][1])
                    if stops and off < stops[-1][0]:
                        raise GvecError("range", "gradient stops must be nondecreasing", glno, gargs[0][1])
                    rgba = parse_color(gargs[1][0], glno, gargs[1][1])
                    stops.append((off, rgba))
                    if len(stops) > MAX_STOPS:
                        raise GvecError("resource", f"exceeded {MAX_STOPS} gradient stops", glno, gcol)
                if not ended:
                    raise GvecError("syntax", "unterminated gradient block", lno, col)
                if len(stops) < 2 or stops[0][0] != 0 or stops[-1][0] != Q16_ONE:
                    raise GvecError("range", "gradient needs >=2 stops starting at 0 and ending at 1", lno, col)
                gidx = len(doc.gradients)
                register_name(gname, "grad", gidx, lno, args[0][1])
                doc.gradients.append({
                    "kind": gkind, "space": space,
                    "p0": p0, "p1": p1, "p2": p2, "p3": p3,
                    "stops": stops,
                })
                continue

            if cmd == "define":
                if not allow_top_defs:
                    raise GvecError("syntax", "define must be declared at top level", lno, col)
                if len(args) != 1:
                    raise GvecError("syntax", "define expects NAME", lno, col)
                dname = args[0][0]
                if not is_valid_ident(dname) or dname in names:
                    raise GvecError("syntax", f"invalid or duplicate define name: {dname!r}", lno, args[0][1])
                # Note: register AFTER parsing body so definitions cannot recurse! (§8)
                dcmds, stop_c, i = parse_block(i, ("end",), False, depth + 1)
                if stop_c != "end":
                    raise GvecError("syntax", "unterminated define block", lno, col)
                didx = len(doc.defines)
                register_name(dname, "define", didx, lno, args[0][1])
                doc.defines.append(dcmds)
                continue

            if cmd == "raster":
                if not allow_extended:
                    raise GvecError("unsupported", "raster requires extended static profile", lno, col)
                if not allow_top_defs:
                    raise GvecError("syntax", "raster must be declared at top level", lno, col)
                if len(args) != 2 or args[1][0] != "png":
                    raise GvecError("syntax", "expected 'raster NAME png'", lno, col)
                rname = args[0][0]
                b64_parts = []
                ended = False
                while i < len(raw_lines):
                    rlno, rtoks = raw_lines[i]
                    i += 1
                    if not rtoks:
                        continue
                    if len(rtoks) == 1 and rtoks[0][0] == "end":
                        ended = True
                        break
                    for rt, rcol in rtoks:
                        b64_parts.append(rt)
                if not ended:
                    raise GvecError("syntax", "unterminated raster block", lno, col)
                b64_str = "".join(b64_parts)
                if not b64_str or len(b64_str) % 4 != 0:
                    raise GvecError("syntax", "invalid base64 padding in raster block", lno, col)
                try:
                    png_bytes = base64.b64decode(b64_str, validate=True)
                except Exception as e:
                    raise GvecError("syntax", f"invalid base64 in raster: {e}", lno, col)
                # Validate PNG before accepting (§9)
                decode_png_rgba(png_bytes)
                ridx = len(doc.rasters)
                register_name(rname, "raster", ridx, lno, args[0][1])
                doc.rasters.append({"mode": "png", "data": png_bytes})
                continue

            # Drawing & state commands
            if cmd == "fill":
                if len(args) != 1:
                    raise GvecError("syntax", "fill expects PAINT", lno, col)
                pkind, pval = parse_paint(args[0][0], lno, args[0][1])
                cmds.append(("fill", pkind, pval))
            elif cmd == "stroke":
                if len(args) != 1:
                    raise GvecError("syntax", "stroke expects PAINT", lno, col)
                pkind, pval = parse_paint(args[0][0], lno, args[0][1])
                cmds.append(("stroke", pkind, pval))
            elif cmd == "width":
                if len(args) != 1:
                    raise GvecError("syntax", "width expects N", lno, col)
                w = parse_q16(args[0][0], lno, args[0][1])
                if w <= 0 or w > MAX_COORD_Q16:
                    raise GvecError("range", "width must be positive", lno, args[0][1])
                cmds.append(("width", w))
            elif cmd == "cap":
                if len(args) != 1 or args[0][0] not in ("butt", "round", "square"):
                    raise GvecError("syntax", "cap expects butt|round|square", lno, col)
                cmds.append(("cap", {"butt": CAP_BUTT, "round": CAP_ROUND, "square": CAP_SQUARE}[args[0][0]]))
            elif cmd == "join":
                if len(args) != 1 or args[0][0] not in ("miter", "round", "bevel"):
                    raise GvecError("syntax", "join expects miter|round|bevel", lno, col)
                cmds.append(("join", {"miter": JOIN_MITER, "round": JOIN_ROUND, "bevel": JOIN_BEVEL}[args[0][0]]))
            elif cmd == "miter":
                if len(args) != 1:
                    raise GvecError("syntax", "miter expects N", lno, col)
                m = parse_q16(args[0][0], lno, args[0][1])
                if m < Q16_ONE or m > MAX_COORD_Q16:
                    raise GvecError("range", "miter limit must be >= 1", lno, args[0][1])
                cmds.append(("miter", m))
            elif cmd == "dash":
                if len(args) == 1 and args[0][0] == "none":
                    cmds.append(("dash", 0, ()))
                else:
                    if len(args) < 3 or (len(args) - 1) % 2 != 0:
                        raise GvecError("syntax", "dash expects none or OFFSET with even number of lengths", lno, col)
                    if len(args) - 1 > MAX_DASH:
                        raise GvecError("resource", f"dash exceeds {MAX_DASH} entries", lno, col)
                    off = parse_q16(args[0][0], lno, args[0][1])
                    lens = []
                    for a_tok, a_col in args[1:]:
                        lv = parse_q16(a_tok, lno, a_col)
                        if lv <= 0 or lv > MAX_COORD_Q16:
                            raise GvecError("range", "dash length must be positive", lno, a_col)
                        lens.append(lv)
                    cmds.append(("dash", off, tuple(lens)))
            elif cmd == "winding":
                if len(args) != 1 or args[0][0] not in ("nonzero", "evenodd"):
                    raise GvecError("syntax", "winding expects nonzero|evenodd", lno, col)
                cmds.append(("winding", WIND_NONZERO if args[0][0] == "nonzero" else WIND_EVENODD))
            elif cmd == "opacity":
                if len(args) != 1:
                    raise GvecError("syntax", "opacity expects N", lno, col)
                op = parse_q16(args[0][0], lno, args[0][1])
                if op < 0 or op > Q16_ONE:
                    raise GvecError("range", "opacity must be in 0..1", lno, args[0][1])
                cmds.append(("opacity", op))
            elif cmd == "translate":
                if len(args) != 2:
                    raise GvecError("syntax", "translate expects X Y", lno, col)
                tx = chk_coord(parse_q16(args[0][0], lno, args[0][1]), lno, args[0][1])
                ty = chk_coord(parse_q16(args[1][0], lno, args[1][1]), lno, args[1][1])
                cmds.append(("translate", tx, ty))
            elif cmd == "rotate":
                if len(args) != 1:
                    raise GvecError("syntax", "rotate expects DEGREES", lno, col)
                deg = parse_q16(args[0][0], lno, args[0][1])
                cmds.append(("rotate", deg))
            elif cmd == "scale":
                if len(args) != 2:
                    raise GvecError("syntax", "scale expects X Y", lno, col)
                sx = parse_q16(args[0][0], lno, args[0][1])
                sy = parse_q16(args[1][0], lno, args[1][1])
                if sx == 0 or sy == 0 or abs(sx) > MAX_CTM_Q16 or abs(sy) > MAX_CTM_Q16:
                    raise GvecError("range", "scale factors must be nonzero and within CTM limits", lno, col)
                cmds.append(("scale", sx, sy))
            elif cmd == "matrix":
                if len(args) != 6:
                    raise GvecError("syntax", "matrix expects A B C D E F", lno, col)
                vals = [parse_q16(a[0], lno, a[1]) for a in args]
                for v in vals[:4]:
                    if abs(v) > MAX_CTM_Q16:
                        raise GvecError("range", "matrix linear coefficient exceeds limit", lno, col)
                for v in vals[4:]:
                    chk_coord(v, lno, col)
                det = vals[0] * vals[3] - vals[1] * vals[2]
                if det == 0:
                    raise GvecError("range", "singular matrix rejected", lno, col)
                cmds.append(("matrix", *vals))
            elif cmd == "push":
                if args:
                    raise GvecError("syntax", "push takes no args", lno, col)
                if depth + push_depth + 1 > MAX_DEPTH:
                    raise GvecError("resource", "push exceeds max state depth", lno, col)
                clip_at_push.append(clip_depth)
                push_depth += 1
                cmds.append(("push",))
            elif cmd == "pop":
                if args:
                    raise GvecError("syntax", "pop takes no args", lno, col)
                if push_depth == 0:
                    raise GvecError("syntax", "pop without matching push", lno, col)
                push_depth -= 1
                if clip_depth != clip_at_push[-1]:
                    raise GvecError("syntax", "unbalanced clip/unclip inside push/pop", lno, col)
                clip_at_push.pop()
                cmds.append(("pop",))
            elif cmd == "rect":
                if len(args) != 4:
                    raise GvecError("syntax", "rect expects X Y W H", lno, col)
                x, y, w, h = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if w <= 0 or h <= 0 or w > MAX_COORD_Q16 or h > MAX_COORD_Q16:
                    raise GvecError("range", "rect dimensions must be positive", lno, col)
                cmds.append(("rect", x, y, w, h))
            elif cmd == "roundrect":
                if len(args) != 5:
                    raise GvecError("syntax", "roundrect expects X Y W H R", lno, col)
                x, y, w, h, r = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if w <= 0 or h <= 0 or r < 0 or r * 2 > min(w, h):
                    raise GvecError("range", "roundrect dimensions/radius out of range", lno, col)
                cmds.append(("roundrect", x, y, w, h, r))
            elif cmd == "squircle":
                if not allow_extended:
                    raise GvecError("unsupported", "squircle requires extended profile", lno, col)
                if len(args) != 5:
                    raise GvecError("syntax", "squircle expects X Y W H R", lno, col)
                x, y, w, h, r = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if w <= 0 or h <= 0 or r < 0 or r * 2 > min(w, h):
                    raise GvecError("range", "squircle dimensions/radius out of range", lno, col)
                cmds.append(("squircle", x, y, w, h, r))
            elif cmd == "circle":
                if len(args) != 3:
                    raise GvecError("syntax", "circle expects X Y R", lno, col)
                x, y, r = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if r <= 0 or r > MAX_COORD_Q16:
                    raise GvecError("range", "circle radius must be positive", lno, col)
                cmds.append(("circle", x, y, r))
            elif cmd == "ellipse":
                if len(args) != 4:
                    raise GvecError("syntax", "ellipse expects X Y RX RY", lno, col)
                x, y, rx, ry = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if rx <= 0 or ry <= 0 or rx > MAX_COORD_Q16 or ry > MAX_COORD_Q16:
                    raise GvecError("range", "ellipse radii must be positive", lno, col)
                cmds.append(("ellipse", x, y, rx, ry))
            elif cmd == "polygon":
                if len(args) < 6 or len(args) % 2 != 0:
                    raise GvecError("syntax", "polygon expects at least 3 X Y vertex pairs", lno, col)
                pts = []
                for j in range(0, len(args), 2):
                    px = chk_coord(parse_q16(args[j][0], lno, args[j][1]), lno, args[j][1])
                    py = chk_coord(parse_q16(args[j + 1][0], lno, args[j + 1][1]), lno, args[j + 1][1])
                    pts.append((px, py))
                cmds.append(("polygon", tuple(pts)))
            elif cmd == "path":
                if args:
                    raise GvecError("syntax", "path takes no args", lno, col)
                verbs, i = _parse_path_lines(raw_lines, i, lno)
                cmds.append(("path", tuple(verbs)))
            elif cmd == "clip":
                if len(args) != 1 or args[0][0] not in ("nonzero", "evenodd"):
                    raise GvecError("syntax", "clip expects nonzero|evenodd", lno, col)
                rule = WIND_NONZERO if args[0][0] == "nonzero" else WIND_EVENODD
                verbs, i = _parse_path_lines(raw_lines, i, lno)
                if depth + push_depth + clip_depth + 1 > MAX_DEPTH:
                    raise GvecError("resource", "clip exceeds max depth", lno, col)
                clip_depth += 1
                cmds.append(("clip", rule, tuple(verbs)))
            elif cmd == "unclip":
                if args:
                    raise GvecError("syntax", "unclip takes no args", lno, col)
                min_clip = clip_at_push[-1] if clip_at_push else 0
                if clip_depth <= min_clip:
                    raise GvecError("syntax", "unclip without matching clip in current push scope", lno, col)
                clip_depth -= 1
                cmds.append(("unclip",))
            elif cmd == "layer":
                if len(args) != 5:
                    raise GvecError("syntax", "layer expects X Y W H ALPHA", lno, col)
                x, y, w, h, alpha = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if w <= 0 or h <= 0 or alpha < 0 or alpha > Q16_ONE:
                    raise GvecError("range", "layer bounds/alpha out of range", lno, col)
                lcmds, stop_c, i = parse_block(i, ("end",), False, depth + push_depth + 1)
                if stop_c != "end":
                    raise GvecError("syntax", "unterminated layer block", lno, col)
                cmds.append(("layer", x, y, w, h, alpha, lcmds))
            elif cmd == "draw":
                if len(args) != 1 or not args[0][0].startswith("@"):
                    raise GvecError("syntax", "draw expects @NAME", lno, col)
                ref = args[0][0][1:]
                if ref not in names or names[ref][0] != "define":
                    raise GvecError("syntax", f"unknown define reference: {args[0][0]!r}", lno, col)
                cmds.append(("draw", names[ref][1]))
            elif cmd == "shadow":
                if not allow_extended:
                    raise GvecError("unsupported", "shadow requires extended profile", lno, col)
                if len(args) == 1 and args[0][0] == "none":
                    cmds.append(("shadow", False, 0, 0, 0, (0, 0, 0, 0)))
                elif len(args) == 4:
                    dx = chk_coord(parse_q16(args[0][0], lno, args[0][1]), lno, args[0][1])
                    dy = chk_coord(parse_q16(args[1][0], lno, args[1][1]), lno, args[1][1])
                    r = parse_q16(args[2][0], lno, args[2][1])
                    if r < 0 or r > MAX_COORD_Q16:
                        raise GvecError("range", "shadow radius must be non-negative", lno, args[2][1])
                    rgba = parse_color(args[3][0], lno, args[3][1])
                    cmds.append(("shadow", True, dx, dy, r, rgba))
                else:
                    raise GvecError("syntax", "shadow expects none or DX DY R COLOR", lno, col)
            elif cmd == "blur":
                if not allow_extended:
                    raise GvecError("unsupported", "blur requires extended profile", lno, col)
                if len(args) != 1:
                    raise GvecError("syntax", "blur expects R", lno, col)
                r = parse_q16(args[0][0], lno, args[0][1])
                if r < 0 or r > MAX_COORD_Q16:
                    raise GvecError("range", "blur radius must be non-negative", lno, args[0][1])
                cmds.append(("blur", r))
            elif cmd == "blend":
                if not allow_extended:
                    raise GvecError("unsupported", "blend requires extended profile", lno, col)
                if len(args) != 1 or args[0][0] not in ("source-over", "multiply", "screen"):
                    raise GvecError("syntax", "blend expects source-over|multiply|screen", lno, col)
                cmds.append(("blend", {"source-over": BLEND_SRC_OVER, "multiply": BLEND_MULTIPLY, "screen": BLEND_SCREEN}[args[0][0]]))
            elif cmd == "mask":
                if not allow_extended:
                    raise GvecError("unsupported", "mask requires extended profile", lno, col)
                if len(args) != 4:
                    raise GvecError("syntax", "mask expects X Y W H", lno, col)
                x, y, w, h = [parse_q16(a[0], lno, a[1]) for a in args]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if w <= 0 or h <= 0:
                    raise GvecError("range", "mask dimensions must be positive", lno, col)
                mcmds, stop_c, i = parse_block(i, ("content",), False, depth + push_depth + 1)
                if stop_c != "content":
                    raise GvecError("syntax", "mask block missing 'content' separator", lno, col)
                ccmds, stop_c2, i = parse_block(i, ("end",), False, depth + push_depth + 1)
                if stop_c2 != "end":
                    raise GvecError("syntax", "unterminated mask block", lno, col)
                cmds.append(("mask", x, y, w, h, mcmds, ccmds))
            elif cmd == "image":
                if not allow_extended:
                    raise GvecError("unsupported", "image requires extended profile", lno, col)
                if len(args) != 5 or not args[0][0].startswith("@"):
                    raise GvecError("syntax", "image expects @NAME X Y W H", lno, col)
                ref = args[0][0][1:]
                if ref not in names or names[ref][0] != "raster":
                    raise GvecError("syntax", f"unknown raster reference: {args[0][0]!r}", lno, col)
                x, y, w, h = [parse_q16(a[0], lno, a[1]) for a in args[1:]]
                chk_coord(x, lno, col); chk_coord(y, lno, col)
                if w <= 0 or h <= 0:
                    raise GvecError("range", "image dimensions must be positive", lno, col)
                cmds.append(("image", names[ref][1], x, y, w, h))
            else:
                raise GvecError("syntax", f"unknown command: {cmd!r}", lno, col)

        if stop_tokens:
            return cmds, None, i
        if push_depth != 0:
            raise GvecError("syntax", "unbalanced push/pop at EOF")
        if clip_depth != 0:
            raise GvecError("syntax", "unbalanced clip/unclip at EOF")
        return cmds, None, i

    doc.commands, _, _ = parse_block(idx, (), True, 0)
    return doc


# =============================================================================
# GV2B Binary Encoder / Decoder (1:1 Lossless Wire Representation)
# =============================================================================

def _pack_rgba(rgba) -> int:
    return (rgba[0] & 0xFF) | ((rgba[1] & 0xFF) << 8) | ((rgba[2] & 0xFF) << 16) | ((rgba[3] & 0xFF) << 24)


def _unpack_rgba(v: int):
    return (v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF)


def _encode_verbs(verbs) -> bytes:
    out = bytearray(struct.pack("<I", len(verbs)))
    for v in verbs:
        vt = v[0]
        out.append(vt)
        if vt == VERB_MOVE or vt == VERB_LINE:
            out.extend(struct.pack("<qq", v[1], v[2]))
        elif vt == VERB_QUAD:
            out.extend(struct.pack("<qqqq", v[1], v[2], v[3], v[4]))
        elif vt == VERB_CUBIC:
            out.extend(struct.pack("<qqqqqq", v[1], v[2], v[3], v[4], v[5], v[6]))
        elif vt == VERB_ARC:
            out.extend(struct.pack("<qqqBBqq", v[1], v[2], v[3], v[4], v[5], v[6], v[7]))
        elif vt == VERB_CLOSE:
            pass
    return bytes(out)


def _decode_verbs(buf: bytes, pos: int):
    if pos + 4 > len(buf):
        raise GvecError("syntax", "truncated path verb count")
    nv = struct.unpack_from("<I", buf, pos)[0]
    pos += 4
    verbs = []
    for _ in range(nv):
        if pos >= len(buf):
            raise GvecError("syntax", "truncated path verb")
        vt = buf[pos]
        pos += 1
        if vt in (VERB_MOVE, VERB_LINE):
            if pos + 16 > len(buf):
                raise GvecError("syntax", "truncated move/line")
            x, y = struct.unpack_from("<qq", buf, pos)
            pos += 16
            verbs.append((vt, x, y))
        elif vt == VERB_QUAD:
            if pos + 32 > len(buf):
                raise GvecError("syntax", "truncated quad")
            verbs.append((vt, *struct.unpack_from("<qqqq", buf, pos)))
            pos += 32
        elif vt == VERB_CUBIC:
            if pos + 48 > len(buf):
                raise GvecError("syntax", "truncated cubic")
            verbs.append((vt, *struct.unpack_from("<qqqqqq", buf, pos)))
            pos += 48
        elif vt == VERB_ARC:
            if pos + 42 > len(buf):
                raise GvecError("syntax", "truncated arc")
            verbs.append((vt, *struct.unpack_from("<qqqBBqq", buf, pos)))
            pos += 42
        elif vt == VERB_CLOSE:
            verbs.append((VERB_CLOSE,))
        else:
            raise GvecError("syntax", f"invalid binary path verb {vt}")
    return tuple(verbs), pos


def _encode_cmds(cmds) -> bytes:
    out = bytearray()
    for c in cmds:
        op = c[0]
        if op == "fill":
            if c[1] == PAINT_NONE:
                out.append(OP_FILL_NONE)
            elif c[1] == PAINT_COLOR:
                out.extend(struct.pack("<BI", OP_FILL_COLOR, _pack_rgba(c[2])))
            else:
                out.extend(struct.pack("<BH", OP_FILL_GRAD, c[2]))
        elif op == "stroke":
            if c[1] == PAINT_NONE:
                out.append(OP_STROKE_NONE)
            elif c[1] == PAINT_COLOR:
                out.extend(struct.pack("<BI", OP_STROKE_COLOR, _pack_rgba(c[2])))
            else:
                out.extend(struct.pack("<BH", OP_STROKE_GRAD, c[2]))
        elif op == "width":
            out.extend(struct.pack("<Bq", OP_WIDTH, c[1]))
        elif op == "cap":
            out.extend(struct.pack("<BB", OP_CAP, c[1]))
        elif op == "join":
            out.extend(struct.pack("<BB", OP_JOIN, c[1]))
        elif op == "miter":
            out.extend(struct.pack("<Bq", OP_MITER, c[1]))
        elif op == "dash":
            out.extend(struct.pack("<BB", OP_DASH, len(c[2])))
            if c[2]:
                out.extend(struct.pack("<q", c[1]))
                for lv in c[2]:
                    out.extend(struct.pack("<q", lv))
        elif op == "winding":
            out.extend(struct.pack("<BB", OP_WINDING, c[1]))
        elif op == "opacity":
            out.extend(struct.pack("<Bq", OP_OPACITY, c[1]))
        elif op == "translate":
            out.extend(struct.pack("<Bqq", OP_TRANSLATE, c[1], c[2]))
        elif op == "rotate":
            out.extend(struct.pack("<Bq", OP_ROTATE, c[1]))
        elif op == "scale":
            out.extend(struct.pack("<Bqq", OP_SCALE, c[1], c[2]))
        elif op == "matrix":
            out.extend(struct.pack("<Bqqqqqq", OP_MATRIX, *c[1:7]))
        elif op == "push":
            out.append(OP_PUSH)
        elif op == "pop":
            out.append(OP_POP)
        elif op == "rect":
            out.extend(struct.pack("<Bqqqq", OP_RECT, *c[1:5]))
        elif op == "roundrect":
            out.extend(struct.pack("<Bqqqqq", OP_ROUNDRECT, *c[1:6]))
        elif op == "squircle":
            out.extend(struct.pack("<Bqqqqq", OP_SQUIRCLE, *c[1:6]))
        elif op == "circle":
            out.extend(struct.pack("<Bqqq", OP_CIRCLE, *c[1:4]))
        elif op == "ellipse":
            out.extend(struct.pack("<Bqqqq", OP_ELLIPSE, *c[1:5]))
        elif op == "polygon":
            out.extend(struct.pack("<BI", OP_POLYGON, len(c[1])))
            for px, py in c[1]:
                out.extend(struct.pack("<qq", px, py))
        elif op == "path":
            out.append(OP_PATH)
            out.extend(_encode_verbs(c[1]))
        elif op == "clip":
            out.extend(struct.pack("<BB", OP_CLIP, c[1]))
            out.extend(_encode_verbs(c[2]))
        elif op == "unclip":
            out.append(OP_UNCLIP)
        elif op == "layer":
            out.extend(struct.pack("<Bqqqqq", OP_LAYER_BEGIN, c[1], c[2], c[3], c[4], c[5]))
            out.extend(_encode_cmds(c[6]))
            out.append(OP_LAYER_END)
        elif op == "draw":
            out.extend(struct.pack("<BH", OP_DRAW_DEF, c[1]))
        elif op == "shadow":
            if not c[1]:
                out.extend(struct.pack("<BB", OP_SHADOW, 0))
            else:
                out.extend(struct.pack("<BBqqqI", OP_SHADOW, 1, c[2], c[3], c[4], _pack_rgba(c[5])))
        elif op == "blur":
            out.extend(struct.pack("<Bq", OP_BLUR, c[1]))
        elif op == "blend":
            out.extend(struct.pack("<BB", OP_BLEND, c[1]))
        elif op == "mask":
            out.extend(struct.pack("<Bqqqq", OP_MASK_BEGIN, c[1], c[2], c[3], c[4]))
            out.extend(_encode_cmds(c[5]))
            out.append(OP_MASK_CONTENT)
            out.extend(_encode_cmds(c[6]))
            out.append(OP_MASK_END)
        elif op == "image":
            out.extend(struct.pack("<BHqqqq", OP_IMAGE, c[1], c[2], c[3], c[4], c[5]))
        else:
            raise GvecError("syntax", f"cannot encode unknown op {op!r}")
    return bytes(out)


def encode_gv2b(doc: GvecDocument) -> bytes:
    """Encode a GvecDocument to GV2B lossless binary format."""
    out = bytearray(struct.pack("<4sHHqq", GV2B_MAGIC, GV2B_VERSION, 0, doc.canvas_w, doc.canvas_h))
    for g in doc.gradients:
        out.extend(struct.pack("<BBBqqqqH", OP_DEF_GRAD, g["kind"], g["space"],
                               g["p0"], g["p1"], g["p2"], g["p3"], len(g["stops"])))
        for off, rgba in g["stops"]:
            out.extend(struct.pack("<qI", off, _pack_rgba(rgba)))
    for r in doc.rasters:
        if r["mode"] == "png":
            out.extend(struct.pack("<BBI", OP_DEF_RASTER, 0, len(r["data"])))
            out.extend(r["data"])
        else:
            out.extend(struct.pack("<BBI", OP_DEF_RASTER, 1, r["data"]))
    for dcmds in doc.defines:
        body = _encode_cmds(dcmds)
        out.extend(struct.pack("<BI", OP_DEF_BEGIN, len(body)))
        out.extend(body)
    out.extend(_encode_cmds(doc.commands))
    out.append(OP_END_STREAM)
    return bytes(out)


def decode_gv2b(data: bytes) -> GvecDocument:
    """Decode GV2B binary bytes back into a GvecDocument."""
    if len(data) < 24 or data[:4] != GV2B_MAGIC:
        raise GvecError("syntax", "invalid GV2B magic")
    ver, flags, cw, ch = struct.unpack_from("<HHqq", data, 4)
    if ver != GV2B_VERSION:
        raise GvecError("unsupported", f"unsupported GV2B version {ver}")
    if cw <= 0 or cw > MAX_CANVAS_Q16 or ch <= 0 or ch > MAX_CANVAS_Q16:
        raise GvecError("range", "GV2B canvas out of range")
    doc = GvecDocument(cw, ch)

    def decode_stream(pos, end_pos, stop_ops):
        cmds = []
        while pos < end_pos:
            op = data[pos]
            pos += 1
            if op in stop_ops:
                return cmds, op, pos
            if op == OP_DEF_GRAD:
                kind, space, p0, p1, p2, p3, ns = struct.unpack_from("<BBqqqqH", data, pos)
                pos += 36
                stops = []
                for _ in range(ns):
                    off, rgba_u = struct.unpack_from("<qI", data, pos)
                    pos += 12
                    stops.append((off, _unpack_rgba(rgba_u)))
                doc.gradients.append({"kind": kind, "space": space, "p0": p0, "p1": p1, "p2": p2, "p3": p3, "stops": stops})
            elif op == OP_DEF_RASTER:
                mode, v = struct.unpack_from("<BI", data, pos)
                pos += 5
                if mode == 0:
                    png_b = data[pos:pos + v]
                    pos += v
                    doc.rasters.append({"mode": "png", "data": png_b})
                elif mode == 1:
                    doc.rasters.append({"mode": "pack", "data": v})
                else:
                    raise GvecError("syntax", f"invalid raster mode {mode}")
            elif op == OP_DEF_BEGIN:
                blen = struct.unpack_from("<I", data, pos)[0]
                pos += 4
                dcmds, _, npos = decode_stream(pos, pos + blen, ())
                pos = pos + blen
                doc.defines.append(dcmds)
            elif op == OP_FILL_NONE:
                cmds.append(("fill", PAINT_NONE, None))
            elif op == OP_FILL_COLOR:
                rgba_u = struct.unpack_from("<I", data, pos)[0]; pos += 4
                cmds.append(("fill", PAINT_COLOR, _unpack_rgba(rgba_u)))
            elif op == OP_FILL_GRAD:
                gidx = struct.unpack_from("<H", data, pos)[0]; pos += 2
                cmds.append(("fill", PAINT_GRADIENT, gidx))
            elif op == OP_STROKE_NONE:
                cmds.append(("stroke", PAINT_NONE, None))
            elif op == OP_STROKE_COLOR:
                rgba_u = struct.unpack_from("<I", data, pos)[0]; pos += 4
                cmds.append(("stroke", PAINT_COLOR, _unpack_rgba(rgba_u)))
            elif op == OP_STROKE_GRAD:
                gidx = struct.unpack_from("<H", data, pos)[0]; pos += 2
                cmds.append(("stroke", PAINT_GRADIENT, gidx))
            elif op == OP_WIDTH:
                cmds.append(("width", struct.unpack_from("<q", data, pos)[0])); pos += 8
            elif op == OP_CAP:
                cmds.append(("cap", data[pos])); pos += 1
            elif op == OP_JOIN:
                cmds.append(("join", data[pos])); pos += 1
            elif op == OP_MITER:
                cmds.append(("miter", struct.unpack_from("<q", data, pos)[0])); pos += 8
            elif op == OP_DASH:
                cnt = data[pos]; pos += 1
                if cnt == 0:
                    cmds.append(("dash", 0, ()))
                else:
                    off = struct.unpack_from("<q", data, pos)[0]; pos += 8
                    lens = struct.unpack_from(f"<{cnt}q", data, pos); pos += cnt * 8
                    cmds.append(("dash", off, tuple(lens)))
            elif op == OP_WINDING:
                cmds.append(("winding", data[pos])); pos += 1
            elif op == OP_OPACITY:
                cmds.append(("opacity", struct.unpack_from("<q", data, pos)[0])); pos += 8
            elif op == OP_TRANSLATE:
                cmds.append(("translate", *struct.unpack_from("<qq", data, pos))); pos += 16
            elif op == OP_ROTATE:
                cmds.append(("rotate", struct.unpack_from("<q", data, pos)[0])); pos += 8
            elif op == OP_SCALE:
                cmds.append(("scale", *struct.unpack_from("<qq", data, pos))); pos += 16
            elif op == OP_MATRIX:
                cmds.append(("matrix", *struct.unpack_from("<qqqqqq", data, pos))); pos += 48
            elif op == OP_PUSH:
                cmds.append(("push",))
            elif op == OP_POP:
                cmds.append(("pop",))
            elif op == OP_RECT:
                cmds.append(("rect", *struct.unpack_from("<qqqq", data, pos))); pos += 32
            elif op == OP_ROUNDRECT:
                cmds.append(("roundrect", *struct.unpack_from("<qqqqq", data, pos))); pos += 40
            elif op == OP_SQUIRCLE:
                cmds.append(("squircle", *struct.unpack_from("<qqqqq", data, pos))); pos += 40
            elif op == OP_CIRCLE:
                cmds.append(("circle", *struct.unpack_from("<qqq", data, pos))); pos += 24
            elif op == OP_ELLIPSE:
                cmds.append(("ellipse", *struct.unpack_from("<qqqq", data, pos))); pos += 32
            elif op == OP_POLYGON:
                npts = struct.unpack_from("<I", data, pos)[0]; pos += 4
                pts = []
                for _ in range(npts):
                    pts.append(struct.unpack_from("<qq", data, pos)); pos += 16
                cmds.append(("polygon", tuple(pts)))
            elif op == OP_PATH:
                verbs, pos = _decode_verbs(data, pos)
                cmds.append(("path", verbs))
            elif op == OP_CLIP:
                rule = data[pos]; pos += 1
                verbs, pos = _decode_verbs(data, pos)
                cmds.append(("clip", rule, verbs))
            elif op == OP_UNCLIP:
                cmds.append(("unclip",))
            elif op == OP_LAYER_BEGIN:
                x, y, w, h, alpha = struct.unpack_from("<qqqqq", data, pos); pos += 40
                lcmds, sop, pos = decode_stream(pos, end_pos, (OP_LAYER_END,))
                if sop != OP_LAYER_END:
                    raise GvecError("syntax", "unterminated binary layer")
                cmds.append(("layer", x, y, w, h, alpha, lcmds))
            elif op == OP_DRAW_DEF:
                cmds.append(("draw", struct.unpack_from("<H", data, pos)[0])); pos += 2
            elif op == OP_SHADOW:
                en = data[pos]; pos += 1
                if en == 0:
                    cmds.append(("shadow", False, 0, 0, 0, (0, 0, 0, 0)))
                else:
                    dx, dy, r, rgba_u = struct.unpack_from("<qqqI", data, pos); pos += 28
                    cmds.append(("shadow", True, dx, dy, r, _unpack_rgba(rgba_u)))
            elif op == OP_BLUR:
                cmds.append(("blur", struct.unpack_from("<q", data, pos)[0])); pos += 8
            elif op == OP_BLEND:
                cmds.append(("blend", data[pos])); pos += 1
            elif op == OP_MASK_BEGIN:
                x, y, w, h = struct.unpack_from("<qqqq", data, pos); pos += 32
                mcmds, sop, pos = decode_stream(pos, end_pos, (OP_MASK_CONTENT,))
                if sop != OP_MASK_CONTENT:
                    raise GvecError("syntax", "binary mask missing content")
                ccmds, sop2, pos = decode_stream(pos, end_pos, (OP_MASK_END,))
                if sop2 != OP_MASK_END:
                    raise GvecError("syntax", "unterminated binary mask")
                cmds.append(("mask", x, y, w, h, mcmds, ccmds))
            elif op == OP_IMAGE:
                ridx, x, y, w, h = struct.unpack_from("<Hqqqq", data, pos); pos += 34
                cmds.append(("image", ridx, x, y, w, h))
            else:
                raise GvecError("syntax", f"unknown GV2B opcode 0x{op:02x}")
        return cmds, None, pos

    doc.commands, _, _ = decode_stream(24, len(data), (OP_END_STREAM,))
    return doc


# =============================================================================
# Geometry, Flattening, Stroke Expansion & Exact Analytic Area Rasterizer
# =============================================================================

def _mat_mul_f(m1, m2):
    # Column-vector [a, b, c, d, e, f]: x' = a*x + c*y + e, y' = b*x + d*y + f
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


def _mat_apply_f(m, x, y):
    return (m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5])


def _mat_inv_f(m):
    a, b, c, d, e, f = m
    det = a * d - b * c
    if abs(det) < 1e-18:
        raise GvecError("range", "singular CTM")
    id_ = 1.0 / det
    return [
        d * id_,
        -b * id_,
        -c * id_,
        a * id_,
        (c * f - d * e) * id_,
        (b * e - a * f) * id_,
    ]


def _mat_max_singular(m) -> float:
    """Exact largest singular value of 2x2 [[a, c], [b, d]] (§9 blur radius)."""
    a, b, c, d = m[0], m[1], m[2], m[3]
    s1 = a * a + b * b + c * c + d * d
    det = a * d - b * c
    disc = max(0.0, s1 * s1 - 4.0 * det * det)
    return math.sqrt(0.5 * (s1 + math.sqrt(disc)))


def _flatten_quad(p0, p1, p2, tol_sq, out, depth=0):
    if depth >= 12:
        out.append(p2)
        return
    # Distance from midpoint of chord to curve midpoint = 0.25 * (p0 - 2*p1 + p2)
    dx = p0[0] - 2.0 * p1[0] + p2[0]
    dy = p0[1] - 2.0 * p1[1] + p2[1]
    if dx * dx + dy * dy <= 16.0 * tol_sq:
        out.append(p2)
        return
    q0 = ((p0[0] + p1[0]) * 0.5, (p0[1] + p1[1]) * 0.5)
    q1 = ((p1[0] + p2[0]) * 0.5, (p1[1] + p2[1]) * 0.5)
    m = ((q0[0] + q1[0]) * 0.5, (q0[1] + q1[1]) * 0.5)
    _flatten_quad(p0, q0, m, tol_sq, out, depth + 1)
    _flatten_quad(m, q1, p2, tol_sq, out, depth + 1)


def _flatten_cubic(p0, p1, p2, p3, tol_sq, out, depth=0):
    if depth >= 12:
        out.append(p3)
        return
    # Maximum deviation bound: max(|3*p1 - 2*p0 - p3|, |3*p2 - p0 - 2*p3|) / 4
    d1x = 3.0 * p1[0] - 2.0 * p0[0] - p3[0]
    d1y = 3.0 * p1[1] - 2.0 * p0[1] - p3[1]
    d2x = 3.0 * p2[0] - p0[0] - 2.0 * p3[0]
    d2y = 3.0 * p2[1] - p0[1] - 2.0 * p3[1]
    if max(d1x * d1x + d1y * d1y, d2x * d2x + d2y * d2y) <= 16.0 * tol_sq:
        out.append(p3)
        return
    m01 = ((p0[0] + p1[0]) * 0.5, (p0[1] + p1[1]) * 0.5)
    m12 = ((p1[0] + p2[0]) * 0.5, (p1[1] + p2[1]) * 0.5)
    m23 = ((p2[0] + p3[0]) * 0.5, (p2[1] + p3[1]) * 0.5)
    m012 = ((m01[0] + m12[0]) * 0.5, (m01[1] + m12[1]) * 0.5)
    m123 = ((m12[0] + m23[0]) * 0.5, (m12[1] + m23[1]) * 0.5)
    mid = ((m012[0] + m123[0]) * 0.5, (m012[1] + m123[1]) * 0.5)
    _flatten_cubic(p0, m01, m012, mid, tol_sq, out, depth + 1)
    _flatten_cubic(mid, m123, m23, p3, tol_sq, out, depth + 1)


def _arc_to_points(x1, y1, rx, ry, rot_deg, large_arc, sweep, x2, y2, tol):
    if abs(x1 - x2) < 1e-12 and abs(y1 - y2) < 1e-12:
        return []
    if rx <= 1e-12 or ry <= 1e-12:
        return [(x2, y2)]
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
    if large_arc == sweep:
        coef = -coef
    cxp = coef * (rx * y1p / ry)
    cyp = coef * (-ry * x1p / rx)
    cx = cp * cxp - sp * cyp + (x1 + x2) * 0.5
    cy = sp * cxp + cp * cyp + (y1 + y2) * 0.5

    def vang(ux, uy, vx, vy):
        dot = ux * vx + uy * vy
        ln = math.hypot(ux, uy) * math.hypot(vx, vy)
        c = max(-1.0, min(1.0, dot / ln if ln > 1e-18 else 1.0))
        ang = math.acos(c)
        return -ang if (ux * vy - uy * vx) < 0 else ang

    t1 = vang(1.0, 0.0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    dt = vang((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
    if not sweep and dt > 0:
        dt -= 2.0 * math.pi
    elif sweep and dt < 0:
        dt += 2.0 * math.pi

    rmax = max(rx, ry)
    # Chord error <= tol => rmax * (1 - cos(dtheta/2)) <= tol
    dtheta_max = 2.0 * math.acos(max(-1.0, min(1.0, 1.0 - tol / max(rmax, tol)))) if rmax > tol else math.pi * 0.5
    nseg = max(2, min(256, int(math.ceil(abs(dt) / max(1e-3, dtheta_max)))))
    pts = []
    for k in range(1, nseg + 1):
        t = t1 + dt * (k / nseg)
        ex, ey = rx * math.cos(t), ry * math.sin(t)
        pts.append((cp * ex - sp * ey + cx, sp * ex + cp * ey + cy))
    return pts


def _verbs_to_local_polylines(verbs, local_tol: float):
    """Flatten path verbs in local space to list of (pts, closed)."""
    tol_sq = local_tol * local_tol
    polylines = []
    cur = []
    x = y = sx = sy = 0.0
    for v in verbs:
        vt = v[0]
        if vt == VERB_MOVE:
            if cur:
                polylines.append((cur, False))
            x = sx = v[1] / Q16_ONE
            y = sy = v[2] / Q16_ONE
            cur = [(x, y)]
        elif vt == VERB_LINE:
            nx, ny = v[1] / Q16_ONE, v[2] / Q16_ONE
            cur.append((nx, ny))
            x, y = nx, ny
        elif vt == VERB_QUAD:
            cx, cy = v[1] / Q16_ONE, v[2] / Q16_ONE
            nx, ny = v[3] / Q16_ONE, v[4] / Q16_ONE
            _flatten_quad((x, y), (cx, cy), (nx, ny), tol_sq, cur)
            x, y = nx, ny
        elif vt == VERB_CUBIC:
            c1x, c1y = v[1] / Q16_ONE, v[2] / Q16_ONE
            c2x, c2y = v[3] / Q16_ONE, v[4] / Q16_ONE
            nx, ny = v[5] / Q16_ONE, v[6] / Q16_ONE
            _flatten_cubic((x, y), (c1x, c1y), (c2x, c2y), (nx, ny), tol_sq, cur)
            x, y = nx, ny
        elif vt == VERB_ARC:
            rx, ry = v[1] / Q16_ONE, v[2] / Q16_ONE
            rot = v[3] / Q16_ONE
            nx, ny = v[6] / Q16_ONE, v[7] / Q16_ONE
            cur.extend(_arc_to_points(x, y, rx, ry, rot, v[4], v[5], nx, ny, local_tol))
            x, y = nx, ny
        elif vt == VERB_CLOSE:
            if cur:
                polylines.append((cur, True))
                cur = []
            x, y = sx, sy
    if cur:
        polylines.append((cur, False))
    return polylines


def _dash_polylines(polylines, dash_off_f, dash_lens_f):
    if not dash_lens_f:
        return polylines
    period = sum(dash_lens_f)
    if period <= 1e-12:
        return polylines
    start_off = dash_off_f % period
    if start_off < 0:
        start_off += period
    out = []
    for pts, closed in polylines:
        if len(pts) < 2:
            out.append((pts, False))
            continue
        segs = list(pts)
        if closed and (abs(segs[-1][0] - segs[0][0]) > 1e-9 or abs(segs[-1][1] - segs[0][1]) > 1e-9):
            segs.append(segs[0])
        # Advance to start_off
        di = 0
        rem = start_off
        while rem >= dash_lens_f[di]:
            rem -= dash_lens_f[di]
            di = (di + 1) % len(dash_lens_f)
        dash_rem = dash_lens_f[di] - rem
        on = (di % 2 == 0)
        cur = [segs[0]] if on else []
        for k in range(len(segs) - 1):
            ax, ay = segs[k]
            bx, by = segs[k + 1]
            sl = math.hypot(bx - ax, by - ay)
            if sl <= 1e-12:
                continue
            pos = 0.0
            while pos < sl - 1e-12:
                step = min(dash_rem, sl - pos)
                pos += step
                t = pos / sl
                px, py = ax + (bx - ax) * t, ay + (by - ay) * t
                if on:
                    cur.append((px, py))
                dash_rem -= step
                if dash_rem <= 1e-12:
                    if on and cur:
                        out.append((cur, False))
                        cur = []
                    di = (di + 1) % len(dash_lens_f)
                    on = (di % 2 == 0)
                    dash_rem = dash_lens_f[di]
                    if on:
                        cur = [(px, py)]
        if on and cur:
            out.append((cur, False))
    return out


def _arc_fan(cx, cy, r, a0, a1, ccw, tol):
    da = a1 - a0
    if ccw:
        while da <= 0:
            da += 2.0 * math.pi
    else:
        while da >= 0:
            da -= 2.0 * math.pi
    dtheta_max = 2.0 * math.acos(max(-1.0, min(1.0, 1.0 - tol / max(r, tol)))) if r > tol else math.pi * 0.5
    n = max(2, min(64, int(math.ceil(abs(da) / max(1e-2, dtheta_max)))))
    return [(cx + r * math.cos(a0 + da * (k / n)), cy + r * math.sin(a0 + da * (k / n))) for k in range(1, n)]


def _expand_stroke(polylines, width_f, cap, join, miter_f, dash_off_f, dash_lens_f, local_tol):
    """Expand local-space polylines into closed filled stroke polygons (§6)."""
    hw = width_f * 0.5
    if hw <= 0:
        return []
    dashed = _dash_polylines(polylines, dash_off_f, dash_lens_f)
    out_polys = []

    for raw_pts, closed in dashed:
        if not raw_pts:
            continue
        # Remove consecutive duplicates
        pts = [raw_pts[0]]
        for p in raw_pts[1:]:
            if math.hypot(p[0] - pts[-1][0], p[1] - pts[-1][1]) > 1e-9:
                pts.append(p)
        if closed and len(pts) > 1 and math.hypot(pts[-1][0] - pts[0][0], pts[-1][1] - pts[0][1]) <= 1e-9:
            pts.pop()

        # Isolated zero-length open contour (§6)
        if len(pts) == 1:
            if not closed and cap == CAP_ROUND:
                cx, cy = pts[0]
                n = max(12, min(64, int(math.ceil(2.0 * math.pi / max(0.05, 2.0 * math.acos(max(-1.0, 1.0 - local_tol / max(hw, local_tol))))))))
                out_polys.append([(cx + hw * math.cos(2.0 * math.pi * k / n), cy + hw * math.sin(2.0 * math.pi * k / n)) for k in range(n)])
            elif not closed and cap == CAP_SQUARE:
                cx, cy = pts[0]
                out_polys.append([(cx - hw, cy - hw), (cx + hw, cy - hw), (cx + hw, cy + hw), (cx - hw, cy + hw)])
            continue

        n = len(pts)
        nseg = n if closed else n - 1
        # Unit tangents and normals (left normal = (-ty, tx))
        segs = []
        for i in range(nseg):
            p0 = pts[i]
            p1 = pts[(i + 1) % n]
            dx, dy = p1[0] - p0[0], p1[1] - p0[1]
            ln = math.hypot(dx, dy)
            if ln <= 1e-12:
                continue
            tx, ty = dx / ln, dy / ln
            segs.append((p0, p1, tx, ty, -ty, tx))
        if not segs:
            continue

        # Emit each segment quad + joins + caps (union under nonzero winding!)
        for p0, p1, tx, ty, nx, ny in segs:
            out_polys.append([
                (p0[0] + nx * hw, p0[1] + ny * hw),
                (p1[0] + nx * hw, p1[1] + ny * hw),
                (p1[0] - nx * hw, p1[1] - ny * hw),
                (p0[0] - nx * hw, p0[1] - ny * hw),
            ])

        # Joins between consecutive segments
        jcount = len(segs) if closed else len(segs) - 1
        for i in range(jcount):
            s0 = segs[i]
            s1 = segs[(i + 1) % len(segs)]
            vx, vy = s0[1]
            t0x, t0y, n0x, n0y = s0[2], s0[3], s0[4], s0[5]
            t1x, t1y, n1x, n1y = s1[2], s1[3], s1[4], s1[5]
            cross = t0x * t1y - t0y * t1x
            if abs(cross) < 1e-9:
                # Collinear or 180-degree reversal
                if t0x * t1x + t0y * t1y < 0 and join == JOIN_ROUND:
                    ang0 = math.atan2(n0y, n0x)
                    fan = [(vx, vy), (vx + n0x * hw, vy + n0y * hw)]
                    fan.extend(_arc_fan(vx, vy, hw, ang0, ang0 + math.pi, True, local_tol))
                    fan.append((vx - n0x * hw, vy - n0y * hw))
                    out_polys.append(fan)
                continue
            # Outer side is -n when cross > 0 (right turn in y-down), +n when cross < 0 (left turn)
            sgn = -1.0 if cross > 0 else 1.0
            o0x, o0y = sgn * n0x, sgn * n0y
            o1x, o1y = sgn * n1x, sgn * n1y
            p_a = (vx + o0x * hw, vy + o0y * hw)
            p_b = (vx + o1x * hw, vy + o1y * hw)
            if join == JOIN_BEVEL:
                out_polys.append([(vx, vy), p_a, p_b])
            elif join == JOIN_ROUND:
                a0 = math.atan2(o0y, o0x)
                a1 = math.atan2(o1y, o1x)
                ccw = cross > 0
                fan = [(vx, vy), p_a]
                fan.extend(_arc_fan(vx, vy, hw, a0, a1, ccw, local_tol))
                fan.append(p_b)
                out_polys.append(fan)
            else:  # JOIN_MITER
                # Miter intersection: (vx + o0*hw) + u*t0 = (vx + o1*hw) - v*t1
                # sin(theta/2) = |o0 + o1| / 2; miter_len / hw = 1 / sin(theta/2)
                bx, by = o0x + o1x, o0y + o1y
                bl = math.hypot(bx, by)
                if bl > 1e-9:
                    ratio = 2.0 / bl
                    if ratio <= miter_f:
                        mx = vx + (bx / bl) * hw * ratio
                        my = vy + (by / bl) * hw * ratio
                        out_polys.append([(vx, vy), p_a, (mx, my), p_b])
                    else:
                        out_polys.append([(vx, vy), p_a, p_b])
                else:
                    out_polys.append([(vx, vy), p_a, p_b])

        # Open contour end caps
        if not closed:
            # Start cap at segs[0] pointing -t
            p0, _, tx, ty, nx, ny = segs[0]
            if cap == CAP_SQUARE:
                out_polys.append([
                    (p0[0] + nx * hw, p0[1] + ny * hw),
                    (p0[0] - nx * hw, p0[1] - ny * hw),
                    (p0[0] - nx * hw - tx * hw, p0[1] - ny * hw - ty * hw),
                    (p0[0] + nx * hw - tx * hw, p0[1] + ny * hw - ty * hw),
                ])
            elif cap == CAP_ROUND:
                a0 = math.atan2(ny, nx)
                a1 = math.atan2(-ny, -nx)
                fan = [p0, (p0[0] + nx * hw, p0[1] + ny * hw)]
                fan.extend(_arc_fan(p0[0], p0[1], hw, a0, a1, True, local_tol))
                fan.append((p0[0] - nx * hw, p0[1] - ny * hw))
                out_polys.append(fan)
            # End cap at segs[-1] pointing +t
            _, p1, tx, ty, nx, ny = segs[-1]
            if cap == CAP_SQUARE:
                out_polys.append([
                    (p1[0] + nx * hw, p1[1] + ny * hw),
                    (p1[0] + nx * hw + tx * hw, p1[1] + ny * hw + ty * hw),
                    (p1[0] - nx * hw + tx * hw, p1[1] - ny * hw + ty * hw),
                    (p1[0] - nx * hw, p1[1] - ny * hw),
                ])
            elif cap == CAP_ROUND:
                a0 = math.atan2(-ny, -nx)
                a1 = math.atan2(ny, nx)
                fan = [p1, (p1[0] - nx * hw, p1[1] - ny * hw)]
                fan.extend(_arc_fan(p1[0], p1[1], hw, a0, a1, True, local_tol))
                fan.append((p1[0] + nx * hw, p1[1] + ny * hw))
                out_polys.append(fan)

    return out_polys


# =============================================================================
# Exact Analytic Signed-Area Rasterizer (ftgrays / font-rs, 26.6 subpixels)
# =============================================================================

def _rasterize_polys_analytic(polys_dev, w: int, h: int, rule: int):
    """
    Exact analytic signed-area coverage rasterizer in 26.6 device subpixels.
    Returns (cov_u16_list, min_y, max_y) where cov[y*w+x] in 0..65535.
    """
    stride = w + 1
    area = [0] * (h * stride)
    cover = [0] * (h * stride)
    min_y = h
    max_y = -1
    max_y_q6 = h << 6

    def add_cell(roff, ix, fx_sum, cdy):
        if cdy == 0:
            return
        if ix < 0:
            cover[roff] += cdy
            return
        if ix >= w:
            return
        area[roff + ix] += cdy * (128 - fx_sum)
        cover[roff + ix] += cdy

    def emit_row_seg(row, sx0, sy0, sx1, sy1):
        dy = sy1 - sy0
        if dy == 0:
            return
        roff = row * stride
        c0 = sx0 >> 6
        c1 = sx1 >> 6
        if c0 == c1:
            add_cell(roff, c0, (sx0 - (c0 << 6)) + (sx1 - (c1 << 6)), dy)
            return
        dx = sx1 - sx0
        step = 1 if dx > 0 else -1
        cur_x, cur_y, col = sx0, sy0, c0
        while col != c1:
            if step > 0:
                edge_x = (col + 1) << 6
                fx_end = 64
            else:
                edge_x = col << 6
                fx_end = 0
            ny = sy0 + int(((edge_x - sx0) * dy) / dx)
            add_cell(roff, col, (cur_x - (col << 6)) + fx_end, ny - cur_y)
            cur_x, cur_y = edge_x, ny
            col += step
        add_cell(roff, c1, (cur_x - (c1 << 6)) + (sx1 - (c1 << 6)), sy1 - cur_y)

    def emit_line(x0, y0, x1, y1):
        nonlocal min_y, max_y
        if y0 == y1:
            return
        if (y0 <= 0 and y1 <= 0) or (y0 >= max_y_q6 and y1 >= max_y_q6):
            return
        dy = y1 - y0
        dx = x1 - x0
        r0 = y0 >> 6
        r1 = y1 >> 6
        if r0 == r1:
            if 0 <= r0 < h:
                if r0 < min_y: min_y = r0
                if r0 > max_y: max_y = r0
                emit_row_seg(r0, x0, y0, x1, y1)
            return
        step = 1 if dy > 0 else -1
        cur_x, cur_y, row = x0, y0, r0
        while row != r1:
            edge_y = ((row + 1) << 6) if step > 0 else (row << 6)
            nx = x0 + int(((edge_y - y0) * dx) / dy)
            if 0 <= row < h:
                if row < min_y: min_y = row
                if row > max_y: max_y = row
                emit_row_seg(row, cur_x, cur_y, nx, edge_y)
            cur_x, cur_y = nx, edge_y
            row += step
        if 0 <= r1 < h:
            if r1 < min_y: min_y = r1
            if r1 > max_y: max_y = r1
            emit_row_seg(r1, cur_x, cur_y, x1, y1)

    for poly in polys_dev:
        n = len(poly)
        if n < 3:
            continue
        qpts = [(int(round(px * 64.0)), int(round(py * 64.0))) for px, py in poly]
        for i in range(n):
            x0, y0 = qpts[i]
            x1, y1 = qpts[(i + 1) % n]
            emit_line(x0, y0, x1, y1)

    cov = [0] * (w * h)
    if max_y < min_y:
        return cov, 0, -1

    for py in range(min_y, max_y + 1):
        roff = py * stride
        doff = py * w
        acc = 0
        for px in range(w):
            val = (acc << 7) + area[roff + px]
            acc += cover[roff + px]
            av = -val if val < 0 else val
            if rule == WIND_EVENODD:
                m = av & 16383
                c = (16384 - m) if m > 8192 else m
            else:
                c = 8192 if av > 8192 else av
            if c:
                cov[doff + px] = (c * 65535 + 4096) >> 13
    return cov, min_y, max_y


# =============================================================================
# Linear-Light Premultiplied RGBA Surface & Separable Box Filter (§9, §10)
# =============================================================================

class LinearSurface:
    """Premultiplied linear-16 RGBA surface (4 ints in 0..65535 per pixel)."""
    __slots__ = ("w", "h", "r", "g", "b", "a")

    def __init__(self, w: int, h: int):
        self.w = w
        self.h = h
        n = w * h
        self.r = [0] * n
        self.g = [0] * n
        self.b = [0] * n
        self.a = [0] * n

    def blend_pixel(self, idx: int, sr: int, sg: int, sb: int, sa: int, mode: int):
        """Composite premultiplied linear-16 (sr,sg,sb,sa) onto dst[idx]."""
        if sa <= 0:
            return
        if sa > 65535:
            sa = 65535
        da = self.a[idx]
        if mode == BLEND_SRC_OVER or da == 0:
            if da == 0:
                self.r[idx], self.g[idx], self.b[idx], self.a[idx] = sr, sg, sb, sa
            else:
                inv = 65535 - sa
                self.a[idx] = min(65535, sa + (da * inv + 32767) // 65535)
                self.r[idx] = min(65535, sr + (self.r[idx] * inv + 32767) // 65535)
                self.g[idx] = min(65535, sg + (self.g[idx] * inv + 32767) // 65535)
                self.b[idx] = min(65535, sb + (self.b[idx] * inv + 32767) // 65535)
            return

        dr, dg, db = self.r[idx], self.g[idx], self.b[idx]
        # Separable blend on unassociated linear RGB (§9)
        cs_r = min(65535, (sr * 65535 + (sa >> 1)) // sa)
        cs_g = min(65535, (sg * 65535 + (sa >> 1)) // sa)
        cs_b = min(65535, (sb * 65535 + (sa >> 1)) // sa)
        cb_r = min(65535, (dr * 65535 + (da >> 1)) // da)
        cb_g = min(65535, (dg * 65535 + (da >> 1)) // da)
        cb_b = min(65535, (db * 65535 + (da >> 1)) // da)
        if mode == BLEND_MULTIPLY:
            br = (cb_r * cs_r + 32767) // 65535
            bg = (cb_g * cs_g + 32767) // 65535
            bb = (cb_b * cs_b + 32767) // 65535
        else:  # BLEND_SCREEN
            br = cb_r + cs_r - (cb_r * cs_r + 32767) // 65535
            bg = cb_g + cs_g - (cb_g * cs_g + 32767) // 65535
            bb = cb_b + cs_b - (cb_b * cs_b + 32767) // 65535
        inv_sa = 65535 - sa
        inv_da = 65535 - da
        sa_da = (sa * da + 32767) // 65535
        self.a[idx] = min(65535, sa + (da * inv_sa + 32767) // 65535)
        self.r[idx] = min(65535, (sr * inv_da + dr * inv_sa + br * sa_da + 32767) // 65535)
        self.g[idx] = min(65535, (sg * inv_da + dg * inv_sa + bg * sa_da + 32767) // 65535)
        self.b[idx] = min(65535, (sb * inv_da + db * inv_sa + bb * sa_da + 32767) // 65535)

    def to_srgb_premul_u32(self):
        """Convert to premultiplied sRGB 0xAARRGGBB (matching Groudon compositor)."""
        n = self.w * self.h
        out = [0] * n
        for i in range(n):
            a16 = self.a[i]
            if a16 == 0:
                continue
            lr = min(65535, (self.r[i] * 65535 + (a16 >> 1)) // a16)
            lg = min(65535, (self.g[i] * 65535 + (a16 >> 1)) // a16)
            lb = min(65535, (self.b[i] * 65535 + (a16 >> 1)) // a16)
            a8 = (a16 * 255 + 32767) // 65535
            sr = lin16_to_srgb8(lr)
            sg = lin16_to_srgb8(lg)
            sb = lin16_to_srgb8(lb)
            pr = (sr * a8 + 127) // 255
            pg = (sg * a8 + 127) // 255
            pb = (sb * a8 + 127) // 255
            out[i] = (a8 << 24) | (pr << 16) | (pg << 8) | pb
        return out

    def to_srgb_straight_rgba(self) -> bytes:
        """Convert to straight sRGB RGBA8 bytes."""
        n = self.w * self.h
        out = bytearray(n * 4)
        for i in range(n):
            a16 = self.a[i]
            if a16 == 0:
                continue
            lr = min(65535, (self.r[i] * 65535 + (a16 >> 1)) // a16)
            lg = min(65535, (self.g[i] * 65535 + (a16 >> 1)) // a16)
            lb = min(65535, (self.b[i] * 65535 + (a16 >> 1)) // a16)
            out[i * 4 + 0] = lin16_to_srgb8(lr)
            out[i * 4 + 1] = lin16_to_srgb8(lg)
            out[i * 4 + 2] = lin16_to_srgb8(lb)
            out[i * 4 + 3] = (a16 * 255 + 32767) // 65535
        return bytes(out)


def _box_blur_chan(ch, w: int, h: int, rad: int):
    """Exact separable 2D box filter dividing by 2*rad+1; outside is 0 (§9)."""
    if rad <= 0:
        return list(ch)
    diam = 2 * rad + 1
    half = diam >> 1
    tmp = [0] * (w * h)
    # Horizontal pass (samples outside [0..w-1] are 0)
    for y in range(h):
        ro = y * w
        s = 0
        for k in range(0, min(rad + 1, w)):
            s += ch[ro + k]
        for x in range(w):
            tmp[ro + x] = (s + half) // diam
            lx = x - rad
            if 0 <= lx < w:
                s -= ch[ro + lx]
            rx = x + rad + 1
            if 0 <= rx < w:
                s += ch[ro + rx]
    # Vertical pass (samples outside [0..h-1] are 0)
    out = [0] * (w * h)
    for x in range(w):
        s = 0
        for k in range(0, min(rad + 1, h)):
            s += tmp[k * w + x]
        for y in range(h):
            out[y * w + x] = (s + half) // diam
            ty = y - rad
            if 0 <= ty < h:
                s -= tmp[ty * w + x]
            by = y + rad + 1
            if 0 <= by < h:
                s += tmp[by * w + x]
    return out


def _box_blur_surface(surf: LinearSurface, rad: int) -> LinearSurface:
    res = LinearSurface(surf.w, surf.h)
    res.r = _box_blur_chan(surf.r, surf.w, surf.h, rad)
    res.g = _box_blur_chan(surf.g, surf.w, surf.h, rad)
    res.b = _box_blur_chan(surf.b, surf.w, surf.h, rad)
    res.a = _box_blur_chan(surf.a, surf.w, surf.h, rad)
    return res


# =============================================================================
# Gradient Evaluation (§7)
# =============================================================================

def _rgba8_to_premul_lin16(rgba):
    r, g, b, a = rgba
    a16 = (a * 65535 + 127) // 255
    lr = (SRGB8_TO_LIN16[r] * a16 + 32767) // 65535
    lg = (SRGB8_TO_LIN16[g] * a16 + 32767) // 65535
    lb = (SRGB8_TO_LIN16[b] * a16 + 32767) // 65535
    return (lr, lg, lb, a16)


def _eval_gradient_t(grad, t_q16: int):
    """Evaluate gradient at t in [0..65536] -> premultiplied linear-16 (r,g,b,a)."""
    if t_q16 < 0:
        t_q16 = 0
    elif t_q16 > Q16_ONE:
        t_q16 = Q16_ONE
    stops = grad["stops"]
    # Hard stop rule (§7): last stop at an exact offset wins
    idx = 0
    for k in range(len(stops)):
        if stops[k][0] <= t_q16:
            idx = k
        else:
            break
    if idx == len(stops) - 1 or stops[idx][0] == t_q16:
        return _rgba8_to_premul_lin16(stops[idx][1])
    o0, c0 = stops[idx]
    o1, c1 = stops[idx + 1]
    span = o1 - o0
    if span <= 0:
        return _rgba8_to_premul_lin16(c1)
    f = ((t_q16 - o0) * 65535 + (span >> 1)) // span
    inv = 65535 - f

    if grad["space"] == GRAD_SPACE_SRGB:
        # Premultiplied encoded sRGB interpolation -> convert to linear light (§7)
        a0 = (c0[3] * 65535 + 127) // 255
        a1 = (c1[3] * 65535 + 127) // 255
        pr0 = (c0[0] * a0 + 127) // 255
        pg0 = (c0[1] * a0 + 127) // 255
        pb0 = (c0[2] * a0 + 127) // 255
        pr1 = (c1[0] * a1 + 127) // 255
        pg1 = (c1[1] * a1 + 127) // 255
        pb1 = (c1[2] * a1 + 127) // 255
        pa = (a0 * inv + a1 * f + 32767) // 65535
        if pa == 0:
            return (0, 0, 0, 0)
        pr = (pr0 * inv + pr1 * f + 32767) // 65535
        pg = (pg0 * inv + pg1 * f + 32767) // 65535
        pb = (pb0 * inv + pb1 * f + 32767) // 65535
        # Unpremultiply sRGB -> sRGB8 -> lin16 -> premultiply
        sr = min(255, (pr * 255 + (pa >> 1)) // pa)
        sg = min(255, (pg * 255 + (pa >> 1)) // pa)
        sb = min(255, (pb * 255 + (pa >> 1)) // pa)
        lr = (SRGB8_TO_LIN16[sr] * pa + 32767) // 65535
        lg = (SRGB8_TO_LIN16[sg] * pa + 32767) // 65535
        lb = (SRGB8_TO_LIN16[sb] * pa + 32767) // 65535
        return (lr, lg, lb, pa)
    else:
        r0, g0, b0, a0 = _rgba8_to_premul_lin16(c0)
        r1, g1, b1, a1 = _rgba8_to_premul_lin16(c1)
        return (
            (r0 * inv + r1 * f + 32767) // 65535,
            (g0 * inv + g1 * f + 32767) // 65535,
            (b0 * inv + b1 * f + 32767) // 65535,
            (a0 * inv + a1 * f + 32767) // 65535,
        )


# =============================================================================
# GVEC 2 Reference Renderer (§5–§11)
# =============================================================================

class _DrawState:
    __slots__ = (
        "fill", "stroke", "width", "cap", "join", "miter",
        "dash_off", "dash_lens", "winding", "opacity", "ctm",
        "shadow", "blur", "blend",
    )

    def __init__(self):
        self.fill = (PAINT_COLOR, (0, 0, 0, 255))
        self.stroke = (PAINT_NONE, None)
        self.width = Q16_ONE
        self.cap = CAP_BUTT
        self.join = JOIN_MITER
        self.miter = 4 * Q16_ONE
        self.dash_off = 0
        self.dash_lens = ()
        self.winding = WIND_NONZERO
        self.opacity = Q16_ONE
        self.ctm = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
        self.shadow = None  # None or (dx_f, dy_f, r_f, rgba)
        self.blur = 0.0
        self.blend = BLEND_SRC_OVER

    def copy(self):
        s = _DrawState()
        s.fill = self.fill
        s.stroke = self.stroke
        s.width = self.width
        s.cap = self.cap
        s.join = self.join
        s.miter = self.miter
        s.dash_off = self.dash_off
        s.dash_lens = self.dash_lens
        s.winding = self.winding
        s.opacity = self.opacity
        s.ctm = list(self.ctm)
        s.shadow = self.shadow
        s.blur = self.blur
        s.blend = self.blend
        return s


def render_gvec_doc(doc: GvecDocument, width: int, height: int, stretch: bool = False, pack_blobs=None) -> LinearSurface:
    """Render a validated GvecDocument into a premultiplied linear-16 LinearSurface."""
    if width <= 0 or height <= 0 or width > MAX_TARGET_DIM or height > MAX_TARGET_DIM or width * height > MAX_TARGET_PIXELS:
        raise GvecError("resource", f"target size out of range: {width}x{height}")

    cw_f = doc.canvas_w / Q16_ONE
    ch_f = doc.canvas_h / Q16_ONE
    if stretch:
        sx, sy = width / cw_f, height / ch_f
        ox, oy = 0.0, 0.0
    else:
        sc = min(width / cw_f, height / ch_f)
        sx = sy = sc
        ox = (width - cw_f * sc) * 0.5
        oy = (height - ch_f * sc) * 0.5
    c2d = [sx, 0.0, 0.0, sy, ox, oy]

    # Decode raster images lazily (validated + cached in linear premultiplied)
    decoded_rasters = {}
    cum_raster_px = 0

    def get_raster(ridx):
        nonlocal cum_raster_px
        if ridx in decoded_rasters:
            return decoded_rasters[ridx]
        if ridx >= len(doc.rasters):
            raise GvecError("syntax", f"raster index {ridx} out of range")
        r = doc.rasters[ridx]
        if r["mode"] == "png":
            png_bytes = r["data"]
        else:
            if pack_blobs is None or r["data"] >= len(pack_blobs):
                raise GvecError("syntax", f"pack blob {r['data']} unavailable")
            png_bytes = pack_blobs[r["data"]]
        rw, rh, rgba = decode_png_rgba(png_bytes)
        cum_raster_px += rw * rh
        if cum_raster_px > MAX_RASTER_PIXELS:
            raise GvecError("resource", "cumulative decoded raster pixels exceeded")
        # Convert to premultiplied linear-16
        ls = LinearSurface(rw, rh)
        for i in range(rw * rh):
            a16 = (rgba[i * 4 + 3] * 65535 + 127) // 255
            ls.a[i] = a16
            if a16:
                ls.r[i] = (SRGB8_TO_LIN16[rgba[i * 4 + 0]] * a16 + 32767) // 65535
                ls.g[i] = (SRGB8_TO_LIN16[rgba[i * 4 + 1]] * a16 + 32767) // 65535
                ls.b[i] = (SRGB8_TO_LIN16[rgba[i * 4 + 2]] * a16 + 32767) // 65535
        decoded_rasters[ridx] = ls
        return ls

    root_surf = LinearSurface(width, height)
    cmd_count = 0

    def paint_coverage_onto(target: LinearSurface, cov, y0, y1, paint, op16, clip_mask, m_dev, blend_mode):
        if y1 < y0 or paint[0] == PAINT_NONE or op16 == 0:
            return
        w = target.w
        if paint[0] == PAINT_COLOR:
            pr, pg, pb, pa = _rgba8_to_premul_lin16(paint[1])
            if pa == 0:
                return
            for py in range(y0, y1 + 1):
                ro = py * w
                for px in range(w):
                    c = cov[ro + px]
                    if not c:
                        continue
                    if clip_mask is not None:
                        c = (c * clip_mask[ro + px] + 32767) // 65535
                        if not c:
                            continue
                    m16 = (c * op16 + 32767) // 65535
                    if not m16:
                        continue
                    target.blend_pixel(
                        ro + px,
                        (pr * m16 + 32767) // 65535,
                        (pg * m16 + 32767) // 65535,
                        (pb * m16 + 32767) // 65535,
                        (pa * m16 + 32767) // 65535,
                        blend_mode,
                    )
        else:
            grad = doc.gradients[paint[1]]
            inv_m = _mat_inv_f(m_dev)
            gkind = grad["kind"]
            p0 = grad["p0"] / Q16_ONE
            p1 = grad["p1"] / Q16_ONE
            p2 = grad["p2"] / Q16_ONE
            p3 = grad["p3"] / Q16_ONE
            dx = p2 - p0
            dy = p3 - p1
            den = dx * dx + dy * dy if gkind == GRAD_LINEAR else 1.0
            for py in range(y0, y1 + 1):
                ro = py * w
                cy = py + 0.5
                for px in range(w):
                    c = cov[ro + px]
                    if not c:
                        continue
                    if clip_mask is not None:
                        c = (c * clip_mask[ro + px] + 32767) // 65535
                        if not c:
                            continue
                    m16 = (c * op16 + 32767) // 65535
                    if not m16:
                        continue
                    lx, ly = _mat_apply_f(inv_m, px + 0.5, cy)
                    if gkind == GRAD_LINEAR:
                        tf = ((lx - p0) * dx + (ly - p1) * dy) / den
                    elif gkind == GRAD_RADIAL:
                        tf = math.hypot(lx - p0, ly - p1) / p2
                    else:
                        vx, vy = lx - p0, ly - p1
                        if abs(vx) < 1e-12 and abs(vy) < 1e-12:
                            tf = 0.0
                        else:
                            ang = math.degrees(math.atan2(vy, vx)) - p2
                            ang = ang % 360.0
                            tf = ang / 360.0
                    t_q16 = int(round(max(0.0, min(1.0, tf)) * Q16_ONE))
                    pr, pg, pb, pa = _eval_gradient_t(grad, t_q16)
                    if pa == 0:
                        continue
                    target.blend_pixel(
                        ro + px,
                        (pr * m16 + 32767) // 65535,
                        (pg * m16 + 32767) // 65535,
                        (pb * m16 + 32767) // 65535,
                        (pa * m16 + 32767) // 65535,
                        blend_mode,
                    )

    def paint_shape(target: LinearSurface, polylines_local, st: _DrawState, clip_mask, surf_ox, surf_oy):
        has_fill = st.fill[0] != PAINT_NONE
        has_stroke = st.stroke[0] != PAINT_NONE
        if not has_fill and not has_stroke:
            return
        op16 = (st.opacity * 65535 + Q16_HALF) // Q16_ONE
        if op16 <= 0:
            return
        m_dev = _mat_mul_f(c2d, st.ctm)
        m_surf = [m_dev[0], m_dev[1], m_dev[2], m_dev[3], m_dev[4] - surf_ox, m_dev[5] - surf_oy]
        scale_max = max(1e-6, _mat_max_singular(m_dev))
        local_tol = 0.0625 / scale_max

        fill_polys_dev = None
        stroke_polys_dev = None
        if has_fill:
            fill_polys_dev = []
            for pts, _ in polylines_local:
                if len(pts) >= 3:
                    fill_polys_dev.append([_mat_apply_f(m_surf, px, py) for px, py in pts])
        if has_stroke:
            st_local = _expand_stroke(
                polylines_local,
                st.width / Q16_ONE, st.cap, st.join, st.miter / Q16_ONE,
                st.dash_off / Q16_ONE, [lv / Q16_ONE for lv in st.dash_lens],
                local_tol,
            )
            stroke_polys_dev = [[_mat_apply_f(m_surf, px, py) for px, py in poly] for poly in st_local]

        has_effect = (st.blur > 0.0) or (st.shadow is not None)
        if not has_effect:
            if fill_polys_dev:
                cov, y0, y1 = _rasterize_polys_analytic(fill_polys_dev, target.w, target.h, st.winding)
                paint_coverage_onto(target, cov, y0, y1, st.fill, op16, clip_mask, m_surf, st.blend)
            if stroke_polys_dev:
                cov, y0, y1 = _rasterize_polys_analytic(stroke_polys_dev, target.w, target.h, WIND_NONZERO)
                paint_coverage_onto(target, cov, y0, y1, st.stroke, op16, clip_mask, m_surf, st.blend)
            return

        # Effects (§9): render combined fill+stroke into temp surface at opacity 1, then shadow + blur + opacity once
        tmp = LinearSurface(target.w, target.h)
        if fill_polys_dev:
            cov, y0, y1 = _rasterize_polys_analytic(fill_polys_dev, target.w, target.h, st.winding)
            paint_coverage_onto(tmp, cov, y0, y1, st.fill, 65535, None, m_surf, BLEND_SRC_OVER)
        if stroke_polys_dev:
            cov, y0, y1 = _rasterize_polys_analytic(stroke_polys_dev, target.w, target.h, WIND_NONZERO)
            paint_coverage_onto(tmp, cov, y0, y1, st.stroke, 65535, None, m_surf, BLEND_SRC_OVER)

        # 1. Shadow first (unblurred combined alpha translated by CTM linear(dx,dy), box-filtered, tinted)
        if st.shadow is not None:
            sdx, sdy, sr_f, srgba = st.shadow
            # Linear part of m_dev applied to (sdx, sdy)
            tdx = int(round(m_dev[0] * sdx + m_dev[2] * sdy))
            tdy = int(round(m_dev[1] * sdx + m_dev[3] * sdy))
            srad = int(math.ceil(sr_f * scale_max)) if sr_f > 0 else 0
            if srad > MAX_BLUR_RAD:
                raise GvecError("resource", f"shadow blur radius {srad} exceeds {MAX_BLUR_RAD}")
            # Translate alpha
            sh_a = [0] * (target.w * target.h)
            for y in range(target.h):
                sy = y - tdy
                if 0 <= sy < target.h:
                    for x in range(target.w):
                        sx = x - tdx
                        if 0 <= sx < target.w:
                            sh_a[y * target.w + x] = tmp.a[sy * target.w + sx]
            if srad > 0:
                sh_a = _box_blur_chan(sh_a, target.w, target.h, srad)
            spr, spg, spb, spa = _rgba8_to_premul_lin16(srgba)
            for idx in range(target.w * target.h):
                sa = sh_a[idx]
                if not sa:
                    continue
                if clip_mask is not None:
                    sa = (sa * clip_mask[idx] + 32767) // 65535
                    if not sa:
                        continue
                m16 = (sa * op16 + 32767) // 65535
                if not m16:
                    continue
                target.blend_pixel(
                    idx,
                    (spr * m16 + 32767) // 65535,
                    (spg * m16 + 32767) // 65535,
                    (spb * m16 + 32767) // 65535,
                    (spa * m16 + 32767) // 65535,
                    st.blend,
                )

        # 2. Blurred or unblurred shape
        if st.blur > 0.0:
            brad = int(math.ceil(st.blur * scale_max))
            if brad > MAX_BLUR_RAD:
                raise GvecError("resource", f"blur radius {brad} exceeds {MAX_BLUR_RAD}")
            tmp = _box_blur_surface(tmp, brad)
        for idx in range(target.w * target.h):
            sa = tmp.a[idx]
            if not sa:
                continue
            m16 = op16
            if clip_mask is not None:
                m16 = (m16 * clip_mask[idx] + 32767) // 65535
                if not m16:
                    continue
            target.blend_pixel(
                idx,
                (tmp.r[idx] * m16 + 32767) // 65535,
                (tmp.g[idx] * m16 + 32767) // 65535,
                (tmp.b[idx] * m16 + 32767) // 65535,
                (sa * m16 + 32767) // 65535,
                st.blend,
            )

    def shape_roundrect_local(x, y, w, h, r, local_tol, superellipse=False):
        if r <= 1e-9:
            return [([(x, y), (x + w, y), (x + w, y + h), (x, y + h)], True)]
        n = max(6, min(64, int(math.ceil((math.pi * 0.5) / max(0.05, 2.0 * math.acos(max(-1.0, 1.0 - local_tol / max(r, local_tol))))))))
        pts = []
        # 4 corners: TL, TR, BR, BL
        corners = [
            (x + r, y + r, math.pi, 1.5 * math.pi),
            (x + w - r, y + r, 1.5 * math.pi, 2.0 * math.pi),
            (x + w - r, y + h - r, 0.0, 0.5 * math.pi),
            (x + r, y + h - r, 0.5 * math.pi, math.pi),
        ]
        for cx, cy, a0, a1 in corners:
            for k in range(n + 1):
                t = a0 + (a1 - a0) * (k / n)
                ct, st_ = math.cos(t), math.sin(t)
                if superellipse:
                    # (|x|/r)^4 + (|y|/r)^4 = 1 => x = sign(cos)*|cos|^0.5 * r
                    dx = math.copysign(math.sqrt(abs(ct)), ct) * r
                    dy = math.copysign(math.sqrt(abs(st_)), st_) * r
                else:
                    dx, dy = ct * r, st_ * r
                pts.append((cx + dx, cy + dy))
        return [(pts, True)]

    def shape_ellipse_local(cx, cy, rx, ry, local_tol):
        rmax = max(rx, ry)
        dtheta = 2.0 * math.acos(max(-1.0, min(1.0, 1.0 - local_tol / max(rmax, local_tol)))) if rmax > local_tol else 0.25
        n = max(16, min(256, int(math.ceil(2.0 * math.pi / max(0.01, dtheta)))))
        pts = [(cx + rx * math.cos(2.0 * math.pi * k / n), cy + ry * math.sin(2.0 * math.pi * k / n)) for k in range(n)]
        return [(pts, True)]

    def bounds_dev_rect(m_dev, x, y, w, h, parent_w, parent_h, parent_ox, parent_oy):
        corners = [
            _mat_apply_f(m_dev, x, y),
            _mat_apply_f(m_dev, x + w, y),
            _mat_apply_f(m_dev, x + w, y + h),
            _mat_apply_f(m_dev, x, y + h),
        ]
        bx0 = max(parent_ox, int(math.floor(min(p[0] for p in corners))))
        by0 = max(parent_oy, int(math.floor(min(p[1] for p in corners))))
        bx1 = min(parent_ox + parent_w, int(math.ceil(max(p[0] for p in corners))))
        by1 = min(parent_oy + parent_h, int(math.ceil(max(p[1] for p in corners))))
        return bx0, by0, bx1, by1

    def exec_cmds(cmds, target: LinearSurface, st: _DrawState, clip_stack, surf_ox: int, surf_oy: int, depth: int):
        nonlocal cmd_count
        if depth > MAX_DEPTH:
            raise GvecError("resource", "execution depth exceeded")
        state_stack = []
        for c in cmds:
            cmd_count += 1
            if cmd_count > MAX_COMMANDS:
                raise GvecError("resource", "expanded command limit exceeded")
            op = c[0]
            cur_clip = clip_stack[-1] if clip_stack else None

            if op == "fill":
                st.fill = (c[1], c[2])
            elif op == "stroke":
                st.stroke = (c[1], c[2])
            elif op == "width":
                st.width = c[1]
            elif op == "cap":
                st.cap = c[1]
            elif op == "join":
                st.join = c[1]
            elif op == "miter":
                st.miter = c[1]
            elif op == "dash":
                st.dash_off, st.dash_lens = c[1], c[2]
            elif op == "winding":
                st.winding = c[1]
            elif op == "opacity":
                st.opacity = c[1]
            elif op == "shadow":
                st.shadow = (c[2] / Q16_ONE, c[3] / Q16_ONE, c[4] / Q16_ONE, c[5]) if c[1] else None
            elif op == "blur":
                st.blur = c[1] / Q16_ONE
            elif op == "blend":
                st.blend = c[1]
            elif op == "translate":
                st.ctm = _mat_mul_f(st.ctm, [1.0, 0.0, 0.0, 1.0, c[1] / Q16_ONE, c[2] / Q16_ONE])
            elif op == "rotate":
                rad = math.radians(c[1] / Q16_ONE)
                cs, sn = math.cos(rad), math.sin(rad)
                st.ctm = _mat_mul_f(st.ctm, [cs, sn, -sn, cs, 0.0, 0.0])
            elif op == "scale":
                st.ctm = _mat_mul_f(st.ctm, [c[1] / Q16_ONE, 0.0, 0.0, c[2] / Q16_ONE, 0.0, 0.0])
            elif op == "matrix":
                st.ctm = _mat_mul_f(st.ctm, [v / Q16_ONE for v in c[1:7]])
            elif op == "push":
                state_stack.append((st.copy(), len(clip_stack)))
            elif op == "pop":
                st, csz = state_stack.pop()
                del clip_stack[csz:]
            elif op == "rect":
                x, y, w, h = [v / Q16_ONE for v in c[1:5]]
                paint_shape(target, [([(x, y), (x + w, y), (x + w, y + h), (x, y + h)], True)], st, cur_clip, surf_ox, surf_oy)
            elif op in ("roundrect", "squircle"):
                x, y, w, h, r = [v / Q16_ONE for v in c[1:6]]
                scale_max = max(1e-6, _mat_max_singular(_mat_mul_f(c2d, st.ctm)))
                pls = shape_roundrect_local(x, y, w, h, r, 0.0625 / scale_max, superellipse=(op == "squircle"))
                paint_shape(target, pls, st, cur_clip, surf_ox, surf_oy)
            elif op == "circle":
                x, y, r = [v / Q16_ONE for v in c[1:4]]
                scale_max = max(1e-6, _mat_max_singular(_mat_mul_f(c2d, st.ctm)))
                paint_shape(target, shape_ellipse_local(x, y, r, r, 0.0625 / scale_max), st, cur_clip, surf_ox, surf_oy)
            elif op == "ellipse":
                x, y, rx, ry = [v / Q16_ONE for v in c[1:5]]
                scale_max = max(1e-6, _mat_max_singular(_mat_mul_f(c2d, st.ctm)))
                paint_shape(target, shape_ellipse_local(x, y, rx, ry, 0.0625 / scale_max), st, cur_clip, surf_ox, surf_oy)
            elif op == "polygon":
                pts = [(px / Q16_ONE, py / Q16_ONE) for px, py in c[1]]
                paint_shape(target, [(pts, True)], st, cur_clip, surf_ox, surf_oy)
            elif op == "path":
                scale_max = max(1e-6, _mat_max_singular(_mat_mul_f(c2d, st.ctm)))
                pls = _verbs_to_local_polylines(c[1], 0.0625 / scale_max)
                paint_shape(target, pls, st, cur_clip, surf_ox, surf_oy)
            elif op == "clip":
                rule, verbs = c[1], c[2]
                m_dev = _mat_mul_f(c2d, st.ctm)
                m_surf = [m_dev[0], m_dev[1], m_dev[2], m_dev[3], m_dev[4] - surf_ox, m_dev[5] - surf_oy]
                scale_max = max(1e-6, _mat_max_singular(m_dev))
                pls = _verbs_to_local_polylines(verbs, 0.0625 / scale_max)
                polys_dev = [[_mat_apply_f(m_surf, px, py) for px, py in pts] for pts, _ in pls if len(pts) >= 3]
                cov, _, _ = _rasterize_polys_analytic(polys_dev, target.w, target.h, rule)
                if cur_clip is not None:
                    cov = [(cov[i] * cur_clip[i] + 32767) // 65535 for i in range(target.w * target.h)]
                clip_stack.append(cov)
            elif op == "unclip":
                clip_stack.pop()
            elif op == "layer":
                x, y, w, h, alpha_q16, lcmds = c[1], c[2], c[3], c[4], c[5], c[6]
                m_dev = _mat_mul_f(c2d, st.ctm)
                bx0, by0, bx1, by1 = bounds_dev_rect(m_dev, x / Q16_ONE, y / Q16_ONE, w / Q16_ONE, h / Q16_ONE,
                                                     target.w, target.h, surf_ox, surf_oy)
                if bx1 > bx0 and by1 > by0 and alpha_q16 > 0:
                    lsurf = LinearSurface(bx1 - bx0, by1 - by0)
                    lst = st.copy()
                    lst.blend = BLEND_SRC_OVER
                    exec_cmds(lcmds, lsurf, lst, [], bx0, by0, depth + 1)
                    la16 = (alpha_q16 * 65535 + Q16_HALF) // Q16_ONE
                    for ly in range(lsurf.h):
                        dy = (by0 - surf_oy) + ly
                        for lx in range(lsurf.w):
                            dx = (bx0 - surf_ox) + lx
                            si = ly * lsurf.w + lx
                            sa = lsurf.a[si]
                            if not sa:
                                continue
                            di = dy * target.w + dx
                            m16 = la16
                            if cur_clip is not None:
                                m16 = (m16 * cur_clip[di] + 32767) // 65535
                                if not m16:
                                    continue
                            target.blend_pixel(
                                di,
                                (lsurf.r[si] * m16 + 32767) // 65535,
                                (lsurf.g[si] * m16 + 32767) // 65535,
                                (lsurf.b[si] * m16 + 32767) // 65535,
                                (sa * m16 + 32767) // 65535,
                                st.blend,
                            )
            elif op == "mask":
                x, y, w, h, mcmds, ccmds = c[1], c[2], c[3], c[4], c[5], c[6]
                m_dev = _mat_mul_f(c2d, st.ctm)
                bx0, by0, bx1, by1 = bounds_dev_rect(m_dev, x / Q16_ONE, y / Q16_ONE, w / Q16_ONE, h / Q16_ONE,
                                                     target.w, target.h, surf_ox, surf_oy)
                if bx1 > bx0 and by1 > by0:
                    mw, mh = bx1 - bx0, by1 - by0
                    msurf = LinearSurface(mw, mh)
                    mst = st.copy()
                    mst.blend = BLEND_SRC_OVER
                    exec_cmds(mcmds, msurf, mst, [], bx0, by0, depth + 1)

                    csurf = LinearSurface(mw, mh)
                    cst = st.copy()
                    cst.blend = BLEND_SRC_OVER
                    exec_cmds(ccmds, csurf, cst, [], bx0, by0, depth + 1)

                    for ly in range(mh):
                        dy = (by0 - surf_oy) + ly
                        for lx in range(mw):
                            dx = (bx0 - surf_ox) + lx
                            si = ly * mw + lx
                            ma = msurf.a[si]
                            ca = csurf.a[si]
                            if not ma or not ca:
                                continue
                            di = dy * target.w + dx
                            m16 = ma
                            if cur_clip is not None:
                                m16 = (m16 * cur_clip[di] + 32767) // 65535
                                if not m16:
                                    continue
                            target.blend_pixel(
                                di,
                                (csurf.r[si] * m16 + 32767) // 65535,
                                (csurf.g[si] * m16 + 32767) // 65535,
                                (csurf.b[si] * m16 + 32767) // 65535,
                                (ca * m16 + 32767) // 65535,
                                st.blend,
                            )
            elif op == "draw":
                saved = st.copy()
                csz = len(clip_stack)
                exec_cmds(doc.defines[c[1]], target, st, clip_stack, surf_ox, surf_oy, depth + 1)
                st = saved
                del clip_stack[csz:]
            elif op == "image":
                ridx, x, y, w, h = c[1], c[2] / Q16_ONE, c[3] / Q16_ONE, c[4] / Q16_ONE, c[5] / Q16_ONE
                op16 = (st.opacity * 65535 + Q16_HALF) // Q16_ONE
                if op16 <= 0:
                    continue
                img = get_raster(ridx)
                m_dev = _mat_mul_f(c2d, st.ctm)
                bx0, by0, bx1, by1 = bounds_dev_rect(m_dev, x, y, w, h, target.w, target.h, surf_ox, surf_oy)
                if bx1 <= bx0 or by1 <= by0:
                    continue
                inv_m = _mat_inv_f(m_dev)
                iw, ih = img.w, img.h
                for py in range(by0 - surf_oy, by1 - surf_oy):
                    dy_dev = py + surf_oy + 0.5
                    for px in range(bx0 - surf_ox, bx1 - surf_ox):
                        dx_dev = px + surf_ox + 0.5
                        lx, ly = _mat_apply_f(inv_m, dx_dev, dy_dev)
                        # Transparent outside destination rectangle (§9)
                        if lx < x or lx >= x + w or ly < y or ly >= y + h:
                            continue
                        # Map local rect -> texel centers with clamp-to-edge bilinear (§9)
                        u = ((lx - x) / w) * iw - 0.5
                        v = ((ly - y) / h) * ih - 0.5
                        x0_i = int(math.floor(u))
                        y0_i = int(math.floor(v))
                        fx = u - x0_i
                        fy = v - y0_i
                        ix0 = max(0, min(iw - 1, x0_i))
                        ix1 = max(0, min(iw - 1, x0_i + 1))
                        iy0 = max(0, min(ih - 1, y0_i))
                        iy1 = max(0, min(ih - 1, y0_i + 1))
                        w00 = (1.0 - fx) * (1.0 - fy)
                        w10 = fx * (1.0 - fy)
                        w01 = (1.0 - fx) * fy
                        w11 = fx * fy
                        i00, i10, i01, i11 = iy0 * iw + ix0, iy0 * iw + ix1, iy1 * iw + ix0, iy1 * iw + ix1
                        sa = int(round(img.a[i00] * w00 + img.a[i10] * w10 + img.a[i01] * w01 + img.a[i11] * w11))
                        if sa <= 0:
                            continue
                        sr = int(round(img.r[i00] * w00 + img.r[i10] * w10 + img.r[i01] * w01 + img.r[i11] * w11))
                        sg = int(round(img.g[i00] * w00 + img.g[i10] * w10 + img.g[i01] * w01 + img.g[i11] * w11))
                        sb = int(round(img.b[i00] * w00 + img.b[i10] * w10 + img.b[i01] * w01 + img.b[i11] * w11))
                        di = py * target.w + px
                        m16 = op16
                        if cur_clip is not None:
                            m16 = (m16 * cur_clip[di] + 32767) // 65535
                            if not m16:
                                continue
                        target.blend_pixel(
                            di,
                            (sr * m16 + 32767) // 65535,
                            (sg * m16 + 32767) // 65535,
                            (sb * m16 + 32767) // 65535,
                            (sa * m16 + 32767) // 65535,
                            st.blend,
                        )

    exec_cmds(doc.commands, root_surf, _DrawState(), [], 0, 0, 0)
    return root_surf


def render_gvec_text(source: bytes, width: int, height: int, stretch: bool = False) -> LinearSurface:
    doc = parse_gvec_text(source)
    return render_gvec_doc(doc, width, height, stretch=stretch)


def render_gv2b(data: bytes, width: int, height: int, stretch: bool = False, pack_blobs=None) -> LinearSurface:
    doc = decode_gv2b(data)
    return render_gvec_doc(doc, width, height, stretch=stretch, pack_blobs=pack_blobs)
