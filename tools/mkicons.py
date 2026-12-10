#!/usr/bin/env python3
"""Groudon / Rayquaza GVP2 Icon Pack Compiler & Round-Trip Verifier.

Packs validated native GVEC v1 (`gvec 1`) icons under
`assets/rayquaza/icons/src/{symbolic,color}/*.gvec` together with deduplicated
aliases from `assets/rayquaza/icons/aliases.toml` into deterministic,
atomically-written, CRC32C-verified binary archives:

  - `assets/rayquaza/icons/core_icons.gvp` : Fast uncompressed (kind=1) boot
    pack of the 108 core UI, desktop & cursor icons for initrd.
  - `assets/rayquaza/icons/icons.gvp`      : Complete hard-forked elementary
    catalog (all canonical icons + aliases, content-addressed deduplication,
    raw RFC1951 deflate kind=3 for payloads > 256 B).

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
    +8  payload_off  : u32 (4-byte aligned byte offset relative to `payloads_off`;
                            aliases & identical payloads share the same offset)
    +12 payload_len  : u32 (stored byte length of payload)
    +16 raw_len      : u32 (uncompressed UTF-8 .gvec byte length)
    +20 nominal_size : u16 (authored nominal canvas size, e.g. 16 or 64)
    +22 reserved     : u16 (0)

Python 3 stdlib only (zero external dependencies).
"""

from __future__ import annotations

import argparse
import hashlib
import os
import struct
import sys
import tomllib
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

DEFAULT_SRC_DIR = Path("assets/rayquaza/icons/src")
DEFAULT_ALIASES_PATH = Path("assets/rayquaza/icons/aliases.toml")
DEFAULT_FULL_OUT = Path("assets/rayquaza/icons/icons.gvp")
DEFAULT_CORE_OUT = Path("assets/rayquaza/icons/core_icons.gvp")
DEFAULT_COMPRESS_THRESHOLD = 256

# Core 108 UI + desktop + cursor boot icons packed uncompressed into core_icons.gvp for initrd
CORE_ICONS: frozenset[str] = frozenset({
    # 70 Symbolic UI icons
    "application-x-executable-symbolic",
    "audio-speakers-symbolic",
    "audio-volume-high-symbolic",
    "audio-volume-muted-symbolic",
    "computer-symbolic",
    "dialog-error-symbolic",
    "dialog-information-symbolic",
    "dialog-warning-symbolic",
    "display-brightness-symbolic",
    "document-new-symbolic",
    "document-open-recent-symbolic",
    "document-open-symbolic",
    "document-save-symbolic",
    "drive-harddisk-symbolic",
    "edit-clear-symbolic",
    "edit-copy-symbolic",
    "edit-find-symbolic",
    "edit-paste-symbolic",
    "folder-documents-symbolic",
    "folder-download-symbolic",
    "folder-new-symbolic",
    "folder-pictures-symbolic",
    "folder-symbolic",
    "go-down-symbolic",
    "go-home-symbolic",
    "go-next-symbolic",
    "go-previous-symbolic",
    "go-up-symbolic",
    "input-mouse-symbolic",
    "list-add-symbolic",
    "list-remove-symbolic",
    "multitasking-view-symbolic",
    "network-offline-symbolic",
    "network-wired-symbolic",
    "network-wireless-signal-excellent-symbolic",
    "notification-disabled-symbolic",
    "notification-new-symbolic",
    "notification-symbolic",
    "object-select-symbolic",
    "open-menu-symbolic",
    "pan-down-symbolic",
    "pan-end-symbolic",
    "pan-start-symbolic",
    "pan-up-symbolic",
    "pane-hide-symbolic",
    "pane-show-symbolic",
    "preferences-system-symbolic",
    "process-stop-symbolic",
    "system-lock-screen-symbolic",
    "system-log-out-symbolic",
    "system-reboot-symbolic",
    "system-restart-symbolic",
    "system-search-symbolic",
    "system-shutdown-symbolic",
    "tab-new-symbolic",
    "text-x-generic-symbolic",
    "user-home-symbolic",
    "user-trash-symbolic",
    "view-grid-symbolic",
    "view-list-symbolic",
    "view-more-symbolic",
    "view-paged-symbolic",
    "view-refresh-symbolic",
    "weather-clear-night-symbolic",
    "window-close-symbolic",
    "window-maximize-symbolic",
    "window-minimize-symbolic",
    "window-restore-symbolic",
    "zoom-in-symbolic",
    "zoom-out-symbolic",
    # 33 Full-color desktop & app icons
    "accessories-calculator",
    "accessories-text-editor",
    "application-default-icon",
    "application-x-executable",
    "applications-development",
    "applications-system",
    "computer",
    "dialog-error",
    "dialog-information",
    "dialog-warning",
    "drive-harddisk",
    "folder",
    "folder-documents",
    "folder-download",
    "internet-mail",
    "multimedia-photo-viewer",
    "multitasking-view",
    "office-calendar",
    "preferences-desktop",
    "preferences-desktop-display",
    "preferences-desktop-wallpaper",
    "preferences-system",
    "preferences-system-network",
    "preferences-system-time",
    "system-file-manager",
    "system-software-install",
    "text-x-generic",
    "text-x-script",
    "user-home",
    "user-trash",
    "user-trash-full",
    "utilities-terminal",
    "web-browser",
    # 5 Core vector cursors (static + 16-frame animated progress/wait)
    "cursor-default",
    "cursor-pointer",
    "cursor-progress",
    "cursor-text",
    "cursor-wait",
})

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


def write_bytes_atomic(out_path: Path, data: bytes) -> None:
    """Write file atomically via sibling temporary file + fsync + os.replace."""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.with_name(f".{out_path.name}.{os.getpid()}.tmp")
    try:
        with open(tmp_path, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, out_path)
    except BaseException:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def load_aliases(aliases_path: Path | None) -> dict[str, tuple[int, str]]:
    """Load [symbolic] and [color] alias tables from TOML -> {alias: (flag, target)}."""
    if aliases_path is None or not aliases_path.is_file():
        return {}
    raw_doc = tomllib.loads(aliases_path.read_text(encoding="utf-8"))
    aliases: dict[str, tuple[int, str]] = {}
    for section, flag in (("symbolic", FLAG_SYMBOLIC), ("color", FLAG_COLOR)):
        tbl = raw_doc.get(section, {})
        if not isinstance(tbl, dict):
            raise ValueError(f"{aliases_path}: [{section}] must be a TOML table")
        for alias, target in tbl.items():
            if not isinstance(alias, str) or not isinstance(target, str):
                raise ValueError(f"{aliases_path}: invalid alias entry {alias!r} = {target!r}")
            try:
                alias.encode("ascii")
            except UnicodeEncodeError as exc:
                raise ValueError(f"{aliases_path}: non-ASCII alias name {alias!r}") from exc
            if alias in aliases:
                raise ValueError(f"{aliases_path}: duplicate alias across symbolic/color: {alias!r}")
            aliases[alias] = (flag, target)
    return aliases


def build_gvp2(
    src_dir: Path,
    out_path: Path,
    *,
    aliases_path: Path | None = None,
    compress: bool = False,
    compress_threshold: int = DEFAULT_COMPRESS_THRESHOLD,
    only_names: frozenset[str] | set[str] | None = None,
) -> dict:
    assert struct.calcsize(GVP2_HEADER_FMT) == GVP2_HEADER_SIZE
    assert struct.calcsize(GVP2_ENTRY_FMT) == GVP2_ENTRY_SIZE

    canonical: dict[str, tuple[int, bytes, int]] = {}  # name -> (flag, raw_bytes, nominal_size)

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
            if name in canonical:
                raise ValueError(f"Duplicate icon name across symbolic/color: {name!r}")

            text = gvec_path.read_text(encoding="utf-8")
            info = svg_to_gvec.validate_gvec(text)
            raw = text.encode("utf-8")
            nominal = max(1, min(65535, int(round(max(info.canvas_w, info.canvas_h)))))
            canonical[name] = (flag, raw, nominal)

    if not canonical:
        raise ValueError(f"No .gvec files found under {src_dir}/{{symbolic,color}}")

    aliases = load_aliases(aliases_path)

    def resolve_alias_target(alias_name: str, expected_flag: int) -> tuple[int, bytes, int]:
        cur = alias_name
        visited: set[str] = set()
        while cur in aliases:
            if cur in visited:
                raise ValueError(f"Alias cycle detected at {cur!r}")
            visited.add(cur)
            _af, cur = aliases[cur]
        if cur not in canonical:
            raise ValueError(f"Alias {alias_name!r} points to missing canonical icon {cur!r}")
        c_flag, raw, nominal = canonical[cur]
        if c_flag != expected_flag:
            raise ValueError(
                f"Alias {alias_name!r} (flag={expected_flag}) targets {cur!r} with mismatched flag={c_flag}"
            )
        return (expected_flag, raw, nominal)

    # Assemble final (name, flag, raw_bytes, nominal_size) records
    records: list[tuple[str, int, bytes, int]] = []
    alias_count = 0

    if only_names is not None:
        missing = []
        for name in sorted(only_names):
            if name in canonical:
                flag, raw, nominal = canonical[name]
                records.append((name, flag, raw, nominal))
            elif name in aliases:
                a_flag, _ = aliases[name]
                flag, raw, nominal = resolve_alias_target(name, a_flag)
                records.append((name, flag, raw, nominal))
                alias_count += 1
            else:
                missing.append(name)
        if missing:
            raise ValueError(f"Requested icons not found in src/ or aliases: {missing}")
    else:
        for name, (flag, raw, nominal) in canonical.items():
            records.append((name, flag, raw, nominal))
        for alias_name, (a_flag, _target) in aliases.items():
            if alias_name in canonical:
                raise ValueError(f"Alias {alias_name!r} collides with canonical icon in {src_dir}")
            flag, raw, nominal = resolve_alias_target(alias_name, a_flag)
            records.append((alias_name, flag, raw, nominal))
            alias_count += 1

    # Sort lexicographically by ASCII name for O(log N) binary search at runtime
    records.sort(key=lambda r: r[0].encode("ascii"))

    strings_buf = bytearray()
    payloads_buf = bytearray()
    entries_buf = bytearray()

    # Content-addressed deduplication: sha256(raw) -> (kind, payload_off, payload_len)
    payload_by_sha256: dict[bytes, tuple[int, int, int]] = {}

    sym_count = 0
    col_count = 0
    comp_count = 0
    dedup_hits = 0
    unique_raw_bytes = 0

    for name, flag, raw, nominal in records:
        if flag & FLAG_SYMBOLIC:
            sym_count += 1
        if flag & FLAG_COLOR:
            col_count += 1

        nb = name.encode("ascii")
        name_off = len(strings_buf)
        strings_buf.extend(nb)
        strings_buf.append(0)

        digest = hashlib.sha256(raw).digest()
        existing = payload_by_sha256.get(digest)
        if existing is not None:
            kind, payload_off, payload_len = existing
            dedup_hits += 1
        else:
            unique_raw_bytes += len(raw)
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
            payload_len = len(payload)
            payloads_buf.extend(payload)
            payload_by_sha256[digest] = (kind, payload_off, payload_len)

        entries_buf.extend(
            struct.pack(
                GVP2_ENTRY_FMT,
                name_off,
                len(nb),
                kind,
                flag,
                payload_off,
                payload_len,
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

    write_bytes_atomic(out_path, bytes(out))

    stats = {
        "entries": len(records),
        "unique_payloads": len(payload_by_sha256),
        "aliases": alias_count,
        "dedup_hits": dedup_hits,
        "symbolic": sym_count,
        "color": col_count,
        "compressed": comp_count,
        "unique_raw_bytes": unique_raw_bytes,
        "pack_bytes": total_bytes,
        "crc32c": checksum,
    }
    print(
        f"[GVP2] wrote {out_path} ({stats['entries']} entries: {sym_count} symbolic + {col_count} color, "
        f"unique_payloads={stats['unique_payloads']}, dedup_shared={dedup_hits}, compressed={comp_count}, "
        f"{total_bytes:,} B / {total_bytes/1024:.1f} KiB, crc32c=0x{checksum:08X})"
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
    if (payloads_off & 3) != 0:
        raise ValueError(f"{pack_path}: payloads_off not 4-byte aligned ({payloads_off})")
    if strings_off + strings_len > payloads_off or payloads_off > total_bytes:
        raise ValueError(f"{pack_path}: section offsets out of bounds")

    check_buf = bytearray(data)
    struct.pack_into("<I", check_buf, 28, 0)
    calc_crc = crc32c(check_buf)
    if calc_crc != stored_crc:
        raise ValueError(f"{pack_path}: CRC32C mismatch (stored=0x{stored_crc:08X}, calc=0x{calc_crc:08X})")

    unpacked: dict[str, bytes] = {}
    validated_payloads: dict[tuple[int, int, int], bytes] = {}
    prev_name_b: bytes | None = None
    comp_entries = 0

    for i in range(count):
        name_off, name_len, kind, eflags, p_off, p_len, raw_len, nominal, res = struct.unpack_from(
            GVP2_ENTRY_FMT, data, GVP2_HEADER_SIZE + i * GVP2_ENTRY_SIZE
        )
        if res != 0:
            raise ValueError(f"{pack_path}: entry {i} reserved != 0")
        if name_len == 0 or name_off + name_len >= strings_len:
            raise ValueError(f"{pack_path}: entry {i} name out of bounds")
        if data[strings_off + name_off + name_len] != 0:
            raise ValueError(f"{pack_path}: entry {i} name not NUL-terminated")
        nb = data[strings_off + name_off : strings_off + name_off + name_len]
        if prev_name_b is not None and nb <= prev_name_b:
            raise ValueError(f"{pack_path}: entries not strictly sorted at index {i}: {prev_name_b!r} >= {nb!r}")
        prev_name_b = nb
        name = nb.decode("ascii")

        if eflags not in (FLAG_SYMBOLIC, FLAG_COLOR):
            raise ValueError(f"{pack_path}: entry {name!r} invalid flags={eflags}")
        if nominal == 0:
            raise ValueError(f"{pack_path}: entry {name!r} nominal_size == 0")
        if (p_off & 3) != 0:
            raise ValueError(f"{pack_path}: entry {name!r} payload_off not 4-byte aligned ({p_off})")
        if payloads_off + p_off + p_len > total_bytes:
            raise ValueError(f"{pack_path}: entry {name!r} payload out of bounds")

        if kind == KIND_DEFLATE_GVEC:
            comp_entries += 1
        elif kind != KIND_RAW_GVEC:
            raise ValueError(f"{pack_path}: entry {name!r} unsupported kind={kind}")

        pkey = (kind, p_off, p_len)
        raw = validated_payloads.get(pkey)
        if raw is None:
            payload = data[payloads_off + p_off : payloads_off + p_off + p_len]
            raw = payload if kind == KIND_RAW_GVEC else inflate_raw(payload)
            svg_to_gvec.validate_gvec(raw.decode("utf-8"))
            validated_payloads[pkey] = raw

        if len(raw) != raw_len:
            raise ValueError(f"{pack_path}: entry {name!r} raw_len mismatch ({len(raw)} != {raw_len})")
        unpacked[name] = raw

    print(
        f"[GVP2] verified {pack_path} ({count} entries, {len(validated_payloads)} unique payloads, "
        f"compressed_entries={comp_entries}, {total_bytes:,} B / {total_bytes/1024:.1f} KiB, "
        f"CRC32C=0x{stored_crc:08X}, sorted, all GVEC v1 valid)"
    )
    return unpacked


def main() -> int:
    ap = argparse.ArgumentParser(description="Pack GVEC v1 icons into Rayquaza GVP2 archives")
    ap.add_argument("--src", type=Path, default=DEFAULT_SRC_DIR, help="Source directory containing symbolic/ and color/")
    ap.add_argument("--aliases", type=Path, default=DEFAULT_ALIASES_PATH, help="TOML file mapping alias names to canonical icons")
    ap.add_argument("-o", "--output", type=Path, default=None, help="Build/verify a single output .gvp file (default: build/verify both core_icons.gvp and icons.gvp)")
    ap.add_argument("--core", action="store_true", help="When -o is specified, pack only the 108 core boot icons")
    ap.add_argument("--compress", action="store_true", help="When -o is specified, enable raw RFC1951 deflate (kind=3)")
    ap.add_argument("--threshold", type=int, default=DEFAULT_COMPRESS_THRESHOLD, help="Minimum raw size in bytes to deflate (default: 256)")
    ap.add_argument("--verify", action="store_true", help="Verify existing .gvp archive(s) without rebuilding")
    args = ap.parse_args()

    if args.verify:
        targets = [args.output] if args.output is not None else [DEFAULT_CORE_OUT, DEFAULT_FULL_OUT]
        for t in targets:
            verify_gvp2(t)
        return 0

    if args.output is not None:
        build_gvp2(
            args.src,
            args.output,
            aliases_path=args.aliases,
            compress=args.compress,
            compress_threshold=args.threshold,
            only_names=CORE_ICONS if args.core else None,
        )
        return 0

    # Default: build & verify BOTH core_icons.gvp (fast uncompressed boot pack) and icons.gvp (full compressed catalog)
    build_gvp2(
        args.src,
        DEFAULT_CORE_OUT,
        aliases_path=args.aliases,
        compress=False,
        only_names=CORE_ICONS,
    )
    build_gvp2(
        args.src,
        DEFAULT_FULL_OUT,
        aliases_path=args.aliases,
        compress=True,
        compress_threshold=args.threshold,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
