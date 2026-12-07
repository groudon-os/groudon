#!/usr/bin/env python3
"""Groudon G0 no-SIMD verification gate.
Disassembles the executable PT_LOAD[0] of groudon-{x64,arm64}.elf and verifies
zero FP/SIMD/vector instructions exist outside fpu.asm symbol ranges.
"""

from __future__ import annotations

import argparse
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

PT_LOAD = 1
PF_X = 1

# Regexes matching vector/FP register operands or opcodes in disassembly output
X64_SIMD_RE = re.compile(
    r'\b(?:xmm|ymm|zmm|mm)[0-7]?\d?\b|\b(?:st\([0-7]\)|finit|fninit|fxsave|fxrstor|xsave|xrstor|fld|fst|fadd|fmul|vmov|vadd|vmul|movaps|movups|movdqa|movdqu|pxor|pand|por)\b',
    re.IGNORECASE,
)
ARM64_SIMD_RE = re.compile(
    r'\b(?:v|q|d|s|h|b)(?:[0-9]|[12][0-9]|3[01])(?:\.[0-9]*[bhsdq])?\b|\b(?:fmov|fadd|fsub|fmul|fdiv|fcmp|fcvt|ld1|st1|dup|ext|tbl|uqadd)\b',
    re.IGNORECASE,
)
# Exclude false positives on ARM64 branch mnemonics like b.eq / b.ne / b0 (labels)
ARM64_REG_RE = re.compile(
    r'(?:^|[\s,\[\{])(?:[vqdh](?:[0-9]|[12][0-9]|3[01])(?:\.[0-9]*[bhsdq])?|s(?:[0-9]|[12][0-9]|3[01])(?![_\d]))(?=$|[\s,\]\}!])'
)
ARM64_FP_MNEM_RE = re.compile(
    r'^\s*[0-9a-f]+:\s+[0-9a-f ]+\s+(?:f[a-z]+|v[a-z]+|ld[1-4]|st[1-4]|dup|ins|umov|smov|ext|tbl|tbx|aes[a-z]+|sha[a-z]+|pmull)\b',
    re.IGNORECASE,
)
DIS_LINE_RE = re.compile(r'^\s*([0-9a-fA-F]+):\s+(.*)$')


def find_objdump() -> str:
    for cand in ("llvm-objdump", "/home/linuxbrew/.linuxbrew/bin/llvm-objdump", "objdump"):
        p = shutil.which(cand)
        if p:
            return p
    print("[G0 no-simd FAIL] neither llvm-objdump nor objdump found", file=sys.stderr)
    sys.exit(1)


def parse_fpu_ranges(map_path: Path | None) -> list[tuple[int, int]]:
    if not map_path or not map_path.exists():
        return []
    ranges = []
    for line in map_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        if "fpu.asm" in line or "fpu." in line:
            m = re.findall(r'0x([0-9a-fA-F]+)', line)
            if len(m) >= 2:
                ranges.append((int(m[0], 16), int(m[1], 16)))
    return ranges


def in_ranges(addr: int, ranges: list[tuple[int, int]]) -> bool:
    return any(lo <= addr < hi for lo, hi in ranges)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=("x86_64", "aarch64"))
    ap.add_argument("--map", type=Path, default=None)
    ap.add_argument("elf", type=Path)
    args = ap.parse_args()

    data = args.elf.read_bytes()
    e_entry, e_phoff = struct.unpack_from("<QQ", data, 24)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)

    rx_seg = None
    for i in range(e_phnum):
        p_type, p_flags, p_offset, p_vaddr, _, p_filesz, _, _ = struct.unpack_from(
            "<IIQQQQQQ", data, e_phoff + i * e_phentsize
        )
        if p_type == PT_LOAD and (p_flags & PF_X):
            rx_seg = (p_offset, p_vaddr, p_filesz)
            break

    if rx_seg is None:
        print(f"[G0 no-simd FAIL] no executable PT_LOAD in {args.elf}", file=sys.stderr)
        return 1

    # Skip ELF/PHDR prefix inside PT_LOAD[0] by starting disassembly at e_entry
    p_offset, p_vaddr, p_filesz = rx_seg
    code_start = e_entry
    code_end = p_vaddr + p_filesz
    fpu_ranges = parse_fpu_ranges(args.map)

    objdump = find_objdump()
    cmd = [
        objdump,
        "-d",
        f"--start-address={hex(code_start)}",
        f"--stop-address={hex(code_end)}",
        str(args.elf),
    ]
    if "llvm-objdump" in objdump:
        if args.arch == "x86_64":
            cmd.insert(1, "--x86-asm-syntax=intel")
        cmd.insert(1, f"--triple={'x86_64-unknown-none' if args.arch == 'x86_64' else 'aarch64-unknown-none'}")

    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"[G0 no-simd FAIL] objdump failed: {proc.stderr}", file=sys.stderr)
        return 1

    violations = []
    insn_count = 0
    for line in proc.stdout.splitlines():
        m = DIS_LINE_RE.match(line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        rest = m.group(2)
        insn_count += 1
        if in_ranges(addr, fpu_ranges):
            continue
        if args.arch == "x86_64":
            if X64_SIMD_RE.search(rest):
                violations.append(f"{hex(addr)}: {rest.strip()}")
        else:
            # Strip hex encoding bytes before matching operands
            if ARM64_FP_MNEM_RE.match(line) or ARM64_REG_RE.search(rest[12:]):
                violations.append(f"{hex(addr)}: {rest.strip()}")

    if insn_count == 0:
        print(f"[G0 no-simd FAIL] 0 instructions disassembled from {args.elf}", file=sys.stderr)
        return 1

    if violations:
        print(f"[G0 no-simd FAIL] {len(violations)} SIMD/FP instruction(s) in {args.elf}:", file=sys.stderr)
        for v in violations[:20]:
            print(f"  {v}", file=sys.stderr)
        return 1

    print(f"[G0 no-simd PASS] {args.elf} ({args.arch}): {insn_count} insns scanned, 0 SIMD/FP opcodes.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
