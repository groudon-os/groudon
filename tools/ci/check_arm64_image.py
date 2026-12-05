#!/usr/bin/env python3
"""Validates Linux ARM64 Image header and byte-identical embedded kernel ELF64."""

import argparse
import struct
import sys
from pathlib import Path


def fail(msg: str) -> None:
    print(f"[ARM64-IMAGE FAIL] {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True, type=Path)
    ap.add_argument("--kernel-elf", required=True, type=Path)
    args = ap.parse_args()

    img = args.image.read_bytes()
    elf = args.kernel_elf.read_bytes()
    if len(img) < 64:
        fail("Image smaller than 64 bytes")

    code0, code1, text_off, img_size, flags = struct.unpack_from("<IIQQQ", img, 0)
    magic, res5 = struct.unpack_from("<II", img, 56)

    if (code0 >> 26) != 0x05:
        fail(f"code0 ({code0:#x}) is not an AArch64 unconditional branch `b`")
    if magic != 0x644D5241:
        fail(f"bad ARM64 Image magic {magic:#x} (expected 0x644d5241)")
    if text_off != 0:
        fail(f"expected text_offset=0, got {text_off:#x}")
    if img_size <= len(img):
        fail(f"image_size ({img_size:#x}) must cover trailing BSS beyond file size ({len(img):#x})")
    if flags != 0x0A:
        fail(f"expected flags=0x0a (LE, 4K, anywhere), got {flags:#x}")
    if elf not in img:
        fail(f"embedded kernel {args.kernel_elf} bytes not found verbatim inside {args.image}")

    print(
        f"[ARM64-IMAGE PASS] {args.image}: magic=ARMd, file={len(img)} B, "
        f"image_size={img_size:#x}, flags=0x0a, embedded {args.kernel_elf} verified verbatim."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
