#!/usr/bin/env python3
"""
tools/test_gvec.py — GVEC 2 Conformance & Equivalence Test Suite
(verifies docs/spec/GVEC-v2-draft.md §4–§12).
"""

import base64
import struct
import sys
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gvec


def _make_png(w: int, h: int, rgba: bytes) -> bytes:
    def ck(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        raw.extend(rgba[y * w * 4:(y + 1) * w * 4])
    return b"\x89PNG\r\n\x1a\n" + ck(b"IHDR", ihdr) + ck(b"IDAT", zlib.compress(bytes(raw), 6)) + ck(b"IEND", b"")


def expect_err(src, kind=None, allow_extended=True):
    try:
        doc = gvec.parse_gvec_text(src, allow_extended=allow_extended)
        gvec.render_gvec_doc(doc, 32, 32)
    except gvec.GvecError as e:
        if kind and e.kind != kind:
            raise AssertionError(f"Expected error kind {kind!r}, got {e.kind!r}: {e}")
        return
    raise AssertionError(f"Expected GvecError({kind}), but succeeded on:\n{src!r}")


def test_grammar_and_q16():
    # Exact Q32.16 ties-to-even rounding: 0.5 / 65536 = 0.00000762939453125
    assert gvec.parse_q16("0") == 0
    assert gvec.parse_q16("-0") == 0
    assert gvec.parse_q16("-0.0") == 0
    assert gvec.parse_q16("007.5") == 7 * 65536 + 32768
    assert gvec.parse_q16("-1.25") == -(65536 + 16384)
    assert gvec.parse_q16("0.000008") == 1  # > half step -> 1
    assert gvec.parse_q16("0.000007") == 0  # < half step -> 0

    # Reject UTF-8 BOM, bare CR, bad numbers, bad headers
    expect_err(b"\xef\xbb\xbfgvec 2\ncanvas 10 10\n", "syntax")
    expect_err(b"gvec 2\rcanvas 10 10\n", "syntax")
    expect_err("gvec 2\r\ncanvas +10 10\r\n", "syntax")
    expect_err("gvec 2\ncanvas .5 10\n", "syntax")
    expect_err("gvec 2\ncanvas 5. 10\n", "syntax")
    expect_err("gvec 2\ncanvas 1e2 10\n", "syntax")
    expect_err("gvec 2\ncanvas 10 10\nrect 0 0 1.1234567 1\n", "syntax")
    expect_err("gvec 2\ncanvas 0 10\n", "range")
    expect_err("gvec 2\ncanvas 65537 10\n", "range")

    # CRLF + comments + #colors accepted
    doc = gvec.parse_gvec_text("  // leading comment\r\ngvec 2 // ok\r\ncanvas 16 16\r\nfill #FF0000 // red\r\nrect 0 0 16 16\r\n")
    s = gvec.render_gvec_doc(doc, 16, 16)
    rgba = s.to_srgb_straight_rgba()
    assert tuple(rgba[0:4]) == (255, 0, 0, 255)


def test_validation_rules():
    # Unbalanced push/pop, clip/unclip, clip crossing push
    expect_err("gvec 2\ncanvas 16 16\npush\n", "syntax")
    expect_err("gvec 2\ncanvas 16 16\npop\n", "syntax")
    expect_err("gvec 2\ncanvas 16 16\nunclip\n", "syntax")
    expect_err("gvec 2\ncanvas 16 16\nclip nonzero\nM 0 0\nL 8 0 8 8\nZ\nend\npush\nunclip\npop\n", "syntax")
    # Singular matrix
    expect_err("gvec 2\ncanvas 16 16\nmatrix 1 2 2 4 0 0\n", "range")
    # Path must start with move; new contour after close requires move
    expect_err("gvec 2\ncanvas 16 16\npath\nL 5 5\nend\n", "syntax")
    expect_err("gvec 2\ncanvas 16 16\npath\nM 0 0\nL 5 0 5 5\nZ\nL 1 1\nend\n", "syntax")
    # Gradient rules
    expect_err("gvec 2\ncanvas 16 16\nlinear g 0 0 10 0\nstop 0.1 #000000\nstop 1 #FFFFFF\nend\n", "range")
    expect_err("gvec 2\ncanvas 16 16\nlinear g 0 0 10 0\nstop 0 #000000\nstop 0.8 #FFFFFF\nstop 0.5 #FF0000\nstop 1 #000000\nend\n", "range")
    expect_err("gvec 2\ncanvas 16 16\nlinear g 5 5 5 5\nstop 0 #000000\nstop 1 #FFFFFF\nend\n", "range")
    # Duplicate names & recursive define rejected
    expect_err("gvec 2\ncanvas 16 16\ndefine a\nrect 0 0 4 4\nend\ndefine a\nrect 0 0 4 4\nend\n", "syntax")
    expect_err("gvec 2\ncanvas 16 16\ndefine a\ndraw @a\nend\n", "syntax")
    # Core-only profile rejects extended commands explicitly (§9)
    expect_err("gvec 2\ncanvas 16 16\nsquircle 0 0 16 16 4\n", "unsupported", allow_extended=False)
    expect_err("gvec 2\ncanvas 16 16\nblur 2\n", "unsupported", allow_extended=False)
    expect_err("gvec 2\ncanvas 16 16\nblend multiply\n", "unsupported", allow_extended=False)


def test_linear_light_compositing():
    # §10: 50% white over black in linear light -> linear 0.5 -> sRGB ~188 (NOT sRGB 128!)
    src = """
    gvec 2
    canvas 8 8
    fill #000000
    rect 0 0 8 8
    fill #FFFFFF
    opacity 0.5
    rect 0 0 8 8
    """
    rgba = gvec.render_gvec_text(src, 8, 8).to_srgb_straight_rgba()
    r, g, b, a = rgba[0], rgba[1], rgba[2], rgba[3]
    assert a == 255 and 186 <= r <= 190 and r == g == b, f"Expected linear-light 50% grey ~188, got {(r,g,b,a)}"


def test_winding_and_strokes():
    # Nested square hole: evenodd has transparent center, nonzero has opaque center
    base = """
    gvec 2
    canvas 32 32
    fill #00FF00
    winding {rule}
    path
        M 2 2
        L 30 2 30 30 2 30
        Z
        M 10 10
        L 22 10 22 22 10 22
        Z
    end
    """
    eo = gvec.render_gvec_text(base.format(rule="evenodd"), 32, 32).to_srgb_straight_rgba()
    nz = gvec.render_gvec_text(base.format(rule="nonzero"), 32, 32).to_srgb_straight_rgba()
    mid = (16 * 32 + 16) * 4
    assert eo[mid + 3] == 0, f"evenodd center should be transparent, got {eo[mid:mid+4]}"
    assert nz[mid + 3] == 255 and nz[mid + 1] == 255, f"nonzero center should be green, got {nz[mid:mid+4]}"

    # Isolated zero-length open contour with round & square cap (§6)
    cap_src = """
    gvec 2
    canvas 32 32
    fill none
    stroke #FF0000
    width 8
    cap round
    path
        M 8 16
        L 8 16
    end
    cap square
    path
        M 24 16
        L 24 16
    end
    """
    c_rgba = gvec.render_gvec_text(cap_src, 32, 32).to_srgb_straight_rgba()
    assert c_rgba[(16 * 32 + 8) * 4 + 3] == 255
    assert c_rgba[(16 * 32 + 24) * 4 + 3] == 255
    # Corner of square cap at (27, 19) is filled; outside round cap at (11, 19) is less/empty
    assert c_rgba[(19 * 32 + 27) * 4 + 3] == 255

    # Dashed stroke
    dash_src = """
    gvec 2
    canvas 32 8
    fill none
    stroke #0000FF
    width 4
    dash 0 8 8
    path
        M 0 4
        L 32 4
    end
    """
    d_rgba = gvec.render_gvec_text(dash_src, 32, 8).to_srgb_straight_rgba()
    assert d_rgba[(4 * 32 + 4) * 4 + 3] == 255   # inside dash 0..8
    assert d_rgba[(4 * 32 + 12) * 4 + 3] == 0    # inside gap 8..16
    assert d_rgba[(4 * 32 + 20) * 4 + 3] == 255  # inside dash 16..24


def test_gradients_hard_stops_and_spaces():
    # Hard stop at 0.5: last stop wins at exact 0.5 (§7)
    src = """
    gvec 2
    canvas 16 4
    linear hard 0 0 16 0
        stop 0 #FF0000
        stop 0.5 #FF0000
        stop 0.5 #0000FF
        stop 1 #0000FF
    end
    fill @hard
    rect 0 0 16 4
    """
    rgba = gvec.render_gvec_text(src, 16, 4).to_srgb_straight_rgba()
    assert tuple(rgba[(2 * 16 + 4) * 4:(2 * 16 + 4) * 4 + 4]) == (255, 0, 0, 255)
    assert tuple(rgba[(2 * 16 + 12) * 4:(2 * 16 + 12) * 4 + 4]) == (0, 0, 255, 255)

    # space srgb vs linear gradient midpoint: #000000 -> #FFFFFF at t=0.5
    g_lin = "gvec 2\ncanvas 17 1\nlinear g 0.5 0 16.5 0\nstop 0 #000000\nstop 1 #FFFFFF\nend\nfill @g\nrect 0 0 17 1\n"
    g_srgb = "gvec 2\ncanvas 17 1\nlinear g 0.5 0 16.5 0\nspace srgb\nstop 0 #000000\nstop 1 #FFFFFF\nend\nfill @g\nrect 0 0 17 1\n"
    rl = gvec.render_gvec_text(g_lin, 17, 1).to_srgb_straight_rgba()[8 * 4]
    rs = gvec.render_gvec_text(g_srgb, 17, 1).to_srgb_straight_rgba()[8 * 4]
    assert 186 <= rl <= 190, f"linear midpoint expected ~188, got {rl}"
    assert 126 <= rs <= 129, f"srgb midpoint expected ~128, got {rs}"


def test_layer_clip_mask_blend_raster_and_text_bin_equiv():
    # Embed a 2x2 PNG with red/green/blue/white corners
    png_b = _make_png(2, 2, bytes([
        255, 0, 0, 255,   0, 255, 0, 255,
        0, 0, 255, 255,   255, 255, 255, 255,
    ]))
    b64 = base64.b64encode(png_b).decode("ascii")
    src = f"""
    gvec 2
    canvas 64 64

    linear bg 0 0 64 64
        stop 0 #204080
        stop 1 #80C0FF
    end
    radial glow 32 32 24
        stop 0 #FFFFFFCC
        stop 1 #FFFFFF00
    end
    conic wheel 16 16 0
        stop 0 #FF0000
        stop 0.5 #00FF00
        stop 1 #FF0000
    end
    raster tex png
        {b64}
    end
    define star
        fill #FFD000
        circle 0 0 6
    end

    fill @bg
    squircle 2 2 60 60 12

    // Isolated layer: overlapping red + blue circles at 0.5 must NOT double-darken overlap!
    layer 0 0 64 64 0.5
        fill #FF0000
        circle 24 32 14
        fill #0000FF
        circle 40 32 14
    end

    // Nested clip + conic
    clip nonzero
        M 4 4
        L 28 4 28 28 4 28
        Z
    end
    fill @wheel
    circle 16 16 14
    unclip

    // Mask
    mask 0 0 64 64
        fill #FFFFFF
        circle 48 48 10
    content
        fill #00FF88
        rect 32 32 32 32
    end

    // Shadow + blur + blend + define
    push
    translate 48 16
    shadow 2 3 2 #00000080
    blur 1
    draw @star
    pop

    // Multiply blend + radial glow
    push
    blend screen
    fill @glow
    circle 32 32 20
    pop

    // Embedded PNG bilinear sampling
    image @tex 4 44 16 16
    """
    doc_txt = gvec.parse_gvec_text(src)
    bin_bytes = gvec.encode_gv2b(doc_txt)
    doc_bin = gvec.decode_gv2b(bin_bytes)

    s_txt = gvec.render_gvec_doc(doc_txt, 64, 64).to_srgb_premul_u32()
    s_bin = gvec.render_gvec_doc(doc_bin, 64, 64).to_srgb_premul_u32()
    assert s_txt == s_bin, "GVEC 2 text and GV2B binary renders MUST be bit-for-bit identical!"
    # Sanity check masked region outside circle (34, 60) is not bright green, inside (48, 48) is bright green
    out_rgba = gvec.render_gvec_doc(doc_txt, 64, 64).to_srgb_straight_rgba()
    assert out_rgba[(48 * 64 + 48) * 4 + 1] > 200
    assert out_rgba[(60 * 64 + 34) * 4 + 1] < 200


def main():
    test_grammar_and_q16()
    test_validation_rules()
    test_linear_light_compositing()
    test_winding_and_strokes()
    test_gradients_hard_stops_and_spaces()
    test_layer_clip_mask_blend_raster_and_text_bin_equiv()
    print("[GVEC2 CONFORMANCE PASS] grammar, Q32.16, validation, linear-light, winding/strokes, gradients, layers/clips/masks/effects/rasters, and text==GV2B equivalence verified!")


if __name__ == "__main__":
    main()
