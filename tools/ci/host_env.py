#!/usr/bin/env python3
"""Cross-machine host discovery & preflight checks for Groudon build/test scripts.

Resolves toolchain binaries (kyogre, hydro), UEFI firmware (OVMF, AAVMF),
QEMU commands, and writable temporary directories across Linux distros
(Arch, Debian/Ubuntu, Fedora/RHEL) and macOS (Homebrew), while always
honoring explicit environment overrides.
"""

from __future__ import annotations

import argparse
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

OVMF_PAIRS: tuple[tuple[str, str], ...] = (
    # Debian / Ubuntu (4 MiB)
    ("/usr/share/OVMF/OVMF_CODE_4M.fd", "/usr/share/OVMF/OVMF_VARS_4M.fd"),
    # Arch Linux (edk2-ovmf)
    ("/usr/share/edk2/x64/OVMF_CODE.4m.fd", "/usr/share/edk2/x64/OVMF_VARS.4m.fd"),
    ("/usr/share/OVMF/x64/OVMF_CODE.4m.fd", "/usr/share/OVMF/x64/OVMF_VARS.4m.fd"),
    # Debian / Ubuntu (2 MiB)
    ("/usr/share/OVMF/OVMF_CODE.fd", "/usr/share/OVMF/OVMF_VARS.fd"),
    # Fedora / RHEL
    ("/usr/share/edk2/ovmf/OVMF_CODE.fd", "/usr/share/edk2/ovmf/OVMF_VARS.fd"),
    # QEMU bundled (Linux / macOS Homebrew)
    ("/usr/share/qemu/edk2-x86_64-code.fd", "/usr/share/qemu/edk2-i386-vars.fd"),
    ("/opt/homebrew/share/qemu/edk2-x86_64-code.fd", "/opt/homebrew/share/qemu/edk2-i386-vars.fd"),
    ("/usr/local/share/qemu/edk2-x86_64-code.fd", "/usr/local/share/qemu/edk2-i386-vars.fd"),
)

AAVMF_PAIRS: tuple[tuple[str, str], ...] = (
    # Debian / Ubuntu / Arch symlink
    ("/usr/share/AAVMF/AAVMF_CODE.fd", "/usr/share/AAVMF/AAVMF_VARS.fd"),
    # Arch Linux (edk2-armvirt)
    ("/usr/share/edk2/aarch64/QEMU_EFI.fd", "/usr/share/edk2/aarch64/QEMU_VARS.fd"),
    # Fedora / RHEL
    ("/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw", "/usr/share/edk2/aarch64/vars-template-pflash.raw"),
    # QEMU bundled (Linux / macOS Homebrew)
    ("/usr/share/qemu/edk2-aarch64-code.fd", "/usr/share/qemu/edk2-arm-vars.fd"),
    ("/opt/homebrew/share/qemu/edk2-aarch64-code.fd", "/opt/homebrew/share/qemu/edk2-arm-vars.fd"),
    ("/usr/local/share/qemu/edk2-aarch64-code.fd", "/usr/local/share/qemu/edk2-arm-vars.fd"),
)

AAVMF_CODE_ONLY: tuple[str, ...] = (
    "/usr/share/qemu-efi-aarch64/QEMU_EFI.fd",
)


def _find_tool(env_var: str, binary_name: str) -> Path | None:
    override = os.environ.get(env_var, "").strip()
    if override:
        p = Path(override).expanduser()
        if p.is_file():
            return p
        found = shutil.which(override)
        return Path(found) if found else p

    candidates = [
        ROOT.parent / "kyogre" / binary_name,
        Path.home() / "projects" / "kyogre" / binary_name,
        Path.home() / "Projects" / "kyogre" / binary_name,
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand

    which = shutil.which(binary_name)
    if which:
        return Path(which)
    return None


def find_kyogre() -> Path:
    found = _find_tool("KYOGRE", "kyogre")
    if found is not None:
        return found
    raise FileNotFoundError(
        "Could not locate `kyogre` binary. Set KYOGRE=/path/to/kyogre or place the "
        "kyogre checkout beside groudon (../kyogre/kyogre)."
    )


def find_hydro() -> Path:
    found = _find_tool("HYDRO", "hydro")
    if found is not None:
        return found
    raise FileNotFoundError(
        "Could not locate `hydro` binary. Set HYDRO=/path/to/hydro or place the "
        "kyogre checkout beside groudon (../kyogre/hydro)."
    )


def find_ovmf() -> tuple[Path | None, Path | None]:
    code_env = os.environ.get("OVMF_CODE", "").strip()
    vars_env = os.environ.get("OVMF_VARS", "").strip()
    if code_env:
        c = Path(code_env).expanduser()
        v = Path(vars_env).expanduser() if vars_env else None
        if c.is_file():
            return c, (v if v and v.is_file() else None)
    for code_s, vars_s in OVMF_PAIRS:
        c, v = Path(code_s), Path(vars_s)
        if c.is_file() and v.is_file():
            return c, v
    for code_s, _ in OVMF_PAIRS:
        c = Path(code_s)
        if c.is_file():
            return c, None
    return None, None


def find_aavmf() -> tuple[Path | None, Path | None]:
    code_env = os.environ.get("AAVMF_CODE", "").strip()
    vars_env = os.environ.get("AAVMF_VARS", "").strip()
    if code_env:
        c = Path(code_env).expanduser()
        v = Path(vars_env).expanduser() if vars_env else None
        if c.is_file():
            return c, (v if v and v.is_file() else None)
    for code_s, vars_s in AAVMF_PAIRS:
        c, v = Path(code_s), Path(vars_s)
        if c.is_file() and v.is_file():
            return c, v
    for code_s in [p[0] for p in AAVMF_PAIRS] + list(AAVMF_CODE_ONLY):
        c = Path(code_s)
        if c.is_file():
            return c, None
    return None, None


def qemu_cmd(arch: str = "x86_64") -> list[str]:
    if arch == "x86_64":
        raw = os.environ.get("QEMU_X64", "qemu-system-x86_64").strip()
    elif arch == "aarch64":
        raw = os.environ.get("QEMU_ARM64", "qemu-system-aarch64").strip()
    else:
        raise ValueError(f"unsupported arch: {arch}")
    return shlex.split(raw)


def temp_root() -> str | None:
    opencode_tmp = Path("/tmp/opencode")
    if opencode_tmp.is_dir() and os.access(opencode_tmp, os.W_OK):
        return str(opencode_tmp)
    return None


def temp_dir(prefix: str) -> tempfile.TemporaryDirectory[str]:
    return tempfile.TemporaryDirectory(prefix=prefix, dir=temp_root())


def _qemu_query(cmd_prefix: list[str], flag: str) -> str:
    try:
        proc = subprocess.run(
            [cmd_prefix[0], flag, "help"],
            capture_output=True,
            text=True,
            timeout=5.0,
        )
        return (proc.stdout or "") + "\n" + (proc.stderr or "")
    except Exception:
        return ""


def probe_qemu_x64_caps() -> dict[str, object]:
    cmd = qemu_cmd("x86_64")
    exe = shutil.which(cmd[0])
    if not exe:
        return {
            "exe": None,
            "has_virtio_gpu_pci": False,
            "has_virtio_gpu_device": False,
            "gui_displays": [],
        }
    dev_help = _qemu_query(cmd, "-device")
    disp_help = _qemu_query(cmd, "-display")
    gui_backends = []
    for line in disp_help.splitlines():
        tok = line.strip()
        if tok in ("gtk", "sdl", "cocoa", "dbus", "spice-app"):
            gui_backends.append(tok)
    return {
        "exe": exe,
        "has_virtio_gpu_pci": '"virtio-gpu-pci"' in dev_help,
        "has_virtio_gpu_device": '"virtio-gpu-device"' in dev_help,
        "gui_displays": gui_backends,
    }


def check_gui_prereqs() -> int:
    caps = probe_qemu_x64_caps()
    problems: list[str] = []
    if not caps["exe"]:
        problems.append("qemu-system-x86_64 not found on PATH")
    else:
        if not caps["has_virtio_gpu_pci"] or not caps["has_virtio_gpu_device"]:
            missing = []
            if not caps["has_virtio_gpu_pci"]:
                missing.append("virtio-gpu-pci")
            if not caps["has_virtio_gpu_device"]:
                missing.append("virtio-gpu-device")
            problems.append(
                f"QEMU is missing VirtIO-GPU module(s): {', '.join(missing)} "
                "(Arch: `sudo pacman -S qemu-hw-display-virtio-gpu qemu-hw-display-virtio-gpu-pci` "
                "or `qemu-desktop`)"
            )
        if not caps["gui_displays"]:
            problems.append(
                "QEMU has no graphical display backend installed (only `-display none`). "
                "(Arch: `sudo pacman -S qemu-ui-gtk` or `qemu-desktop`; "
                "Debian/Ubuntu: `sudo apt install qemu-system-gui`)"
            )
    if problems:
        for p in problems:
            print(f"[GUI PREFLIGHT FAIL] {p}", file=sys.stderr)
        return 1
    return 0


def run_doctor() -> int:
    ok = True
    print("[GROUDON DOCTOR] Host environment discovery:")

    ky = _find_tool("KYOGRE", "kyogre")
    hy = _find_tool("HYDRO", "hydro")
    if ky:
        print(f"  [OK  ] KYOGRE          = {ky}")
    else:
        print("  [FAIL] KYOGRE          = not found (set KYOGRE=... or checkout ../kyogre)")
        ok = False
    if hy:
        print(f"  [OK  ] HYDRO           = {hy}")
    else:
        print("  [FAIL] HYDRO           = not found (set HYDRO=... or checkout ../kyogre)")
        ok = False

    kahlua = ROOT / "user" / "kahlua" / "kahlua" / "kahlua_lib.asm"
    if kahlua.is_file():
        print(f"  [OK  ] submodule       = user/kahlua initialized")
    else:
        print("  [FAIL] submodule       = user/kahlua missing (run: git submodule update --init)")
        ok = False

    caps = probe_qemu_x64_caps()
    if caps["exe"]:
        gpu_ok = caps["has_virtio_gpu_pci"] and caps["has_virtio_gpu_device"]
        gui_list = ", ".join(caps["gui_displays"]) if caps["gui_displays"] else "none"
        print(f"  [OK  ] QEMU_X64        = {caps['exe']} (gui={gui_list}, virtio-gpu={'yes' if gpu_ok else 'INCOMPLETE'})")
        if not gpu_ok:
            print(
                "  [WARN] virtio-gpu      = missing virtio-gpu-pci or virtio-gpu-device "
                "(Arch: sudo pacman -S qemu-hw-display-virtio-gpu qemu-hw-display-virtio-gpu-pci)"
            )
        if not caps["gui_displays"]:
            print(
                "  [WARN] run-gui         = no GUI display backend in QEMU "
                "(Arch: sudo pacman -S qemu-ui-gtk; Debian/Ubuntu: qemu-system-gui)"
            )
    else:
        print("  [FAIL] QEMU_X64        = qemu-system-x86_64 not found")
        ok = False

    arm_cmd = qemu_cmd("aarch64")
    arm_exe = shutil.which(arm_cmd[0])
    if arm_exe:
        print(f"  [OK  ] QEMU_ARM64      = {arm_exe}")
    else:
        print("  [INFO] QEMU_ARM64      = not installed (aarch64 runtime tests skipped)")

    ovmf_c, ovmf_v = find_ovmf()
    if ovmf_c:
        print(f"  [OK  ] OVMF            = {ovmf_c} / {ovmf_v or '(no vars)'}")
    else:
        print("  [WARN] OVMF            = not found (x86_64 UEFI tests need edk2-ovmf / ovmf)")

    aavmf_c, aavmf_v = find_aavmf()
    if aavmf_c:
        print(f"  [OK  ] AAVMF           = {aavmf_c} / {aavmf_v or '(no vars)'}")
    else:
        print("  [INFO] AAVMF           = not found (aarch64 UEFI tests skipped)")

    for tool in ("ld", "openssl"):
        p = shutil.which(tool)
        if p:
            print(f"  [OK  ] {tool:15s} = {p}")
        else:
            print(f"  [WARN] {tool:15s} = not found")

    print(f"  [OK  ] temp_root       = {temp_root() or tempfile.gettempdir()}")
    return 0 if ok else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Groudon cross-machine environment probe")
    ap.add_argument("--doctor", action="store_true", help="Print full host environment report")
    ap.add_argument("--check-gui", action="store_true", help="Verify QEMU GUI + VirtIO-GPU prereqs")
    args = ap.parse_args()
    if args.check_gui:
        return check_gui_prereqs()
    return run_doctor()


if __name__ == "__main__":
    sys.exit(main())
