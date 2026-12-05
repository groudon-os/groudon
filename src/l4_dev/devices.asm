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
VIRTQ_DESC_F_NEXT        = 1
VIRTQ_DESC_F_WRITE       = 2

VIRTIO_BLK_T_IN          = 0
VIRTIO_BLK_T_OUT         = 1
VIRTIO_BLK_T_FLUSH       = 4
VIRTIO_BLK_T_DISCARD     = 11

MAX_DEV_SLOTS            = 8                // 1..7 (idx 0 unused)
MAX_DMABUFS              = 32
MAX_DEV_SESSIONS         = 32               // per-open handle session recording lease_epoch!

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

region rodata
    str_dev_blk:  byte "[DEV] Modern VirtIO-Blk online (cap_sectors=", 0
    str_dev_rng:  byte "[DEV] Modern VirtIO-Rng online\n", 0
    str_dev_net:  byte "[DEV] Modern VirtIO-Net online\n", 0
    str_dev_gpu:  byte "[DEV] Modern VirtIO-GPU online\n", 0
    str_dev_gop:  byte "[DEV] UEFI GOP Display online\n", 0
    str_rparen:   byte ")\n", 0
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
    dev_last_quar_pa:  reserve u64          // records last quarantined PA for B5 verification
    devs_pool:         reserve u8[MAX_DEV_SLOTS * DevRec.SIZE]
    sessions_pool:     reserve u8[MAX_DEV_SESSIONS * DevSession.SIZE]
    dmabufs_pool:      reserve u8[MAX_DMABUFS * DmaBufRec.SIZE]
    // Per-probe BAR VA cache (6 BARs)
    probe_bar_va:      reserve u64[6]
end

region text
    // ---- PCI Bus 0 Config Space Access (x86_64 0xCF8/0xCFC; aarch64 ECAM MMIO) ----
    // pci_cfg_read32(arg0=dev, arg1=reg) -> ret0=u32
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
                t0 <<= 11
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
                    a0 <<= 15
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

    // pci_cfg_write32(arg0=dev, arg1=reg, arg2=val)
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
                t0 <<= 11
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
                    a0 <<= 15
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
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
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

                // Always probe BAR size (disable MEM decode briefly while sizing)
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
                    movi @t0, 0x100000
                    if bsz >u t0 then
                        bsz = t0                        // cap MMIO map window at 1 MiB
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

                // Enable MEM_SPACE (1<<1) | BUS_MASTER (1<<2) | INTX_DISABLE (1<<10)
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_read32
                a2 := r0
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

                // Read max queue_size (+0x18); fail if 0
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_read16
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // Program queue_size = VIRTQ_SIZE (64)
                a0 = cva
                a0 += 0x18
                a1 = VIRTQ_SIZE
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
                t0 = pdev
                t0 <<= 3
                mem32[dr + DevRec.bdf] = t0:32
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
                    addr @a0, dev_disp_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_gpu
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
        stack_max 512
        stack_net 0
    end
    dev_init:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, pdev @ abi.s1, vd @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                boot = in_boot
                addr @a0, dev_lock
                invoke lck.lock_init

                movi @t0, PCI_MMIO_BUMP_INIT
                addr @t1, pci_mmio_bump
                mem64[t1] = t0

                // On aarch64 virt, map ECAM bus 0 (1 MiB @ 0x40_1000_0000) UC (arch-neutral guard!)
                movi @a0, A64_ECAM_BASE_PA
                if a0 ~= 0 then
                    movi @a1, 0x100000
                    a2 = typ.MEM_ATTR_UC
                    invoke vmm.vmm_map_mmio
                    if r1 == err.OK then
                        addr @t0, pci_ecam_va
                        mem64[t0] = r0
                    end
                end

                // Scan PCI bus 0 devices 0..31
                pdev = 0
                while pdev <u 32 do
                    a0 := pdev
                    a1 = 0x00
                    invoke pci_cfg_read32
                    vd := r0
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
                        if a1 ~= 0 then
                            a0 := pdev
                            a2 := vd
                            invoke virtio_probe_pci
                        end
                    end
                    pdev += 1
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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dr_s: u64, np_s: u64), align 16
                pidx = in_p
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
                saved := r0

                i = 1
                while i <u MAX_DMABUFS do
                    rec = i
                    rec <<= 6                           // * DmaBufRec.SIZE (64)
                    addr @t0, dmabufs_pool
                    rec += t0
                    t0:32 = mem32[rec + DmaBufRec.in_use]
                    if t0:32 ~= 0 then
                        t0:32 = mem32[rec + DmaBufRec.owner_proc]
                        if t0:32 == pidx:32 then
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
                                    mem32[rec + DmaBufRec.in_use] = t0:32
                                end
                            end
                        end
                    end
                    i += 1
                end

                addr @a0, dev_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
            end
            ret
        end

    // dev_poll_all(cpu) — matches devt.cb_dev_poll_fn (expanded in Commit 4 for VirtIO-Net RX!)
    align 4
    contract dev_poll_all
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    dev_poll_all:
        do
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
        stack_max 384
        stack_net 0
    end
    dev_sys_control:
        do
            let in_dh @ abi.arg0, in_op @ abi.arg1, in_a0 @ abi.arg2, in_a1 @ abi.arg3
            let op @ abi.s0, ca0 @ abi.s1, ca1 @ abi.s2, sidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(res_v: u64, res_e: u64, dr_s: u64, tmp: u8[64]), align 16
                op = in_op
                ca0 = in_a0
                ca1 = in_a1
                t0 = 0
                mem64[stack + frame.res_v] = t0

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
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t1 := r0                                // DevRec*
                mem64[stack + frame.dr_s] = t1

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
                else
                    t0 = err.ERR_UNSUPPORTED
                    mem64[stack + frame.res_e] = t0
                end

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
        stack_max 512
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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ent: u8[64], ev: u8[64], dma_i: u64, rid_s: u64, saved: u64, io_e: u64), align 16
                uva = in_va
                cnt = in_cnt
                acc = 0

                a0 := in_ph
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WRITE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_i := r0

                if cnt == 0 then
                    r0 = 0
                    r1 = err.OK
                    goto .done
                end

                while acc <u cnt do
                    // 1. Snapshot 64B IoSubmitEntry from user memory
                    addr_stack @a0, frame.ent
                    a1 = acc
                    a1 <<= 6
                    a1 += uva
                    a2 = ipc.IoSubmitEntry.SIZE
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        goto .batch_err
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
                    acc += 1
                end
                r0 := acc
                r1 = err.OK
                goto .done

            .batch_err:
                if acc ~= 0 then
                    r0 := acc
                    r1 = err.OK
                else
                    r1 := r0
                    r0 = 0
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
end
