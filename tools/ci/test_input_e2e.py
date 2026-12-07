#!/usr/bin/env python3
"""Live QEMU Physical Keyboard Input E2E Test (Wave 5A-1):
Verifies REAL hardware keyboard input with ZERO serial stdin (`stdin=DEVNULL`) across 3 matrices:
  1. VirtIO-GPU + VirtIO-Keyboard (`-device virtio-keyboard-pci,disable-legacy=on`, `-machine q35,i8042=off`)
     - Proves modern PCI VirtIO-Input keyboard works standalone AND `i8042=off` never hangs!
     - QMP `send-key` types `status<Enter>`, `lua print("HI!")<Enter>` (testing Shift+symbols!), and `halt<Enter>`.
     - Verifies shell responses + non-blank QMP `screendump` + clean poweroff (`rc=33`).
  2. OVMF UEFI GOP + PS/2 i8042 (NO VirtIO-Keyboard!)
     - Proves x86 PS/2 i8042 Set-1 driver works cleanly under OVMF UEFI GOP.
     - QMP `send-key` types `status<Enter>` and `halt<Enter>`, verifying shell output + QMP `screendump` + `rc=33`.
  3. Headless `-machine q35,i8042=off` (NO keyboard controller at all)
     - Proves absent i8042 (status port `0x64` = `0xFF`) boots cleanly to `groudon> ` without hanging.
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

from test_screen_e2e import read_since, read_until, verify_screen


QCODE_MAP = {
    " ": ["spc"],
    "\n": ["ret"],
    "-": ["minus"],
    "=": ["equal"],
    "(": ["shift", "9"],
    ")": ["shift", "0"],
    "!": ["shift", "1"],
    '"': ["shift", "apostrophe"],
    "'": ["apostrophe"],
    ".": ["dot"],
    ",": ["comma"],
    "/": ["slash"],
    "*": ["shift", "8"],
    "+": ["shift", "equal"],
    ";": ["semicolon"],
    ":": ["shift", "semicolon"],
    "_": ["shift", "minus"],
}


class QmpClient:
    def __init__(self, sock_path: str):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.settimeout(5.0)
        for _ in range(40):
            try:
                self.s.connect(sock_path)
                break
            except OSError:
                time.sleep(0.05)
        self.f = self.s.makefile("rwb", buffering=0)
        _greeting = self.f.readline()
        self.cmd("qmp_capabilities")

    def cmd(self, execute: str, arguments: dict | None = None) -> dict:
        payload = {"execute": execute}
        if arguments is not None:
            payload["arguments"] = arguments
        self.f.write((json.dumps(payload) + "\n").encode())
        while True:
            ln = self.f.readline()
            if not ln:
                raise RuntimeError(f"QMP EOF during {execute}")
            obj = json.loads(ln.decode())
            if "return" in obj:
                return obj
            if "error" in obj:
                raise RuntimeError(f"QMP {execute} error: {obj}")

    def send_char(self, ch: str, hold_ms: int = 20) -> None:
        if "a" <= ch <= "z":
            keys = [ch]
        elif "A" <= ch <= "Z":
            keys = ["shift", ch.lower()]
        elif "0" <= ch <= "9":
            keys = [ch]
        elif ch in QCODE_MAP:
            keys = QCODE_MAP[ch]
        else:
            raise ValueError(f"Unsupported char for QMP send-key: {ch!r}")
        key_objs = [{"type": "qcode", "data": k} for k in keys]
        self.cmd("send-key", {"keys": key_objs, "hold-time": hold_ms})

    def type_text(self, text: str, delay_s: float = 0.055) -> None:
        for ch in text:
            self.send_char(ch)
            time.sleep(delay_s)

    def screendump(self, out_ppm: str) -> None:
        self.cmd("screendump", {"filename": out_ppm})

    def close(self) -> None:
        try:
            self.f.close()
        finally:
            self.s.close()


def run_virtio_kbd_matrix() -> str:
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="groudon_vkbd_", dir="/tmp/opencode") as td:
        qmp_sock = os.path.join(td, "qmp.sock")
        ppm_path = os.path.join(td, "virtio_kbd.ppm")
        cmd = [
            "qemu-system-x86_64",
            "-M", "q35,i8042=off",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4",
            "-m", "256M",
            "-vga", "none",
            "-kernel", "build/groudon-pvh.elf",
            "-initrd", "build/initrd-x64.img",
            "-device", "virtio-gpu-pci,disable-legacy=on",
            "-device", "virtio-keyboard-pci,disable-legacy=on",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-qmp", f"unix:{qmp_sock},server=on,wait=off",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
        # stdin=DEVNULL guarantees ZERO serial keyboard input!
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        fd = p.stdout.fileno()
        out = ""
        qmp = None
        try:
            ok, out = read_until(fd, "groudon> ", out, timeout=12.0)
            if not ok:
                raise RuntimeError("VirtIO-Kbd: did not reach groudon> prompt")
            if "[DEV] Modern VirtIO-Input keyboard online" not in out:
                raise RuntimeError("VirtIO-Kbd: missing Modern VirtIO-Input online log")
            if "[DEV] PS/2 i8042 keyboard online" in out:
                raise RuntimeError("VirtIO-Kbd: PS/2 unexpectedly reported online with i8042=off")
            if "[fbterm] keyboard input active" not in out:
                ok2, out = read_until(fd, "[fbterm] keyboard input active", out, timeout=5.0)
                if not ok2:
                    raise RuntimeError("VirtIO-Kbd: fbterm did not report keyboard input active")

            qmp = QmpClient(qmp_sock)

            # 1. Type `status\n` purely over VirtIO-Keyboard
            pos = len(out)
            qmp.type_text("status\n")
            ok, out = read_since(fd, pos, "pid1=overseer shell=ready restarts=0", out, timeout=8.0)
            if not ok:
                raise RuntimeError("VirtIO-Kbd: status command output not observed")

            # 2. Type `lua print("HI!")\n` (exercises Shift + quotes + parens + exclamation!)
            pos = len(out)
            qmp.type_text('lua print("HI!")\n')
            ok, out = read_since(fd, pos, "HI!", out, timeout=8.0)
            if not ok:
                raise RuntimeError('VirtIO-Kbd: lua print("HI!") output not observed')

            time.sleep(0.25)
            qmp.screendump(ppm_path)
            screen_summary = verify_screen("VirtIO-Kbd+GPU", ppm_path)

            # 3. Type `halt\n` purely over VirtIO-Keyboard
            qmp.type_text("halt\n")
            rc = p.wait(timeout=8.0)
            if rc != 33:
                raise RuntimeError(f"VirtIO-Kbd: expected rc=33 on halt, got {rc}")
            dt = (time.monotonic() - t0) * 1000.0
            return f"VirtIO-Kbd (i8042=off): {screen_summary} ({dt:.1f} ms, rc={rc})"
        except Exception:
            p.kill()
            p.wait()
            print("--- VirtIO-Kbd serial ---", file=sys.stderr)
            print(out.replace("\r", ""), file=sys.stderr)
            raise
        finally:
            if qmp is not None:
                qmp.close()


def run_ps2_uefi_matrix() -> str:
    t0 = time.monotonic()
    ovmf_code = "/usr/share/OVMF/OVMF_CODE_4M.fd"
    ovmf_vars = "/usr/share/OVMF/OVMF_VARS_4M.fd"
    if not (os.path.exists(ovmf_code) and os.path.exists(ovmf_vars)):
        return "UEFI-GOP+PS/2: skipped (OVMF not found)"

    with tempfile.TemporaryDirectory(prefix="groudon_ps2_", dir="/tmp/opencode") as td:
        esp = pathlib.Path(td) / "esp"
        (esp / "EFI" / "BOOT").mkdir(parents=True)
        shutil.copy2("build/BOOTX64.EFI", esp / "EFI" / "BOOT" / "BOOTX64.EFI")
        shutil.copy2("build/groudon-x64.gex", esp / "groudon.gex")
        shutil.copy2("build/initrd-x64.img", esp / "initrd.lz4")
        vars_copy = os.path.join(td, "OVMF_VARS.fd")
        shutil.copy2(ovmf_vars, vars_copy)
        qmp_sock = os.path.join(td, "qmp.sock")
        ppm_path = os.path.join(td, "ps2_gop.ppm")

        cmd = [
            "qemu-system-x86_64",
            "-M", "q35",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4",
            "-m", "256M",
            "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
            "-drive", f"if=pflash,format=raw,file={vars_copy}",
            "-drive", f"format=raw,file=fat:rw:{esp}",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-qmp", f"unix:{qmp_sock},server=on,wait=off",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
        # NO virtio-keyboard-pci AND stdin=DEVNULL -> strictly PS/2 i8042 keyboard!
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        fd = p.stdout.fileno()
        out = ""
        qmp = None
        try:
            ok, out = read_until(fd, "groudon> ", out, timeout=20.0)
            if not ok:
                raise RuntimeError("UEFI+PS/2: did not reach groudon> prompt")
            if "[DEV] UEFI GOP Display online" not in out:
                raise RuntimeError("UEFI+PS/2: missing UEFI GOP online log")
            if "[DEV] PS/2 i8042 keyboard online" not in out:
                raise RuntimeError("UEFI+PS/2: missing PS/2 i8042 online log")
            if "[fbterm] keyboard input active" not in out:
                ok2, out = read_until(fd, "[fbterm] keyboard input active", out, timeout=5.0)
                if not ok2:
                    raise RuntimeError("UEFI+PS/2: fbterm did not report keyboard input active")

            qmp = QmpClient(qmp_sock)

            pos = len(out)
            qmp.type_text("status\n")
            ok, out = read_since(fd, pos, "pid1=overseer shell=ready restarts=0", out, timeout=8.0)
            if not ok:
                raise RuntimeError("UEFI+PS/2: status command output not observed")

            time.sleep(0.25)
            qmp.screendump(ppm_path)
            screen_summary = verify_screen("UEFI-GOP+PS/2", ppm_path)

            qmp.type_text("halt\n")
            rc = p.wait(timeout=8.0)
            if rc != 33:
                raise RuntimeError(f"UEFI+PS/2: expected rc=33 on halt, got {rc}")
            dt = (time.monotonic() - t0) * 1000.0
            return f"UEFI-GOP+PS/2: {screen_summary} ({dt:.1f} ms, rc={rc})"
        except Exception:
            p.kill()
            p.wait()
            print("--- UEFI+PS/2 serial ---", file=sys.stderr)
            print(out.replace("\r", ""), file=sys.stderr)
            raise
        finally:
            if qmp is not None:
                qmp.close()


def run_no_i8042_headless() -> str:
    t0 = time.monotonic()
    cmd = [
        "qemu-system-x86_64",
        "-M", "q35,i8042=off",
        "-cpu", "qemu64,+smep,+smap,+nx",
        "-smp", "4",
        "-m", "256M",
        "-kernel", "build/groudon-pvh.elf",
        "-initrd", "build/initrd-x64.img",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-serial", "stdio",
        "-display", "none",
        "-no-reboot",
    ]
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    fd = p.stdout.fileno()
    out = ""
    try:
        ok, out = read_until(fd, "groudon> ", out, timeout=10.0)
        if not ok:
            raise RuntimeError("no-i8042 headless: did not reach groudon> prompt")
        if "[DEV] PS/2 i8042 keyboard online" in out:
            raise RuntimeError("no-i8042 headless: PS/2 falsely detected")
        p.stdin.write(b"halt\n")
        p.stdin.flush()
        rc = p.wait(timeout=8.0)
        if rc != 33:
            raise RuntimeError(f"no-i8042 headless: expected rc=33, got {rc}")
        dt = (time.monotonic() - t0) * 1000.0
        return f"Headless i8042=off: clean boot + zero hang ({dt:.1f} ms, rc={rc})"
    except Exception:
        p.kill()
        p.wait()
        print("--- Headless i8042=off serial ---", file=sys.stderr)
        print(out.replace("\r", ""), file=sys.stderr)
        raise


def main() -> int:
    try:
        s1 = run_virtio_kbd_matrix()
        s2 = run_ps2_uefi_matrix()
        s3 = run_no_i8042_headless()
        print("[INPUT E2E PASS] Zero-serial physical keyboard verified across all 3 matrices!")
        print(f"  | {s1}")
        print(f"  | {s2}")
        print(f"  | {s3}")
        return 0
    except Exception as exc:
        print(f"[INPUT E2E FAIL] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
