#!/usr/bin/env python3
"""Pack files into Groudon's GRD1 bare-metal initrd archive (4 KiB-aligned member payloads).
Format (src/l0_abi/sys_types.asm):
  Grd1Header (32 B): magic='GRD1', version=1, entry_count=N, pad=0, total_bytes, reserved=0
  Grd1Entry[N] (48 B each): name[32] (NUL-terminated ASCII), data_off (4 KiB-aligned), data_size
"""

import argparse
import struct
import sys
from pathlib import Path

GRD1_MAGIC = 0x31445247  # "GRD1" LE
PAGE_SIZE = 4096


def align_up(n: int, a: int) -> int:
    return (n + a - 1) & ~(a - 1)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--output", required=True, type=Path)
    ap.add_argument("entries", nargs="+", help="NAME=PATH pairs (e.g. overseer.gex=build/x64/overseer.gex)")
    args = ap.parse_args()

    members: list[tuple[bytes, bytes]] = []
    seen = set()
    for spec in args.entries:
        if "=" not in spec:
            print(f"[mkinitrd] invalid entry (expected NAME=PATH): {spec}", file=sys.stderr)
            return 1
        name, path_s = spec.split("=", 1)
        nb = name.encode("ascii")
        if not nb or len(nb) >= 32 or name in seen:
            print(f"[mkinitrd] invalid or duplicate member name: {name}", file=sys.stderr)
            return 1
        seen.add(name)
        data = Path(path_s).read_bytes()
        members.append((nb, data))

    hdr_bytes = 32 + len(members) * 48
    cur_off = align_up(hdr_bytes, PAGE_SIZE)

    table = bytearray()
    payloads = bytearray()
    for nb, data in members:
        padded_name = nb + b"\x00" * (32 - len(nb))
        table += struct.pack("<32sQQ", padded_name, cur_off, len(data))
        payloads += data
        pad_len = align_up(len(data), PAGE_SIZE) - len(data)
        payloads += b"\x00" * pad_len
        cur_off += len(data) + pad_len

    total_bytes = cur_off
    header = struct.pack("<IIIIQQ", GRD1_MAGIC, 1, len(members), 0, total_bytes, 0)
    hdr_pad = b"\x00" * (align_up(hdr_bytes, PAGE_SIZE) - hdr_bytes)

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(header + table + hdr_pad + payloads)
    print(f"[GRD1] wrote {args.output} ({len(members)} entries, {total_bytes} B)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
