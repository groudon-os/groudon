#!/usr/bin/env python3
"""Groudon G3 GEX1 strict W^X binary inspector.
Verifies:
- GEX1 magic ("GEX1"), arch (1=x86_64, 2=aarch64), kind=GEX_KIND_KERNEL(1)
- page_shift=12 (4 KiB), flags=GEX_F_FIXED(1), abi_version major == 1
- image_base == 0xFFFF_FFFF_8000_0000, file_bytes == len(data)
- Castagnoli CRC32C match over [0 .. 64 + seg_count*32 + ext_count*16) with [0x3C..0x40)=0
- Header isolation (all file-backed segments start at >= 4096)
- Strictly ascending, disjoint, page-aligned SEG_RX / SEG_RO / SEG_RW segments
- entry_rva strictly inside a file-backed SEG_RX segment
"""

import argparse
import struct
import sys
from pathlib import Path

ARCH_MAP = {"x86_64": 1, "aarch64": 2}
GEX_MAGIC = 0x31584547
KERNEL_VBASE = 0xFFFFFFFF80000000
SEG_NAMES = {1: "SEG_RX", 2: "SEG_RO", 3: "SEG_RO_REL", 4: "SEG_RW"}


def crc32c(buf: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in buf:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if (crc & 1) else 0)
    return crc ^ 0xFFFFFFFF


def fail(msg: str) -> None:
    print(f"[G3 GEX1 FAIL] {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=sorted(ARCH_MAP))
    ap.add_argument("--kind", default="kernel", choices=("kernel", "user"))
    ap.add_argument("gex", type=Path)
    args = ap.parse_args()

    data = args.gex.read_bytes()
    if len(data) < 64:
        fail(f"{args.gex}: file too small ({len(data)} B)")

    (
        magic, arch, kind, page_shift, seg_count, ext_count,
        p0, p1, p2, flags, abi_ver, stack_bytes,
        image_base, entry_rva, image_span, file_bytes,
        reserved0, hdr_crc,
    ) = struct.unpack_from("<IBBBBBBBBIIIQQQQII", data, 0)

    if magic != GEX_MAGIC:
        fail(f"{args.gex}: bad magic {magic:#x}")
    if arch != ARCH_MAP[args.arch]:
        fail(f"{args.gex}: expected arch={ARCH_MAP[args.arch]}, got {arch}")
    exp_kind = 1 if args.kind == "kernel" else 2
    if kind != exp_kind:
        fail(f"{args.gex}: expected kind={exp_kind} ({args.kind}), got {kind}")
    if page_shift != 12:
        fail(f"{args.gex}: expected page_shift=12, got {page_shift}")
    if not (1 <= seg_count <= 8) or ext_count > 8:
        fail(f"{args.gex}: invalid seg_count={seg_count} or ext_count={ext_count}")
    if (p0 | p1 | p2 | reserved0) != 0:
        fail(f"{args.gex}: non-zero reserved/pad fields")
    exp_flags = 1 if args.kind == "kernel" else 2
    if flags != exp_flags:
        fail(f"{args.gex}: expected flags={exp_flags:#x}, got {flags:#x}")
    if (abi_ver >> 16) != 1:
        fail(f"{args.gex}: unsupported abi_version={abi_ver:#x}")
    if args.kind == "kernel":
        if stack_bytes != 0:
            fail(f"{args.gex}: kernel image must have stack_bytes=0, got {stack_bytes}")
        if image_base != KERNEL_VBASE:
            fail(f"{args.gex}: expected image_base={KERNEL_VBASE:#x}, got {image_base:#x}")
    else:
        if image_base != 0:
            fail(f"{args.gex}: user PIC image must have image_base=0, got {image_base:#x}")
    if file_bytes != len(data):
        fail(f"{args.gex}: file_bytes={file_bytes} != actual {len(data)}")

    meta_end = 64 + seg_count * 32 + ext_count * 16
    if meta_end > 4096 or meta_end > len(data):
        fail(f"{args.gex}: meta_end={meta_end} out of bounds")

    crc_buf = bytearray(data[:meta_end])
    crc_buf[0x3C:0x40] = b"\x00\x00\x00\x00"
    got_crc = crc32c(bytes(crc_buf))
    if got_crc != hdr_crc:
        fail(f"{args.gex}: CRC32C mismatch (header={hdr_crc:#x}, computed={got_crc:#x})")

    prev_va_end = 0
    prev_fo_end = 4096
    entry_ok = False
    seg_desc = []
    for i in range(seg_count):
        vaddr_rva, mem_size, file_off, file_size, skind, sflags, spad = struct.unpack_from(
            "<QQQIBBH", data, 64 + i * 32
        )
        if skind not in SEG_NAMES or spad != 0 or mem_size == 0:
            fail(f"{args.gex}: bad segment[{i}] kind={skind} pad={spad} mem_size={mem_size}")
        if (vaddr_rva & 0xFFF) or (mem_size & 0xFFF) or (file_off & 0xFFF):
            fail(f"{args.gex}: segment[{i}] not 4 KiB page-aligned")
        if vaddr_rva < prev_va_end or vaddr_rva + mem_size > image_span:
            fail(f"{args.gex}: segment[{i}] VA overlap or exceeds image_span")
        prev_va_end = vaddr_rva + mem_size
        if file_size > mem_size:
            fail(f"{args.gex}: segment[{i}] file_size > mem_size")
        if skind in (1, 2, 3):
            if file_size != mem_size or file_off < 4096:
                fail(f"{args.gex}: {SEG_NAMES[skind]} segment[{i}] invalid file backing")
        if file_size > 0:
            if file_off < prev_fo_end or file_off + file_size > file_bytes:
                fail(f"{args.gex}: segment[{i}] file range overlaps header or prior segment")
            prev_fo_end = (file_off + file_size + 0xFFF) & ~0xFFF
        if skind == 1 and vaddr_rva <= entry_rva < vaddr_rva + file_size:
            entry_ok = True
        seg_desc.append(f"{SEG_NAMES[skind]}@{vaddr_rva:#x}({file_size:#x}/{mem_size:#x})")

    if not entry_ok:
        fail(f"{args.gex}: entry_rva={entry_rva:#x} not inside any SEG_RX segment")

    print(
        f"[G3 GEX1 PASS] {args.gex} ({args.arch}): crc32c={hdr_crc:#010x}, "
        f"segs=[{', '.join(seg_desc)}], exts={ext_count}, entry={image_base + entry_rva:#x}, size={len(data)} B"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
