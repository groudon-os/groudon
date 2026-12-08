#!/usr/bin/env python3
"""Groudon / Rayquaza GVP2 Icon Pack Compiler & Round-Trip Verifier.

Packs validated native GVEC v1 (`gvec 1`) icons under
`assets/rayquaza/icons/src/{color,symbolic}/*.gvec` into a deterministic,
CRC32C-verified binary archive (`assets/rayquaza/icons/icons.gvp`).

GVP2 Binary Layout (all fields little-endian):
  Header (32 B):
    +0  magic        : 4s  ("GVP2")
    +4  version      : u16 (1)
    +6  flags        : u16 (0)
    +8  entry_count  : u32 (N)
    +12 strings_off  : u32 (byte offset from file start to UTF-8/ASCII string table)
    +16 strings_len  : u32 (byte length of string table)
    +20 payloads_off : u32 (4-byte aligned byte offset from file start to payload region)
    +24 total_bytes  : u32 (total file size in bytes)
    +28 crc32c       : u32 (Castagnoli CRC32C over entire file with crc32c field = 0)

  Entry[N] (24 B each, starting at offset 32, sorted lexicographically by ASCII name):
    +0  name_off     : u32 (byte offset relative to `strings_off`)
    +4  name_len     : u16 (byte length of ASCII icon name; NUL-terminated in table)
    +6  kind         : u8  (1 = raw UTF-8 .gvec, 3 = raw RFC1951 deflate .gvec)
    +7  flags        : u8  (bit0 = symbolic, bit1 = full-color)
    +8  payload_off  : u32 (4-byte aligned byte offset relative to `payloads_off`)
    +12 payload_len  : u32 (stored byte length of payload)
    +16 raw_len      : u32 (uncompressed UTF-8 .gvec byte length)
    +20 nominal_size : u16 (authored nominal canvas size, e.g. 16 or 64)
    +22 reserved     : u16 (0)

Python 3 stdlib only (zero external dependencies).
"""

from __future__ import annotations

import argparse
import struct
import sys
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import svg_to_gvec

GVP2_MAGIC = b"GVP2"
GVP2_VERSION = 1
GVP2_HEADER_FMT = "<4sHHIIIIII"
GVP2_ENTRY_FMT = "<IHBBIIIHH"
GVP2_HEADER_SIZE = 32
GVP2_ENTRY_SIZE = 24

KIND_RAW_GVEC = 1
KIND_DEFLATE_GVEC = 3

FLAG_SYMBOLIC = 1 << 0
FLAG_COLOR = 1 << 1

CRC32C_POLY = 0x82F63B78


def _make_crc32c_table() -> list[int]:
    tbl = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = ((c >> 1) ^ CRC32C_POLY) if (c & 1) else (c >> 1)
        tbl.append(c & 0xFFFFFFFF)
    return tbl


_CRC32C_TBL = _make_crc32c_table()


def crc32c(data: bytes | bytearray | memoryview) -> int:
    crc = 0xFFFFFFFF
    tbl = _CRC32C_TBL
    for b in data:
        crc = (crc >> 8) ^ tbl[(crc ^ b) & 0xFF]
    return (~crc) & 0xFFFFFFFF


def deflate_raw(raw: bytes) -> bytes:
    """Raw RFC1951 deflate stream (no zlib/gzip header, matches std/compress/deflate.asm)."""
    comp = zlib.compressobj(level=9, method=zlib.DEFLATED, wbits=-15)
    return comp.compress(raw) + comp.flush()


def inflate_raw(data: bytes) -> bytes:
    return zlib.decompress(data, wbits=-15)


def pad4(buf: bytearray) -> None:
    rem = len(buf) & 3
    if rem:
        buf.extend(b"\x00" * (4 - rem))


def build_gvp2(src_dir: Path, out_path: Path, compress: bool = False, compress_threshold: int = 1024) -> dict:
    assert struct.calcsize(GVP2_HEADER_FMT) == GVP2_HEADER_SIZE
    assert struct.calcsize(GVP2_ENTRY_FMT) == GVP2_ENTRY_SIZE

    records: list[tuple[str, int, bytes, int]] = []  # (name, flags, raw_bytes, nominal_size)
    seen: set[str] = set()

    for sub, flag in (("symbolic", FLAG_SYMBOLIC), ("color", FLAG_COLOR)):
        folder = src_dir / sub
        if not folder.is_dir():
            continue
        for gvec_path in sorted(folder.glob("*.gvec")):
            name = gvec_path.stem
            try:
                name.encode("ascii")
            except UnicodeEncodeError as e:
                raise ValueError(f"Non-ASCII icon name: {name!r}") from e
            if name in seen:
                raise ValueError(f"Duplicate icon name across symbolic/color: {name!r}")
            seen.add(name)

            text = gvec_path.read_text(encoding="utf-8")
            info = svg_to_gvec.validate_gvec(text)
            raw = text.encode("utf-8")
            nominal = max(1, min(65535, int(round(max(info.canvas_w, info.canvas_h)))))
            records.append((name, flag, raw, nominal))

    if not records:
        raise ValueError(f"No .gvec files found under {src_dir}/{{symbolic,color}}")

    # Sort lexicographically by ASCII name for O(log N) binary search at runtime
    records.sort(key=lambda r: r[0].encode("ascii"))

    strings_buf = bytearray()
    payloads_buf = bytearray()
    entries_buf = bytearray()

    sym_count = 0
    col_count = 0
    comp_count = 0
    total_raw = 0

    for name, flag, raw, nominal in records:
        if flag & FLAG_SYMBOLIC:
            sym_count += 1
        if flag & FLAG_COLOR:
            col_count += 1
        total_raw += len(raw)

        nb = name.encode("ascii")
        name_off = len(strings_buf)
        strings_buf.extend(nb)
        strings_buf.append(0)

        kind = KIND_RAW_GVEC
        payload = raw
        if compress and len(raw) > compress_threshold:
            c = deflate_raw(raw)
            if len(c) < len(raw):
                kind = KIND_DEFLATE_GVEC
                payload = c
                comp_count += 1

        pad4(payloads_buf)
        payload_off = len(payloads_buf)
        payloads_buf.extend(payload)

        entries_buf.extend(
            struct.pack(
                GVP2_ENTRY_FMT,
                name_off,
                len(nb),
                kind,
                flag,
                payload_off,
                len(payload),
                len(raw),
                nominal,
                0,
            )
        )

    pad4(payloads_buf)

    strings_off = GVP2_HEADER_SIZE + len(entries_buf)
    strings_len = len(strings_buf)
    strings_pad = (4 - (strings_len & 3)) & 3
    payloads_off = strings_off + strings_len + strings_pad
    total_bytes = payloads_off + len(payloads_buf)

    # Assemble with crc32c = 0 first, then compute and patch Castagnoli CRC32C
    out = bytearray(total_bytes)
    struct.pack_into(
        GVP2_HEADER_FMT,
        out,
        0,
        GVP2_MAGIC,
        GVP2_VERSION,
        0,
        len(records),
        strings_off,
        strings_len,
        payloads_off,
        total_bytes,
        0,
    )
    out[GVP2_HEADER_SIZE : GVP2_HEADER_SIZE + len(entries_buf)] = entries_buf
    out[strings_off : strings_off + strings_len] = strings_buf
    out[payloads_off : payloads_off + len(payloads_buf)] = payloads_buf

    checksum = crc32c(out)
    struct.pack_into("<I", out, 28, checksum)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(bytes(out))

    stats = {
        "entries": len(records),
        "symbolic": sym_count,
        "color": col_count,
        "compressed": comp_count,
        "raw_bytes": total_raw,
        "pack_bytes": total_bytes,
        "crc32c": checksum,
    }
    print(
        f"[GVP2] wrote {out_path} ({stats['entries']} icons: {sym_count} symbolic + {col_count} color, "
        f"compressed={comp_count}, {total_bytes:,} B / {total_bytes/1024:.1f} KiB, crc32c=0x{checksum:08X})"
    )
    verify_gvp2(out_path)
    return stats


def verify_gvp2(pack_path: Path) -> dict[str, bytes]:
    """Read back a GVP2 icon archive and verify CRC32C, ordering, bounds, payloads, and GVEC v1 syntax."""
    data = pack_path.read_bytes()
    if len(data) < GVP2_HEADER_SIZE:
        raise ValueError(f"{pack_path}: file too small ({len(data)} B)")

    magic, version, flags, count, strings_off, strings_len, payloads_off, total_bytes, stored_crc = (
        struct.unpack_from(GVP2_HEADER_FMT, data, 0)
    )
    if magic != GVP2_MAGIC or version != GVP2_VERSION:
        raise ValueError(f"{pack_path}: invalid GVP2 header magic={magic!r} version={version}")
    if flags != 0:
        raise ValueError(f"{pack_path}: unexpected header flags={flags}")
    if total_bytes != len(data):
        raise ValueError(f"{pack_path}: total_bytes mismatch ({total_bytes} != {len(data)})")
    if strings_off != GVP2_HEADER_SIZE + count * GVP2_ENTRY_SIZE:
        raise ValueError(f"{pack_path}: unexpected strings_off={strings_off}")
    if strings_off + strings_len > payloads_off or payloads_off > total_bytes:
        raise ValueError(f"{pack_path}: section offsets out of bounds")

    check_buf = bytearray(data)
    struct.pack_into("<I", check_buf, 28, 0)
    calc_crc = crc32c(check_buf)
    if calc_crc != stored_crc:
        raise ValueError(f"{pack_path}: CRC32C mismatch (stored=0x{stored_crc:08X}, calc=0x{calc_crc:08X})")

    unpacked: dict[str, bytes] = {}
    prev_name_b: bytes | None = None
    for i in range(count):
        name_off, name_len, kind, eflags, p_off, p_len, raw_len, nominal, res = struct.unpack_from(
            GVP2_ENTRY_FMT, data, GVP2_HEADER_SIZE + i * GVP2_ENTRY_SIZE
        )
        if res != 0:
            raise ValueError(f"{pack_path}: entry {i} reserved != 0")
        if name_len == 0 or name_off + name_len > strings_len:
            raise ValueError(f"{pack_path}: entry {i} name out of bounds")
        nb = data[strings_off + name_off : strings_off + name_off + name_len]
        if prev_name_b is not None and nb <= prev_name_b:
            raise ValueError(f"{pack_path}: entries not strictly sorted at index {i}: {prev_name_b!r} >= {nb!r}")
        prev_name_b = nb
        name = nb.decode("ascii")

        if eflags not in (FLAG_SYMBOLIC, FLAG_COLOR):
            raise ValueError(f"{pack_path}: entry {name!r} invalid flags={eflags}")
        if nominal == 0:
            raise ValueError(f"{pack_path}: entry {name!r} nominal_size == 0")
        if payloads_off + p_off + p_len > total_bytes:
            raise ValueError(f"{pack_path}: entry {name!r} payload out of bounds")
        payload = data[payloads_off + p_off : payloads_off + p_off + p_len]

        if kind == KIND_RAW_GVEC:
            raw = payload
        elif kind == KIND_DEFLATE_GVEC:
            raw = inflate_raw(payload)
        else:
            raise ValueError(f"{pack_path}: entry {name!r} unsupported kind={kind}")

        if len(raw) != raw_len:
            raise ValueError(f"{pack_path}: entry {name!r} raw_len mismatch ({len(raw)} != {raw_len})")
        svg_to_gvec.validate_gvec(raw.decode("utf-8"))
        unpacked[name] = raw

    print(f"[GVP2] verified {pack_path} ({count} entries, CRC32C=0x{stored_crc:08X}, sorted, all GVEC v1 valid)")
    return unpacked


def main() -> int:
    ap = argparse.ArgumentParser(description="Pack GVEC v1 icons into Rayquaza GVP2 archive")
    ap.add_argument("--src", type=Path, default=Path("assets/rayquaza/icons/src"), help="Source directory containing symbolic/ and color/")
    ap.add_argument("-o", "--output", type=Path, default=Path("assets/rayquaza/icons/icons.gvp"), help="Output .gvp file")
    ap.add_argument("--compress", action="store_true", help="Enable raw RFC1951 deflate (kind=3) for icons > 1024 B")
    ap.add_argument("--verify", action="store_true", help="Verify an existing .gvp archive without rebuilding")
    args = ap.parse_args()

    if args.verify:
        verify_gvp2(args.output)
        return 0
    build_gvp2(args.src, args.output, compress=args.compress)
    return 0


if __name__ == "__main__":
    sys.exit(main())
