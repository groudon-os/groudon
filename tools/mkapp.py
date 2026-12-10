#!/usr/bin/env python3
"""Groudon / Rayquaza `.app` Bundle Validator & Deterministic GRD1 Packer.

Packs a self-contained `.app` source directory (`app.toml`, `icon.gvec`, plus
`main.gex` for native apps or `view.uiml` / `style.css` / `main.lua` for Kahlua
apps, plus optional `assets/`) into a deterministic `GRD1`-compatible archive
matching `tools/mkinitrd.py` and `src/l0_abi/sys_types.asm`:

  Grd1Header (32 B LE):
    magic = 0x31445247 ("GRD1"), version = 1, entry_count = N, pad = 0,
    total_bytes = u64, reserved = 0
  Grd1Entry[N] (48 B LE each):
    name[32] (NUL-terminated ASCII, <= 31 chars), data_off (4 KiB-aligned u64),
    data_size (u64)

Python 3 stdlib only (uses `tomllib`, zero external dependencies).
"""

from __future__ import annotations

import argparse
import re
import struct
import sys
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "user" / "gvec" / "tools"))
import svg_to_gvec

GRD1_MAGIC = 0x31445247  # "GRD1" LE
GRD1_VERSION = 1
GRD1_HEADER_FMT = "<IIIIQQ"
GRD1_ENTRY_FMT = "<32sQQ"
GRD1_HEADER_SIZE = 32
GRD1_ENTRY_SIZE = 48
PAGE_SIZE = 4096

GEX1_MAGIC = b"GEX1"

ALLOWED_RUNTIMES = frozenset({"kahlua", "gex"})
ALLOWED_PERMISSIONS = frozenset({
    "console_stream",
    "storage_folder",
    "shell_control",
    "system_settings",
})
IDENTIFIER_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]{1,62}$")


def align_up(n: int, a: int) -> int:
    return (n + a - 1) & ~(a - 1)


def _validate_relpath(rel: str, label: str) -> str:
    if not isinstance(rel, str) or not rel.strip():
        raise ValueError(f"{label}: must be a non-empty relative path string")
    if rel.startswith("/") or "\\" in rel:
        raise ValueError(f"{label}: path must be relative POSIX format: {rel!r}")
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise ValueError(f"{label}: path traversal or empty component not permitted: {rel!r}")
    try:
        raw = rel.encode("ascii")
    except UnicodeEncodeError as e:
        raise ValueError(f"{label}: member path must be ASCII: {rel!r}") from e
    if len(raw) >= 32:
        raise ValueError(f"{label}: GRD1 member path must be <= 31 bytes (got {len(raw)}): {rel!r}")
    return rel


def validate_manifest_and_files(manifest_bytes: bytes, file_map: dict[str, bytes], source_label: str) -> dict:
    """Validate `app.toml` metadata, permissions, GVEC icon, and runtime entry files."""
    try:
        manifest = tomllib.loads(manifest_bytes.decode("utf-8"))
    except Exception as e:
        raise ValueError(f"{source_label}: invalid app.toml: {e}") from e

    # Required top-level keys
    for req in ("name", "identifier", "runtime", "icon"):
        if req not in manifest:
            raise ValueError(f"{source_label}: app.toml missing required key '{req}'")

    name = manifest["name"]
    if not isinstance(name, str) or not name.strip():
        raise ValueError(f"{source_label}: 'name' must be a non-empty string")

    identifier = manifest["identifier"]
    if not isinstance(identifier, str) or not IDENTIFIER_RE.match(identifier):
        raise ValueError(f"{source_label}: invalid 'identifier': {identifier!r}")

    runtime = manifest["runtime"]
    if runtime not in ALLOWED_RUNTIMES:
        raise ValueError(f"{source_label}: 'runtime' must be one of {sorted(ALLOWED_RUNTIMES)}, got {runtime!r}")

    icon_rel = _validate_relpath(manifest["icon"], f"{source_label}: icon")
    if icon_rel not in file_map:
        raise ValueError(f"{source_label}: declared icon '{icon_rel}' missing from bundle")
    try:
        icon_text = file_map[icon_rel].decode("utf-8")
        svg_to_gvec.validate_gvec(icon_text)
    except Exception as e:
        raise ValueError(f"{source_label}: invalid GVEC v1 icon '{icon_rel}': {e}") from e

    # Permissions validation
    perms = manifest.get("permissions", [])
    if not isinstance(perms, list) or not all(isinstance(p, str) for p in perms):
        raise ValueError(f"{source_label}: 'permissions' must be an array of strings")
    seen_perms: set[str] = set()
    for p in perms:
        if p not in ALLOWED_PERMISSIONS:
            raise ValueError(
                f"{source_label}: unknown permission {p!r} (allowed: {sorted(ALLOWED_PERMISSIONS)})"
            )
        if p in seen_perms:
            raise ValueError(f"{source_label}: duplicate permission {p!r}")
        seen_perms.add(p)

    # Optional descriptive string keys
    for opt in ("summary", "category"):
        if opt in manifest and not isinstance(manifest[opt], str):
            raise ValueError(f"{source_label}: '{opt}' must be a string")

    # Runtime-specific entry/asset checks
    if runtime == "gex":
        entry_rel = _validate_relpath(manifest.get("entry", "main.gex"), f"{source_label}: entry")
        if entry_rel not in file_map:
            raise ValueError(f"{source_label}: native gex entry '{entry_rel}' missing from bundle")
        gex_bytes = file_map[entry_rel]
        if len(gex_bytes) < 64 or not gex_bytes.startswith(GEX1_MAGIC):
            raise ValueError(f"{source_label}: '{entry_rel}' is not a valid GEX1 executable (missing GEX1 magic)")
    elif runtime == "kahlua":
        entry_rel = _validate_relpath(manifest.get("entry", "main.lua"), f"{source_label}: entry")
        if entry_rel not in file_map:
            raise ValueError(f"{source_label}: kahlua entry '{entry_rel}' missing from bundle")
        try:
            file_map[entry_rel].decode("utf-8")
        except UnicodeDecodeError as e:
            raise ValueError(f"{source_label}: '{entry_rel}' is not valid UTF-8: {e}") from e

        view_rel = _validate_relpath(manifest.get("view", "view.uiml"), f"{source_label}: view")
        if view_rel not in file_map:
            raise ValueError(f"{source_label}: kahlua view '{view_rel}' missing from bundle")
        try:
            file_map[view_rel].decode("utf-8")
        except UnicodeDecodeError as e:
            raise ValueError(f"{source_label}: '{view_rel}' is not valid UTF-8: {e}") from e

        if "style" in manifest:
            style_rel = _validate_relpath(manifest["style"], f"{source_label}: style")
            if style_rel not in file_map:
                raise ValueError(f"{source_label}: declared style '{style_rel}' missing from bundle")
            try:
                file_map[style_rel].decode("utf-8")
            except UnicodeDecodeError as e:
                raise ValueError(f"{source_label}: '{style_rel}' is not valid UTF-8: {e}") from e
        elif "style.css" in file_map:
            try:
                file_map["style.css"].decode("utf-8")
            except UnicodeDecodeError as e:
                raise ValueError(f"{source_label}: 'style.css' is not valid UTF-8: {e}") from e

    return manifest


def collect_bundle_dir(src_dir: Path) -> dict[str, bytes]:
    if not src_dir.is_dir():
        raise ValueError(f"Bundle source directory does not exist: {src_dir}")
    root = src_dir.resolve()
    file_map: dict[str, bytes] = {}
    for p in sorted(src_dir.rglob("*")):
        if p.is_dir():
            continue
        resolved = p.resolve()
        try:
            resolved.relative_to(root)
        except ValueError as e:
            raise ValueError(f"Symlink escapes bundle root: {p}") from e
        rel = p.relative_to(src_dir).as_posix()
        _validate_relpath(rel, str(src_dir))
        if rel in file_map:
            raise ValueError(f"Duplicate bundle member: {rel}")
        file_map[rel] = resolved.read_bytes()
    if "app.toml" not in file_map:
        raise ValueError(f"{src_dir}: missing required 'app.toml'")
    return file_map


def pack_app(src_dir: Path, out_path: Path) -> dict:
    file_map = collect_bundle_dir(src_dir)
    manifest = validate_manifest_and_files(file_map["app.toml"], file_map, str(src_dir))

    # Deterministic member ordering: app.toml, icon, then remaining paths sorted lexicographically
    icon_rel = manifest["icon"]
    ordered_names = ["app.toml"]
    if icon_rel != "app.toml":
        ordered_names.append(icon_rel)
    for rel in sorted(file_map.keys()):
        if rel not in ordered_names:
            ordered_names.append(rel)

    hdr_bytes = GRD1_HEADER_SIZE + len(ordered_names) * GRD1_ENTRY_SIZE
    cur_off = align_up(hdr_bytes, PAGE_SIZE)

    table = bytearray()
    payloads = bytearray()
    for rel in ordered_names:
        nb = rel.encode("ascii")
        data = file_map[rel]
        padded_name = nb + b"\x00" * (32 - len(nb))
        table.extend(struct.pack(GRD1_ENTRY_FMT, padded_name, cur_off, len(data)))
        payloads.extend(data)
        pad_len = align_up(len(data), PAGE_SIZE) - len(data)
        payloads.extend(b"\x00" * pad_len)
        cur_off += len(data) + pad_len

    total_bytes = cur_off
    header = struct.pack(GRD1_HEADER_FMT, GRD1_MAGIC, GRD1_VERSION, len(ordered_names), 0, total_bytes, 0)
    hdr_pad = b"\x00" * (align_up(hdr_bytes, PAGE_SIZE) - hdr_bytes)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(header + bytes(table) + hdr_pad + bytes(payloads))
    print(
        f"[mkapp] packed {out_path} ({manifest['name']} [{manifest['identifier']}], "
        f"runtime={manifest['runtime']}, {len(ordered_names)} entries, {total_bytes:,} B)"
    )
    verify_app(out_path)
    return manifest


def verify_app(app_path: Path) -> tuple[dict, dict[str, bytes]]:
    """Parse and verify a GRD1-packed `.app` archive, its manifest, permissions, and GVEC icon."""
    data = app_path.read_bytes()
    if len(data) < GRD1_HEADER_SIZE:
        raise ValueError(f"{app_path}: archive too small ({len(data)} B)")

    magic, version, count, pad, total_bytes, reserved = struct.unpack_from(GRD1_HEADER_FMT, data, 0)
    if magic != GRD1_MAGIC or version != GRD1_VERSION:
        raise ValueError(f"{app_path}: invalid GRD1 header magic=0x{magic:08X} version={version}")
    if pad != 0 or reserved != 0:
        raise ValueError(f"{app_path}: non-zero GRD1 header reserved/pad fields")
    if total_bytes != len(data) or (total_bytes % PAGE_SIZE) != 0:
        raise ValueError(f"{app_path}: invalid total_bytes={total_bytes} (file={len(data)})")
    hdr_end = align_up(GRD1_HEADER_SIZE + count * GRD1_ENTRY_SIZE, PAGE_SIZE)
    if hdr_end > len(data):
        raise ValueError(f"{app_path}: entry table exceeds archive size")

    file_map: dict[str, bytes] = {}
    for i in range(count):
        raw_name, off, sz = struct.unpack_from(GRD1_ENTRY_FMT, data, GRD1_HEADER_SIZE + i * GRD1_ENTRY_SIZE)
        nul = raw_name.find(b"\x00")
        if nul <= 0:
            raise ValueError(f"{app_path}: entry {i} invalid NUL-terminated name")
        name = raw_name[:nul].decode("ascii")
        _validate_relpath(name, f"{app_path}: entry {i}")
        if name in file_map:
            raise ValueError(f"{app_path}: duplicate entry {name!r}")
        if (off % PAGE_SIZE) != 0 or off < hdr_end or off + sz > total_bytes:
            raise ValueError(f"{app_path}: entry {name!r} invalid offset/size ({off}, {sz})")
        file_map[name] = data[off : off + sz]

    if "app.toml" not in file_map:
        raise ValueError(f"{app_path}: missing 'app.toml' in archive")
    manifest = validate_manifest_and_files(file_map["app.toml"], file_map, str(app_path))
    print(
        f"[mkapp] verified {app_path} ({manifest['name']} [{manifest['identifier']}], "
        f"runtime={manifest['runtime']}, {count} entries, GRD1 + manifest + icon OK)"
    )
    return manifest, file_map


def main() -> int:
    ap = argparse.ArgumentParser(description="Validate and pack Rayquaza `.app` bundles (GRD1 format)")
    ap.add_argument("source", type=Path, help="Input .app source directory (or packed .app file with --verify)")
    ap.add_argument("-o", "--output", type=Path, help="Output packed .app archive path")
    ap.add_argument("--validate-only", action="store_true", help="Validate source directory without writing archive")
    ap.add_argument("--verify", action="store_true", help="Verify an existing packed .app archive")
    args = ap.parse_args()

    if args.verify:
        verify_app(args.source)
        return 0

    if args.validate_only:
        fm = collect_bundle_dir(args.source)
        m = validate_manifest_and_files(fm["app.toml"], fm, str(args.source))
        print(f"[mkapp] valid source {args.source} ({m['name']} [{m['identifier']}], runtime={m['runtime']}, {len(fm)} files)")
        return 0

    if args.output is None:
        ap.error("-o/--output is required unless --validate-only or --verify is specified")
    pack_app(args.source, args.output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
