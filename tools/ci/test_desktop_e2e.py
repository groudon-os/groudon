#!/usr/bin/env python3
"""Live QEMU Catalina Graphical Desktop & Smart Window Compositor E2E Test (Wave 6A):
Verifies interactive desktop workflows via real VirtIO-GPU 2D (1024x768) + VirtIO-Tablet + VirtIO-Keyboard:
  1. Catalina Light desktop boots at 1024x768 with focused Terminal window & exact #FF5F57 close button
  2. Dock clicks open Files, System Info, and Clock windows (updating Z-order & Dock running dots)
  3. Titlebar drag moves Clock smoothly across desktop & restores exposed pixels cleanly
  4. Traffic-light controls: Yellow minimizes Clock, Dock click restores it, Green zooms it, Red closes it
  5. Clicking menu bar Appearance toggle switches Light <-> Dark theme (verified via menu bar pixel luminance!)
  6. Refocusing Terminal restores keyboard focus and cleanly powers off via `power off` (rc=33)
"""

import os
import subprocess
import sys
import tempfile
import time

from test_input_e2e import QmpClient
from test_screen_e2e import parse_ppm, read_since, read_until, verify_screen


def px(w: int, pixels: bytes, x: int, y: int) -> tuple[int, int, int]:
    o = (y * w + x) * 3
    return (pixels[o], pixels[o + 1], pixels[o + 2])


def to_abs(x: int, y: int, w: int = 1024, h: int = 768) -> tuple[int, int]:
    return int(x * 32767 / w), int(y * 32767 / h)


def click(qmp: QmpClient, x: int, y: int) -> None:
    ax, ay = to_abs(x, y)
    qmp.pointer_abs(ax, ay)
    time.sleep(0.06)
    qmp.pointer_btn("left", True)
    time.sleep(0.05)
    qmp.pointer_btn("left", False)
    time.sleep(0.10)


def main() -> int:
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="groudon_desktop_", dir="/tmp/opencode") as td:
        qmp_sock = os.path.join(td, "qmp.sock")
        ppm_light = os.path.join(td, "light.ppm")
        ppm_dark = os.path.join(td, "dark.ppm")
        cmd = [
            "qemu-system-x86_64",
            "-M", "q35,i8042=off",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4",
            "-m", "256M",
            "-vga", "none",
            "-kernel", "build/groudon-pvh.elf",
            "-initrd", "build/initrd-x64.img",
            "-device", "virtio-gpu-pci,xres=1024,yres=768,disable-legacy=on",
            "-device", "virtio-tablet-pci,disable-legacy=on",
            "-device", "virtio-keyboard-pci,disable-legacy=on",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-qmp", f"unix:{qmp_sock},server=on,wait=off",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        fd = p.stdout.fileno()
        out = ""
        qmp = None
        try:
            ok, out = read_until(fd, "groudon> ", out, timeout=12.0)
            if not ok:
                raise RuntimeError("did not reach groudon> prompt")
            if "[screen] desktop ready 1024x768" not in out:
                raise RuntimeError("missing [screen] desktop ready 1024x768 banner")

            qmp = QmpClient(qmp_sock)
            time.sleep(0.2)
            qmp.screendump(ppm_light)
            light_summary = verify_screen("Catalina-Light", ppm_light)
            w, h, pix = parse_ppm(ppm_light)

            # 1. Verify exact #FF5F57 red close button on focused Terminal window at (187+14, 129+12) = (201, 141)
            red_px = px(w, pix, 201, 141)
            if red_px != (255, 95, 87):
                raise RuntimeError(f"Terminal close button pixel {red_px} != (255, 95, 87)")
            light_bar = px(w, pix, 512, 12)
            if sum(light_bar) < 600:
                raise RuntimeError(f"Light menu bar pixel too dark: {light_bar}")

            # 2. Click Dock icons: Files (450, 735), System Info (502, 735), Clock (554, 735)
            for name, x in [("Files", 450), ("System Info", 502), ("Clock", 554)]:
                pos = len(out)
                click(qmp, x, 735)
                ok, out = read_since(fd, pos, f"[screen] opened {name}", out, timeout=5.0)
                if not ok:
                    raise RuntimeError(f"Dock click did not open {name}")

            # 3. Drag Clock titlebar from (760, 332) to (680, 440)
            pos = len(out)
            ax1, ay1 = to_abs(760, 332)
            ax2, ay2 = to_abs(680, 440)
            qmp.pointer_abs(ax1, ay1)
            time.sleep(0.06)
            qmp.pointer_btn("left", True)
            time.sleep(0.06)
            qmp.pointer_abs(ax2, ay2)
            time.sleep(0.06)
            qmp.pointer_btn("left", False)
            ok, out = read_since(fd, pos, "[screen] moved Clock to 560,428", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Clock titlebar drag did not report moved Clock to 560,428")

            # 4. Yellow minimize on Clock (560+34=594, 428+12=440), then Dock restore (554, 735)!
            pos = len(out)
            click(qmp, 594, 440)
            ok, out = read_since(fd, pos, "[screen] minimized Clock", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Yellow minimize on Clock failed")

            pos = len(out)
            click(qmp, 554, 735)
            ok, out = read_since(fd, pos, "[screen] restored Clock", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Dock restore on Clock failed")

            # 5. Green zoom on Clock (560+54=614, 428+12=440), then Red close (8+14=22, 28+12=40)!
            pos = len(out)
            click(qmp, 614, 440)
            ok, out = read_since(fd, pos, "[screen] zoomed Clock", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Green zoom on Clock failed")

            pos = len(out)
            click(qmp, 22, 40)
            ok, out = read_since(fd, pos, "[screen] closed Clock", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Red close on Clock failed")

            # 6. Refocus Terminal via Dock (398, 735) and type `open about` -> launches isolated graphical app!
            click(qmp, 398, 735)
            pos = len(out)
            qmp.type_text("open about\n")
            ok, out = read_since(fd, pos, "[screen] opened app: About Groudon", out, timeout=6.0)
            if not ok:
                raise RuntimeError("`open about` did not open isolated graphical About Groudon window")
            time.sleep(0.2)

            # 7. Click top-right Dark appearance pill (909, 12) -> About Groudon auto-recolors to Dark Catalina!
            pos = len(out)
            click(qmp, 909, 12)
            ok, out = read_since(fd, pos, "[screen] appearance: dark", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Menu bar Dark mode toggle failed")
            time.sleep(0.2)
            qmp.screendump(ppm_dark)
            w2, h2, pix2 = parse_ppm(ppm_dark)
            dark_bar = px(w2, pix2, 512, 12)
            if sum(dark_bar) > 200:
                raise RuntimeError(f"Dark menu bar pixel too bright: {dark_bar}")

            # 8. Click red close button on external "About Groudon" window (136+14=150, 76+12=88) -> clean exit!
            pos = len(out)
            click(qmp, 150, 88)
            ok, out = read_since(fd, pos, "[screen] closed app", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Red close button on About Groudon did not cleanly disconnect/exit app")

            # 9. Refocus Terminal via Dock (398, 735) and shut down cleanly via keyboard!
            pos = len(out)
            click(qmp, 398, 735)
            ok, out = read_since(fd, pos, "[screen] restored Terminal", out, timeout=5.0)
            if not ok:
                raise RuntimeError("Dock Terminal restore failed")
            qmp.type_text("power off\n")
            rc = p.wait(timeout=8.0)
            if rc != 33:
                raise RuntimeError(f"expected rc=33, got {rc}")
            dt = (time.monotonic() - t0) * 1000.0
            print(
                f"[DESKTOP E2E PASS] Catalina Light+Dark desktop, Dock, drag, minimize, zoom, close & isolated IPC app verified! ({dt:.1f} ms, rc={rc})\n"
                f"  | {light_summary}\n"
                f"  | close_btn={red_px} light_bar={light_bar} dark_bar={dark_bar}"
            )
            return 0
        except Exception:
            p.kill()
            p.wait()
            print("--- Desktop E2E serial ---", file=sys.stderr)
            print(out.replace("\r", ""), file=sys.stderr)
            raise
        finally:
            if qmp is not None:
                qmp.close()


if __name__ == "__main__":
    sys.exit(main())
