// boot/common/boot_pt.asm — Portable 4-level (48-bit, 4 KiB / 2 MiB) W^X page-table builder
// Shared identically across x86_64 and aarch64 boot adapters (M0 direct shims & M2 UEFI).

import "std/abi/gex.asm" as gex
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

if_arch x86
    bits 64
    PT_RX_LEAF      = (1 << 0) | (1 << 8)
    PT_RO_NX_LEAF   = (1 << 0) | (1 << 8) | (1 << 63)
    PT_RW_NX_LEAF   = (1 << 0) | (1 << 1) | (1 << 8) | (1 << 63)
    PT_TRAMP_LEAF   = (1 << 0)
    PT_DEV_LEAF     = (1 << 0) | (1 << 1) | (1 << 4) | (1 << 63)
elseif_arch aarch64
    PT_RX_LEAF      = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 54)
    PT_RO_NX_LEAF   = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    PT_RW_NX_LEAF   = 3 | (0 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    PT_TRAMP_LEAF   = PT_RX_LEAF
    PT_DEV_LEAF     = 3 | (2 << 2) | (0 << 6) | (1 << 10) | (1 << 53) | (1 << 54)
end

PT_ADDR_MASK = 0x0000fffffffff000

struct PtPool
    cur:  u64
    endp: u64
end
assert PtPool.SIZE == 16

region text
    // pt_alloc_page(arg0=pool_ptr) -> ret0=zeroed 4 KiB PA (or 0 on OOM)
    align 4
    contract pt_alloc_page
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    pt_alloc_page:
        do
            let pool @ abi.arg0, cur @ abi.arg1, endp @ abi.arg2, p @ abi.ret0, z @ abi.t0, psz @ abi.arg3
            cur = mem64[pool + PtPool.cur]
            endp = mem64[pool + PtPool.endp]
            if cur >=u endp then
                p = 0
                ret
            end
            psz = typ.PAGE_SIZE
            endp = cur
            endp += psz
            mem64[pool + PtPool.cur] = endp
            p := cur
            z = 0
            while cur <u endp do
                mem64[cur] = z
                cur += 8
            end
            ret
        end

    // pt_ensure_table(arg0=pool, arg1=tbl, arg2=idx) -> ret0=child_pa (or 0)
    align 4
    contract pt_ensure_table
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    pt_ensure_table:
        do
            let pool @ abi.arg0, tbl @ abi.arg1, idx @ abi.arg2
            let s_tbl @ abi.s0, s_idx @ abi.s1, ent @ abi.ret0, m @ abi.t0, tmp @ abi.arg3
            tmp = mem64[tbl + idx * 8]
            m = tmp
            m &= 1
            if m ~= 0 then
                movi @m, PT_ADDR_MASK
                ent = tmp
                ent &= m
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                s_tbl = tbl
                s_idx = idx
                invoke pt_alloc_page
                if ent ~= 0 then
                    m = ent
                    m |= 3
                    mem64[s_tbl + s_idx * 8] = m
                end
            end
            ret
        end

    // pt_map_range(arg0=pool, arg1=root_pa, arg2=va, arg3=pa, arg4=len, arg5=page_flags)
    // Maps 2 MiB leaves when va/pa/rem are 2 MiB aligned and slot is empty, else 4 KiB leaves.
    align 4
    contract pt_map_range
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    pt_map_range:
        do
            let in_pool @ abi.arg0, in_root @ abi.arg1, in_va @ abi.arg2
            let in_pa @ abi.arg3, in_len @ abi.arg4, in_flg @ abi.arg5
            let pool @ abi.s0, root @ abi.s1, va @ abi.s2, pa @ abi.s3, rem @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, m @ abi.t0, ent @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(flg: u64), align 16
                pool = in_pool
                root = in_root
                va = in_va
                pa = in_pa
                rem = in_len
                mem64[stack + frame.flg] = in_flg

                while rem ~= 0 do
                    // Walk L4 -> L3 -> L2
                    a0 := pool
                    a1 := root
                    a2 = va
                    a2 >>= 39
                    a2 &= 0x1ff
                    invoke pt_ensure_table
                    if r0 == 0 then
                        goto .done
                    end
                    a1 := r0
                    a0 := pool
                    a2 = va
                    a2 >>= 30
                    a2 &= 0x1ff
                    invoke pt_ensure_table
                    if r0 == 0 then
                        goto .done
                    end
                    a1 := r0

                    // Try 2 MiB leaf at L2 if aligned, rem >= 2 MiB, and L2 slot is empty
                    a2 = va
                    a2 >>= 21
                    a2 &= 0x1ff
                    movi @m, 0x1fffff
                    a0 = va
                    a0 |= pa
                    a0 &= m
                    if a0 == 0 then
                        movi @m, 0x200000
                        if rem >=u m then
                            ent = mem64[a1 + a2 * 8]
                            ent &= 1
                            if ent == 0 then
                                ent = mem64[stack + frame.flg]
                                if_arch x86
                                    or @ent, 0x80
                                elseif_arch aarch64
                                    and @ent, @ent, -3
                                end
                                ent |= pa
                                mem64[a1 + a2 * 8] = ent
                                va += m
                                pa += m
                                rem -= m
                                continue
                            end
                        end
                    end

                    // Descend L2 -> L1 and install 4 KiB leaf (a1 already holds L2 table PA)
                    a0 := pool
                    invoke pt_ensure_table
                    if r0 == 0 then
                        goto .done
                    end
                    a2 = va
                    a2 >>= 12
                    a2 &= 0x1ff
                    movi @m, PT_ADDR_MASK
                    ent = pa
                    ent &= m
                    m = mem64[stack + frame.flg]
                    ent |= m
                    mem64[r0 + a2 * 8] = ent
                    m = typ.PAGE_SIZE
                    va += m
                    pa += m
                    if rem <=u m then
                        rem = 0
                    else
                        rem -= m
                    end
                end
            .done:
            end
            ret
        end

    // pt_map_hhdm(arg0=pool, arg1=root_pa, arg2=mmap_ptr, arg3=mmap_cnt)
    align 4
    contract pt_map_hhdm
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 208
        stack_net 0
    end
    pt_map_hhdm:
        do
            let in_pool @ abi.arg0, in_root @ abi.arg1, in_mmap @ abi.arg2, in_cnt @ abi.arg3
            let pool @ abi.s0, root @ abi.s1, cur @ abi.s2, rem @ abi.s3, hhdm @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let k @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pool = in_pool
                root = in_root
                cur = in_mmap
                rem = in_cnt
                movi @hhdm, typ.GROUDON_HHDM_BASE

                while rem ~= 0 do
                    k:32 = mem32[cur + bi.GroudonMemRegion.kind]
                    if k:32 == bi.MEM_REGION_USABLE then
                        goto .do_map
                    end
                    if k:32 == bi.MEM_REGION_ACPI_RECLAIM then
                        goto .do_map
                    end
                    if k:32 ~= bi.MEM_REGION_BOOT_RECLAIM then
                        goto .next
                    end
                .do_map:
                    a0 := pool
                    a1 := root
                    a3 = mem64[cur + bi.GroudonMemRegion.base]
                    a4 = mem64[cur + bi.GroudonMemRegion.len]
                    a2 = a3
                    movi @k, typ.PAGE_MASK
                    a3 &= k
                    a4 += a2
                    a4 += typ.PAGE_OFFSET_MASK
                    a4 &= k
                    a4 -= a3
                    a2 = a3
                    a2 += hhdm
                    movi @a5, PT_RW_NX_LEAF
                    invoke pt_map_range
                .next:
                    cur += bi.GroudonMemRegion.SIZE
                    rem -= 1
                end
            end
            ret
        end

    // pt_map_kernel(arg0=pool, arg1=root_pa, arg2=gex_ptr, arg3=kphys)
    // Walks validated GexSegment[0..seg_count), mapping strict W^X at higher-half VA + W^X-safe HHDM aliases.
    align 4
    contract pt_map_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 240
        stack_net 0
    end
    pt_map_kernel:
        do
            let in_pool @ abi.arg0, in_root @ abi.arg1, in_gex @ abi.arg2, in_kphys @ abi.arg3
            let pool @ abi.s0, root @ abi.s1, seg @ abi.s2, rem @ abi.s3, kphys @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let flg @ abi.t0, hflg @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(seg_pa: u64, seg_len: u64, hhdm_flg: u64), align 16
                pool = in_pool
                root = in_root
                kphys = in_kphys
                rem = mem8[in_gex + gex.GexHeader.seg_count]
                seg = in_gex
                seg += gex.GexHeader.SIZE

                while rem ~= 0 do
                    a3 = mem64[seg + gex.GexSegment.vaddr_rva]
                    movi @a2, typ.GROUDON_KERNEL_VBASE
                    a2 += a3                        // higher-half VA
                    a3 += kphys                     // backing PA
                    a4 = mem64[seg + gex.GexSegment.mem_size]
                    mem64[stack + frame.seg_pa] = a3
                    mem64[stack + frame.seg_len] = a4

                    flg = mem8[seg + gex.GexSegment.kind]
                    if flg == gex.SEG_RX then
                        movi @a5, PT_RX_LEAF
                        movi @hflg, PT_RO_NX_LEAF
                    elseif flg == gex.SEG_RW then
                        movi @a5, PT_RW_NX_LEAF
                        movi @hflg, PT_RW_NX_LEAF
                    else                            // SEG_RO or SEG_RO_REL
                        movi @a5, PT_RO_NX_LEAF
                        movi @hflg, PT_RO_NX_LEAF
                    end
                    mem64[stack + frame.hhdm_flg] = hflg

                    a0 := pool
                    a1 := root
                    invoke pt_map_range

                    a0 := pool
                    a1 := root
                    a3 = mem64[stack + frame.seg_pa]
                    movi @a2, typ.GROUDON_HHDM_BASE
                    a2 += a3
                    a4 = mem64[stack + frame.seg_len]
                    a5 = mem64[stack + frame.hhdm_flg]
                    invoke pt_map_range

                    seg += gex.GexSegment.SIZE
                    rem -= 1
                end
            end
            ret
        end

    // boot_finalize_info(arg0=boot_info, arg1=kphys, arg2=ksize, arg3=mmap_phys, arg4=mmap_cnt)
    align 4
    contract boot_finalize_info
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.t0, flags
        stack_max 0
        stack_net 0
    end
    boot_finalize_info:
        do
            let info @ abi.arg0, kphys @ abi.arg1, ksize @ abi.arg2, mphys @ abi.arg3, mcnt @ abi.arg4
            let t0 @ abi.t0
            movi @t0, bi.GROUDON_BOOT_MAGIC
            mem64[info + bi.GroudonBootInfo.magic] = t0
            t0 = bi.GROUDON_BOOT_VERSION
            mem32[info + bi.GroudonBootInfo.version] = t0:32
            t0 = bi.GroudonBootInfo.SIZE
            mem32[info + bi.GroudonBootInfo.size] = t0:32
            movi @t0, typ.GROUDON_HHDM_BASE
            mem64[info + bi.GroudonBootInfo.hhdm_base] = t0
            mem64[info + bi.GroudonBootInfo.kernel_phys_base] = kphys
            movi @t0, typ.GROUDON_KERNEL_VBASE
            mem64[info + bi.GroudonBootInfo.kernel_virt_base] = t0
            mem64[info + bi.GroudonBootInfo.kernel_size] = ksize
            mem64[info + bi.GroudonBootInfo.mmap_phys] = mphys
            mem32[info + bi.GroudonBootInfo.mmap_count] = mcnt:32
            t0 = bi.GroudonMemRegion.SIZE
            mem32[info + bi.GroudonBootInfo.mmap_entry_size] = t0:32
            ret
        end

    // boot_inject_fault(arg0=boot_info_pa, arg1=boot_va, arg2=mmap_pa, arg3=fault_id) -> ret0=boot_va
    align 4
    contract boot_inject_fault
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    boot_inject_fault:
        do
            let info @ abi.arg0, bva @ abi.arg1, mmap @ abi.arg2, fid @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0
            if fid == 1 then
                movi @t0, 0xdeadbeef
                mem64[info + bi.GroudonBootInfo.magic] = t0
            elseif fid == 2 then
                t0 = 99
                mem32[info + bi.GroudonBootInfo.version] = t0:32
            elseif fid == 3 then
                t0 = mem64[mmap + bi.GroudonMemRegion.base]
                mem64[mmap + bi.GroudonMemRegion.SIZE + bi.GroudonMemRegion.base] = t0
            elseif fid == 4 then
                movi @t0, typ.GROUDON_HHDM_LIMIT
                mem64[mmap + bi.GroudonMemRegion.base] = t0
                t0 = typ.PAGE_SIZE
                mem64[mmap + bi.GroudonMemRegion.len] = t0
                t0 = bi.MEM_REGION_USABLE
                mem32[mmap + bi.GroudonMemRegion.kind] = t0:32
            elseif fid == 5 then
                t0 = 0
                mem64[info + bi.GroudonBootInfo.rsdp_phys] = t0
                mem64[info + bi.GroudonBootInfo.dtb_phys] = t0
            elseif fid == 6 then
                r0 = 0x1000
                ret
            end
            r0 := bva
            ret
        end
end
