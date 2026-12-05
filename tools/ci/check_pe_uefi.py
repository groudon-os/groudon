#!/usr/bin/env python3
"""Groudon M2 Static Gate: Verify 100% PIC PE32+ UEFI Application images (BOOTX64.EFI / BOOTAA64.EFI).
Checks:
  - DOS MZ + PE\\0\\0 + PE32+ (0x020B) + Machine (0x8664 / 0xAA64) + Subsystem == 10 (EFI_APPLICATION)
  - Characteristics: EXECUTABLE_IMAGE set, RELOCS_STRIPPED clear, DLL clear
  - DllCharacteristics: HIGH_ENTROPY_VA | DYNAMIC_BASE | NX_COMPAT set
  - Strict W^X 4-section identity layout (.text RX, .rdata R, .data RW, .reloc R|DISCARDABLE)
  - 0 imports, EntryPoint inside .text, SizeOfImage == file length (4 KiB-aligned)
  - DataDirectory[5] (BASERELOC) valid, block sizes sum strictly to dir.size, 0 absolute relocations
"""

import argparse
import struct
import sys
from pathlib import Path

EXPECTED_MACHINE = {"x86_64": 0x8664, "aarch64": 0xAA64}
IMAGE_FILE_RELOCS_STRIPPED = 0x0001
IMAGE_FILE_EXECUTABLE_IMAGE = 0x0002
IMAGE_FILE_DLL = 0x2000
DLLCHAR_REQUIRED = 0x0020 | 0x0040 | 0x0100  # HIGH_ENTROPY_VA | DYNAMIC_BASE | NX_COMPAT

SCN_R = 0x40000000
SCN_W = 0x80000000
SCN_X = 0x20000000
SCN_DISCARD = 0x02000000


def fail(path: Path, msg: str) -> None:
    print(f"[UEFI-PE FAIL] {path}: {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=("x86_64", "aarch64"))
    ap.add_argument("image", type=Path)
    args = ap.parse_args()

    data = args.image.read_bytes()
    if len(data) < 0x1000 or (len(data) & 0xFFF) != 0:
        fail(args.image, f"invalid file size {len(data)} (must be >= 4096 and 4 KiB-aligned)")
    if data[:2] != b"MZ":
        fail(args.image, "missing DOS MZ signature")

    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 + 240 > len(data) or data[pe_off:pe_off + 4] != b"PE\x00\x00":
        fail(args.image, f"missing PE signature at 0x{pe_off:x}")

    machine, num_sec, _, _, _, opt_sz, chars = struct.unpack_from("<HHIIIHH", data, pe_off + 4)
    if machine != EXPECTED_MACHINE[args.arch]:
        fail(args.image, f"wrong Machine 0x{machine:04x}, expected 0x{EXPECTED_MACHINE[args.arch]:04x}")
    if num_sec != 4:
        fail(args.image, f"expected 4 sections (.text/.rdata/.data/.reloc), got {num_sec}")
    if (chars & IMAGE_FILE_EXECUTABLE_IMAGE) == 0:
        fail(args.image, "IMAGE_FILE_EXECUTABLE_IMAGE not set")
    if (chars & IMAGE_FILE_RELOCS_STRIPPED) != 0:
        fail(args.image, "IMAGE_FILE_RELOCS_STRIPPED must NOT be set for PIC UEFI")
    if (chars & IMAGE_FILE_DLL) != 0:
        fail(args.image, "IMAGE_FILE_DLL must NOT be set")

    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    if magic != 0x020B:
        fail(args.image, f"not PE32+ (magic=0x{magic:04x})")
    entry_rva = struct.unpack_from("<I", data, opt_off + 16)[0]
    sec_align, file_align = struct.unpack_from("<II", data, opt_off + 32)
    size_of_image, size_of_hdrs = struct.unpack_from("<II", data, opt_off + 56)
    subsystem, dll_chars = struct.unpack_from("<HH", data, opt_off + 68)
    num_rva = struct.unpack_from("<I", data, opt_off + 108)[0]

    if subsystem != 10:
        fail(args.image, f"Subsystem={subsystem}, expected 10 (EFI_APPLICATION)")
    if (dll_chars & DLLCHAR_REQUIRED) != DLLCHAR_REQUIRED:
        fail(args.image, f"DllCharacteristics=0x{dll_chars:04x} missing HIGH_ENTROPY_VA|DYNAMIC_BASE|NX_COMPAT")
    if sec_align != 0x1000 or file_align != 0x1000 or size_of_hdrs != 0x1000:
        fail(args.image, f"non-identity alignment sec={sec_align:#x} file={file_align:#x} hdrs={size_of_hdrs:#x}")
    if size_of_image != len(data):
        fail(args.image, f"SizeOfImage=0x{size_of_image:x} != file size 0x{len(data):x}")
    if num_rva < 16:
        fail(args.image, f"NumberOfRvaAndSizes={num_rva} < 16")

    dd_off = opt_off + 112
    imp_rva, imp_sz = struct.unpack_from("<II", data, dd_off + 1 * 8)
    reloc_rva, reloc_sz = struct.unpack_from("<II", data, dd_off + 5 * 8)
    if imp_rva != 0 or imp_sz != 0:
        fail(args.image, f"UEFI loader must have 0 imports (got rva=0x{imp_rva:x}, sz={imp_sz})")

    sec_off = opt_off + opt_sz
    expected_secs = [
        (b".text",  SCN_R | SCN_X, SCN_W),
        (b".rdata", SCN_R,         SCN_W | SCN_X),
        (b".data",  SCN_R | SCN_W, SCN_X),
        (b".reloc", SCN_R | SCN_DISCARD, SCN_W | SCN_X),
    ]
    secs = {}
    prev_end = 0x1000
    for i, (exp_name, req_flg, forb_flg) in enumerate(expected_secs):
        raw = data[sec_off + i * 40:sec_off + (i + 1) * 40]
        name = raw[:8].rstrip(b"\x00")
        vsize, va, rsize, rptr, _, _, _, _, sflg = struct.unpack_from("<IIIIIIHHI", raw, 8)
        if name != exp_name:
            fail(args.image, f"section[{i}]={name!r}, expected {exp_name!r}")
        if va != rptr or va != prev_end or (va & 0xFFF) != 0 or vsize == 0 or (vsize & 0xFFF) != 0 or rsize != vsize:
            fail(args.image, f"section {name!r} bad layout va=0x{va:x} rptr=0x{rptr:x} vsz=0x{vsize:x} rsz=0x{rsize:x}")
        if (sflg & req_flg) != req_flg or (sflg & forb_flg) != 0:
            fail(args.image, f"section {name!r} violates W^X flags=0x{sflg:08x}")
        secs[name] = (va, vsize)
        prev_end = va + vsize

    if prev_end != size_of_image:
        fail(args.image, f"sections end at 0x{prev_end:x} != SizeOfImage 0x{size_of_image:x}")

    t_va, t_sz = secs[b".text"]
    if not (t_va <= entry_rva < t_va + t_sz):
        fail(args.image, f"EntryPoint 0x{entry_rva:x} outside .text [0x{t_va:x}, 0x{t_va+t_sz:x})")

    r_va, r_sz = secs[b".reloc"]
    if reloc_rva != r_va or reloc_sz < 8 or reloc_sz > r_sz:
        fail(args.image, f"BASERELOC dir (rva=0x{reloc_rva:x}, sz={reloc_sz}) outside .reloc")

    # Walk every relocation block in [reloc_rva, reloc_rva + reloc_sz): enforce 0 absolute fixups & no zero-tail
    pos = reloc_rva
    end = reloc_rva + reloc_sz
    blocks = 0
    while pos < end:
        if pos + 8 > end:
            fail(args.image, "truncated .reloc block header")
        page_rva, blk_sz = struct.unpack_from("<II", data, pos)
        if blk_sz < 8 or (blk_sz & 3) != 0 or pos + blk_sz > end:
            fail(args.image, f"invalid .reloc block size={blk_sz} at 0x{pos:x}")
        for off in range(pos + 8, pos + blk_sz, 2):
            val = struct.unpack_from("<H", data, off)[0]
            rtype = val >> 12
            if rtype != 0:
                fail(args.image, f"non-PIC relocation type={rtype} found at 0x{off:x}")
        pos += blk_sz
        blocks += 1

    print(
        f"[UEFI-PE PASS] {args.image} ({args.arch}): machine=0x{machine:04x}, subsystem=10 (EFI_APP), "
        f"entry=0x{entry_rva:x}, sections=[.text@{t_va:#x}({t_sz:#x}) .rdata .data .reloc@{r_va:#x}], "
        f"relocs=0 ({blocks} no-op block, dir={reloc_sz} B), size={len(data)} B"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
