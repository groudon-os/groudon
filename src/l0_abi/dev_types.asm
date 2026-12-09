// src/l0_abi/dev_types.asm — L0 ABI: Devices, DmaBuf, BlockVolume, GFS, Display, Input & Net (0 bytes emitted)
DEV_KIND_BLK                 = 1
DEV_KIND_NET                 = 2
DEV_KIND_RNG                 = 3
DEV_KIND_DISPLAY             = 4
DEV_KIND_INPUT               = 5
DEV_OP_MODESET_TEST          = 0x01
DEV_OP_MODESET_COMMIT        = 0x02
DEV_OP_PRESENT_IMPORT_BACKING = 0x03
DEV_OP_INPUT_SNAPSHOT        = 0x04
DEV_OP_RNG_READ              = 0x05
DEV_OP_NET_MAC               = 0x06
DEV_OP_INPUT_READ            = 0x07
DEV_OP_GFS_FORMAT            = 0x10
DEV_OP_GFS_MOUNT             = 0x11
DEV_OP_GFS_REMOUNT           = 0x12
DEV_OP_GFS_UNMOUNT           = 0x13
DEV_OP_BLK_SCOPE             = 0x14
DEV_OP_FI_WEDGE              = 0x80         // arg: 0=off, 1=slow, 2=permanent (B5)
DEV_OP_FI_GFS_CUT            = 0x81         // arg: 0=off, 1=pre-flush1, 2=torn-sb, 3=pre-flush2 (B2)
DEV_OP_FI_INPUT_SAT          = 0x82         // arg: saturate input ring (B1)
DMA_DIR_TO_DEV               = 1 << 0
DMA_DIR_FROM_DEV             = 1 << 1
DMA_DIR_BIDIR                = 3
DMA_SYNC_FOR_DEV             = 1 << 0
DMA_SYNC_FOR_CPU             = 1 << 1
BLOCK_SECTOR_BYTES           = 512
BLOCK_F_FUA                  = 1 << 0
BLOCK_F_ATOMIC               = 1 << 1
BLOCK_CQ_MEDIA               = 1 << 0
GFS_SUPER_MAGIC              = 0x47524f5544465331 // "GROUDFS1"
GFS_ROOT_MAGIC               = 0x474653524f4f5431 // "GFSROOT1"
GFS_ALLOC_MAGIC              = 0x474653414c4f4331 // "GFSALOC1"
GFS_INDIR_MAGIC              = 0x474653494e445231 // "GFSINDR1"
GFS_VERSION_1                = 1
GFS_VERSION_2                = 2
GFS_BLOCK_SIZE               = 4096
GFS_MAX_INDIR_BLKS           = 504
GFS_FILE_VMO_MAX_PAGES       = 4096             // 16 MiB per file VMO snapshot (direct, indirect <=504p, or contiguous extent <=4096p)
GFS_F_RDONLY                 = 1 << 0
GFS_F_CLEAN                  = 1 << 1
GFS_INO_DIR                  = 1
GFS_INO_FILE                 = 2
GFS_INOF_INDIRECT            = 1 << 0           // ext_block points to 4 KiB GfsIndirectBlock
GFS_INOF_IMMUTABLE           = 1 << 1           // read-only / non-modifiable inode or dir
GFS_INOF_CONTIG              = 1 << 2           // contiguous data extent [ext_block .. ext_block + ext_blocks) (GFS v2, up to 16 MiB)
FS_TX_F_NO_TRUNC             = 1 << 0           // WRITE_EXTENT keeps max(old_size, off+len)
FS_TX_OP_CREATE_FILE         = 1
FS_TX_OP_CREATE_DIR          = 2
FS_TX_OP_WRITE_EXTENT        = 3
FS_TX_OP_UNLINK              = 4
FS_TX_OP_RENAME              = 5
FMT_ARGB8888_PREMUL          = 1
FMT_XRGB8888                 = 2
PRESENT_MAILBOX              = 1 << 0
PRESENT_REQUIRE_DIRECT       = 1 << 1
PF_STATUS_LATCHED            = 1
PF_STATUS_DROPPED            = 2
PF_STATUS_FAILED             = 3
PF_TIME_VALID                = 1 << 0
PF_SEQ_VALID                 = 1 << 1
PF_DIRECT_SCANOUT            = 1 << 2
REL_F_CACHE_SYNC             = 1 << 0
REL_F_ENDPOINT_LOST          = 1 << 1
IN_KEY                       = 1
IN_TEXT                      = 2
IN_POINTER_MOVE              = 3
IN_POINTER_BTN               = 4
IN_POINTER_WHEEL             = 5
IN_OVERFLOW_RESET            = 8
PTR_F_ABS                    = 1 << 0
DISP_MAX_PAGES               = 16360            // max pages in 256 KiB VirtIO-GPU attach buffer (32+16360*16=0x3FEA0 < 0x3FF00; covers up to 5K 5120x2880!)
DISP_GPU_ATT_RESP_OFF        = 0x3FF00
KEY_DOWN                     = 1 << 0
KEY_UP                       = 1 << 1
KEY_REPEAT                   = 1 << 2
MOD_SHIFT                    = 1 << 0
MOD_CAPS                     = 1 << 1
MOD_CTRL                     = 1 << 2
MOD_ALT                      = 1 << 3
MOD_SUPER                    = 1 << 4
HID_PAGE_KEYBOARD            = 0x07

// ---- Frozen Wire Structs ----
struct DevInfo, layout=c
    kind:        u32                        // +0x00 DEV_KIND_*
    flags:       u32                        // +0x04
    cap_bytes:   u64                        // +0x08 blk bytes / fb size / net mtu
    block_bytes: u32                        // +0x10 sector bytes / fb width
    aux0:        u32                        // +0x14 fb height / queue count
    aux1:        u32                        // +0x18 fb pitch / mac_lo32
    aux2:        u32                        // +0x1C fb bpp / mac_hi16
    lease_epoch: u64                        // +0x20 current lease epoch
    vendor_dev:  u32                        // +0x28 (dev_id << 16) | vendor_id
    bdf:         u32                        // +0x2C PCI BDF
    reserved:    u8[16]                     // +0x30
end
assert DevInfo.SIZE == 64

struct GfsSuperblock, layout=c
    magic:          u64                     // +0x00 GFS_SUPER_MAGIC
    version:        u32                     // +0x08 GFS_VERSION_1
    block_size:     u32                     // +0x0C 4096
    generation:     u64                     // +0x10 monotonic generation (slot = gen & 1)
    root_tree_lba:  u64                     // +0x18 4 KiB block idx of CoW root block
    alloc_tree_lba: u64                     // +0x20 4 KiB block idx of CoW alloc block
    total_blocks:   u64                     // +0x28 total 4 KiB blocks
    free_blocks:    u64                     // +0x30 free 4 KiB blocks
    volume_uuid:    u8[16]                  // +0x38
    flags:          u32                     // +0x48 GFS_F_*
    crc32c:         u32                     // +0x4C CRC32C over [0x00..0x80) with crc32c=0
    pad:            u8[48]                  // +0x50
end
assert GfsSuperblock.SIZE == 128

struct GfsIndirectBlock, layout=c
    magic:          u64                     // +0x00 GFS_INDIR_MAGIC ("GFSINDR1")
    generation:     u64                     // +0x08 tx generation when written
    block_count:    u32                     // +0x10 ceil(size_bytes / 4096), 1..504
    crc32c:         u32                     // +0x14 CRC32C over entire 4096B with crc32c=0
    ino:            u32                     // +0x18 owning inode number (anti-misdirection!)
    pad:            u8[36]                  // +0x1C reserved zero
    blocks:         u64[504]                // +0x40 data block LBAs (0 = sparse zero page)
end
assert GfsIndirectBlock.SIZE == 4096

struct FsTxOp, layout=c
    opcode:      u32                        // +0x00 FS_TX_OP_*
    flags:       u32                        // +0x04
    path_ptr:    u64                        // +0x08 user VA of relative path
    path_len:    u32                        // +0x10
    dst_len:     u32                        // +0x14 rename dst_path len
    dst_ptr:     u64                        // +0x18 rename dst_path VA
    data_ptr:    u64                        // +0x20 user VA of write bytes
    data_len:    u32                        // +0x28 byte count
    file_off:    u32                        // +0x2C byte offset in file
    aux0:        u64                        // +0x30
    aux1:        u64                        // +0x38
end
assert FsTxOp.SIZE == 64

struct FileStat, layout=c
    ino:         u64                        // +0x00
    size_bytes:  u64                        // +0x08
    kind:        u32                        // +0x10 GFS_INO_*
    version:     u32                        // +0x14
    generation:  u64                        // +0x18
end
assert FileStat.SIZE == 32

struct DirEntry, layout=c
    ino:            u32                     // +0x00 inode number
    kind:           u16                     // +0x04 GFS_INO_DIR or GFS_INO_FILE
    name_len:       u8                      // +0x06 byte length (1..27)
    pad:            u8                      // +0x07 reserved zero
    name:           u8[56]                  // +0x08 NUL-padded UTF-8 name (fits full 27B GFS name!)
end
assert DirEntry.SIZE == 64

struct Surface, layout=c
    backing_id:   u64                       // +0x00
    byte_offset:  u64                       // +0x08
    width:        u32                       // +0x10
    height:       u32                       // +0x14
    stride_bytes: u32                       // +0x18
    format:       u16                       // +0x1C FMT_*
    flags:        u16                       // +0x1E
end
assert Surface.SIZE == 32

struct PresentReq, layout=c
    backing_id:     u64                     // +0x00 (Surface inline)
    byte_offset:    u64                     // +0x08
    width:          u32                     // +0x10
    height:         u32                     // +0x14
    stride_bytes:   u32                     // +0x18
    format:         u16                     // +0x1C
    surf_flags:     u16                     // +0x1E
    present_id:     u64                     // +0x20
    damage_ptr:     u64                     // +0x28
    damage_count:   u32                     // +0x30
    flags:          u32                     // +0x34 PRESENT_*
    target_time_ns: u64                     // +0x38
end
assert PresentReq.SIZE == 64

struct RectU32, layout=c
    x:             u32                      // +0x00
    y:             u32                      // +0x04
    w:             u32                      // +0x08
    h:             u32                      // +0x0C
end
assert RectU32.SIZE == 16

struct PresentationFeedback, layout=c
    present_id:    u64                      // +0x00
    latch_time_ns: u64                      // +0x08
    refresh_seq:   u64                      // +0x10
    status:        u32                      // +0x18 PF_STATUS_*
    flags:         u32                      // +0x1C PF_*
end
assert PresentationFeedback.SIZE == 32

struct BufferRelease, layout=c
    present_id:    u64                      // +0x00
    backing_id:    u64                      // +0x08
    release_flags: u32                      // +0x10 REL_F_*
    pad:           u32                      // +0x14
end
assert BufferRelease.SIZE == 24

struct InputEvent, layout=c
    timestamp_ns: u64                       // +0x00
    seq:          u64                       // +0x08
    kind:         u16                       // +0x10 IN_*
    flags:        u16                       // +0x12
    mods:         u32                       // +0x14
    device_id:    u32                       // +0x18
    code:         u32                       // +0x1C
    a:            i32                       // +0x20
    b:            i32                       // +0x24
    c:            i32                       // +0x28
    d:            i32                       // +0x2C
end
assert InputEvent.SIZE == 48

struct InputOverflowSnapshot, layout=c
    epoch:            u64                   // +0x00
    dropped_count:    u32                   // +0x08
    btn_mask:         u32                   // +0x0C
    mods:             u32                   // +0x10
    key_bitmap_words: u32[7]                // +0x14
end
assert InputOverflowSnapshot.SIZE == 48
