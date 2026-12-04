#!/usr/bin/env python3
"""Groudon G3 ELF64 strict W^X binary inspector.
Verifies:
- ELF64 LE ET_EXEC with expected e_machine (EM_X86_64=62 or EM_AARCH64=183)
- Exactly 3 PT_LOAD segments: PF_R|PF_X (.text), PF_R (.rodata), PF_R|PF_W (.data+.bss)
- Zero PF_W|PF_X segments
- 4 KiB page separation between all PT_LOAD segments, offset/vaddr congruence, p_filesz <= p_memsz
- e_entry strictly inside file-backed PF_R|PF_X segment
- Non-executable PT_GNU_STACK (PF_R|PF_W)
- Zero section headers / zero GOT / zero PLT
"""

import argparse
import struct
import sys
from pathlib import Path

EM_MAP = {"x86_64": 62, "aarch64": 183}
PT_LOAD = 1
PT_GNU_STACK = 0x6474E551
PF_X, PF_W, PF_R = 1, 2, 4
KERNEL_VBASE = 0xFFFFFFFF80000000


def fail(msg: str) -> None:
    print(f"[G3 W^X FAIL] {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=sorted(EM_MAP))
    ap.add_argument("elf", type=Path)
    args = ap.parse_args()

    data = args.elf.read_bytes()
    if len(data) < 64:
        fail(f"{args.elf}: file too small ({len(data)} bytes)")

    ident = data[:16]
    if ident[:4] != b"\x7fELF":
        fail(f"{args.elf}: bad ELF magic")
    if ident[4] != 2 or ident[5] != 1 or ident[6] != 1:
        fail(f"{args.elf}: must be ELF64 LSB version 1")

    (
        e_type,
        e_machine,
        e_version,
        e_entry,
        e_phoff,
        e_shoff,
        e_flags,
        e_ehsize,
        e_phentsize,
        e_phnum,
        e_shentsize,
        e_shnum,
        e_shstrndx,
    ) = struct.unpack_from("<HHIQQQIHHHHHH", data, 16)

    if e_type != 2:
        fail(f"{args.elf}: expected ET_EXEC (2), got {e_type}")
    if e_machine != EM_MAP[args.arch]:
        fail(f"{args.elf}: expected e_machine={EM_MAP[args.arch]}, got {e_machine}")
    if e_ehsize != 64 or e_phentsize != 56:
        fail(f"{args.elf}: unexpected ehsize/phentsize ({e_ehsize}/{e_phentsize})")
    if e_shoff != 0 or e_shnum != 0:
        fail(f"{args.elf}: expected 0 section headers in single-image --emit bin ELF")

    loads = []
    gnu_stacks = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if off + 56 > len(data):
            fail(f"{args.elf}: phdr[{i}] out of bounds")
        p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = (
            struct.unpack_from("<IIQQQQQQ", data, off)
        )
        if p_type == PT_LOAD:
            loads.append((p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align))
        elif p_type == PT_GNU_STACK:
            gnu_stacks.append((p_flags, p_offset, p_vaddr, p_filesz, p_memsz))

    if len(loads) != 3:
        fail(f"{args.elf}: expected exactly 3 PT_LOAD segments (RX, RO, RW), got {len(loads)}")

    expected_flags = [PF_R | PF_X, PF_R, PF_R | PF_W]
    prev_page_end = 0
    rx_range = None
    for idx, seg in enumerate(loads):
        p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = seg
        if (p_flags & (PF_W | PF_X)) == (PF_W | PF_X):
            fail(f"{args.elf}: PT_LOAD[{idx}] is RWX!")
        if p_flags != expected_flags[idx]:
            fail(f"{args.elf}: PT_LOAD[{idx}] flags={p_flags:#x}, expected {expected_flags[idx]:#x}")
        if p_filesz > p_memsz:
            fail(f"{args.elf}: PT_LOAD[{idx}] filesz ({p_filesz}) > memsz ({p_memsz})")
        if p_offset + p_filesz > len(data):
            fail(f"{args.elf}: PT_LOAD[{idx}] extends past EOF")
        if p_align < 0x1000 or (p_align & (p_align - 1)) != 0:
            fail(f"{args.elf}: PT_LOAD[{idx}] bad p_align={p_align:#x}")
        if (p_offset & 0xFFF) != (p_vaddr & 0xFFF):
            fail(f"{args.elf}: PT_LOAD[{idx}] offset/vaddr not 4 KiB congruent")
        if p_vaddr < KERNEL_VBASE:
            fail(f"{args.elf}: PT_LOAD[{idx}] vaddr {p_vaddr:#x} below KERNEL_VBASE")

        page_start = p_vaddr & ~0xFFF
        page_end = (p_vaddr + p_memsz + 0xFFF) & ~0xFFF
        if idx > 0 and page_start < prev_page_end:
            fail(f"{args.elf}: PT_LOAD[{idx}] shares a 4 KiB page with PT_LOAD[{idx - 1}]")
        prev_page_end = page_end
        if idx == 0:
            rx_range = (p_vaddr, p_vaddr + p_filesz)

    if not (rx_range[0] <= e_entry < rx_range[1]):
        fail(f"{args.elf}: e_entry={e_entry:#x} outside file-backed RX segment [{rx_range[0]:#x}, {rx_range[1]:#x})")

    if len(gnu_stacks) != 1 or gnu_stacks[0][0] != (PF_R | PF_W):
        fail(f"{args.elf}: missing or executable PT_GNU_STACK")

    print(
        f"[G3 W^X PASS] {args.elf} ({args.arch}): 3 page-disjoint PT_LOAD (RX/RO/RW), "
        f"NX stack, entry={e_entry:#x}, size={len(data)} B"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
