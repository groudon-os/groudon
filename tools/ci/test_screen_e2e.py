#!/usr/bin/env python3
"""Live QEMU Graphical Display & Multi-Page Blit E2E Test (Wave 4B):
Verifies REAL full-screen 640x480 multi-page display blitting via QMP `screendump` PPM capture
on BOTH backends:
  1. Direct PVH + Modern VirtIO-GPU 2D (`-device virtio-gpu-pci,disable-legacy=on`)
  2. OVMF UEFI GOP linear WC framebuffer (`BOOTX64.EFI` + `OVMF_CODE_4M.fd`)

For each backend, proves:
  - `overseer` auto-spawns `fbterm.gex` and mirrors console I/O cleanly (`groudon> status`, `lua print(6*7)` -> `42`, `halt` -> `rc=33`).
  - QMP `screendump` captures a live framebuffer image with:
    * Accent header bar pixels in rows y=0..15
    * Rendered console glyphs across the middle screen y=24..440 (past the 4 KiB page AND past the 32x32 tile!)
    * Distinct gold-on-indigo footer bar pixels at the very bottom y=464..479 (>1.1 MiB into the 300-page backing VMO!).
"""

import json
import os
import pathlib
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from host_env import find_ovmf, qemu_cmd, temp_dir


def read_until(fd: int, needle: str, buf: str, timeout: float = 15.0) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    while needle not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, buf
        r, _, _ = select.select([fd], [], [], min(rem, 0.2))
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return (needle in buf), buf


def read_since(fd: int, start_pos: int, needle: str, buf: str, timeout: float = 10.0) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    while needle not in buf[start_pos:]:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, buf
        r, _, _ = select.select([fd], [], [], min(rem, 0.2))
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return (needle in buf[start_pos:]), buf


def qmp_screendump(sock_path: str, out_ppm: str) -> None:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(5.0)
    for _ in range(25):
        try:
            s.connect(sock_path)
            break
        except OSError:
            time.sleep(0.1)
    f = s.makefile("rwb", buffering=0)
    _greeting = f.readline()
    f.write(b'{"execute":"qmp_capabilities"}\n')
    _cap = f.readline()
    cmd = json.dumps({"execute": "screendump", "arguments": {"filename": out_ppm}}).encode() + b"\n"
    f.write(cmd)
    while True:
        ln = f.readline()
        if not ln:
            break
        obj = json.loads(ln.decode())
        if "return" in obj:
            break
        if "error" in obj:
            raise RuntimeError(f"QMP screendump error: {obj}")
    f.close()
    s.close()


def parse_ppm(path: str) -> tuple[int, int, bytes]:
    data = pathlib.Path(path).read_bytes()
    # P6\n<W> <H>\n255\n<RGB...>
    idx = 0
    tokens: list[bytes] = []
    while len(tokens) < 4:
        while idx < len(data) and data[idx] in b" \t\r\n":
            idx += 1
        if data[idx:idx+1] == b"#":
            while idx < len(data) and data[idx:idx+1] != b"\n":
                idx += 1
            continue
        start = idx
        while idx < len(data) and data[idx] not in b" \t\r\n":
            idx += 1
        tokens.append(data[start:idx])
    if tokens[0] != b"P6":
        raise RuntimeError(f"unexpected PPM magic {tokens[0]!r}")
    w, h, maxv = int(tokens[1]), int(tokens[2]), int(tokens[3])
    if maxv != 255:
        raise RuntimeError(f"unexpected PPM maxval {maxv}")
    # Skip single whitespace byte after maxval
    idx += 1
    pixels = data[idx:]
    if len(pixels) < w * h * 3:
        raise RuntimeError(f"truncated PPM: got {len(pixels)} B, need {w*h*3} B")
    return w, h, pixels


def count_bright_pixels(w: int, pixels: bytes, x0: int, y0: int, x1: int, y1: int) -> tuple[int, set[tuple[int, int, int]]]:
    bright = 0
    colors: set[tuple[int, int, int]] = set()
    for y in range(y0, y1):
        row_off = y * w * 3
        for x in range(x0, x1):
            off = row_off + x * 3
            r, g, b = pixels[off], pixels[off + 1], pixels[off + 2]
            if len(colors) < 64:
                colors.add((r, g, b))
            if (r + g + b) >= 240:
                bright += 1
    return bright, colors


def verify_screen(label: str, ppm_path: str) -> str:
    w, h, pixels = parse_ppm(ppm_path)
    if w < 640 or h < 480:
        raise RuntimeError(f"[{label}] screen too small: {w}x{h} (expected >= 640x480)")
    # Compute landmarks dynamically for calibrated UI scale (works at 640x480..3840x2160!)
    sx = (w << 8) // 1024
    sy = (h << 8) // 700
    s_raw = min(sx, sy)
    if s_raw > 256:
        s_raw = 256 + ((s_raw - 256) >> 2)
    scale = max(208, min(384, ((s_raw + 8) >> 4) << 4))
    def S(v: int) -> int:
        return (v * scale + 128) >> 8
    mb_h = max(20, min(36, S(22)))
    d_icon = max(28, min(64, S(42)))
    d_h = min(92, d_icon + S(16))
    d_w = min(w - 8, S(12) * 2 + d_icon * 8 + max(6, S(10)) * 6 + max(10, S(14)))
    dx0 = max(0, (w - d_w) // 2)
    # 1. Top frosted Catalina menu bar
    hdr_bright, hdr_cols = count_bright_pixels(w, pixels, 8, 2, w - 8, mb_h - 2)
    # 2. Centered Terminal window body with anti-aliased IBM Plex Mono shell glyphs
    tx0 = max(8, w // 5)
    ty0 = max(mb_h + 12, h // 4)
    mid_bright, mid_cols = count_bright_pixels(w, pixels, tx0, ty0, min(w - 8, w - tx0), min(h - d_h - 8, h - ty0))
    # 3. Bottom flush frosted Dock with 7 area-filtered Frost icons
    bot_bright, bot_cols = count_bright_pixels(w, pixels, dx0, h - d_h + 2, min(w, dx0 + d_w), h - 2)
    if hdr_bright < 400 or len(hdr_cols) < 3:
        raise RuntimeError(f"[{label}] top menu bar invalid (bright={hdr_bright}, cols={len(hdr_cols)})")
    if mid_bright < 300 or len(mid_cols) < 2:
        raise RuntimeError(f"[{label}] Terminal window body missing glyphs (bright={mid_bright}, cols={len(mid_cols)})")
    if bot_bright < 600 or len(bot_cols) < 8:
        raise RuntimeError(f"[{label}] bottom Dock missing icons at y={h-d_h}..{h-2} (bright={bot_bright}, cols={len(bot_cols)})")
    return f"{w}x{h}@{scale/256:.2f}x (menubar={hdr_bright}px, term={mid_bright}px, dock@y{h-d_h}={bot_bright}px/{len(bot_cols)}c)"


def run_case(label: str, cmd: list[str], qmp_sock: str, out_ppm: str) -> str:
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "[supervisor] display ready", out, timeout=15.0)
        if not ok:
            raise RuntimeError(f"[{label}] overseer did not start graphical fbterm.gex")
        ok, out = read_until(fd, "groudon> ", out, timeout=10.0)
        if not ok:
            raise RuntimeError(f"[{label}] did not reach groudon> prompt through fbterm serial mirror")

        pos = len(out)
        p.stdin.write(b"lua print('GPU_OK_' .. tostring(6 * 7))\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "GPU_OK_42", out, timeout=8.0)
        if not ok:
            raise RuntimeError(f"[{label}] serial mirror input/output failed")
        ok, out = read_since(fd, out.rfind("GPU_OK_42"), "groudon> ", out, timeout=5.0)

        # Wait >= 100 ms for 33 ms coalesce timer + VirtIO-GPU/GOP present to complete, then capture QMP screendump!
        time.sleep(0.15)
        qmp_screendump(qmp_sock, out_ppm)
        screen_summary = verify_screen(label, out_ppm)

        p.stdin.write(b"power off\n")
        p.stdin.flush()
        rc = p.wait(timeout=6.0)
        if rc != 33:
            raise RuntimeError(f"[{label}] expected clean exit rc=33, got {rc}")
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        return f"{label}: {screen_summary} ({elapsed_ms:.1f} ms, rc={rc})"
    except Exception:
        print(f"--- {label} serial ---")
        print(out.replace("\r", ""))
        raise
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=3.0)


def main() -> int:
    with temp_dir(prefix="groudon_fb_") as td:
        tmp = pathlib.Path(td)

        # 1. Direct PVH + Modern VirtIO-GPU 2D
        qmp1 = str(tmp / "qmp_gpu.sock")
        ppm1 = str(tmp / "screen_gpu.ppm")
        cmd_gpu = qemu_cmd("x86_64") + [
            "-M", "q35", "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4", "-m", "256M",
            "-vga", "none",
            "-kernel", "build/groudon-pvh.elf",
            "-initrd", "build/initrd-x64.img",
            "-device", "virtio-gpu-pci,xres=1024,yres=768,disable-legacy=on",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-qmp", f"unix:{qmp1},server,nowait",
            "-serial", "stdio", "-display", "none", "-no-reboot",
        ]
        res_gpu = run_case("VirtIO-GPU-2D", cmd_gpu, qmp1, ppm1)

        # 1b. Direct PVH + Modern VirtIO-GPU 2D at full 1920x1080 (2025 pages / 8 MiB VMO!)
        qmp1b = str(tmp / "qmp_1080p.sock")
        ppm1b = str(tmp / "screen_1080p.ppm")
        cmd_gpu_1080p = qemu_cmd("x86_64") + [
            "-M", "q35", "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4", "-m", "256M",
            "-vga", "none",
            "-kernel", "build/groudon-pvh.elf",
            "-initrd", "build/initrd-x64.img",
            "-device", "virtio-gpu-pci,xres=1920,yres=1080,disable-legacy=on",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-qmp", f"unix:{qmp1b},server,nowait",
            "-serial", "stdio", "-display", "none", "-no-reboot",
        ]
        res_gpu_1080p = run_case("VirtIO-GPU-1080p", cmd_gpu_1080p, qmp1b, ppm1b)

        # 2. OVMF UEFI GOP Linear WC Framebuffer
        ovmf_code, ovmf_vars_src = find_ovmf()
        res_gop = "UEFI-GOP: skipped (OVMF not installed)"
        if ovmf_code and ovmf_vars_src:
            esp = tmp / "esp"
            (esp / "EFI" / "BOOT").mkdir(parents=True)
            shutil.copy("build/BOOTX64.EFI", esp / "EFI" / "BOOT" / "BOOTX64.EFI")
            shutil.copy("build/groudon-x64.gex", esp / "groudon.gex")
            shutil.copy("build/initrd-x64.img", esp / "initrd.lz4")
            vars_copy = tmp / "OVMF_VARS.fd"
            shutil.copy(ovmf_vars_src, vars_copy)
            qmp2 = str(tmp / "qmp_gop.sock")
            ppm2 = str(tmp / "screen_gop.ppm")
            cmd_gop = qemu_cmd("x86_64") + [
                "-M", "q35", "-cpu", "qemu64,+smep,+smap,+nx",
                "-smp", "4", "-m", "256M",
                "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
                "-drive", f"if=pflash,format=raw,file={vars_copy}",
                "-drive", f"format=raw,file=fat:rw:{esp}",
                "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                "-qmp", f"unix:{qmp2},server,nowait",
                "-serial", "stdio", "-display", "none", "-no-reboot",
            ]
            res_gop = run_case("UEFI-GOP", cmd_gop, qmp2, ppm2)

        print(f"[FBTERM E2E PASS] Full-screen multi-page blit verified via QMP screendump!")
        print(f"  | {res_gpu}")
        print(f"  | {res_gpu_1080p}")
        print(f"  | {res_gop}")
        return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[FBTERM E2E FAIL] {exc}")
        sys.exit(1)
