#!/usr/bin/env python3
"""Groudon Gate G1: Whole-program static kernel stack safety verifier.
Proves across BOTH sysv_x64 and aapcs64 via `kyogre check --emit gex --prune --no-simd --contracts`:
  max(foreground_root_stack) + max(trap_irq_root_stack) + 2 * sizeof(TrapFrame) <= 12,288 B (12 KiB)
on 16 KiB VM_GUARD_BOTH kernel stacks (>= 4 KiB hard reserve), with 0 violated, 0 unproven, 0 findings.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

from host_env import find_kyogre

ROOT = Path(__file__).resolve().parents[2]
G1_LIMIT_BYTES = 12288
TRAPFRAME_SIZES = {"sysv_x64": 192, "aapcs64": 304}

FOREGROUND_ROOTS = {
    "sysv_x64": ("kmain_mod.kmain_init", "ktest_mod.ktest_main", "smp_core.ap_entry_high"),
    "aapcs64": ("kmain_mod.kmain_init", "ktest_mod.ktest_main", "smp_core.ap_entry_high"),
}
IRQ_TRAP_ROOTS = {
    "sysv_x64": ("traps.x64_trap_common", "traps.x64_syscall_entry"),
    "aapcs64": ("traps.a64_vec_spx_sync", "traps.a64_vec_spx_irq"),
}

PROVEN_RE = re.compile(r'^\[PROVEN\s*\]\s+(\S+)\s+\([^)]+\)\s+.*stack peak=(\d+),')
SUMMARY_RE = re.compile(r'^#\s+check summary:\s+(\d+)\s+proven,\s+(\d+)\s+violated,\s+(\d+)\s+unproven,\s+(\d+)\s+findings')


def fail(msg: str) -> None:
    print(f"[G1 FAIL] {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kyogre", default=None)
    ap.add_argument("--spine", default="src/spine.asm")
    args = ap.parse_args()
    kyogre = args.kyogre or str(find_kyogre())

    proc = subprocess.run(
        [
            kyogre, "check", "--emit", "gex", "--prune", "--no-simd", "-I", "build",
            "--target", "sysv_x64,aapcs64", "--contracts", args.spine,
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        print(proc.stdout, file=sys.stderr)
        print(proc.stderr, file=sys.stderr)
        fail(f"kyogre check exited {proc.returncode}")

    peaks: dict[str, dict[str, int]] = {"sysv_x64": {}, "aapcs64": {}}
    summaries: dict[str, tuple[int, int, int, int]] = {}
    cur_tgt = None

    for line in proc.stdout.splitlines():
        if line.startswith("# target:"):
            cur_tgt = line.split(":", 1)[1].strip()
            continue
        if cur_tgt not in peaks:
            continue
        m = PROVEN_RE.match(line)
        if m:
            peaks[cur_tgt][m.group(1)] = int(m.group(2))
            continue
        ms = SUMMARY_RE.match(line)
        if ms:
            summaries[cur_tgt] = tuple(int(g) for g in ms.groups())

    for tgt in ("sysv_x64", "aapcs64"):
        if tgt not in summaries:
            fail(f"missing check summary for target {tgt}")
        proven, violated, unproven, findings = summaries[tgt]
        if violated or unproven or findings:
            fail(f"{tgt}: non-zero violations/unproven/findings ({summaries[tgt]})")

        fg_peaks = {}
        for name in FOREGROUND_ROOTS[tgt]:
            if name not in peaks[tgt]:
                fail(f"{tgt}: required foreground root `{name}` missing from contract proof")
            fg_peaks[name] = peaks[tgt][name]

        irq_peaks = {}
        for name in IRQ_TRAP_ROOTS[tgt]:
            if name not in peaks[tgt]:
                fail(f"{tgt}: required trap/IRQ root `{name}` missing from contract proof")
            irq_peaks[name] = peaks[tgt][name]

        max_fg = max(fg_peaks.values())
        max_irq = max(irq_peaks.values())
        tf2 = 2 * TRAPFRAME_SIZES[tgt]
        total = max_fg + max_irq + tf2
        headroom = G1_LIMIT_BYTES - total

        if total > G1_LIMIT_BYTES:
            fail(
                f"{tgt}: G1 stack bound EXCEEDED: fg({max_fg}) + irq({max_irq}) + 2*TF({tf2}) "
                f"= {total} B > {G1_LIMIT_BYTES} B"
            )

        print(
            f"[G1 PASS] {tgt:8s}: {proven} proven, 0 findings | "
            f"fg={max_fg} B + irq={max_irq} B + 2*TF={tf2} B = {total} B <= {G1_LIMIT_BYTES} B "
            f"(headroom={headroom} B + 4096 B hard reserve)"
        )

    return 0


if __name__ == "__main__":
    sys.exit(main())
