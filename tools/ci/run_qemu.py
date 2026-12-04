#!/usr/bin/env python3
"""Deterministic QEMU runner & exit-code normalizer for Groudon CI.
- x86_64: isa-debug-exit at 0xF4 (raw 33 = PASS -> 0, raw 35 = FAIL -> 1, raw 37 = PANIC -> 2)
- aarch64: [KTEST-RESULT] PASS + PSCI SYSTEM_OFF -> 0
"""

import argparse
import subprocess
import sys
import time
from pathlib import Path


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=("x86_64", "aarch64"))
    ap.add_argument("--image", required=True, type=Path)
    ap.add_argument("--expect", required=True)
    ap.add_argument("--forbid", default=None)
    ap.add_argument("--expect-fail", action="store_true")
    ap.add_argument("--append", default="")
    ap.add_argument("--cpu", default=None)
    ap.add_argument("--smp", type=int, default=1)
    ap.add_argument("--mem", default="128M")
    ap.add_argument("--timeout", type=float, default=5.0)
    args = ap.parse_args()

    if args.arch == "x86_64":
        cpu = args.cpu or "qemu64,+smep,+smap,+nx,+pcid,+invpcid"
        cmd = [
            "qemu-system-x86_64",
            "-M", "q35",
            "-cpu", cpu,
            "-smp", str(args.smp),
            "-m", args.mem,
            "-kernel", str(args.image),
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
            "-no-shutdown",
        ]
    else:
        cpu = args.cpu or "max"
        cmd = [
            "qemu-system-aarch64",
            "-M", "virt,gic-version=3",
            "-cpu", cpu,
            "-smp", str(args.smp),
            "-m", args.mem,
            "-kernel", str(args.image),
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]

    if args.append:
        cmd += ["-append", args.append]

    t0 = time.monotonic()
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=args.timeout)
    except subprocess.TimeoutExpired as exc:
        out = (exc.stdout or b"").decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        print(f"[QEMU TIMEOUT] {args.arch} exceeded {args.timeout}s\n--- serial ---\n{out}", file=sys.stderr)
        return 2
    elapsed_ms = (time.monotonic() - t0) * 1000.0

    serial = proc.stdout
    rc = proc.returncode

    if args.arch == "x86_64":
        expected_rc = 35 if args.expect_fail else 33
        exit_ok = (rc == expected_rc)
    else:
        if args.expect_fail:
            exit_ok = (rc == 0) and ("[KTEST-RESULT] FAIL" in serial or "[BOOT-FAIL]" in serial)
        else:
            exit_ok = (rc == 0) and ("[KTEST-RESULT] PASS" in serial)

    banner_ok = args.expect in serial
    forbid_ok = (args.forbid is None) or (args.forbid not in serial)

    if exit_ok and banner_ok and forbid_ok:
        print(f"[QEMU PASS] {args.arch} ({elapsed_ms:.1f} ms, raw_rc={rc}): matched `{args.expect}`")
        for line in serial.strip().splitlines():
            print(f"  | {line}")
        return 0

    print(
        f"[QEMU FAIL] {args.arch} ({elapsed_ms:.1f} ms, raw_rc={rc}): "
        f"exit_ok={exit_ok}, banner_ok={banner_ok}, forbid_ok={forbid_ok}",
        file=sys.stderr,
    )
    print("--- serial ---", file=sys.stderr)
    print(serial, file=sys.stderr)
    if proc.stderr:
        print("--- stderr ---", file=sys.stderr)
        print(proc.stderr, file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
