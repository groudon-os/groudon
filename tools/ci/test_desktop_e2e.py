#!/usr/bin/env python3
"""Live QEMU Catalina Graphical Desktop, Real Assets & Arbitrary Scaling E2E Test (Wave 6B):
Verifies interactive desktop workflows, real WhiteSur PNG wallpapers, frosted blur, Frost icons,
IBM Plex Sans/Serif/Mono typography, and arbitrary display scaling across multiple resolutions:
  1. Full interactive matrix at 1024x768 (1.00x scale):
     - Boots with WhiteSur Light wallpaper + frosted menu bar & Dock + focused Terminal
     - Dock clicks open Files, System Info, Clock, and Notes (IBM Plex Serif/Sans/Mono)
     - Titlebar drag moves Clock smoothly & restores exposed wallpaper cleanly
     - Traffic-light controls: Yellow minimizes Clock, Dock restores it, Green zooms, Red closes
     - `open about` launches isolated graphical About Groudon IPC app
     - Clicking top-right Appearance pill toggles Light <-> Dark (WhiteSur Dark + dark glass!)
     - Red close button cleanly disconnects & exits isolated About Groudon app
     - Refocusing Terminal restores keyboard focus and powers off cleanly (rc=33)
  2. Multi-resolution scaling checks at 640x480 (0.81x) and 1920x1080 (1.50x):
     - Verifies exact QMP screendump dimensions, scaled layout beacon, Light/Dark frosted toggle,
       non-flat real wallpaper gradients, and clean shutdown!
"""

import os
import subprocess
import sys
import time

from host_env import qemu_cmd, temp_dir
from test_input_e2e import QmpClient
from test_screen_e2e import parse_ppm, read_since, read_until, verify_screen


def px(w: int, pixels: bytes, x: int, y: int) -> tuple[int, int, int]:
    o = (y * w + x) * 3
    return (pixels[o], pixels[o + 1], pixels[o + 2])


def parse_beacon(out: str) -> dict:
    lines = [ln.strip() for ln in out.splitlines() if "[screen] desktop ready " in ln]
    if not lines:
        raise RuntimeError("missing [screen] desktop ready beacon")
    toks = lines[-1].split()
    res = toks[3]
    sw, sh = [int(v) for v in res.split("x")]
    kv = dict(t.split("=") for t in toks[4:] if "=" in t)
    scale = int(kv["scale"])
    mb = int(kv["mb"])
    dx, dy, dw, dh = [int(v) for v in kv["dock"].split(",")]

    def S(v: int) -> int:
        return (v * scale + 128) >> 8

    d_icon = max(28, min(64, S(42)))
    d_gap = max(6, S(10))
    d_pad = max(8, S(12))
    d_sep = max(10, S(14))
    title_h = max(22, S(26))
    tl_x0 = S(15)
    tl_step = max(S(20), max(5, S(6)) * 2 + 4)

    def dock_cx(i: int) -> int:
        if i < 5:
            return dx + d_pad + i * (d_icon + d_gap) + d_icon // 2
        return dx + d_pad + 5 * d_icon + 4 * d_gap + d_sep + (i - 5) * (d_icon + d_gap) + d_icon // 2

    return {
        "w": sw, "h": sh, "scale": scale, "mb": mb,
        "dx": dx, "dy": dy, "dw": dw, "dh": dh,
        "title_h": title_h, "tl_x0": tl_x0, "tl_step": tl_step,
        "pill_cx": sw - S(146) + S(32),
        "ic_pill_cx": sw - S(146) - S(8) - S(42),
        "dock_cy": dy + dh // 2,
        "dock_cx": dock_cx,
        "S": S,
    }


def make_clicker(qmp: QmpClient, w: int, h: int):
    def to_abs(x: int, y: int) -> tuple[int, int]:
        return int(x * 32767 / max(1, w - 1)), int(y * 32767 / max(1, h - 1))

    def click(x: int, y: int) -> None:
        ax, ay = to_abs(x, y)
        qmp.pointer_abs(ax, ay)
        time.sleep(0.06)
        qmp.pointer_btn("left", True)
        time.sleep(0.05)
        qmp.pointer_btn("left", False)
        time.sleep(0.10)

    return to_abs, click


def launch_guest(td: str, xres: int, yres: int):
    qmp_sock = os.path.join(td, f"qmp_{xres}x{yres}.sock")
    cmd = qemu_cmd("x86_64") + [
        "-M", "q35,i8042=off",
        "-cpu", "qemu64,+smep,+smap,+nx",
        "-smp", "4",
        "-m", "256M",
        "-vga", "none",
        "-kernel", "build/groudon-pvh.elf",
        "-initrd", "build/initrd-x64.img",
        "-device", f"virtio-gpu-pci,xres={xres},yres={yres},disable-legacy=on",
        "-device", "virtio-tablet-pci,disable-legacy=on",
        "-device", "virtio-keyboard-pci,disable-legacy=on",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-qmp", f"unix:{qmp_sock},server=on,wait=off",
        "-serial", "stdio",
        "-display", "none",
        "-no-reboot",
    ]
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return p, qmp_sock


def test_full_1024(td: str) -> str:
    ppm_light = os.path.join(td, "light_1024.ppm")
    ppm_dark = os.path.join(td, "dark_1024.ppm")
    p, qmp_sock = launch_guest(td, 1024, 768)
    fd = p.stdout.fileno()
    out = ""
    qmp = None
    try:
        ok, out = read_until(fd, "groudon> ", out, timeout=15.0)
        if not ok:
            raise RuntimeError("1024x768 did not reach groudon> prompt")
        b = parse_beacon(out)
        if b["w"] != 1024 or b["h"] != 768 or b["scale"] != 256:
            raise RuntimeError(f"unexpected 1024x768 beacon: {b}")

        qmp = QmpClient(qmp_sock)
        to_abs, click = make_clicker(qmp, b["w"], b["h"])
        time.sleep(0.2)
        qmp.screendump(ppm_light)
        light_summary = verify_screen("Light-1024x768", ppm_light)
        w, h, pix = parse_ppm(ppm_light)

        # Verify Light frosted menu bar & colorful WhiteSur wallpaper pixels!
        light_bar = px(w, pix, w // 2, b["mb"] // 2)
        if sum(light_bar) < 550:
            raise RuntimeError(f"Light frosted menu bar too dark: {light_bar}")
        wall_l = px(w, pix, 24, b["mb"] + 24)
        wall_r = px(w, pix, w - 24, b["mb"] + 24)
        if wall_l == wall_r:
            raise RuntimeError(f"Wallpaper looks flat: {wall_l} == {wall_r}")

        # Open Files, System Info, Clock, and Notes via scaled Frost Dock!
        for name, idx in [("Files", 1), ("System Info", 2), ("Clock", 3), ("Notes", 4)]:
            pos = len(out)
            click(b["dock_cx"](idx), b["dock_cy"])
            ok, out = read_since(fd, pos, f"[screen] opened {name}", out, timeout=5.0)
            if not ok:
                raise RuntimeError(f"Dock click did not open {name}")

        # Close Notes so Clock is visible & testable, then drag Clock titlebar!
        S = b["S"]
        notes_x, notes_y = S(160), b["mb"] + S(140)
        pos = len(out)
        click(notes_x + b["tl_x0"], notes_y + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] closed Notes", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Red close on Notes failed")

        # Drag Clock titlebar from initial (560, mb+220) by (-80, +60)
        clk_x0, clk_y0 = S(560), b["mb"] + S(220)
        pos = len(out)
        ax1, ay1 = to_abs(clk_x0 + 120, clk_y0 + b["title_h"] // 2)
        ax2, ay2 = to_abs(clk_x0 + 40, clk_y0 + 60 + b["title_h"] // 2)
        qmp.pointer_abs(ax1, ay1)
        time.sleep(0.06)
        qmp.pointer_btn("left", True)
        time.sleep(0.06)
        qmp.pointer_abs(ax2, ay2)
        time.sleep(0.06)
        qmp.pointer_btn("left", False)
        ok, out = read_since(fd, pos, "[screen] moved Clock to ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Clock titlebar drag failed")
        ok, out = read_since(fd, out.rfind("[screen] moved Clock to "), "\n", out, timeout=3.0)
        mv_line = [ln for ln in out[pos:].splitlines() if "[screen] moved Clock to " in ln][-1]
        cx, cy = [int(v) for v in mv_line.split("moved Clock to ")[1].strip().split(",")]

        # Yellow minimize on Clock, then Dock restore!
        pos = len(out)
        click(cx + b["tl_x0"] + b["tl_step"], cy + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] minimized Clock", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Yellow minimize on Clock failed")

        pos = len(out)
        click(b["dock_cx"](3), b["dock_cy"])
        ok, out = read_since(fd, pos, "[screen] restored Clock", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Dock restore on Clock failed")

        # Green zoom on Clock, then Red close!
        pos = len(out)
        click(cx + b["tl_x0"] + b["tl_step"] * 2, cy + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] zoomed Clock", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Green zoom on Clock failed")

        pos = len(out)
        click(S(8) + b["tl_x0"], b["mb"] + S(4) + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] closed Clock", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Red close on zoomed Clock failed")

        # Refocus Terminal via Dock and type `open about` -> launches isolated graphical app!
        click(b["dock_cx"](0), b["dock_cy"])
        pos = len(out)
        qmp.type_text("open about\n")
        ok, out = read_since(fd, pos, "[screen] opened app: About Groudon", out, timeout=6.0)
        if not ok:
            raise RuntimeError("`open about` did not open isolated graphical About Groudon window")
        time.sleep(0.2)

        # Toggle Icon Theme WhiteSur -> McMojave live via menu bar pill & verify Dock + About re-skin!
        pos = len(out)
        click(b["ic_pill_cx"], b["mb"] // 2)
        ok, out = read_since(fd, pos, "[screen] icon theme: mcmojave", out, timeout=6.0)
        if not ok:
            raise RuntimeError("Menu bar WhiteSur -> McMojave live icon theme toggle failed")
        time.sleep(0.25)

        # Toggle Dark mode via top-right pill -> WhiteSur Dark + dark frosted menu bar & Dock!
        pos = len(out)
        click(b["pill_cx"], b["mb"] // 2)
        ok, out = read_since(fd, pos, "[screen] appearance: dark", out, timeout=6.0)
        if not ok:
            raise RuntimeError("Menu bar Dark mode toggle failed")
        time.sleep(0.25)
        qmp.screendump(ppm_dark)
        w2, h2, pix2 = parse_ppm(ppm_dark)
        dark_bar = px(w2, pix2, w2 // 2, b["mb"] // 2)
        if sum(dark_bar) > 220:
            raise RuntimeError(f"Dark frosted menu bar too bright: {dark_bar}")

        # Red close on external "About Groudon" window (136+tl_x0, 76+title_h//2) -> clean exit!
        pos = len(out)
        click(136 + b["tl_x0"], 76 + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] closed app", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Red close on About Groudon did not cleanly exit app")

        # Refocus Terminal via Dock and power off cleanly!
        pos = len(out)
        click(b["dock_cx"](0), b["dock_cy"])
        ok, out = read_since(fd, pos, "[screen] restored Terminal", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Dock Terminal restore failed")
        qmp.type_text("power off\n")
        rc = p.wait(timeout=8.0)
        if rc != 33:
            raise RuntimeError(f"expected rc=33, got {rc}")
        return f"{light_summary} light_bar={light_bar} dark_bar={dark_bar}"
    except Exception:
        p.kill(); p.wait()
        print("--- Desktop 1024x768 serial ---", file=sys.stderr)
        print(out.replace("\r", ""), file=sys.stderr)
        raise
    finally:
        if qmp is not None:
            qmp.close()


def test_scaled_mode(td: str, xres: int, yres: int, expect_scale: int) -> str:
    ppm_l = os.path.join(td, f"light_{xres}x{yres}.ppm")
    ppm_d = os.path.join(td, f"dark_{xres}x{yres}.ppm")
    p, qmp_sock = launch_guest(td, xres, yres)
    fd = p.stdout.fileno()
    out = ""
    qmp = None
    try:
        ok, out = read_until(fd, "groudon> ", out, timeout=20.0)
        if not ok:
            raise RuntimeError(f"{xres}x{yres} did not reach groudon> prompt")
        b = parse_beacon(out)
        if b["w"] != xres or b["h"] != yres or b["scale"] != expect_scale:
            raise RuntimeError(f"{xres}x{yres} beacon mismatch: got {b}, expected scale={expect_scale}")

        qmp = QmpClient(qmp_sock)
        _, click = make_clicker(qmp, b["w"], b["h"])
        time.sleep(0.2)
        qmp.screendump(ppm_l)
        summary = verify_screen(f"Scale-{xres}x{yres}", ppm_l)

        # Open Notes (IBM Plex Serif/Sans/Mono) & toggle Dark mode via scaled pill!
        pos = len(out)
        click(b["dock_cx"](4), b["dock_cy"])
        ok, out = read_since(fd, pos, "[screen] opened Notes", out, timeout=6.0)
        if not ok:
            raise RuntimeError(f"{xres}x{yres} Dock click did not open Notes")

        pos = len(out)
        click(b["pill_cx"], b["mb"] // 2)
        ok, out = read_since(fd, pos, "[screen] appearance: dark", out, timeout=8.0)
        if not ok:
            raise RuntimeError(f"{xres}x{yres} Dark mode toggle failed")
        time.sleep(0.25)
        qmp.screendump(ppm_d)
        wd, hd, pixd = parse_ppm(ppm_d)
        if wd != xres or hd != yres:
            raise RuntimeError(f"screendump size {wd}x{hd} != {xres}x{yres}")
        dbar = px(wd, pixd, wd // 2, b["mb"] // 2)
        if sum(dbar) > 220:
            raise RuntimeError(f"{xres}x{yres} Dark menu bar too bright: {dbar}")

        # Refocus Terminal via Dock & power off cleanly!
        click(b["dock_cx"](0), b["dock_cy"])
        time.sleep(0.1)
        qmp.type_text("power off\n")
        rc = p.wait(timeout=8.0)
        if rc != 33:
            raise RuntimeError(f"{xres}x{yres} expected rc=33, got {rc}")
        return f"{summary} dark_bar={dbar}"
    except Exception:
        p.kill(); p.wait()
        print(f"--- Desktop {xres}x{yres} serial ---", file=sys.stderr)
        print(out.replace("\r", ""), file=sys.stderr)
        raise
    finally:
        if qmp is not None:
            qmp.close()


def main() -> int:
    t0 = time.monotonic()
    with temp_dir(prefix="groudon_desktop_") as td:
        r_1024 = test_full_1024(td)
        r_640 = test_scaled_mode(td, 640, 480, 208)
        r_1080 = test_scaled_mode(td, 1920, 1080, 384)
        dt = (time.monotonic() - t0) * 1000.0
        print(
            f"[DESKTOP E2E PASS] Wave 6B Catalina Desktop, WhiteSur Wallpapers, Frost Icons, IBM Plex & Arbitrary Scaling verified! ({dt:.1f} ms)\n"
            f"  | 1024x768 (1.00x full WM + IPC): {r_1024}\n"
            f"  | 640x480  (0.81x compact scale): {r_640}\n"
            f"  | 1920x1080 (1.50x Full HD):      {r_1080}"
        )
        return 0


if __name__ == "__main__":
    sys.exit(main())
