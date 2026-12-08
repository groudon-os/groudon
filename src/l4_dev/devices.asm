// src/l4_dev/devices.asm — L4 DEV: PCIe, Modern VirtIO 1.x, DmaBuf/B5, BlockVolume, GFS, Display & Net
// Spec: docs/spec/05, 06, 07, 09

import "std/hash/crc32c.asm" as crc
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l1/mmio.asm" as mmio
import "l1/timer.asm" as timer
import "l1/uaccess.asm" as uacc
import "l1/lock.asm" as lck
import "l1/serial.asm" as serial
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l3/core.asm" as core

if_arch x86
    bits 64
    PCI_MMIO_BUMP_INIT = 0xc0000000
    A64_ECAM_BASE_PA   = 0
elseif_arch aarch64
    PCI_MMIO_BUMP_INIT = 0x10000000
    A64_ECAM_BASE_PA   = 0x4010000000
end

// ---- PCI & Modern VirtIO 1.x Constants ----
PCI_VENDOR_VIRTIO        = 0x1af4
PCI_DEV_NET_LEGACY       = 0x1000
PCI_DEV_BLK_LEGACY       = 0x1001
PCI_DEV_RNG_LEGACY       = 0x1005
PCI_DEV_NET_MODERN       = 0x1041
PCI_DEV_BLK_MODERN       = 0x1042
PCI_DEV_RNG_MODERN       = 0x1044
PCI_DEV_GPU_MODERN       = 0x1050
PCI_DEV_INPUT_MODERN     = 0x1052

VIRTIO_INPUT_CFG_EV_BITS  = 0x11
VIRTIO_INPUT_CFG_ABS_INFO = 0x12
EV_SYN                    = 0
EV_KEY                    = 1
EV_REL                    = 2
EV_ABS                    = 3
SYN_REPORT                = 0
SYN_DROPPED               = 3
REL_X                     = 0
REL_Y                     = 1
REL_WHEEL                 = 8
ABS_X                     = 0
ABS_Y                     = 1
BTN_LEFT                  = 0x110
BTN_RIGHT                 = 0x111
BTN_MIDDLE                = 0x112
IN_RING_CAP               = 256
IN_RING_MASK              = 255
IN_READ_MAX               = 16
MAX_VIN_DEVS              = 8

VIRTIO_CAP_COMMON_CFG    = 1
VIRTIO_CAP_NOTIFY_CFG    = 2
VIRTIO_CAP_ISR_CFG       = 3
VIRTIO_CAP_DEVICE_CFG    = 4

VIRTIO_ST_ACK            = 1
VIRTIO_ST_DRIVER         = 2
VIRTIO_ST_DRIVER_OK      = 4
VIRTIO_ST_FEATURES_OK    = 8

VIRTQ_SIZE               = 64               // 64 descs: desc@+0x000, avail@+0x400, used@+0x800 (fits in 1 4KiB page!)
VIRTQ_AVAIL_OFF          = 0x400
VIRTQ_AVAIL_IDX_OFF      = 0x402
VIRTQ_AVAIL_RING_OFF     = 0x404
VIRTQ_USED_OFF           = 0x800
VIRTQ_USED_IDX_OFF       = 0x802
VIRTQ_USED_RING_OFF      = 0x804
VIRTQ_DESC_F_NEXT        = 1
VIRTQ_DESC_F_WRITE       = 2

VIRTIO_BLK_T_IN          = 0
VIRTIO_BLK_T_OUT         = 1
VIRTIO_BLK_T_FLUSH       = 4
VIRTIO_BLK_T_DISCARD     = 11

MAX_DEV_SLOTS            = 32               // 1..31 (idx 0 unused)
MAX_DMABUFS              = 128
MAX_DEV_SESSIONS         = 128              // per-open handle session recording lease_epoch!

// ---- Internal Device Record (192 bytes) ----
struct DevRec, layout=c
    in_use:       u32                       // +0x00
    kind:         u32                       // +0x04 DEV_KIND_*
    vendor_dev:   u32                       // +0x08
    bdf:          u32                       // +0x0C (bus<<8)|(dev<<3)|fn
    offlined:     u32                       // +0x10 1 if permanently wedged / lost (B5)
    wedge_mode:   u32                       // +0x14 0=ok, 1=slow, 2=permanent
    lease_epoch:  u64                       // +0x18 current lease epoch
    cap_bytes:    u64                       // +0x20 capacity bytes / FB size / MTU
    block_bytes:  u32                       // +0x28 512 / FB width
    aux0:         u32                       // +0x2C FB height / features
    aux1:         u32                       // +0x30 FB pitch / MAC lo
    aux2:         u32                       // +0x34 FB bpp / MAC hi
    common_va:    u64                       // +0x38 VirtIO common cfg MMIO VA
    notify_va:    u64                       // +0x40 VirtIO notify cfg MMIO VA
    isr_va:       u64                       // +0x48 VirtIO ISR cfg MMIO VA
    devcfg_va:    u64                       // +0x50 VirtIO device cfg MMIO VA
    notify_mult:  u32                       // +0x58 notify_off_multiplier
    q0_notify:    u32                       // +0x5C queue 0 notify_off
    q0_pa:        u64                       // +0x60 queue 0 ring physical address
    q0_va:        u64                       // +0x68 queue 0 ring HHDM VA
    q0_last_used: u32                       // +0x70
    q0_avail_idx: u32                       // +0x74
    q1_notify:    u32                       // +0x78 queue 1 notify_off (net TX)
    q1_last_used: u32                       // +0x7C
    q1_pa:        u64                       // +0x80 queue 1 ring PA
    q1_va:        u64                       // +0x88 queue 1 ring HHDM VA
    q1_avail_idx: u32                       // +0x90
    raw_open_cnt: u32                       // +0x94 raw BlockVolume open count (exclusion vs GFS!)
    scratch_pa:   u64                       // +0x98 4 KiB scratch page PA (blk req hdr/status or rng buf)
    scratch_va:   u64                       // +0xA0 4 KiB scratch page HHDM VA
    gfs_mounted:  u32                       // +0xA8 1 if mounted by GFS
    fi_gfs_cut:   u32                       // +0xAC B2 fault-injection mode
    fb_pa:        u64                       // +0xB0 GOP framebuffer PA
    fb_va:        u64                       // +0xB8 GOP framebuffer WC VA
end
assert DevRec.SIZE == 192

// ---- Per-Open Device Session (32 bytes, OBJ_DEVICE handle points here!) ----
struct DevSession, layout=c
    in_use:       u32                       // +0x00
    dev_idx:      u32                       // +0x04 index into devs_pool (1..7)
    owner_proc:   u32                       // +0x08
    has_lease:    u32                       // +0x0C 1 if lease-bound
    lease_epoch:  u64                       // +0x10 captured lease epoch
    flags:        u64                       // +0x18
end
assert DevSession.SIZE == 32

// ---- Kernel DmaBuf Record (64 bytes, OBJ_DMABUF handle points here!) ----
struct DmaBufRec, layout=c
    in_use:       u32                       // +0x00
    owner_proc:   u32                       // +0x04
    vmo_idx:      u32                       // +0x08
    dev_idx:      u32                       // +0x0C bound DevRec index
    dir:          u32                       // +0x10 DMA_DIR_*
    pinned:       u32                       // +0x14 1 while frames pinned in PMM
    quarantined:  u32                       // +0x18 1 if B5 quarantined
    num_pages:    u32                       // +0x1C
    start_page:   u64                       // +0x20
    len_bytes:    u64                       // +0x28
    pages_pa_va:  u64                       // +0x30 HHDM VA of VmObj's u64[] PA array
    first_pa:     u64                       // +0x38 cached first backing PA (for inspection)
end
assert DmaBufRec.SIZE == 64

// ---- GFS On-Disk Inode (64 bytes; 63 entries fit in 4096 B GfsRootBlock after 64 B hdr) ----
GFS_MAX_INODES           = 63
MAX_GFS_TX               = 8
MAX_GFS_HANDLES          = 256
GFS_MAX_PATH             = 512

struct GfsInode, layout=c
    ino:          u32                       // +0x00 (0 = unused, 1 = root DIR)
    parent_ino:   u32                       // +0x04
    kind:         u16                       // +0x08 GFS_INO_DIR / GFS_INO_FILE
    flags:        u16                       // +0x0A
    version:      u32                       // +0x0C
    size_bytes:   u64                       // +0x10
    ext_block:    u64                       // +0x18 start 4 KiB block idx (0 if empty)
    ext_blocks:   u32                       // +0x20 block count (1 in v1 <= 4 KiB extent)
    name_len:     u8                        // +0x24 (1..27)
    name:         u8[27]                    // +0x25
end
assert GfsInode.SIZE == 64

struct GfsTxRec, layout=c
    in_use:       u32                       // +0x00
    owner_proc:   u32                       // +0x04
    tx_id:        u64                       // +0x08
    base_gen:     u64                       // +0x10
    root_va:      u64                       // +0x18 4 KiB working GfsRootBlock
    alloc_va:     u64                       // +0x20 4 KiB working GfsAllocBlock
    frozen:       u32                       // +0x28
    pad:          u32                       // +0x2C
end
assert GfsTxRec.SIZE == 48

struct GfsHandleRec, layout=c
    in_use:       u32                       // +0x00
    ino:          u32                       // +0x04 pinned inode ID
    kind:         u32                       // +0x08 GFS_INO_DIR / GFS_INO_FILE
    rights:       u32                       // +0x0C attenuated rights
end
assert GfsHandleRec.SIZE == 16

MAX_DISP_BACKINGS        = 64
struct DispBacking, layout=c
    in_use:       u32                       // +0x00
    vmo_idx:      u32                       // +0x04
    backing_id:   u64                       // +0x08
    pages_pa_va:  u64                       // +0x10
    size_bytes:   u64                       // +0x18
end
assert DispBacking.SIZE == 32

MAX_NET_RX_SLOTS         = 32               // max 2-desc RX slots in 64-entry VirtIO RX ring
struct NetRxSlot, layout=c
    in_use:       u32                       // +0x00
    owner_proc:   u32                       // +0x04
    port_idx:     u32                       // +0x08
    head_desc:    u32                       // +0x0C (slot * 2)
    user_key:     u64                       // +0x10
    req_id:       u64                       // +0x18
end
assert NetRxSlot.SIZE == 32

region rodata
    str_dev_blk:  byte "[DEV] Modern VirtIO-Blk online (cap_sectors=", 0
    str_dev_rng:  byte "[DEV] Modern VirtIO-Rng online\n", 0
    str_dev_net:  byte "[DEV] Modern VirtIO-Net online\n", 0
    str_dev_gpu:  byte "[DEV] Modern VirtIO-GPU online\n", 0
    str_dev_gop:  byte "[DEV] UEFI GOP Display online\n", 0
    str_dev_vin:  byte "[DEV] Modern VirtIO-Input keyboard online\n", 0
    str_dev_vptr: byte "[DEV] Modern VirtIO-Input pointer online\n", 0
    str_dev_ps2:  byte "[DEV] PS/2 i8042 keyboard online\n", 0
    str_rparen:   byte ")\n", 0

    // Linux evdev keycode (0..127) -> USB HID Keyboard/Keypad Usage Page 0x07 (0 = unmapped)
    evdev_to_hid_tbl:
        byte 0x00, 0x29, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23
        byte 0x24, 0x25, 0x26, 0x27, 0x2d, 0x2e, 0x2a, 0x2b
        byte 0x14, 0x1a, 0x08, 0x15, 0x17, 0x1c, 0x18, 0x0c
        byte 0x12, 0x13, 0x2f, 0x30, 0x28, 0xe0, 0x04, 0x16
        byte 0x07, 0x09, 0x0a, 0x0b, 0x0d, 0x0e, 0x0f, 0x33
        byte 0x34, 0x35, 0xe1, 0x31, 0x1d, 0x1b, 0x06, 0x19
        byte 0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0xe5, 0x55
        byte 0xe2, 0x2c, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e
        byte 0x3f, 0x40, 0x41, 0x42, 0x43, 0x53, 0x47, 0x5f
        byte 0x60, 0x61, 0x56, 0x5c, 0x5d, 0x5e, 0x57, 0x59
        byte 0x5a, 0x5b, 0x62, 0x63, 0x00, 0x00, 0x64, 0x44
        byte 0x45, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        byte 0x58, 0xe4, 0x54, 0x46, 0xe6, 0x00, 0x4a, 0x52
        byte 0x4b, 0x50, 0x4f, 0x4d, 0x51, 0x4e, 0x49, 0x4c
        byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        byte 0x00, 0x00, 0x00, 0x00, 0x00, 0xe3, 0xe7, 0x00
end

region bss, nobits, align=64
    dev_lock:          reserve u8[lt.SpinLock.SIZE]
    pci_ecam_va:       reserve u64
    pci_mmio_bump:     reserve u64
    dev_count:         reserve u32
    dev_blk_idx:       reserve u32
    dev_rng_idx:       reserve u32
    dev_net_idx:       reserve u32
    dev_disp_idx:      reserve u32
    dev_in_idx:        reserve u32
    dev_vin_idx:       reserve u32          // first VirtIO-Input DevRec idx (compat)
    dev_vin_cnt:       reserve u32          // count of active VirtIO-Input devices (0..MAX_VIN_DEVS)
    dev_vin_devs:      reserve u32[MAX_VIN_DEVS] // DevRec indices for keyboard + tablet/mouse in any PCI order
    vin_abs_min_x:     reserve u32[MAX_VIN_DEVS]
    vin_abs_max_x:     reserve u32[MAX_VIN_DEVS]
    vin_abs_min_y:     reserve u32[MAX_VIN_DEVS]
    vin_abs_max_y:     reserve u32[MAX_VIN_DEVS]
    in_lease_sidx:     reserve u32          // session idx holding active DEV_KIND_INPUT lease (0 if none)
    ptr_dx:            reserve u32          // signed i32 accumulated relative X in current SYN_REPORT frame
    ptr_dy:            reserve u32          // signed i32 accumulated relative Y in current SYN_REPORT frame
    ptr_abs_x:         reserve u32          // latest scaled 0..32767 absolute X
    ptr_abs_y:         reserve u32          // latest scaled 0..32767 absolute Y
    ptr_has_abs:       reserve u32
    ptr_has_rel:       reserve u32
    ptr_wheel:         reserve u32          // signed i32 wheel delta in current SYN_REPORT frame
    ptr_btn_cnt:       reserve u32          // queued button edges (0..4) before SYN_REPORT
    ptr_btn_code:      reserve u8[4]
    ptr_btn_down:      reserve u8[4]
    ps2_present:       reserve u32          // 1 if x86 i8042 PS/2 keyboard initialized
    ps2_e0:            reserve u32          // 1 if previous PS/2 byte was 0xE0
    ps2_e1_rem:        reserve u32          // remaining bytes to swallow in 0xE1 Pause sequence
    dev_last_quar_pa:  reserve u64          // records last quarantined PA for B5 verification
    devs_pool:         reserve u8[MAX_DEV_SLOTS * DevRec.SIZE]
    sessions_pool:     reserve u8[MAX_DEV_SESSIONS * DevSession.SIZE]
    dmabufs_pool:      reserve u8[MAX_DMABUFS * DmaBufRec.SIZE]
    // Per-probe BAR VA cache (6 BARs)
    probe_bar_va:      reserve u64[6]
    // GFS Volume State & PMM-backed 4 KiB scratch pages (zero 4 KiB stack buffers!)
    gfs_vol_dr:        reserve u64
    gfs_gen:           reserve u64
    gfs_cur_root_blk:  reserve u64
    gfs_cur_alloc_blk: reserve u64
    gfs_total_blks:    reserve u64
    gfs_free_blks:     reserve u64
    gfs_next_tx_id:    reserve u64
    gfs_io_pa:         reserve u64
    gfs_io_va:         reserve u64
    gfs_root_va:       reserve u64
    gfs_alloc_va:      reserve u64
    gfs_pinned_bm_va:  reserve u64
    gfs_data_pa:       reserve u64
    gfs_data_va:       reserve u64
    gfs_ind_pa:        reserve u64          // 4 KiB GfsIndirectBlock scratch page
    gfs_ind_va:        reserve u64
    gfs_tx_pool:       reserve u8[MAX_GFS_TX * GfsTxRec.SIZE]
    gfs_handles:       reserve u8[MAX_GFS_HANDLES * GfsHandleRec.SIZE]
    gfs_path1:         reserve u8[GFS_MAX_PATH]
    gfs_path2:         reserve u8[GFS_MAX_PATH]
    // Display backing & Input overflow state
    disp_next_bid:     reserve u64
    disp_gpu_att_pa:   reserve u64
    disp_gpu_att_va:   reserve u64
    disp_gpu_att_bid:  reserve u64
    disp_gpu_inited:   reserve u32
    in_paused:         reserve u32
    in_epoch:          reserve u64
    in_dropped:        reserve u32
    in_btn_mask:       reserve u32
    in_mods:           reserve u32
    in_ovf_pending:    reserve u32
    in_mod_bits:       reserve u32          // private L/R modifier bits 0..7 + CapsLock bit 8
    in_seq:            reserve u64
    in_ring_head:      reserve u32
    in_ring_tail:      reserve u32
    in_key_bitmap:     reserve u32[7]
    in_src_bm0:        reserve u32[7]       // per-source held HID bitmap: VirtIO-Input
    in_src_bm1:        reserve u32[7]       // per-source held HID bitmap: PS/2 i8042
    in_ring:           reserve u8[IN_RING_CAP * devt.InputEvent.SIZE]
    disp_backings:     reserve u8[MAX_DISP_BACKINGS * DispBacking.SIZE]
    disp_backing_own:  reserve u32[MAX_DISP_BACKINGS]
    net_rx_slots:      reserve u8[MAX_NET_RX_SLOTS * NetRxSlot.SIZE]
    net_rx_dma:        reserve u32[MAX_NET_RX_SLOTS]
end

region text
    // ---- PCI Config Space Access (arg0 = bdf = (bus<<8)|(dev<<3)|fn; x86_64 0xCF8/0xCFC, aarch64 ECAM) ----
    // pci_cfg_read32(arg0=bdf, arg1=reg) -> ret0=u32
    align 4
    contract pci_cfg_read32
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    pci_cfg_read32:
if_arch x86
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                t0 = a0
                t0 <<= 8
                a1 &= 0xfc
                t0 |= a1
                movi @a1, 0x80000000
                t0 |= a1
                a0 = 0xcf8
                a1 := t0
                invoke mmio.pio_write32
                a0 = 0xcfc
                invoke mmio.pio_read32
            end
            ret
        end
elseif_arch aarch64
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, pci_ecam_va
                t0 = mem64[t0]
                if t0 == 0 then
                    movi @r0, 0xffffffff
                else
                    a0 <<= 12
                    a1 &= 0xffc
                    t0 += a0
                    t0 += a1
                    a0 := t0
                    invoke mmio.mmio_read32
                end
            end
            ret
        end
end

    // pci_cfg_write32(arg0=bdf, arg1=reg, arg2=val)
    align 4
    contract pci_cfg_write32
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    pci_cfg_write32:
if_arch x86
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t1 := a2
                t0 = a0
                t0 <<= 8
                a1 &= 0xfc
                t0 |= a1
                movi @a1, 0x80000000
                t0 |= a1
                a0 = 0xcf8
                a1 := t0
                invoke mmio.pio_write32
                a0 = 0xcfc
                a1 := t1
                invoke mmio.pio_write32
            end
            ret
        end
elseif_arch aarch64
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, pci_ecam_va
                t0 = mem64[t0]
                if t0 ~= 0 then
                    a0 <<= 12
                    a1 &= 0xffc
                    t0 += a0
                    t0 += a1
                    a0 := t0
                    a1 := a2
                    invoke mmio.mmio_write32
                end
            end
            ret
        end
end

    // pci_map_bar(arg0=dev, arg1=bar_idx, cpu) -> (ret0=va, ret1=err)
    // Assigns naturally-aligned MMIO address if BAR is 0 (direct boot), enables MEM|BUS_MASTER, maps UC!
    align 4
    contract pci_map_bar
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    pci_map_bar:
        do
            let in_d @ abi.arg0, in_b @ abi.arg1
            let dev @ abi.s0, bidx @ abi.s1, breg @ abi.s2, pa @ abi.s3, bsz @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_b >=u 6 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(orig_cmd: u64), align 16
                dev = in_d
                bidx = in_b
                addr @t0, probe_bar_va
                t1 = mem64[t0 + bidx * 8]
                if t1 ~= 0 then
                    r0 := t1
                    r1 = err.OK
                    goto .done
                end

                breg = bidx
                breg <<= 2
                breg += 0x10

                a0 := dev
                a1 := breg
                invoke pci_cfg_read32
                t0 := r0                                // low 32 of BAR
                t1 = t0
                t1 &= 1
                if t1 ~= 0 then                         // I/O BAR unsupported for modern MMIO caps
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end
                pa = t0
                movi @t1, 0xfffffff0
                pa &= t1
                t1 = t0
                t1 &= 6                                 // bits 2:1 == 4 -> 64-bit BAR
                if t1 == 4 then
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    invoke pci_cfg_read32
                    t0 = r0
                    t0 <<= 32
                    pa |= t0
                end

                // Disable MEM & I/O decode (Command bits 1:0) safely before sizing BAR
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_read32
                mem64[stack + frame.orig_cmd] = r0
                a2 := r0
                movi @t0, 0xfffffffc
                a2 &= t0
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_write32

                // Probe BAR size
                a0 := dev
                a1 := breg
                movi @a2, 0xffffffff
                invoke pci_cfg_write32
                a0 := dev
                a1 := breg
                invoke pci_cfg_read32
                bsz = r0
                movi @t1, 0xfffffff0
                bsz &= t1
                if bsz == 0 then
                    bsz = 0x4000
                else
                    // size = (~mask_32) + 1
                    movi @t0, 0xffffffff
                    t0 -= bsz
                    t0 += 1
                    bsz := t0
                    movi @t0, typ.PAGE_SIZE
                    if bsz <u t0 then
                        bsz := t0
                    end
                    movi @t0, 0x04000000
                    if bsz >u t0 then
                        bsz = t0                        // cap single BAR MMIO window at 64 MiB
                    end
                end

                if pa == 0 then
                    // Direct boot: assign naturally-aligned MMIO PA from bump cursor!
                    addr @t0, pci_mmio_bump
                    pa = mem64[t0]
                    t1 = bsz
                    t1 -= 1
                    pa += t1
                    // align down: pa = pa - (pa & (bsz-1))
                    t1 &= pa
                    pa -= t1
                    t1 = pa
                    t1 += bsz
                    mem64[t0] = t1
                end

                // Write BAR low (and high 32 if 64-bit)
                a0 := dev
                a1 := breg
                a2 = pa
                movi @t0, 0xffffffff
                a2 &= t0
                invoke pci_cfg_write32

                a0 := dev
                a1 := breg
                invoke pci_cfg_read32
                t0 = r0
                t0 &= 6
                if t0 == 4 then
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    a2 = pa
                    a2 >>= 32
                    invoke pci_cfg_write32
                end

                // Restore Command register with MEM_SPACE (1<<1) | BUS_MASTER (1<<2) | INTX_DISABLE (1<<10)
                a2 = mem64[stack + frame.orig_cmd]
                a2 |= 0x06
                a2 |= (1 << 10)
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_write32

                a0 := pa
                a1 := bsz
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 == err.OK then
                    addr @t0, probe_bar_va
                    mem64[t0 + bidx * 8] = r0
                end
            .done:
            end
            ret
        end

    // virtio_setup_vq(arg0=dev_rec, arg1=q_idx, cpu) -> ret0=err
    // Allocates 1 zeroed 4 KiB PMM page for VIRTQ_SIZE=64 (desc@+0, avail@+0x400, used@+0x800) & enables queue!
    align 4
    contract virtio_setup_vq
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    virtio_setup_vq:
        do
            let in_dr @ abi.arg0, in_q @ abi.arg1
            let dr @ abi.s0, qi @ abi.s1, cva @ abi.s2, qpa @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dr = in_dr
                qi = in_q
                cva = mem64[dr + DevRec.common_va]

                // Select queue_select (+0x16)
                a0 = cva
                a0 += 0x16
                a1 := qi
                invoke mmio.mmio_write16

                // Read max queue_size (+0x18); fail if 0, clamp to VIRTQ_SIZE (64) so e.g. VirtIO-RNG (max=8) works!
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_read16
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                if r0 >u VIRTQ_SIZE then
                    r0 = VIRTQ_SIZE
                end

                // Program queue_size = min(max_size, VIRTQ_SIZE)
                a1 := r0
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_write16

                // Allocate 1 zeroed PMM page for desc+avail+used
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                qpa := r0

                // Write queue_desc (+0x20/+0x24), queue_driver (+0x28/+0x2C), queue_device (+0x30/+0x34)
                a0 = cva
                a0 += 0x20
                a1 = qpa
                movi @t0, 0xffffffff
                a1 &= t0
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x24
                a1 = qpa
                a1 >>= 32
                invoke mmio.mmio_write32

                t1 = qpa
                t1 += VIRTQ_AVAIL_OFF
                a0 = cva
                a0 += 0x28
                a1 = t1
                movi @t0, 0xffffffff
                a1 &= t0
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x2c
                a1 = t1
                a1 >>= 32
                invoke mmio.mmio_write32

                t1 = qpa
                t1 += VIRTQ_USED_OFF
                a0 = cva
                a0 += 0x30
                a1 = t1
                movi @t0, 0xffffffff
                a1 &= t0
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x34
                a1 = t1
                a1 >>= 32
                invoke mmio.mmio_write32

                // Read queue_notify_off (+0x1E)
                a0 = cva
                a0 += 0x1e
                invoke mmio.mmio_read16
                t1 := r0

                // Enable queue_enable (+0x1C) = 1
                a0 = cva
                a0 += 0x1c
                a1 = 1
                invoke mmio.mmio_write16

                movi @t0, typ.GROUDON_HHDM_BASE
                t0 += qpa
                if qi == 0 then
                    mem64[dr + DevRec.q0_pa] = qpa
                    mem64[dr + DevRec.q0_va] = t0
                    mem32[dr + DevRec.q0_notify] = t1:32
                    t1 = 0
                    mem32[dr + DevRec.q0_last_used] = t1:32
                    mem32[dr + DevRec.q0_avail_idx] = t1:32
                else
                    mem64[dr + DevRec.q1_pa] = qpa
                    mem64[dr + DevRec.q1_va] = t0
                    mem32[dr + DevRec.q1_notify] = t1:32
                    t1 = 0
                    mem32[dr + DevRec.q1_last_used] = t1:32
                    mem32[dr + DevRec.q1_avail_idx] = t1:32
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // virtio_probe_pci(arg0=pci_dev, arg1=kind, arg2=vdev, cpu) -> ret0=dev_idx or 0
    align 4
    contract virtio_probe_pci
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    virtio_probe_pci:
        do
            let in_d @ abi.arg0, in_k @ abi.arg1, in_vd @ abi.arg2
            let pdev @ abi.s0, dkind @ abi.s1, dr @ abi.s2, cap_off @ abi.s3, didx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(vd_s: u64, ctype: u64, bar_s: u64, boff: u64, cap_n: u64), align 16
                pdev = in_d
                dkind = in_k
                mem64[stack + frame.vd_s] = in_vd

                // Allocate DevRec slot (1..MAX_DEV_SLOTS-1)
                addr @t0, dev_count
                didx:32 = mem32[t0]
                didx += 1
                if didx >=u MAX_DEV_SLOTS then
                    r0 = 0
                    goto .done
                end
                dr = didx
                movi @t1, DevRec.SIZE
                dr *= t1
                addr @t1, devs_pool
                dr += t1

                // Clear probe_bar_va[0..5]
                addr @t0, probe_bar_va
                t1 = 0
                a0 = 0
                while a0 <u 6 do
                    mem64[t0 + a0 * 8] = t1
                    a0 += 1
                end

                // Walk PCI capability list (cfg[0x34] & 0xFC) for cap_id == 0x09 (VIRTIO_PCI_CAP)
                a0 := pdev
                a1 = 0x34
                invoke pci_cfg_read32
                cap_off = r0
                cap_off &= 0xfc
                t0 = 0                                  // loop bound <= 48 caps
                mem64[stack + frame.cap_n] = t0
                while cap_off ~= 0 do
                    t0 = mem64[stack + frame.cap_n]
                    if t0 >=u 48 then
                        break
                    end
                    t0 += 1
                    mem64[stack + frame.cap_n] = t0
                    a0 := pdev
                    a1 := cap_off
                    invoke pci_cfg_read32
                    t0 = r0
                    t0 &= 0xff                          // cap_id
                    if t0 == 0x09 then
                        // VirtIO PCI cap! byte+3 = cfg_type, byte+4 = bar, dword+8 = offset
                        t1 = r0
                        t1 >>= 24
                        t1 &= 0xff
                        mem64[stack + frame.ctype] = t1
                        a0 := pdev
                        a1 = cap_off
                        a1 += 4
                        invoke pci_cfg_read32
                        r0 &= 0xff
                        mem64[stack + frame.bar_s] = r0

                        a0 := pdev
                        a1 = cap_off
                        a1 += 8
                        invoke pci_cfg_read32
                        mem64[stack + frame.boff] = r0

                        a0 := pdev
                        a1 = mem64[stack + frame.bar_s]
                        invoke pci_map_bar
                        if r1 == err.OK then
                            t0 = r0
                            t1 = mem64[stack + frame.boff]
                            t0 += t1
                            a1 = mem64[stack + frame.ctype]
                            if a1 == VIRTIO_CAP_COMMON_CFG then
                                mem64[dr + DevRec.common_va] = t0
                            elseif a1 == VIRTIO_CAP_NOTIFY_CFG then
                                mem64[dr + DevRec.notify_va] = t0
                                a0 := pdev
                                a1 = cap_off
                                a1 += 16
                                invoke pci_cfg_read32
                                mem32[dr + DevRec.notify_mult] = r0:32
                            elseif a1 == VIRTIO_CAP_ISR_CFG then
                                mem64[dr + DevRec.isr_va] = t0
                            elseif a1 == VIRTIO_CAP_DEVICE_CFG then
                                mem64[dr + DevRec.devcfg_va] = t0
                            end
                        end
                    end
                    // Re-read next_cap cleanly
                    a0 := pdev
                    a1 := cap_off
                    invoke pci_cfg_read32
                    cap_off = r0
                    cap_off >>= 8
                    cap_off &= 0xfc
                end

                // Require COMMON_CFG & NOTIFY_CFG (modern VirtIO 1.x!)
                t0 = mem64[dr + DevRec.common_va]
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end
                t1 = mem64[dr + DevRec.notify_va]
                if t1 == 0 then
                    r0 = 0
                    goto .done
                end

                // For VirtIO-Input (0x1052), classify by EV_BITS: 1=keyboard (KEY_A), 2=tablet (ABS_X), 3=mouse (REL_X)!
                if dkind == devt.DEV_KIND_INPUT then
                    t1 = mem64[dr + DevRec.devcfg_va]
                    if t1 == 0 then
                        r0 = 0
                        goto .done
                    end
                    a2 = 0                              // detected subtype: 1=kbd, 2=tablet, 3=mouse
                    // Check EV_KEY bit 30 (KEY_A)
                    a0 := t1
                    a1 = VIRTIO_INPUT_CFG_EV_BITS
                    invoke mmio.mmio_write8
                    a0 = mem64[dr + DevRec.devcfg_va]
                    a0 += 1
                    a1 = EV_KEY
                    invoke mmio.mmio_write8
                    a0 = mem64[dr + DevRec.devcfg_va]
                    a0 += 2
                    invoke mmio.mmio_read8
                    if r0 >=u 4 then
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a0 += 11                        // bitmap byte 3 -> keys 24..31, bit 6 = KEY_A(30)
                        invoke mmio.mmio_read8
                        r0 &= (1 << 6)
                        if r0 ~= 0 then
                            a2 = 1
                        end
                    end
                    // Else check EV_ABS bit 0 (ABS_X) -> tablet
                    if a2 == 0 then
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a1 = VIRTIO_INPUT_CFG_EV_BITS
                        invoke mmio.mmio_write8
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a0 += 1
                        a1 = EV_ABS
                        invoke mmio.mmio_write8
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a0 += 2
                        invoke mmio.mmio_read8
                        if r0 >=u 1 then
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a0 += 8                     // bitmap byte 0, bit 0 = ABS_X
                            invoke mmio.mmio_read8
                            r0 &= 1
                            if r0 ~= 0 then
                                a2 = 2
                            end
                        end
                    end
                    // Else check EV_REL bit 0 (REL_X) -> relative mouse
                    if a2 == 0 then
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a1 = VIRTIO_INPUT_CFG_EV_BITS
                        invoke mmio.mmio_write8
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a0 += 1
                        a1 = EV_REL
                        invoke mmio.mmio_write8
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a0 += 2
                        invoke mmio.mmio_read8
                        if r0 >=u 1 then
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a0 += 8                     // bitmap byte 0, bit 0 = REL_X
                            invoke mmio.mmio_read8
                            r0 &= 1
                            if r0 ~= 0 then
                                a2 = 3
                            end
                        end
                    end
                    if a2 == 0 then
                        r0 = 0
                        goto .done
                    end
                    mem32[dr + DevRec.aux2] = a2:32     // store subtype (1=kbd, 2=tablet, 3=mouse)
                end

                // Modern VirtIO 1.x Init Sequence:
                // 1. Reset status = 0 and observe 0
                a0 = t0
                a0 += 0x14                              // device_status
                a1 = 0
                invoke mmio.mmio_write8
                a2 = 0
                while a2 <u 1000 do
                    a0 = mem64[dr + DevRec.common_va]
                    a0 += 0x14
                    invoke mmio.mmio_read8
                    if r0 == 0 then
                        break
                    end
                    a2 += 1
                end

                // 2. ACKNOWLEDGE | DRIVER
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER
                invoke mmio.mmio_write8

                // 3. Negotiate VIRTIO_F_VERSION_1 (feature word 1, bit 0) + low word 0 features
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x00                              // device_feature_select = 1
                a1 = 1
                invoke mmio.mmio_write32
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x04                              // device_feature
                invoke mmio.mmio_read32
                t0 = r0
                t0 &= 1
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end
                // Write driver_feature_select = 1, driver_feature = 1 (VERSION_1)
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x08
                a1 = 1
                invoke mmio.mmio_write32
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x0c
                a1 = 1
                invoke mmio.mmio_write32

                // Low feature word 0: negotiate FLUSH(bit 9) for BLK, MAC(bit 5) for NET, 0 otherwise
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x00
                a1 = 0
                invoke mmio.mmio_write32
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x04
                invoke mmio.mmio_read32
                t0 = 0
                if dkind == devt.DEV_KIND_BLK then
                    t0 = r0
                    t0 &= (1 << 9)                      // VIRTIO_BLK_F_FLUSH
                elseif dkind == devt.DEV_KIND_NET then
                    t0 = r0
                    t0 &= (1 << 5)                      // VIRTIO_NET_F_MAC
                end
                mem32[dr + DevRec.aux0] = t0:32
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x08
                a1 = 0
                invoke mmio.mmio_write32
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x0c
                a1 := t0
                invoke mmio.mmio_write32

                // 4. Set FEATURES_OK and verify bit 3 stays set
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK
                invoke mmio.mmio_write8
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x14
                invoke mmio.mmio_read8
                r0 &= VIRTIO_ST_FEATURES_OK
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

                // 5. Setup Q0 (and Q1 for NET)
                a0 := dr
                a1 = 0
                invoke virtio_setup_vq
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if dkind == devt.DEV_KIND_NET then
                    a0 := dr
                    a1 = 1
                    invoke virtio_setup_vq
                    if r0 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                end

                // 6. Allocate 1 zeroed scratch page for sync request headers/status
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[dr + DevRec.scratch_pa] = r0
                movi @t0, typ.GROUDON_HHDM_BASE
                t0 += r0
                mem64[dr + DevRec.scratch_va] = t0

                // For VirtIO-Input: pre-post all 64 writable 8-byte event descriptors in Q0 BEFORE DRIVER_OK!
                if dkind == devt.DEV_KIND_INPUT then
                    a2 = mem64[dr + DevRec.q0_va]
                    a0 = 0
                    while a0 <u VIRTQ_SIZE do
                        t0 = a0
                        t0 <<= 4                        // desc[i] offset = i * 16
                        t0 += a2
                        t1 = a0
                        t1 <<= 3                        // scratch_pa + i * 8
                        a1 = mem64[dr + DevRec.scratch_pa]
                        a1 += t1
                        mem64[t0 + 0] = a1
                        a1 = 8
                        mem32[t0 + 8] = a1:32
                        a1 = VIRTQ_DESC_F_WRITE
                        mem16[t0 + 12] = a1
                        a1 = 0
                        mem16[t0 + 14] = a1
                        t0 = a0
                        t0 <<= 1
                        t0 += VIRTQ_AVAIL_RING_OFF
                        mem16[a2 + t0] = a0
                        a0 += 1
                    end
                    if_arch aarch64
                        dsb oshst
                    elseif_arch x86
                        sfence
                    end
                    t0 = VIRTQ_SIZE
                    mem16[a2 + VIRTQ_AVAIL_IDX_OFF] = t0
                    mem32[dr + DevRec.q0_avail_idx] = t0:32
                    t0 = 0
                    mem32[dr + DevRec.q0_last_used] = t0:32
                end

                // 7. Set DRIVER_OK
                a0 = mem64[dr + DevRec.common_va]
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK | VIRTIO_ST_DRIVER_OK
                invoke mmio.mmio_write8

                // Populate DevRec metadata & read device-specific config
                t0 = 1
                mem32[dr + DevRec.in_use] = t0:32
                mem32[dr + DevRec.kind] = dkind:32
                t0 = mem64[stack + frame.vd_s]
                mem32[dr + DevRec.vendor_dev] = t0:32
                mem32[dr + DevRec.bdf] = pdev:32
                t0 = 1
                mem64[dr + DevRec.lease_epoch] = t0

                if dkind == devt.DEV_KIND_BLK then
                    a0 = mem64[dr + DevRec.devcfg_va]
                    invoke mmio.mmio_read64             // capacity in 512B sectors
                    mem64[stack + frame.boff] = r0
                    t1 = r0
                    t1 <<= 9                            // bytes
                    mem64[dr + DevRec.cap_bytes] = t1
                    t1 = devt.BLOCK_SECTOR_BYTES
                    mem32[dr + DevRec.block_bytes] = t1:32
                    addr @t1, dev_blk_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        addr @a0, dev_blk_idx
                        mem32[a0] = didx:32
                    end
                    addr @a0, str_dev_blk
                    invoke serial.write_cstr
                    a0 = mem64[stack + frame.boff]
                    invoke serial.write_i64_dec
                    addr @a0, str_rparen
                    invoke serial.write_cstr
                elseif dkind == devt.DEV_KIND_RNG then
                    addr @a0, dev_rng_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_rng
                    invoke serial.write_cstr
                elseif dkind == devt.DEV_KIND_NET then
                    // Read 6-byte MAC from device_cfg[0..5]
                    a0 = mem64[dr + DevRec.devcfg_va]
                    invoke mmio.mmio_read32
                    mem32[dr + DevRec.aux1] = r0:32
                    a0 = mem64[dr + DevRec.devcfg_va]
                    a0 += 4
                    invoke mmio.mmio_read16
                    mem32[dr + DevRec.aux2] = r0:32
                    t0 = 1500
                    mem64[dr + DevRec.cap_bytes] = t0
                    addr @a0, dev_net_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_net
                    invoke serial.write_cstr
                elseif dkind == devt.DEV_KIND_DISPLAY then
                    // Query VirtIO-GPU native scanout mode via GET_DISPLAY_INFO (0x0100), fallback 640x480
                    a1 = mem64[dr + DevRec.scratch_va]
                    a2 = 0
                    t0 = 0
                    while a2 <u 32 do
                        mem64[a1 + a2] = t0
                        a2 += 8
                    end
                    t0 = 0x0100
                    mem32[a1 + 0] = t0:32
                    a0 := dr
                    a1 = 24
                    a2 = 408
                    invoke virtio_gpu_cmd_locked
                    t0 = 640
                    t1 = 480
                    if r0 == err.OK then
                        a1 = mem64[dr + DevRec.scratch_va]
                        a1 += 0x200
                        a0:32 = mem32[a1 + 0]
                        movi @t0, 0x1101
                        if a0:32 == t0:32 then              // VIRTIO_GPU_RESP_OK_DISPLAY_INFO
                            t0 = 640
                            a0:32 = mem32[a1 + 40]          // pmodes[0].enabled
                            if a0:32 ~= 0 then
                                a0:32 = mem32[a1 + 32]      // pmodes[0].r.width
                                a2:32 = mem32[a1 + 36]      // pmodes[0].r.height
                                if a0 >=u 640 then
                                    if a2 >=u 480 then
                                        t0 := a0
                                        t0 *= a2
                                        t0 <<= 2
                                        movi @a1, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                                        if t0 <=u a1 then
                                            t0 := a0
                                            t1 := a2
                                        else
                                            t0 = 640
                                            t1 = 480
                                        end
                                    end
                                end
                            end
                        else
                            t0 = 640
                        end
                    end
                    mem32[dr + DevRec.block_bytes] = t0:32
                    mem32[dr + DevRec.aux0] = t1:32
                    a0 := t0
                    a0 <<= 2
                    mem32[dr + DevRec.aux1] = a0:32
                    a0 *= t1
                    mem64[dr + DevRec.cap_bytes] = a0
                    t0 = 32
                    mem32[dr + DevRec.aux2] = t0:32
                    addr @a0, dev_disp_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_gpu
                    invoke serial.write_cstr
                elseif dkind == devt.DEV_KIND_INPUT then
                    // Kick Q0 so host device can start delivering events immediately!
                    a0 = mem64[dr + DevRec.notify_va]
                    t0:32 = mem32[dr + DevRec.q0_notify]
                    a0 += t0
                    a1 = 0
                    invoke mmio.mmio_write16
                    addr @t1, dev_vin_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        addr @a0, dev_vin_idx
                        mem32[a0] = didx:32
                    end
                    addr @a2, dev_vin_cnt
                    t0:32 = mem32[a2]
                    if t0 <u MAX_VIN_DEVS then
                        addr @t1, dev_vin_devs
                        mem32[t1 + t0 * 4] = didx:32
                        // Default ABS axis range 0..32767; query ABS_INFO (0x12) for tablet subtype (aux2==2)
                        a0 = 0
                        addr @t1, vin_abs_min_x
                        mem32[t1 + t0 * 4] = a0:32
                        addr @t1, vin_abs_min_y
                        mem32[t1 + t0 * 4] = a0:32
                        movi @a0, 32767
                        addr @t1, vin_abs_max_x
                        mem32[t1 + t0 * 4] = a0:32
                        addr @t1, vin_abs_max_y
                        mem32[t1 + t0 * 4] = a0:32
                        a1:32 = mem32[dr + DevRec.aux2]
                        if a1:32 == 2 then
                            // Query ABS_X (subsel=0)
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a1 = VIRTIO_INPUT_CFG_ABS_INFO
                            invoke mmio.mmio_write8
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a0 += 1
                            a1 = ABS_X
                            invoke mmio.mmio_write8
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a0 += 2
                            invoke mmio.mmio_read8
                            if r0 >=u 8 then
                                a0 = mem64[dr + DevRec.devcfg_va]
                                a0 += 8
                                invoke mmio.mmio_read32
                                a2 := r0
                                a0 = mem64[dr + DevRec.devcfg_va]
                                a0 += 12
                                invoke mmio.mmio_read32
                                if r0 >u a2 then
                                    addr @t1, dev_vin_cnt
                                    t0:32 = mem32[t1]
                                    addr @t1, vin_abs_min_x
                                    mem32[t1 + t0 * 4] = a2:32
                                    addr @t1, vin_abs_max_x
                                    mem32[t1 + t0 * 4] = r0:32
                                end
                            end
                            // Query ABS_Y (subsel=1)
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a1 = VIRTIO_INPUT_CFG_ABS_INFO
                            invoke mmio.mmio_write8
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a0 += 1
                            a1 = ABS_Y
                            invoke mmio.mmio_write8
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a0 += 2
                            invoke mmio.mmio_read8
                            if r0 >=u 8 then
                                a0 = mem64[dr + DevRec.devcfg_va]
                                a0 += 8
                                invoke mmio.mmio_read32
                                a2 := r0
                                a0 = mem64[dr + DevRec.devcfg_va]
                                a0 += 12
                                invoke mmio.mmio_read32
                                if r0 >u a2 then
                                    addr @t1, dev_vin_cnt
                                    t0:32 = mem32[t1]
                                    addr @t1, vin_abs_min_y
                                    mem32[t1 + t0 * 4] = a2:32
                                    addr @t1, vin_abs_max_y
                                    mem32[t1 + t0 * 4] = r0:32
                                end
                            end
                        end
                        addr @a2, dev_vin_cnt
                        t0:32 = mem32[a2]
                        t0 += 1
                        mem32[a2] = t0:32
                    end
                    a1:32 = mem32[dr + DevRec.aux2]
                    if a1:32 == 1 then
                        addr @a0, str_dev_vin
                    else
                        addr @a0, str_dev_vptr
                    end
                    invoke serial.write_cstr
                end

                addr @t0, dev_count
                mem32[t0] = didx:32
                r0 := didx
            .done:
            end
            ret
        end

    // ---- dev_init(arg0=boot_va, cpu) — called once from kmain_init after VMM+PMM+Core ----
    align 4
    contract dev_init
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    dev_init:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, pdev @ abi.s1, vd @ abi.s2, bus_i @ abi.s3, fn_lim @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fn_i: u64, bdf_s: u64), align 16
                boot = in_boot
                addr @a0, dev_lock
                invoke lck.lock_init

                movi @t0, PCI_MMIO_BUMP_INIT
                addr @t1, pci_mmio_bump
                mem64[t1] = t0

                // On aarch64 virt, map ECAM buses 0..7 (8 MiB @ 0x40_1000_0000) UC (uses 4x 2 MiB leaves!)
                movi @a0, A64_ECAM_BASE_PA
                if a0 ~= 0 then
                    movi @a1, 0x800000
                    a2 = typ.MEM_ATTR_UC
                    invoke vmm.vmm_map_mmio
                    if r1 == err.OK then
                        addr @t0, pci_ecam_va
                        mem64[t0] = r0
                    end
                end

                // Scan PCI buses 0..7, devices 0..31, functions 0..7 (checking Header Type multi-function bit 7)
                bus_i = 0
                while bus_i <u 8 do
                    pdev = 0
                    while pdev <u 32 do
                        fn_lim = 1
                        t0 = 0
                        mem64[stack + frame.fn_i] = t0
                        while t0 <u fn_lim do
                            a0 = bus_i
                            a0 <<= 8
                            t1 = pdev
                            t1 <<= 3
                            a0 |= t1
                            a0 |= t0
                            mem64[stack + frame.bdf_s] = a0
                            a1 = 0x00
                            invoke pci_cfg_read32
                            vd := r0
                            t0 = vd
                            t0 &= 0xffff
                            movi @t1, 0xffff
                            if t0 == t1 then
                                t0 = mem64[stack + frame.fn_i]
                                if t0 == 0 then
                                    break
                                end
                                goto .next_fn
                            end
                            // On function 0, inspect Header Type (+0x0E) bit 7 for multi-function devices
                            t1 = mem64[stack + frame.fn_i]
                            if t1 == 0 then
                                a0 = mem64[stack + frame.bdf_s]
                                a1 = 0x0c
                                invoke pci_cfg_read32
                                r0 >>= 16
                                r0 &= 0x80
                                if r0 ~= 0 then
                                    fn_lim = 8
                                end
                            end
                            t0 = vd
                            t0 &= 0xffff
                            movi @t1, PCI_VENDOR_VIRTIO
                            if t0 == t1 then
                                t1 = vd
                                t1 >>= 16
                                t1 &= 0xffff
                                a1 = 0
                                movi @t0, PCI_DEV_BLK_MODERN
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_BLK
                                end
                                movi @t0, PCI_DEV_BLK_LEGACY
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_BLK
                                end
                                movi @t0, PCI_DEV_RNG_MODERN
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_RNG
                                end
                                movi @t0, PCI_DEV_RNG_LEGACY
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_RNG
                                end
                                movi @t0, PCI_DEV_NET_MODERN
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_NET
                                end
                                movi @t0, PCI_DEV_NET_LEGACY
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_NET
                                end
                                movi @t0, PCI_DEV_GPU_MODERN
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_DISPLAY
                                end
                                movi @t0, PCI_DEV_INPUT_MODERN
                                if t1 == t0 then
                                    a1 = devt.DEV_KIND_INPUT
                                end
                                if a1 ~= 0 then
                                    a0 = mem64[stack + frame.bdf_s]
                                    a2 := vd
                                    invoke virtio_probe_pci
                                end
                            end
                        .next_fn:
                            t0 = mem64[stack + frame.fn_i]
                            t0 += 1
                            mem64[stack + frame.fn_i] = t0
                        end
                        pdev += 1
                    end
                    bus_i += 1
                end

                // Register UEFI GOP linear framebuffer as DEV_KIND_DISPLAY if present & no VirtIO-GPU
                t0 = mem64[boot + bi.GroudonBootInfo.flags]
                t0 &= bi.BOOT_FLAG_FB
                if t0 ~= 0 then
                    addr @t1, dev_disp_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        addr @t0, dev_count
                        pdev:32 = mem32[t0]
                        pdev += 1
                        if pdev <u MAX_DEV_SLOTS then
                            mem32[t0] = pdev:32
                            vd = pdev
                            movi @t1, DevRec.SIZE
                            vd *= t1
                            addr @t1, devs_pool
                            vd += t1
                            t0 = 1
                            mem32[vd + DevRec.in_use] = t0:32
                            t0 = devt.DEV_KIND_DISPLAY
                            mem32[vd + DevRec.kind] = t0:32
                            t0 = 1
                            mem64[vd + DevRec.lease_epoch] = t0
                            t1 = boot
                            t1 += bi.GroudonBootInfo.fb
                            a0 = mem64[t1 + bi.GroudonFramebuffer.phys]
                            a1 = mem64[t1 + bi.GroudonFramebuffer.size]
                            mem64[vd + DevRec.fb_pa] = a0
                            mem64[vd + DevRec.cap_bytes] = a1
                            t0:32 = mem32[t1 + bi.GroudonFramebuffer.width]
                            mem32[vd + DevRec.block_bytes] = t0:32
                            t0:32 = mem32[t1 + bi.GroudonFramebuffer.height]
                            mem32[vd + DevRec.aux0] = t0:32
                            t0:32 = mem32[t1 + bi.GroudonFramebuffer.pitch]
                            mem32[vd + DevRec.aux1] = t0:32
                            t0 = mem16[t1 + bi.GroudonFramebuffer.bpp]
                            mem32[vd + DevRec.aux2] = t0:32
                            // Map GOP framebuffer Write-Combining (MEM_ATTR_WC)!
                            a2 = typ.MEM_ATTR_WC
                            invoke vmm.vmm_map_mmio
                            if r1 == err.OK then
                                mem64[vd + DevRec.fb_va] = r0
                                addr @t0, dev_disp_idx
                                mem32[t0] = pdev:32
                                addr @a0, str_dev_gop
                                invoke serial.write_cstr
                            end
                        end
                    end
                end

                // Always register canonical seat Input Device (DEV_KIND_INPUT)
                addr @t0, dev_count
                pdev:32 = mem32[t0]
                pdev += 1
                if pdev <u MAX_DEV_SLOTS then
                    mem32[t0] = pdev:32
                    vd = pdev
                    movi @t1, DevRec.SIZE
                    vd *= t1
                    addr @t1, devs_pool
                    vd += t1
                    t0 = 1
                    mem32[vd + DevRec.in_use] = t0:32
                    t0 = devt.DEV_KIND_INPUT
                    mem32[vd + DevRec.kind] = t0:32
                    t0 = 1
                    mem64[vd + DevRec.lease_epoch] = t0
                    addr @t0, dev_in_idx
                    mem32[t0] = pdev:32
                end

                // Probe & initialize x86 PS/2 i8042 keyboard safely (no-op on aarch64 or when i8042=off!)
                invoke ps2_kbd_init
            end
            ret
        end

    // ---- VirtIO Synchronous Q0 Doorbell & Poll Helper (caller holds dev_lock!) ----
    // virtio_q0_kick_and_wait(arg0=dev_rec, arg1=head_desc_idx) -> ret0=err
    align 4
    contract virtio_q0_kick_and_wait
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    virtio_q0_kick_and_wait:
        do
            let in_dr @ abi.arg0, in_h @ abi.arg1
            let dr @ abi.s0, qva @ abi.s1, exp_u @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dr = in_dr
                qva = mem64[dr + DevRec.q0_va]

                // avail.ring[avail_idx % 64] = head_desc_idx
                t0:32 = mem32[dr + DevRec.q0_avail_idx]
                t1 = t0
                t1 &= (VIRTQ_SIZE - 1)
                a0 = qva
                a0 += VIRTQ_AVAIL_RING_OFF
                mem16[a0 + t1 * 2] = in_h

                // Store fence before advancing avail.idx
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                    sfence
                end
                t0 += 1
                mem32[dr + DevRec.q0_avail_idx] = t0:32
                a0 = qva
                a0 += VIRTQ_AVAIL_IDX_OFF
                mem16[a0] = t0

                exp_u:32 = mem32[dr + DevRec.q0_last_used]
                exp_u += 1
                exp_u &= 0xffff

                // Ring notify doorbell: notify_va + q0_notify * notify_mult
                t0:32 = mem32[dr + DevRec.q0_notify]
                t1:32 = mem32[dr + DevRec.notify_mult]
                t0 *= t1
                a0 = mem64[dr + DevRec.notify_va]
                a0 += t0
                a1 = 0                                  // queue 0
                invoke mmio.mmio_write16

                // Poll used.idx until it matches exp_u (with generous iteration watchdog)
                a1 = 0
                movi @a2, 50000000
                while a1 <u a2 do
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                        lfence
                    end
                    t0 = qva
                    t0 += VIRTQ_USED_IDX_OFF
                    t1 = mem16[t0]
                    if t1 == exp_u then
                        mem32[dr + DevRec.q0_last_used] = exp_u:32
                        r0 = err.OK
                        goto .done
                    end
                    a1 += 1
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- VirtIO-Rng Synchronous Read (arg0=dev_rec, arg1=out_len <= 64, cpu) -> (ret0=bytes, ret1=err) ----
    // Writes random bytes into dev_rec.scratch_va[0..out_len)
    align 4
    contract virtio_rng_read_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    virtio_rng_read_locked:
        do
            let in_dr @ abi.arg0, in_len @ abi.arg1
            let dr @ abi.s0, nlen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                nlen = in_len
                t0 = mem64[dr + DevRec.q0_va]
                t1 = mem64[dr + DevRec.scratch_pa]
                mem64[t0 + 0] = t1                      // desc[0].addr
                mem32[t0 + 8] = nlen:32                 // desc[0].len
                t1 = VIRTQ_DESC_F_WRITE
                mem16[t0 + 12] = t1                     // desc[0].flags
                t1 = 0
                mem16[t0 + 14] = t1                     // desc[0].next

                a0 := dr
                a1 = 0
                invoke virtio_q0_kick_and_wait
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                else
                    r0 := nlen
                    r1 = err.OK
                end
            end
            ret
        end

    // ---- VirtIO-Blk Scatter-Gather I/O (caller holds dev_lock!) ----
    // virtio_blk_rw_locked(arg0=dev_rec, arg1=op(0=R,1=W,4=FLUSH), arg2=sector, arg3=pa_list_va, arg4=byte_off_in_first_page, arg5=byte_len) -> ret0=err
    // If pa_list_va == 0 (for FLUSH), submits header+status only. If byte_off_in_first_page has bit 63 set, pa_list_va is a SINGLE raw PA!
    align 4
    contract virtio_blk_rw_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    virtio_blk_rw_locked:
        do
            let in_dr @ abi.arg0, in_op @ abi.arg1, in_sec @ abi.arg2
            let in_pal @ abi.arg3, in_off @ abi.arg4, in_len @ abi.arg5
            let dr @ abi.s0, qva @ abi.s1, rem @ abi.s2, d_i @ abi.s3, p_i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(op_s: u64, pal_s: u64, off_s: u64), align 16
                dr = in_dr
                mem64[stack + frame.op_s] = in_op
                mem64[stack + frame.pal_s] = in_pal
                mem64[stack + frame.off_s] = in_off
                rem = in_len

                t0:32 = mem32[dr + DevRec.offlined]
                if t0:32 ~= 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                // Build 16-byte virtio_blk_req header at scratch_va[0..16), status at scratch_va[0x40]
                t0 = mem64[dr + DevRec.scratch_va]
                mem32[t0 + 0] = in_op:32                // type
                t1 = 0
                mem32[t0 + 4] = t1:32                   // reserved
                mem64[t0 + 8] = in_sec                  // sector (512B units)
                t1 = 0xff
                mem8[t0 + 0x40] = t1                    // sentinel status byte

                qva = mem64[dr + DevRec.q0_va]
                // desc[0]: 16B header (device-readable, NEXT -> 1)
                t0 = mem64[dr + DevRec.scratch_pa]
                mem64[qva + 0] = t0
                t1 = 16
                mem32[qva + 8] = t1:32
                t1 = VIRTQ_DESC_F_NEXT
                mem16[qva + 12] = t1
                t1 = 1
                mem16[qva + 14] = t1

                d_i = 1
                p_i = 0
                if rem ~= 0 then
                    while rem ~= 0 do
                        if d_i >=u (VIRTQ_SIZE - 2) then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        t0 = mem64[stack + frame.off_s]
                        t1 = 1
                        t1 <<= 63
                        a0 = t0
                        a0 &= t1
                        if a0 ~= 0 then
                            // Single contiguous raw PA mode!
                            t0 = mem64[stack + frame.pal_s]
                            a1 := rem
                        else
                            // Scatter-gather page array mode!
                            a0 = mem64[stack + frame.pal_s]
                            t0 = mem64[a0 + p_i * 8]
                            a1 = mem64[stack + frame.off_s]
                            if p_i == 0 then
                                t0 += a1
                                t1 = typ.PAGE_SIZE
                                t1 -= a1
                            else
                                t1 = typ.PAGE_SIZE
                            end
                            if rem <u t1 then
                                a1 := rem
                            else
                                a1 := t1
                            end
                        end

                        // Populate desc[d_i]
                        t1 = d_i
                        t1 <<= 4
                        t1 += qva
                        mem64[t1 + 0] = t0              // addr
                        mem32[t1 + 8] = a1:32           // len
                        t0 = VIRTQ_DESC_F_NEXT
                        a0 = mem64[stack + frame.op_s]
                        if a0 == VIRTIO_BLK_T_IN then
                            t0 |= VIRTQ_DESC_F_WRITE    // device writes read data to RAM
                        end
                        mem16[t1 + 12] = t0
                        t0 = d_i
                        t0 += 1
                        mem16[t1 + 14] = t0             // next

                        rem -= a1
                        d_i += 1
                        p_i += 1
                    end
                end

                // Final desc[d_i]: 1-byte status (device-writable)
                t1 = d_i
                t1 <<= 4
                t1 += qva
                t0 = mem64[dr + DevRec.scratch_pa]
                t0 += 0x40
                mem64[t1 + 0] = t0
                t0 = 1
                mem32[t1 + 8] = t0:32
                t0 = VIRTQ_DESC_F_WRITE
                mem16[t1 + 12] = t0
                t0 = 0
                mem16[t1 + 14] = t0

                a0 := dr
                a1 = 0
                invoke virtio_q0_kick_and_wait
                if r0 ~= err.OK then
                    goto .done
                end

                t0 = mem64[dr + DevRec.scratch_va]
                t1 = mem8[t0 + 0x40]
                if t1 == 0 then
                    r0 = err.OK
                else
                    r0 = err.ERR_IO
                end
            .done:
            end
            ret
        end

    // ---- virtio_blk_read_batch_locked(arg0=DevRec*, arg1=bat_ptr (32B*N), arg2=count (1..16), arg3=dma_i, cpu) ----
    // Enqueues up to 16 single-page VirtIO-Blk READs onto Q0 with ONE MMIO doorbell kick!
    // Input per 32B item: +0x00 user_key, +0x08 req_id, +0x10 target_off, +0x18 (len<<48)|buf_off.
    // Output per 32B item: +0x10 len, +0x18 status (OK or negative ERR_*).
    align 4
    contract virtio_blk_read_batch_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    virtio_blk_read_batch_locked:
        do
            let dr @ abi.s0, bat @ abi.s1, cnt @ abi.s2, drec @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(n_sub: u64, qva: u64, sva: u64, spa: u64), align 16
                dr = a0
                bat = a1
                cnt = a2
                drec = a3
                drec <<= 6
                addr @t0, dmabufs_pool
                drec += t0

                t0 = mem64[dr + DevRec.q0_va]
                mem64[stack + frame.qva] = t0
                t0 = mem64[dr + DevRec.scratch_va]
                mem64[stack + frame.sva] = t0
                t0 = mem64[dr + DevRec.scratch_pa]
                mem64[stack + frame.spa] = t0
                t0 = 0
                mem64[stack + frame.n_sub] = t0

                t0:32 = mem32[dr + DevRec.kind]
                if t0:32 ~= devt.DEV_KIND_BLK then
                    a0 = err.ERR_UNSUPPORTED
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.quarantined]
                if t0:32 ~= 0 then
                    a0 = err.ERR_DEVICE_LOST
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.dir]
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 == 0 then
                    a0 = err.ERR_ACCESS
                    goto .fail_all
                end

                i = 0
                while i <u cnt do
                    a0 = i
                    a0 <<= 5
                    a0 += bat
                    a1 = mem64[a0 + 0x10]               // target_off
                    a2 = mem64[a0 + 0x18]               // (len<<48) | buf_off
                    a3 = a2
                    a3 >>= 48                           // len
                    mem64[a0 + 0x10] = a3               // save len for CQ result0!
                    movi @t0, 0x0000ffffffffffff
                    a2 &= t0                            // buf_off

                    t0 = mem64[dr + DevRec.cap_bytes]
                    if a1 >u t0 then
                        t1 = err.ERR_RANGE
                        mem64[a0 + 0x18] = t1
                        goto .next_b
                    end
                    t0 -= a1
                    if a3 >u t0 then
                        t1 = err.ERR_RANGE
                        mem64[a0 + 0x18] = t1
                        goto .next_b
                    end
                    t0 = mem64[drec + DmaBufRec.len_bytes]
                    if a2 >u t0 then
                        t1 = err.ERR_RANGE
                        mem64[a0 + 0x18] = t1
                        goto .next_b
                    end
                    t0 -= a2
                    if a3 >u t0 then
                        t1 = err.ERR_RANGE
                        mem64[a0 + 0x18] = t1
                        goto .next_b
                    end

                    t0 = a2
                    t0 >>= typ.PAGE_SHIFT
                    t1 = mem64[drec + DmaBufRec.start_page]
                    t0 += t1
                    t1 = mem64[drec + DmaBufRec.pages_pa_va]
                    t0 = mem64[t1 + t0 * 8]
                    a2 &= typ.PAGE_OFFSET_MASK
                    t0 += a2                            // data_pa

                    a4 = mem64[stack + frame.n_sub]     // scratch slot k (0..15)
                    mem64[a0 + 0x18] = a4               // positive 0..15 -> submitted!
                    a5 = a4
                    a5 <<= 5
                    t1 = mem64[stack + frame.sva]
                    t1 += a5
                    r0 = VIRTIO_BLK_T_IN
                    mem32[t1 + 0] = r0:32
                    r0 = 0
                    mem32[t1 + 4] = r0:32
                    a1 >>= 9
                    mem64[t1 + 8] = a1
                    r0 = 0xff
                    mem8[t1 + 16] = r0

                    // head_desc = k * 3
                    r0 = a4
                    a1 = a4
                    a1 <<= 1
                    r0 += a1
                    a1 = r0
                    a1 <<= 4
                    a2 = mem64[stack + frame.qva]
                    a1 += a2

                    a2 = mem64[stack + frame.spa]
                    a2 += a5
                    mem64[a1 + 0] = a2
                    t1 = 16
                    mem32[a1 + 8] = t1:32
                    t1 = VIRTQ_DESC_F_NEXT
                    mem16[a1 + 12] = t1
                    t1 = r0
                    t1 += 1
                    mem16[a1 + 14] = t1

                    mem64[a1 + 16] = t0
                    mem32[a1 + 24] = a3:32
                    t1 = VIRTQ_DESC_F_NEXT | VIRTQ_DESC_F_WRITE
                    mem16[a1 + 28] = t1
                    t1 = r0
                    t1 += 2
                    mem16[a1 + 30] = t1

                    a2 += 16
                    mem64[a1 + 32] = a2
                    t1 = 1
                    mem32[a1 + 40] = t1:32
                    t1 = VIRTQ_DESC_F_WRITE
                    mem16[a1 + 44] = t1
                    t1 = 0
                    mem16[a1 + 46] = t1

                    a2:32 = mem32[dr + DevRec.q0_avail_idx]
                    a2 += a4
                    a2 &= (VIRTQ_SIZE - 1)
                    t1 = mem64[stack + frame.qva]
                    t1 += VIRTQ_AVAIL_RING_OFF
                    mem16[t1 + a2 * 2] = r0

                    a4 += 1
                    mem64[stack + frame.n_sub] = a4
                .next_b:
                    i += 1
                end

                a4 = mem64[stack + frame.n_sub]
                if a4 ~= 0 then
                    if_arch aarch64
                        dmb oshst
                    elseif_arch x86
                        sfence
                    end
                    a0:32 = mem32[dr + DevRec.q0_avail_idx]
                    a0 += a4
                    mem32[dr + DevRec.q0_avail_idx] = a0:32
                    t1 = mem64[stack + frame.qva]
                    t1 += VIRTQ_AVAIL_IDX_OFF
                    mem16[t1] = a0

                    // Single MMIO doorbell write for the entire batch!
                    a0:32 = mem32[dr + DevRec.q0_notify]
                    a2:32 = mem32[dr + DevRec.notify_mult]
                    a0 *= a2
                    t1 = mem64[dr + DevRec.notify_va]
                    a0 += t1
                    a1 = 0
                    invoke mmio.mmio_write16

                    a0:32 = mem32[dr + DevRec.q0_last_used]
                    a0 += a4
                    a0 &= 0xffff
                    a1 = mem64[stack + frame.qva]
                    a2 = 0
                    movi @a3, 20000000
                    while a2 <u a3 do
                        if_arch aarch64
                            dmb oshld
                        elseif_arch x86
                            lfence
                        end
                        t0 = a1
                        t0 += VIRTQ_USED_IDX_OFF
                        t0 = mem16[t0]
                        if t0 == a0 then
                            mem32[dr + DevRec.q0_last_used] = a0:32
                            goto .harvest
                        end
                        a2 += 1
                    end
                    a0 = err.ERR_TIMED_OUT
                    goto .fail_all

                .harvest:
                    i = 0
                    while i <u cnt do
                        a0 = i
                        a0 <<= 5
                        a0 += bat
                        a1 = mem64[a0 + 0x18]
                        if a1 <u 32 then
                            a1 <<= 5
                            t1 = mem64[stack + frame.sva]
                            t1 += a1
                            t0 = mem8[t1 + 16]
                            if t0 == 0 then
                                t1 = err.OK
                            else
                                t1 = err.ERR_IO
                            end
                            mem64[a0 + 0x18] = t1
                        end
                        i += 1
                    end
                end
                goto .done

            .fail_all:
                i = 0
                while i <u cnt do
                    a1 = i
                    a1 <<= 5
                    a1 += bat
                    mem64[a1 + 0x18] = a0
                    i += 1
                end
            .done:
            end
            ret
        end

    // ---- Internal helper: resolve DevSession + DevRec under dev_lock ----
    // dev_resolve_session_locked(arg0=sess_idx) -> (ret0=dr, ret1=err)
    align 4
    contract dev_resolve_session_locked
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    dev_resolve_session_locked:
        do
            let sidx @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if sidx == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if sidx >=u MAX_DEV_SESSIONS then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            t0 = sidx
            t0 <<= 5                                    // * DevSession.SIZE (32)
            addr @t1, sessions_pool
            t0 += t1
            t1:32 = mem32[t0 + DevSession.in_use]
            if t1:32 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            t1:32 = mem32[t0 + DevSession.dev_idx]
            r0 = t1
            movi @r1, DevRec.SIZE
            r0 *= r1
            addr @r1, devs_pool
            r0 += r1
            t1:32 = mem32[r0 + DevRec.offlined]
            if t1:32 ~= 0 then
                r0 = 0
                r1 = err.ERR_DEVICE_LOST
                ret
            end
            // If session holds a lease, verify lease_epoch still matches current DevRec.lease_epoch!
            t1:32 = mem32[t0 + DevSession.has_lease]
            if t1:32 ~= 0 then
                t0 = mem64[t0 + DevSession.lease_epoch]
                t1 = mem64[r0 + DevRec.lease_epoch]
                if t0 ~= t1 then
                    r0 = 0
                    r1 = err.ERR_DEVICE_LOST
                    ret
                end
            end
            r1 = err.OK
            ret
        end

    // ---- Verified L3 -> L4 Callbacks: B5 Process Teardown & Periodic Device Poll ----
    // dev_on_proc_teardown(arg0=proc_idx, cpu) — matches devt.cb_dev_teardown_fn!
    // Unpins normal DmaBufs; on FI_DEV_WEDGE_RESET (permanent), offlines device & quarantines ALL pinned PFNs!
    align 4
    contract dev_on_proc_teardown
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_on_proc_teardown:
        do
            let in_p @ abi.arg0
            let pidx @ abi.s0, saved @ abi.s1, i @ abi.s2, rec @ abi.s3, pi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dr_s: u64, np_s: u64, ndrop: u64, more_s: u64, vdrop: u16[32]), align 16
                pidx = in_p
            .teardown_pass:
                t0 = 0
                mem64[stack + frame.ndrop] = t0
                mem64[stack + frame.more_s] = t0
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                // 1. Mark any pending VirtIO-Net RX slots owned by this dying process ORPHANED (in_use=2)
                //    so their DmaBuf pages remain pinned until the NIC actually returns the descriptor!
                i = 0
                while i <u MAX_NET_RX_SLOTS do
                    rec = i
                    rec <<= 5
                    addr @t0, net_rx_slots
                    rec += t0
                    t0:32 = mem32[rec + NetRxSlot.in_use]
                    if t0:32 == 1 then
                        t0:32 = mem32[rec + NetRxSlot.owner_proc]
                        if t0:32 == pidx:32 then
                            t0 = 2                      // orphaned: stays busy until NIC returns head_desc!
                            mem32[rec + NetRxSlot.in_use] = t0:32
                            t0 = 0
                            mem32[rec + NetRxSlot.owner_proc] = t0:32
                        end
                    end
                    i += 1
                end

                // 2. Unpin/quarantine/orphan DmaBufs owned by this dying process
                i = 1
                while i <u MAX_DMABUFS do
                    rec = i
                    rec <<= 6                           // * DmaBufRec.SIZE (64)
                    addr @t0, dmabufs_pool
                    rec += t0
                    t0:32 = mem32[rec + DmaBufRec.in_use]
                    if t0:32 == 1 then
                        t0:32 = mem32[rec + DmaBufRec.owner_proc]
                        if t0:32 == pidx:32 then
                            // Check if any orphaned NetRxSlot still holds an in-flight descriptor into DmaBuf i!
                            a0 = 0
                            a1 = 0
                            while a0 <u MAX_NET_RX_SLOTS do
                                t0 = a0
                                t0 <<= 5
                                addr @t1, net_rx_slots
                                t0 += t1
                                t1:32 = mem32[t0 + NetRxSlot.in_use]
                                if t1:32 == 2 then
                                    addr @t1, net_rx_dma
                                    t1:32 = mem32[t1 + a0 * 4]
                                    if t1:32 == i:32 then
                                        a1 = 1
                                        break
                                    end
                                end
                                a0 += 1
                            end
                            if a1 ~= 0 then
                                // Keep pinned & mark DmaBuf orphaned (in_use=2); dev_poll_all unpins when last RX returns!
                                t0 = 2
                                mem32[rec + DmaBufRec.in_use] = t0:32
                                t0 = 0
                                mem32[rec + DmaBufRec.owner_proc] = t0:32
                                i += 1
                                continue
                            end
                            // Stop this batch before mutating if vdrop[32] is full; outer pass will drain the rest!
                            a0 = mem64[stack + frame.ndrop]
                            if a0 >=u 32 then
                                t0 = 1
                                mem64[stack + frame.more_s] = t0
                                break
                            end

                            t0:32 = mem32[rec + DmaBufRec.pinned]
                            if t0:32 ~= 0 then
                                t0:32 = mem32[rec + DmaBufRec.dev_idx]
                                movi @t1, DevRec.SIZE
                                t0 *= t1
                                addr @t1, devs_pool
                                t0 += t1
                                mem64[stack + frame.dr_s] = t0
                                t1:32 = mem32[t0 + DevRec.wedge_mode]
                                a2:32 = mem32[rec + DmaBufRec.num_pages]
                                mem64[stack + frame.np_s] = a2

                                if t1:32 == 2 then
                                    // B5 Permanent Wedge: offline device & QUARANTINE every pinned PFN!
                                    t1 = 1
                                    mem32[t0 + DevRec.offlined] = t1:32
                                    mem32[rec + DmaBufRec.quarantined] = t1:32
                                    pi = 0
                                    a1 = mem64[stack + frame.np_s]
                                    while pi <u a1 do
                                        t0 = mem64[rec + DmaBufRec.pages_pa_va]
                                        t1 = mem64[rec + DmaBufRec.start_page]
                                        t1 += pi
                                        a0 = mem64[t0 + t1 * 8]
                                        addr @t0, dev_last_quar_pa
                                        mem64[t0] = a0
                                        invoke pmm.pmm_quarantine_frame
                                        pi += 1
                                        a1 = mem64[stack + frame.np_s]
                                    end
                                    t0 = 0
                                    mem32[rec + DmaBufRec.pinned] = t0:32
                                    mem32[rec + DmaBufRec.owner_proc] = t0:32
                                else
                                    // Normal or slow quiesce (if mode==1, spin briefly to emulate reset drain, then unpin!)
                                    if t1:32 == 1 then
                                        a0 = 100
                                        invoke timer.timer_busy_wait_us
                                    end
                                    pi = 0
                                    a1 = mem64[stack + frame.np_s]
                                    while pi <u a1 do
                                        t0 = mem64[rec + DmaBufRec.pages_pa_va]
                                        t1 = mem64[rec + DmaBufRec.start_page]
                                        t1 += pi
                                        a0 = mem64[t0 + t1 * 8]
                                        invoke pmm.pmm_unpin_frame
                                        pi += 1
                                        a1 = mem64[stack + frame.np_s]
                                    end
                                    t0 = 0
                                    mem32[rec + DmaBufRec.pinned] = t0:32
                                    mem32[rec + DmaBufRec.owner_proc] = t0:32
                                    mem32[rec + DmaBufRec.in_use] = t0:32
                                    // Queue VmObj ref drop outside dev_lock!
                                    a0 = mem64[stack + frame.ndrop]
                                    t1:32 = mem32[rec + DmaBufRec.vmo_idx]
                                    addr_stack @a1, frame.vdrop
                                    mem16[a1 + a0 * 2] = t1
                                    a0 += 1
                                    mem64[stack + frame.ndrop] = a0
                                end
                            else
                                t0 = 0
                                mem32[rec + DmaBufRec.owner_proc] = t0:32
                                mem32[rec + DmaBufRec.in_use] = t0:32
                                a0 = mem64[stack + frame.ndrop]
                                t1:32 = mem32[rec + DmaBufRec.vmo_idx]
                                addr_stack @a1, frame.vdrop
                                mem16[a1 + a0 * 2] = t1
                                a0 += 1
                                mem64[stack + frame.ndrop] = a0
                            end
                        end
                    end
                    i += 1
                end

                // 3. Release any DispBacking owned by this dying process (detaching VirtIO-GPU if active!)
                i = 0
                while i <u MAX_DISP_BACKINGS do
                    rec = i
                    rec <<= 5
                    addr @t0, disp_backings
                    rec += t0
                    t0:32 = mem32[rec + DispBacking.in_use]
                    if t0:32 ~= 0 then
                        addr @t1, disp_backing_own
                        t1:32 = mem32[t1 + i * 4]
                        if t1:32 == pidx:32 then
                            a0 = mem64[stack + frame.ndrop]
                            if a0 >=u 32 then
                                t0 = 1
                                mem64[stack + frame.more_s] = t0
                                break
                            end
                            // If VirtIO-GPU currently has this backing attached, clear cached bid (next present detaches)
                            a0 = mem64[rec + DispBacking.backing_id]
                            addr @t1, disp_gpu_att_bid
                            t0 = mem64[t1]
                            if t0 == a0 then
                                t0 = 0
                                mem64[t1] = t0
                                addr @t1, dev_disp_idx
                                t1:32 = mem32[t1]
                                if t1:32 ~= 0 then
                                    movi @a0, DevRec.SIZE
                                    t1 *= a0
                                    addr @a0, devs_pool
                                    t1 += a0
                                    a0 = mem64[t1 + DevRec.common_va]
                                    if a0 ~= 0 then
                                        // Send VIRTIO_GPU_CMD_RESOURCE_DETACH_BACKING (0x0107) synchronously
                                        a1 = mem64[t1 + DevRec.scratch_va]
                                        a2 = 0
                                        t0 = 0
                                        while a2 <u 32 do
                                            mem64[a1 + a2] = t0
                                            a2 += 8
                                        end
                                        movi @t0, 0x0107
                                        mem32[a1 + 0] = t0:32
                                        t0 = 1
                                        mem32[a1 + 24] = t0:32
                                        a0 := t1
                                        a1 = 32
                                        a2 = 24
                                        invoke virtio_gpu_cmd_locked
                                    end
                                end
                            end
                            t0 = 0
                            mem32[rec + DispBacking.in_use] = t0:32
                            addr @t1, disp_backing_own
                            mem32[t1 + i * 4] = t0:32
                            a0 = mem64[stack + frame.ndrop]
                            t1:32 = mem32[rec + DispBacking.vmo_idx]
                            addr_stack @a1, frame.vdrop
                            mem16[a1 + a0 * 2] = t1
                            a0 += 1
                            mem64[stack + frame.ndrop] = a0
                        end
                    end
                    i += 1
                end

                // 4. Recycle DevSession slots opened directly by dying non-PID-1 process!
                if pidx >u 1 then
                    i = 1
                    while i <u MAX_DEV_SESSIONS do
                        rec = i
                        rec <<= 5
                        addr @t0, sessions_pool
                        rec += t0
                        t0:32 = mem32[rec + DevSession.in_use]
                        if t0:32 ~= 0 then
                            t0:32 = mem32[rec + DevSession.owner_proc]
                            if t0:32 == pidx:32 then
                                t0 = 0
                                mem32[rec + DevSession.in_use] = t0:32
                                mem32[rec + DevSession.has_lease] = t0:32
                                mem32[rec + DevSession.owner_proc] = t0:32
                                addr @t1, in_lease_sidx
                                a0:32 = mem32[t1]
                                if a0:32 == i:32 then
                                    mem32[t1] = t0:32
                                end
                            end
                        end
                        i += 1
                    end
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                // Drop queued VmObj refs strictly OUTSIDE dev_lock (lock rank: core_lock(1) < dev_lock(2)!)
                i = 0
                pi = mem64[stack + frame.ndrop]
                while i <u pi do
                    addr_stack @a1, frame.vdrop
                    a0 = mem16[a1 + i * 2]
                    invoke core.core_vmo_ref_dec
                    i += 1
                end
                t0 = mem64[stack + frame.more_s]
                if t0 ~= 0 then
                    goto .teardown_pass
                end
            end
            ret
        end

    // dev_poll_all_body(cpu) -> ret0=in_notify_sidx (0 if none)
    align 4
    contract dev_poll_all_body
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_poll_all_body:
        do
            let dr @ abi.s0, qva @ abi.s1, saved @ abi.s2, uid @ abi.s3, ulen @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[64], pt_s: u64, drop_vmo: u64, in_sidx: u64), align 16
                movi @t0, 0xffffffff
                mem64[stack + frame.drop_vmo] = t0
                t0 = 0
                mem64[stack + frame.in_sidx] = t0
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                // 1. Poll physical input sources (all VirtIO-Input devices + x86 PS/2 i8042)
                invoke dev_poll_input_locked
                addr @t0, in_lease_sidx
                a0:32 = mem32[t0]
                if a0:32 ~= 0 then
                    addr @t0, in_ring_head
                    t1:32 = mem32[t0]
                    addr @t0, in_ring_tail
                    a1:32 = mem32[t0]
                    if t1:32 ~= a1:32 then
                        mem64[stack + frame.in_sidx] = a0
                    else
                        addr @t0, in_ovf_pending
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            mem64[stack + frame.in_sidx] = a0
                        end
                    end
                end

                // 2. Poll VirtIO-Net async RX queue if NIC is present
                addr @t0, dev_net_idx
                dr:32 = mem32[t0]
                if dr:32 == 0 then
                    goto .net_done
                end
                movi @t1, DevRec.SIZE
                dr *= t1
                addr @t1, devs_pool
                dr += t1
                qva = mem64[dr + DevRec.q0_va]

            .net_rx_loop:
                if_arch aarch64
                    dmb oshld
                elseif_arch x86
                    lfence
                end
                t0 = qva
                t0 += VIRTQ_USED_IDX_OFF
                t1 = mem16[t0]                          // current hardware used.idx
                a0:32 = mem32[dr + DevRec.q0_last_used]
                if t1 == a0 then
                    goto .net_done
                end
                // Read used.ring[last_used % 64] = {id: u32, len: u32}
                a1 = a0
                a1 &= (VIRTQ_SIZE - 1)
                a1 <<= 3                                // * 8
                t0 = qva
                t0 += VIRTQ_USED_RING_OFF
                uid:32 = mem32[t0 + a1]
                a1 += 4
                ulen:32 = mem32[t0 + a1]
                a0 += 1
                a0 &= 0xffff
                mem32[dr + DevRec.q0_last_used] = a0:32

                // Match NetRxSlot with head_desc == uid
                a0 = 0
                while a0 <u MAX_NET_RX_SLOTS do
                    t0 = a0
                    t0 <<= 5
                    addr @t1, net_rx_slots
                    t0 += t1
                    t1:32 = mem32[t0 + NetRxSlot.in_use]
                    if t1:32 ~= 0 then
                        a2:32 = mem32[t0 + NetRxSlot.head_desc]
                        if a2:32 == uid:32 then
                            a2 := t1                    // save state (1=live, 2=orphaned)
                            t1 = 0
                            mem32[t0 + NetRxSlot.in_use] = t1:32
                            if a2:32 == 2 then
                                // Orphaned RX descriptor finally returned by NIC: unpin DmaBuf if last ref!
                                addr @t1, net_rx_dma
                                uid:32 = mem32[t1 + a0 * 4]
                                mem32[t1 + a0 * 4] = t0:32  // clear (overwrite below to 0)
                                t0 = 0
                                mem32[t1 + a0 * 4] = t0:32
                                if uid ~= 0 then
                                    a1 = 0
                                    a2 = 0
                                    while a1 <u MAX_NET_RX_SLOTS do
                                        t0 = a1
                                        t0 <<= 5
                                        addr @t1, net_rx_slots
                                        t0 += t1
                                        t1:32 = mem32[t0 + NetRxSlot.in_use]
                                        if t1:32 == 2 then
                                            addr @t1, net_rx_dma
                                            t1:32 = mem32[t1 + a1 * 4]
                                            if t1:32 == uid:32 then
                                                a2 = 1
                                                break
                                            end
                                        end
                                        a1 += 1
                                    end
                                    if a2 == 0 then
                                        t0 = uid
                                        t0 <<= 6
                                        addr @t1, dmabufs_pool
                                        t0 += t1
                                        a1:32 = mem32[t0 + DmaBufRec.in_use]
                                        if a1:32 == 2 then
                                            ulen:32 = mem32[t0 + DmaBufRec.num_pages]
                                            uid := t0   // DmaBufRec*
                                            a2 = 0
                                            while a2 <u ulen do
                                                t0 = mem64[uid + DmaBufRec.pages_pa_va]
                                                t1 = mem64[uid + DmaBufRec.start_page]
                                                t1 += a2
                                                a0 = mem64[t0 + t1 * 8]
                                                mem64[stack + frame.pt_s] = a2
                                                invoke pmm.pmm_unpin_frame
                                                a2 = mem64[stack + frame.pt_s]
                                                a2 += 1
                                            end
                                            t1 = 0
                                            mem32[uid + DmaBufRec.pinned] = t1:32
                                            mem32[uid + DmaBufRec.in_use] = t1:32
                                            t1:32 = mem32[uid + DmaBufRec.vmo_idx]
                                            mem64[stack + frame.drop_vmo] = t1
                                        end
                                    end
                                end
                                break
                            end
                            a1:32 = mem32[t0 + NetRxSlot.port_idx]
                            mem64[stack + frame.pt_s] = a1
                            // Build 64B PORT_EV_COMPLETE with payload len = max(0, ulen - 12)!
                            addr_stack @a1, frame.ev
                            a2 = 0
                            while a2 <u 64 do
                                mem64[a1 + a2] = t1
                                a2 += 8
                            end
                            t1 = mem64[t0 + NetRxSlot.user_key]
                            mem64[a1 + ipc.PortEvent.user_key] = t1
                            t1 = mem64[t0 + NetRxSlot.req_id]
                            mem64[a1 + ipc.PortEvent.req_id] = t1
                            t1 = ipc.PORT_EV_COMPLETE
                            mem16[a1 + ipc.PortEvent.kind] = t1
                            if ulen >=u 12 then
                                ulen -= 12
                            else
                                ulen = 0
                            end
                            mem64[a1 + ipc.PortEvent.result0] = ulen
                            // Post into Port (rank 5 > dev_lock rank 2 -> strict ascending lock order!)
                            a0 = mem64[stack + frame.pt_s]
                            a2 = 1
                            invoke core.core_port_post_reserved_ev
                            break
                        end
                    end
                    a0 += 1
                end
                goto .net_rx_loop

            .net_done:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                a0 = mem64[stack + frame.drop_vmo]
                movi @t0, 0xffffffff
                if a0 ~= t0 then
                    invoke core.core_vmo_ref_dec
                end
                r0 = mem64[stack + frame.in_sidx]
            end
            ret
        end

    // dev_poll_all(cpu) — matches lt.cb_dev_poll_fn (drains VirtIO-Input/PS2 + VirtIO-Net + wakes input Port!)
    align 4
    contract dev_poll_all
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    dev_poll_all:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            // Fast exit only when NEITHER VirtIO-Net NOR VirtIO-Input NOR PS/2 keyboard is active!
            addr @t0, dev_net_idx
            a0:32 = mem32[t0]
            addr @t0, dev_vin_cnt
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, ps2_present
            a1:32 = mem32[t0]
            a0 |= a1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                invoke dev_poll_all_body
                if r0 ~= 0 then
                    a1 := r0
                    a0 = typ.OBJ_DEVICE
                    a2 = ipc.SIG_READABLE
                    invoke core.core_ipc_notify_locked
                end
            end
            ret
        end

    // =========================================================================
    // Syscalls: DmaBuf (0x26..0x27), Device (0x60..0x64), port_submit_batch (0x33)
    // =========================================================================

    // dev_sys_dmabuf_create(arg0=vmo_h, arg1=off, arg2=len, arg3=dir, arg4=dev_h, cpu) -> (ret0=dma_h, ret1=err)
    align 4
    contract dev_sys_dmabuf_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    dev_sys_dmabuf_create:
        do
            let in_vh @ abi.arg0, in_off @ abi.arg1, in_len @ abi.arg2, in_dir @ abi.arg3, in_dh @ abi.arg4
            let vidx @ abi.s0, didx @ abi.s1, np @ abi.s2, st_p @ abi.s3, pva @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_len == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_off
            t0 |= in_len
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_dir == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_dir >u devt.DMA_DIR_BIDIR then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dir_s: u64, dh_s: u64, len_s: u64, saved: u64, slot_s: u64, pidx_s: u64, pin_i: u64), align 16
                mem64[stack + frame.dir_s] = in_dir
                mem64[stack + frame.dh_s] = in_dh
                mem64[stack + frame.len_s] = in_len
                st_p = in_off
                st_p >>= typ.PAGE_SHIFT
                np = in_len
                np >>= typ.PAGE_SHIFT

                // Resolve VmObj handle with direction-appropriate rights!
                a0 := in_vh
                a1 = typ.OBJ_VMOBJ
                a2 = typ.RIGHT_READ
                t0 = in_dir
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 ~= 0 then
                    a2 |= typ.RIGHT_WRITE
                end
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vidx := r0

                // Resolve Device handle requiring RIGHT_DMA!
                a0 = mem64[stack + frame.dh_s]
                a1 = typ.OBJ_DEVICE
                movi @a2, typ.RIGHT_DMA
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                didx := r0                              // DevSession index

                // Inspect VmObj backing PA array & verify range [st_p, st_p+np) <= page_count!
                a0 := vidx
                invoke core.core_vmo_inspect
                pva := r0
                if pva == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 = st_p
                t0 += np
                if t0 >u r1 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                invoke core.core_cur_proc_job_idx
                mem64[stack + frame.pidx_s] = r0

                // Pin VmObj refcount BEFORE dev_lock(2) so VmObj PA array & frames stay valid while DmaBuf lives!
                a0 := vidx
                invoke core.core_vmo_ref_inc

                // Take dev_lock, resolve DevSession -> DevRec, allocate DmaBufRec, pin every frame!
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                a0 := didx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.slot_s] = r1
                    goto .rel_err
                end
                // Extract physical DevRec index from DevSession
                t0 = didx
                t0 <<= 5
                addr @t1, sessions_pool
                t0 += t1
                didx:32 = mem32[t0 + DevSession.dev_idx]

                // Find free DmaBufRec slot (1..MAX_DMABUFS-1)
                a0 = 1
                while a0 <u MAX_DMABUFS do
                    t0 = a0
                    t0 <<= 6
                    addr @t1, dmabufs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + DmaBufRec.in_use]
                    if t1:32 == 0 then
                        goto .got_slot
                    end
                    a0 += 1
                end
                t1 = err.ERR_OOM
                mem64[stack + frame.slot_s] = t1
                goto .rel_err

            .got_slot:
                mem64[stack + frame.slot_s] = a0
                // Pin every frame [st_p .. st_p+np) in PMM!
                t0 = 0
                mem64[stack + frame.pin_i] = t0
                while t0 <u np do
                    t1 = st_p
                    t1 += t0
                    a0 = mem64[pva + t1 * 8]
                    invoke pmm.pmm_pin_frame
                    if r0 ~= err.OK then
                        // Rollback already-pinned frames!
                        mem64[stack + frame.slot_s] = r0
                        t0 = mem64[stack + frame.pin_i]
                        while t0 ~= 0 do
                            t0 -= 1
                            mem64[stack + frame.pin_i] = t0
                            t1 = st_p
                            t1 += t0
                            a0 = mem64[pva + t1 * 8]
                            invoke pmm.pmm_unpin_frame
                            t0 = mem64[stack + frame.pin_i]
                        end
                        goto .rel_err
                    end
                    t0 = mem64[stack + frame.pin_i]
                    t0 += 1
                    mem64[stack + frame.pin_i] = t0
                end

                // Publish DmaBufRec
                t0 = mem64[stack + frame.slot_s]
                t0 <<= 6
                addr @t1, dmabufs_pool
                t0 += t1
                t1 = 1
                mem32[t0 + DmaBufRec.in_use] = t1:32
                mem32[t0 + DmaBufRec.pinned] = t1:32
                t1 = 0
                mem32[t0 + DmaBufRec.quarantined] = t1:32
                t1 = mem64[stack + frame.pidx_s]
                mem32[t0 + DmaBufRec.owner_proc] = t1:32
                mem32[t0 + DmaBufRec.vmo_idx] = vidx:32
                mem32[t0 + DmaBufRec.dev_idx] = didx:32
                t1 = mem64[stack + frame.dir_s]
                mem32[t0 + DmaBufRec.dir] = t1:32
                mem32[t0 + DmaBufRec.num_pages] = np:32
                mem64[t0 + DmaBufRec.start_page] = st_p
                t1 = mem64[stack + frame.len_s]
                mem64[t0 + DmaBufRec.len_bytes] = t1
                mem64[t0 + DmaBufRec.pages_pa_va] = pva
                t1 = mem64[pva + st_p * 8]
                mem64[t0 + DmaBufRec.first_pa] = t1

                addr @a0, dev_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                // Allocate OBJ_DMABUF handle in caller's table (outside dev_lock!)
                a0 = typ.OBJ_DMABUF
                a1 = mem64[stack + frame.slot_s]
                movi @a2, typ.RIGHT_ALL
                invoke core.core_handle_alloc_cur
                goto .done

            .rel_err:
                addr @a0, dev_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                a0 := vidx
                invoke core.core_vmo_ref_dec
                r0 = 0
                r1 = mem64[stack + frame.slot_s]
            .done:
            end
            ret
        end

    // dev_sys_dmabuf_sync(arg0=dma_h, arg1=off, arg2=len, arg3=dir, cpu) -> (ret0=0, ret1=err)
    align 4
    contract dev_sys_dmabuf_sync
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_sys_dmabuf_sync:
        do
            let in_dh @ abi.arg0, in_off @ abi.arg1, in_len @ abi.arg2, in_dir @ abi.arg3
            let off @ abi.s0, len @ abi.s1, dir @ abi.s2, rec @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(res_s: u64, didx_s: u64), align 16
                off = in_off
                len = in_len
                dir = in_dir

                a0 := in_dh
                a1 = typ.OBJ_DMABUF
                a2 = 0
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.didx_s] = r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                rec = mem64[stack + frame.didx_s]
                rec <<= 6
                addr @t0, dmabufs_pool
                rec += t0
                t0:32 = mem32[rec + DmaBufRec.quarantined]
                if t0:32 ~= 0 then
                    t0 = err.ERR_DEVICE_LOST
                    mem64[stack + frame.res_s] = t0
                    goto .rel
                end
                t0 = mem64[rec + DmaBufRec.len_bytes]
                if off >u t0 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.res_s] = t0
                    goto .rel
                end
                t0 -= off
                if len >u t0 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.res_s] = t0
                    goto .rel
                end

                // Sync each backing page covered by [off, off+len) via L1 dma_cache_sync!
                t1 = 0                                  // done bytes
                while t1 <u len do
                    a0 = off
                    a0 += t1
                    a1 = a0
                    a1 >>= typ.PAGE_SHIFT               // rel page idx
                    a0 &= typ.PAGE_OFFSET_MASK          // offset in page
                    a2 = typ.PAGE_SIZE
                    a2 -= a0
                    t0 = len
                    t0 -= t1
                    if t0 <u a2 then
                        a2 := t0
                    end
                    t0 = mem64[rec + DmaBufRec.start_page]
                    t0 += a1
                    a1 = mem64[rec + DmaBufRec.pages_pa_va]
                    t0 = mem64[a1 + t0 * 8]
                    movi @a1, typ.GROUDON_HHDM_BASE
                    t0 += a1
                    t0 += a0                            // HHDM VA of slice
                    a0 := t0
                    a1 := a2
                    a2 := dir
                    t1 += a1
                    invoke mmio.dma_cache_sync
                end
                t0 = err.OK
                mem64[stack + frame.res_s] = t0

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 = 0
                r1 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // dev_sys_open(arg0=dev_kind, arg1=flags, cpu) -> (ret0=dev_h, ret1=err)
    align 4
    contract dev_sys_open
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    dev_sys_open:
        do
            let in_k @ abi.arg0, in_f @ abi.arg1
            let dk @ abi.s0, flg @ abi.s1, pidx @ abi.s2, sidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                dk = in_k
                flg = in_f
                invoke core.core_cur_proc_job_idx
                pidx := r0
                // Confinement: only PID 1 (overseer) may open raw hardware devices directly!
                if pidx ~= 1 then
                    r0 = 0
                    r1 = err.ERR_ACCESS
                    goto .done
                end

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                // Look up device index by DEV_KIND_*
                a0 = 0
                if dk == devt.DEV_KIND_BLK then
                    addr @t0, dev_blk_idx
                    a0:32 = mem32[t0]
                elseif dk == devt.DEV_KIND_RNG then
                    addr @t0, dev_rng_idx
                    a0:32 = mem32[t0]
                elseif dk == devt.DEV_KIND_NET then
                    addr @t0, dev_net_idx
                    a0:32 = mem32[t0]
                elseif dk == devt.DEV_KIND_DISPLAY then
                    addr @t0, dev_disp_idx
                    a0:32 = mem32[t0]
                elseif dk == devt.DEV_KIND_INPUT then
                    addr @t0, dev_in_idx
                    a0:32 = mem32[t0]
                end

                if a0 == 0 then
                    t0 = err.ERR_NOT_FOUND
                    mem64[stack + frame.err_s] = t0
                    sidx = 0
                    goto .rel
                end

                // Check DevRec status & raw-vs-mounted GFS exclusion for writable raw blk opens
                t0 = a0
                movi @t1, DevRec.SIZE
                t0 *= t1
                addr @t1, devs_pool
                t0 += t1
                t1:32 = mem32[t0 + DevRec.offlined]
                if t1:32 ~= 0 then
                    t1 = err.ERR_DEVICE_LOST
                    mem64[stack + frame.err_s] = t1
                    sidx = 0
                    goto .rel
                end
                if dk == devt.DEV_KIND_BLK then
                    if flg == 1 then                    // flags==1: exclusive raw BlockVolume open
                        t1:32 = mem32[t0 + DevRec.gfs_mounted]
                        if t1:32 ~= 0 then
                            t1 = err.ERR_BUSY
                            mem64[stack + frame.err_s] = t1
                            sidx = 0
                            goto .rel
                        end
                        t1:32 = mem32[t0 + DevRec.raw_open_cnt]
                        t1:32 += 1
                        mem32[t0 + DevRec.raw_open_cnt] = t1:32
                    end
                end

                // Allocate DevSession slot (1..MAX_DEV_SESSIONS-1)
                sidx = 1
                while sidx <u MAX_DEV_SESSIONS do
                    t1 = sidx
                    t1 <<= 5
                    addr @a1, sessions_pool
                    t1 += a1
                    a1:32 = mem32[t1 + DevSession.in_use]
                    if a1:32 == 0 then
                        a1 = 1
                        mem32[t1 + DevSession.in_use] = a1:32
                        mem32[t1 + DevSession.dev_idx] = a0:32
                        mem32[t1 + DevSession.owner_proc] = pidx:32
                        a1 = 0
                        mem32[t1 + DevSession.has_lease] = a1:32
                        a1 = mem64[t0 + DevRec.lease_epoch]
                        mem64[t1 + DevSession.lease_epoch] = a1
                        mem64[t1 + DevSession.flags] = flg
                        a1 = err.OK
                        mem64[stack + frame.err_s] = a1
                        goto .rel
                    end
                    sidx += 1
                end
                t1 = err.ERR_OOM
                mem64[stack + frame.err_s] = t1
                sidx = 0

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                t0 = mem64[stack + frame.err_s]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end
                a0 = typ.OBJ_DEVICE
                a1 := sidx
                movi @a2, typ.RIGHT_ALL
                invoke core.core_handle_alloc_cur
            .done:
            end
            ret
        end

    // dev_sys_query(arg0=dev_h, arg1=out_user_va, cpu) -> (ret0=64, ret1=err)
    align 4
    contract dev_sys_query
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_sys_query:
        do
            let in_dh @ abi.arg0, in_va @ abi.arg1
            let uva @ abi.s0, sidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(info: u8[64]), align 16
                uva = in_va
                a0 := in_dh
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_INSPECT
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                res := r1
                if r1 == err.OK then
                    addr_stack @a1, frame.info
                    a2 = 0
                    t1 = 0
                    while a2 <u 64 do
                        mem64[a1 + a2] = t1
                        a2 += 8
                    end
                    t0:32 = mem32[r0 + DevRec.kind]
                    mem32[a1 + devt.DevInfo.kind] = t0:32
                    t0 = mem64[r0 + DevRec.cap_bytes]
                    mem64[a1 + devt.DevInfo.cap_bytes] = t0
                    t0:32 = mem32[r0 + DevRec.block_bytes]
                    mem32[a1 + devt.DevInfo.block_bytes] = t0:32
                    t0:32 = mem32[r0 + DevRec.aux0]
                    mem32[a1 + devt.DevInfo.aux0] = t0:32
                    t0:32 = mem32[r0 + DevRec.aux1]
                    mem32[a1 + devt.DevInfo.aux1] = t0:32
                    t0:32 = mem32[r0 + DevRec.aux2]
                    mem32[a1 + devt.DevInfo.aux2] = t0:32
                    t0 = mem64[r0 + DevRec.lease_epoch]
                    mem64[a1 + devt.DevInfo.lease_epoch] = t0
                    t0:32 = mem32[r0 + DevRec.vendor_dev]
                    mem32[a1 + devt.DevInfo.vendor_dev] = t0:32
                    t0:32 = mem32[r0 + DevRec.bdf]
                    mem32[a1 + devt.DevInfo.bdf] = t0:32
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end
                a0 := uva
                addr_stack @a1, frame.info
                a2 = devt.DevInfo.SIZE
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                else
                    r0 = devt.DevInfo.SIZE
                    r1 = err.OK
                end
            .done:
            end
            ret
        end

    // dev_sys_control(arg0=dev_h, arg1=op, arg2=arg0, arg3=arg1, cpu) -> (ret0=val, ret1=err)
    align 4
    contract dev_sys_control
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1440
        stack_net 0
    end
    dev_sys_control:
        do
            let in_dh @ abi.arg0, in_op @ abi.arg1, in_a0 @ abi.arg2, in_a1 @ abi.arg3
            let op @ abi.s0, ca0 @ abi.s1, ca1 @ abi.s2, sidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(res_v: u64, res_e: u64, dr_s: u64, aux_s: u64, tmp: u8[768]), align 16
                op = in_op
                ca0 = in_a0
                ca1 = in_a1
                t0 = 0
                mem64[stack + frame.res_v] = t0
                mem64[stack + frame.aux_s] = t0

                a0 := in_dh
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_CONTROL
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                // K2 confinement: GFS admin (0x10..0x13) and fault-injection (0x80+) ops are PID-1-only!
                if op >=u devt.DEV_OP_GFS_FORMAT then
                    invoke core.core_cur_proc_job_idx
                    if r0 ~= 1 then
                        r0 = 0
                        r1 = err.ERR_ACCESS
                        goto .done
                    end
                end

                // Pre-resolve VmObj handle BEFORE taking dev_lock(2) (strict lock order: core(1) < dev(2)!)
                if op == devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    a0 := ca0
                    a1 = typ.OBJ_VMOBJ
                    a2 = typ.RIGHT_READ
                    invoke core.core_handle_resolve_cur
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    mem64[stack + frame.aux_s] = r0
                    a0 := r0
                    invoke core.core_vmo_ref_inc
                    invoke core.core_cur_proc_job_idx
                    ca1 := r0                           // capture importing proc idx (unused for IMPORT_BACKING)
                end

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t1 := r0                                // DevRec*
                mem64[stack + frame.dr_s] = t1

                // K2 device-kind gate: ensure op matches target DevRec.kind!
                if op == 0 then
                    t0 = err.ERR_UNSUPPORTED
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                a0:32 = mem32[t1 + DevRec.kind]
                a1 = 0
                if op <=u devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    a1 = devt.DEV_KIND_DISPLAY
                elseif op == devt.DEV_OP_INPUT_SNAPSHOT then
                    a1 = devt.DEV_KIND_INPUT
                elseif op == devt.DEV_OP_INPUT_READ then
                    a1 = devt.DEV_KIND_INPUT
                elseif op == devt.DEV_OP_RNG_READ then
                    a1 = devt.DEV_KIND_RNG
                elseif op == devt.DEV_OP_NET_MAC then
                    a1 = devt.DEV_KIND_NET
                elseif op >=u devt.DEV_OP_GFS_FORMAT then
                    if op <=u devt.DEV_OP_GFS_UNMOUNT then
                        a1 = devt.DEV_KIND_BLK
                    end
                end
                if a1 ~= 0 then
                    if a0 ~= a1 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                end

                t0 = err.ERR_UNSUPPORTED
                mem64[stack + frame.res_e] = t0
                if op == devt.DEV_OP_RNG_READ then
                    // ca0 = out_user_va, ca1 = len (1..64)
                    if ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    if ca1 >u 64 then
                        ca1 = 64
                    end
                    a0 := t1
                    a1 := ca1
                    invoke virtio_rng_read_locked
                    mem64[stack + frame.res_v] = r0
                    mem64[stack + frame.res_e] = r1
                    if r1 == err.OK then
                        t1 = mem64[stack + frame.dr_s]
                        t0 = mem64[t1 + DevRec.scratch_va]
                        addr_stack @a1, frame.tmp
                        a2 = 0
                        while a2 <u ca1 do
                            a0 = mem8[t0 + a2]
                            mem8[a1 + a2] = a0
                            a2 += 1
                        end
                    end
                elseif op == devt.DEV_OP_FI_WEDGE then
                    // B5 fault-injection: ca0 = 0(off) / 1(slow) / 2(permanent)
                    mem32[t1 + DevRec.wedge_mode] = ca0:32
                    if ca0 == 0 then
                        mem32[t1 + DevRec.offlined] = ca0:32
                    end
                    t0 = err.OK
                    mem64[stack + frame.res_e] = t0
                elseif op == devt.DEV_OP_NET_MAC then
                    t0:32 = mem32[t1 + DevRec.aux2]
                    t0 <<= 32
                    a0:32 = mem32[t1 + DevRec.aux1]
                    t0 |= a0
                    mem64[stack + frame.res_v] = t0
                    t0 = err.OK
                    mem64[stack + frame.res_e] = t0
                elseif op == devt.DEV_OP_GFS_FORMAT then
                    a0 := t1
                    invoke gfs_format_locked
                    mem64[stack + frame.res_e] = r0
                elseif op == devt.DEV_OP_GFS_UNMOUNT then
                    t0 = 0
                    mem32[t1 + DevRec.gfs_mounted] = t0:32
                    addr @a0, gfs_vol_dr
                    mem64[a0] = t0
                    t0 = err.OK
                    mem64[stack + frame.res_e] = t0
                elseif op == devt.DEV_OP_FI_GFS_CUT then
                    mem32[t1 + DevRec.fi_gfs_cut] = ca0:32
                    t0 = err.OK
                    mem64[stack + frame.res_e] = t0
                elseif op == devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    a0 = mem64[stack + frame.aux_s]     // vmo_idx
                    invoke disp_import_backing_locked
                    mem64[stack + frame.res_v] = r0
                    mem64[stack + frame.res_e] = r1
                    if r1 == err.OK then
                        // Record owning process for DispBacking teardown on proc exit!
                        a0 = mem64[stack + frame.res_v]
                        t0 = 0
                        while t0 <u MAX_DISP_BACKINGS do
                            t1 = t0
                            t1 <<= 5
                            addr @a1, disp_backings
                            t1 += a1
                            a1 = mem64[t1 + DispBacking.backing_id]
                            if a1 == a0 then
                                addr @t1, disp_backing_own
                                mem32[t1 + t0 * 4] = ca1:32
                                break
                            end
                            t0 += 1
                        end
                    end
                elseif op <=u devt.DEV_OP_MODESET_COMMIT then
                    // MODESET_TEST (1) & MODESET_COMMIT (2): ca0 = (w<<32)|h, ca1 = fmt (1..2)
                    // Supports dynamic resolution up to DISP_MAX_PAGES (1022 pages, e.g. 1024x768 or 1280x800)!
                    a0 = ca0
                    a0 >>= 32
                    a1 = ca0
                    movi @t0, 0xffffffff
                    a1 &= t0
                    t0 = err.OK
                    if a0 == 0 then
                        t0 = err.ERR_INVAL
                    elseif a1 == 0 then
                        t0 = err.ERR_INVAL
                    elseif ca1 == 0 then
                        t0 = err.ERR_INVAL
                    elseif ca1 >u 2 then
                        t0 = err.ERR_UNSUPPORTED
                    else
                        movi @t1, 7680
                        if a0 >u t1 then
                            t0 = err.ERR_RANGE
                        else
                            movi @t1, 4320
                            if a1 >u t1 then
                                t0 = err.ERR_RANGE
                            else
                                t1 = a0
                                t1 &= 1
                                if t1 ~= 0 then
                                    t0 = err.ERR_INVAL          // require even width for 8-byte WC copies
                                else
                                    t1 = a0
                                    t1 *= a1
                                    t1 <<= 2                    // bytes = w * h * 4
                                    movi @a2, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                                    if t1 >u a2 then
                                        t0 = err.ERR_RANGE
                                    end
                                end
                            end
                        end
                    end
                    mem64[stack + frame.res_e] = t0
                    if t0 == err.OK then
                        t0 = mem64[stack + frame.dr_s]
                        t1 = mem64[t0 + DevRec.fb_va]
                        if t1 ~= 0 then
                            // UEFI GOP: firmware mode is fixed; reject dimensions larger than native GOP
                            a2:32 = mem32[t0 + DevRec.block_bytes]
                            if a0 >u a2 then
                                t1 = err.ERR_UNSUPPORTED
                                mem64[stack + frame.res_e] = t1
                            end
                            a2:32 = mem32[t0 + DevRec.aux0]
                            if a1 >u a2 then
                                t1 = err.ERR_UNSUPPORTED
                                mem64[stack + frame.res_e] = t1
                            end
                        elseif op == devt.DEV_OP_MODESET_COMMIT then
                            // VirtIO-GPU: commit new scanout geometry (tearing down old resource if size changed)
                            a2:32 = mem32[t0 + DevRec.block_bytes]
                            if a2:32 ~= a0:32 then
                                goto .gpu_remode
                            end
                            a2:32 = mem32[t0 + DevRec.aux0]
                            if a2:32 ~= a1:32 then
                            .gpu_remode:
                                mem32[t0 + DevRec.block_bytes] = a0:32
                                mem32[t0 + DevRec.aux0] = a1:32
                                t1 = a0
                                t1 <<= 2
                                mem32[t0 + DevRec.aux1] = t1:32
                                t1 *= a1
                                mem64[t0 + DevRec.cap_bytes] = t1
                                // Tear down prior VirtIO-GPU resource 1 if already initialized
                                addr @t1, disp_gpu_inited
                                a2:32 = mem32[t1]
                                if a2:32 ~= 0 then
                                    addr @a2, disp_gpu_att_bid
                                    t1 = mem64[a2]
                                    if t1 ~= 0 then
                                        // RESOURCE_DETACH_BACKING (0x0107)
                                        a0 = mem64[stack + frame.dr_s]
                                        a1 = mem64[a0 + DevRec.scratch_va]
                                        a2 = 0
                                        t1 = 0
                                        while a2 <u 64 do
                                            mem64[a1 + a2] = t1
                                            a2 += 8
                                        end
                                        t1 = 0x0107
                                        mem32[a1 + 0] = t1:32
                                        t1 = 1
                                        mem32[a1 + 24] = t1:32
                                        a1 = 32
                                        a2 = 24
                                        invoke virtio_gpu_cmd_locked
                                        t1 = 0
                                        addr @a2, disp_gpu_att_bid
                                        mem64[a2] = t1
                                    end
                                    // RESOURCE_UNREF (0x0102)
                                    a0 = mem64[stack + frame.dr_s]
                                    a1 = mem64[a0 + DevRec.scratch_va]
                                    a2 = 0
                                    t1 = 0
                                    while a2 <u 64 do
                                        mem64[a1 + a2] = t1
                                        a2 += 8
                                    end
                                    t1 = 0x0102
                                    mem32[a1 + 0] = t1:32
                                    t1 = 1
                                    mem32[a1 + 24] = t1:32
                                    a1 = 32
                                    a2 = 24
                                    invoke virtio_gpu_cmd_locked
                                    t1 = 0
                                    addr @a2, disp_gpu_inited
                                    mem32[a2] = t1:32
                                end
                            end
                        end
                    end
                elseif op == devt.DEV_OP_FI_INPUT_SAT then
                    // B1: saturate input ring, latch HID key bit in authoritative bitmap & post IN_OVERFLOW_RESET!
                    a0 := ca0                           // hid_key_usage (0..223)
                    a1 := ca1                           // dropped_count
                    invoke input_inject_sat_locked
                    mem64[stack + frame.res_v] = r0     // new overflow epoch
                    t0 = err.OK
                    mem64[stack + frame.res_e] = t0
                elseif op == devt.DEV_OP_INPUT_SNAPSHOT then
                    // Copy 48B InputOverflowSnapshot into stack frame.tmp; ack happens ONLY after copy_to_user == OK!
                    addr_stack @a0, frame.tmp
                    a1 = 0                              // peek only; defer ack until post-copyout!
                    invoke input_build_snapshot_locked
                    mem64[stack + frame.res_v] = r0
                    t0 = err.OK
                    mem64[stack + frame.res_e] = t0
                elseif op == devt.DEV_OP_INPUT_READ then
                    // Single lease-holder consumer: require active lease on DEV_KIND_INPUT session!
                    t0 = sidx
                    t0 <<= 5                            // DevSession.SIZE = 32
                    addr @a0, sessions_pool
                    t0 += a0
                    a0:32 = mem32[t0 + DevSession.has_lease]
                    if a0:32 == 0 then
                        t0 = err.ERR_ACCESS
                        mem64[stack + frame.res_e] = t0
                    elseif ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        // Opportunistically poll input hardware before draining so latency is minimal!
                        invoke dev_poll_input_locked
                        addr_stack @a0, frame.tmp
                        a1 := ca1
                        if a1 >u IN_READ_MAX then
                            a1 = IN_READ_MAX
                        end
                        invoke input_peek_ring_locked
                        mem64[stack + frame.res_v] = r0
                        t0 = err.OK
                        mem64[stack + frame.res_e] = t0
                    end
                elseif op <=u devt.DEV_OP_GFS_REMOUNT then
                    if op >=u devt.DEV_OP_GFS_MOUNT then
                        a0 := t1
                        a1 := op
                        a1 -= devt.DEV_OP_GFS_MOUNT     // 0=mount, 1=remount
                        invoke gfs_mount_or_remount_locked
                        mem64[stack + frame.res_v] = r0
                        mem64[stack + frame.res_e] = r1
                    end
                end

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                r1 = mem64[stack + frame.res_e]
                if op == devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    // On dedup hit (ERR_EXISTS) or error, release our speculative VmObj ref outside dev_lock!
                    t0 = err.ERR_EXISTS
                    if r1 == t0 then
                        a0 = mem64[stack + frame.aux_s]
                        invoke core.core_vmo_ref_dec
                        r1 = err.OK
                        mem64[stack + frame.res_e] = r1
                    elseif r1 ~= err.OK then
                        a0 = mem64[stack + frame.aux_s]
                        invoke core.core_vmo_ref_dec
                        r0 = 0
                        r1 = mem64[stack + frame.res_e]
                        goto .done
                    end
                end
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if op == devt.DEV_OP_RNG_READ then
                    a0 := ca0
                    addr_stack @a1, frame.tmp
                    a2 := ca1
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                elseif op == devt.DEV_OP_INPUT_SNAPSHOT then
                    a0 := ca0
                    addr_stack @a1, frame.tmp
                    a2 = devt.InputOverflowSnapshot.SIZE
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    // Post-copyout ack: clear in_paused/in_ovf_pending ONLY after user buffer received snapshot!
                    t0 = mem64[stack + frame.res_v]
                    if ca1 == t0 then
                        if t0 ~= 0 then
                            addr @a0, dev_lock
                            a1 = lt.LOCK_RANK_PROC
                            invoke lck.lock_take
                            saved := r0
                            a0 := ca1
                            invoke input_ack_snapshot_locked
                            addr @a0, dev_lock
                            a1 := saved
                            a2 = lt.LOCK_RANK_PROC
                            invoke lck.lock_release
                        end
                    end
                elseif op == devt.DEV_OP_INPUT_READ then
                    a2 = mem64[stack + frame.res_v]
                    if a2 ~= 0 then
                        t0 = devt.InputEvent.SIZE
                        a2 *= t0
                        a0 := ca0
                        addr_stack @a1, frame.tmp
                        invoke uacc.copy_to_user
                        if r0 ~= err.OK then
                            r1 := r0
                            r0 = 0
                            goto .done
                        end
                        // Advance tail ONLY after copy_to_user succeeded (zero lost events on EFAULT!)
                        addr @a0, dev_lock
                        a1 = lt.LOCK_RANK_PROC
                        invoke lck.lock_take
                        saved := r0
                        a0 = mem64[stack + frame.res_v]
                        invoke input_advance_tail_locked
                        addr @a0, dev_lock
                        a1 := saved
                        a2 = lt.LOCK_RANK_PROC
                        invoke lck.lock_release
                    end
                elseif op == devt.DEV_OP_GFS_MOUNT then
                    // Allocate root OBJ_DIR handle outside dev_lock!
                    a0 = typ.OBJ_DIR
                    a1 = mem64[stack + frame.res_v]     // gfs_handle_idx
                    movi @a2, typ.RIGHT_ALL
                    invoke core.core_handle_alloc_cur
                    goto .done
                end
                r0 = mem64[stack + frame.res_v]
                r1 = err.OK
            .done:
            end
            ret
        end

    // dev_sys_lease_acquire(arg0=dev_h, arg1=flags, cpu) -> (ret0=epoch, ret1=err)
    align 4
    contract dev_sys_lease_acquire
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    dev_sys_lease_acquire:
        do
            let in_dh @ abi.arg0
            let sidx @ abi.s0, saved @ abi.s1, ep @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                a0 := in_dh
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_CONTROL
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                res := r1
                ep = 0
                if r1 == err.OK then
                    ep = mem64[r0 + DevRec.lease_epoch]
                    ep += 1
                    mem64[r0 + DevRec.lease_epoch] = ep
                    t0 = sidx
                    t0 <<= 5
                    addr @t1, sessions_pool
                    t0 += t1
                    t1 = 1
                    mem32[t0 + DevSession.has_lease] = t1:32
                    mem64[t0 + DevSession.lease_epoch] = ep
                    t1:32 = mem32[r0 + DevRec.kind]
                    if t1:32 == devt.DEV_KIND_INPUT then
                        addr @t1, in_lease_sidx
                        mem32[t1] = sidx:32
                    end
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 := ep
                r1 := res
            .done:
            end
            ret
        end

    // dev_sys_lease_revoke(arg0=dev_h, arg1=flags, cpu) -> (ret0=new_epoch, ret1=err)
    align 4
    contract dev_sys_lease_revoke
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    dev_sys_lease_revoke:
        do
            let in_dh @ abi.arg0
            let sidx @ abi.s0, saved @ abi.s1, ep @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                a0 := in_dh
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_CONTROL
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                t0 = sidx
                t0 <<= 5
                addr @t1, sessions_pool
                t0 += t1
                t1:32 = mem32[t0 + DevSession.in_use]
                if t1:32 == 0 then
                    ep = 0
                    res = err.ERR_BAD_HANDLE
                else
                    t1:32 = mem32[t0 + DevSession.dev_idx]
                    movi @a0, DevRec.SIZE
                    t1 *= a0
                    addr @a0, devs_pool
                    t1 += a0
                    ep = mem64[t1 + DevRec.lease_epoch]
                    ep += 1
                    mem64[t1 + DevRec.lease_epoch] = ep
                    a0:32 = mem32[t1 + DevRec.kind]
                    if a0:32 == devt.DEV_KIND_INPUT then
                        addr @a0, in_lease_sidx
                        t0 = 0
                        mem32[a0] = t0:32
                    end
                    res = err.OK
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 := ep
                r1 := res
            .done:
            end
            ret
        end

    // ---- SYS_PORT_SUBMIT_BATCH (0x33) — Mediated Async I/O Batch Submission ----
    // dev_sys_port_submit_batch(arg0=port_h, arg1=entries_va, arg2=count, arg3=flags, cpu) -> (ret0=accepted, ret1=err)
    align 4
    contract dev_sys_port_submit_batch
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1760
        stack_net 0
    end
    dev_sys_port_submit_batch:
        do
            let in_ph @ abi.arg0, in_va @ abi.arg1, in_cnt @ abi.arg2, in_flg @ abi.arg3
            let pt_i @ abi.s0, uva @ abi.s1, cnt @ abi.s2, acc @ abi.s3, sidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cnt >u 16 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ent: u8[64], ev: u8[64], sq_info: u64[3], bat: u8[512], dma_i: u64, rid_s: u64, saved: u64, io_e: u64, rmode: u64, f_tgt: u64, f_buf: u64, bn: u64), align 16
                uva = in_va
                cnt = in_cnt
                acc = 0
                t0 = 0
                mem64[stack + frame.rmode] = t0

                a0 := in_ph
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WRITE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_i := r0

                // Mapped SQ Ring Doorbell Mode (Spec 05 §5.2): entries_va == 0 && count == 0!
                if cnt == 0 then
                    if uva ~= 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    a0 := pt_i
                    addr_stack @a1, frame.sq_info
                    invoke core.core_port_sq_begin
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    if r0 == 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    cnt := r0
                    t0 = 1
                    mem64[stack + frame.rmode] = t0
                end

                while acc <u cnt do
                    // Fast batched VirtIO-Blk READ path in SQ Ring Doorbell Mode (up to 16 ops per 1 MMIO kick!)
                    t0 = mem64[stack + frame.rmode]
                    if t0 ~= 0 then
                        a0 = cnt
                        a0 -= acc
                        if a0 >=u 2 then
                            if a0 >u 16 then
                                a0 = 16
                            end
                            mem64[stack + frame.bn] = a0
                            // Snapshot up to 16 consecutive single-page IO_OP_READs targeting same Device & DmaBuf!
                            a1 = 0
                            while a1 <u a0 do
                                // Compute slot VA = sq_page0_va + 128 + (((sq_tail + acc + a1) & sq_mask) << 6)
                                addr_stack @t0, frame.sq_info
                                a2 = mem64[t0 + 8]      // sq_tail
                                a2 += acc
                                a2 += a1
                                a3 = mem64[t0 + 16]     // sq_mask
                                a2 &= a3
                                a2 <<= 6
                                a2 += ipc.PortRingHeader.SIZE
                                a3 = mem64[t0 + 0]      // sq_page0_va
                                a2 += a3
                                // Snapshot 64B entry into frame.ent (TOCTOU-safe!)
                                addr_stack @a3, frame.ent
                                t0 = 0
                                while t0 <u 64 do
                                    t1 = mem64[a2 + t0]
                                    mem64[a3 + t0] = t1
                                    t0 += 8
                                end
                                t0 = mem16[a3 + ipc.IoSubmitEntry.opcode]
                                if t0 ~= ipc.IO_OP_READ then
                                    break
                                end
                                t0 = mem16[a3 + ipc.IoSubmitEntry.flags]
                                if t0 ~= 0 then
                                    break
                                end
                                t0 = mem64[a3 + ipc.IoSubmitEntry.len]
                                if t0 == 0 then
                                    break
                                end
                                movi @a4, typ.PAGE_SIZE
                                if t0 >u a4 then
                                    break
                                end
                                t1 = mem64[a3 + ipc.IoSubmitEntry.target_off]
                                t1 |= t0
                                t1 &= 511
                                if t1 ~= 0 then
                                    break
                                end
                                t1 = mem64[a3 + ipc.IoSubmitEntry.buf_off]
                                t1 &= typ.PAGE_OFFSET_MASK
                                t1 += t0
                                if t1 >u a4 then
                                    break
                                end
                                if a1 == 0 then
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.target]
                                    mem64[stack + frame.f_tgt] = t1
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.buf_handle]
                                    mem64[stack + frame.f_buf] = t1
                                else
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.target]
                                    a4 = mem64[stack + frame.f_tgt]
                                    if t1 ~= a4 then
                                        break
                                    end
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.buf_handle]
                                    a4 = mem64[stack + frame.f_buf]
                                    if t1 ~= a4 then
                                        break
                                    end
                                end
                                // Pack into 32B frame.bat[a1]
                                addr_stack @a4, frame.bat
                                a5 = a1
                                a5 <<= 5
                                a4 += a5
                                t1 = mem64[a3 + ipc.IoSubmitEntry.user_key]
                                mem64[a4 + 0x00] = t1
                                t1 = mem64[a3 + ipc.IoSubmitEntry.req_id]
                                mem64[a4 + 0x08] = t1
                                t1 = mem64[a3 + ipc.IoSubmitEntry.target_off]
                                mem64[a4 + 0x10] = t1
                                t1 = t0                 // len (<= 4096)
                                t1 <<= 48
                                a5 = mem64[a3 + ipc.IoSubmitEntry.buf_off]
                                t1 |= a5
                                mem64[a4 + 0x18] = t1
                                a1 += 1
                            end
                            if a1 >=u 2 then
                                mem64[stack + frame.bn] = a1
                                // Resolve Device & DmaBuf handles ONCE for entire batch!
                                a0 = mem64[stack + frame.f_tgt]
                                a1 = typ.OBJ_DEVICE
                                a2 = typ.RIGHT_READ
                                invoke core.core_handle_resolve_cur
                                if r1 ~= err.OK then
                                    goto .single_ent
                                end
                                sidx := r0
                                a0 = mem64[stack + frame.f_buf]
                                a1 = typ.OBJ_DMABUF
                                a2 = 0
                                invoke core.core_handle_resolve_cur
                                if r1 ~= err.OK then
                                    goto .single_ent
                                end
                                mem64[stack + frame.dma_i] = r0
                                // Reserve bn CQ credits upfront!
                                a0 := pt_i
                                a1 = mem64[stack + frame.bn]
                                a2 = 1
                                invoke core.core_port_reserve_credits
                                if r1 ~= err.OK then
                                    goto .single_ent
                                end
                                // Execute batched VirtIO-Blk Q0 kick under dev_lock(2)!
                                addr @a0, dev_lock
                                a1 = lt.LOCK_RANK_PROC
                                invoke lck.lock_take
                                mem64[stack + frame.saved] = r0

                                a0 := sidx
                                invoke dev_resolve_session_locked
                                if r1 ~= err.OK then
                                    t1 := r1
                                    a1 = 0
                                    a2 = mem64[stack + frame.bn]
                                    while a1 <u a2 do
                                        addr_stack @a3, frame.bat
                                        a4 = a1
                                        a4 <<= 5
                                        a3 += a4
                                        mem64[a3 + 0x18] = t1
                                        a1 += 1
                                    end
                                else
                                    a0 := r0
                                    addr_stack @a1, frame.bat
                                    a2 = mem64[stack + frame.bn]
                                    a3 = mem64[stack + frame.dma_i]
                                    invoke virtio_blk_read_batch_locked
                                end

                                addr @a0, dev_lock
                                a1 = mem64[stack + frame.saved]
                                a2 = lt.LOCK_RANK_PROC
                                invoke lck.lock_release

                                // Post all bn completions directly into mapped CQ ring!
                                a4 = 0
                                a5 = mem64[stack + frame.bn]
                                while a4 <u a5 do
                                    mem64[stack + frame.rid_s] = a4
                                    addr_stack @a1, frame.ev
                                    a2 = 0
                                    t1 = 0
                                    while a2 <u 64 do
                                        mem64[a1 + a2] = t1
                                        a2 += 8
                                    end
                                    addr_stack @t0, frame.bat
                                    a2 = a4
                                    a2 <<= 5
                                    t0 += a2
                                    t1 = mem64[t0 + 0x00]
                                    mem64[a1 + ipc.PortEvent.user_key] = t1
                                    t1 = mem64[t0 + 0x08]
                                    mem64[a1 + ipc.PortEvent.req_id] = t1
                                    t1 = ipc.PORT_EV_COMPLETE
                                    mem16[a1 + ipc.PortEvent.kind] = t1
                                    t1 = mem64[t0 + 0x18]
                                    mem32[a1 + ipc.PortEvent.status] = t1:32
                                    if t1 == err.OK then
                                        t1 = mem64[t0 + 0x10]
                                        mem64[a1 + ipc.PortEvent.result0] = t1
                                    end
                                    a0 := pt_i
                                    a2 = 1
                                    invoke core.core_port_post_reserved_ev
                                    a4 = mem64[stack + frame.rid_s]
                                    a4 += 1
                                    a5 = mem64[stack + frame.bn]
                                end
                                a4 = mem64[stack + frame.bn]
                                acc += a4
                                goto .batch_loop_tail
                            end
                        end
                    end

                .single_ent:
                    // 1. Snapshot 64B IoSubmitEntry from SQ ring page (ring_mode) or user VA (syscall batch)
                    t0 = mem64[stack + frame.rmode]
                    if t0 ~= 0 then
                        addr_stack @t0, frame.sq_info
                        a0 = mem64[t0 + 8]              // sq_tail
                        a0 += acc
                        a1 = mem64[t0 + 16]             // sq_mask
                        a0 &= a1
                        a0 <<= 6
                        a0 += ipc.PortRingHeader.SIZE
                        a1 = mem64[t0 + 0]              // sq_page0_va
                        a0 += a1
                        addr_stack @a1, frame.ent
                        t0 = 0
                        while t0 <u 64 do
                            t1 = mem64[a0 + t0]
                            mem64[a1 + t0] = t1
                            t0 += 8
                        end
                    else
                        addr_stack @a0, frame.ent
                        a1 = acc
                        a1 <<= 6
                        a1 += uva
                        a2 = ipc.IoSubmitEntry.SIZE
                        invoke uacc.copy_from_user
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                    end

                    // 2. Resolve target Device handle
                    addr_stack @t0, frame.ent
                    a0 = mem64[t0 + ipc.IoSubmitEntry.target]
                    a1 = typ.OBJ_DEVICE
                    a2 = 0
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    if t1 == ipc.IO_OP_READ then
                        a2 = typ.RIGHT_READ
                    elseif t1 == ipc.IO_OP_WRITE then
                        a2 = typ.RIGHT_WRITE
                    elseif t1 == ipc.IO_OP_FLUSH then
                        movi @a2, typ.RIGHT_FLUSH
                    elseif t1 == ipc.IO_OP_DISCARD then
                        a2 = typ.RIGHT_WRITE
                    elseif t1 == ipc.IO_OP_PRESENT then
                        a2 = typ.RIGHT_WRITE
                    elseif t1 == ipc.IO_OP_NET_TX then
                        a2 = typ.RIGHT_WRITE
                    elseif t1 == ipc.IO_OP_NET_RX then
                        a2 = typ.RIGHT_READ
                    else
                        r0 = err.ERR_UNSUPPORTED
                        goto .batch_err
                    end
                    invoke core.core_handle_resolve_cur
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .batch_err
                    end
                    sidx := r0

                    // Fast route for IO_OP_PRESENT / IO_OP_NET_TX / IO_OP_NET_RX!
                    addr_stack @t0, frame.ent
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    if t1 == ipc.IO_OP_PRESENT then
                        a0 := pt_i
                        a1 := sidx
                        addr_stack @a2, frame.ent
                        invoke disp_submit_present
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                        goto .next_ent
                    elseif t1 == ipc.IO_OP_NET_TX then
                        a0 := pt_i
                        a1 := sidx
                        addr_stack @a2, frame.ent
                        invoke net_submit_op
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                        goto .next_ent
                    elseif t1 == ipc.IO_OP_NET_RX then
                        a0 := pt_i
                        a1 := sidx
                        addr_stack @a2, frame.ent
                        invoke net_submit_op
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                        goto .next_ent
                    end

                    // 3. Resolve DmaBuf handle if READ or WRITE
                    addr_stack @t0, frame.ent
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    a0 = 0
                    mem64[stack + frame.dma_i] = a0
                    if t1 == ipc.IO_OP_READ then
                        a0 = mem64[t0 + ipc.IoSubmitEntry.buf_handle]
                        a1 = typ.OBJ_DMABUF
                        a2 = 0
                        invoke core.core_handle_resolve_cur
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .batch_err
                        end
                        mem64[stack + frame.dma_i] = r0
                    elseif t1 == ipc.IO_OP_WRITE then
                        a0 = mem64[t0 + ipc.IoSubmitEntry.buf_handle]
                        a1 = typ.OBJ_DMABUF
                        a2 = 0
                        invoke core.core_handle_resolve_cur
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .batch_err
                        end
                        mem64[stack + frame.dma_i] = r0
                    end

                    // 4. Reserve 1 CQ credit upfront on Port (ERR_AGAIN if full!)
                    addr_stack @t0, frame.ent
                    a0 := pt_i
                    a1 = 1
                    a2 = mem64[t0 + ipc.IoSubmitEntry.req_id]
                    invoke core.core_port_reserve_credits
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .batch_err
                    end
                    mem64[stack + frame.rid_s] = r0

                    // 5. Execute mediated BlockVolume I/O under dev_lock!
                    addr @a0, dev_lock
                    a1 = lt.LOCK_RANK_PROC
                    invoke lck.lock_take
                    mem64[stack + frame.saved] = r0

                    a0 := sidx
                    invoke dev_resolve_session_locked
                    if r1 ~= err.OK then
                        mem64[stack + frame.io_e] = r1
                        goto .post_ev
                    end
                    a0 := r0                            // DevRec*

                    addr_stack @t0, frame.ent
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    if t1 == ipc.IO_OP_FLUSH then
                        a1 = VIRTIO_BLK_T_FLUSH
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke virtio_blk_rw_locked
                        mem64[stack + frame.io_e] = r0
                    else
                        // Validate sector alignment (512B), volume bounds, DmaBuf bounds & direction!
                        a2 = mem64[t0 + ipc.IoSubmitEntry.target_off]
                        a5 = mem64[t0 + ipc.IoSubmitEntry.len]
                        a3 = a2
                        a3 |= a5
                        a3 &= 511
                        if a3 ~= 0 then
                            a1 = err.ERR_INVAL
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end
                        if a5 == 0 then
                            a1 = err.ERR_INVAL
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end
                        a3 = mem64[a0 + DevRec.cap_bytes]
                        if a2 >u a3 then
                            a1 = err.ERR_RANGE
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end
                        a3 -= a2
                        if a5 >u a3 then
                            a1 = err.ERR_RANGE
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end

                        a3 = mem64[stack + frame.dma_i]
                        a3 <<= 6
                        addr @a4, dmabufs_pool
                        a3 += a4
                        a4:32 = mem32[a3 + DmaBufRec.quarantined]
                        if a4:32 ~= 0 then
                            a1 = err.ERR_DEVICE_LOST
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end
                        a4 = mem64[t0 + ipc.IoSubmitEntry.buf_off]
                        r1 = mem64[a3 + DmaBufRec.len_bytes]
                        if a4 >u r1 then
                            a1 = err.ERR_RANGE
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end
                        r1 -= a4
                        if a5 >u r1 then
                            a1 = err.ERR_RANGE
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end
                        // Check DMA direction matches op (READ needs FROM_DEV, WRITE needs TO_DEV!)
                        t0:32 = mem32[a3 + DmaBufRec.dir]
                        if t1 == ipc.IO_OP_READ then
                            t0 &= devt.DMA_DIR_FROM_DEV
                            a1 = VIRTIO_BLK_T_IN
                        else
                            t0 &= devt.DMA_DIR_TO_DEV
                            a1 = VIRTIO_BLK_T_OUT
                        end
                        if t0 == 0 then
                            a1 = err.ERR_ACCESS
                            mem64[stack + frame.io_e] = a1
                            goto .post_ev
                        end

                        // Compute PA array pointer starting at start_page + (buf_off >> 12)
                        t1 = mem64[a3 + DmaBufRec.start_page]
                        t0 = a4
                        t0 >>= typ.PAGE_SHIFT
                        t1 += t0
                        t1 <<= 3
                        t0 = mem64[a3 + DmaBufRec.pages_pa_va]
                        a3 = t0
                        a3 += t1
                        a4 &= typ.PAGE_OFFSET_MASK
                        addr_stack @t0, frame.ent
                        a2 = mem64[t0 + ipc.IoSubmitEntry.target_off]
                        a2 >>= 9                        // byte offset -> 512B sector LBA
                        invoke virtio_blk_rw_locked
                        mem64[stack + frame.io_e] = r0

                        // If WRITE + BLOCK_F_FUA succeeded, follow with synchronous FLUSH!
                        if r0 == err.OK then
                            addr_stack @t0, frame.ent
                            t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                            if t1 == ipc.IO_OP_WRITE then
                                t1 = mem16[t0 + ipc.IoSubmitEntry.flags]
                                t1 &= devt.BLOCK_F_FUA
                                if t1 ~= 0 then
                                    a0 := sidx
                                    invoke dev_resolve_session_locked
                                    a0 := r0
                                    a1 = VIRTIO_BLK_T_FLUSH
                                    a2 = 0
                                    a3 = 0
                                    a4 = 0
                                    a5 = 0
                                    invoke virtio_blk_rw_locked
                                    mem64[stack + frame.io_e] = r0
                                end
                            end
                        end
                    end

                .post_ev:
                    addr @a0, dev_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_PROC
                    invoke lck.lock_release

                    // Build 64B PORT_EV_COMPLETE and post into Port consuming our reserved credit!
                    addr_stack @a1, frame.ev
                    a2 = 0
                    t1 = 0
                    while a2 <u 64 do
                        mem64[a1 + a2] = t1
                        a2 += 8
                    end
                    addr_stack @t0, frame.ent
                    t1 = mem64[t0 + ipc.IoSubmitEntry.user_key]
                    mem64[a1 + ipc.PortEvent.user_key] = t1
                    t1 = mem64[stack + frame.rid_s]
                    mem64[a1 + ipc.PortEvent.req_id] = t1
                    t1 = ipc.PORT_EV_COMPLETE
                    mem16[a1 + ipc.PortEvent.kind] = t1
                    t1 = mem64[stack + frame.io_e]
                    mem32[a1 + ipc.PortEvent.status] = t1:32
                    if t1 == err.OK then
                        t1 = mem64[t0 + ipc.IoSubmitEntry.len]
                        mem64[a1 + ipc.PortEvent.result0] = t1
                        t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                        if t1 == ipc.IO_OP_FLUSH then
                            t1 = devt.BLOCK_CQ_MEDIA
                            mem64[a1 + ipc.PortEvent.result1] = t1
                        else
                            t1 = mem16[t0 + ipc.IoSubmitEntry.flags]
                            t1 &= devt.BLOCK_F_FUA
                            if t1 ~= 0 then
                                t1 = devt.BLOCK_CQ_MEDIA
                                mem64[a1 + ipc.PortEvent.result1] = t1
                            end
                        end
                    end
                    a0 := pt_i
                    a2 = 1                              // consume reserved credit
                    invoke core.core_port_post_reserved_ev
                .next_ent:
                    acc += 1
                .batch_loop_tail:
                end
                r0 := acc
                r1 = err.OK
                goto .sq_finish

            .batch_err:
                if acc ~= 0 then
                    r0 := acc
                    r1 = err.OK
                else
                    r1 := r0
                    r0 = 0
                end
            .sq_finish:
                t0 = mem64[stack + frame.rmode]
                if t0 ~= 0 then
                    mem64[stack + frame.io_e] = r1
                    mem64[stack + frame.rid_s] = r0
                    a0 := pt_i
                    addr_stack @t0, frame.sq_info
                    a1 = mem64[t0 + 8]                  // initial sq_tail
                    a1 += acc                           // ONLY advance by admitted acc!
                    invoke core.core_port_sq_end
                    r0 = mem64[stack + frame.rid_s]
                    r1 = mem64[stack + frame.io_e]
                end
            .done:
            end
            ret
        end

    // ---- Kernel-internal helper for B5 test inspection ----
    align 4
    contract dev_get_last_quarantined_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    dev_get_last_quarantined_pa:
        do
            let r0 @ abi.ret0
            addr @r0, dev_last_quar_pa
            r0 = mem64[r0]
            ret
        end

    // =========================================================================
    // Native GFS Copy-on-Write Transactional Filesystem (0x50..0x58) + B2
    // =========================================================================

    // gfs_page_copy(arg0=dst, arg1=src) — copy 4096 bytes
    align 4
    contract gfs_page_copy
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_page_copy:
        do
            let dst @ abi.arg0, src @ abi.arg1, i @ abi.t0, v @ abi.t1
            i = 0
            movi @v, 4096
            while i <u v do
                v = mem64[src + i]
                mem64[dst + i] = v
                i += 8
                movi @v, 4096
            end
            ret
        end

    // gfs_page_zero(arg0=dst) — zero 4096 bytes
    align 4
    contract gfs_page_zero
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_page_zero:
        do
            let dst @ abi.arg0, lim @ abi.arg1, i @ abi.t0, z @ abi.t1
            i = 0
            z = 0
            movi @lim, 4096
            while i <u lim do
                mem64[dst + i] = z
                i += 8
            end
            ret
        end

    // gfs_blk_io_locked(arg0=dr, arg1=op(0=R,1=W,4=FLUSH), arg2=blk_idx, arg3=buf_pa) -> ret0=err
    align 4
    contract gfs_blk_io_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    gfs_blk_io_locked:
        do
            let dr @ abi.arg0, op @ abi.arg1, blk @ abi.arg2, bpa @ abi.arg3
            let a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, align 16
                if op == VIRTIO_BLK_T_FLUSH then
                    blk = 0
                    bpa = 0
                    a4 = 0
                    a5 = 0
                else
                    blk <<= 3                           // 4 KiB GFS block -> 8 x 512B sectors
                    a4 = 1
                    a4 <<= 63                           // single raw PA mode
                    a5 = devt.GFS_BLOCK_SIZE
                end
                invoke virtio_blk_rw_locked
            end
            ret
        end

    // gfs_ensure_pages_locked(cpu) -> ret0=err — lazily allocates 9 PMM pages for GFS state
    align 4
    contract gfs_ensure_pages_locked
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    gfs_ensure_pages_locked:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1, ti @ abi.s0
            addr @t0, gfs_io_va
            t0 = mem64[t0]
            if t0 ~= 0 then
                r0 = err.OK
                ret
            end
            frame save abi.lr, abi.s0, align 16
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, gfs_io_pa
                mem64[t0] = r0
                movi @t1, typ.GROUDON_HHDM_BASE
                r0 += t1
                addr @t0, gfs_io_va
                mem64[t0] = r0

                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                movi @t1, typ.GROUDON_HHDM_BASE
                r0 += t1
                addr @t0, gfs_root_va
                mem64[t0] = r0

                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                movi @t1, typ.GROUDON_HHDM_BASE
                r0 += t1
                addr @t0, gfs_alloc_va
                mem64[t0] = r0

                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                movi @t1, typ.GROUDON_HHDM_BASE
                r0 += t1
                addr @t0, gfs_pinned_bm_va
                mem64[t0] = r0

                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, gfs_data_pa
                mem64[t0] = r0
                movi @t1, typ.GROUDON_HHDM_BASE
                r0 += t1
                addr @t0, gfs_data_va
                mem64[t0] = r0

                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, gfs_ind_pa
                mem64[t0] = r0
                movi @t1, typ.GROUDON_HHDM_BASE
                r0 += t1
                addr @t0, gfs_ind_va
                mem64[t0] = r0

                // Allocate working (root_va, alloc_va) page pairs for all MAX_GFS_TX slots
                ti = 0
                while ti <u MAX_GFS_TX do
                    a0 = 0
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    movi @t1, typ.GROUDON_HHDM_BASE
                    r0 += t1
                    t0 = ti
                    movi @t1, GfsTxRec.SIZE
                    t0 *= t1
                    addr @t1, gfs_tx_pool
                    t0 += t1
                    mem64[t0 + GfsTxRec.root_va] = r0

                    a0 = 0
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    movi @t1, typ.GROUDON_HHDM_BASE
                    r0 += t1
                    t0 = ti
                    movi @t1, GfsTxRec.SIZE
                    t0 *= t1
                    addr @t1, gfs_tx_pool
                    t0 += t1
                    mem64[t0 + GfsTxRec.alloc_va] = r0
                    ti += 1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // gfs_alloc_blk_locked(arg0=tx_alloc_va) -> (ret0=blk_idx, ret1=err)
    // Allocates first block b in [2..total_blks) where (committed_alloc | pinned_bm | tx_alloc) bit == 0!
    align 4
    contract gfs_alloc_blk_locked
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    gfs_alloc_blk_locked:
        do
            let in_tx_a @ abi.arg0, blk @ abi.arg4
            let p_a @ abi.s0, tot @ abi.s1, tx_a @ abi.s2, c_a @ abi.s3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, align 16
                tx_a = in_tx_a
                addr @t0, gfs_alloc_va
                c_a = mem64[t0]
                addr @t0, gfs_pinned_bm_va
                p_a = mem64[t0]
                addr @t0, gfs_total_blks
                tot = mem64[t0]
                movi @t0, 32000
                if tot >u t0 then
                    tot := t0
                end

                blk = 2
                while blk <u tot do
                    t0 = blk
                    t0 >>= 3                            // byte offset
                    t0 += 64                            // skip 64B header
                    t1 = mem8[tx_a + t0]
                    r0 = mem8[c_a + t0]
                    t1 |= r0
                    r0 = mem8[p_a + t0]
                    t1 |= r0
                    // Also OR in all OTHER active open transactions' bitmaps so concurrent stages NEVER collide on the same LBA!
                    addr @r0, gfs_tx_pool
                    r1:32 = mem32[r0 + GfsTxRec.in_use]
                    if r1:32 ~= 0 then
                        r1 = mem64[r0 + GfsTxRec.alloc_va]
                        r1 = mem8[r1 + t0]
                        t1 |= r1
                    end
                    r0 += GfsTxRec.SIZE
                    r1:32 = mem32[r0 + GfsTxRec.in_use]
                    if r1:32 ~= 0 then
                        r1 = mem64[r0 + GfsTxRec.alloc_va]
                        r1 = mem8[r1 + t0]
                        t1 |= r1
                    end
                    r0 = blk
                    r0 &= 7
                    r1 = 1
                    if_arch x86
                        mov ecx, @r0:32
                        shl @r1, cl
                    elseif_arch aarch64
                        lsl @r1, @r1, @r0
                    end
                    t1 &= r1
                    if t1 == 0 then
                        // Claim block in tx_alloc_va ONLY (committed_alloc stays untouched until commit Step 4!)
                        t1 = mem8[tx_a + t0]
                        t1 |= r1
                        mem8[tx_a + t0] = t1
                        t1 = mem64[tx_a + 24]           // free_blocks
                        if t1 ~= 0 then
                            t1 -= 1
                            mem64[tx_a + 24] = t1
                        end
                        r0 := blk
                        r1 = err.OK
                        goto .done
                    end
                    blk += 1
                end
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // gfs_free_blk_tx_locked(arg0=tx_alloc_va, arg1=blk_idx) — clears bit in tx_alloc_va only!
    align 4
    contract gfs_free_blk_tx_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_free_blk_tx_locked:
        do
            let tx_a @ abi.arg0, blk @ abi.arg1, mask @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            if blk <u 2 then
                ret
            end
            t0 = blk
            t0 >>= 3
            t0 += 64
            t1 = blk
            t1 &= 7
            mask = 1
            if_arch x86
                mov ecx, @t1:32
                shl @mask, cl
            elseif_arch aarch64
                lsl @mask, @mask, @t1
            end
            t1 = mem8[tx_a + t0]
            blk = t1
            blk &= mask
            if blk == 0 then
                // Bit already clear: never double-increment free_blocks!
                ret
            end
            t1 -= mask
            mem8[tx_a + t0] = t1
            t1 = mem64[tx_a + 24]
            t1 += 1
            mem64[tx_a + 24] = t1
            ret
        end

    // gfs_is_tx_private_blk_locked(arg0=tx_alloc_va, arg1=blk_idx) -> ret0=1 if private to tx (safe to overwrite in place!)
    align 4
    contract gfs_is_tx_private_blk_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_is_tx_private_blk_locked:
        do
            let tx_a @ abi.arg0, blk @ abi.arg1, mask @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if blk <u 2 then
                r0 = 0
                ret
            end
            t0 = blk
            t0 >>= 3
            t0 += 64
            t1 = blk
            t1 &= 7
            mask = 1
            if_arch x86
                mov ecx, @t1:32
                shl @mask, cl
            elseif_arch aarch64
                lsl @mask, @mask, @t1
            end
            // Must be SET in tx_alloc_va, CLEAR in committed gfs_alloc_va, and CLEAR in gfs_pinned_bm_va!
            t1 = mem8[tx_a + t0]
            t1 &= mask
            if t1 == 0 then
                r0 = 0
                ret
            end
            addr @t1, gfs_alloc_va
            t1 = mem64[t1]
            t1 = mem8[t1 + t0]
            t1 &= mask
            if t1 ~= 0 then
                r0 = 0
                ret
            end
            addr @t1, gfs_pinned_bm_va
            t1 = mem64[t1]
            t1 = mem8[t1 + t0]
            t1 &= mask
            if t1 ~= 0 then
                r0 = 0
                ret
            end
            r0 = 1
            ret
        end

    // gfs_load_validate_indir_locked(arg0=ind_lba, arg1=exp_ino, arg2=exp_cnt) -> ret0=OK or ERR_IO
    // Reads GfsIndirectBlock into gfs_ind_va & verifies magic, CRC32C, ino, block_count, bounds & trailing zeros!
    align 4
    contract gfs_load_validate_indir_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    gfs_load_validate_indir_locked:
        do
            let in_lba @ abi.arg0, in_ino @ abi.arg1, in_cnt @ abi.arg2
            let e_ino @ abi.s0, e_cnt @ abi.s1, iva @ abi.s2, scrc @ abi.s3, tot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                e_ino = in_ino
                e_cnt = in_cnt
                addr @t0, gfs_total_blks
                tot = mem64[t0]
                if in_lba <u 2 then
                    r0 = err.ERR_IO
                    goto .done
                end
                if in_lba >=u tot then
                    r0 = err.ERR_IO
                    goto .done
                end
                addr @t0, gfs_ind_va
                iva = mem64[t0]
                a2 := in_lba
                addr @t0, gfs_vol_dr
                a0 = mem64[t0]
                a1 = VIRTIO_BLK_T_IN
                addr @t0, gfs_ind_pa
                a3 = mem64[t0]
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    goto .done
                end
                // Check magic, ino, block_count
                t0 = mem64[iva + devt.GfsIndirectBlock.magic]
                movi @t1, devt.GFS_INDIR_MAGIC
                if t0 ~= t1 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t0:32 = mem32[iva + devt.GfsIndirectBlock.ino]
                if t0:32 ~= e_ino:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t0:32 = mem32[iva + devt.GfsIndirectBlock.block_count]
                if t0:32 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                movi @t1, devt.GFS_MAX_INDIR_BLKS
                if t0:32 >u t1:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                if e_cnt ~= 0 then
                    if t0:32 ~= e_cnt:32 then
                        r0 = err.ERR_IO
                        goto .done
                    end
                end
                e_cnt := t0
                // Verify CRC32C over entire 4096B block
                scrc:32 = mem32[iva + devt.GfsIndirectBlock.crc32c]
                t1 = 0
                mem32[iva + devt.GfsIndirectBlock.crc32c] = t1:32
                a0 := iva
                movi @a1, devt.GFS_BLOCK_SIZE
                invoke crc.crc32c_hash
                mem32[iva + devt.GfsIndirectBlock.crc32c] = scrc:32
                if r0:32 ~= scrc:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                // Validate every entry: in-bounds [2..tot) for [0..block_count), strictly 0 for [block_count..504)!
                a0 = 0
                movi @a1, devt.GFS_MAX_INDIR_BLKS
                while a0 <u a1 do
                    t0 = a0
                    t0 <<= 3
                    t0 += devt.GfsIndirectBlock.blocks
                    t1 = mem64[iva + t0]
                    if a0 >=u e_cnt then
                        if t1 ~= 0 then
                            r0 = err.ERR_IO
                            goto .done
                        end
                    elseif t1 ~= 0 then
                        if t1 <u 2 then
                            r0 = err.ERR_IO
                            goto .done
                        end
                        if t1 >=u tot then
                            r0 = err.ERR_IO
                            goto .done
                        end
                    end
                    a0 += 1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // gfs_write_extent_locked(arg0=txp, arg1=inode_ptr, arg2=op_ptr) -> ret0=err
    // Multi-block CoW WRITE_EXTENT (<=4096 B per op, file_off+data_len <= 256 KiB; direct <-> indirect CoW!)
    align 4
    contract gfs_write_extent_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    gfs_write_extent_locked:
        do
            let in_tx @ abi.arg0, in_ino @ abi.arg1, in_op @ abi.arg2
            let txp @ abi.s0, inop @ abi.s1, opp @ abi.s2, iva @ abi.s3, rem @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(old_sz: u64, new_sz: u64, old_cnt: u64, new_cnt: u64, old_ind: u64, cur_off: u64, u_pos: u64, chunk: u64, p_idx: u64, old_lba: u64, dst_lba: u64), align 16
                txp = in_tx
                inop = in_ino
                opp = in_op

                // 1. Validate flags (only 0 or FS_TX_F_NO_TRUNC) & immutable guard
                t0:32 = mem32[opp + devt.FsTxOp.flags]
                movi @t1, ~devt.FS_TX_F_NO_TRUNC
                t0 &= t1
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = mem16[inop + GfsInode.flags]
                t0 &= devt.GFS_INOF_IMMUTABLE
                if t0 ~= 0 then
                    r0 = err.ERR_ACCESS
                    goto .done
                end

                // 2. Validate slice bounds: data_len <= 4096, file_off + data_len <= 256 KiB (64 pages)
                a2:32 = mem32[opp + devt.FsTxOp.data_len]
                a3:32 = mem32[opp + devt.FsTxOp.file_off]
                movi @t0, devt.GFS_BLOCK_SIZE
                if a2 >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t1 = a2
                t1 += a3
                movi @t0, devt.GFS_FILE_VMO_MAX_PAGES * devt.GFS_BLOCK_SIZE
                if t1 >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // 3. Copy user payload into gfs_io_va (<= 4096 B) BEFORE mutating any disk blocks!
                if a2 ~= 0 then
                    addr @t0, gfs_io_va
                    a0 = mem64[t0]
                    a1 = mem64[opp + devt.FsTxOp.data_ptr]
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // 4. Compute old_sz, new_sz, old_cnt, new_cnt
                t0 = mem64[inop + GfsInode.size_bytes]
                mem64[stack + frame.old_sz] = t0
                a2:32 = mem32[opp + devt.FsTxOp.data_len]
                a3:32 = mem32[opp + devt.FsTxOp.file_off]
                t1 = a2
                t1 += a3                                // end_off
                a0:32 = mem32[opp + devt.FsTxOp.flags]
                a0 &= devt.FS_TX_F_NO_TRUNC
                if a0 ~= 0 then
                    if t0 >u t1 then
                        t1 := t0
                    end
                end
                mem64[stack + frame.new_sz] = t1

                // old_cnt = ceil(old_sz / 4096), new_cnt = ceil(new_sz / 4096)
                t0 = mem64[stack + frame.old_sz]
                if t0 ~= 0 then
                    movi @a0, 4095
                    t0 += a0
                    t0 >>= 12
                end
                mem64[stack + frame.old_cnt] = t0
                t1 = mem64[stack + frame.new_sz]
                if t1 ~= 0 then
                    movi @a0, 4095
                    t1 += a0
                    t1 >>= 12
                end
                mem64[stack + frame.new_cnt] = t1

                // 5. Build working block table in gfs_ind_va
                addr @t0, gfs_ind_va
                iva = mem64[t0]
                a0 := iva
                invoke gfs_page_zero
                t0 = 0
                mem64[stack + frame.old_ind] = t0

                t0 = mem16[inop + GfsInode.flags]
                t0 &= devt.GFS_INOF_INDIRECT
                if t0 ~= 0 then
                    a0 = mem64[inop + GfsInode.ext_block]
                    mem64[stack + frame.old_ind] = a0
                    a1:32 = mem32[inop + GfsInode.ino]
                    a2 = mem64[stack + frame.old_cnt]
                    invoke gfs_load_validate_indir_locked
                    if r0 ~= err.OK then
                        goto .done
                    end
                else
                    t1 = mem64[inop + GfsInode.ext_block]
                    if t1 ~= 0 then
                        mem64[iva + devt.GfsIndirectBlock.blocks] = t1
                        t0 = mem64[stack + frame.old_cnt]
                        if t0 == 0 then
                            t0 = 1
                            mem64[stack + frame.old_cnt] = t0
                        end
                    end
                end

                // 6. Write touched pages (at most 2 pages since data_len <= 4096!)
                rem:32 = mem32[opp + devt.FsTxOp.data_len]
                t0:32 = mem32[opp + devt.FsTxOp.file_off]
                mem64[stack + frame.cur_off] = t0
                t0 = 0
                mem64[stack + frame.u_pos] = t0

                while rem ~= 0 do
                    t0 = mem64[stack + frame.cur_off]
                    a0 = t0
                    a0 >>= 12                           // page index p
                    mem64[stack + frame.p_idx] = a0
                    a1 = t0
                    movi @t1, 4095
                    a1 &= t1                            // poff in page
                    movi @a2, devt.GFS_BLOCK_SIZE
                    a2 -= a1                            // space left in page
                    if rem <u a2 then
                        a2 := rem
                    end
                    mem64[stack + frame.chunk] = a2

                    // Read old_lba from gfs_ind_va.blocks[p]
                    t0 = a0
                    t0 <<= 3
                    t0 += devt.GfsIndirectBlock.blocks
                    t1 = mem64[iva + t0]
                    mem64[stack + frame.old_lba] = t1

                    // Prepare 4 KiB page in gfs_data_va (RMW if partial, else zero/full copy)
                    movi @t0, devt.GFS_BLOCK_SIZE
                    if a2 <u t0 then
                        if t1 ~= 0 then
                            a2 := t1
                            addr @t0, gfs_vol_dr
                            a0 = mem64[t0]
                            a1 = VIRTIO_BLK_T_IN
                            addr @t0, gfs_data_pa
                            a3 = mem64[t0]
                            invoke gfs_blk_io_locked
                            if r0 ~= err.OK then
                                goto .poison_fail
                            end
                        else
                            addr @t0, gfs_data_va
                            a0 = mem64[t0]
                            invoke gfs_page_zero
                        end
                    end

                    // Copy chunk bytes from gfs_io_va + u_pos -> gfs_data_va + poff
                    t0 = mem64[stack + frame.cur_off]
                    movi @t1, 4095
                    t0 &= t1
                    addr @a0, gfs_data_va
                    a0 = mem64[a0]
                    a0 += t0
                    addr @a1, gfs_io_va
                    a1 = mem64[a1]
                    t1 = mem64[stack + frame.u_pos]
                    a1 += t1
                    a2 = mem64[stack + frame.chunk]
                    a3 = 0
                    while a3 <u a2 do
                        t0 = mem8[a1 + a3]
                        mem8[a0 + a3] = t0
                        a3 += 1
                    end

                    // Choose dst_lba: overwrite in place if tx-private, else allocate fresh CoW block!
                    a1 = mem64[stack + frame.old_lba]
                    if a1 ~= 0 then
                        a0 = mem64[txp + GfsTxRec.alloc_va]
                        invoke gfs_is_tx_private_blk_locked
                        if r0 ~= 0 then
                            a1 = mem64[stack + frame.old_lba]
                            mem64[stack + frame.dst_lba] = a1
                            goto .do_pg_io
                        end
                    end
                    a0 = mem64[txp + GfsTxRec.alloc_va]
                    invoke gfs_alloc_blk_locked
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .poison_fail
                    end
                    mem64[stack + frame.dst_lba] = r0

                .do_pg_io:
                    addr @t0, gfs_vol_dr
                    a0 = mem64[t0]
                    a1 = VIRTIO_BLK_T_OUT
                    a2 = mem64[stack + frame.dst_lba]
                    addr @t0, gfs_data_pa
                    a3 = mem64[t0]
                    invoke gfs_blk_io_locked
                    if r0 ~= err.OK then
                        goto .poison_fail
                    end

                    // Update working table & retire old_lba in tx_alloc_va if replaced!
                    a0 = mem64[stack + frame.p_idx]
                    a0 <<= 3
                    a0 += devt.GfsIndirectBlock.blocks
                    t0 = mem64[stack + frame.dst_lba]
                    mem64[iva + a0] = t0
                    a1 = mem64[stack + frame.old_lba]
                    if a1 ~= 0 then
                        if a1 ~= t0 then
                            a0 = mem64[txp + GfsTxRec.alloc_va]
                            invoke gfs_free_blk_tx_locked
                        end
                    end

                    a2 = mem64[stack + frame.chunk]
                    t0 = mem64[stack + frame.cur_off]
                    t0 += a2
                    mem64[stack + frame.cur_off] = t0
                    t0 = mem64[stack + frame.u_pos]
                    t0 += a2
                    mem64[stack + frame.u_pos] = t0
                    rem -= a2
                end

                // 7. On shrink: zero stale tail of last retained partial page & free trailing blocks!
                t0 = mem64[stack + frame.new_sz]
                t1 = mem64[stack + frame.old_sz]
                if t0 <u t1 then
                    movi @a0, 4095
                    a1 = t0
                    a1 &= a0                            // tail_off
                    if a1 ~= 0 then
                        a0 = t0
                        a0 >>= 12                       // last retained page lp
                        mem64[stack + frame.p_idx] = a0
                        a0 <<= 3
                        a0 += devt.GfsIndirectBlock.blocks
                        a2 = mem64[iva + a0]
                        if a2 ~= 0 then
                            mem64[stack + frame.old_lba] = a2
                            addr @t0, gfs_vol_dr
                            a0 = mem64[t0]
                            a1 = VIRTIO_BLK_T_IN
                            addr @t0, gfs_data_pa
                            a3 = mem64[t0]
                            invoke gfs_blk_io_locked
                            if r0 ~= err.OK then
                                goto .poison_fail
                            end
                            t0 = mem64[stack + frame.new_sz]
                            movi @t1, 4095
                            t0 &= t1
                            addr @a0, gfs_data_va
                            a0 = mem64[a0]
                            movi @a1, devt.GFS_BLOCK_SIZE
                            t1 = 0
                            while t0 <u a1 do
                                mem8[a0 + t0] = t1
                                t0 += 1
                            end
                            // CoW or tx-private in-place write
                            a0 = mem64[txp + GfsTxRec.alloc_va]
                            a1 = mem64[stack + frame.old_lba]
                            invoke gfs_is_tx_private_blk_locked
                            if r0 ~= 0 then
                                t0 = mem64[stack + frame.old_lba]
                                mem64[stack + frame.dst_lba] = t0
                            else
                                a0 = mem64[txp + GfsTxRec.alloc_va]
                                invoke gfs_alloc_blk_locked
                                if r1 ~= err.OK then
                                    r0 := r1
                                    goto .poison_fail
                                end
                                mem64[stack + frame.dst_lba] = r0
                            end
                            addr @t0, gfs_vol_dr
                            a0 = mem64[t0]
                            a1 = VIRTIO_BLK_T_OUT
                            a2 = mem64[stack + frame.dst_lba]
                            addr @t0, gfs_data_pa
                            a3 = mem64[t0]
                            invoke gfs_blk_io_locked
                            if r0 ~= err.OK then
                                goto .poison_fail
                            end
                            a0 = mem64[stack + frame.p_idx]
                            a0 <<= 3
                            a0 += devt.GfsIndirectBlock.blocks
                            t0 = mem64[stack + frame.dst_lba]
                            mem64[iva + a0] = t0
                            a1 = mem64[stack + frame.old_lba]
                            if a1 ~= t0 then
                                a0 = mem64[txp + GfsTxRec.alloc_va]
                                invoke gfs_free_blk_tx_locked
                            end
                        end
                    end
                end

                // Free truncated trailing blocks [new_cnt .. old_cnt)
                a2 = mem64[stack + frame.new_cnt]
                a3 = mem64[stack + frame.old_cnt]
                while a2 <u a3 do
                    t0 = a2
                    t0 <<= 3
                    t0 += devt.GfsIndirectBlock.blocks
                    a1 = mem64[iva + t0]
                    if a1 ~= 0 then
                        t1 = 0
                        mem64[iva + t0] = t1
                        mem64[stack + frame.p_idx] = a2
                        a0 = mem64[txp + GfsTxRec.alloc_va]
                        invoke gfs_free_blk_tx_locked
                        a2 = mem64[stack + frame.p_idx]
                        a3 = mem64[stack + frame.old_cnt]
                    end
                    a2 += 1
                end

                // 8. Finalize representation: direct (<= 4096 B) vs indirect (> 4096 B)
                t0 = mem64[stack + frame.new_sz]
                movi @t1, devt.GFS_BLOCK_SIZE
                if t0 <=u t1 then
                    // Direct v1 representation! Free old indirect block if downgrading.
                    a1 = mem64[stack + frame.old_ind]
                    if a1 ~= 0 then
                        a0 = mem64[txp + GfsTxRec.alloc_va]
                        invoke gfs_free_blk_tx_locked
                    end
                    t0 = mem16[inop + GfsInode.flags]
                    movi @t1, ~devt.GFS_INOF_INDIRECT
                    t0 &= t1
                    mem16[inop + GfsInode.flags] = t0
                    t0 = mem64[stack + frame.new_sz]
                    if t0 == 0 then
                        t1 = 0
                        mem64[inop + GfsInode.ext_block] = t1
                        mem32[inop + GfsInode.ext_blocks] = t1:32
                    else
                        t1 = mem64[iva + devt.GfsIndirectBlock.blocks]
                        mem64[inop + GfsInode.ext_block] = t1
                        if t1 ~= 0 then
                            t0 = 1
                        else
                            t0 = 0
                        end
                        mem32[inop + GfsInode.ext_blocks] = t0:32
                    end
                else
                    // Indirect v2 representation: finalize header + CRC32C and CoW-write GfsIndirectBlock!
                    movi @t0, devt.GFS_INDIR_MAGIC
                    mem64[iva + devt.GfsIndirectBlock.magic] = t0
                    addr @t0, gfs_gen
                    t0 = mem64[t0]
                    t0 += 1
                    mem64[iva + devt.GfsIndirectBlock.generation] = t0
                    t0 = mem64[stack + frame.new_cnt]
                    mem32[iva + devt.GfsIndirectBlock.block_count] = t0:32
                    t0 = 0
                    mem32[iva + devt.GfsIndirectBlock.crc32c] = t0:32
                    t0:32 = mem32[inop + GfsInode.ino]
                    mem32[iva + devt.GfsIndirectBlock.ino] = t0:32
                    // Zero reserved pad [0x1C..0x40) deterministically
                    a0 = devt.GfsIndirectBlock.pad
                    t1 = 0
                    while a0 <u devt.GfsIndirectBlock.blocks do
                        mem32[iva + a0] = t1:32
                        a0 += 4
                    end
                    a0 := iva
                    movi @a1, devt.GFS_BLOCK_SIZE
                    invoke crc.crc32c_hash
                    mem32[iva + devt.GfsIndirectBlock.crc32c] = r0:32

                    a1 = mem64[stack + frame.old_ind]
                    if a1 ~= 0 then
                        a0 = mem64[txp + GfsTxRec.alloc_va]
                        invoke gfs_is_tx_private_blk_locked
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.old_ind]
                            mem64[stack + frame.dst_lba] = t0
                            goto .write_ind
                        end
                    end
                    a0 = mem64[txp + GfsTxRec.alloc_va]
                    invoke gfs_alloc_blk_locked
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .poison_fail
                    end
                    mem64[stack + frame.dst_lba] = r0

                .write_ind:
                    addr @t0, gfs_vol_dr
                    a0 = mem64[t0]
                    a1 = VIRTIO_BLK_T_OUT
                    a2 = mem64[stack + frame.dst_lba]
                    addr @t0, gfs_ind_pa
                    a3 = mem64[t0]
                    invoke gfs_blk_io_locked
                    if r0 ~= err.OK then
                        goto .poison_fail
                    end

                    a1 = mem64[stack + frame.old_ind]
                    t0 = mem64[stack + frame.dst_lba]
                    if a1 ~= 0 then
                        if a1 ~= t0 then
                            a0 = mem64[txp + GfsTxRec.alloc_va]
                            invoke gfs_free_blk_tx_locked
                        end
                    end
                    t1 = mem16[inop + GfsInode.flags]
                    t1 |= devt.GFS_INOF_INDIRECT
                    mem16[inop + GfsInode.flags] = t1
                    t0 = mem64[stack + frame.dst_lba]
                    mem64[inop + GfsInode.ext_block] = t0
                    t0 = mem64[stack + frame.new_cnt]
                    mem32[inop + GfsInode.ext_blocks] = t0:32
                end

                // 9. Update inode size & version
                t0 = mem64[stack + frame.new_sz]
                mem64[inop + GfsInode.size_bytes] = t0
                t0:32 = mem32[inop + GfsInode.version]
                t0:32 += 1
                mem32[inop + GfsInode.version] = t0:32
                r0 = err.OK
                goto .done

            .poison_fail:
                // Poison tx so commit fails cleanly and abort discards partial claims!
                t1 = 2
                mem32[txp + GfsTxRec.frozen] = t1:32
            .done:
            end
            ret
        end

    // gfs_find_inode_by_ino(arg0=root_va, arg1=ino) -> ret0=inode_ptr or 0
    align 4
    contract gfs_find_inode_by_ino
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_find_inode_by_ino:
        do
            let rva @ abi.arg0, ino @ abi.arg1, i @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            i = 0
            while i <u GFS_MAX_INODES do
                t0 = i
                t0 <<= 6
                t0 += 64
                t0 += rva
                t1:32 = mem32[t0 + GfsInode.ino]
                if t1:32 == ino:32 then
                    r0 := t0
                    ret
                end
                i += 1
            end
            r0 = 0
            ret
        end

    // gfs_find_child(arg0=root_va, arg1=parent_ino, arg2=name_va, arg3=name_len) -> ret0=inode_ptr or 0
    align 4
    contract gfs_find_child
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    gfs_find_child:
        do
            let rva @ abi.arg0, pino @ abi.arg1, nva @ abi.arg2, nlen @ abi.arg3
            let i @ abi.arg4, k @ abi.arg5, cval @ abi.s0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, align 16
                i = 0
                while i <u GFS_MAX_INODES do
                    t0 = i
                    t0 <<= 6
                    t0 += 64
                    t0 += rva
                    t1:32 = mem32[t0 + GfsInode.ino]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + GfsInode.parent_ino]
                        if t1:32 == pino:32 then
                            t1 = mem8[t0 + GfsInode.name_len]
                            if t1 == nlen then
                                k = 0
                                t0 += GfsInode.name
                                while k <u nlen do
                                    t1 = mem8[t0 + k]
                                    cval = mem8[nva + k]
                                    if t1 ~= cval then
                                        break
                                    end
                                    k += 1
                                end
                                t0 -= GfsInode.name
                                if k == nlen then
                                    r0 := t0
                                    goto .found
                                end
                            end
                        end
                    end
                    i += 1
                end
                r0 = 0
            .found:
            end
            ret
        end

    // gfs_resolve_rel_path(arg0=root_va, arg1=anchor_ino, arg2=path_va, arg3=path_len) -> (ret0=ino_ptr, ret1=err)
    // Enforces strict B2 subtree confinement: rejects empty, leading '/', trailing '/', "//", ".", "..", len>27 -> ERR_ACCESS!
    align 4
    contract gfs_resolve_rel_path
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    gfs_resolve_rel_path:
        do
            let in_r @ abi.arg0, in_a @ abi.arg1, in_p @ abi.arg2, in_l @ abi.arg3
            let rva @ abi.s0, cur_ino @ abi.s1, pva @ abi.s2, plen @ abi.s3, pos @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_l == 0 then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end
            t0 = mem8[in_p + 0]
            if t0 == '/' then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                rva = in_r
                cur_ino = in_a
                pva = in_p
                plen = in_l

                // Pass 1: Pre-validate ALL components for confinement (no existence oracle on "a/../b"!)
                pos = 0
                while pos <u plen do
                    t0 = pos
                    while t0 <u plen do
                        t1 = mem8[pva + t0]
                        if t1 == '/' then
                            break
                        end
                        t0 += 1
                    end
                    a3 = t0
                    a3 -= pos
                    if a3 == 0 then
                        r0 = 0
                        r1 = err.ERR_ACCESS
                        goto .done
                    end
                    if a3 >u 27 then
                        r0 = 0
                        r1 = err.ERR_ACCESS
                        goto .done
                    end
                    t1 = mem8[pva + pos]
                    if t1 == '.' then
                        if a3 == 1 then
                            r0 = 0
                            r1 = err.ERR_ACCESS
                            goto .done
                        end
                        if a3 == 2 then
                            t1 = pos
                            t1 += 1
                            t1 = mem8[pva + t1]
                            if t1 == '.' then
                                r0 = 0
                                r1 = err.ERR_ACCESS
                                goto .done
                            end
                        end
                    end
                    pos = t0
                    if pos <u plen then
                        pos += 1                        // skip '/'
                        if pos >=u plen then
                            r0 = 0
                            r1 = err.ERR_ACCESS         // trailing '/'
                            goto .done
                        end
                    end
                end

                // Pass 2: Walk validated components from anchor_ino
                pos = 0

                while pos <u plen do
                    // Scan component [pos .. t0)
                    t0 = pos
                    while t0 <u plen do
                        t1 = mem8[pva + t0]
                        if t1 == '/' then
                            break
                        end
                        t0 += 1
                    end
                    a3 = t0
                    a3 -= pos                           // component len
                    if a3 == 0 then
                        r0 = 0
                        r1 = err.ERR_ACCESS             // "//" or trailing '/'
                        goto .done
                    end
                    if a3 >u 27 then
                        r0 = 0
                        r1 = err.ERR_ACCESS
                        goto .done
                    end
                    // Reject "." and ".." strictly!
                    t1 = mem8[pva + pos]
                    if t1 == '.' then
                        if a3 == 1 then
                            r0 = 0
                            r1 = err.ERR_ACCESS
                            goto .done
                        end
                        if a3 == 2 then
                            t1 = pos
                            t1 += 1
                            t1 = mem8[pva + t1]
                            if t1 == '.' then
                                r0 = 0
                                r1 = err.ERR_ACCESS
                                goto .done
                            end
                        end
                    end

                    // Look up child component under cur_ino
                    a0 := rva
                    a1 := cur_ino
                    a2 = pva
                    a2 += pos
                    invoke gfs_find_child
                    if r0 == 0 then
                        r1 = err.ERR_NOT_FOUND
                        goto .done
                    end
                    pos += a3
                    if pos <u plen then
                        // Must be a DIR to traverse further
                        t1 = mem16[r0 + GfsInode.kind]
                        if t1 ~= devt.GFS_INO_DIR then
                            r0 = 0
                            r1 = err.ERR_NOT_FOUND
                            goto .done
                        end
                        cur_ino:32 = mem32[r0 + GfsInode.ino]
                        pos += 1                        // skip '/'
                        if pos >=u plen then
                            r0 = 0
                            r1 = err.ERR_ACCESS         // trailing '/'
                            goto .done
                        end
                    else
                        r1 = err.OK
                        goto .done
                    end
                end
                r0 = 0
                r1 = err.ERR_ACCESS
            .done:
            end
            ret
        end

    // gfs_validate_single_name(arg0=pva, arg1=plen) -> ret0=OK or ERR_ACCESS (single flat component, no '/', '.', '..')
    align 4
    contract gfs_validate_single_name
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_validate_single_name:
        do
            let pva @ abi.arg0, plen @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if plen == 0 then
                r0 = err.ERR_ACCESS
                ret
            end
            if plen >u 27 then
                r0 = err.ERR_ACCESS
                ret
            end
            t0 = 0
            while t0 <u plen do
                t1 = mem8[pva + t0]
                if t1 == '/' then
                    r0 = err.ERR_ACCESS
                    ret
                end
                t0 += 1
            end
            t1 = mem8[pva + 0]
            if t1 == '.' then
                if plen == 1 then
                    r0 = err.ERR_ACCESS
                    ret
                end
                if plen == 2 then
                    t1 = mem8[pva + 1]
                    if t1 == '.' then
                        r0 = err.ERR_ACCESS
                        ret
                    end
                end
            end
            r0 = err.OK
            ret
        end

    // gfs_alloc_handle_locked(arg0=ino, arg1=kind, arg2=rights) -> (ret0=hidx, ret1=err)
    align 4
    contract gfs_alloc_handle_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gfs_alloc_handle_locked:
        do
            let ino @ abi.arg0, kind @ abi.arg1, rt @ abi.arg2, i @ abi.arg3, ff @ abi.arg4, kr @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            // K1: single-pass dedup of identical (ino, kind, rights) + first-free tracking
            kr := rt
            kr <<= 32
            kr |= kind
            ff = 0
            i = 1
            while i <u MAX_GFS_HANDLES do
                t0 = i
                t0 <<= 4                                // * GfsHandleRec.SIZE (16)
                addr @t1, gfs_handles
                t0 += t1
                t1:32 = mem32[t0 + GfsHandleRec.in_use]
                if t1:32 == 0 then
                    if ff == 0 then
                        ff := i
                    end
                else
                    t1:32 = mem32[t0 + GfsHandleRec.ino]
                    if t1:32 == ino:32 then
                        t1 = mem64[t0 + GfsHandleRec.kind]
                        if t1 == kr then
                            r0 := i
                            r1 = err.OK
                            ret
                        end
                    end
                end
                i += 1
            end
            if ff ~= 0 then
                t0 = ff
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                t1 = 1
                mem32[t0 + GfsHandleRec.in_use] = t1:32
                mem32[t0 + GfsHandleRec.ino] = ino:32
                mem64[t0 + GfsHandleRec.kind] = kr
                r0 := ff
                r1 = err.OK
                ret
            end
            r0 = 0
            r1 = err.ERR_OOM
            ret
        end

    // gfs_format_locked(arg0=dr, cpu) -> ret0=err — formats VirtIO-Blk volume with clean GFS Gen 1!
    align 4
    contract gfs_format_locked
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    gfs_format_locked:
        do
            let in_dr @ abi.arg0
            let dr @ abi.s0, tot @ abi.s1, iova @ abi.s2, iopa @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dr = in_dr
                t0:32 = mem32[dr + DevRec.raw_open_cnt]
                t1:32 = mem32[dr + DevRec.gfs_mounted]
                t0 |= t1
                if t0:32 ~= 0 then
                    r0 = err.ERR_BUSY
                    goto .done
                end
                invoke gfs_ensure_pages_locked
                if r0 ~= err.OK then
                    goto .done
                end

                tot = mem64[dr + DevRec.cap_bytes]
                tot >>= typ.PAGE_SHIFT                  // 4 KiB blocks
                if tot <u 16 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                addr @t0, gfs_io_va
                iova = mem64[t0]
                addr @t0, gfs_io_pa
                iopa = mem64[t0]

                // 1. Build initial Gen 1 GfsRootBlock -> write Block 2
                a0 := iova
                invoke gfs_page_zero
                movi @t0, devt.GFS_ROOT_MAGIC
                mem64[iova + 0] = t0
                t0 = 1
                mem64[iova + 8] = t0                    // generation = 1
                mem32[iova + 16] = t0:32                // inode_count = 1
                t0 = 2
                mem32[iova + 20] = t0:32                // next_ino = 2
                // Inode 0: root DIR (ino=1, parent=1, kind=DIR)
                t0 = iova
                t0 += 64
                t1 = 1
                mem32[t0 + GfsInode.ino] = t1:32
                mem32[t0 + GfsInode.parent_ino] = t1:32
                t1 = devt.GFS_INO_DIR
                mem16[t0 + GfsInode.kind] = t1
                // CRC32C over 4096 B with crc32c (+24) == 0
                a0 := iova
                movi @a1, 4096
                invoke crc.crc32c_hash
                mem32[iova + 24] = r0:32

                a0 := dr
                a1 = VIRTIO_BLK_T_OUT
                a2 = 2
                a3 := iopa
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Build initial Gen 1 GfsAllocBlock (bits 0..3 set) -> write Block 3
                a0 := iova
                invoke gfs_page_zero
                movi @t0, devt.GFS_ALLOC_MAGIC
                mem64[iova + 0] = t0
                t0 = 1
                mem64[iova + 8] = t0                    // generation = 1
                mem64[iova + 16] = tot                  // total_blocks
                t0 = tot
                t0 -= 4
                mem64[iova + 24] = t0                   // free_blocks
                t0 = 0x0f                               // blocks 0,1,2,3 allocated
                mem8[iova + 64] = t0
                a0 := iova
                movi @a1, 4096
                invoke crc.crc32c_hash
                mem32[iova + 32] = r0:32

                a0 := dr
                a1 = VIRTIO_BLK_T_OUT
                a2 = 3
                a3 := iopa
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    goto .done
                end

                // 3. Flush before writing superblock!
                a0 := dr
                a1 = VIRTIO_BLK_T_FLUSH
                a2 = 0
                a3 = 0
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    goto .done
                end

                // 4. Zero Superblock Slot 0 (Block 0) so only Slot 1 (Gen 1) is valid initially!
                a0 := iova
                invoke gfs_page_zero
                a0 := dr
                a1 = VIRTIO_BLK_T_OUT
                a2 = 0
                a3 := iopa
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    goto .done
                end

                // 5. Write Superblock Slot 1 (Block 1, gen = 1, CRC32C over [0..128))
                a0 := iova
                invoke gfs_page_zero
                movi @t0, devt.GFS_SUPER_MAGIC
                mem64[iova + devt.GfsSuperblock.magic] = t0
                t0 = devt.GFS_VERSION_1
                mem32[iova + devt.GfsSuperblock.version] = t0:32
                movi @t0, devt.GFS_BLOCK_SIZE
                mem32[iova + devt.GfsSuperblock.block_size] = t0:32
                t0 = 1
                mem64[iova + devt.GfsSuperblock.generation] = t0
                t0 = 2
                mem64[iova + devt.GfsSuperblock.root_tree_lba] = t0
                t0 = 3
                mem64[iova + devt.GfsSuperblock.alloc_tree_lba] = t0
                mem64[iova + devt.GfsSuperblock.total_blocks] = tot
                t0 = tot
                t0 -= 4
                mem64[iova + devt.GfsSuperblock.free_blocks] = t0
                t0 = devt.GFS_F_CLEAN
                mem32[iova + devt.GfsSuperblock.flags] = t0:32
                a0 := iova
                a1 = devt.GfsSuperblock.SIZE
                invoke crc.crc32c_hash
                mem32[iova + devt.GfsSuperblock.crc32c] = r0:32

                a0 := dr
                a1 = VIRTIO_BLK_T_OUT
                a2 = 1
                a3 := iopa
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    goto .done
                end

                // 6. Final flush!
                a0 := dr
                a1 = VIRTIO_BLK_T_FLUSH
                a2 = 0
                a3 = 0
                invoke gfs_blk_io_locked
            .done:
            end
            ret
        end

    // gfs_try_load_slot_locked(arg0=dr, arg1=slot(0 or 1)) -> (ret0=gen or 0, ret1=root_lba, alloc_lba in gfs_io_va[0..])
    // Reads Block `slot`, verifies GfsSuperblock magic/version/block_size/slot-parity/CRC32C!
    align 4
    contract gfs_try_load_slot_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    gfs_try_load_slot_locked:
        do
            let in_dr @ abi.arg0, in_sl @ abi.arg1
            let dr @ abi.s0, sl @ abi.s1, iova @ abi.s2, scrc @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dr = in_dr
                sl = in_sl
                addr @t0, gfs_io_va
                iova = mem64[t0]
                addr @t0, gfs_io_pa
                a3 = mem64[t0]

                a0 := dr
                a1 = VIRTIO_BLK_T_IN
                a2 := sl
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                t0 = mem64[iova + devt.GfsSuperblock.magic]
                movi @t1, devt.GFS_SUPER_MAGIC
                if t0 ~= t1 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                t0:32 = mem32[iova + devt.GfsSuperblock.version]
                if t0:32 ~= devt.GFS_VERSION_1 then
                    if t0:32 ~= devt.GFS_VERSION_2 then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                end
                t0:32 = mem32[iova + devt.GfsSuperblock.block_size]
                movi @t1, devt.GFS_BLOCK_SIZE
                if t0:32 ~= t1:32 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                t0 = mem64[iova + devt.GfsSuperblock.generation]
                if t0 == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                t1 = t0
                t1 &= 1
                if t1 ~= sl then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // Verify CRC32C over [0..128) with crc32c field temporarily zeroed!
                scrc:32 = mem32[iova + devt.GfsSuperblock.crc32c]
                t1 = 0
                mem32[iova + devt.GfsSuperblock.crc32c] = t1:32
                a0 := iova
                a1 = devt.GfsSuperblock.SIZE
                invoke crc.crc32c_hash
                mem32[iova + devt.GfsSuperblock.crc32c] = scrc:32
                if r0:32 ~= scrc:32 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                r0 = mem64[iova + devt.GfsSuperblock.generation]
                r1 = mem64[iova + devt.GfsSuperblock.root_tree_lba]
            .done:
            end
            ret
        end

    // gfs_mount_or_remount_locked(arg0=dr, arg1=is_remount, cpu) -> (ret0=hidx_or_gen, ret1=err)
    // Reads BOTH superblock slots (Block 0 & Block 1), selects highest valid CRC32C generation, loads root & alloc!
    align 4
    contract gfs_mount_or_remount_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    gfs_mount_or_remount_locked:
        do
            let in_dr @ abi.arg0, in_rm @ abi.arg1
            let dr @ abi.s0, rm @ abi.s1, g0 @ abi.s2, g1 @ abi.s3, best_sl @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(r_lba: u64, a_lba: u64, tot: u64, fr: u64, sb_ver: u64), align 16
                dr = in_dr
                rm = in_rm
                if rm == 0 then
                    t0:32 = mem32[dr + DevRec.raw_open_cnt]
                    t1:32 = mem32[dr + DevRec.gfs_mounted]
                    t0 |= t1
                    if t0:32 ~= 0 then
                        r0 = 0
                        r1 = err.ERR_BUSY
                        goto .done
                    end
                end
                invoke gfs_ensure_pages_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // Check Slot 0 and Slot 1!
                a0 := dr
                a1 = 0
                invoke gfs_try_load_slot_locked
                g0 := r0
                a0 := dr
                a1 = 1
                invoke gfs_try_load_slot_locked
                g1 := r0

                if g0 == 0 then
                    if g1 == 0 then
                        r0 = 0
                        r1 = err.ERR_IO                 // both superblock slots corrupt -> ERR_IO!
                        goto .done
                    end
                end
                if g1 >u g0 then
                    best_sl = 1
                else
                    best_sl = 0
                end

                // Re-read winning superblock slot into gfs_io_va and extract metadata
                a0 := dr
                a1 := best_sl
                invoke gfs_try_load_slot_locked
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                g0 := r0                                // winning generation
                addr @t0, gfs_io_va
                t0 = mem64[t0]
                t1:32 = mem32[t0 + devt.GfsSuperblock.version]
                mem64[stack + frame.sb_ver] = t1
                t1 = mem64[t0 + devt.GfsSuperblock.root_tree_lba]
                mem64[stack + frame.r_lba] = t1
                t1 = mem64[t0 + devt.GfsSuperblock.alloc_tree_lba]
                mem64[stack + frame.a_lba] = t1
                t1 = mem64[t0 + devt.GfsSuperblock.total_blocks]
                mem64[stack + frame.tot] = t1
                t1 = mem64[t0 + devt.GfsSuperblock.free_blocks]
                mem64[stack + frame.fr] = t1

                // Load GfsRootBlock from disk & verify magic + CRC32C!
                a0 := dr
                a1 = VIRTIO_BLK_T_IN
                a2 = mem64[stack + frame.r_lba]
                addr @t0, gfs_io_pa
                a3 = mem64[t0]
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                addr @t0, gfs_io_va
                t0 = mem64[t0]
                t1 = mem64[t0 + 0]
                movi @a0, devt.GFS_ROOT_MAGIC
                if t1 ~= a0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                g1:32 = mem32[t0 + 24]                  // saved root crc32c
                t1 = 0
                mem32[t0 + 24] = t1:32
                a0 := t0
                movi @a1, 4096
                invoke crc.crc32c_hash
                addr @t0, gfs_io_va
                t0 = mem64[t0]
                mem32[t0 + 24] = g1:32
                if r0:32 ~= g1:32 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                addr @t1, gfs_root_va
                a0 = mem64[t1]
                a1 := t0
                invoke gfs_page_copy

                // Validate live inodes in mounted root block (reject unknown flags, indirect-in-v1, or out-of-range sizes!)
                addr @t0, gfs_root_va
                a0 = mem64[t0]
                a1 = 0
                while a1 <u GFS_MAX_INODES do
                    t0 = a1
                    t0 <<= 6
                    t0 += 64
                    t0 += a0
                    t1:32 = mem32[t0 + GfsInode.ino]
                    if t1:32 ~= 0 then
                        t1 = mem16[t0 + GfsInode.flags]
                        movi @a2, ~(devt.GFS_INOF_INDIRECT | devt.GFS_INOF_IMMUTABLE)
                        a2 &= t1
                        if a2 ~= 0 then
                            r0 = 0
                            r1 = err.ERR_IO
                            goto .done
                        end
                        a2 = t1
                        a2 &= devt.GFS_INOF_INDIRECT
                        if a2 ~= 0 then
                            t1 = mem64[stack + frame.sb_ver]
                            if t1 ~= devt.GFS_VERSION_2 then
                                r0 = 0
                                r1 = err.ERR_IO
                                goto .done
                            end
                            t1 = mem64[t0 + GfsInode.size_bytes]
                            movi @a2, devt.GFS_MAX_INDIR_BLKS * devt.GFS_BLOCK_SIZE
                            if t1 >u a2 then
                                r0 = 0
                                r1 = err.ERR_IO
                                goto .done
                            end
                        else
                            t1 = mem64[t0 + GfsInode.size_bytes]
                            movi @a2, devt.GFS_BLOCK_SIZE
                            if t1 >u a2 then
                                r0 = 0
                                r1 = err.ERR_IO
                                goto .done
                            end
                        end
                    end
                    a1 += 1
                end

                // Load GfsAllocBlock from disk & verify magic + CRC32C!
                a0 := dr
                a1 = VIRTIO_BLK_T_IN
                a2 = mem64[stack + frame.a_lba]
                addr @t0, gfs_io_pa
                a3 = mem64[t0]
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                addr @t0, gfs_io_va
                t0 = mem64[t0]
                t1 = mem64[t0 + 0]
                movi @a0, devt.GFS_ALLOC_MAGIC
                if t1 ~= a0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                g1:32 = mem32[t0 + 32]                  // saved alloc crc32c
                t1 = 0
                mem32[t0 + 32] = t1:32
                a0 := t0
                movi @a1, 4096
                invoke crc.crc32c_hash
                addr @t0, gfs_io_va
                t0 = mem64[t0]
                mem32[t0 + 32] = g1:32
                if r0:32 ~= g1:32 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                addr @t1, gfs_alloc_va
                a0 = mem64[t1]
                a1 := t0
                invoke gfs_page_copy

                // Publish live mounted volume state!
                t0 = 1
                mem32[dr + DevRec.gfs_mounted] = t0:32
                addr @t0, gfs_vol_dr
                mem64[t0] = dr
                addr @t0, gfs_gen
                mem64[t0] = g0
                t1 = mem64[stack + frame.r_lba]
                addr @t0, gfs_cur_root_blk
                mem64[t0] = t1
                t1 = mem64[stack + frame.a_lba]
                addr @t0, gfs_cur_alloc_blk
                mem64[t0] = t1
                t1 = mem64[stack + frame.tot]
                addr @t0, gfs_total_blks
                mem64[t0] = t1
                t1 = mem64[stack + frame.fr]
                addr @t0, gfs_free_blks
                mem64[t0] = t1

                // Abort any stale open transactions on remount
                t1 = 0
                addr @t0, gfs_tx_pool
                mem32[t0 + GfsTxRec.in_use] = t1:32
                mem32[t0 + GfsTxRec.SIZE + GfsTxRec.in_use] = t1:32

                if rm ~= 0 then
                    r0 := g0                            // remount returns recovered generation!
                    r1 = err.OK
                else
                    // Allocate root Dir handle record (ino=1, kind=DIR, RIGHT_ALL)
                    a0 = 1
                    a1 = devt.GFS_INO_DIR
                    movi @a2, typ.RIGHT_ALL
                    invoke gfs_alloc_handle_locked
                end
            .done:
            end
            ret
        end

    // ---- Syscall 0x50: dev_sys_dir_open(dir_h, path_ptr, path_len, rights_mask, cpu) -> (sub_dir_h, err) ----
    align 4
    contract dev_sys_dir_open
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    dev_sys_dir_open:
        do
            let in_dh @ abi.arg0, in_p @ abi.arg1, in_l @ abi.arg2, in_rt @ abi.arg3
            let pva @ abi.s0, plen @ abi.s1, rmask @ abi.s2, hidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_l == 0 then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end
            if in_l >=u GFS_MAX_PATH then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(new_i: u64, res_e: u64), align 16
                pva = in_p
                plen = in_l
                rmask = in_rt

                a0 := in_dh
                a1 = typ.OBJ_DIR
                a2 = typ.RIGHT_READ
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                hidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                addr @a0, gfs_path1
                a1 := pva
                a2 := plen
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    mem64[stack + frame.res_e] = r0
                    goto .rel
                end

                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                a1:32 = mem32[t0 + GfsHandleRec.ino]
                t1:32 = mem32[t0 + GfsHandleRec.rights]
                // Check requested rights attenuation (if rmask == 0, inherit anchor rights)
                if rmask == 0 then
                    rmask := t1
                else
                    a0 = rmask
                    if_arch x86
                        not @t1
                    elseif_arch aarch64
                        mvn @t1, @t1
                    end
                    a0 &= t1
                    if a0 ~= 0 then
                        t0 = err.ERR_ACCESS
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                end

                addr @t0, gfs_root_va
                a0 = mem64[t0]
                addr @a2, gfs_path1
                a3 := plen
                invoke gfs_resolve_rel_path
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t0 = mem16[r0 + GfsInode.kind]
                if t0 ~= devt.GFS_INO_DIR then
                    t0 = err.ERR_NOT_FOUND
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                a0:32 = mem32[r0 + GfsInode.ino]
                a1 = devt.GFS_INO_DIR
                a2 := rmask
                invoke gfs_alloc_handle_locked
                mem64[stack + frame.new_i] = r0
                mem64[stack + frame.res_e] = r1

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                r1 = mem64[stack + frame.res_e]
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                a0 = typ.OBJ_DIR
                a1 = mem64[stack + frame.new_i]
                a2 := rmask
                invoke core.core_handle_alloc_cur
            .done:
            end
            ret
        end

    // ---- Syscall 0x51: dev_sys_dir_list(dir_h, out_va, out_len, cursor, cpu) -> (count, err) ----
    // Writes 64-byte DirEntry records {ino: u32, kind: u16, name_len: u8, pad: u8, name: u8[56]} (full 27B GFS names!)
    align 4
    contract dev_sys_dir_list
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 416
        stack_net 0
    end
    dev_sys_dir_list:
        do
            let in_dh @ abi.arg0, in_va @ abi.arg1, in_len @ abi.arg2, in_cur @ abi.arg3
            let uva @ abi.s0, ulen @ abi.s1, hidx @ abi.s2, cnt @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ent: u8[64], dino: u64, idx: u64), align 16
                uva = in_va
                ulen = in_len
                cnt = 0

                a0 := in_dh
                a1 = typ.OBJ_DIR
                movi @a2, typ.RIGHT_ENUMERATE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                hidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                t1:32 = mem32[t0 + GfsHandleRec.ino]
                mem64[stack + frame.dino] = t1

                t0 = 0
                mem64[stack + frame.idx] = t0
                while t0 <u GFS_MAX_INODES do
                    t1 = t0
                    t1 <<= 6
                    t1 += 64
                    addr @a0, gfs_root_va
                    a0 = mem64[a0]
                    t1 += a0
                    a0:32 = mem32[t1 + GfsInode.ino]
                    if a0:32 ~= 0 then
                        a1:32 = mem32[t1 + GfsInode.parent_ino]
                        a2 = mem64[stack + frame.dino]
                        if a1:32 == a2:32 then
                            if a0:32 ~= a2:32 then      // exclude root self-parent
                                a1 = cnt
                                a1 += 1
                                a1 <<= 6                // (cnt+1) * 64 (DirEntry.SIZE)
                                if a1 <=u ulen then
                                    addr_stack @a2, frame.ent
                                    mem32[a2 + devt.DirEntry.ino] = a0:32
                                    a0 = mem16[t1 + GfsInode.kind]
                                    mem16[a2 + devt.DirEntry.kind] = a0
                                    a0 = mem8[t1 + GfsInode.name_len]
                                    mem8[a2 + devt.DirEntry.name_len] = a0
                                    a0 = 0
                                    mem8[a2 + devt.DirEntry.pad] = a0
                                    a1 = 0
                                    t1 += GfsInode.name
                                    a2 += devt.DirEntry.name
                                    while a1 <u 27 do
                                        a0 = mem8[t1 + a1]
                                        mem8[a2 + a1] = a0
                                        a1 += 1
                                    end
                                    a0 = 0
                                    while a1 <u 56 do
                                        mem8[a2 + a1] = a0
                                        a1 += 1
                                    end
                                    a2 -= devt.DirEntry.name
                                    a0 = cnt
                                    a0 <<= 6
                                    a0 += uva
                                    a1 := a2
                                    a2 = devt.DirEntry.SIZE
                                    invoke uacc.copy_to_user
                                    if r0 == err.OK then
                                        cnt += 1
                                    end
                                end
                            end
                        end
                    end
                    t0 = mem64[stack + frame.idx]
                    t0 += 1
                    mem64[stack + frame.idx] = t0
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 := cnt
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- Syscall 0x52: dev_sys_file_open(dir_h, path_ptr, path_len, rights_mask, cpu) -> (file_h, err) ----
    align 4
    contract dev_sys_file_open
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    dev_sys_file_open:
        do
            let in_dh @ abi.arg0, in_p @ abi.arg1, in_l @ abi.arg2, in_rt @ abi.arg3
            let pva @ abi.s0, plen @ abi.s1, rmask @ abi.s2, hidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_l == 0 then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end
            if in_l >=u GFS_MAX_PATH then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(new_i: u64, res_e: u64), align 16
                pva = in_p
                plen = in_l
                rmask = in_rt

                a0 := in_dh
                a1 = typ.OBJ_DIR
                a2 = typ.RIGHT_READ
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                hidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                addr @a0, gfs_path1
                a1 := pva
                a2 := plen
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    mem64[stack + frame.res_e] = r0
                    goto .rel
                end

                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                a1:32 = mem32[t0 + GfsHandleRec.ino]
                t1:32 = mem32[t0 + GfsHandleRec.rights]
                if rmask == 0 then
                    rmask := t1
                else
                    a0 = rmask
                    if_arch x86
                        not @t1
                    elseif_arch aarch64
                        mvn @t1, @t1
                    end
                    a0 &= t1
                    if a0 ~= 0 then
                        t0 = err.ERR_ACCESS
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                end

                addr @t0, gfs_root_va
                a0 = mem64[t0]
                addr @a2, gfs_path1
                a3 := plen
                invoke gfs_resolve_rel_path
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t0 = mem16[r0 + GfsInode.kind]
                if t0 ~= devt.GFS_INO_FILE then
                    t0 = err.ERR_NOT_FOUND
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                a0:32 = mem32[r0 + GfsInode.ino]
                a1 = devt.GFS_INO_FILE
                a2 := rmask
                invoke gfs_alloc_handle_locked
                mem64[stack + frame.new_i] = r0
                mem64[stack + frame.res_e] = r1

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                r1 = mem64[stack + frame.res_e]
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                a0 = typ.OBJ_FILE
                a1 = mem64[stack + frame.new_i]
                a2 := rmask
                invoke core.core_handle_alloc_cur
            .done:
            end
            ret
        end

    // ---- Syscall 0x53: dev_sys_file_stat(file_h, out_stat_va, cpu) -> (32, err) ----
    align 4
    contract dev_sys_file_stat
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_sys_file_stat:
        do
            let in_fh @ abi.arg0, in_va @ abi.arg1
            let uva @ abi.s0, hidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(stbuf: u8[32]), align 16
                uva = in_va
                a0 := in_fh
                a1 = typ.OBJ_FILE
                a2 = typ.RIGHT_INSPECT
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                hidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                a1:32 = mem32[t0 + GfsHandleRec.ino]
                addr @t0, gfs_root_va
                a0 = mem64[t0]
                invoke gfs_find_inode_by_ino
                if r0 == 0 then
                    res = err.ERR_NOT_FOUND
                else
                    addr_stack @a2, frame.stbuf
                    t0:32 = mem32[r0 + GfsInode.ino]
                    mem64[a2 + devt.FileStat.ino] = t0
                    t0 = mem64[r0 + GfsInode.size_bytes]
                    mem64[a2 + devt.FileStat.size_bytes] = t0
                    t0 = mem16[r0 + GfsInode.kind]
                    mem32[a2 + devt.FileStat.kind] = t0:32
                    t0:32 = mem32[r0 + GfsInode.version]
                    mem32[a2 + devt.FileStat.version] = t0:32
                    addr @t0, gfs_gen
                    t0 = mem64[t0]
                    mem64[a2 + devt.FileStat.generation] = t0
                    res = err.OK
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end
                a0 := uva
                addr_stack @a1, frame.stbuf
                a2 = devt.FileStat.SIZE
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                else
                    r0 = devt.FileStat.SIZE
                    r1 = err.OK
                end
            .done:
            end
            ret
        end

    // ---- Syscall 0x54: dev_sys_fs_tx_begin(dir_h, flags, cpu) -> (tx_id, err) ----
    align 4
    contract dev_sys_fs_tx_begin
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    dev_sys_fs_tx_begin:
        do
            let in_dh @ abi.arg0, in_f @ abi.arg1
            let pidx @ abi.s0, saved @ abi.s1, txid @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_f ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                a0 := in_dh
                a1 = typ.OBJ_DIR
                a2 = typ.RIGHT_WRITE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                invoke core.core_cur_proc_job_idx
                pidx := r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                addr @t0, gfs_vol_dr
                t0 = mem64[t0]
                if t0 == 0 then
                    txid = 0
                    res = err.ERR_UNSUPPORTED
                    goto .rel
                end

                // Find free GfsTxRec slot (0..MAX_GFS_TX-1)
                a2 = 0
                while a2 <u MAX_GFS_TX do
                    t0 = a2
                    movi @t1, GfsTxRec.SIZE
                    t0 *= t1
                    addr @t1, gfs_tx_pool
                    t0 += t1
                    t1:32 = mem32[t0 + GfsTxRec.in_use]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + GfsTxRec.in_use] = t1:32
                        mem32[t0 + GfsTxRec.owner_proc] = pidx:32
                        t1 = 0
                        mem32[t0 + GfsTxRec.frozen] = t1:32
                        addr @t1, gfs_next_tx_id
                        txid = mem64[t1]
                        txid += 1
                        mem64[t1] = txid
                        mem64[t0 + GfsTxRec.tx_id] = txid
                        addr @t1, gfs_gen
                        t1 = mem64[t1]
                        mem64[t0 + GfsTxRec.base_gen] = t1
                        // Snapshot committed root & alloc into private tx staging pages!
                        res := t0                       // preserve tx rec ptr across gfs_page_copy!
                        a0 = mem64[res + GfsTxRec.root_va]
                        addr @a1, gfs_root_va
                        a1 = mem64[a1]
                        invoke gfs_page_copy
                        a0 = mem64[res + GfsTxRec.alloc_va]
                        addr @a1, gfs_alloc_va
                        a1 = mem64[a1]
                        invoke gfs_page_copy
                        res = err.OK
                        goto .rel
                    end
                    a2 += 1
                end
                txid = 0
                res = err.ERR_QUOTA

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 := txid
                r1 := res
            .done:
            end
            ret
        end

    // ---- Syscall 0x55: dev_sys_fs_tx_stage(dir_h, tx_id, op_desc_va, cpu) -> (0, err) ----
    // Stages CREATE_FILE, CREATE_DIR, WRITE_EXTENT (writes CoW data block immediately to unallocated block!), UNLINK, RENAME!
    align 4
    contract dev_sys_fs_tx_stage
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
    dev_sys_fs_tx_stage:
        do
            let in_dh @ abi.arg0, in_tx @ abi.arg1, in_op @ abi.arg2
            let txid @ abi.s0, opva @ abi.s1, hidx @ abi.s2, txp @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(op: u8[64], res_e: u64, dino: u64, blk_s: u64, pidx_s: u64), align 16
                txid = in_tx
                opva = in_op

                a0 := in_dh
                a1 = typ.OBJ_DIR
                a2 = typ.RIGHT_WRITE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                hidx := r0
                invoke core.core_cur_proc_job_idx
                mem64[stack + frame.pidx_s] = r0

                addr_stack @a0, frame.op
                a1 := opva
                a2 = devt.FsTxOp.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                // Locate active, unfrozen tx matching txid
                txp = 0
                a0 = 0
                while a0 <u MAX_GFS_TX do
                    t0 = a0
                    movi @t1, GfsTxRec.SIZE
                    t0 *= t1
                    addr @t1, gfs_tx_pool
                    t0 += t1
                    t1:32 = mem32[t0 + GfsTxRec.in_use]
                    if t1:32 ~= 0 then
                        t1 = mem64[t0 + GfsTxRec.tx_id]
                        if t1 == txid then
                            t1:32 = mem32[t0 + GfsTxRec.owner_proc]
                            a1 = mem64[stack + frame.pidx_s]
                            if t1:32 == a1:32 then
                                t1:32 = mem32[t0 + GfsTxRec.frozen]
                                if t1:32 == 0 then
                                    txp := t0
                                    break
                                end
                            end
                        end
                    end
                    a0 += 1
                end
                if txp == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end

                // Anchor dir inode
                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                t1:32 = mem32[t0 + GfsHandleRec.ino]
                mem64[stack + frame.dino] = t1

                // Copy path1 from user
                addr_stack @t0, frame.op
                a2:32 = mem32[t0 + devt.FsTxOp.path_len]
                if a2 == 0 then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                if a2 >=u GFS_MAX_PATH then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                addr @a0, gfs_path1
                a1 = mem64[t0 + devt.FsTxOp.path_ptr]
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    mem64[stack + frame.res_e] = r0
                    goto .rel
                end

                addr_stack @t0, frame.op
                t1:32 = mem32[t0 + devt.FsTxOp.opcode]
                if t1:32 == devt.FS_TX_OP_CREATE_FILE then
                    goto .do_create
                elseif t1:32 == devt.FS_TX_OP_CREATE_DIR then
                    goto .do_create
                elseif t1:32 == devt.FS_TX_OP_WRITE_EXTENT then
                    goto .do_write
                elseif t1:32 == devt.FS_TX_OP_UNLINK then
                    goto .do_unlink
                elseif t1:32 == devt.FS_TX_OP_RENAME then
                    goto .do_rename
                else
                    t1 = err.ERR_UNSUPPORTED
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end

            .do_create:
                // Reject creating inside an immutable or deleted directory
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = mem64[stack + frame.dino]
                invoke gfs_find_inode_by_ino
                if r0 == 0 then
                    t0 = err.ERR_NOT_FOUND
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                t0 = mem16[r0 + GfsInode.flags]
                t0 &= devt.GFS_INOF_IMMUTABLE
                if t0 ~= 0 then
                    t0 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                addr @a0, gfs_path1
                addr_stack @t0, frame.op
                a1:32 = mem32[t0 + devt.FsTxOp.path_len]
                invoke gfs_validate_single_name
                if r0 ~= err.OK then
                    mem64[stack + frame.res_e] = r0
                    goto .rel
                end
                // Check not already existing under anchor dir
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = mem64[stack + frame.dino]
                addr @a2, gfs_path1
                addr_stack @t0, frame.op
                a3:32 = mem32[t0 + devt.FsTxOp.path_len]
                invoke gfs_find_child
                if r0 ~= 0 then
                    t0 = err.ERR_EXISTS
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                // Find free inode slot in txp.root_va
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = 0
                while a1 <u GFS_MAX_INODES do
                    t0 = a1
                    t0 <<= 6
                    t0 += 64
                    t0 += a0
                    t1:32 = mem32[t0 + GfsInode.ino]
                    if t1:32 == 0 then
                        t1:32 = mem32[a0 + 20]          // next_ino
                        mem32[t0 + GfsInode.ino] = t1:32
                        t1:32 += 1
                        mem32[a0 + 20] = t1:32
                        t1 = mem64[stack + frame.dino]
                        mem32[t0 + GfsInode.parent_ino] = t1:32
                        addr_stack @a2, frame.op
                        t1:32 = mem32[a2 + devt.FsTxOp.opcode]
                        if t1:32 == devt.FS_TX_OP_CREATE_DIR then
                            t1 = devt.GFS_INO_DIR
                        else
                            t1 = devt.GFS_INO_FILE
                        end
                        mem16[t0 + GfsInode.kind] = t1
                        t1 = 0
                        mem16[t0 + GfsInode.flags] = t1
                        t1 = 1
                        mem32[t0 + GfsInode.version] = t1:32
                        t1 = 0
                        mem64[t0 + GfsInode.size_bytes] = t1
                        mem64[t0 + GfsInode.ext_block] = t1
                        mem32[t0 + GfsInode.ext_blocks] = t1:32
                        a3:32 = mem32[a2 + devt.FsTxOp.path_len]
                        mem8[t0 + GfsInode.name_len] = a3
                        addr @a2, gfs_path1
                        t0 += GfsInode.name
                        t1 = 0
                        while t1 <u a3 do
                            r0 = mem8[a2 + t1]
                            mem8[t0 + t1] = r0
                            t1 += 1
                        end
                        a0 = mem64[txp + GfsTxRec.root_va]
                        t1:32 = mem32[a0 + 16]          // inode_count
                        t1:32 += 1
                        mem32[a0 + 16] = t1:32
                        t1 = err.OK
                        mem64[stack + frame.res_e] = t1
                        goto .rel
                    end
                    a1 += 1
                end
                t1 = err.ERR_OOM
                mem64[stack + frame.res_e] = t1
                goto .rel

            .do_write:
                // Resolve target file in txp.root_va (must exist & be FILE; multi-block CoW direct <-> indirect!)
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = mem64[stack + frame.dino]
                addr @a2, gfs_path1
                addr_stack @t0, frame.op
                a3:32 = mem32[t0 + devt.FsTxOp.path_len]
                invoke gfs_resolve_rel_path
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t0 = mem16[r0 + GfsInode.kind]
                if t0 ~= devt.GFS_INO_FILE then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.res_e] = t0
                    goto .rel
                end
                a1 := r0
                a0 := txp
                addr_stack @a2, frame.op
                invoke gfs_write_extent_locked
                mem64[stack + frame.res_e] = r0
                goto .rel

            .do_unlink:
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = mem64[stack + frame.dino]
                addr @a2, gfs_path1
                addr_stack @t0, frame.op
                a3:32 = mem32[t0 + devt.FsTxOp.path_len]
                invoke gfs_resolve_rel_path
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t0 := r0
                mem64[stack + frame.dino] = t0
                a0:32 = mem32[t0 + GfsInode.ino]
                if a0:32 == 1 then
                    t1 = err.ERR_INVAL
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                // Reject unlinking an immutable inode OR inside an immutable parent directory!
                t1 = mem16[t0 + GfsInode.flags]
                t1 &= devt.GFS_INOF_IMMUTABLE
                if t1 ~= 0 then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                a0 = mem64[txp + GfsTxRec.root_va]
                a1:32 = mem32[t0 + GfsInode.parent_ino]
                invoke gfs_find_inode_by_ino
                if r0 ~= 0 then
                    t1 = mem16[r0 + GfsInode.flags]
                    t1 &= devt.GFS_INOF_IMMUTABLE
                    if t1 ~= 0 then
                        t1 = err.ERR_ACCESS
                        mem64[stack + frame.res_e] = t1
                        goto .rel
                    end
                end
                t0 = mem64[stack + frame.dino]
                a0:32 = mem32[t0 + GfsInode.ino]
                // Reject unlinking a non-empty directory so children are never orphaned!
                t1 = mem16[t0 + GfsInode.kind]
                if t1 == devt.GFS_INO_DIR then
                    a1 = 0
                    while a1 <u GFS_MAX_INODES do
                        a2 = a1
                        a2 <<= 6
                        t1 = mem64[txp + GfsTxRec.root_va]
                        a2 += t1
                        a2 += 64
                        t1:32 = mem32[a2 + GfsInode.ino]
                        if t1:32 ~= 0 then
                            if t1:32 ~= a0:32 then
                                t1:32 = mem32[a2 + GfsInode.parent_ino]
                                if t1:32 == a0:32 then
                                    t1 = err.ERR_BUSY
                                    mem64[stack + frame.res_e] = t1
                                    goto .rel
                                end
                            end
                        end
                        a1 += 1
                    end
                end
                t0 = mem64[stack + frame.dino]
                t1 = mem16[t0 + GfsInode.flags]
                t1 &= devt.GFS_INOF_INDIRECT
                if t1 ~= 0 then
                    // Free every data block referenced by GfsIndirectBlock, then the indirect block itself!
                    a0 = mem64[t0 + GfsInode.ext_block]
                    a1:32 = mem32[t0 + GfsInode.ino]
                    a2 = 0
                    invoke gfs_load_validate_indir_locked
                    if r0 ~= err.OK then
                        mem64[stack + frame.res_e] = r0
                        goto .rel
                    end
                    addr @t0, gfs_ind_va
                    t0 = mem64[t0]
                    a3:32 = mem32[t0 + devt.GfsIndirectBlock.block_count]
                    a2 = 0
                    while a2 <u a3 do
                        addr @t0, gfs_ind_va
                        t0 = mem64[t0]
                        t1 = a2
                        t1 <<= 3
                        t1 += devt.GfsIndirectBlock.blocks
                        a1 = mem64[t0 + t1]
                        if a1 ~= 0 then
                            mem64[stack + frame.blk_s] = a2
                            a0 = mem64[txp + GfsTxRec.alloc_va]
                            invoke gfs_free_blk_tx_locked
                            a2 = mem64[stack + frame.blk_s]
                            addr @t0, gfs_ind_va
                            t0 = mem64[t0]
                            a3:32 = mem32[t0 + devt.GfsIndirectBlock.block_count]
                        end
                        a2 += 1
                    end
                end
                t0 = mem64[stack + frame.dino]
                a1 = mem64[t0 + GfsInode.ext_block]
                if a1 ~= 0 then
                    a0 = mem64[txp + GfsTxRec.alloc_va]
                    invoke gfs_free_blk_tx_locked
                end
                t0 = mem64[stack + frame.dino]
                t1 = 0
                mem32[t0 + GfsInode.ino] = t1:32
                mem16[t0 + GfsInode.flags] = t1
                a0 = mem64[txp + GfsTxRec.root_va]
                t1:32 = mem32[a0 + 16]                  // inode_count
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[a0 + 16] = t1:32
                end
                t1 = err.OK
                mem64[stack + frame.res_e] = t1
                goto .rel

            .do_rename:
                // Copy dst_path into gfs_path2 & validate confinement on BOTH endpoints!
                addr_stack @t0, frame.op
                a2:32 = mem32[t0 + devt.FsTxOp.dst_len]
                if a2 == 0 then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                if a2 >=u GFS_MAX_PATH then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                addr @a0, gfs_path2
                a1 = mem64[t0 + devt.FsTxOp.dst_ptr]
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    mem64[stack + frame.res_e] = r0
                    goto .rel
                end
                addr @a0, gfs_path2
                addr_stack @t0, frame.op
                a1:32 = mem32[t0 + devt.FsTxOp.dst_len]
                invoke gfs_validate_single_name
                if r0 ~= err.OK then
                    mem64[stack + frame.res_e] = r0
                    goto .rel
                end
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = mem64[stack + frame.dino]
                addr @a2, gfs_path1
                addr_stack @t0, frame.op
                a3:32 = mem32[t0 + devt.FsTxOp.path_len]
                invoke gfs_resolve_rel_path
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                mem64[stack + frame.dino] = r0
                t1 = mem16[r0 + GfsInode.flags]
                t1 &= devt.GFS_INOF_IMMUTABLE
                if t1 ~= 0 then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                a1:32 = mem32[r0 + GfsInode.parent_ino]
                a0 = mem64[txp + GfsTxRec.root_va]
                invoke gfs_find_inode_by_ino
                if r0 ~= 0 then
                    t1 = mem16[r0 + GfsInode.flags]
                    t1 &= devt.GFS_INOF_IMMUTABLE
                    if t1 ~= 0 then
                        t1 = err.ERR_ACCESS
                        mem64[stack + frame.res_e] = t1
                        goto .rel
                    end
                end
                // Reject collision with an existing sibling of the same name
                t0 = mem64[stack + frame.dino]
                a0 = mem64[txp + GfsTxRec.root_va]
                a1:32 = mem32[t0 + GfsInode.parent_ino]
                addr @a2, gfs_path2
                addr_stack @t1, frame.op
                a3:32 = mem32[t1 + devt.FsTxOp.dst_len]
                invoke gfs_find_child
                if r0 ~= 0 then
                    t1 = err.ERR_EXISTS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                t0 = mem64[stack + frame.dino]
                addr_stack @a0, frame.op
                a3:32 = mem32[a0 + devt.FsTxOp.dst_len]
                mem8[t0 + GfsInode.name_len] = a3
                addr @a2, gfs_path2
                t0 += GfsInode.name
                t1 = 0
                while t1 <u a3 do
                    r0 = mem8[a2 + t1]
                    mem8[t0 + t1] = r0
                    t1 += 1
                end
                t1 = err.OK
                mem64[stack + frame.res_e] = t1

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 = 0
                r1 = mem64[stack + frame.res_e]
            .done:
            end
            ret
        end

    // ---- Syscall 0x56: dev_sys_fs_tx_commit(dir_h, tx_id, port_h, user_key, flags, cpu) -> (req_id, err) ----
    // Strict 4-step crash-safe CoW commit barrier with alternating 4 KiB CRC32C superblocks & FI_GFS_POWER_CUT!
    align 4
    contract dev_sys_fs_tx_commit
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    dev_sys_fs_tx_commit:
        do
            let in_dh @ abi.arg0, in_tx @ abi.arg1, in_ph @ abi.arg2, in_uk @ abi.arg3, in_f @ abi.arg4
            let txid @ abi.s0, pt_i @ abi.s1, txp @ abi.s2, saved @ abi.s3, new_gen @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_f ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(uk_s: u64, rid_s: u64, ev: u8[64], r_blk: u64, a_blk: u64, status: u64, dr_s: u64, pidx_s: u64), align 16
                txid = in_tx
                pt_i = in_ph                            // preserve port_h across first resolve!
                new_gen = 0
                mem64[stack + frame.uk_s] = in_uk

                // Resolve Dir (RIGHT_FLUSH) and Port (RIGHT_WRITE)
                a0 := in_dh
                a1 = typ.OBJ_DIR
                movi @a2, typ.RIGHT_FLUSH
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                invoke core.core_cur_proc_job_idx
                mem64[stack + frame.pidx_s] = r0
                a0 := pt_i
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WRITE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_i := r0

                // Reserve 1 CQ credit upfront on Port (ERR_AGAIN if full!)
                a0 := pt_i
                a1 = 1
                a2 = 0
                invoke core.core_port_reserve_credits
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.rid_s] = r0

                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                // Find active tx matching txid
                txp = 0
                a0 = 0
                while a0 <u MAX_GFS_TX do
                    t0 = a0
                    movi @t1, GfsTxRec.SIZE
                    t0 *= t1
                    addr @t1, gfs_tx_pool
                    t0 += t1
                    t1:32 = mem32[t0 + GfsTxRec.in_use]
                    if t1:32 ~= 0 then
                        t1 = mem64[t0 + GfsTxRec.tx_id]
                        if t1 == txid then
                            t1:32 = mem32[t0 + GfsTxRec.owner_proc]
                            a1 = mem64[stack + frame.pidx_s]
                            if t1:32 == a1:32 then
                                txp := t0
                                break
                            end
                        end
                    end
                    a0 += 1
                end
                if txp == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.status] = t0
                    goto .post
                end

                // Reject poisoned or already-frozen tx!
                t1:32 = mem32[txp + GfsTxRec.frozen]
                if t1:32 ~= 0 then
                    t0 = 0
                    mem32[txp + GfsTxRec.in_use] = t0:32
                    t0 = err.ERR_IO
                    mem64[stack + frame.status] = t0
                    goto .post
                end

                // Freeze tx & check whole-volume generation conflict (v1/v2 serialized rule!)
                t1 = 1
                mem32[txp + GfsTxRec.frozen] = t1:32
                t0 = mem64[txp + GfsTxRec.base_gen]
                addr @t1, gfs_gen
                t1 = mem64[t1]
                if t0 ~= t1 then
                    t0 = 0
                    mem32[txp + GfsTxRec.in_use] = t0:32
                    t0 = err.ERR_CONFLICT
                    mem64[stack + frame.status] = t0
                    goto .post
                end

                addr @t0, gfs_vol_dr
                t0 = mem64[t0]
                mem64[stack + frame.dr_s] = t0
                new_gen = t1
                new_gen += 1

                // STEP 1: Allocate fresh CoW Root & Alloc blocks, compute CRC32C, write BOTH to VirtIO-Blk!
                a0 = mem64[txp + GfsTxRec.alloc_va]
                invoke gfs_alloc_blk_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.status] = r1
                    goto .abort_tx
                end
                mem64[stack + frame.r_blk] = r0
                a0 = mem64[txp + GfsTxRec.alloc_va]
                invoke gfs_alloc_blk_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.status] = r1
                    goto .abort_tx
                end
                mem64[stack + frame.a_blk] = r0

                // Retire outgoing committed Root & Alloc blocks in tx_alloc_va (protected until commit by gfs_alloc_va!)
                addr @t0, gfs_cur_root_blk
                a1 = mem64[t0]
                if a1 >=u 2 then
                    a0 = mem64[txp + GfsTxRec.alloc_va]
                    invoke gfs_free_blk_tx_locked
                end
                addr @t0, gfs_cur_alloc_blk
                a1 = mem64[t0]
                if a1 >=u 2 then
                    a0 = mem64[txp + GfsTxRec.alloc_va]
                    invoke gfs_free_blk_tx_locked
                end

                // Finalize RootBlock header + CRC32C -> write to r_blk
                a0 = mem64[txp + GfsTxRec.root_va]
                mem64[a0 + 8] = new_gen
                t1 = 0
                mem32[a0 + 24] = t1:32
                movi @a1, 4096
                invoke crc.crc32c_hash
                t0 = mem64[txp + GfsTxRec.root_va]
                mem32[t0 + 24] = r0:32
                addr @t1, gfs_io_va
                a0 = mem64[t1]
                a1 := t0
                invoke gfs_page_copy
                a0 = mem64[stack + frame.dr_s]
                a1 = VIRTIO_BLK_T_OUT
                a2 = mem64[stack + frame.r_blk]
                addr @t1, gfs_io_pa
                a3 = mem64[t1]
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.status] = r0
                    goto .abort_tx
                end

                // Finalize AllocBlock header + CRC32C -> write to a_blk
                a0 = mem64[txp + GfsTxRec.alloc_va]
                mem64[a0 + 8] = new_gen
                t1 = 0
                mem32[a0 + 32] = t1:32
                movi @a1, 4096
                invoke crc.crc32c_hash
                t0 = mem64[txp + GfsTxRec.alloc_va]
                mem32[t0 + 32] = r0:32
                addr @t1, gfs_io_va
                a0 = mem64[t1]
                a1 := t0
                invoke gfs_page_copy
                a0 = mem64[stack + frame.dr_s]
                a1 = VIRTIO_BLK_T_OUT
                a2 = mem64[stack + frame.a_blk]
                addr @t1, gfs_io_pa
                a3 = mem64[t1]
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.status] = r0
                    goto .abort_tx
                end

                // FI_GFS_POWER_CUT mode 1: cut BEFORE Flush 1 (superblocks untouched!)
                t0 = mem64[stack + frame.dr_s]
                t1:32 = mem32[t0 + DevRec.fi_gfs_cut]
                if t1:32 == 1 then
                    t1 = 0
                    mem32[t0 + DevRec.fi_gfs_cut] = t1:32
                    t1 = err.ERR_IO
                    mem64[stack + frame.status] = t1
                    goto .abort_tx
                end

                // STEP 2: Pre-Superblock Media Flush Barrier!
                a0 = mem64[stack + frame.dr_s]
                a1 = VIRTIO_BLK_T_FLUSH
                a2 = 0
                a3 = 0
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.status] = r0
                    goto .abort_tx
                end

                // STEP 3: Build alternating 4 KiB GfsSuperblock (slot = new_gen & 1) + CRC32C!
                addr @t1, gfs_io_va
                a0 = mem64[t1]
                invoke gfs_page_zero
                addr @t1, gfs_io_va
                t0 = mem64[t1]
                movi @t1, devt.GFS_SUPER_MAGIC
                mem64[t0 + devt.GfsSuperblock.magic] = t1
                // Use GFS_VERSION_2 ONLY if any live inode uses GFS_INOF_INDIRECT (pure v1 stays byte-identical!)
                a2 = devt.GFS_VERSION_1
                a0 = mem64[txp + GfsTxRec.root_va]
                a1 = 0
                while a1 <u GFS_MAX_INODES do
                    a3 = a1
                    a3 <<= 6
                    a3 += 64
                    a3 += a0
                    t1:32 = mem32[a3 + GfsInode.ino]
                    if t1:32 ~= 0 then
                        t1 = mem16[a3 + GfsInode.flags]
                        t1 &= devt.GFS_INOF_INDIRECT
                        if t1 ~= 0 then
                            a2 = devt.GFS_VERSION_2
                            break
                        end
                    end
                    a1 += 1
                end
                mem32[t0 + devt.GfsSuperblock.version] = a2:32
                movi @t1, devt.GFS_BLOCK_SIZE
                mem32[t0 + devt.GfsSuperblock.block_size] = t1:32
                mem64[t0 + devt.GfsSuperblock.generation] = new_gen
                t1 = mem64[stack + frame.r_blk]
                mem64[t0 + devt.GfsSuperblock.root_tree_lba] = t1
                t1 = mem64[stack + frame.a_blk]
                mem64[t0 + devt.GfsSuperblock.alloc_tree_lba] = t1
                addr @t1, gfs_total_blks
                t1 = mem64[t1]
                mem64[t0 + devt.GfsSuperblock.total_blocks] = t1
                t1 = mem64[txp + GfsTxRec.alloc_va]
                t1 = mem64[t1 + 24]                     // free_blocks
                mem64[t0 + devt.GfsSuperblock.free_blocks] = t1
                t1 = devt.GFS_F_CLEAN
                mem32[t0 + devt.GfsSuperblock.flags] = t1:32
                a0 := t0
                a1 = devt.GfsSuperblock.SIZE
                invoke crc.crc32c_hash
                addr @t1, gfs_io_va
                t0 = mem64[t1]
                mem32[t0 + devt.GfsSuperblock.crc32c] = r0:32

                // FI_GFS_POWER_CUT mode 2: inject TORN superblock write (corrupt bytes [64..128) so CRC32C fails!)
                t1 = mem64[stack + frame.dr_s]
                a0:32 = mem32[t1 + DevRec.fi_gfs_cut]
                if a0:32 == 2 then
                    movi @a1, 0xbad0beefdeadc0de
                    mem64[t0 + 64] = a1
                    mem64[t0 + 72] = a1
                end

                a0 = mem64[stack + frame.dr_s]
                a1 = VIRTIO_BLK_T_OUT
                a2 = new_gen
                a2 &= 1                                 // alternating Block 0 or Block 1!
                addr @t1, gfs_io_pa
                a3 = mem64[t1]
                invoke gfs_blk_io_locked
                mem64[stack + frame.status] = r0

                t1 = mem64[stack + frame.dr_s]
                a0:32 = mem32[t1 + DevRec.fi_gfs_cut]
                if a0:32 == 2 then
                    a0 = 0
                    mem32[t1 + DevRec.fi_gfs_cut] = a0:32
                    a0 = err.ERR_IO
                    mem64[stack + frame.status] = a0
                    goto .abort_tx
                end
                t0 = mem64[stack + frame.status]
                if t0 ~= err.OK then
                    goto .abort_tx
                end

                // FI_GFS_POWER_CUT mode 3: cut BEFORE Flush 2 (valid new superblock IS on disk!)
                t1 = mem64[stack + frame.dr_s]
                a0:32 = mem32[t1 + DevRec.fi_gfs_cut]
                if a0:32 == 3 then
                    a0 = 0
                    mem32[t1 + DevRec.fi_gfs_cut] = a0:32
                    a0 = err.ERR_IO
                    mem64[stack + frame.status] = a0
                    goto .abort_tx
                end

                // STEP 4: Post-Superblock Media Flush Barrier -> Publish committed generation!
                a0 = mem64[stack + frame.dr_s]
                a1 = VIRTIO_BLK_T_FLUSH
                a2 = 0
                a3 = 0
                invoke gfs_blk_io_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.status] = r0
                    goto .abort_tx
                end

                addr @t0, gfs_gen
                mem64[t0] = new_gen
                t1 = mem64[stack + frame.r_blk]
                addr @t0, gfs_cur_root_blk
                mem64[t0] = t1
                t1 = mem64[stack + frame.a_blk]
                addr @t0, gfs_cur_alloc_blk
                mem64[t0] = t1
                addr @t0, gfs_root_va
                a0 = mem64[t0]
                a1 = mem64[txp + GfsTxRec.root_va]
                invoke gfs_page_copy
                addr @t0, gfs_alloc_va
                a0 = mem64[t0]
                a1 = mem64[txp + GfsTxRec.alloc_va]
                invoke gfs_page_copy
                t0 = err.OK
                mem64[stack + frame.status] = t0

            .abort_tx:
                t0 = 0
                mem32[txp + GfsTxRec.in_use] = t0:32

            .post:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                // Post terminal PORT_EV_COMPLETE consuming our reserved CQ credit!
                addr_stack @a1, frame.ev
                a2 = 0
                t1 = 0
                while a2 <u 64 do
                    mem64[a1 + a2] = t1
                    a2 += 8
                end
                t1 = mem64[stack + frame.uk_s]
                mem64[a1 + ipc.PortEvent.user_key] = t1
                t1 = mem64[stack + frame.rid_s]
                mem64[a1 + ipc.PortEvent.req_id] = t1
                t1 = ipc.PORT_EV_COMPLETE
                mem16[a1 + ipc.PortEvent.kind] = t1
                t1 = mem64[stack + frame.status]
                mem32[a1 + ipc.PortEvent.status] = t1:32
                if t1 == err.OK then
                    mem64[a1 + ipc.PortEvent.result0] = new_gen
                end
                a0 := pt_i
                a2 = 1
                invoke core.core_port_post_reserved_ev

                r0 = mem64[stack + frame.rid_s]
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- Syscall 0x57: dev_sys_fs_tx_abort(dir_h, tx_id, cpu) -> (0, err) ----
    align 4
    contract dev_sys_fs_tx_abort
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    dev_sys_fs_tx_abort:
        do
            let in_dh @ abi.arg0, in_tx @ abi.arg1
            let txid @ abi.s0, saved @ abi.s1, pidx @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                txid = in_tx
                a0 := in_dh
                a1 = typ.OBJ_DIR
                a2 = 0
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                invoke core.core_cur_proc_job_idx
                pidx := r0
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                a0 = 0
                while a0 <u MAX_GFS_TX do
                    t0 = a0
                    movi @t1, GfsTxRec.SIZE
                    t0 *= t1
                    addr @t1, gfs_tx_pool
                    t0 += t1
                    t1:32 = mem32[t0 + GfsTxRec.in_use]
                    if t1:32 ~= 0 then
                        t1 = mem64[t0 + GfsTxRec.tx_id]
                        if t1 == txid then
                            t1:32 = mem32[t0 + GfsTxRec.owner_proc]
                            if t1:32 == pidx:32 then
                                t1 = 0
                                mem32[t0 + GfsTxRec.in_use] = t1:32
                            end
                        end
                    end
                    a0 += 1
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- Syscall 0x58: dev_sys_file_as_vmo(file_h, flags, cpu) -> (ro_vmo_h, err) ----
    // Reads file's CoW direct or indirect extents (up to 64 pages = 256 KiB) into a strictly NX VMO_KIND_FILE_RO!
    align 4
    contract dev_sys_file_as_vmo
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    dev_sys_file_as_vmo:
        do
            let in_fh @ abi.arg0, in_f @ abi.arg1
            let hidx @ abi.s0, jidx @ abi.s1, saved @ abi.s2, vidx @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_f ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pva: u64, np_s: u64, ecnt_s: u64, pg_s: u64), align 16
                a0 := in_fh
                a1 = typ.OBJ_FILE
                a2 = typ.RIGHT_READ
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                hidx := r0
                invoke core.core_cur_proc_job_idx
                jidx := r1

                // Phase 1: Inspect file size under dev_lock to compute required VMO page count (1..64)
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                a1:32 = mem32[t0 + GfsHandleRec.ino]
                addr @t0, gfs_root_va
                a0 = mem64[t0]
                invoke gfs_find_inode_by_ino
                if r0 == 0 then
                    res = err.ERR_NOT_FOUND
                else
                    t0 = mem64[r0 + GfsInode.size_bytes]
                    if t0 == 0 then
                        t0 = 1
                    else
                        movi @t1, 4095
                        t0 += t1
                        t0 >>= 12
                    end
                    movi @t1, devt.GFS_FILE_VMO_MAX_PAGES
                    if t0 >u t1 then
                        res = err.ERR_RANGE
                    else
                        mem64[stack + frame.np_s] = t0
                        res = err.OK
                    end
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end

                // Phase 2: Create zeroed immutable VMO_KIND_FILE_RO BEFORE dev_lock (lock order: core(1) < dev(2)!)
                a0 := jidx
                a1 = 0                                  // zero-filled; populated under dev_lock below
                a2 = mem64[stack + frame.np_s]
                invoke core.core_vmo_create_file_ro
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vidx := r0
                a0 := vidx
                invoke core.core_vmo_inspect
                mem64[stack + frame.pva] = r0

                // Phase 3: Re-acquire dev_lock, re-resolve inode & bounce-copy all direct or indirect pages!
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                t0 = hidx
                t0 <<= 4
                addr @t1, gfs_handles
                t0 += t1
                a1:32 = mem32[t0 + GfsHandleRec.ino]
                addr @t0, gfs_root_va
                a0 = mem64[t0]
                invoke gfs_find_inode_by_ino
                if r0 == 0 then
                    res = err.ERR_NOT_FOUND
                    goto .rel
                end
                t0 = mem64[r0 + GfsInode.size_bytes]
                if t0 ~= 0 then
                    movi @t1, 4095
                    t0 += t1
                    t0 >>= 12
                end
                t1 = mem64[stack + frame.np_s]
                if t0 >u t1 then
                    res = err.ERR_CONFLICT              // file grew concurrently beyond VMO size!
                    goto .rel
                end
                mem64[stack + frame.ecnt_s] = t0

                t1 = mem16[r0 + GfsInode.flags]
                t1 &= devt.GFS_INOF_INDIRECT
                if t1 ~= 0 then
                    // Indirect multi-block file: load & validate GfsIndirectBlock, then read each non-zero data block!
                    a1:32 = mem32[r0 + GfsInode.ino]
                    a0 = mem64[r0 + GfsInode.ext_block]
                    a2 = mem64[stack + frame.ecnt_s]
                    invoke gfs_load_validate_indir_locked
                    if r0 ~= err.OK then
                        res := r0
                        goto .rel
                    end
                    t0 = 0
                    mem64[stack + frame.pg_s] = t0
                    t1 = mem64[stack + frame.ecnt_s]
                    while t0 <u t1 do
                        addr @t1, gfs_ind_va
                        t1 = mem64[t1]
                        a0 = t0
                        a0 <<= 3
                        a0 += devt.GfsIndirectBlock.blocks
                        a2 = mem64[t1 + a0]
                        if a2 ~= 0 then
                            addr @t1, gfs_vol_dr
                            a0 = mem64[t1]
                            a1 = VIRTIO_BLK_T_IN
                            addr @t1, gfs_data_pa
                            a3 = mem64[t1]
                            invoke gfs_blk_io_locked
                            if r0 ~= err.OK then
                                res := r0
                                goto .rel
                            end
                            t0 = mem64[stack + frame.pg_s]
                            t0 <<= 3
                            t1 = mem64[stack + frame.pva]
                            a0 = mem64[t1 + t0]
                            movi @t1, typ.GROUDON_HHDM_BASE
                            a0 += t1
                            addr @t1, gfs_data_va
                            a1 = mem64[t1]
                            invoke gfs_page_copy
                        end
                        t0 = mem64[stack + frame.pg_s]
                        t0 += 1
                        mem64[stack + frame.pg_s] = t0
                        t1 = mem64[stack + frame.ecnt_s]
                    end
                else
                    t0 = mem64[stack + frame.ecnt_s]
                    if t0 ~= 0 then
                        a2 = mem64[r0 + GfsInode.ext_block]
                        if a2 ~= 0 then
                            addr @t0, gfs_vol_dr
                            a0 = mem64[t0]
                            a1 = VIRTIO_BLK_T_IN
                            addr @t0, gfs_data_pa
                            a3 = mem64[t0]
                            invoke gfs_blk_io_locked
                            if r0 ~= err.OK then
                                res := r0
                                goto .rel
                            end
                            t0 = mem64[stack + frame.pva]
                            a0 = mem64[t0 + 0]
                            movi @t1, typ.GROUDON_HHDM_BASE
                            a0 += t1
                            addr @t1, gfs_data_va
                            a1 = mem64[t1]
                            invoke gfs_page_copy
                        end
                    end
                end
                res = err.OK

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                if res ~= err.OK then
                    a0 := vidx
                    invoke core.core_vmo_ref_dec
                    r0 = 0
                    r1 := res
                    goto .done
                end

                a0 = typ.OBJ_VMOBJ
                a1 := vidx
                a2 = typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                invoke core.core_handle_alloc_cur
                if r1 ~= err.OK then
                    res := r1
                    a0 := vidx
                    invoke core.core_vmo_ref_dec
                    r0 = 0
                    r1 := res
                end
            .done:
            end
            ret
        end

    // =========================================================================
    // Display (GOP WC + VirtIO-GPU 2D), PresentEndpoint (2-Credit) & Input (B1)
    // =========================================================================

    // disp_import_backing_locked(arg0=vmo_idx) -> (ret0=backing_id, ret1=err)
    align 4
    contract disp_import_backing_locked
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    disp_import_backing_locked:
        do
            let in_v @ abi.arg0, vidx @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                vidx = in_v
                a0 := vidx
                invoke core.core_vmo_inspect            // r0 = pages_pa_va, r1 = page_count
                if r0 == 0 then
                    r1 = err.ERR_INVAL
                    goto .done
                end
                a2 := r1
                a2 <<= typ.PAGE_SHIFT                   // size_bytes (before touching a1!)
                a1 := r0                                // pages_pa_va

                // Deduplicate: reuse existing backing if this vmo_idx is already imported
                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    t1 = t0
                    t1 <<= 5                            // * DispBacking.SIZE (32)
                    addr @r0, disp_backings
                    t1 += r0
                    r0:32 = mem32[t1 + DispBacking.in_use]
                    if r0:32 ~= 0 then
                        r0:32 = mem32[t1 + DispBacking.vmo_idx]
                        if r0:32 == vidx:32 then
                            r0 = mem64[t1 + DispBacking.backing_id]
                            r1 = err.ERR_EXISTS         // signal dedup hit so caller drops extra VMO ref!
                            goto .done
                        end
                    end
                    t0 += 1
                end

                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    t1 = t0
                    t1 <<= 5                            // * DispBacking.SIZE (32)
                    addr @r0, disp_backings
                    t1 += r0
                    r0:32 = mem32[t1 + DispBacking.in_use]
                    if r0:32 == 0 then
                        r0 = 1
                        mem32[t1 + DispBacking.in_use] = r0:32
                        mem32[t1 + DispBacking.vmo_idx] = vidx:32
                        mem64[t1 + DispBacking.pages_pa_va] = a1
                        mem64[t1 + DispBacking.size_bytes] = a2
                        addr @r0, disp_next_bid
                        r1 = mem64[r0]
                        r1 += 1
                        mem64[r0] = r1
                        mem64[t1 + DispBacking.backing_id] = r1
                        r0 := r1
                        r1 = err.OK
                        goto .done
                    end
                    t0 += 1
                end
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // virtio_gpu_cmd_locked(arg0=dr, arg1=req_len, arg2=resp_len) -> ret0=err
    // Submits req at dr.scratch_pa[0..req_len), expects 24B+ resp at dr.scratch_pa[0x200..]!
    align 4
    contract virtio_gpu_cmd_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    virtio_gpu_cmd_locked:
        do
            let in_dr @ abi.arg0, in_rql @ abi.arg1, in_rsl @ abi.arg2
            let dr @ abi.s0, qva @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                qva = mem64[dr + DevRec.q0_va]
                t0 = mem64[dr + DevRec.scratch_pa]
                // desc[0]: request (device-readable, NEXT -> 1)
                mem64[qva + 0] = t0
                mem32[qva + 8] = in_rql:32
                t1 = VIRTQ_DESC_F_NEXT
                mem16[qva + 12] = t1
                t1 = 1
                mem16[qva + 14] = t1
                // desc[1]: response (device-writable @ scratch_pa + 0x200)
                t0 += 0x200
                mem64[qva + 16] = t0
                mem32[qva + 24] = in_rsl:32
                t1 = VIRTQ_DESC_F_WRITE
                mem16[qva + 28] = t1
                t1 = 0
                mem16[qva + 30] = t1

                a0 := dr
                a1 = 0
                invoke virtio_q0_kick_and_wait
            end
            ret
        end

    // virtio_gpu_att_cmd_locked(arg0=dr, arg1=req_len, arg2=resp_len) -> ret0=err
    // Submits req at disp_gpu_att_pa[0..req_len), expects resp at disp_gpu_att_pa + 0x3F00!
    align 4
    contract virtio_gpu_att_cmd_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    virtio_gpu_att_cmd_locked:
        do
            let in_dr @ abi.arg0, in_rql @ abi.arg1, in_rsl @ abi.arg2
            let dr @ abi.s0, qva @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                qva = mem64[dr + DevRec.q0_va]
                addr @t0, disp_gpu_att_pa
                t0 = mem64[t0]
                // desc[0]: request (device-readable, NEXT -> 1)
                mem64[qva + 0] = t0
                mem32[qva + 8] = in_rql:32
                t1 = VIRTQ_DESC_F_NEXT
                mem16[qva + 12] = t1
                t1 = 1
                mem16[qva + 14] = t1
                // desc[1]: response (device-writable @ disp_gpu_att_pa + DISP_GPU_ATT_RESP_OFF)
                movi @t1, devt.DISP_GPU_ATT_RESP_OFF
                t0 += t1
                mem64[qva + 16] = t0
                mem32[qva + 24] = in_rsl:32
                t1 = VIRTQ_DESC_F_WRITE
                mem16[qva + 28] = t1
                t1 = 0
                mem16[qva + 30] = t1

                a0 := dr
                a1 = 0
                invoke virtio_q0_kick_and_wait
            end
            ret
        end

    // disp_gop_blit_locked(arg0=dr, arg1=bk, arg2=preq_ptr, arg3=dmg_ptr, arg4=dmg_cnt)
    // Multi-page per-rect scanline blitter from VMO backing pages into UEFI GOP WC framebuffer.
    align 4
    contract disp_gop_blit_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    disp_gop_blit_locked:
        do
            let in_dr @ abi.arg0, in_bk @ abi.arg1, in_req @ abi.arg2, in_dmg @ abi.arg3, in_dcnt @ abi.arg4
            let y @ abi.s0, src_off @ abi.s1, dst_va @ abi.s2, rem @ abi.s3, pages_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fb_va: u64, fb_cap: u64, fb_pitch: u64, req_stride: u64, req_boff: u64, max_w: u64, max_h: u64, dmg_p: u64, dmg_n: u64, ri: u64, rx_b: u64, rw_b: u64, y_end: u64), align 16
                t0 = mem64[in_dr + DevRec.fb_va]
                if t0 == 0 then
                    goto .done
                end
                mem64[stack + frame.fb_va] = t0
                t0 = mem64[in_dr + DevRec.cap_bytes]
                mem64[stack + frame.fb_cap] = t0
                t0:32 = mem32[in_dr + DevRec.aux1]          // fb_pitch
                if t0 == 0 then
                    goto .done
                end
                mem64[stack + frame.fb_pitch] = t0
                t1:32 = mem32[in_dr + DevRec.aux0]          // fb_h
                if t1 == 0 then
                    goto .done
                end

                pages_va = mem64[in_bk + DispBacking.pages_pa_va]
                mem64[stack + frame.dmg_p] = in_dmg
                mem64[stack + frame.dmg_n] = in_dcnt

                // max_h = min(req.height, fb_h)
                a3:32 = mem32[in_req + devt.PresentReq.height]
                if a3 >u t1 then
                    a3 = t1
                end
                mem64[stack + frame.max_h] = a3

                // req_stride & req_boff
                a3:32 = mem32[in_req + devt.PresentReq.stride_bytes]
                mem64[stack + frame.req_stride] = a3
                t1 = mem64[in_req + devt.PresentReq.byte_offset]
                mem64[stack + frame.req_boff] = t1

                // max_w (in pixels) = min(req.width, fb_w, req_stride>>2, fb_pitch>>2)
                t1:32 = mem32[in_req + devt.PresentReq.width]
                a2 = a3
                a2 >>= 2
                if t1 >u a2 then
                    t1 = a2
                end
                a2 = t0
                a2 >>= 2
                if t1 >u a2 then
                    t1 = a2
                end
                a2:32 = mem32[in_dr + DevRec.block_bytes]   // fb_w
                if a2 ~= 0 then
                    if t1 >u a2 then
                        t1 = a2
                    end
                end
                if t1 == 0 then
                    goto .done
                end
                mem64[stack + frame.max_w] = t1

                // Loop over damage rects (or 1 full-frame rect if dmg_n == 0)
                t0 = 0
                mem64[stack + frame.ri] = t0
            .rect_loop:
                a0 = mem64[stack + frame.dmg_n]
                if a0 == 0 then
                    t0 = 0
                    mem64[stack + frame.rx_b] = t0
                    t1 = mem64[stack + frame.max_w]
                    t1 <<= 2
                    mem64[stack + frame.rw_b] = t1
                    y = 0
                    t1 = mem64[stack + frame.max_h]
                    mem64[stack + frame.y_end] = t1
                else
                    t0 = mem64[stack + frame.ri]
                    if t0 >=u a0 then
                        goto .done_rects
                    end
                    t0 <<= 4                                // * RectU32.SIZE (16)
                    t1 = mem64[stack + frame.dmg_p]
                    t0 += t1
                    a0:32 = mem32[t0 + devt.RectU32.x]
                    a1:32 = mem32[t0 + devt.RectU32.y]
                    a2:32 = mem32[t0 + devt.RectU32.w]
                    a3:32 = mem32[t0 + devt.RectU32.h]
                    t0 = mem64[stack + frame.max_w]
                    if a0 >=u t0 then
                        goto .next_rect
                    end
                    t1 = mem64[stack + frame.max_h]
                    if a1 >=u t1 then
                        goto .next_rect
                    end
                    if a2 == 0 then
                        goto .next_rect
                    end
                    if a3 == 0 then
                        goto .next_rect
                    end
                    t0 -= a0
                    if a2 >u t0 then
                        a2 := t0
                    end
                    t1 -= a1
                    if a3 >u t1 then
                        a3 := t1
                    end
                    // Align rx down to even pixel for fast 8-byte WC copies (expanding rw by 1 if needed)
                    t0 = a0
                    t0 &= 1
                    if t0 ~= 0 then
                        a0 -= 1
                        a2 += 1
                    end
                    a0 <<= 2
                    mem64[stack + frame.rx_b] = a0
                    a2 <<= 2
                    mem64[stack + frame.rw_b] = a2
                    y := a1
                    a1 += a3
                    mem64[stack + frame.y_end] = a1
                end

                t0 = mem64[stack + frame.y_end]
                while y <u t0 do
                    // Bounds check: (y + 1) * fb_pitch <= fb_cap
                    t0 = y
                    t0 += 1
                    t1 = mem64[stack + frame.fb_pitch]
                    t0 *= t1
                    t1 = mem64[stack + frame.fb_cap]
                    if t0 >u t1 then
                        break
                    end

                    // src_off = req.byte_offset + y * req.stride_bytes + rx_b
                    src_off = y
                    t0 = mem64[stack + frame.req_stride]
                    src_off *= t0
                    t0 = mem64[stack + frame.req_boff]
                    src_off += t0
                    t0 = mem64[stack + frame.rx_b]
                    src_off += t0

                    // dst_va = fb_va + y * fb_pitch + rx_b
                    dst_va = y
                    t1 = mem64[stack + frame.fb_pitch]
                    dst_va *= t1
                    t1 = mem64[stack + frame.fb_va]
                    dst_va += t1
                    dst_va += t0

                    rem = mem64[stack + frame.rw_b]
                    while rem ~= 0 do
                        a0 = src_off
                        a0 >>= typ.PAGE_SHIFT               // pg = src_off >> 12
                        a1 = src_off
                        a1 &= 4095                          // poff = src_off & 4095
                        movi @a2, 4096
                        a2 -= a1                            // 4096 - poff
                        if rem <u a2 then
                            a2 = rem
                        end                                 // a2 = chunk

                        // src_va = GROUDON_HHDM_BASE + pages_pa_va[pg] + poff
                        a3 = mem64[pages_va + a0 * 8]
                        movi @t0, typ.GROUDON_HHDM_BASE
                        a3 += t0
                        a3 += a1                            // a3 = src_va

                        // Copy chunk bytes (8-byte qword loop, then 1-byte tail)
                        a0 = 0
                        a1 = a2
                        a1 >>= 3
                        a1 <<= 3
                        while a0 <u a1 do
                            t0 = mem64[a3 + a0]
                            mem64[dst_va + a0] = t0
                            a0 += 8
                        end
                        while a0 <u a2 do
                            t0 = mem8[a3 + a0]
                            mem8[dst_va + a0] = t0
                            a0 += 1
                        end

                        src_off += a2
                        dst_va += a2
                        rem -= a2
                    end

                    y += 1
                    t0 = mem64[stack + frame.y_end]
                end

            .next_rect:
                t0 = mem64[stack + frame.dmg_n]
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.ri]
                    t1 += 1
                    mem64[stack + frame.ri] = t1
                    goto .rect_loop
                end

            .done_rects:
                if_arch x86
                    sfence
                elseif_arch aarch64
                    dmb oshst
                end
            .done:
            end
            ret
        end

    // disp_gpu_present_locked(arg0=dr, arg1=bk, arg2=preq_ptr, arg3=dmg_ptr, arg4=dmg_cnt, cpu) -> ret0=err
    // Dynamic-mode multi-page VirtIO-GPU 2D backing attachment + per-rect TRANSFER_TO_HOST_2D + bounding-box RESOURCE_FLUSH.
    align 4
    contract disp_gpu_present_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    disp_gpu_present_locked:
        do
            let in_dr @ abi.arg0, in_bk @ abi.arg1, in_req @ abi.arg2, in_dmg @ abi.arg3, in_dcnt @ abi.arg4
            let dr @ abi.s0, bk @ abi.s1, req @ abi.s2, gw @ abi.s3, gh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dmg_p: u64, dmg_n: u64, disp_w: u64, disp_h: u64, ri: u64, bx0: u64, by0: u64, bx1: u64, by1: u64), align 16
                dr = in_dr
                bk = in_bk
                req = in_req
                mem64[stack + frame.dmg_p] = in_dmg
                mem64[stack + frame.dmg_n] = in_dcnt

                t0:32 = mem32[dr + DevRec.block_bytes]
                if t0 == 0 then
                    t0 = 640
                end
                mem64[stack + frame.disp_w] = t0
                t1:32 = mem32[dr + DevRec.aux0]
                if t1 == 0 then
                    t1 = 480
                end
                mem64[stack + frame.disp_h] = t1

                // Partial damage on VirtIO-GPU requires resource-matching stride (req.stride_bytes == disp_w * 4)!
                if in_dcnt ~= 0 then
                    a0:32 = mem32[req + devt.PresentReq.stride_bytes]
                    a1 = t0
                    a1 <<= 2
                    if a0 ~= a1 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end

                // One-time GPU 2D init (or re-init after MODESET_COMMIT): reuse 256 KiB attach DMA buffer!
                addr @t0, disp_gpu_inited
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    addr @t0, disp_gpu_att_pa
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 = 6                                  // order-6 = 64 contiguous pages (256 KiB -> up to 16360 backing pages / 5K!)
                        a1 = 0
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, disp_gpu_att_pa
                        mem64[t0] = r0
                        movi @t1, typ.GROUDON_HHDM_BASE
                        r0 += t1
                        addr @t0, disp_gpu_att_va
                        mem64[t0] = r0
                    end

                    // 1. RESOURCE_CREATE_2D (0x0101, res_id=1, fmt=2 B8G8R8X8_UNORM, disp_w x disp_h)
                    a1 = mem64[dr + DevRec.scratch_va]
                    a2 = 0
                    t0 = 0
                    while a2 <u 64 do
                        mem64[a1 + a2] = t0
                        a2 += 8
                    end
                    t0 = 0x0101
                    mem32[a1 + 0] = t0:32
                    t0 = 1
                    mem32[a1 + 24] = t0:32                  // resource_id = 1
                    t0 = 2
                    mem32[a1 + 28] = t0:32                  // B8G8R8X8_UNORM
                    t0 = mem64[stack + frame.disp_w]
                    mem32[a1 + 32] = t0:32
                    t0 = mem64[stack + frame.disp_h]
                    mem32[a1 + 36] = t0:32
                    a0 := dr
                    a1 = 40
                    a2 = 24
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    addr @t0, disp_gpu_inited
                    t1 = 1
                    mem32[t0] = t1:32
                end

                // Re-attach backing only when backing_id changes
                t0 = mem64[bk + DispBacking.backing_id]
                addr @t1, disp_gpu_att_bid
                t1 = mem64[t1]
                if t0 ~= t1 then
                    if t1 ~= 0 then
                        // RESOURCE_DETACH_BACKING (0x0107, res_id=1, req_len=32, resp_len=24)
                        a1 = mem64[dr + DevRec.scratch_va]
                        a2 = 0
                        t0 = 0
                        while a2 <u 64 do
                            mem64[a1 + a2] = t0
                            a2 += 8
                        end
                        t0 = 0x0107
                        mem32[a1 + 0] = t0:32
                        t0 = 1
                        mem32[a1 + 24] = t0:32              // resource_id = 1
                        a0 := dr
                        a1 = 32
                        a2 = 24
                        invoke virtio_gpu_cmd_locked
                        t0 = 0
                        addr @t1, disp_gpu_att_bid
                        mem64[t1] = t0
                        if r0 ~= err.OK then
                            goto .done
                        end
                    end

                    // RESOURCE_ATTACH_BACKING (0x0106) with all backing pages (up to DISP_MAX_PAGES = 1022)
                    gw = mem64[bk + DispBacking.size_bytes]
                    gw >>= typ.PAGE_SHIFT                   // npages
                    movi @t0, devt.DISP_MAX_PAGES
                    if gw >u t0 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end

                    addr @t0, disp_gpu_att_va
                    a1 = mem64[t0]
                    a2 = 0
                    t0 = 0
                    while a2 <u 32 do
                        mem64[a1 + a2] = t0
                        a2 += 8
                    end
                    t0 = 0x0106
                    mem32[a1 + 0] = t0:32
                    t0 = 1
                    mem32[a1 + 24] = t0:32                  // resource_id = 1
                    mem32[a1 + 28] = gw:32                  // nr_entries = npages

                    a1 += 32                                // ent = disp_gpu_att_va + 32
                    gh = mem64[bk + DispBacking.pages_pa_va]
                    a2 = 0
                    while a2 <u gw do
                        t0 = mem64[gh + a2 * 8]             // pages_pa[i]
                        mem64[a1 + 0] = t0
                        movi @t0, 4096
                        mem32[a1 + 8] = t0:32               // length = 4096
                        t0 = 0
                        mem32[a1 + 12] = t0:32              // padding = 0
                        a1 += 16
                        a2 += 1
                    end

                    a1 = gw
                    a1 <<= 4                                // npages * 16
                    a1 += 32                                // 32 + npages * 16
                    a0 := dr
                    a2 = 24
                    invoke virtio_gpu_att_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    t0 = mem64[bk + DispBacking.backing_id]
                    addr @t1, disp_gpu_att_bid
                    mem64[t1] = t0

                    // SET_SCANOUT (0x0103) AFTER RESOURCE_ATTACH_BACKING
                    a1 = mem64[dr + DevRec.scratch_va]
                    a2 = 0
                    t0 = 0
                    while a2 <u 64 do
                        mem64[a1 + a2] = t0
                        a2 += 8
                    end
                    t0 = 0x0103
                    mem32[a1 + 0] = t0:32
                    t0 = mem64[stack + frame.disp_w]
                    mem32[a1 + 32] = t0:32
                    t0 = mem64[stack + frame.disp_h]
                    mem32[a1 + 36] = t0:32
                    t0 = 1
                    mem32[a1 + 44] = t0:32                  // resource_id = 1
                    a0 := dr
                    a1 = 48
                    a2 = 24
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // Compute copy_w = min(req.width, disp_w), copy_h = min(req.height, disp_h)
                gw:32 = mem32[req + devt.PresentReq.width]
                t0 = mem64[stack + frame.disp_w]
                if gw >u t0 then
                    gw := t0
                end
                gh:32 = mem32[req + devt.PresentReq.height]
                t0 = mem64[stack + frame.disp_h]
                if gh >u t0 then
                    gh := t0
                end

                t0 = mem64[stack + frame.dmg_n]
                if t0 == 0 then
                    // Legacy full-frame TRANSFER_TO_HOST_2D + RESOURCE_FLUSH
                    a1 = mem64[dr + DevRec.scratch_va]
                    a2 = 0
                    t0 = 0
                    while a2 <u 64 do
                        mem64[a1 + a2] = t0
                        a2 += 8
                    end
                    t0 = 0x0105
                    mem32[a1 + 0] = t0:32
                    mem32[a1 + 32] = gw:32
                    mem32[a1 + 36] = gh:32
                    t0 = mem64[req + devt.PresentReq.byte_offset]
                    mem64[a1 + 40] = t0                     // offset
                    t0 = 1
                    mem32[a1 + 48] = t0:32                  // resource_id = 1
                    a0 := dr
                    a1 = 56
                    a2 = 24
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    a1 = mem64[dr + DevRec.scratch_va]
                    a2 = 0
                    t0 = 0
                    while a2 <u 64 do
                        mem64[a1 + a2] = t0
                        a2 += 8
                    end
                    t0 = 0x0104
                    mem32[a1 + 0] = t0:32
                    mem32[a1 + 32] = gw:32
                    mem32[a1 + 36] = gh:32
                    t0 = 1
                    mem32[a1 + 40] = t0:32                  // resource_id = 1
                    a0 := dr
                    a1 = 48
                    a2 = 24
                    invoke virtio_gpu_cmd_locked
                    goto .done
                end

                // Per-rect TRANSFER_TO_HOST_2D + single bounding-box RESOURCE_FLUSH!
                mem64[stack + frame.bx0] = gw
                mem64[stack + frame.by0] = gh
                t0 = 0
                mem64[stack + frame.bx1] = t0
                mem64[stack + frame.by1] = t0
                mem64[stack + frame.ri] = t0

            .gpu_dmg_loop:
                t0 = mem64[stack + frame.ri]
                t1 = mem64[stack + frame.dmg_n]
                if t0 >=u t1 then
                    goto .gpu_dmg_flush
                end
                t0 <<= 4
                t1 = mem64[stack + frame.dmg_p]
                t0 += t1
                a0:32 = mem32[t0 + devt.RectU32.x]
                a1:32 = mem32[t0 + devt.RectU32.y]
                a2:32 = mem32[t0 + devt.RectU32.w]
                a3:32 = mem32[t0 + devt.RectU32.h]
                if a0 >=u gw then
                    goto .gpu_dmg_next
                end
                if a1 >=u gh then
                    goto .gpu_dmg_next
                end
                if a2 == 0 then
                    goto .gpu_dmg_next
                end
                if a3 == 0 then
                    goto .gpu_dmg_next
                end
                t0 = gw
                t0 -= a0
                if a2 >u t0 then
                    a2 := t0
                end
                t1 = gh
                t1 -= a1
                if a3 >u t1 then
                    a3 := t1
                end

                // Expand flush bounding box
                t0 = mem64[stack + frame.bx0]
                if a0 <u t0 then
                    mem64[stack + frame.bx0] = a0
                end
                t0 = mem64[stack + frame.by0]
                if a1 <u t0 then
                    mem64[stack + frame.by0] = a1
                end
                t0 = a0
                t0 += a2
                t1 = mem64[stack + frame.bx1]
                if t0 >u t1 then
                    mem64[stack + frame.bx1] = t0
                end
                t0 = a1
                t0 += a3
                t1 = mem64[stack + frame.by1]
                if t0 >u t1 then
                    mem64[stack + frame.by1] = t0
                end

                // Build TRANSFER_TO_HOST_2D (0x0105): rect=(x,y,w,h), offset=boff+y*stride+x*4
                t1 = mem64[dr + DevRec.scratch_va]
                t0 = 0
                mem64[t1 + 0] = t0
                mem64[t1 + 8] = t0
                mem64[t1 + 16] = t0
                mem64[t1 + 24] = t0
                mem64[t1 + 32] = t0
                mem64[t1 + 40] = t0
                mem64[t1 + 48] = t0
                t0 = 0x0105
                mem32[t1 + 0] = t0:32
                mem32[t1 + 24] = a0:32                      // r.x
                mem32[t1 + 28] = a1:32                      // r.y
                mem32[t1 + 32] = a2:32                      // r.width
                mem32[t1 + 36] = a3:32                      // r.height
                t0:32 = mem32[req + devt.PresentReq.stride_bytes]
                a1 *= t0
                a0 <<= 2
                a1 += a0
                t0 = mem64[req + devt.PresentReq.byte_offset]
                a1 += t0
                mem64[t1 + 40] = a1                         // offset
                t0 = 1
                mem32[t1 + 48] = t0:32                      // resource_id = 1
                a0 := dr
                a1 = 56
                a2 = 24
                invoke virtio_gpu_cmd_locked
                if r0 ~= err.OK then
                    goto .done
                end

            .gpu_dmg_next:
                t0 = mem64[stack + frame.ri]
                t0 += 1
                mem64[stack + frame.ri] = t0
                goto .gpu_dmg_loop

            .gpu_dmg_flush:
                a0 = mem64[stack + frame.bx0]
                a2 = mem64[stack + frame.bx1]
                a1 = mem64[stack + frame.by0]
                a3 = mem64[stack + frame.by1]
                if a2 <=u a0 then
                    r0 = err.OK
                    goto .done
                end
                if a3 <=u a1 then
                    r0 = err.OK
                    goto .done
                end
                a2 -= a0                                    // flush_w
                a3 -= a1                                    // flush_h
                t1 = mem64[dr + DevRec.scratch_va]
                t0 = 0
                mem64[t1 + 0] = t0
                mem64[t1 + 8] = t0
                mem64[t1 + 16] = t0
                mem64[t1 + 24] = t0
                mem64[t1 + 32] = t0
                mem64[t1 + 40] = t0
                t0 = 0x0104
                mem32[t1 + 0] = t0:32
                mem32[t1 + 24] = a0:32                      // r.x
                mem32[t1 + 28] = a1:32                      // r.y
                mem32[t1 + 32] = a2:32                      // r.width
                mem32[t1 + 36] = a3:32                      // r.height
                t0 = 1
                mem32[t1 + 40] = t0:32                      // resource_id = 1
                a0 := dr
                a1 = 48
                a2 = 24
                invoke virtio_gpu_cmd_locked
            .done:
            end
            ret
        end

    // disp_submit_present(arg0=pt_i, arg1=sidx, arg2=ent_ptr, cpu) -> ret0=err
    // Validates PresentReq, rejects PRESENT_REQUIRE_DIRECT, reserves 2 CQ credits upfront,
    // executes real GOP WC copy or VirtIO-GPU 2D transfer+flush, posts honest PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE!
    align 4
    contract disp_submit_present
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 928
        stack_net 0
    end
    disp_submit_present:
        do
            let in_pt @ abi.arg0, in_si @ abi.arg1, in_ep @ abi.arg2
            let pt_i @ abi.s0, sidx @ abi.s1, uk @ abi.s2, saved @ abi.s3, pid @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(preq: u8[64], ev: u8[64], dmg_rects: u8[256], io_e: u64, dr_s: u64, bk_s: u64, dcnt_s: u64, dmg_va_s: u64), align 16
                pt_i = in_pt
                sidx = in_si
                uk = mem64[in_ep + ipc.IoSubmitEntry.user_key]

                // 1. Copy 64B PresentReq from user VA (carried in ent.buf_off!)
                addr_stack @a0, frame.preq
                a1 = mem64[in_ep + ipc.IoSubmitEntry.buf_off]
                a2 = devt.PresentReq.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Validate PresentReq honesty & geometry bounds
                addr_stack @t0, frame.preq
                t1:32 = mem32[t0 + devt.PresentReq.flags]
                t1 &= devt.PRESENT_REQUIRE_DIRECT
                if t1 ~= 0 then
                    r0 = err.ERR_UNSUPPORTED            // neither GOP nor VirtIO-GPU is direct hardware scanout!
                    goto .done
                end
                t1:32 = mem32[t0 + devt.PresentReq.damage_count]
                if t1:32 >u 16 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                mem64[stack + frame.dcnt_s] = t1
                a0 = 0
                mem64[stack + frame.dmg_va_s] = a0
                if t1 ~= 0 then
                    a1 = mem64[t0 + devt.PresentReq.damage_ptr]
                    if a1 == 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    a2 = t1
                    a2 <<= 4                            // dcnt * RectU32.SIZE (16)
                    addr_stack @a0, frame.dmg_rects
                    mem64[stack + frame.dmg_va_s] = a0
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        goto .done
                    end
                    addr_stack @t0, frame.preq
                end
                t1 = mem16[t0 + devt.PresentReq.format]
                if t1 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if t1 >u 2 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                a0:32 = mem32[t0 + devt.PresentReq.width]
                a1:32 = mem32[t0 + devt.PresentReq.height]
                a2:32 = mem32[t0 + devt.PresentReq.stride_bytes]
                if a0:32 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if a1:32 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1 = a0
                t1 <<= 2                                // width * 4
                if a2 <u t1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 3. Reserve TWO CQ credits upfront (PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE -> ERR_AGAIN if < 2!)
                pid = mem64[t0 + devt.PresentReq.present_id]
                a0 := pt_i
                a1 = 2
                a2 := pid
                invoke core.core_port_reserve_credits
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pid := r0

                // 4. Execute GOP WC pixel copy or VirtIO-GPU 2D transfer+flush under dev_lock!
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.io_e] = r1
                    goto .rel
                end
                mem64[stack + frame.dr_s] = r0

                // Lookup imported backing_id
                addr_stack @t0, frame.preq
                a0 = mem64[t0 + devt.PresentReq.backing_id]
                a1 = 0
                t1 = 0
                while a1 <u MAX_DISP_BACKINGS do
                    t0 = a1
                    t0 <<= 5
                    addr @a2, disp_backings
                    t0 += a2
                    a2:32 = mem32[t0 + DispBacking.in_use]
                    if a2:32 ~= 0 then
                        a2 = mem64[t0 + DispBacking.backing_id]
                        if a2 == a0 then
                            t1 := t0
                            break
                        end
                    end
                    a1 += 1
                end
                if t1 == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end
                mem64[stack + frame.bk_s] = t1

                // Check backing size >= byte_offset + height * stride_bytes
                addr_stack @t0, frame.preq
                a0:32 = mem32[t0 + devt.PresentReq.height]
                a1:32 = mem32[t0 + devt.PresentReq.stride_bytes]
                a0 *= a1
                a1 = mem64[t0 + devt.PresentReq.byte_offset]
                a0 += a1
                a2 = mem64[t1 + DispBacking.size_bytes]
                if a0 >u a2 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end

                // Backend A: UEFI GOP linear WC framebuffer (per-rect multi-page scanline blit!)
                a0 = mem64[stack + frame.dr_s]
                a1 = mem64[a0 + DevRec.fb_va]
                if a1 ~= 0 then
                    a1 = mem64[stack + frame.bk_s]
                    addr_stack @a2, frame.preq
                    a3 = mem64[stack + frame.dmg_va_s]
                    a4 = mem64[stack + frame.dcnt_s]
                    invoke disp_gop_blit_locked
                    t0 = err.OK
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end

                // Backend B: VirtIO-GPU 2D (dynamic mode + per-rect TRANSFER_TO_HOST_2D + FLUSH!)
                a1 = mem64[a0 + DevRec.common_va]
                if a1 ~= 0 then
                    a1 = mem64[stack + frame.bk_s]
                    addr_stack @a2, frame.preq
                    a3 = mem64[stack + frame.dmg_va_s]
                    a4 = mem64[stack + frame.dcnt_s]
                    invoke disp_gpu_present_locked
                    mem64[stack + frame.io_e] = r0
                    goto .rel
                end
                t0 = err.OK
                mem64[stack + frame.io_e] = t0

            .rel:
                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                // 5. Post Event 1: PORT_EV_PRESENT_FB (kind=6, honest PF_TIME_VALID=0, PF_SEQ_VALID=0!)
                addr_stack @a1, frame.ev
                a2 = 0
                t1 = 0
                while a2 <u 64 do
                    mem64[a1 + a2] = t1
                    a2 += 8
                end
                mem64[a1 + ipc.PortEvent.user_key] = uk
                mem64[a1 + ipc.PortEvent.req_id] = pid
                t1 = ipc.PORT_EV_PRESENT_FB
                mem16[a1 + ipc.PortEvent.kind] = t1
                t1 = mem64[stack + frame.io_e]
                mem32[a1 + ipc.PortEvent.status] = t1:32
                if t1 == err.OK then
                    t1 = devt.PF_STATUS_LATCHED         // honest: latch_time=0, refresh_seq=0, flags=0!
                else
                    t1 = devt.PF_STATUS_FAILED
                end
                mem64[a1 + ipc.PortEvent.result0] = t1  // PresentationFeedback.status
                a0 := pt_i
                a2 = 1                                  // consume credit #1
                invoke core.core_port_post_reserved_ev

                // 6. Post Event 2: Terminal PORT_EV_BUF_RELEASE (kind=7) AFTER transfer/copy completes!
                addr_stack @a1, frame.ev
                a2 = 0
                t1 = 0
                while a2 <u 64 do
                    mem64[a1 + a2] = t1
                    a2 += 8
                end
                mem64[a1 + ipc.PortEvent.user_key] = uk
                mem64[a1 + ipc.PortEvent.req_id] = pid
                t1 = ipc.PORT_EV_BUF_RELEASE
                mem16[a1 + ipc.PortEvent.kind] = t1
                t1 = mem64[stack + frame.io_e]
                mem32[a1 + ipc.PortEvent.status] = t1:32
                addr_stack @t0, frame.preq
                t1 = mem64[t0 + devt.PresentReq.backing_id]
                mem64[a1 + ipc.PortEvent.result0] = t1  // released backing_id
                a0 := pt_i
                a2 = 1                                  // consume credit #2
                invoke core.core_port_post_reserved_ev
                r0 = err.OK
            .done:
            end
            ret
        end

    // ps2_kbd_init() — Safe x86 PS/2 i8042 keyboard probe & init (no-op on aarch64 or when i8042=off!)
    align 4
    contract ps2_kbd_init
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    ps2_kbd_init:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if_arch x86
                // 1. Check controller presence: 0xFF means no i8042 (e.g. -machine q35,i8042=off)
                xor eax, eax
                in al, 0x64
                cmp al, 0xff
                je .no_ps2

                // 2. Bounded flush of any stale OBF bytes (up to 32)
                mov ecx, 32
            .fl0:
                in al, 0x64
                cmp al, 0xff
                je .no_ps2
                test al, 1
                jz .fl0_done
                in al, 0x60
                dec ecx
                jnz .fl0
            .fl0_done:

                // 3. Disable AUX mouse port (0xA7), enable keyboard port (0xAE)
                mov ecx, 4096
            .w1:
                in al, 0x64
                test al, 2
                jz .w1_ok
                dec ecx
                jnz .w1
                jmp .no_ps2
            .w1_ok:
                mov al, 0xa7
                out 0x64, al

                mov ecx, 4096
            .w2:
                in al, 0x64
                test al, 2
                jz .w2_ok
                dec ecx
                jnz .w2
                jmp .no_ps2
            .w2_ok:
                mov al, 0xae
                out 0x64, al

                // 4. Read config byte (0x20), clear IRQ1/IRQ12 (bits 0..1), ensure Set-1 translation (bit 6), write back (0x60)
                mov ecx, 4096
            .w3:
                in al, 0x64
                test al, 2
                jz .w3_ok
                dec ecx
                jnz .w3
                jmp .no_ps2
            .w3_ok:
                mov al, 0x20
                out 0x64, al

                mov ecx, 4096
            .r1:
                in al, 0x64
                test al, 1
                jnz .r1_ok
                dec ecx
                jnz .r1
                jmp .no_ps2
            .r1_ok:
                in al, 0x60
                and al, 0xfc                            // clear IRQ1 & IRQ12 (we poll cleanly)
                or al, 0x40                             // ensure Set-1 scancode translation
                mov r10d, eax                           // save config byte in r10d

                mov ecx, 4096
            .w4:
                in al, 0x64
                test al, 2
                jz .w4_ok
                dec ecx
                jnz .w4
                jmp .no_ps2
            .w4_ok:
                mov al, 0x60
                out 0x64, al

                mov ecx, 4096
            .w5:
                in al, 0x64
                test al, 2
                jz .w5_ok
                dec ecx
                jnz .w5
                jmp .no_ps2
            .w5_ok:
                mov eax, r10d
                out 0x60, al

                // 5. Final flush of up to 32 bytes
                mov ecx, 32
            .fl1:
                in al, 0x64
                test al, 1
                jz .fl1_done
                in al, 0x60
                dec ecx
                jnz .fl1
            .fl1_done:
                lea r10, [rip + ps2_present]
                mov dword [r10], 1
            .no_ps2:
            elseif_arch aarch64
                nop
            end
            frame save abi.lr, align 16
                addr @t0, ps2_present
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    addr @a0, str_dev_ps2
                    invoke serial.write_cstr
                end
            end
            ret
        end

    // input_recompute_mods_locked() — recomputes public in_mods from private in_mod_bits
    align 4
    contract input_recompute_mods_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_recompute_mods_locked:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_mod_bits
            t0:32 = mem32[t0]
            t1 = 0
            // Shift (bits 0..1)
            a0 = t0
            a0 &= 0x03
            if a0 ~= 0 then
                t1 |= devt.MOD_SHIFT
            end
            // CapsLock (bit 8)
            a0 = t0
            a0 &= 0x100
            if a0 ~= 0 then
                t1 |= devt.MOD_CAPS
            end
            // Ctrl (bits 2..3)
            a0 = t0
            a0 &= 0x0c
            if a0 ~= 0 then
                t1 |= devt.MOD_CTRL
            end
            // Alt (bits 4..5)
            a0 = t0
            a0 &= 0x30
            if a0 ~= 0 then
                t1 |= devt.MOD_ALT
            end
            // Super (bits 6..7)
            a0 = t0
            a0 &= 0xc0
            if a0 ~= 0 then
                t1 |= devt.MOD_SUPER
            end
            addr @t0, in_mods
            mem32[t0] = t1:32
            ret
        end

    // input_enqueue_ovf_locked() — writes IN_OVERFLOW_RESET into reserved 64th ring slot if room exists
    align 4
    contract input_enqueue_ovf_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_enqueue_ovf_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_ring_head
            a0:32 = mem32[t0]
            addr @t1, in_ring_tail
            a1:32 = mem32[t1]
            a2 = a0
            a2 += 1
            a2 &= IN_RING_MASK
            if a2 == a1 then
                // Ring completely full (64/64); IN_OVERFLOW_RESET already present
                ret
            end
            // Slot offset = a0 * 48
            t0 = a0
            t1 = devt.InputEvent.SIZE
            t0 *= t1
            addr @t1, in_ring
            t0 += t1
            a1 = 0
            mem64[t0 + devt.InputEvent.timestamp_ns] = a1
            addr @t1, in_seq
            a1 = mem64[t1]
            a1 += 1
            mem64[t1] = a1
            mem64[t0 + devt.InputEvent.seq] = a1
            a1 = devt.IN_OVERFLOW_RESET
            mem16[t0 + devt.InputEvent.kind] = a1
            a1 = 0
            mem16[t0 + devt.InputEvent.flags] = a1
            addr @t1, in_mods
            a1:32 = mem32[t1]
            mem32[t0 + devt.InputEvent.mods] = a1:32
            a1 = 0
            mem32[t0 + devt.InputEvent.device_id] = a1:32
            addr @t1, in_btn_mask
            a1:32 = mem32[t1]
            mem32[t0 + devt.InputEvent.code] = a1:32
            addr @t1, in_epoch
            a1 = mem64[t1]
            mem32[t0 + devt.InputEvent.a] = a1:32
            a1 >>= 32
            mem32[t0 + devt.InputEvent.b] = a1:32
            a1 = 0
            mem32[t0 + devt.InputEvent.c] = a1:32
            addr @t1, in_dropped
            a1:32 = mem32[t1]
            mem32[t0 + devt.InputEvent.d] = a1:32
            addr @t0, in_ring_head
            mem32[t0] = a2:32
            ret
        end

    // input_post_evdev_locked(arg0=src_id(0=virtio,1=ps2), arg1=evdev_code, arg2=val(0=up,1=down,2=rep))
    align 4
    contract input_post_evdev_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    input_post_evdev_locked:
        do
            let in_src @ abi.arg0, in_ev @ abi.arg1, in_val @ abi.arg2
            let src @ abi.s0, hid @ abi.s1, flg @ abi.s2, val_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_ev >=u 128 then
                ret
            end
            addr @t0, evdev_to_hid_tbl
            t1 = mem8[t0 + in_ev]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                src = in_src
                hid = t1
                val_s = in_val
                flg = 0

                // Case 1: Modifier key (USB HID 0xE0..0xE7)
                if hid >=u 0xe0 then
                    if hid <=u 0xe7 then
                        // Map 0xE0..0xE7 -> bit in in_mod_bits: E0=2, E1=0, E2=4, E3=6, E4=3, E5=1, E6=5, E7=7
                        t0 = 0
                        if hid == 0xe1 then
                            t0 = 0x01
                        elseif hid == 0xe5 then
                            t0 = 0x02
                        elseif hid == 0xe0 then
                            t0 = 0x04
                        elseif hid == 0xe4 then
                            t0 = 0x08
                        elseif hid == 0xe2 then
                            t0 = 0x10
                        elseif hid == 0xe6 then
                            t0 = 0x20
                        elseif hid == 0xe3 then
                            t0 = 0x40
                        elseif hid == 0xe7 then
                            t0 = 0x80
                        end
                        addr @a0, in_mod_bits
                        t1:32 = mem32[a0]
                        a1 = t1
                        a1 &= t0
                        if val_s == 0 then
                            if a1 == 0 then
                                goto .done              // never emit UP for unpressed modifier
                            end
                            t1 -= t0
                            mem32[a0] = t1:32
                            flg = devt.KEY_UP
                        else
                            if a1 ~= 0 then
                                flg = devt.KEY_REPEAT
                            else
                                t1 |= t0
                                mem32[a0] = t1:32
                                flg = devt.KEY_DOWN
                            end
                        end
                        invoke input_recompute_mods_locked
                        goto .enqueue
                    end
                    goto .done
                end

                // Case 2: Regular key (USB HID usage 1..223) — track per-source + merged 224-bit bitmap!
                t0 = hid
                t0 >>= 5                                // word idx 0..6
                t1 = hid
                t1 &= 31
                a2 = 1                                  // bit mask in a2 (rdx on x64, x2 on arm64; never rcx!)
                if_arch x86
                    mov ecx, @t1:32
                    shl @a2, cl
                elseif_arch aarch64
                    lsl @a2, @a2, @t1
                end
                if src == 0 then
                    addr @a0, in_src_bm0
                else
                    addr @a0, in_src_bm1
                end
                a1:32 = mem32[a0 + t0 * 4]
                t1 = a1
                t1 &= a2
                if val_s == 0 then
                    if t1 == 0 then
                        goto .done                      // never emit UP for key not held on this source
                    end
                    a1 -= a2
                    mem32[a0 + t0 * 4] = a1:32
                    flg = devt.KEY_UP
                else
                    if t1 ~= 0 then
                        flg = devt.KEY_REPEAT           // already held -> repeat (never re-toggle CapsLock!)
                    else
                        a1 |= a2
                        mem32[a0 + t0 * 4] = a1:32
                        flg = devt.KEY_DOWN
                        if hid == 0x39 then             // CapsLock first press toggles MOD_CAPS!
                            addr @a0, in_mod_bits
                            t1:32 = mem32[a0]
                            t1 ^= 0x100
                            mem32[a0] = t1:32
                            invoke input_recompute_mods_locked
                        end
                    end
                end
                // Recompute merged authoritative word in_key_bitmap[w] = in_src_bm0[w] | in_src_bm1[w]
                t0 = hid
                t0 >>= 5
                addr @a0, in_src_bm0
                a1:32 = mem32[a0 + t0 * 4]
                addr @a0, in_src_bm1
                t1:32 = mem32[a0 + t0 * 4]
                a1 |= t1
                addr @a0, in_key_bitmap
                mem32[a0 + t0 * 4] = a1:32

            .enqueue:
                // If ring is paused (overflow pending), keep updating authoritative state above & count dropped!
                addr @t0, in_paused
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    addr @t0, in_dropped
                    t1:32 = mem32[t0]
                    t1:32 += 1
                    mem32[t0] = t1:32
                    goto .done
                end

                // Check usable capacity (63 usable slots; 64th slot reserved for IN_OVERFLOW_RESET!)
                addr @t0, in_ring_head
                a0:32 = mem32[t0]
                addr @t1, in_ring_tail
                a1:32 = mem32[t1]
                a2 = a0
                a2 -= a1
                a2 &= IN_RING_MASK
                if a2 >=u (IN_RING_CAP - 1) then
                    addr @t0, in_epoch
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                    addr @t0, in_dropped
                    t1:32 = mem32[t0]
                    t1:32 += 1
                    mem32[t0] = t1:32
                    t1 = 1
                    addr @t0, in_paused
                    mem32[t0] = t1:32
                    addr @t0, in_ovf_pending
                    mem32[t0] = t1:32
                    invoke input_enqueue_ovf_locked
                    goto .done
                end

                // Write 48B InputEvent into in_ring[head * 48]
                t0 = a0
                t1 = devt.InputEvent.SIZE
                t0 *= t1
                addr @t1, in_ring
                t0 += t1
                a1 = 0
                mem64[t0 + devt.InputEvent.timestamp_ns] = a1
                addr @t1, in_seq
                a1 = mem64[t1]
                a1 += 1
                mem64[t1] = a1
                mem64[t0 + devt.InputEvent.seq] = a1
                a1 = devt.IN_KEY
                mem16[t0 + devt.InputEvent.kind] = a1
                mem16[t0 + devt.InputEvent.flags] = flg
                addr @t1, in_mods
                a1:32 = mem32[t1]
                mem32[t0 + devt.InputEvent.mods] = a1:32
                a1 = src
                a1 += 1                                 // device_id: 1=virtio-kbd, 2=ps2
                mem32[t0 + devt.InputEvent.device_id] = a1:32
                a1 = devt.HID_PAGE_KEYBOARD
                a1 <<= 16
                a1 |= hid                               // canonical USB HID (page << 16) | usage!
                mem32[t0 + devt.InputEvent.code] = a1:32
                a1 = 0
                mem32[t0 + devt.InputEvent.a] = a1:32
                mem32[t0 + devt.InputEvent.b] = a1:32
                mem32[t0 + devt.InputEvent.c] = a1:32
                mem32[t0 + devt.InputEvent.d] = a1:32

                a0 += 1
                a0 &= IN_RING_MASK
                addr @t0, in_ring_head
                mem32[t0] = a0:32
            .done:
            end
            ret
        end

    // input_peek_ring_locked(arg0=dst_buf, arg1=max_cnt) -> ret0=copied_cnt (does NOT advance tail!)
    align 4
    contract input_peek_ring_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_peek_ring_locked:
        do
            let in_dst @ abi.arg0, maxc @ abi.arg1, head @ abi.arg2, tail @ abi.arg3, dst @ abi.arg4
            let cnt @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            dst := in_dst
            addr @t0, in_ring_head
            head:32 = mem32[t0]
            addr @t0, in_ring_tail
            tail:32 = mem32[t0]
            cnt = 0
            while cnt <u maxc do
                if tail == head then
                    break
                end
                t0 = tail
                t1 = devt.InputEvent.SIZE
                t0 *= t1
                addr @t1, in_ring
                t0 += t1
                // Copy 48B (6 x u64)
                t1 = mem64[t0 + 0]
                mem64[dst + 0] = t1
                t1 = mem64[t0 + 8]
                mem64[dst + 8] = t1
                t1 = mem64[t0 + 16]
                mem64[dst + 16] = t1
                t1 = mem64[t0 + 24]
                mem64[dst + 24] = t1
                t1 = mem64[t0 + 32]
                mem64[dst + 32] = t1
                t1 = mem64[t0 + 40]
                mem64[dst + 40] = t1
                dst += devt.InputEvent.SIZE
                tail += 1
                tail &= IN_RING_MASK
                cnt += 1
            end
            ret
        end

    // input_advance_tail_locked(arg0=cnt) — advances in_ring_tail post-copyout (clamped to available)
    align 4
    contract input_advance_tail_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_advance_tail_locked:
        do
            let cnt @ abi.arg0, avail @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_ring_head
            avail:32 = mem32[t0]
            addr @t0, in_ring_tail
            t1:32 = mem32[t0]
            avail -= t1
            avail &= IN_RING_MASK
            if cnt >u avail then
                cnt := avail
            end
            t1 += cnt
            t1 &= IN_RING_MASK
            mem32[t0] = t1:32
            ret
        end

    // input_ack_snapshot_locked(arg0=ack_epoch) — resumes ring & purges synthetic injected bits post-copyout
    align 4
    contract input_ack_snapshot_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_ack_snapshot_locked:
        do
            let ack @ abi.arg0, i @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_epoch
            t1 = mem64[t0]
            if ack ~= t1 then
                ret
            end
            t1 = 0
            addr @t0, in_paused
            mem32[t0] = t1:32
            addr @t0, in_ovf_pending
            mem32[t0] = t1:32
            addr @t0, in_ring_head
            mem32[t0] = t1:32
            addr @t0, in_ring_tail
            mem32[t0] = t1:32
            // Rebuild authoritative bitmap strictly from live hardware source bitmaps (clears B1 injected bits!)
            i = 0
            while i <u 7 do
                addr @t0, in_src_bm0
                t1:32 = mem32[t0 + i * 4]
                addr @t0, in_src_bm1
                a2:32 = mem32[t0 + i * 4]
                t1 |= a2
                addr @t0, in_key_bitmap
                mem32[t0 + i * 4] = t1:32
                i += 1
            end
            ret
        end

    // input_post_ptr_sync_locked() — flushes accumulated pointer frame on SYN_REPORT:
    // 1) Coalesced IN_POINTER_MOVE (move before button so clicks land at post-move coordinates!)
    // 2) IN_POINTER_BTN edges updating authoritative in_btn_mask
    // 3) IN_POINTER_WHEEL (if any)
    align 4
    contract input_post_ptr_sync_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    input_post_ptr_sync_locked:
        do
            let i @ abi.s0, cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, in_paused
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    goto .clear
                end

                // 1. Pointer motion (absolute and/or relative) with in-place coalescing!
                addr @t0, ptr_has_abs
                a0:32 = mem32[t0]
                addr @t0, ptr_has_rel
                a1:32 = mem32[t0]
                a0 |= a1
                if a0 ~= 0 then
                    addr @t0, in_ring_head
                    a0:32 = mem32[t0]
                    addr @t1, in_ring_tail
                    a1:32 = mem32[t1]
                    // Check if newest unread entry is already IN_POINTER_MOVE -> coalesce in-place!
                    if a0:32 ~= a1:32 then
                        a2 = a0
                        a2 -= 1
                        a2 &= IN_RING_MASK
                        t0 = a2
                        t1 = devt.InputEvent.SIZE
                        t0 *= t1
                        addr @t1, in_ring
                        t0 += t1
                        a3 = mem16[t0 + devt.InputEvent.kind]
                        if a3 == devt.IN_POINTER_MOVE then
                            addr @t1, ptr_dx
                            a3:32 = mem32[t1]
                            a2:32 = mem32[t0 + devt.InputEvent.a]
                            a2:32 += a3:32
                            mem32[t0 + devt.InputEvent.a] = a2:32
                            addr @t1, ptr_dy
                            a3:32 = mem32[t1]
                            a2:32 = mem32[t0 + devt.InputEvent.b]
                            a2:32 += a3:32
                            mem32[t0 + devt.InputEvent.b] = a2:32
                            addr @t1, ptr_has_abs
                            a3:32 = mem32[t1]
                            if a3:32 ~= 0 then
                                addr @t1, ptr_abs_x
                                a2:32 = mem32[t1]
                                mem32[t0 + devt.InputEvent.c] = a2:32
                                addr @t1, ptr_abs_y
                                a2:32 = mem32[t1]
                                mem32[t0 + devt.InputEvent.d] = a2:32
                                a2 = mem16[t0 + devt.InputEvent.flags]
                                a2 |= devt.PTR_F_ABS
                                mem16[t0 + devt.InputEvent.flags] = a2
                            end
                            goto .do_btns
                        end
                    end

                    // Otherwise enqueue new IN_POINTER_MOVE slot (reserve 1 slot for overflow sentinel!)
                    a2 = a0
                    a2 += 1
                    a2 &= IN_RING_MASK
                    a3 = a2
                    a3 += 1
                    a3 &= IN_RING_MASK
                    if a2 == a1 then
                        goto .ptr_ovf
                    end
                    if a3 == a1 then
                    .ptr_ovf:
                        addr @t0, in_dropped
                        t1:32 = mem32[t0]
                        t1:32 += 1
                        mem32[t0] = t1:32
                        addr @t0, in_ovf_pending
                        t1 = 1
                        mem32[t0] = t1:32
                        addr @t0, in_paused
                        mem32[t0] = t1:32
                        invoke input_enqueue_ovf_locked
                        goto .clear
                    end

                    t0 = a0
                    t1 = devt.InputEvent.SIZE
                    t0 *= t1
                    addr @t1, in_ring
                    t0 += t1
                    a1 = 0
                    mem64[t0 + devt.InputEvent.timestamp_ns] = a1
                    addr @t1, in_seq
                    a1 = mem64[t1]
                    a1 += 1
                    mem64[t1] = a1
                    mem64[t0 + devt.InputEvent.seq] = a1
                    a1 = devt.IN_POINTER_MOVE
                    mem16[t0 + devt.InputEvent.kind] = a1
                    addr @t1, ptr_has_abs
                    a1:32 = mem32[t1]
                    if a1:32 ~= 0 then
                        a1 = devt.PTR_F_ABS
                    else
                        a1 = 0
                    end
                    mem16[t0 + devt.InputEvent.flags] = a1
                    addr @t1, in_mods
                    a1:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.mods] = a1:32
                    a1 = 3                                  // device_id 3 = pointer
                    mem32[t0 + devt.InputEvent.device_id] = a1:32
                    a1 = 0
                    mem32[t0 + devt.InputEvent.code] = a1:32
                    addr @t1, ptr_dx
                    a1:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.a] = a1:32
                    addr @t1, ptr_dy
                    a1:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.b] = a1:32
                    addr @t1, ptr_abs_x
                    a1:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.c] = a1:32
                    addr @t1, ptr_abs_y
                    a1:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.d] = a1:32
                    addr @t0, in_ring_head
                    mem32[t0] = a2:32
                end

            .do_btns:
                addr @t0, ptr_btn_cnt
                cnt:32 = mem32[t0]
                i = 0
                while i <u cnt do
                    addr @t0, ptr_btn_code
                    a0 = mem8[t0 + i]                       // 1=left, 2=right, 3=middle
                    addr @t0, ptr_btn_down
                    a1 = mem8[t0 + i]                       // 1=down, 0=up
                    // Update authoritative in_btn_mask
                    if a0 >=u 1 then
                        if a0 <=u 3 then
                            a2 = 1
                            a3 = a0
                            a3 -= 1
                            if a3 == 1 then
                                a2 = 2
                            elseif a3 == 2 then
                                a2 = 4
                            end
                            addr @t0, in_btn_mask
                            t1:32 = mem32[t0]
                            if a1 ~= 0 then
                                t1 |= a2
                            else
                                a2 = ~a2
                                t1 &= a2
                            end
                            mem32[t0] = t1:32
                        end
                    end

                    // Enqueue IN_POINTER_BTN
                    addr @t0, in_ring_head
                    a2:32 = mem32[t0]
                    addr @t1, in_ring_tail
                    a3:32 = mem32[t1]
                    t0 = a2
                    t0 += 1
                    t0 &= IN_RING_MASK
                    t1 = t0
                    t1 += 1
                    t1 &= IN_RING_MASK
                    if t0 == a3 then
                        goto .btn_ovf
                    end
                    if t1 == a3 then
                    .btn_ovf:
                        addr @t0, in_dropped
                        t1:32 = mem32[t0]
                        t1:32 += 1
                        mem32[t0] = t1:32
                        addr @t0, in_ovf_pending
                        t1 = 1
                        mem32[t0] = t1:32
                        addr @t0, in_paused
                        mem32[t0] = t1:32
                        invoke input_enqueue_ovf_locked
                        goto .clear
                    end

                    // Save next_head in a3
                    a3 := t0
                    t0 = a2
                    t1 = devt.InputEvent.SIZE
                    t0 *= t1
                    addr @t1, in_ring
                    t0 += t1
                    a2 = 0
                    mem64[t0 + devt.InputEvent.timestamp_ns] = a2
                    addr @t1, in_seq
                    a2 = mem64[t1]
                    a2 += 1
                    mem64[t1] = a2
                    mem64[t0 + devt.InputEvent.seq] = a2
                    a2 = devt.IN_POINTER_BTN
                    mem16[t0 + devt.InputEvent.kind] = a2
                    if a1 ~= 0 then
                        a2 = devt.KEY_DOWN
                    else
                        a2 = devt.KEY_UP
                    end
                    mem16[t0 + devt.InputEvent.flags] = a2
                    addr @t1, in_mods
                    a2:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.mods] = a2:32
                    a2 = 3
                    mem32[t0 + devt.InputEvent.device_id] = a2:32
                    mem32[t0 + devt.InputEvent.code] = a0:32
                    addr @t1, ptr_abs_x
                    a2:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.a] = a2:32
                    addr @t1, ptr_abs_y
                    a2:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.b] = a2:32
                    addr @t1, in_btn_mask
                    a2:32 = mem32[t1]
                    mem32[t0 + devt.InputEvent.c] = a2:32
                    a2 = 0
                    mem32[t0 + devt.InputEvent.d] = a2:32
                    addr @t0, in_ring_head
                    mem32[t0] = a3:32
                    i += 1
                end

                // 3. Wheel delta (if any)
                addr @t0, ptr_wheel
                a0:32 = mem32[t0]
                if a0:32 ~= 0 then
                    addr @t0, in_ring_head
                    a2:32 = mem32[t0]
                    addr @t1, in_ring_tail
                    a3:32 = mem32[t1]
                    t0 = a2
                    t0 += 1
                    t0 &= IN_RING_MASK
                    t1 = t0
                    t1 += 1
                    t1 &= IN_RING_MASK
                    if t0 ~= a3 then
                        if t1 ~= a3 then
                            a3 := t0
                            t0 = a2
                            t1 = devt.InputEvent.SIZE
                            t0 *= t1
                            addr @t1, in_ring
                            t0 += t1
                            a2 = 0
                            mem64[t0 + devt.InputEvent.timestamp_ns] = a2
                            addr @t1, in_seq
                            a2 = mem64[t1]
                            a2 += 1
                            mem64[t1] = a2
                            mem64[t0 + devt.InputEvent.seq] = a2
                            a2 = devt.IN_POINTER_WHEEL
                            mem16[t0 + devt.InputEvent.kind] = a2
                            a2 = 0
                            mem16[t0 + devt.InputEvent.flags] = a2
                            addr @t1, in_mods
                            a2:32 = mem32[t1]
                            mem32[t0 + devt.InputEvent.mods] = a2:32
                            a2 = 3
                            mem32[t0 + devt.InputEvent.device_id] = a2:32
                            a2 = 0
                            mem32[t0 + devt.InputEvent.code] = a2:32
                            mem32[t0 + devt.InputEvent.a] = a2:32
                            a1 = 0
                            a1:32 -= a0:32
                            t1 = 120
                            a1:32 *= t1:32
                            mem32[t0 + devt.InputEvent.b] = a1:32
                            mem32[t0 + devt.InputEvent.c] = a2:32
                            mem32[t0 + devt.InputEvent.d] = a2:32
                            addr @t0, in_ring_head
                            mem32[t0] = a3:32
                        end
                    end
                end

            .clear:
                t0 = 0
                addr @t1, ptr_dx
                mem32[t1] = t0:32
                addr @t1, ptr_dy
                mem32[t1] = t0:32
                addr @t1, ptr_has_abs
                mem32[t1] = t0:32
                addr @t1, ptr_has_rel
                mem32[t1] = t0:32
                addr @t1, ptr_wheel
                mem32[t1] = t0:32
                addr @t1, ptr_btn_cnt
                mem32[t1] = t0:32
            end
            ret
        end

    // dev_poll_input_locked() — drains ALL probed VirtIO-Input devices (kbd + tablet/mouse) + x86 PS/2 i8042 under dev_lock
    align 4
    contract dev_poll_input_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    dev_poll_input_locked:
        do
            let dr @ abi.s0, qva @ abi.s1, cnt @ abi.s2, aidx @ abi.s3, vslot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // 1. Drain ALL probed Modern VirtIO-Input devices (keyboard, tablet, mouse in any order!)
                vslot = 0
                while vslot <u MAX_VIN_DEVS do
                    addr @t0, dev_vin_cnt
                    t1:32 = mem32[t0]
                    if vslot >=u t1 then
                        break
                    end
                    addr @t0, dev_vin_devs
                    dr:32 = mem32[t0 + vslot * 4]
                    if dr:32 ~= 0 then
                        movi @t1, DevRec.SIZE
                        dr *= t1
                        addr @t1, devs_pool
                        dr += t1
                        qva = mem64[dr + DevRec.q0_va]
                        aidx:32 = mem32[dr + DevRec.q0_avail_idx]
                        cnt = 0
                        while cnt <u VIRTQ_SIZE do
                            if_arch aarch64
                                dmb oshld
                            elseif_arch x86
                                lfence
                            end
                            t0 = qva
                            t0 += VIRTQ_USED_IDX_OFF
                            t1 = mem16[t0]
                            a0:32 = mem32[dr + DevRec.q0_last_used]
                            if t1 == a0 then
                                break
                            end
                            a1 = a0
                            a1 &= (VIRTQ_SIZE - 1)
                            a1 <<= 3
                            t0 = qva
                            t0 += VIRTQ_USED_RING_OFF
                            a2:32 = mem32[t0 + a1]          // uid
                            a1 += 4
                            a3:32 = mem32[t0 + a1]          // ulen
                            a0 += 1
                            a0 &= 0xffff
                            mem32[dr + DevRec.q0_last_used] = a0:32

                            if a2 <u VIRTQ_SIZE then
                                if a3 >=u 8 then
                                    t0 = a2
                                    t0 <<= 3
                                    t1 = mem64[dr + DevRec.scratch_va]
                                    t0 += t1                // &virtio_input_event { type: u16, code: u16, value: u32 }
                                    a0 = mem16[t0 + 0]      // type
                                    a1 = mem16[t0 + 2]      // code
                                    a3:32 = mem32[t0 + 4]   // value
                                    // Re-post descriptor a2 into avail.ring BEFORE invoking helper!
                                    t0 = aidx
                                    t0 &= (VIRTQ_SIZE - 1)
                                    t0 <<= 1
                                    t0 += VIRTQ_AVAIL_RING_OFF
                                    mem16[qva + t0] = a2
                                    aidx += 1
                                    aidx &= 0xffff
                                    if a0 == EV_KEY then
                                        if a1 <u 128 then
                                            a0 = 0          // src 0 = VirtIO-Input keyboard
                                            a2 := a3
                                            invoke input_post_evdev_locked
                                        elseif a1 >=u BTN_LEFT then
                                            if a1 <=u BTN_MIDDLE then
                                                addr @t0, ptr_btn_cnt
                                                t1:32 = mem32[t0]
                                                if t1 <u 4 then
                                                    a1 -= BTN_LEFT
                                                    a1 += 1         // 1=left, 2=right, 3=middle
                                                    addr @a2, ptr_btn_code
                                                    mem8[a2 + t1] = a1
                                                    if a3:32 ~= 0 then
                                                        a3 = 1
                                                    else
                                                        a3 = 0
                                                    end
                                                    addr @a2, ptr_btn_down
                                                    mem8[a2 + t1] = a3
                                                    t1 += 1
                                                    mem32[t0] = t1:32
                                                end
                                            end
                                        end
                                    elseif a0 == EV_REL then
                                        if a1 == REL_X then
                                            addr @t0, ptr_dx
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                            addr @t0, ptr_has_rel
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        elseif a1 == REL_Y then
                                            addr @t0, ptr_dy
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                            addr @t0, ptr_has_rel
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        elseif a1 == REL_WHEEL then
                                            addr @t0, ptr_wheel
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                        end
                                    elseif a0 == EV_ABS then
                                        if a1 == ABS_X then
                                            // Clamp/scale ABS_X into 0..32767 using probed range
                                            addr @t0, vin_abs_min_x
                                            a0:32 = mem32[t0 + vslot * 4]
                                            addr @t0, vin_abs_max_x
                                            a2:32 = mem32[t0 + vslot * 4]
                                            if a3 <u a0 then
                                                a3 := a0
                                            end
                                            if a3 >u a2 then
                                                a3 := a2
                                            end
                                            a3 -= a0
                                            a2 -= a0
                                            if a2 ~= 0 then
                                                movi @t0, 32767
                                                if a2 ~= t0 then
                                                    a3 *= t0
                                                    if_arch x86
                                                        mov @t1, @a2
                                                        mov rax, @a3
                                                        xor edx, edx
                                                        div @t1
                                                        mov @a3, rax
                                                    elseif_arch aarch64
                                                        udiv @a3, @a3, @a2
                                                    end
                                                end
                                            end
                                            addr @t0, ptr_abs_x
                                            mem32[t0] = a3:32
                                            addr @t0, ptr_has_abs
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        elseif a1 == ABS_Y then
                                            addr @t0, vin_abs_min_y
                                            a0:32 = mem32[t0 + vslot * 4]
                                            addr @t0, vin_abs_max_y
                                            a2:32 = mem32[t0 + vslot * 4]
                                            if a3 <u a0 then
                                                a3 := a0
                                            end
                                            if a3 >u a2 then
                                                a3 := a2
                                            end
                                            a3 -= a0
                                            a2 -= a0
                                            if a2 ~= 0 then
                                                movi @t0, 32767
                                                if a2 ~= t0 then
                                                    a3 *= t0
                                                    if_arch x86
                                                        mov @t1, @a2
                                                        mov rax, @a3
                                                        xor edx, edx
                                                        div @t1
                                                        mov @a3, rax
                                                    elseif_arch aarch64
                                                        udiv @a3, @a3, @a2
                                                    end
                                                end
                                            end
                                            addr @t0, ptr_abs_y
                                            mem32[t0] = a3:32
                                            addr @t0, ptr_has_abs
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        end
                                    elseif a0 == EV_SYN then
                                        if a1 == SYN_REPORT then
                                            invoke input_post_ptr_sync_locked
                                        elseif a1 == SYN_DROPPED then
                                            t0 = 0
                                            addr @t1, ptr_dx
                                            mem32[t1] = t0:32
                                            addr @t1, ptr_dy
                                            mem32[t1] = t0:32
                                            addr @t1, ptr_has_abs
                                            mem32[t1] = t0:32
                                            addr @t1, ptr_has_rel
                                            mem32[t1] = t0:32
                                            addr @t1, ptr_wheel
                                            mem32[t1] = t0:32
                                            addr @t1, ptr_btn_cnt
                                            mem32[t1] = t0:32
                                            a0 = 0
                                            a1 = 1
                                            invoke input_inject_sat_locked
                                        end
                                    end
                                else
                                    t0 = aidx
                                    t0 &= (VIRTQ_SIZE - 1)
                                    t0 <<= 1
                                    t0 += VIRTQ_AVAIL_RING_OFF
                                    mem16[qva + t0] = a2
                                    aidx += 1
                                    aidx &= 0xffff
                                end
                            end
                            cnt += 1
                        end
                        if cnt ~= 0 then
                            if_arch aarch64
                                dsb oshst
                            elseif_arch x86
                                sfence
                            end
                            mem16[qva + VIRTQ_AVAIL_IDX_OFF] = aidx
                            mem32[dr + DevRec.q0_avail_idx] = aidx:32
                            a0 = mem64[dr + DevRec.notify_va]
                            t0:32 = mem32[dr + DevRec.q0_notify]
                            a0 += t0
                            a1 = 0
                            invoke mmio.mmio_write16
                        end
                    end
                    vslot += 1
                end

                // 2. Drain x86 PS/2 i8042 keyboard FIFO (bounded to 32 bytes per poll; no-op on aarch64!)
                addr @t0, ps2_present
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    cnt = 0
                    while cnt <u 32 do
                        a0 = 0
                        a1 = 0
                        if_arch x86
                            xor eax, eax
                            in al, 0x64
                            mov @a0:32, eax
                            cmp al, 0xff
                            je .ps2_gone
                            test al, 1
                            jz .ps2_empty
                            in al, 0x60
                            mov @a1:32, eax
                            jmp .ps2_got
                        .ps2_gone:
                            mov @a0:32, 0xff
                            jmp .ps2_got
                        .ps2_empty:
                            xor @a0:32, @a0:32
                        .ps2_got:
                        elseif_arch aarch64
                            nop
                        end
                        if a0 == 0xff then
                            t1 = 0
                            addr @t0, ps2_present
                            mem32[t0] = t1:32
                            break
                        end
                        if a0 == 0 then
                            break
                        end
                        cnt += 1
                        // Discard AUX (mouse) bytes (status bit 5) so they never wedge keyboard FIFO!
                        t0 = a0
                        t0 &= 0x20
                        if t0 ~= 0 then
                            continue
                        end
                        // Swallow remaining bytes of 6-byte Pause (0xE1) sequence
                        addr @t0, ps2_e1_rem
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1:32 -= 1
                            mem32[t0] = t1:32
                            continue
                        end
                        if a1 == 0xe1 then
                            t1 = 5
                            mem32[t0] = t1:32
                            continue
                        end
                        if a1 == 0xe0 then
                            t1 = 1
                            addr @t0, ps2_e0
                            mem32[t0] = t1:32
                            continue
                        end
                        if a1 == 0x00 then
                            continue
                        elseif a1 == 0xfa then
                            continue
                        elseif a1 == 0xfe then
                            continue
                        elseif a1 == 0xaa then
                            continue
                        elseif a1 == 0xff then
                            continue
                        end
                        // Decode make/break
                        a2 = 1                          // DOWN
                        t0 = a1
                        t0 &= 0x80
                        if t0 ~= 0 then
                            a2 = 0                      // UP
                            a1 &= 0x7f
                        end
                        addr @t0, ps2_e0
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1 = 0
                            mem32[t0] = t1:32
                            // Drop fake-shift sequences (E0 2A / E0 36) so Shift never sticks!
                            if a1 == 0x2a then
                                continue
                            elseif a1 == 0x36 then
                                continue
                            end
                            // Map E0 Set-1 make code -> Linux evdev keycode
                            t1 = 0
                            if a1 == 0x1c then
                                t1 = 96                 // KP_ENTER
                            elseif a1 == 0x1d then
                                t1 = 97                 // RCTRL
                            elseif a1 == 0x35 then
                                t1 = 98                 // KP_SLASH
                            elseif a1 == 0x37 then
                                t1 = 99                 // SYSRQ
                            elseif a1 == 0x38 then
                                t1 = 100                // RALT
                            elseif a1 == 0x47 then
                                t1 = 102                // HOME
                            elseif a1 == 0x48 then
                                t1 = 103                // UP
                            elseif a1 == 0x49 then
                                t1 = 104                // PGUP
                            elseif a1 == 0x4b then
                                t1 = 105                // LEFT
                            elseif a1 == 0x4d then
                                t1 = 106                // RIGHT
                            elseif a1 == 0x4f then
                                t1 = 107                // END
                            elseif a1 == 0x50 then
                                t1 = 108                // DOWN
                            elseif a1 == 0x51 then
                                t1 = 109                // PGDN
                            elseif a1 == 0x52 then
                                t1 = 110                // INS
                            elseif a1 == 0x53 then
                                t1 = 111                // DEL
                            elseif a1 == 0x5b then
                                t1 = 125                // LSUPER
                            elseif a1 == 0x5c then
                                t1 = 126                // RSUPER
                            end
                            if t1 ~= 0 then
                                a0 = 1                  // src 1 = PS/2 i8042
                                a1 := t1
                                invoke input_post_evdev_locked
                            end
                        else
                            if a1 >=u 1 then
                                if a1 <=u 0x58 then
                                    a0 = 1              // src 1 = PS/2 i8042
                                    invoke input_post_evdev_locked
                                end
                            end
                        end
                    end
                end
            end
            ret
        end

    // input_inject_sat_locked(arg0=hid_usage, arg1=dropped_cnt) -> ret0=new_epoch
    align 4
    contract input_inject_sat_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    input_inject_sat_locked:
        do
            let usage @ abi.arg0, dcnt @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            // Set authoritative key-down bit in 224-bit key_bitmap_words[0..6] (0 lost key-ups!)
            if usage <u 224 then
                t0 = usage
                t0 >>= 5                                // word idx 0..6
                t1 = usage
                t1 &= 31                                // bit idx
                a2 = 1
                if_arch x86
                    mov ecx, @t1:32
                    shl @a2, cl
                elseif_arch aarch64
                    lsl @a2, @a2, @t1
                end
                addr @t1, in_key_bitmap
                r0:32 = mem32[t1 + t0 * 4]
                r0:32 |= a2:32
                mem32[t1 + t0 * 4] = r0:32
            end
            addr @t0, in_epoch
            r0 = mem64[t0]
            r0 += 1
            mem64[t0] = r0
            addr @t0, in_dropped
            t1:32 = mem32[t0]
            t1:32 += dcnt:32
            mem32[t0] = t1:32
            t1 = 1
            addr @t0, in_paused
            mem32[t0] = t1:32
            addr @t0, in_ovf_pending
            mem32[t0] = t1:32
            frame save abi.lr, align 16
                invoke input_enqueue_ovf_locked
                addr @t0, in_epoch
                r0 = mem64[t0]
            end
            ret
        end

    // input_build_snapshot_locked(arg0=dst_48b, arg1=ack_epoch) -> ret0=epoch
    // Peek-only builder; post-copyout ack is handled by input_ack_snapshot_locked!
    align 4
    contract input_build_snapshot_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_build_snapshot_locked:
        do
            let dst @ abi.arg0, ack @ abi.arg1, i @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_epoch
            t1 = mem64[t0]
            mem64[dst + devt.InputOverflowSnapshot.epoch] = t1
            addr @t0, in_dropped
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.dropped_count] = t1:32
            addr @t0, in_btn_mask
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.btn_mask] = t1:32
            addr @t0, in_mods
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.mods] = t1:32
            i = 0
            addr @t0, in_key_bitmap
            dst += devt.InputOverflowSnapshot.key_bitmap_words
            while i <u 7 do
                t1:32 = mem32[t0 + i * 4]
                mem32[dst + i * 4] = t1:32
                i += 1
            end
            addr @t0, in_epoch
            r0 = mem64[t0]
            ret
        end

    // =========================================================================
    // Modern VirtIO-Net 1.x NetQueue (IO_OP_NET_TX on Q1, Async IO_OP_NET_RX on Q0)
    // =========================================================================

    // net_submit_op(arg0=pt_i, arg1=sidx, arg2=ent_ptr, cpu) -> ret0=err
    align 4
    contract net_submit_op
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    net_submit_op:
        do
            let in_pt @ abi.arg0, in_si @ abi.arg1, in_ep @ abi.arg2
            let pt_i @ abi.s0, sidx @ abi.s1, ent @ abi.s2, dma_i @ abi.s3, rid @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[64], saved: u64, dr_s: u64, fpa: u64, flen: u64, pidx_s: u64, io_e: u64), align 16
                pt_i = in_pt
                sidx = in_si
                ent = in_ep

                // 1. Resolve DmaBuf handle BEFORE dev_lock
                a0 = mem64[ent + ipc.IoSubmitEntry.buf_handle]
                a1 = typ.OBJ_DMABUF
                a2 = 0
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                dma_i := r0

                invoke core.core_cur_proc_job_idx
                mem64[stack + frame.pidx_s] = r0

                // 2. Reserve 1 CQ credit upfront on Port
                a0 := pt_i
                a1 = 1
                a2 = mem64[ent + ipc.IoSubmitEntry.req_id]
                invoke core.core_port_reserve_credits
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                rid := r0

                // 3. Validate DmaBuf slice & resolve DevRec under dev_lock
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.io_e] = r1
                    goto .tx_post
                end
                mem64[stack + frame.dr_s] = r0

                // Compute physical address of frame slice inside DmaBuf (single page <= 2048 B Ethernet frame)
                t0 = dma_i
                t0 <<= 6
                addr @t1, dmabufs_pool
                t0 += t1
                a0 = mem64[ent + ipc.IoSubmitEntry.buf_off]
                a1 = mem64[ent + ipc.IoSubmitEntry.len]
                if a1 == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.io_e] = t0
                    goto .tx_post
                end
                if a1 >u 2048 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.io_e] = t0
                    goto .tx_post
                end
                a2 = mem64[t0 + DmaBufRec.len_bytes]
                if a0 >u a2 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.io_e] = t0
                    goto .tx_post
                end
                a2 -= a0
                if a1 >u a2 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.io_e] = t0
                    goto .tx_post
                end
                mem64[stack + frame.flen] = a1
                a2 = a0
                a2 >>= typ.PAGE_SHIFT
                a1 = mem64[t0 + DmaBufRec.start_page]
                a2 += a1
                t1 = mem64[t0 + DmaBufRec.pages_pa_va]
                t1 = mem64[t1 + a2 * 8]
                a0 &= typ.PAGE_OFFSET_MASK
                t1 += a0
                mem64[stack + frame.fpa] = t1

                t0 = mem16[ent + ipc.IoSubmitEntry.opcode]
                if t0 == ipc.IO_OP_NET_RX then
                    goto .do_net_rx
                end

                // ---- IO_OP_NET_TX: Submit 2-desc chain on VirtIO-Net Q1 (TX) & wait used.idx ----
                t0 = mem64[stack + frame.dr_s]
                // Zero 12-byte virtio_net_hdr at scratch_va[0..16)
                t1 = mem64[t0 + DevRec.scratch_va]
                a0 = 0
                mem64[t1 + 0] = a0
                mem64[t1 + 8] = a0

                a1 = mem64[t0 + DevRec.q1_va]
                // desc[0]: 12B virtio_net_hdr
                t1 = mem64[t0 + DevRec.scratch_pa]
                mem64[a1 + 0] = t1
                t1 = 12
                mem32[a1 + 8] = t1:32
                t1 = VIRTQ_DESC_F_NEXT
                mem16[a1 + 12] = t1
                t1 = 1
                mem16[a1 + 14] = t1
                // desc[1]: Ethernet frame in DmaBuf
                t1 = mem64[stack + frame.fpa]
                mem64[a1 + 16] = t1
                t1 = mem64[stack + frame.flen]
                mem32[a1 + 24] = t1:32
                t1 = 0
                mem16[a1 + 28] = t1
                mem16[a1 + 30] = t1

                // Publish avail.ring[q1_avail_idx % 64] = 0 & advance avail.idx
                a0:32 = mem32[t0 + DevRec.q1_avail_idx]
                a2 = a0
                a2 &= (VIRTQ_SIZE - 1)
                t1 = a1
                t1 += VIRTQ_AVAIL_RING_OFF
                r0 = 0
                mem16[t1 + a2 * 2] = r0
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                    sfence
                end
                a0 += 1
                mem32[t0 + DevRec.q1_avail_idx] = a0:32
                t1 = a1
                t1 += VIRTQ_AVAIL_IDX_OFF
                mem16[t1] = a0

                // Ring Q1 doorbell (notify_va + q1_notify * notify_mult, value = 1)
                a0:32 = mem32[t0 + DevRec.q1_notify]
                a2:32 = mem32[t0 + DevRec.notify_mult]
                a0 *= a2
                t1 = mem64[t0 + DevRec.notify_va]
                a0 += t1
                a1 = 1
                invoke mmio.mmio_write16

                // Poll Q1 used.idx until TX completes (compare != old_last_used so a slow host never wedges Q1!)
                t0 = mem64[stack + frame.dr_s]
                a0:32 = mem32[t0 + DevRec.q1_last_used]
                a1 = mem64[t0 + DevRec.q1_va]
                a2 = 0
                movi @a3, 500000
                while a2 <u a3 do
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                        lfence
                    end
                    t1 = a1
                    t1 += VIRTQ_USED_IDX_OFF
                    t1 = mem16[t1]
                    if t1 ~= a0 then
                        mem32[t0 + DevRec.q1_last_used] = t1:32
                        t1 = err.OK
                        mem64[stack + frame.io_e] = t1
                        goto .tx_post
                    end
                    a2 += 1
                end
                t1 = err.ERR_TIMED_OUT
                mem64[stack + frame.io_e] = t1

            .tx_post:
                addr @a0, dev_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release

                addr_stack @a1, frame.ev
                a2 = 0
                t1 = 0
                while a2 <u 64 do
                    mem64[a1 + a2] = t1
                    a2 += 8
                end
                t1 = mem64[ent + ipc.IoSubmitEntry.user_key]
                mem64[a1 + ipc.PortEvent.user_key] = t1
                mem64[a1 + ipc.PortEvent.req_id] = rid
                t1 = ipc.PORT_EV_COMPLETE
                mem16[a1 + ipc.PortEvent.kind] = t1
                t1 = mem64[stack + frame.io_e]
                mem32[a1 + ipc.PortEvent.status] = t1:32
                if t1 == err.OK then
                    t1 = mem64[stack + frame.flen]
                    mem64[a1 + ipc.PortEvent.result0] = t1
                end
                a0 := pt_i
                a2 = 1
                invoke core.core_port_post_reserved_ev
                r0 = err.OK
                goto .done

            .do_net_rx:
                // ---- IO_OP_NET_RX: Post async 2-desc buffer on Q0 (completed by dev_poll_all!) ----
                a0 = 0
                while a0 <u MAX_NET_RX_SLOTS do
                    t0 = a0
                    t0 <<= 5
                    addr @t1, net_rx_slots
                    t0 += t1
                    t1:32 = mem32[t0 + NetRxSlot.in_use]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + NetRxSlot.in_use] = t1:32
                        addr @t1, net_rx_dma
                        mem32[t1 + a0 * 4] = dma_i:32
                        t1 = mem64[stack + frame.pidx_s]
                        mem32[t0 + NetRxSlot.owner_proc] = t1:32
                        mem32[t0 + NetRxSlot.port_idx] = pt_i:32
                        a1 = a0
                        a1 <<= 1                        // head_desc = slot * 2
                        mem32[t0 + NetRxSlot.head_desc] = a1:32
                        t1 = mem64[ent + ipc.IoSubmitEntry.user_key]
                        mem64[t0 + NetRxSlot.user_key] = t1
                        mem64[t0 + NetRxSlot.req_id] = rid

                        // Populate desc[head_desc] (12B hdr) & desc[head_desc+1] (DmaBuf) on Q0!
                        // Use a3/a4/a5/t0/t1 to avoid any x86/arm64 r0/r1 alias with a0/a1/a2!
                        t0 = mem64[stack + frame.dr_s]
                        t1 = mem64[t0 + DevRec.q0_va]
                        a2 = a1
                        a2 <<= 4                        // desc byte off
                        a2 += t1
                        a3 = mem64[t0 + DevRec.scratch_pa]
                        a3 += 0x100
                        a4 = a0
                        a4 <<= 4
                        a3 += a4
                        mem64[a2 + 0] = a3              // hdr PA
                        a3 = 12
                        mem32[a2 + 8] = a3:32
                        a3 = VIRTQ_DESC_F_NEXT | VIRTQ_DESC_F_WRITE
                        mem16[a2 + 12] = a3
                        a3 = a1
                        a3 += 1
                        mem16[a2 + 14] = a3             // next = head_desc + 1

                        a3 = mem64[stack + frame.fpa]
                        mem64[a2 + 16] = a3
                        a3 = mem64[stack + frame.flen]
                        mem32[a2 + 24] = a3:32
                        a3 = VIRTQ_DESC_F_WRITE
                        mem16[a2 + 28] = a3
                        a3 = 0
                        mem16[a2 + 30] = a3

                        // Publish avail.ring[q0_avail_idx % 64] = head_desc & ring Q0 doorbell!
                        a0:32 = mem32[t0 + DevRec.q0_avail_idx]
                        a2 = a0
                        a2 &= (VIRTQ_SIZE - 1)
                        a3 = t1
                        a3 += VIRTQ_AVAIL_RING_OFF
                        mem16[a3 + a2 * 2] = a1
                        if_arch aarch64
                            dmb oshst
                        elseif_arch x86
                            sfence
                        end
                        a0 += 1
                        mem32[t0 + DevRec.q0_avail_idx] = a0:32
                        a3 = t1
                        a3 += VIRTQ_AVAIL_IDX_OFF
                        mem16[a3] = a0

                        a0:32 = mem32[t0 + DevRec.q0_notify]
                        a2:32 = mem32[t0 + DevRec.notify_mult]
                        a0 *= a2
                        t1 = mem64[t0 + DevRec.notify_va]
                        a0 += t1
                        a1 = 0                          // queue 0 (RX)
                        invoke mmio.mmio_write16

                        addr @a0, dev_lock
                        a1 = mem64[stack + frame.saved]
                        a2 = lt.LOCK_RANK_PROC
                        invoke lck.lock_release
                        r0 = err.OK
                        goto .done
                    end
                    a0 += 1
                end
                t1 = err.ERR_AGAIN
                mem64[stack + frame.io_e] = t1
                goto .tx_post
            .done:
            end
            ret
        end
end
