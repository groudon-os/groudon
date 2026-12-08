#!/usr/bin/env python3
"""Conformance, Negative-Transactional & Full 90-Icon Corpus Test Suite for GVEC v1.

Verifies `user/lib/gfx/vector.asm` (+ `vector_rast.asm`, `vector_parse.asm`):
  1. Dual-arch (`sysv_x64`, `aapcs64`) `--no-simd --contracts` proof & clean builds.
  2. Built-in unit tests in `./build/vector_host_test`.
  3. Positive Spec 13 conformance tests with pixel-level PPM verification.
  4. Negative Spec 13 grammar/domain/limit & transactional rollback tests
     (asserting non-zero error AND 100% untouched destination surface bytes).
  5. Full 90-icon real corpus test against `assets/rayquaza/icons/icons.gvp`
     at 16px, 32px, and 64px (270 renders) + compressed `kind=3` GVP2 pack round-trip.

Python 3 stdlib only.
"""

from __future__ import annotations

import os
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KYOGRE = ROOT / ".kyogre-pinned" / "kyogre"
HOST_BIN = ROOT / "build" / "vector_host_test"
HOST_SRC = ROOT / "user" / "tests" / "vector_host_test.asm"
ICONS_GVP = ROOT / "assets" / "rayquaza" / "icons" / "icons.gvp"
ICONS_SRC = ROOT / "assets" / "rayquaza" / "icons" / "src"

TMP_ROOT = Path("/tmp/opencode") if Path("/tmp/opencode").is_dir() else Path(tempfile.gettempdir())


def run_cmd(cmd: list[str], *, check: bool = False) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True)
    if check and proc.returncode != 0:
        raise RuntimeError(
            f"Command failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc


def load_ppm_rgb(ppm_path: Path) -> tuple[int, int, bytes]:
    raw = ppm_path.read_bytes()
    if not raw.startswith(b"P6\n"):
        raise AssertionError(f"{ppm_path}: not a P6 PPM")
    p1 = raw.index(b"\n") + 1
    p2 = raw.index(b"\n", p1)
    w_s, h_s = raw[p1:p2].decode("ascii").split()
    w, h = int(w_s), int(h_s)
    p3 = raw.index(b"\n", p2 + 1) + 1
    rgb = raw[p3:]
    assert len(rgb) == w * h * 3, f"PPM size mismatch: {len(rgb)} != {w * h * 3}"
    return w, h, rgb


def px_rgb(rgb: bytes, w: int, x: int, y: int) -> tuple[int, int, int]:
    off = (y * w + x) * 3
    return (rgb[off], rgb[off + 1], rgb[off + 2])


def step_1_contracts_and_builds(work: Path) -> None:
    print("[1/5] Proving dual-arch contracts (--no-simd --target sysv_x64,aapcs64) & building...")
    check_asm = work / "check_vector_contracts.asm"
    check_asm.write_text(
        'import "std/enc/codec.asm" as codec\n'
        'import "std/compress/deflate.asm" as deflate\n'
        'import "std/gfx/png.asm" as png\n'
        'import "std/gfx/blit.asm" as blit\n'
        'import "user/lib/gfx/math.asm" as math\n'
        'import "user/lib/gfx/color.asm" as color\n'
        'import "user/lib/gfx/blur_shadow.asm" as effects\n'
        'import "user/lib/gfx/vector.asm" as vector\n'
        "org 0x100000\n"
        "emit codec.text\nemit deflate.text\nemit png.text\nemit blit.text\n"
        "emit math.text\nemit color.text\nemit effects.text\nemit vector.text\n"
        "align 8\n"
        "emit codec.rodata\nemit deflate.rodata\nemit png.rodata\n"
        "emit math.rodata\nemit color.rodata\nemit vector.rodata\n",
        encoding="utf-8",
    )
    r = run_cmd([str(KYOGRE), "check", "--no-simd", "--target", "sysv_x64,aapcs64", "--contracts", str(check_asm)], check=True)
    summaries = [ln for ln in r.stdout.splitlines() if "check summary:" in ln]
    assert len(summaries) == 2, f"Expected 2 target summaries, got: {summaries}"
    for s in summaries:
        assert "0 violated, 0 unproven, 0 findings" in s, f"Contract check not clean: {s}"
        print(f"      {s}")

    # Verify clean aarch64 binary emission as well as x86_64 host test binary
    arm64_bin = work / "vector_arm64.bin"
    run_cmd([str(KYOGRE), "build", "--target", "aapcs64", "--emit", "bin", "-o", str(arm64_bin), str(check_asm)], check=True)
    print(f"      aapcs64 build OK ({arm64_bin.stat().st_size:,} B)")

    (ROOT / "build").mkdir(exist_ok=True)
    run_cmd([str(KYOGRE), "build", "--target", "sysv_x64", "-o", str(HOST_BIN), str(HOST_SRC)], check=True)
    os.chmod(HOST_BIN, 0o755)
    print(f"      sysv_x64 host test built: {HOST_BIN} ({HOST_BIN.stat().st_size:,} B)")


def step_2_builtin_tests() -> None:
    print("[2/5] Running built-in unit tests in ./build/vector_host_test...")
    r = run_cmd([str(HOST_BIN)], check=True)
    for ln in r.stdout.splitlines():
        print(f"      {ln}")
    assert "ALL 6 GVEC BUILT-IN HOST TESTS PASSED" in r.stdout


def step_3_positive_conformance(work: Path) -> None:
    print("[3/5] Running positive Spec 13 conformance & pixel-accuracy checks...")
    f_gvec = work / "pos.gvec"
    f_ppm = work / "pos.ppm"

    # 3a. Squircle (n=4) vs circular roundrect (n=2): at corner diagonal (8.5, 8.5) of (0,0,64,64,r=32),
    # circular dist from (32,32) is sqrt(23.5^2+23.5^2)=33.23 > 32 (OUTSIDE roundrect),
    # superellipse n=4 norm is (23.5/32)^4 + (23.5/32)^4 = 0.581 < 1 (INSIDE squircle!)
    f_gvec.write_text("gvec 1\ncanvas 64 64\nfill #FFFFFF\nroundrect 0 0 64 64 32\n", encoding="utf-8")
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb_rr = load_ppm_rgb(f_ppm)
    assert px_rgb(rgb_rr, w, 8, 8) == (0, 0, 0), f"roundrect corner (8,8) should be outside, got {px_rgb(rgb_rr, w, 8, 8)}"

    f_gvec.write_text("gvec 1\ncanvas 64 64\nfill #FFFFFF\nsquircle 0 0 64 64 32\n", encoding="utf-8")
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb_sq = load_ppm_rgb(f_ppm)
    assert px_rgb(rgb_sq, w, 8, 8) == (255, 255, 255), f"squircle corner (8,8) should be inside, got {px_rgb(rgb_sq, w, 8, 8)}"
    assert px_rgb(rgb_sq, w, 1, 1) == (0, 0, 0), "squircle outer pixel (1,1) must remain transparent"

    # 3b. Hard gradient stop: equal offsets 0.5 -> last stop at exact offset wins, sharp jump at x=32!
    f_gvec.write_text(
        "gvec 1\ncanvas 64 64\n"
        "linear hard 0 0 64 0\n"
        "    stop 0 #FF0000\n"
        "    stop 0.5 #FF0000\n"
        "    stop 0.5 #0000FF\n"
        "    stop 1 #0000FF\n"
        "end\n"
        "fill @hard\nrect 0 0 64 64\n",
        encoding="utf-8",
    )
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb = load_ppm_rgb(f_ppm)
    assert px_rgb(rgb, w, 30, 32) == (255, 0, 0), f"left of hard stop should be red: {px_rgb(rgb, w, 30, 32)}"
    assert px_rgb(rgb, w, 33, 32) == (0, 0, 255), f"right of hard stop should be blue: {px_rgb(rgb, w, 33, 32)}"

    # 3c. Aspect-preserving centered fit (default) vs --stretch on 64x32 canvas into 64x64 target
    f_gvec.write_text("gvec 1\ncanvas 64 32\nfill #00FF00\nrect 0 0 64 32\n", encoding="utf-8")
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb = load_ppm_rgb(f_ppm)
    assert px_rgb(rgb, w, 32, 4) == (0, 0, 0), "top letterbox must be empty in default uniform fit"
    assert px_rgb(rgb, w, 32, 32) == (0, 255, 0), "center must be green in uniform fit"
    assert px_rgb(rgb, w, 32, 60) == (0, 0, 0), "bottom letterbox must be empty in default uniform fit"

    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--stretch", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb = load_ppm_rgb(f_ppm)
    assert px_rgb(rgb, w, 32, 4) == (0, 255, 0), "top must be green under --stretch"
    assert px_rgb(rgb, w, 32, 60) == (0, 255, 0), "bottom must be green under --stretch"

    # 3d. Blend screen: red (#FF0000) screen green (#00FF00) -> yellow (#FFFF00)
    f_gvec.write_text(
        "gvec 1\ncanvas 32 32\n"
        "fill #FF0000\nrect 0 0 32 32\n"
        "blend screen\n"
        "fill #00FF00\nrect 0 0 32 32\n",
        encoding="utf-8",
    )
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "32", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb = load_ppm_rgb(f_ppm)
    assert px_rgb(rgb, w, 16, 16) == (255, 255, 0), f"screen red+green should be yellow, got {px_rgb(rgb, w, 16, 16)}"

    # 3e. Nested clip intersection + CRLF line endings + comments + relative path commands (m l q c a z) + negative zero
    f_gvec.write_bytes(
        b"// leading comment\r\n"
        b"gvec 1 // inline comment\r\n"
        b"canvas 64 64\r\n"
        b"clip nonzero\r\n    m 8 8\r\n    l 32 0 0 32 -32 0\r\n    z\r\nend\r\n"
        b"clip nonzero\r\n    M 24 24\r\n    L 56 24 56 56 24 56\r\n    Z\r\nend\r\n"
        b"fill #AABBCC\r\nrect -0 -0.0 64 64\r\n"
        b"unclip\r\nunclip\r\n"
    )
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--validate-only"], check=True)
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--out-ppm", str(f_ppm)], check=True)
    w, h, rgb = load_ppm_rgb(f_ppm)
    # Intersection of [8..40]^2 and [24..56]^2 is [24..40]^2
    assert px_rgb(rgb, w, 32, 32) == (0xAA, 0xBB, 0xCC), "inside nested clip intersection must be painted"
    assert px_rgb(rgb, w, 16, 16) == (0, 0, 0), "outside second clip must be clipped"
    assert px_rgb(rgb, w, 48, 48) == (0, 0, 0), "outside first clip must be clipped"

    # 3f. Miter limit fallback to bevel + round/bevel joins + square cap + negative dash offset
    f_gvec.write_text(
        "gvec 1\ncanvas 64 64\n"
        "fill none\nstroke #FFFFFF\nwidth 4\n"
        "cap square\njoin miter\nmiter 1.5\n"
        "path\n    move 8 16\n    line 56 16\n    line 8 20\nend\n"
        "join round\ndash -4 6 6\n"
        "path\n    move 8 40\n    line 32 48\n    line 56 40\nend\n"
        "join bevel\ndash none\n"
        "path\n    move 8 56\n    line 32 50\n    line 56 56\nend\n",
        encoding="utf-8",
    )
    run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64", "--validate-only"], check=True)
    r = run_cmd([str(HOST_BIN), "--file", str(f_gvec), "--size", "64"], check=True)
    assert "OK nonzero=" in r.stdout

    # 3g. Missing icon in GVP2 pack returns non-zero error
    r = run_cmd([str(HOST_BIN), "--pack", str(ICONS_GVP), "--icon", "definitely-does-not-exist", "--size", "32"])
    assert r.returncode != 0, "Expected non-zero exit for missing GVP2 icon"

    print("      7/7 positive Spec 13 conformance checks PASSED")


def step_4_negative_and_transactional(work: Path) -> None:
    print("[4/5] Running negative Spec 13 grammar/domain/limit & transactional rollback tests...")
    prefix = "gvec 1\ncanvas 32 32\nfill #FF0000\nrect 0 0 32 32\n"
    cases: list[tuple[str, bytes]] = [
        ("utf8_bom", b"\xEF\xBB\xBFgvec 1\ncanvas 16 16\n"),
        ("invalid_utf8", b"gvec 1\ncanvas 16 16\n// \xff\xfe bad\n"),
        ("bare_cr", b"gvec 1\rcanvas 16 16\n"),
        ("wrong_version", b"gvec 2\ncanvas 16 16\n"),
        ("missing_canvas", b"gvec 1\nrect 0 0 10 10\n"),
        ("zero_canvas", b"gvec 1\ncanvas 0 16\n"),
        ("oversize_canvas", b"gvec 1\ncanvas 65537 16\n"),
        ("unknown_command", (prefix + "bogus_cmd 1 2 3\n").encode()),
        ("comment_mid_token", (prefix + "fill #FFFFFF//bad\n").encode()),
        ("scientific_notation", (prefix + "rect 0 0 1e2 10\n").encode()),
        ("leading_plus", (prefix + "rect +1 0 10 10\n").encode()),
        ("leading_dot", (prefix + "rect .5 0 10 10\n").encode()),
        ("trailing_dot", (prefix + "rect 5. 0 10 10\n").encode()),
        ("too_many_frac_digits", (prefix + "rect 0 0 1.1234567 10\n").encode()),
        ("coord_out_of_range", (prefix + "rect 0 0 2000000 10\n").encode()),
        ("transformed_out_of_range", (prefix + "scale 1000 1000\nrect 0 0 2000 2000\n").encode()),
        ("singular_matrix", (prefix + "matrix 1 2 2 4 0 0\n").encode()),
        ("zero_scale", (prefix + "scale 0 1\n").encode()),
        ("ctm_coeff_limit", (prefix + "scale 4097 1\n").encode()),
        ("unbalanced_push", (prefix + "push\nrect 0 0 8 8\n").encode()),
        ("unmatched_pop", (prefix + "pop\n").encode()),
        ("unclosed_clip_in_push", (prefix + "push\nclip nonzero\nmove 0 0\nline 8 0\nline 8 8\nclose\nend\npop\n").encode()),
        ("unclip_cross_push", (prefix + "clip nonzero\nmove 0 0\nline 8 0\nline 8 8\nclose\nend\npush\nunclip\npop\n").encode()),
        ("unterminated_path", (prefix + "path\nmove 0 0\nline 10 10\n").encode()),
        ("empty_path", (prefix + "path\nend\n").encode()),
        ("path_without_move", (prefix + "path\nline 10 10\nend\n").encode()),
        ("path_after_close_no_move", (prefix + "path\nmove 0 0\nline 10 0\nclose\nline 5 5\nend\n").encode()),
        ("negative_arc_radius", (prefix + "path\nmove 0 0\narc -5 5 0 0 1 10 10\nend\n").encode()),
        ("bad_arc_flag", (prefix + "path\nmove 0 0\narc 5 5 0 0.0 1 10 10\nend\n").encode()),
        ("negative_rect_dim", (prefix + "rect 0 0 -10 10\n").encode()),
        ("roundrect_radius_too_big", (prefix + "roundrect 0 0 10 10 6\n").encode()),
        ("opacity_over_1", (prefix + "opacity 1.5\n").encode()),
        ("width_zero", (prefix + "width 0\n").encode()),
        ("miter_lt_1", (prefix + "miter 0.5\n").encode()),
        ("odd_dash_count", (prefix + "dash 0 4 4 4\n").encode()),
        ("nonpos_dash_len", (prefix + "dash 0 4 0\n").encode()),
        ("unsorted_stops", b"gvec 1\ncanvas 16 16\nlinear g 0 0 16 0\nstop 0 #000000\nstop 0.8 #888888\nstop 0.4 #FFFFFF\nstop 1 #FFFFFF\nend\n"),
        ("stops_bad_start", b"gvec 1\ncanvas 16 16\nlinear g 0 0 16 0\nstop 0.1 #000000\nstop 1 #FFFFFF\nend\n"),
        ("stops_bad_end", b"gvec 1\ncanvas 16 16\nlinear g 0 0 16 0\nstop 0 #000000\nstop 0.9 #FFFFFF\nend\n"),
        ("stops_too_few", b"gvec 1\ncanvas 16 16\nlinear g 0 0 16 0\nstop 0 #000000\nend\n"),
        ("space_srgb_not_first", b"gvec 1\ncanvas 16 16\nlinear g 0 0 16 0\nstop 0 #000000\nspace srgb\nstop 1 #FFFFFF\nend\n"),
        ("radial_zero_r", b"gvec 1\ncanvas 16 16\nradial g 8 8 0\nstop 0 #000000\nstop 1 #FFFFFF\nend\n"),
        ("grad_inside_push", b"gvec 1\ncanvas 16 16\npush\nlinear g 0 0 16 0\nstop 0 #000000\nstop 1 #FFFFFF\nend\npop\n"),
        ("duplicate_name", b"gvec 1\ncanvas 16 16\nlinear dup 0 0 16 0\nstop 0 #000000\nstop 1 #FFFFFF\nend\ndefine dup\nrect 0 0 4 4\nend\n"),
        ("undefined_ref", (prefix + "fill @missing\n").encode()),
        ("forward_ref", b"gvec 1\ncanvas 16 16\ndraw @later\ndefine later\nrect 0 0 8 8\nend\n"),
        ("wrong_ref_kind", b"gvec 1\ncanvas 16 16\nlinear g 0 0 16 0\nstop 0 #000000\nstop 1 #FFFFFF\nend\ndraw @g\n"),
        ("self_recursion", b"gvec 1\ncanvas 16 16\ndefine loop\n    draw @loop\nend\n"),
        ("nesting_depth_33", (prefix + ("push\n" * 33) + ("pop\n" * 33)).encode()),
        ("mask_missing_content", (prefix + "mask 0 0 16 16\nrect 0 0 8 8\nend\n").encode()),
        ("blur_exceeds_128", (prefix + "scale 10 10\nblur 20\nrect 0 0 2 2\n").encode()),
    ]

    f_neg = work / "neg.gvec"
    for name, payload in cases:
        f_neg.write_bytes(payload)
        # 1. Check validate() rejects (note: blur_exceeds_128 is a device-scale render limit)
        if name != "blur_exceeds_128":
            rv = run_cmd([str(HOST_BIN), "--file", str(f_neg), "--validate-only"])
            if rv.returncode == 0:
                raise AssertionError(f"Negative test {name!r} unexpectedly PASSED validate()!")

        # 2. Check render() rejects AND leaves destination surface 100% untouched (--check-tx)!
        rr = run_cmd([str(HOST_BIN), "--file", str(f_neg), "--size", "32", "--check-tx"])
        if rr.returncode == 0:
            raise AssertionError(f"Negative test {name!r} unexpectedly PASSED render()!")
        if rr.returncode == 99 or "TX_CORRUPTED" in rr.stdout:
            raise AssertionError(f"TRANSACTIONAL VIOLATION in {name!r}: destination surface was modified on error!")

    print(f"      {len(cases)}/{len(cases)} negative grammar/domain/limit & transactional rollback tests PASSED (0 surface bytes modified)")


def parse_gvp2_entries(gvp_path: Path) -> list[tuple[str, int, int, int]]:
    data = gvp_path.read_bytes()
    magic, ver, flags, count, soff, slen, poff, tbytes, crc = struct.unpack_from("<4sHHIIIIII", data, 0)
    assert magic == b"GVP2" and ver == 1
    out = []
    for i in range(count):
        noff, nlen, kind, eflags, p_off, p_len, raw_len, nominal, res = struct.unpack_from(
            "<IHBBIIIHH", data, 32 + i * 24
        )
        name = data[soff + noff : soff + noff + nlen].decode("ascii")
        out.append((name, kind, eflags, nominal))
    return out


def step_5_full_icon_corpus(work: Path) -> None:
    entries = parse_gvp2_entries(ICONS_GVP)
    assert len(entries) >= 90, f"Expected >= 90 icons in {ICONS_GVP}, got {len(entries)}"
    sym_cnt = sum(1 for _, _, f, _ in entries if f & 1)
    col_cnt = sum(1 for _, _, f, _ in entries if f & 2)
    def_cnt = sum(1 for _, k, _, _ in entries if k == 3)
    raw_cnt = sum(1 for _, k, _, _ in entries if k == 1)
    print(
        f"[5/5] Running full {len(entries)}-icon real corpus test "
        f"({sym_cnt} symbolic + {col_cnt} color; {raw_cnt} raw + {def_cnt} deflate) at 16px, 32px, 64px..."
    )

    # Validate all raw .gvec source files present under assets/rayquaza/icons/src/
    src_files = sorted(ICONS_SRC.rglob("*.gvec"))
    for src_path in src_files:
        rv = run_cmd([str(HOST_BIN), "--file", str(src_path), "--validate-only"])
        if rv.returncode != 0:
            raise AssertionError(f"vector.validate failed on {src_path}: {rv.stdout} {rv.stderr}")

    # Render EVERY SINGLE ONE of the icons in icons.gvp at 16px, 32px, and 64px!
    total_renders = 0
    for sz in (16, 32, 64):
        for name, kind, eflags, nominal in entries:
            tint = "FF3689E6" if (eflags & 1) else "FF000000"
            r = run_cmd([str(HOST_BIN), "--pack", str(ICONS_GVP), "--icon", name, "--size", str(sz), "--tint", tint])
            if r.returncode != 0:
                raise AssertionError(f"Render failed for {name}@{sz}px (kind={kind}): rc={r.returncode} out={r.stdout!r}")
            if not r.stdout.startswith("OK nonzero="):
                raise AssertionError(f"Unexpected output for {name}@{sz}px: {r.stdout!r}")
            nz = int(r.stdout.split("=", 1)[1].strip())
            if nz <= 0:
                raise AssertionError(f"Icon {name}@{sz}px rendered ZERO non-transparent pixels!")
            total_renders += 1

    print(
        f"      {len(src_files)}/{len(src_files)} .gvec sources validated; "
        f"{len(entries)}/{len(entries)} GVP2 icons rendered at 16px/32px/64px "
        f"({total_renders}/{total_renders} non-empty renders, {sym_cnt} symbolic tinted + {col_cnt} full-color)"
    )

    # If icons.gvp had no compressed kind=3 entries, also test a compressed pack explicitly
    if def_cnt == 0:
        comp_gvp = work / "icons_compressed.gvp"
        run_cmd([sys.executable, str(ROOT / "tools" / "mkicons.py"), "--compress", "-o", str(comp_gvp)], check=True)
        comp_entries = parse_gvp2_entries(comp_gvp)
        deflated = [name for name, kind, _, _ in comp_entries if kind == 3]
        assert len(deflated) > 0, "Expected compressed kind=3 entries in compressed GVP2 pack"
        for name in deflated:
            r = run_cmd([str(HOST_BIN), "--pack", str(comp_gvp), "--icon", name, "--size", "32", "--tint", "FF3689E6"])
            if r.returncode != 0:
                raise AssertionError(f"Compressed kind=3 render failed for {name}: rc={r.returncode} out={r.stdout!r}")
            nz = int(r.stdout.split("=", 1)[1].strip())
            assert nz > 0, f"Compressed kind=3 icon {name} rendered 0 pixels!"
        print(f"      Compressed GVP2 (kind=3 RFC1951 deflate): {len(deflated)}/{len(deflated)} compressed icons inflated & rendered cleanly!")


def main() -> int:
    work = Path(tempfile.mkdtemp(prefix="gvec_test_", dir=str(TMP_ROOT)))
    try:
        step_1_contracts_and_builds(work)
        step_2_builtin_tests()
        step_3_positive_conformance(work)
        step_4_negative_and_transactional(work)
        step_5_full_icon_corpus(work)
        print("\n=== ALL GVEC v1 CONFORMANCE, TRANSACTIONAL & FULL ICON CORPUS TESTS PASSED ===")
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
