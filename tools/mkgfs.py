#!/usr/bin/env python3
"""Offline GFS v1/v2 disk image formatter, multi-block seeder, and full verifier for Groudon.

Produces a raw disk image matching src/l4_dev/devices.asm:gfs_format_locked
byte-for-byte when unseeded or seeded with flat <= 4096 B v1 files, and supports
subdirectories (e.g. bin/hello.gex), multi-block CoW indirect files (> 4096 B up to
504 * 4096 = 2,064,384 B via GfsIndirectBlock + GFS_VERSION_2), and immutable files.

On-disk layout (4 KiB blocks, little-endian):
  Block 0: Superblock Slot 0 (zeroed initially so only Slot 1 Gen 1 is valid)
  Block 1: Superblock Slot 1 (128 B GfsSuperblock, gen=1, CRC32C over [0..128))
  Block 2: GfsRootBlock      (64 B header + 63 * 64 B GfsInode, CRC32C over 4096 B)
  Block 3: GfsAllocBlock     (64 B header + 4032 B bitmap, CRC32C over 4096 B)
  Block 4..5: Free blocks reserved for first CoW commit (Gen 2 root & alloc)
  Block 6+:   Seeded file data blocks & GfsIndirectBlock metadata blocks
"""

from __future__ import annotations

import argparse
import struct
import sys
from pathlib import Path

GFS_BLOCK_SIZE = 4096
GFS_SUPER_MAGIC = 0x47524F5544465331  # "GROUDFS1"
GFS_ROOT_MAGIC = 0x474653524F4F5431   # "GFSROOT1"
GFS_ALLOC_MAGIC = 0x474653414C4F4331  # "GFSALOC1"
GFS_INDIR_MAGIC = 0x474653494E445231  # "GFSINDR1"
GFS_VERSION_1 = 1
GFS_VERSION_2 = 2
GFS_F_CLEAN = 1 << 1
GFS_INO_DIR = 1
GFS_INO_FILE = 2
GFS_INOF_INDIRECT = 1 << 0
GFS_INOF_IMMUTABLE = 1 << 1
GFS_INOF_CONTIG = 1 << 2
GFS_MAX_INODES = 63
GFS_MAX_INDIR_BLKS = 504
GFS_MAX_CONTIG_BLKS = 4096
GFS_MAX_FILE_BYTES = GFS_MAX_CONTIG_BLKS * GFS_BLOCK_SIZE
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


def validate_component(comp: str) -> bytes:
    nb = comp.encode("utf-8")
    if not nb or len(nb) > 27:
        raise ValueError(f"component length must be 1..27 bytes: {comp!r}")
    if b"/" in nb or b"\x00" in nb or nb in (b".", b".."):
        raise ValueError(f"invalid GFS path component: {comp!r}")
    return nb


def validate_rel_path(path: str) -> list[bytes]:
    p = path.lstrip("/")
    if not p or len(p.encode("utf-8")) > 127:
        raise ValueError(f"invalid GFS path: {path!r}")
    parts = p.split("/")
    return [validate_component(c) for c in parts]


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


def pack_indirect_block(gen: int, ino: int, data_blocks: list[int]) -> bytes:
    if not (1 <= len(data_blocks) <= GFS_MAX_INDIR_BLKS):
        raise ValueError(f"indirect block_count out of range: {len(data_blocks)}")
    blk = bytearray(GFS_BLOCK_SIZE)
    struct.pack_into("<QQIII", blk, 0, GFS_INDIR_MAGIC, gen, len(data_blocks), 0, ino)
    for i, lba in enumerate(data_blocks):
        struct.pack_into("<Q", blk, 64 + i * 8, lba)
    crc = crc32c_hash(blk)
    struct.pack_into("<I", blk, 0x14, crc)
    return bytes(blk)


def build_gfs_image(
    total_blocks: int,
    seeds: list[tuple[str, bytes]],
    immutable_paths: set[str] | None = None,
    immutable_dirs: set[str] | None = None,
    mkdir_paths: list[str] | None = None,
) -> bytearray:
    if total_blocks < GFS_MIN_BLOCKS or total_blocks > GFS_MAX_BLOCKS:
        raise ValueError(f"total_blocks must be in [{GFS_MIN_BLOCKS}..{GFS_MAX_BLOCKS}], got {total_blocks}")
    imm_norm = {p.lstrip("/") for p in (immutable_paths or set())}
    imm_dir_norm = {p.strip("/") for p in (immutable_dirs or set())}

    seen_files: set[str] = set()
    img = bytearray(total_blocks * GFS_BLOCK_SIZE)
    alloc_bits = [0, 1, 2, 3]
    next_ext_blk = GFS_FIRST_SEED_EXTENT_BLK

    # Build inode list: slot 0 = root DIR (ino=1)
    inodes: list[bytes] = [pack_inode(ino=1, parent_ino=1, kind=GFS_INO_DIR)]
    dir_inodes: dict[tuple[bytes, ...], int] = {(): 1}
    next_ino = 2
    used_v2 = False

    def ensure_dir_chain(dir_parts: list[bytes]) -> int:
        nonlocal next_ino
        cur_prefix: tuple[bytes, ...] = ()
        parent_ino = 1
        for comp in dir_parts:
            cur_prefix = cur_prefix + (comp,)
            if cur_prefix not in dir_inodes:
                if len(inodes) >= GFS_MAX_INODES:
                    raise ValueError(f"exceeded GFS_MAX_INODES ({GFS_MAX_INODES})")
                dino = next_ino
                next_ino += 1
                dir_inodes[cur_prefix] = dino
                dpath = "/".join(c.decode("utf-8") for c in cur_prefix)
                dflags = GFS_INOF_IMMUTABLE if dpath in imm_dir_norm else 0
                inodes.append(
                    pack_inode(
                        ino=dino,
                        parent_ino=parent_ino,
                        kind=GFS_INO_DIR,
                        flags=dflags,
                        version=1,
                        size_bytes=0,
                        ext_block=0,
                        ext_blocks=0,
                        name_bytes=comp,
                    )
                )
            parent_ino = dir_inodes[cur_prefix]
        return parent_ino

    for raw_dir in mkdir_paths or []:
        parts = validate_rel_path(raw_dir)
        ensure_dir_chain(parts)

    for raw_path, data in seeds:
        parts = validate_rel_path(raw_path)
        norm = "/".join(c.decode("utf-8") for c in parts)
        if norm in seen_files:
            raise ValueError(f"duplicate seeded path: {raw_path!r}")
        if tuple(parts) in dir_inodes:
            raise ValueError(f"seeded file collides with directory: {raw_path!r}")
        if len(data) > GFS_MAX_FILE_BYTES:
            raise ValueError(f"seeded file {raw_path!r} exceeds max size ({len(data)} > {GFS_MAX_FILE_BYTES} B)")
        seen_files.add(norm)

        # Create any missing parent directories cleanly
        parent_ino = ensure_dir_chain(parts[:-1])

        if len(inodes) >= GFS_MAX_INODES:
            raise ValueError(f"exceeded GFS_MAX_INODES ({GFS_MAX_INODES})")
        ino = next_ino
        next_ino += 1
        nb = parts[-1]
        inof = GFS_INOF_IMMUTABLE if norm in imm_norm else 0

        if len(data) == 0:
            ext_blk = 0
            ext_blocks = 0
        elif len(data) <= GFS_BLOCK_SIZE:
            # Exact v1 single direct block (byte-for-byte compatible!)
            if next_ext_blk >= total_blocks:
                raise ValueError("disk image too small for seeded files")
            ext_blk = next_ext_blk
            next_ext_blk += 1
            alloc_bits.append(ext_blk)
            ext_blocks = 1
            blk_off = ext_blk * GFS_BLOCK_SIZE
            img[blk_off : blk_off + len(data)] = data
        elif len(data) <= GFS_MAX_INDIR_BLKS * GFS_BLOCK_SIZE:
            # Multi-block CoW indirect file (GFS_INOF_INDIRECT + GfsIndirectBlock)
            used_v2 = True
            inof |= GFS_INOF_INDIRECT
            nblks = (len(data) + GFS_BLOCK_SIZE - 1) // GFS_BLOCK_SIZE
            if next_ext_blk + nblks + 1 > total_blocks:
                raise ValueError("disk image too small for multi-block seeded file")
            data_lbas: list[int] = []
            for p in range(nblks):
                lba = next_ext_blk
                next_ext_blk += 1
                alloc_bits.append(lba)
                data_lbas.append(lba)
                chunk = data[p * GFS_BLOCK_SIZE : (p + 1) * GFS_BLOCK_SIZE]
                boff = lba * GFS_BLOCK_SIZE
                img[boff : boff + len(chunk)] = chunk
            ind_lba = next_ext_blk
            next_ext_blk += 1
            alloc_bits.append(ind_lba)
            ind_bytes = pack_indirect_block(gen=1, ino=ino, data_blocks=data_lbas)
            img[ind_lba * GFS_BLOCK_SIZE : (ind_lba + 1) * GFS_BLOCK_SIZE] = ind_bytes
            ext_blk = ind_lba
            ext_blocks = nblks
        else:
            # Large contiguous extent file (GFS_INOF_CONTIG, up to 16 MiB)
            used_v2 = True
            inof |= GFS_INOF_CONTIG
            nblks = (len(data) + GFS_BLOCK_SIZE - 1) // GFS_BLOCK_SIZE
            if next_ext_blk + nblks > total_blocks:
                raise ValueError("disk image too small for contiguous seeded file")
            ext_blk = next_ext_blk
            for p in range(nblks):
                lba = next_ext_blk
                next_ext_blk += 1
                alloc_bits.append(lba)
                chunk = data[p * GFS_BLOCK_SIZE : (p + 1) * GFS_BLOCK_SIZE]
                boff = lba * GFS_BLOCK_SIZE
                img[boff : boff + len(chunk)] = chunk
            ext_blocks = nblks

        inodes.append(
            pack_inode(
                ino=ino,
                parent_ino=parent_ino,
                kind=GFS_INO_FILE,
                flags=inof,
                version=1,
                size_bytes=len(data),
                ext_block=ext_blk,
                ext_blocks=ext_blocks,
                name_bytes=nb,
            )
        )

    # 1. Build Gen 1 GfsRootBlock (Block 2)
    root_blk = bytearray(GFS_BLOCK_SIZE)
    inode_count = len(inodes)
    struct.pack_into("<QQIII", root_blk, 0, GFS_ROOT_MAGIC, 1, inode_count, next_ino, 0)
    for idx, irec in enumerate(inodes):
        off = 64 + idx * 64
        root_blk[off : off + 64] = irec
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
    # 4. Block 1 = Superblock Slot 1 (Gen 1, CRC32C over [0..128) with crc32c=0)
    sb_ver = GFS_VERSION_2 if used_v2 else GFS_VERSION_1
    sb_blk = bytearray(GFS_BLOCK_SIZE)
    struct.pack_into(
        "<QIIQQQQQ16sII48s",
        sb_blk,
        0,
        GFS_SUPER_MAGIC,
        sb_ver,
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


def _try_parse_superblock(img: bytes | bytearray, slot: int) -> dict | None:
    sb = bytearray(img[slot * GFS_BLOCK_SIZE : (slot + 1) * GFS_BLOCK_SIZE])
    magic, ver, bsz, gen, root_lba, alloc_lba, sb_tot, sb_free = struct.unpack_from("<QIIQQQQQ", sb, 0)
    flags, saved_crc = struct.unpack_from("<II", sb, 0x48)
    if magic != GFS_SUPER_MAGIC or ver not in (GFS_VERSION_1, GFS_VERSION_2) or bsz != GFS_BLOCK_SIZE:
        return None
    if gen == 0 or (gen & 1) != slot:
        return None
    struct.pack_into("<I", sb, 0x4C, 0)
    if crc32c_hash(sb[:GFS_SUPERBLOCK_SIZE]) != saved_crc:
        return None
    return {
        "slot": slot,
        "ver": ver,
        "gen": gen,
        "root_lba": root_lba,
        "alloc_lba": alloc_lba,
        "total_blocks": sb_tot,
        "free_blocks": sb_free,
        "flags": flags,
        "sb_crc": saved_crc,
    }


def verify_gfs_image(
    img: bytes | bytearray,
    expected_seeds: int | None = None,
    allow_live_gen: bool = False,
) -> dict[str, int]:
    """Full structural & CoW integrity verifier (works on both fresh Gen-1 & post-boot live images!)."""
    assert _CRC32C_TBL[128] == CRC32C_POLY, "CRC32C polynomial table mismatch"
    assert crc32c_hash(b"123456789") == 0xE3069283, "CRC32C known-answer check failed"

    if len(img) % GFS_BLOCK_SIZE != 0 or len(img) < GFS_MIN_BLOCKS * GFS_BLOCK_SIZE:
        raise AssertionError(f"invalid image size: {len(img)}")
    total_blocks = len(img) // GFS_BLOCK_SIZE

    if not allow_live_gen:
        if any(img[0:GFS_BLOCK_SIZE]):
            raise AssertionError("Superblock Slot 0 is non-zero on fresh image")
        sb = _try_parse_superblock(img, 1)
        assert sb is not None and sb["gen"] == 1 and sb["root_lba"] == 2 and sb["alloc_lba"] == 3, "invalid Gen-1 SB"
    else:
        cands = [s for s in (_try_parse_superblock(img, 0), _try_parse_superblock(img, 1)) if s is not None]
        if not cands:
            raise AssertionError("no valid GFS superblock found in slot 0 or 1")
        sb = max(cands, key=lambda x: x["gen"])

    gen = sb["gen"]
    root_lba = sb["root_lba"]
    alloc_lba = sb["alloc_lba"]
    assert sb["total_blocks"] == total_blocks, f"total_blocks mismatch: {sb['total_blocks']} != {total_blocks}"
    assert 2 <= root_lba < total_blocks and 2 <= alloc_lba < total_blocks and root_lba != alloc_lba

    # Root block verification
    root_blk = bytearray(img[root_lba * GFS_BLOCK_SIZE : (root_lba + 1) * GFS_BLOCK_SIZE])
    rmagic, rgen, icnt, next_ino, saved_rcrc = struct.unpack_from("<QQIII", root_blk, 0)
    assert rmagic == GFS_ROOT_MAGIC, f"bad root magic: {rmagic:#x}"
    assert rgen == gen, f"root gen mismatch: {rgen} != {gen}"
    struct.pack_into("<I", root_blk, 24, 0)
    calc_rcrc = crc32c_hash(root_blk)
    assert calc_rcrc == saved_rcrc, f"root block CRC32C mismatch: {calc_rcrc:#x} != {saved_rcrc:#x}"

    # Alloc block verification
    alloc_blk = bytearray(img[alloc_lba * GFS_BLOCK_SIZE : (alloc_lba + 1) * GFS_BLOCK_SIZE])
    amagic, agen, atot, afree, saved_acrc = struct.unpack_from("<QQQQI", alloc_blk, 0)
    assert amagic == GFS_ALLOC_MAGIC, f"bad alloc magic: {amagic:#x}"
    assert agen == gen, f"alloc gen mismatch: {agen} != {gen}"
    assert atot == total_blocks, f"alloc total_blocks mismatch: {atot}"
    assert afree == sb["free_blocks"], f"free_blocks mismatch: SB={sb['free_blocks']} Alloc={afree}"
    struct.pack_into("<I", alloc_blk, 32, 0)
    calc_acrc = crc32c_hash(alloc_blk)
    assert calc_acrc == saved_acrc, f"alloc block CRC32C mismatch: {calc_acrc:#x} != {saved_acrc:#x}"

    def bm_get(b: int) -> int:
        return (alloc_blk[64 + (b >> 3)] >> (b & 7)) & 1

    # Walk all 63 inodes & verify zero duplicate block refs, valid parents, and valid indirect blocks!
    live_inodes: dict[int, tuple[int, int, int, int, int, int]] = {}
    ref_blocks: set[int] = {0, 1, root_lba, alloc_lba}
    file_count = 0
    indirect_files = 0
    for idx in range(GFS_MAX_INODES):
        off = 64 + idx * 64
        ino, parent_ino, kind, iflags, ver, size_b, ext_b, ext_cnt, nlen, raw_name = struct.unpack_from(
            "<IIHHIQQIB27s", root_blk, off
        )
        if ino == 0:
            continue
        assert ino not in live_inodes, f"duplicate inode {ino}"
        assert (iflags & ~(GFS_INOF_INDIRECT | GFS_INOF_IMMUTABLE | GFS_INOF_CONTIG)) == 0, f"unknown inode flags {iflags:#x}"
        live_inodes[ino] = (parent_ino, kind, iflags, size_b, ext_b, ext_cnt)
        if kind == GFS_INO_FILE:
            file_count += 1
            if iflags & GFS_INOF_CONTIG:
                assert (iflags & GFS_INOF_INDIRECT) == 0, f"inode {ino} has both CONTIG and INDIRECT"
                assert sb["ver"] == GFS_VERSION_2, "contig inode present in v1 superblock!"
                exp_cnt = (size_b + GFS_BLOCK_SIZE - 1) // GFS_BLOCK_SIZE if size_b > 0 else 0
                assert 1 <= exp_cnt <= GFS_MAX_CONTIG_BLKS and ext_cnt == exp_cnt, (
                    f"contig count mismatch: ext_cnt={ext_cnt} exp={exp_cnt}"
                )
                assert 2 <= ext_b and ext_b + exp_cnt <= total_blocks, f"bad contig range {ext_b}..{ext_b + exp_cnt}"
                for p in range(exp_cnt):
                    dlba = ext_b + p
                    assert dlba not in ref_blocks, f"duplicate block ref on contig LBA {dlba}"
                    ref_blocks.add(dlba)
            elif iflags & GFS_INOF_INDIRECT:
                indirect_files += 1
                assert sb["ver"] == GFS_VERSION_2, "indirect inode present in v1 superblock!"
                assert 2 <= ext_b < total_blocks, f"bad indirect LBA {ext_b}"
                assert ext_b not in ref_blocks, f"duplicate block ref on indirect LBA {ext_b}"
                ref_blocks.add(ext_b)
                iblk = bytearray(img[ext_b * GFS_BLOCK_SIZE : (ext_b + 1) * GFS_BLOCK_SIZE])
                imagic, igen, icount, saved_icrc, iino = struct.unpack_from("<QQIII", iblk, 0)
                assert imagic == GFS_INDIR_MAGIC, f"bad indirect magic at LBA {ext_b}: {imagic:#x}"
                assert 0 < igen <= gen, f"bad indirect gen {igen} > {gen}"
                assert iino == ino, f"indirect ino mismatch: {iino} != {ino}"
                exp_cnt = (size_b + GFS_BLOCK_SIZE - 1) // GFS_BLOCK_SIZE if size_b > 0 else 0
                assert 1 <= icount <= GFS_MAX_INDIR_BLKS and icount == exp_cnt and ext_cnt == icount, (
                    f"indirect count mismatch: icount={icount} ext_cnt={ext_cnt} exp={exp_cnt}"
                )
                struct.pack_into("<I", iblk, 0x14, 0)
                assert crc32c_hash(iblk) == saved_icrc, f"indirect CRC32C mismatch at LBA {ext_b}"
                for p in range(GFS_MAX_INDIR_BLKS):
                    dlba = struct.unpack_from("<Q", iblk, 64 + p * 8)[0]
                    if p >= icount:
                        assert dlba == 0, f"non-zero trailing indirect entry {p}={dlba}"
                    elif dlba != 0:
                        assert 2 <= dlba < total_blocks, f"bad data LBA {dlba}"
                        assert dlba not in ref_blocks, f"duplicate block ref on data LBA {dlba}"
                        ref_blocks.add(dlba)
            else:
                assert size_b <= GFS_BLOCK_SIZE, f"direct file {ino} exceeds 4096 B: {size_b}"
                if ext_b != 0:
                    assert 2 <= ext_b < total_blocks, f"bad direct LBA {ext_b}"
                    assert ext_b not in ref_blocks, f"duplicate block ref on direct LBA {ext_b}"
                    ref_blocks.add(ext_b)

    assert 1 in live_inodes and live_inodes[1][1] == GFS_INO_DIR, "missing root DIR inode 1"
    for ino, (parent_ino, _kind, *_rest) in live_inodes.items():
        assert parent_ino in live_inodes and live_inodes[parent_ino][1] == GFS_INO_DIR, (
            f"inode {ino} references missing/non-dir parent {parent_ino}"
        )

    if expected_seeds is not None:
        assert file_count == expected_seeds, f"file_count mismatch: {file_count} != {expected_seeds}"

    # Verify bitmap matches referenced blocks EXACTLY (zero leaked blocks, zero unallocated live blocks!)
    for b in ref_blocks:
        assert bm_get(b) == 1, f"referenced block {b} is NOT marked allocated in bitmap!"
    used_bits = sum(bin(b).count("1") for b in alloc_blk[64:])
    assert afree == total_blocks - used_bits, f"bitmap popcount mismatch: afree={afree} != {total_blocks - used_bits}"
    assert used_bits == len(ref_blocks), (
        f"bitmap leak/mismatch: used_bits={used_bits} != referenced={len(ref_blocks)}"
    )

    return {
        "ver": sb["ver"],
        "gen": gen,
        "total_blocks": total_blocks,
        "free_blocks": afree,
        "inodes": len(live_inodes),
        "files": file_count,
        "indirect_files": indirect_files,
        "sb_crc": sb["sb_crc"],
        "root_crc": saved_rcrc,
        "alloc_crc": saved_acrc,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Format/verify an offline GFS v1/v2 disk image for Groudon.")
    ap.add_argument("-o", "--output", type=Path, help="Output raw disk image path")
    ap.add_argument("--verify", type=Path, help="Verify an existing (including post-boot live) GFS disk image")
    ap.add_argument("--size-mb", type=int, default=4, help="Disk image size in MiB (default: 4)")
    ap.add_argument(
        "--seed",
        action="extend",
        nargs="+",
        default=[],
        metavar="PATH=HOST_PATH",
        help="Seed one or more files (flat or subdir/name, direct or multi-block >4 KiB)",
    )
    ap.add_argument(
        "--seed-ro",
        action="extend",
        nargs="+",
        default=[],
        metavar="PATH=HOST_PATH",
        help="Seed one or more immutable (GFS_INOF_IMMUTABLE) files",
    )
    ap.add_argument(
        "--ro-dir",
        action="extend",
        nargs="+",
        default=[],
        metavar="DIR",
        help="Mark one or more seeded folders as immutable (GFS_INOF_IMMUTABLE)",
    )
    ap.add_argument(
        "--mkdir",
        action="extend",
        nargs="+",
        default=[],
        metavar="DIR",
        help="Create one or more empty directories (and any missing parents)",
    )
    args = ap.parse_args()

    if args.verify is not None:
        try:
            info = verify_gfs_image(args.verify.read_bytes(), allow_live_gen=True)
        except (OSError, ValueError, AssertionError) as exc:
            print(f"[mkgfs] VERIFY FAIL ({args.verify}): {exc}", file=sys.stderr)
            return 1
        print(
            f"[GFS{info['ver']} VERIFY OK] {args.verify}: gen={info['gen']}, "
            f"blocks={info['total_blocks']}, free={info['free_blocks']}, "
            f"inodes={info['inodes']}, files={info['files']} (indirect={info['indirect_files']})"
        )
        return 0

    if args.output is None:
        print("[mkgfs] -o/--output or --verify is required", file=sys.stderr)
        return 1
    if args.size_mb <= 0:
        print("[mkgfs] --size-mb must be positive", file=sys.stderr)
        return 1
    total_blocks = (args.size_mb * 1024 * 1024) // GFS_BLOCK_SIZE

    seeds: list[tuple[str, bytes]] = []
    immutable_paths: set[str] = set()
    for is_ro, entries in ((False, args.seed), (True, args.seed_ro)):
        for spec in entries:
            if "=" not in spec:
                print(f"[mkgfs] invalid seed entry (expected path=host_path): {spec}", file=sys.stderr)
                return 1
            name, host_path = spec.split("=", 1)
            try:
                data = Path(host_path).read_bytes()
            except OSError as exc:
                print(f"[mkgfs] failed to read seed file {host_path}: {exc}", file=sys.stderr)
                return 1
            seeds.append((name, data))
            if is_ro:
                immutable_paths.add(name.lstrip("/"))

    try:
        img = build_gfs_image(
            total_blocks,
            seeds,
            immutable_paths=immutable_paths,
            immutable_dirs=set(args.ro_dir),
            mkdir_paths=args.mkdir,
        )
        info = verify_gfs_image(img, expected_seeds=len(seeds))
    except (ValueError, AssertionError) as exc:
        print(f"[mkgfs] error: {exc}", file=sys.stderr)
        return 1

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(img)
    print(
        f"[GFS{info['ver']}] wrote {args.output} ({args.size_mb} MiB, {info['total_blocks']} blocks, "
        f"free={info['free_blocks']}, seeds={len(seeds)}, "
        f"sb_crc={info['sb_crc']:#010x}, root_crc={info['root_crc']:#010x}, alloc_crc={info['alloc_crc']:#010x})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
