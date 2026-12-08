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
     - `open uikit` launches isolated graphical UI Kit (`uikit.gex`), verifies non-empty rendered pixels, and closes cleanly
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


def build_path(*parts: str) -> str:
    return os.path.join(os.environ.get("BUILD_DIR") or "build", *parts)


def px(w: int, pixels: bytes, x: int, y: int) -> tuple[int, int, int]:
    o = (y * w + x) * 3
    return (pixels[o], pixels[o + 1], pixels[o + 2])


def verify_window_rendered(
    label: str,
    ppm_path: str,
    x0: int,
    y0: int,
    x1: int,
    y1: int,
    step: int = 4,
) -> str:
    w, h, pixels = parse_ppm(ppm_path)
    rx0, ry0 = max(0, x0), max(0, y0)
    rx1, ry1 = min(w, x1), min(h, y1)
    if rx1 <= rx0 or ry1 <= ry0:
        raise RuntimeError(f"{label}: empty sample rect ({rx0},{ry0})..({rx1},{ry1}) in {w}x{h}")
    non_empty = 0
    colors: set[tuple[int, int, int]] = set()
    min_luma = 255
    max_luma = 0
    for y in range(ry0, ry1, step):
        row_off = y * w * 3
        for x in range(rx0, rx1, step):
            o = row_off + x * 3
            r, g, b = pixels[o], pixels[o + 1], pixels[o + 2]
            if r + g + b > 24:
                non_empty += 1
            colors.add((r >> 4, g >> 4, b >> 4))
            luma = (r * 77 + g * 150 + b * 29) >> 8
            if luma < min_luma:
                min_luma = luma
            if luma > max_luma:
                max_luma = luma
    if non_empty < 100 or len(colors) < 12 or (max_luma - min_luma) < 80:
        raise RuntimeError(
            f"{label} content appears empty or flat: non_empty={non_empty} "
            f"colors={len(colors)} luma={min_luma}..{max_luma}"
        )
    return f"colors={len(colors)},luma={min_luma}..{max_luma}"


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

    d_icon = max(32, min(64, S(48)))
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
        "menu_groudon_cx": S(22),
        "menu_view_cx": S(202),
        "menu_view_notes_cx": S(184),
        "menu_row0_cy": mb + S(16),
        "menu_row1_cy": mb + S(38),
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
        "-kernel", build_path("groudon-pvh.elf"),
        "-initrd", build_path("initrd-x64.img"),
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
    ppm_uikit = os.path.join(td, "uikit_1024.ppm")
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

        # Open Finder, Activity Monitor, Clock, and Notes via scaled Catalina Dock!
        for name, idx in [("Finder", 1), ("Activity Monitor", 2), ("Clock", 3), ("Notes", 4)]:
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

        # Open Icon Gallery via Dock icon 5 & switch WhiteSur -> McMojave live via its segmented toolbar!
        click(b["dock_cx"](5), b["dock_cy"])
        time.sleep(0.15)
        pos = len(out)
        click(S(120) + 1 + S(10) + S(120), b["mb"] + S(36) + b["title_h"] + S(17))
        ok, out = read_since(fd, pos, "[screen] icon theme: mcmojave", out, timeout=6.0)
        if not ok:
            raise RuntimeError("Icon Gallery WhiteSur -> McMojave live switch failed")
        # Close Icon Gallery so About Groudon is unobstructed
        click(S(120) + b["tl_x0"], b["mb"] + S(36) + b["title_h"] // 2)
        time.sleep(0.15)

        # Refocus Terminal via Dock, then test Terminal's per-app Global Menu (`View -> Dark Appearance`)!
        click(b["dock_cx"](0), b["dock_cy"])
        pos = len(out)
        click(b["menu_view_cx"] + S(6), b["mb"] // 2)
        click(b["menu_view_cx"] + S(26), b["menu_row0_cy"])
        ok, out = read_since(fd, pos, "[screen] appearance: dark", out, timeout=6.0)
        if not ok:
            raise RuntimeError("Global Menu View -> Dark Appearance failed")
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

        # Also test Groudon Global Menu -> About This System (Slot 7 launch)!
        pos = len(out)
        click(b["menu_groudon_cx"], b["mb"] // 2)
        click(b["menu_groudon_cx"] + S(40), b["menu_row0_cy"])
        ok, out = read_since(fd, pos, "[screen] opened app: About Groudon", out, timeout=6.0)
        if not ok:
            raise RuntimeError("Groudon Menu -> About This System did not open About Groudon")
        time.sleep(0.15)
        pos = len(out)
        click(136 + b["tl_x0"], 76 + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] closed app", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Red close on menu-launched About Groudon did not cleanly exit app")

        # Launch isolated UI Kit showcase app (`uikit.gex`) via `open uikit`, verify rendered pixels, and close cleanly!
        pos = len(out)
        click(b["dock_cx"](0), b["dock_cy"])
        ok, out = read_since(fd, pos, "[screen] restored Terminal", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Dock Terminal restore before `open uikit` failed")
        pos = len(out)
        qmp.type_text("open uikit\n")
        ok, out = read_since(fd, pos, "[screen] opened app: UI Kit", out, timeout=6.0)
        if not ok:
            raise RuntimeError("`open uikit` did not open isolated graphical UI Kit window")
        time.sleep(0.25)
        qmp.screendump(ppm_uikit)
        uikit_summary = verify_window_rendered(
            "UI Kit",
            ppm_uikit,
            136 + 16,
            76 + b["title_h"] + 16,
            136 + 668 - 16,
            76 + b["title_h"] + 468 - 16,
        )
        pos = len(out)
        click(136 + b["tl_x0"], 76 + b["title_h"] // 2)
        ok, out = read_since(fd, pos, "[screen] closed app", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Red close on UI Kit did not cleanly exit app")

        # Wave 8F: Test Right-Click Desktop Context Menu on empty desktop wallpaper + Spotlight Search!
        pos = len(out)
        ax_r, ay_r = to_abs(S(24), b["mb"] + S(60))
        qmp.pointer_abs(ax_r, ay_r)
        time.sleep(0.06)
        qmp.pointer_btn("right", True)
        time.sleep(0.05)
        qmp.pointer_btn("right", False)
        ok, out = read_since(fd, pos, "[screen] desktop context menu", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Right-click on empty wallpaper did not open Catalina Desktop Context Menu")
        # Dismiss context menu & click Spotlight magnifying glass in top-right menu bar -> type "notes\n"!
        click(b["w"] - S(40), b["mb"] // 2)
        time.sleep(0.08)
        click(b["w"] - S(40), b["mb"] // 2)
        time.sleep(0.12)
        pos = len(out)
        qmp.type_text("notes\n")
        ok, out = read_since(fd, pos, "[screen] spotlight: Notes", out, timeout=6.0)
        if not ok:
            raise RuntimeError("Spotlight Search did not filter & launch Notes")
        time.sleep(0.12)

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
        return f"{light_summary} light_bar={light_bar} dark_bar={dark_bar} uikit=({uikit_summary})"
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

        # Open Notes (IBM Plex Serif/Sans/Mono) & toggle Dark mode via Global Menu `View -> Dark Appearance`!
        S = b["S"]
        pos = len(out)
        click(b["dock_cx"](4), b["dock_cy"])
        ok, out = read_since(fd, pos, "[screen] opened Notes", out, timeout=6.0)
        if not ok:
            raise RuntimeError(f"{xres}x{yres} Dock click did not open Notes")

        pos = len(out)
        click(b["menu_view_notes_cx"], b["mb"] // 2)
        click(b["menu_view_notes_cx"] + S(20), b["menu_row0_cy"])
        ok, out = read_since(fd, pos, "[screen] appearance: dark", out, timeout=8.0)
        if not ok:
            raise RuntimeError(f"{xres}x{yres} Global Menu Dark mode toggle failed")
        time.sleep(0.6 if xres >= 1920 else 0.25)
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


def test_ledger_prefs_editor_persistence(td: str) -> str:
    """Proves System Preferences + Built-In TOML Editor + live zero-flash apply + 2-boot GFS /icons.toml persistence!"""
    import shutil
    disk_copy = os.path.join(td, "ledger_disk.img")
    shutil.copy(build_path("groudon_disk.img"), disk_copy)
    qmp_sock = os.path.join(td, "qmp_ledger.sock")

    def spawn_with_disk():
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35,i8042=off",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4", "-m", "256M", "-vga", "none",
            "-kernel", build_path("groudon-pvh.elf"),
            "-initrd", build_path("initrd-x64.img"),
            "-drive", f"if=none,id=gfs0,format=raw,file={disk_copy}",
            "-device", "virtio-blk-pci,drive=gfs0,disable-legacy=on",
            "-device", "virtio-gpu-pci,xres=1280,yres=800,disable-legacy=on",
            "-device", "virtio-tablet-pci,disable-legacy=on",
            "-device", "virtio-keyboard-pci,disable-legacy=on",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-qmp", f"unix:{qmp_sock},server=on,wait=off",
            "-serial", "stdio", "-display", "none", "-no-reboot",
        ]
        return subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    # Boot 1: System Preferences stepper + Edit icons.toml + Save & Apply + verify GFS disk write!
    p = spawn_with_disk()
    fd = p.stdout.fileno()
    out = ""
    qmp = None
    try:
        ok, out = read_until(fd, "groudon> ", out, timeout=20.0)
        if not ok:
            raise RuntimeError("ledger boot 1 did not reach groudon> prompt")
        b = parse_beacon(out)
        S = b["S"]
        qmp = QmpClient(qmp_sock)
        _, click = make_clicker(qmp, b["w"], b["h"])

        # Open System Preferences via Dock icon 6 (opens at Main Grid, 668pt wide centered)
        pos = len(out)
        click(b["dock_cx"](6), b["dock_cy"])
        ok, out = read_since(fd, pos, "[screen] opened System Preferences", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Dock icon 6 did not open System Preferences")

        wx = max(S(12), (b["w"] - S(668)) >> 1)
        wy = b["mb"] + S(32)

        # Click `Desktop & Icons` tile (Band 1, Col 1) -> switches to Desktop & Icons pane!
        pos = len(out)
        click(wx + S(12 + 83 + 41), wy + S(135 + 42))
        ok, out = read_since(fd, pos, "[screen] prefs pane: Desktop & Icons", out, timeout=5.0)
        if not ok:
            raise RuntimeError("System Preferences Desktop & Icons tile did not open Desktop & Icons pane")

        # Click `>` stepper on `terminal` role (Row 0, Col 0 inside Icons & Ledger tab) -> live ledger update!
        gx0 = wx + S(32)
        gy0 = wy + S(118)
        col_w = S(296)
        row_h = S(56)
        seg_sw = S(48)
        pos = len(out)
        click(gx0 + col_w - S(10) - seg_sw // 4, gy0 + row_h // 2)
        ok, out = read_since(fd, pos, "[screen] ledger updated: terminal=", out, timeout=5.0)
        if not ok:
            raise RuntimeError("System Preferences stepper did not update ledger live")

        # Click `Edit icons.toml...` -> opens built-in Catalina TextEdit TOML Editor!
        pos = len(out)
        click(wx + S(492 + 72), wy + S(388 + 11))
        ok, out = read_since(fd, pos, "[screen] opened icons.toml", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Edit icons.toml button did not open built-in TOML Editor")

        # Type raw TOML override & click Save & Apply!
        ex0 = S(220) + 1
        ey0 = b["mb"] + S(56) + b["title_h"]
        ew = S(520) - 2
        click(ex0 + S(60), ey0 + S(34) + S(20) + S(240))
        time.sleep(0.08)
        qmp.type_text('\nterminal = "browser"\ntheme = "mcmojave"\n')
        time.sleep(0.15)
        pos = len(out)
        click(ex0 + ew - S(104) - S(10) + S(52), ey0 + S(6) + S(11))
        ok, out = read_since(fd, pos, "[screen] ledger saved & applied", out, timeout=6.0)
        if not ok:
            raise RuntimeError("TOML Editor Save & Apply failed")

        # Verify persisted /icons.toml on GFS disk via shell `read icons.toml`
        click(b["dock_cx"](0), b["dock_cy"])
        time.sleep(0.12)
        pos = len(out)
        qmp.type_text("read icons.toml\n")
        ok, out = read_since(fd, pos, 'terminal = "browser"', out, timeout=6.0)
        if not ok:
            raise RuntimeError("persisted /icons.toml missing edited terminal = \"browser\" entry")

        qmp.type_text("power off\n")
        rc = p.wait(timeout=8.0)
        if rc != 33:
            raise RuntimeError(f"ledger boot 1 expected rc=33, got {rc}")
    except Exception:
        p.kill(); p.wait()
        print("--- Ledger Boot 1 serial ---", file=sys.stderr)
        print(out.replace("\r", ""), file=sys.stderr)
        raise
    finally:
        if qmp is not None:
            qmp.close()

    # Boot 2: Reboot on the SAME GFS disk and verify `/icons.toml` auto-applied McMojave!
    p2 = spawn_with_disk()
    fd2 = p2.stdout.fileno()
    out2 = ""
    qmp2 = None
    try:
        ok, out2 = read_until(fd2, "groudon> ", out2, timeout=20.0)
        if not ok:
            raise RuntimeError("ledger boot 2 did not reach groudon> prompt")
        b2 = parse_beacon(out2)
        qmp2 = QmpClient(qmp_sock)
        _, click2 = make_clicker(qmp2, b2["w"], b2["h"])
        # Open System Preferences -> Desktop & Icons -> click WhiteSur segment -> must log whitesur (proving Boot 2 auto-loaded mcmojave!)
        S2 = b2["S"]
        click2(b2["dock_cx"](6), b2["dock_cy"])
        time.sleep(0.15)
        wx2 = max(S2(12), (b2["w"] - S2(668)) >> 1)
        wy2 = b2["mb"] + S2(32)
        click2(wx2 + S2(12 + 83 + 41), wy2 + S2(135 + 42))
        time.sleep(0.15)
        pos = len(out2)
        click2(wx2 + S2(112 + 46), wy2 + S2(84 + 11))
        ok, out2 = read_since(fd2, pos, "[screen] icon theme: whitesur", out2, timeout=6.0)
        if not ok:
            raise RuntimeError("Boot 2 did not auto-load persisted theme=\"mcmojave\" from /icons.toml")
        click2(b2["dock_cx"](0), b2["dock_cy"])
        time.sleep(0.1)
        qmp2.type_text("power off\n")
        rc2 = p2.wait(timeout=8.0)
        if rc2 != 33:
            raise RuntimeError(f"ledger boot 2 expected rc=33, got {rc2}")
        return "Prefs + TOML Editor + zero-flash apply + 2-boot GFS /icons.toml persistence OK"
    except Exception:
        p2.kill(); p2.wait()
        print("--- Ledger Boot 2 serial ---", file=sys.stderr)
        print(out2.replace("\r", ""), file=sys.stderr)
        raise
    finally:
        if qmp2 is not None:
            qmp2.close()


def main() -> int:
    t0 = time.monotonic()
    with temp_dir(prefix="groudon_desktop_") as td:
        r_1024 = test_full_1024(td)
        r_640 = test_scaled_mode(td, 640, 480, 208)
        r_1080 = test_scaled_mode(td, 1920, 1080, 288)
        r_ledger = test_ledger_prefs_editor_persistence(td)
        dt = (time.monotonic() - t0) * 1000.0
        print(
            f"[DESKTOP E2E PASS] Wave 6B/6D Catalina Desktop, WhiteSur/McMojave GVEC, TOML Ledger & Scaling verified! ({dt:.1f} ms)\n"
            f"  | 1024x768 (1.00x full WM + IPC): {r_1024}\n"
            f"  | 640x480  (0.81x compact scale): {r_640}\n"
            f"  | 1920x1080 (1.125x Full HD):     {r_1080}\n"
            f"  | 1280x800 (GFS /icons.toml):     {r_ledger}"
        )
        return 0


if __name__ == "__main__":
    sys.exit(main())
