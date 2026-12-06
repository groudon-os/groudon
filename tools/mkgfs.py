#!/usr/bin/env python3
"""Offline GFS v1 disk image formatter and seeder for Groudon.

Produces a raw disk image matching src/l4_dev/devices.asm:gfs_format_locked
byte-for-byte when unseeded, and supports seeding <= 4096 B files into the
root directory (inodes 2, 3, ..., extent blocks 6, 7, ...).

On-disk GFS v1 layout (4 KiB blocks, little-endian):
  Block 0: Superblock Slot 0 (zeroed initially so only Slot 1 Gen 1 is valid)
  Block 1: Superblock Slot 1 (128 B GfsSuperblock, gen=1, CRC32C over [0..128))
  Block 2: GfsRootBlock      (64 B header + 63 * 64 B GfsInode, CRC32C over 4096 B)
  Block 3: GfsAllocBlock     (64 B header + 4032 B bitmap, CRC32C over 4096 B)
  Block 4..5: Free blocks reserved for first CoW commit (Gen 2 root & alloc)
  Block 6+:   Seeded file 4 KiB extent blocks
"""

import argparse
import struct
import sys
from pathlib import Path

GFS_BLOCK_SIZE = 4096
GFS_SUPER_MAGIC = 0x47524F5544465331  # "GROUDFS1"
GFS_ROOT_MAGIC = 0x474653524F4F5431   # "GFSROOT1"
GFS_ALLOC_MAGIC = 0x474653414C4F4331  # "GFSALOC1"
GFS_VERSION_1 = 1
GFS_F_CLEAN = 1 << 1
GFS_INO_DIR = 1
GFS_INO_FILE = 2
GFS_MAX_INODES = 63
GFS_SUPERBLOCK_SIZE = 128
GFS_MIN_BLOCKS = 16
GFS_MAX_BLOCKS = 32000
GFS_FIRST_SEED_EXTENT_BLK = 6

# Castagnoli CRC32C reflected polynomial (matches std/hash/crc32c.asm)
CRC32C_POLY = 0x82F63B78


def _make_crc32c_table() -> list[int]:
    tbl = []
    for i in range(256):
        c = i
        for _ in range(8):
            if c & 1:
                c = (c >> 1) ^ CRC32C_POLY
            else:
                c >>= 1
        tbl.append(c & 0xFFFFFFFF)
    return tbl


_CRC32C_TBL = _make_crc32c_table()


def crc32c_hash(data: bytes | bytearray | memoryview) -> int:
    crc = 0xFFFFFFFF
    tbl = _CRC32C_TBL
    for b in data:
        crc = (crc >> 8) ^ tbl[(crc ^ b) & 0xFF]
    return (~crc) & 0xFFFFFFFF


def validate_filename(name: str) -> bytes:
    nb = name.encode("utf-8")
    if not nb or len(nb) > 27:
        raise ValueError(f"filename length must be 1..27 bytes: {name!r}")
    if b"/" in nb or b"\x00" in nb or nb in (b".", b".."):
        raise ValueError(f"invalid GFS filename (must be single flat component): {name!r}")
    return nb


def pack_inode(
    ino: int,
    parent_ino: int,
    kind: int,
    flags: int = 0,
    version: int = 0,
    size_bytes: int = 0,
    ext_block: int = 0,
    ext_blocks: int = 0,
    name_bytes: bytes = b"",
) -> bytes:
    if len(name_bytes) > 27:
        raise ValueError("inode name exceeds 27 bytes")
    padded = name_bytes + b"\x00" * (27 - len(name_bytes))
    rec = struct.pack(
        "<IIHHIQQIB27s",
        ino,
        parent_ino,
        kind,
        flags,
        version,
        size_bytes,
        ext_block,
        ext_blocks,
        len(name_bytes),
        padded,
    )
    assert len(rec) == 64
    return rec


def build_gfs_image(total_blocks: int, seeds: list[tuple[str, bytes]]) -> bytearray:
    if total_blocks < GFS_MIN_BLOCKS or total_blocks > GFS_MAX_BLOCKS:
        raise ValueError(f"total_blocks must be in [{GFS_MIN_BLOCKS}..{GFS_MAX_BLOCKS}], got {total_blocks}")
    if len(seeds) > GFS_MAX_INODES - 1:
        raise ValueError(f"too many seeded files (max {GFS_MAX_INODES - 1})")

    seen: set[str] = set()
    validated: list[tuple[bytes, bytes]] = []
    for name, data in seeds:
        nb = validate_filename(name)
        if name in seen:
            raise ValueError(f"duplicate seeded filename: {name!r}")
        if len(data) > GFS_BLOCK_SIZE:
            raise ValueError(f"seeded file {name!r} exceeds v1 single-extent limit ({len(data)} > {GFS_BLOCK_SIZE} B)")
        seen.add(name)
        validated.append((nb, data))

    img = bytearray(total_blocks * GFS_BLOCK_SIZE)

    # Track allocated blocks: 0 (SB0), 1 (SB1), 2 (Root), 3 (Alloc)
    alloc_bits = [0, 1, 2, 3]
    next_ext_blk = GFS_FIRST_SEED_EXTENT_BLK

    # 1. Build Gen 1 GfsRootBlock (Block 2)
    root_blk = bytearray(GFS_BLOCK_SIZE)
    inode_count = 1 + len(validated)
    next_ino = 2 + len(validated)
    struct.pack_into("<QQIII", root_blk, 0, GFS_ROOT_MAGIC, 1, inode_count, next_ino, 0)

    # Inode 0: root DIR (ino=1, parent_ino=1, kind=GFS_INO_DIR) — matches gfs_format_locked
    root_blk[64:128] = pack_inode(ino=1, parent_ino=1, kind=GFS_INO_DIR)

    # Inodes 1..N: seeded root files (ino=2, 3, ..., extent blocks 6, 7, ...)
    for idx, (nb, data) in enumerate(validated):
        ino = 2 + idx
        if len(data) > 0:
            if next_ext_blk >= total_blocks:
                raise ValueError("disk image too small for seeded files")
            ext_blk = next_ext_blk
            next_ext_blk += 1
            alloc_bits.append(ext_blk)
            ext_blocks = 1
            blk_off = ext_blk * GFS_BLOCK_SIZE
            img[blk_off : blk_off + len(data)] = data
        else:
            ext_blk = 0
            ext_blocks = 0

        off = 64 + (1 + idx) * 64
        root_blk[off : off + 64] = pack_inode(
            ino=ino,
            parent_ino=1,
            kind=GFS_INO_FILE,
            flags=0,
            version=1,
            size_bytes=len(data),
            ext_block=ext_blk,
            ext_blocks=ext_blocks,
            name_bytes=nb,
        )

    root_crc = crc32c_hash(root_blk)
    struct.pack_into("<I", root_blk, 24, root_crc)
    img[2 * GFS_BLOCK_SIZE : 3 * GFS_BLOCK_SIZE] = root_blk

    # 2. Build Gen 1 GfsAllocBlock (Block 3)
    alloc_blk = bytearray(GFS_BLOCK_SIZE)
    free_blocks = total_blocks - len(alloc_bits)
    struct.pack_into("<QQQQI", alloc_blk, 0, GFS_ALLOC_MAGIC, 1, total_blocks, free_blocks, 0)
    for b in alloc_bits:
        alloc_blk[64 + (b >> 3)] |= 1 << (b & 7)
    alloc_crc = crc32c_hash(alloc_blk)
    struct.pack_into("<I", alloc_blk, 32, alloc_crc)
    img[3 * GFS_BLOCK_SIZE : 4 * GFS_BLOCK_SIZE] = alloc_blk

    # 3. Block 0 = Superblock Slot 0 (all zeros)
    # (already zeroed in img)

    # 4. Block 1 = Superblock Slot 1 (Gen 1, CRC32C over [0..128) with crc32c=0)
    sb_blk = bytearray(GFS_BLOCK_SIZE)
    struct.pack_into(
        "<QIIQQQQQ16sII48s",
        sb_blk,
        0,
        GFS_SUPER_MAGIC,
        GFS_VERSION_1,
        GFS_BLOCK_SIZE,
        1,              # generation
        2,              # root_tree_lba
        3,              # alloc_tree_lba
        total_blocks,
        free_blocks,
        b"\x00" * 16,   # volume_uuid
        GFS_F_CLEAN,
        0,              # crc32c placeholder
        b"\x00" * 48,   # pad
    )
    sb_crc = crc32c_hash(sb_blk[:GFS_SUPERBLOCK_SIZE])
    struct.pack_into("<I", sb_blk, 0x4C, sb_crc)
    img[1 * GFS_BLOCK_SIZE : 2 * GFS_BLOCK_SIZE] = sb_blk

    return img


def verify_gfs_image(img: bytes | bytearray, expected_seeds: int | None = None) -> dict[str, int]:
    """Self-test verification mirroring src/l4_dev/devices.asm:gfs_mount_or_remount_locked."""
    # Verify Castagnoli CRC32C table & standard check value ("123456789" -> 0xE3069283)
    assert _CRC32C_TBL[128] == CRC32C_POLY, "CRC32C polynomial table mismatch"
    assert crc32c_hash(b"123456789") == 0xE3069283, "CRC32C known-answer check failed"

    if len(img) % GFS_BLOCK_SIZE != 0 or len(img) < GFS_MIN_BLOCKS * GFS_BLOCK_SIZE:
        raise AssertionError(f"invalid image size: {len(img)}")
    total_blocks = len(img) // GFS_BLOCK_SIZE

    # Slot 0 must be zeroed on freshly formatted Gen 1 image
    sb0 = img[0:GFS_BLOCK_SIZE]
    if any(sb0):
        raise AssertionError("Superblock Slot 0 is non-zero")

    # Slot 1 verification (mirrors gfs_try_load_slot_locked)
    sb1 = bytearray(img[GFS_BLOCK_SIZE : 2 * GFS_BLOCK_SIZE])
    magic, ver, bsz, gen, root_lba, alloc_lba, sb_tot, sb_free = struct.unpack_from("<QIIQQQQQ", sb1, 0)
    flags, saved_sb_crc = struct.unpack_from("<II", sb1, 0x48)
    assert magic == GFS_SUPER_MAGIC, f"bad superblock magic: {magic:#x}"
    assert ver == GFS_VERSION_1, f"bad superblock version: {ver}"
    assert bsz == GFS_BLOCK_SIZE, f"bad block_size: {bsz}"
    assert gen == 1 and (gen & 1) == 1, f"bad generation/slot parity: {gen}"
    assert root_lba == 2 and alloc_lba == 3, f"unexpected root/alloc LBA: {root_lba}/{alloc_lba}"
    assert sb_tot == total_blocks, f"total_blocks mismatch: {sb_tot} != {total_blocks}"
    assert flags == GFS_F_CLEAN, f"unexpected flags: {flags:#x}"
    struct.pack_into("<I", sb1, 0x4C, 0)
    calc_sb_crc = crc32c_hash(sb1[:GFS_SUPERBLOCK_SIZE])
    assert calc_sb_crc == saved_sb_crc, f"superblock CRC32C mismatch: {calc_sb_crc:#x} != {saved_sb_crc:#x}"

    # Root block verification (Block 2)
    root_blk = bytearray(img[root_lba * GFS_BLOCK_SIZE : (root_lba + 1) * GFS_BLOCK_SIZE])
    rmagic, rgen, icnt, next_ino, saved_rcrc = struct.unpack_from("<QQIII", root_blk, 0)
    assert rmagic == GFS_ROOT_MAGIC, f"bad root magic: {rmagic:#x}"
    assert rgen == gen, f"root gen mismatch: {rgen} != {gen}"
    if expected_seeds is not None:
        assert icnt == 1 + expected_seeds, f"inode_count mismatch: {icnt}"
        assert next_ino == 2 + expected_seeds, f"next_ino mismatch: {next_ino}"
    struct.pack_into("<I", root_blk, 24, 0)
    calc_rcrc = crc32c_hash(root_blk)
    assert calc_rcrc == saved_rcrc, f"root block CRC32C mismatch: {calc_rcrc:#x} != {saved_rcrc:#x}"

    # Alloc block verification (Block 3)
    alloc_blk = bytearray(img[alloc_lba * GFS_BLOCK_SIZE : (alloc_lba + 1) * GFS_BLOCK_SIZE])
    amagic, agen, atot, afree, saved_acrc = struct.unpack_from("<QQQQI", alloc_blk, 0)
    assert amagic == GFS_ALLOC_MAGIC, f"bad alloc magic: {amagic:#x}"
    assert agen == gen, f"alloc gen mismatch: {agen} != {gen}"
    assert atot == total_blocks, f"alloc total_blocks mismatch: {atot}"
    assert afree == sb_free, f"free_blocks mismatch between SB ({sb_free}) and Alloc ({afree})"
    assert (alloc_blk[64] & 0x0F) == 0x0F, "blocks 0..3 not marked allocated"
    used_bits = sum(bin(b).count("1") for b in alloc_blk[64:])
    assert afree == total_blocks - used_bits, f"bitmap popcount mismatch: {afree} != {total_blocks - used_bits}"
    struct.pack_into("<I", alloc_blk, 32, 0)
    calc_acrc = crc32c_hash(alloc_blk)
    assert calc_acrc == saved_acrc, f"alloc block CRC32C mismatch: {calc_acrc:#x} != {saved_acrc:#x}"

    return {
        "total_blocks": total_blocks,
        "free_blocks": afree,
        "inodes": icnt,
        "sb_crc": saved_sb_crc,
        "root_crc": saved_rcrc,
        "alloc_crc": saved_acrc,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Format an offline GFS v1 disk image for Groudon.")
    ap.add_argument("-o", "--output", required=True, type=Path, help="Output raw disk image path")
    ap.add_argument("--size-mb", type=int, default=4, help="Disk image size in MiB (default: 4)")
    ap.add_argument(
        "--seed",
        action="extend",
        nargs="+",
        default=[],
        metavar="NAME=HOST_PATH",
        help="Seed one or more <=4096 B files into the GFS root directory",
    )
    args = ap.parse_args()

    if args.size_mb <= 0:
        print("[mkgfs] --size-mb must be positive", file=sys.stderr)
        return 1
    total_blocks = (args.size_mb * 1024 * 1024) // GFS_BLOCK_SIZE

    seeds: list[tuple[str, bytes]] = []
    for spec in args.seed:
        if "=" not in spec:
            print(f"[mkgfs] invalid --seed entry (expected name=host_path): {spec}", file=sys.stderr)
            return 1
        name, host_path = spec.split("=", 1)
        try:
            data = Path(host_path).read_bytes()
        except OSError as exc:
            print(f"[mkgfs] failed to read seed file {host_path}: {exc}", file=sys.stderr)
            return 1
        seeds.append((name, data))

    try:
        img = build_gfs_image(total_blocks, seeds)
        info = verify_gfs_image(img, expected_seeds=len(seeds))
    except (ValueError, AssertionError) as exc:
        print(f"[mkgfs] error: {exc}", file=sys.stderr)
        return 1

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(img)
    print(
        f"[GFS1] wrote {args.output} ({args.size_mb} MiB, {info['total_blocks']} blocks, "
        f"free={info['free_blocks']}, seeds={len(seeds)}, "
        f"sb_crc={info['sb_crc']:#010x}, root_crc={info['root_crc']:#010x}, alloc_crc={info['alloc_crc']:#010x})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
