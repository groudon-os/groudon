// src/l2_mm/vmm.asm — L2 MM: Canonical 4-level W^X VMM, RAM-only HHDM, VM_GUARD_BOTH & G3 PTE auditor
// Spec: docs/spec/03-memory-and-vmm.md §1–§5, 09-bringup-milestones-and-verification.md §1

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/lock_types.asm" as lt
import "l1/tlb.asm" as tlb
import "l1/lock.asm" as lck

if_arch x86
    bits 64
    VMM_RX_LEAF     = (1 << 0) | (1 << 8)                                 // P | G
    VMM_RX_NG_LEAF  = (1 << 0)                                            // P (non-global RX, for AP tramp)
    VMM_RO_NX_LEAF  = (1 << 0) | (1 << 8) | (1 << 63)                     // P | G | NX
    VMM_RO_NG_LEAF  = (1 << 0) | (1 << 63)                                // P | NX (non-global RO, for fw/temp)
    VMM_RW_NX_LEAF  = (1 << 0) | (1 << 1) | (1 << 8) | (1 << 63)          // P | W | G | NX
    VMM_UC_LEAF     = (1 << 0) | (1 << 1) | (1 << 4) | (1 << 63)          // P | W | PCD(PAT2=UC) | NX
    VMM_WC_LEAF     = (1 << 0) | (1 << 1) | (1 << 3) | (1 << 63)          // P | W | PWT(PAT1=WC) | NX
    VMM_USER_TABLE  = (1 << 0) | (1 << 1) | (1 << 2)                      // P | W | U/S
    VMM_USER_RX     = (1 << 0) | (1 << 2)                                 // P | U/S (nG, exec)
    VMM_USER_RO     = (1 << 0) | (1 << 2) | (1 << 63)                     // P | U/S | NX (nG)
    VMM_USER_RW     = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 63)          // P | W | U/S | NX (nG)
    L4_KERN_START   = 256
    L4_HHDM_START   = 272
    L4_HHDM_END     = 400
    VMM_HAS_PML4_0  = 1
    VMM_HUGE_MASK   = 0x80
    VMM_HUGE_VAL    = 0x80
    VMM_SPLIT_AND   = 0xfff0000000000f7f
    VMM_SPLIT_OR    = 0
elseif_arch aarch64
    // Attr0=WB(0<<2), Attr1=NC/WC(1<<2), Attr2=Device/UC(2<<2), AP_RW=0<<6, AP_RO=2<<6, SH_IS=3<<8, AF=1<<10, PXN=1<<53, UXN=1<<54, PAGE=3
    VMM_RX_LEAF     = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 54)
    VMM_RX_NG_LEAF  = VMM_RX_LEAF
    VMM_RO_NX_LEAF  = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_RO_NG_LEAF  = VMM_RO_NX_LEAF
    VMM_RW_NX_LEAF  = 3 | (0 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_UC_LEAF     = 3 | (2 << 2) | (0 << 6) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_WC_LEAF     = 3 | (1 << 2) | (0 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_USER_TABLE  = 3
    VMM_USER_RX     = 3 | (3 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53)
    VMM_USER_RO     = 3 | (3 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    VMM_USER_RW     = 3 | (1 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    L4_KERN_START   = 0
    L4_HHDM_START   = 272
    L4_HHDM_END     = 400
    VMM_HAS_PML4_0  = 0
    VMM_HUGE_MASK   = 2
    VMM_HUGE_VAL    = 0
    VMM_SPLIT_AND   = 0xfff0000000000fff
    VMM_SPLIT_OR    = 2
end

VMM_ADDR_MASK       = 0x0000fffffffff000
VMM_PT_CACHE_CAP    = 2048

region bss, nobits, align=16
    vmm_lock:           reserve u8[lt.SpinLock.SIZE]
    vmm_kern_root_pa:   reserve u64
    vmm_bump_cur:       reserve u64
    vmm_bump_end:       reserve u64
    vmm_mmio_cursor:    reserve u64
    vmm_fw_cursor:      reserve u64
    vmm_rx_pages:       reserve u64
    vmm_ro_pages:       reserve u64
    vmm_pt_cache:       reserve u64[VMM_PT_CACHE_CAP]
    vmm_pt_cache_len:   reserve u64
end

region text
    // vmm_alloc_pt_page() -> ret0=zeroed 4 KiB PA (or 0 on OOM)
    // Draws from supplied runtime PT cache first, else boot bump window (during vmm_init_kernel).
    align 4
    contract vmm_alloc_pt_page
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    vmm_alloc_pt_page:
        do
            let p @ abi.arg1, n @ abi.arg2, va @ abi.arg3, end_va @ abi.arg0
            let pa @ abi.ret0, t0 @ abi.t0

            addr @p, vmm_pt_cache_len
            n = mem64[p]
            if n ~= 0 then
                n -= 1
                mem64[p] = n
                addr @p, vmm_pt_cache
                pa = mem64[p + n * 8]
            else
                addr @p, vmm_bump_cur
                pa = mem64[p]
                addr @va, vmm_bump_end
                n = mem64[va]
                if pa >=u n then
                    pa = 0
                    ret
                end
                t0 = typ.PAGE_SIZE
                va = pa
                va += t0
                if va >u n then
                    pa = 0
                    ret
                end
                mem64[p] = va
            end

            // Zero 4 KiB page via HHDM
            movi @va, typ.GROUDON_HHDM_BASE
            va += pa
            t0 = typ.PAGE_SIZE
            n = va
            n += t0
            t0 = 0
            while va <u n do
                mem64[va] = t0
                va += 8
            end
            ret
        end

    // vmm_supply_pt_page(arg0=pa) -> ret0=OK(0) or ERR_AGAIN if cache full
    align 4
    contract vmm_supply_pt_page
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    vmm_supply_pt_page:
        do
            let pa @ abi.arg0, p @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, tbl @ abi.t0
            addr @p, vmm_pt_cache_len
            n = mem64[p]
            if n >=u VMM_PT_CACHE_CAP then
                r0 = err.ERR_AGAIN
                ret
            end
            addr @tbl, vmm_pt_cache
            mem64[tbl + n * 8] = pa
            n += 1
            mem64[p] = n
            r0 = err.OK
            ret
        end

    // vmm_ensure_table(arg0=tbl_pa, arg1=idx) -> ret0=child_pa (or 0 on OOM)
    // Safely splits an existing 2 MiB huge/block leaf into 512 equivalent 4 KiB leaves before returning child PA.
    align 4
    contract vmm_ensure_table
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    vmm_ensure_table:
        do
            let tbl_pa @ abi.arg0, idx @ abi.arg1
            let s_tbl @ abi.s0, s_idx @ abi.s1, s_raw @ abi.s2, s_ent @ abi.s3
            let va @ abi.arg2, raw @ abi.arg3
            let ent @ abi.ret0, m @ abi.t0

            movi @va, typ.GROUDON_HHDM_BASE
            va += tbl_pa
            raw = mem64[va + idx * 8]
            m = raw
            m &= 1
            if m ~= 0 then
                // Distinguish an existing child table from a 2 MiB huge/block leaf!
                m = raw
                m &= VMM_HUGE_MASK
                if m ~= VMM_HUGE_VAL then
                    movi @m, VMM_ADDR_MASK
                    ent = raw
                    ent &= m
                    ret
                end
                // Split 2 MiB huge/block leaf into 512 equivalent 4 KiB leaves before publishing L2 table pointer
                frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                    s_tbl = tbl_pa
                    s_idx = idx
                    s_raw = raw
                    invoke vmm_alloc_pt_page
                    s_ent := ent
                    if s_ent ~= 0 then
                        movi @m, VMM_ADDR_MASK
                        tbl_pa = s_raw
                        tbl_pa &= m                     // 2 MiB aligned physical base
                        movi @raw, VMM_SPLIT_AND
                        raw &= s_raw
                        movi @m, VMM_SPLIT_OR
                        raw |= m
                        movi @va, typ.GROUDON_HHDM_BASE
                        va += s_ent
                        idx = 0
                        while idx <u 512 do
                            m = tbl_pa
                            m |= raw
                            mem64[va + idx * 8] = m
                            movi @m, typ.PAGE_SIZE
                            tbl_pa += m
                            idx += 1
                        end
                        if_arch x86
                            sfence
                        elseif_arch aarch64
                            dsb ishst
                        end
                        movi @va, typ.GROUDON_HHDM_BASE
                        va += s_tbl
                        m = s_ent
                        m |= 3
                        mem64[va + s_idx * 8] = m
                    end
                    ent := s_ent
                end
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                s_tbl = tbl_pa
                s_idx = idx
                invoke vmm_alloc_pt_page
                if ent ~= 0 then
                    movi @va, typ.GROUDON_HHDM_BASE
                    va += s_tbl
                    m = ent
                    m |= 3
                    mem64[va + s_idx * 8] = m
                end
            end
            ret
        end

    // vmm_map_raw(arg0=root_pa, arg1=va, arg2=pa, arg3=len, arg4=page_flags) -> ret0=OK(0) or ERR_OOM
    align 4
    contract vmm_map_raw
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    vmm_map_raw:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1, in_pa @ abi.arg2, in_len @ abi.arg3, in_flg @ abi.arg4
            let root @ abi.s0, va @ abi.s1, pa @ abi.s2, rem @ abi.s3, flg @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, tbl_va @ abi.arg2, l2_pa @ abi.arg3, r0 @ abi.ret0, m @ abi.t0, ent @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                root = in_root
                va = in_va
                pa = in_pa
                rem = in_len
                flg = in_flg

                while rem ~= 0 do
                    // Walk L4 -> L3 -> L2
                    a0 := root
                    a1 = va
                    a1 >>= 39
                    a1 &= 0x1ff
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    a0 := r0
                    a1 = va
                    a1 >>= 30
                    a1 &= 0x1ff
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    l2_pa := r0

                    // Try 2 MiB leaf when aligned & rem >= 2 MiB & slot empty
                    a1 = va
                    a1 >>= 21
                    a1 &= 0x1ff
                    movi @m, 0x1fffff
                    a0 = va
                    a0 |= pa
                    a0 &= m
                    if a0 == 0 then
                        movi @m, 0x200000
                        if rem >=u m then
                            movi @tbl_va, typ.GROUDON_HHDM_BASE
                            tbl_va += l2_pa
                            ent = mem64[tbl_va + a1 * 8]
                            ent &= 1
                            if ent == 0 then
                                ent = flg
                                if_arch x86
                                    or @ent, 0x80
                                elseif_arch aarch64
                                    and @ent, @ent, -3
                                end
                                ent |= pa
                                mem64[tbl_va + a1 * 8] = ent
                                va += m
                                pa += m
                                rem -= m
                                continue
                            end
                        end
                    end

                    // Descend L2 -> L1 & install 4 KiB leaf
                    a0 := l2_pa
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    movi @tbl_va, typ.GROUDON_HHDM_BASE
                    tbl_va += r0
                    a1 = va
                    a1 >>= 12
                    a1 &= 0x1ff
                    movi @m, VMM_ADDR_MASK
                    ent = pa
                    ent &= m
                    ent |= flg
                    mem64[tbl_va + a1 * 8] = ent
                    m = typ.PAGE_SIZE
                    va += m
                    pa += m
                    if rem <=u m then
                        rem = 0
                    else
                        rem -= m
                    end
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // vmm_is_mapped_4k(arg0=root_pa, arg1=va) -> ret0=1 if leaf mapped else 0
    align 4
    contract vmm_is_mapped_4k
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    vmm_is_mapped_4k:
        do
            let tbl @ abi.arg0, va @ abi.arg1, idx @ abi.arg2, hhdm @ abi.arg3
            let r0 @ abi.ret0, ent @ abi.t0

            movi @hhdm, typ.GROUDON_HHDM_BASE
            // L4
            idx = va
            idx >>= 39
            idx &= 0x1ff
            tbl += hhdm
            ent = mem64[tbl + idx * 8]
            r0 = ent
            r0 &= 1
            if r0 == 0 then
                ret
            end
            movi @idx, VMM_ADDR_MASK
            tbl = ent
            tbl &= idx
            tbl += hhdm
            // L3
            idx = va
            idx >>= 30
            idx &= 0x1ff
            ent = mem64[tbl + idx * 8]
            r0 = ent
            r0 &= 1
            if r0 == 0 then
                ret
            end
            movi @idx, VMM_ADDR_MASK
            tbl = ent
            tbl &= idx
            tbl += hhdm
            // L2
            idx = va
            idx >>= 21
            idx &= 0x1ff
            ent = mem64[tbl + idx * 8]
            r0 = ent
            r0 &= 1
            if r0 == 0 then
                ret
            end
            // Check 2 MiB leaf
            if_arch x86
                test @ent, 0x80
                jz .not_2m
                mov @r0, 1
                ret
            .not_2m:
            elseif_arch aarch64
                tst @ent, 2
                b.ne .not_2m
                mov @r0, 1
                ret
            .not_2m:
            end
            movi @idx, VMM_ADDR_MASK
            tbl = ent
            tbl &= idx
            tbl += hhdm
            // L1
            idx = va
            idx >>= 12
            idx &= 0x1ff
            ent = mem64[tbl + idx * 8]
            r0 = ent
            r0 &= 1
            ret
        end

    // vmm_init_kernel(arg0=boot_va, arg1=bump_base, arg2=bump_end, arg3=rx_bytes, arg4=ro_bytes)
    // Builds canonical 4-level kernel page tables:
    //   - RAM-only HHDM (< 64 TiB), with RO+NX HHDM aliases for kernel RX/RO pages
    //   - Strict W^X kernel image at 0xffffffff80000000
    //   - Pre-allocated upper-half L3 PDPT roots on x86_64 (PML4[256..511])
    //   - Sparse PageFrame[] at 0xffffd00000000000 covering only Direct-Mappable RAM spans
    //   - Early UART fixmap at 0xffffc80000000000 (if MMIO UART)
    //   - Unmaps 1-page boot identity trampoline via tlb_switch_kernel_root
    // Returns (ret0=bump_used_end, ret1=err)
    align 4
    contract vmm_init_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    vmm_init_kernel:
        do
            let in_boot @ abi.arg0, in_bb @ abi.arg1, in_be @ abi.arg2
            let in_rx @ abi.arg3, in_ro @ abi.arg4
            let boot @ abi.s0, root @ abi.s1, cur @ abi.s2, cnt @ abi.s3, kphys @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rx_sz: u64, ro_sz: u64, rw_sz: u64, pf_va: u64, pf_end: u64), align 16
                boot = in_boot
                mem64[stack + frame.rx_sz] = in_rx
                mem64[stack + frame.ro_sz] = in_ro

                // Save rx/ro page counts for live G3 PTE alias auditor
                addr @t0, vmm_rx_pages
                t1 = in_rx
                t1 >>= typ.PAGE_SHIFT
                mem64[t0] = t1
                addr @t0, vmm_ro_pages
                t1 = in_ro
                t1 >>= typ.PAGE_SHIFT
                mem64[t0] = t1

                // Initialize VMM lock, bump window, MMIO cursor, and temp firmware RO cursor
                addr @a0, vmm_lock
                invoke lck.lock_init
                addr @t0, vmm_bump_cur
                mem64[t0] = in_bb
                addr @t0, vmm_bump_end
                mem64[t0] = in_be
                addr @t0, vmm_pt_cache_len
                t1 = 0
                mem64[t0] = t1
                movi @t1, typ.GROUDON_MMIO_BASE
                a0 = typ.PAGE_SIZE
                t1 += a0
                addr @t0, vmm_mmio_cursor
                mem64[t0] = t1
                movi @t1, typ.GROUDON_VMALLOC_BASE
                addr @t0, vmm_fw_cursor
                mem64[t0] = t1

                // Allocate canonical L4 root
                invoke vmm_alloc_pt_page
                if r0 == 0 then
                    r1 = err.ERR_OOM
                    goto .done
                end
                root := r0
                addr @t0, vmm_kern_root_pa
                mem64[t0] = root

                // On x86_64: pre-allocate & pin all 256 upper-half L3 PDPT roots (PML4[256..511])
                // (prevents cross-process PML4 sync races per spec 03 §1)
                if_arch x86
                    mov @cnt, 256
                .pin_l3:
                    mov rdi, @root
                    mov rsi, @cnt
                    call vmm_ensure_table
                    test rax, rax
                    jz .oom_x64
                    inc @cnt
                    cmp @cnt, 512
                    jb .pin_l3
                    jmp .pin_ok
                .oom_x64:
                    mov rax, 0
                    mov rdx, err.ERR_OOM
                    jmp .done_x64
                .pin_ok:
                elseif_arch aarch64
                end

                // 1. Map RAM-only HHDM for USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6) as RW+NX
                cur = mem64[boot + bi.GroudonBootInfo.mmap_phys]
                movi @t0, typ.GROUDON_HHDM_BASE
                cur += t0
                cnt:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]

                while cnt ~= 0 do
                    t0:32 = mem32[cur + bi.GroudonMemRegion.kind]
                    if t0:32 == bi.MEM_REGION_USABLE then
                        goto .map_hhdm
                    elseif t0:32 == bi.MEM_REGION_ACPI_RECLAIM then
                        goto .map_hhdm
                    elseif t0:32 == bi.MEM_REGION_BOOT_RECLAIM then
                        goto .map_hhdm
                    end
                    goto .next_hhdm
                .map_hhdm:
                    a2 = mem64[cur + bi.GroudonMemRegion.base]
                    a3 = mem64[cur + bi.GroudonMemRegion.len]
                    a1 = a2
                    movi @t0, typ.PAGE_MASK
                    a2 &= t0
                    a3 += a1
                    a3 += typ.PAGE_OFFSET_MASK
                    a3 &= t0
                    a3 -= a2
                    movi @a1, typ.GROUDON_HHDM_BASE
                    a1 += a2
                    a0 := root
                    movi @a4, VMM_RW_NX_LEAF
                    invoke vmm_map_raw
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                .next_hhdm:
                    cur += bi.GroudonMemRegion.SIZE
                    cnt -= 1
                end

                // 2. Map Strict W^X Kernel Image (RX, RO+NX, RW+NX) + W^X-safe HHDM kernel aliases
                kphys = mem64[boot + bi.GroudonBootInfo.kernel_phys_base]
                t0 = mem64[boot + bi.GroudonBootInfo.kernel_size]
                t1 = mem64[stack + frame.rx_sz]
                t0 -= t1
                t1 = mem64[stack + frame.ro_sz]
                t0 -= t1
                mem64[stack + frame.rw_sz] = t0

                // SEG_RX: higher-half RX + HHDM RO+NX
                a0 := root
                movi @a1, typ.GROUDON_KERNEL_VBASE
                a2 := kphys
                a3 = mem64[stack + frame.rx_sz]
                movi @a4, VMM_RX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                a0 := root
                movi @a1, typ.GROUDON_HHDM_BASE
                a1 += kphys
                a2 := kphys
                a3 = mem64[stack + frame.rx_sz]
                movi @a4, VMM_RO_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // SEG_RO: higher-half RO+NX + HHDM RO+NX
                t0 = mem64[stack + frame.rx_sz]
                a0 := root
                movi @a1, typ.GROUDON_KERNEL_VBASE
                a1 += t0
                a2 = kphys
                a2 += t0
                a3 = mem64[stack + frame.ro_sz]
                movi @a4, VMM_RO_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                t0 = mem64[stack + frame.rx_sz]
                a0 := root
                a2 = kphys
                a2 += t0
                movi @a1, typ.GROUDON_HHDM_BASE
                a1 += a2
                a3 = mem64[stack + frame.ro_sz]
                movi @a4, VMM_RO_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // SEG_RW: higher-half RW+NX + HHDM RW+NX
                t0 = mem64[stack + frame.rx_sz]
                t1 = mem64[stack + frame.ro_sz]
                t0 += t1
                a0 := root
                movi @a1, typ.GROUDON_KERNEL_VBASE
                a1 += t0
                a2 = kphys
                a2 += t0
                a3 = mem64[stack + frame.rw_sz]
                movi @a4, VMM_RW_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                t0 = mem64[stack + frame.rx_sz]
                t1 = mem64[stack + frame.ro_sz]
                t0 += t1
                a0 := root
                a2 = kphys
                a2 += t0
                movi @a1, typ.GROUDON_HHDM_BASE
                a1 += a2
                a3 = mem64[stack + frame.rw_sz]
                movi @a4, VMM_RW_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // 3. Preserve early MMIO UART fixmap at GROUDON_EARLY_UART_VA (Device/UC) if needed
                t0:32 = mem32[boot + bi.GroudonBootInfo.uart_kind]
                if t0:32 == bi.UART_KIND_PL011 then
                    goto .map_uart
                elseif t0:32 == bi.UART_KIND_NS16550_MMIO then
                    goto .map_uart
                end
                goto .skip_uart
            .map_uart:
                a0 := root
                movi @a1, typ.GROUDON_EARLY_UART_VA
                a2 = mem64[boot + bi.GroudonBootInfo.uart_addr]
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                a3 = typ.PAGE_SIZE
                movi @a4, VMM_UC_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
            .skip_uart:

                // 4. Map sparse PageFrame[] at 0xffffd00000000000 ONLY for Direct-Mappable RAM spans
                cur = mem64[boot + bi.GroudonBootInfo.mmap_phys]
                movi @t0, typ.GROUDON_HHDM_BASE
                cur += t0
                cnt:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]

                while cnt ~= 0 do
                    t0:32 = mem32[cur + bi.GroudonMemRegion.kind]
                    if t0:32 == bi.MEM_REGION_USABLE then
                        goto .map_pf
                    elseif t0:32 == bi.MEM_REGION_ACPI_RECLAIM then
                        goto .map_pf
                    elseif t0:32 == bi.MEM_REGION_BOOT_RECLAIM then
                        goto .map_pf
                    elseif t0:32 == bi.MEM_REGION_KERNEL_IMAGE then
                        goto .map_pf
                    end
                    goto .next_pf
                .map_pf:
                    a0 = mem64[cur + bi.GroudonMemRegion.base]
                    a1 = mem64[cur + bi.GroudonMemRegion.len]
                    a1 += a0
                    // Compute PageFrame VA range [pf_va, pf_end) rounded to 4 KiB pages
                    a0 >>= typ.PAGE_SHIFT
                    a0 <<= 5                            // * 32
                    movi @t0, typ.GROUDON_PAGEFRAME_BASE
                    a0 += t0
                    movi @t1, typ.PAGE_MASK
                    a0 &= t1
                    mem64[stack + frame.pf_va] = a0

                    a1 += typ.PAGE_OFFSET_MASK
                    a1 >>= typ.PAGE_SHIFT
                    a1 <<= 5
                    a1 += t0
                    a1 += typ.PAGE_OFFSET_MASK
                    a1 &= t1
                    mem64[stack + frame.pf_end] = a1

                    while a0 <u a1 do
                        a0 := root
                        a1 = mem64[stack + frame.pf_va]
                        invoke vmm_is_mapped_4k
                        if r0 == 0 then
                            invoke vmm_alloc_pt_page
                            if r0 == 0 then
                                r1 = err.ERR_OOM
                                goto .done
                            end
                            a2 := r0
                            a0 := root
                            a1 = mem64[stack + frame.pf_va]
                            a3 = typ.PAGE_SIZE
                            movi @a4, VMM_RW_NX_LEAF
                            invoke vmm_map_raw
                            if r0 ~= err.OK then
                                r1 := r0
                                r0 = 0
                                goto .done
                            end
                        end
                        a0 = mem64[stack + frame.pf_va]
                        t0 = typ.PAGE_SIZE
                        a0 += t0
                        mem64[stack + frame.pf_va] = a0
                        a1 = mem64[stack + frame.pf_end]
                    end
                .next_pf:
                    cur += bi.GroudonMemRegion.SIZE
                    cnt -= 1
                end

                // 5. Atomically activate canonical kernel page tables & unmap boot identity trampoline!
                a0 := root
                invoke tlb.tlb_switch_kernel_root

                // Freeze bump allocator (subsequent PT allocs come strictly from PMM via vmm_supply_pt_page)
                addr @t0, vmm_bump_cur
                r0 = mem64[t0]
                addr @t0, vmm_bump_end
                mem64[t0] = r0
                r1 = err.OK
            .done:
            .done_x64:
            end
            ret
        end

    // vmm_get_kern_root_pa() -> ret0=vmm_kern_root_pa
    align 4
    contract vmm_get_kern_root_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    vmm_get_kern_root_pa:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, vmm_kern_root_pa
            r0 = mem64[p]
            ret
        end

    // vmm_get_idle_root_pa() -> ret0=vmm_kern_root_pa (x86_64) or 0 (aarch64 EPD0=1)
    align 4
    contract vmm_get_idle_root_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    vmm_get_idle_root_pa:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            if_arch x86
                lea @p, [rip + vmm_kern_root_pa]
                mov @r0, [@p]
            elseif_arch aarch64
                mov @r0, 0
            end
            ret
        end

    // vmm_map_page(arg0=va, arg1=pa, arg2=prot, arg3=mem_attr, cpu) -> ret0=OK(0) or ERR_INVAL/ERR_OOM
    // Strict W^X: rejects VM_PROT_WRITE | VM_PROT_EXEC with ERR_INVAL before touching any PTE!
    align 4
    contract vmm_map_page
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_page:
        do
            let in_va @ abi.arg0, in_pa @ abi.arg1, in_prot @ abi.arg2, in_attr @ abi.arg3
            let va @ abi.s0, pa @ abi.s1, flg @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            // Alignment checks
            t0 = in_va
            t0 |= in_pa
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            // Strict W^X check (P0-3 / G3)
            t0 = in_prot
            t0 &= mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
            if t0 == mm.VM_PROT_WRITE | mm.VM_PROT_EXEC then
                r0 = err.ERR_INVAL
                ret
            end
            if in_prot == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                va = in_va
                pa = in_pa
                if in_attr == typ.MEM_ATTR_UC then
                    movi @flg, VMM_UC_LEAF
                elseif in_attr == typ.MEM_ATTR_WC then
                    movi @flg, VMM_WC_LEAF
                elseif in_prot == mm.VM_PROT_READ | mm.VM_PROT_EXEC then
                    movi @flg, VMM_RX_LEAF
                elseif in_prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                    movi @flg, VMM_RW_NX_LEAF
                else
                    movi @flg, VMM_RO_NX_LEAF
                end

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := va
                a2 := pa
                a3 = typ.PAGE_SIZE
                a4 := flg
                invoke vmm_map_raw
                res := r0
                if res == err.OK then
                    a0 := va
                    invoke tlb.tlb_flush_page
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // vmm_unmap_page(arg0=va, cpu) -> ret0=OK(0)
    // Clears a 4 KiB PTE in vmm_kern_root_pa and invalidates local TLB (caller broadcasts SMP shootdown).
    align 4
    contract vmm_unmap_page
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    vmm_unmap_page:
        do
            let in_va @ abi.arg0
            let va @ abi.s0, saved @ abi.s1
            let tbl @ abi.arg0, idx @ abi.arg1, hhdm @ abi.arg2, a2 @ abi.arg2, r0 @ abi.ret0, ent @ abi.t0, m @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                va = in_va
                addr @tbl, vmm_lock
                idx = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                movi @hhdm, typ.GROUDON_HHDM_BASE
                movi @m, VMM_ADDR_MASK
                addr @tbl, vmm_kern_root_pa
                tbl = mem64[tbl]
                tbl += hhdm
                idx = va
                idx >>= 39
                idx &= 0x1ff
                ent = mem64[tbl + idx * 8]
                idx = ent
                idx &= 1
                if idx == 0 then
                    goto .unlock
                end
                tbl = ent
                tbl &= m
                tbl += hhdm
                idx = va
                idx >>= 30
                idx &= 0x1ff
                ent = mem64[tbl + idx * 8]
                idx = ent
                idx &= 1
                if idx == 0 then
                    goto .unlock
                end
                tbl = ent
                tbl &= m
                tbl += hhdm
                idx = va
                idx >>= 21
                idx &= 0x1ff
                ent = mem64[tbl + idx * 8]
                idx = ent
                idx &= 1
                if idx == 0 then
                    goto .unlock
                end
                tbl = ent
                tbl &= m
                tbl += hhdm
                idx = va
                idx >>= 12
                idx &= 0x1ff
                ent = 0
                mem64[tbl + idx * 8] = ent
                tbl := va
                invoke tlb.tlb_flush_page
            .unlock:
                addr @tbl, vmm_lock
                idx := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 = err.OK
            end
            ret
        end

    // vmm_map_fw_ro(arg0=pa, arg1=len, cpu) -> (ret0=va, ret1=err)
    // Temporarily maps firmware tables (even in PVH RESERVED / ACPI_NVS) as RO+NX outside HHDM.
    align 4
    contract vmm_map_fw_ro
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_fw_ro:
        do
            let in_pa @ abi.arg0, in_len @ abi.arg1
            let pa @ abi.s0, alen @ abi.s1, va_base @ abi.s2, off @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_len == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                off = in_pa
                off &= typ.PAGE_OFFSET_MASK
                movi @t0, typ.PAGE_MASK
                pa = in_pa
                pa &= t0
                alen = in_len
                alen += off
                alen += typ.PAGE_OFFSET_MASK
                alen &= t0

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_fw_cursor
                va_base = mem64[t0]
                a0 = va_base
                a0 += alen
                mem64[t0] = a0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := va_base
                a2 := pa
                a3 := alen
                movi @a4, VMM_RO_NG_LEAF
                invoke vmm_map_raw
                pa := r0

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release

                if pa ~= err.OK then
                    r0 = 0
                    r1 := pa
                else
                    r0 = va_base
                    r0 += off
                    r1 = err.OK
                end
            end
            ret
        end

    // vmm_unmap_fw_ro(arg0=va, arg1=len, cpu) — unmaps pages previously mapped by vmm_map_fw_ro
    align 4
    contract vmm_unmap_fw_ro
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    vmm_unmap_fw_ro:
        do
            let in_va @ abi.arg0, in_len @ abi.arg1
            let cur @ abi.s0, end_va @ abi.s1, a0 @ abi.arg0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                movi @t0, typ.PAGE_MASK
                cur = in_va
                cur &= t0
                end_va = in_va
                end_va += in_len
                end_va += typ.PAGE_OFFSET_MASK
                end_va &= t0
                while cur <u end_va do
                    a0 := cur
                    invoke vmm_unmap_page
                    t0 = typ.PAGE_SIZE
                    cur += t0
                end
            end
            ret
        end

    // vmm_map_low_tramp(arg0=pa, cpu) -> ret0=OK(0) or ERR_OOM
    // Maps 1 identity page VA=pa -> PA=pa as non-global RX for x86_64 AP SIPI bootstrap (clears on teardown!).
    align 4
    contract vmm_map_low_tramp
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_low_tramp:
        do
            let in_pa @ abi.arg0
            let pa @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := pa
                a2 := pa
                a3 = typ.PAGE_SIZE
                movi @a4, VMM_RX_NG_LEAF
                invoke vmm_map_raw
                res := r0
                if res == err.OK then
                    a0 := pa
                    invoke tlb.tlb_flush_page
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // vmm_unmap_low_tramp(cpu) — clears PML4[0] on x86_64 & reloads CR3 so G3 audit sees PML4[0] == 0
    align 4
    contract vmm_unmap_low_tramp
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    vmm_unmap_low_tramp:
        do
            let saved @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                t0 = VMM_HAS_PML4_0
                if t0 ~= 0 then
                    addr @a0, vmm_kern_root_pa
                    a1 = mem64[a0]
                    movi @t0, typ.GROUDON_HHDM_BASE
                    a0 = a1
                    a0 += t0
                    t0 = 0
                    mem64[a0] = t0                          // Clear PML4[0] completely
                    a0 := a1
                    invoke tlb.tlb_switch_kernel_root
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
            end
            ret
        end

    // vmm_map_mmio(arg0=pa, arg1=len, arg2=mem_attr, cpu) -> (ret0=va, ret1=err)
    align 4
    contract vmm_map_mmio
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_mmio:
        do
            let in_pa @ abi.arg0, in_len @ abi.arg1, in_attr @ abi.arg2
            let pa @ abi.s0, alen @ abi.s1, va_base @ abi.s2, flg @ abi.s3, off @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_len == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_attr == typ.MEM_ATTR_WB then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64), align 16
                off = in_pa
                off &= typ.PAGE_OFFSET_MASK
                movi @t0, typ.PAGE_MASK
                pa = in_pa
                pa &= t0
                alen = in_len
                alen += off
                alen += typ.PAGE_OFFSET_MASK
                alen &= t0

                if in_attr == typ.MEM_ATTR_WC then
                    movi @flg, VMM_WC_LEAF
                else
                    movi @flg, VMM_UC_LEAF
                end

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                addr @t0, vmm_mmio_cursor
                va_base = mem64[t0]
                a0 = va_base
                a0 += alen
                mem64[t0] = a0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := va_base
                a2 := pa
                a3 := alen
                a4 := flg
                invoke vmm_map_raw
                pa := r0

                addr @a0, vmm_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release

                if pa ~= err.OK then
                    r1 := pa
                    r0 = 0
                else
                    r0 = va_base
                    r0 += off
                    r1 = err.OK
                end
            end
            ret
        end

    // vmm_map_kstack_slot(arg0=slot_idx, arg1=pa0, arg2=pa1, arg3=pa2, arg4=pa3, cpu) -> (ret0=stack_top_va, ret1=err)
    // Maps 16 KiB RW+NX stack inside 64 KiB VM_GUARD_BOTH slot (4 KiB low guard + 16 KiB stack + 44 KiB high guard).
    align 4
    contract vmm_map_kstack_slot
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    vmm_map_kstack_slot:
        do
            let in_slot @ abi.arg0, in_p0 @ abi.arg1, in_p1 @ abi.arg2, in_p2 @ abi.arg3, in_p3 @ abi.arg4
            let base_va @ abi.s0, p0 @ abi.s1, p1 @ abi.s2, p2 @ abi.s3, p3 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                p0 = in_p0
                p1 = in_p1
                p2 = in_p2
                p3 = in_p3

                // base_va = GROUDON_KSTACK_BASE + slot_idx * 64 KiB + 4 KiB (skipping bottom 4 KiB guard)
                movi @base_va, typ.GROUDON_KSTACK_BASE
                t0 = in_slot
                t0 <<= 16
                base_va += t0
                t0 = mm.KSTACK_GUARD_LOW_BYTES
                base_va += t0

                // Map 4 pages RW+NX
                a0 := base_va
                a1 := p0
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm_map_page
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                t0 = typ.PAGE_SIZE
                base_va += t0
                a0 := base_va
                a1 := p1
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm_map_page
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                t0 = typ.PAGE_SIZE
                base_va += t0
                a0 := base_va
                a1 := p2
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm_map_page
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                t0 = typ.PAGE_SIZE
                base_va += t0
                a0 := base_va
                a1 := p3
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm_map_page
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                t0 = typ.PAGE_SIZE
                base_va += t0                           // exact top = slot_base + 0x5000
                r0 := base_va
                r1 = err.OK
            .done:
            end
            ret
        end

    // vmm_check_ram_range(arg0=boot_va, arg1=pa, arg2=len) -> ret0=1 if ENTIRE [pa, pa+len) is covered by Direct-Mappable RAM else 0
    align 4
    contract vmm_check_ram_pa
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    vmm_check_ram_pa:
        do
            let boot @ abi.arg0, pa @ abi.arg1, end_pa @ abi.arg2, cur @ abi.arg3
            let cnt @ abi.arg4, ebase @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0

            end_pa += pa
            cur = mem64[boot + bi.GroudonBootInfo.mmap_phys]
            movi @t0, typ.GROUDON_HHDM_BASE
            cur += t0
            cnt:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]

            // Sorted mmap: advance pa across contiguous Direct-Mappable RAM entries until pa >= end_pa
            while cnt ~= 0 do
                t0:32 = mem32[cur + bi.GroudonMemRegion.kind]
                if t0:32 == bi.MEM_REGION_USABLE then
                    goto .chk_rng
                elseif t0:32 == bi.MEM_REGION_ACPI_RECLAIM then
                    goto .chk_rng
                elseif t0:32 == bi.MEM_REGION_BOOT_RECLAIM then
                    goto .chk_rng
                elseif t0:32 == bi.MEM_REGION_KERNEL_IMAGE then
                    goto .chk_rng
                end
                goto .next
            .chk_rng:
                ebase = mem64[cur + bi.GroudonMemRegion.base]
                t0 = mem64[cur + bi.GroudonMemRegion.len]
                t0 += ebase
                movi @r0, typ.PAGE_MASK
                ebase &= r0
                t0 += typ.PAGE_OFFSET_MASK
                t0 &= r0
                if pa >=u ebase then
                    if pa <u t0 then
                        pa = t0
                        if pa >=u end_pa then
                            r0 = 1
                            ret
                        end
                    end
                end
            .next:
                cur += bi.GroudonMemRegion.SIZE
                cnt -= 1
            end
            r0 = 0
            ret
        end

    // vmm_audit_wx_and_hhdm(arg0=boot_va) -> ret0=OK(0) or ERR_INVAL
    // Live G3 runtime PTE walker over active kernel root:
    //   1. Zero W&&X leaves anywhere in kernel/user tables
    //   2. Zero non-RAM PAs mapped inside HHDM [0xffff880000000000, 0xffffc80000000000)
    //   3. Kernel RX/RO HHDM aliases are strictly non-writable (RO+NX)
    //   4. Boot 1-page identity trampoline (PML4[0] on x86_64) is unmapped
    align 4
    contract vmm_audit_wx_and_hhdm
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    vmm_audit_wx_and_hhdm:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, hhdm @ abi.s1, l4_va @ abi.s2, i4 @ abi.s3, i3 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, ent @ abi.arg2, l3_va @ abi.arg3
            let l2_va @ abi.arg4, l1_va @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(i2: u64, i1: u64, l3_s: u64, l2_s: u64, l1_s: u64, k_rxro_lo: u64, k_rxro_hi: u64), align 16
                boot = in_boot
                movi @hhdm, typ.GROUDON_HHDM_BASE

                // Compute kernel RX+RO PA range [kphys, kphys + (rx_pages + ro_pages) * 4K)
                a0 = mem64[boot + bi.GroudonBootInfo.kernel_phys_base]
                mem64[stack + frame.k_rxro_lo] = a0
                addr @t0, vmm_rx_pages
                a1 = mem64[t0]
                addr @t0, vmm_ro_pages
                t1 = mem64[t0]
                a1 += t1
                a1 <<= typ.PAGE_SHIFT
                a0 += a1
                mem64[stack + frame.k_rxro_hi] = a0

                invoke tlb.tlb_read_kernel_root
                l4_va = r0
                l4_va += hhdm

                // Check x86_64 identity trampoline PML4[0] is unmapped
                if_arch x86
                    mov @ent, qword [@l4_va]
                    test @ent, 1
                    jnz .audit_fail_x64
                    jmp .l4_start
                .audit_fail_x64:
                    mov @r0, err.ERR_INVAL
                    jmp .done_raw
                .l4_start:
                elseif_arch aarch64
                end

                // Walk upper-half kernel L4 entries (256..511 on x86_64 PML4; 0..511 on aarch64 TTBR1_EL1)
                i4 = L4_KERN_START
                while i4 <u 512 do
                    ent = mem64[l4_va + i4 * 8]
                    t0 = ent
                    t0 &= 1
                    if t0 == 0 then
                        goto .next_i4
                    end
                    movi @t0, VMM_ADDR_MASK
                    l3_va = ent
                    l3_va &= t0
                    l3_va += hhdm
                    mem64[stack + frame.l3_s] = l3_va

                    i3 = 0
                    while i3 <u 512 do
                        l3_va = mem64[stack + frame.l3_s]
                        ent = mem64[l3_va + i3 * 8]
                        t0 = ent
                        t0 &= 1
                        if t0 == 0 then
                            goto .next_i3
                        end
                        movi @t0, VMM_ADDR_MASK
                        l2_va = ent
                        l2_va &= t0
                        l2_va += hhdm
                        mem64[stack + frame.l2_s] = l2_va

                        t0 = 0
                        mem64[stack + frame.i2] = t0
                        while t0 <u 512 do
                            l2_va = mem64[stack + frame.l2_s]
                            ent = mem64[l2_va + t0 * 8]
                            t1 = ent
                            t1 &= 1
                            if t1 == 0 then
                                goto .next_i2
                            end
                            // Check if L2 entry is a 2 MiB leaf
                            t1 = 0
                            if_arch x86
                                test @ent, 0x80
                                jz .not_leaf2m
                                mov @t1, 1
                            .not_leaf2m:
                            elseif_arch aarch64
                                tst @ent, 2
                                b.ne .not_leaf2m
                                mov @t1, 1
                            .not_leaf2m:
                            end
                            if t1 ~= 0 then
                                // Check W&&X on 2 MiB leaf
                                if_arch x86
                                    test @ent, 2
                                    jz .wx2m_ok
                                    bt @ent, 63
                                    jc .wx2m_ok
                                    mov @r0, err.ERR_INVAL
                                    jmp .done_raw
                                .wx2m_ok:
                                elseif_arch aarch64
                                    tst @ent, (2 << 6)  // AP[2]=1 -> RO
                                    b.ne .wx2m_ok
                                    tst @ent, (1 << 53) // PXN=1 -> NX
                                    b.ne .wx2m_ok
                                    mov @r0, err.ERR_INVAL
                                    b .done_raw
                                .wx2m_ok:
                                end
                                // If inside HHDM (L4_HHDM_START..L4_HHDM_END), verify ENTIRE 2 MiB leaf is Direct-Mappable RAM
                                if i4 >=u L4_HHDM_START then
                                    if i4 <u L4_HHDM_END then
                                        movi @t1, VMM_ADDR_MASK
                                        a1 = ent
                                        a1 &= t1
                                        movi @ent, 0x200000
                                        a0 := boot
                                        invoke vmm_check_ram_pa
                                        if r0 == 0 then
                                            r0 = err.ERR_INVAL
                                            goto .done
                                        end
                                    end
                                end
                                goto .next_i2
                            end

                            // L2 table -> walk L1[0..511]
                            movi @t1, VMM_ADDR_MASK
                            l1_va = ent
                            l1_va &= t1
                            l1_va += hhdm
                            mem64[stack + frame.l1_s] = l1_va
                            t1 = 0
                            mem64[stack + frame.i1] = t1
                            while t1 <u 512 do
                                l1_va = mem64[stack + frame.l1_s]
                                ent = mem64[l1_va + t1 * 8]
                                a0 = ent
                                a0 &= 1
                                if a0 == 0 then
                                    goto .next_i1
                                end
                                // Check W&&X on 4 KiB leaf
                                if_arch x86
                                    test @ent, 2
                                    jz .wx4k_ok
                                    bt @ent, 63
                                    jc .wx4k_ok
                                    mov @r0, err.ERR_INVAL
                                    jmp .done_raw
                                .wx4k_ok:
                                elseif_arch aarch64
                                    tst @ent, (2 << 6)
                                    b.ne .wx4k_ok
                                    tst @ent, (1 << 53)
                                    b.ne .wx4k_ok
                                    mov @r0, err.ERR_INVAL
                                    b .done_raw
                                .wx4k_ok:
                                end
                                // If inside HHDM (L4_HHDM_START..L4_HHDM_END), check RAM-only AND RO alias for kernel RX/RO
                                if i4 >=u L4_HHDM_START then
                                    if i4 <u L4_HHDM_END then
                                        movi @t0, VMM_ADDR_MASK
                                        a1 = ent
                                        a1 &= t0
                                        // Check kernel RX/RO alias is strictly RO!
                                        t0 = mem64[stack + frame.k_rxro_lo]
                                        if a1 >=u t0 then
                                            t0 = mem64[stack + frame.k_rxro_hi]
                                            if a1 <u t0 then
                                                if_arch x86
                                                    test @ent, 2
                                                    jz .alias_ok
                                                    mov @r0, err.ERR_INVAL
                                                    jmp .done_raw
                                                .alias_ok:
                                                elseif_arch aarch64
                                                    tst @ent, (2 << 6)
                                                    b.ne .alias_ok
                                                    mov @r0, err.ERR_INVAL
                                                    b .done_raw
                                                .alias_ok:
                                                end
                                            end
                                        end
                                        ent = typ.PAGE_SIZE
                                        a0 := boot
                                        invoke vmm_check_ram_pa
                                        if r0 == 0 then
                                            r0 = err.ERR_INVAL
                                            goto .done
                                        end
                                    end
                                end
                            .next_i1:
                                t1 = mem64[stack + frame.i1]
                                t1 += 1
                                mem64[stack + frame.i1] = t1
                            end
                        .next_i2:
                            t0 = mem64[stack + frame.i2]
                            t0 += 1
                            mem64[stack + frame.i2] = t0
                        end
                    .next_i3:
                        i3 += 1
                    end
                .next_i4:
                    i4 += 1
                end
                r0 = err.OK
            .done:
            .done_raw:
            end
            ret
        end

    // vmm_pt_cache_count() -> ret0=cached PT page count
    align 4
    contract vmm_pt_cache_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    vmm_pt_cache_count:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, vmm_pt_cache_len
            r0 = mem64[p]
            ret
        end

    // vmm_create_user_root(arg0=root_pa, cpu) -> ret0=OK(0)
    // Zeroes 4 KiB user root and on x86_64 clones canonical upper-half PML4[256..511].
    align 4
    contract vmm_create_user_root
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    vmm_create_user_root:
        do
            let dst @ abi.arg0, src @ abi.arg1, i @ abi.arg2, z @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            movi @t0, typ.GROUDON_HHDM_BASE
            dst += t0
            i = 0
            z = 0
            while i <u 512 do
                mem64[dst + i * 8] = z
                i += 1
            end

            z = VMM_HAS_PML4_0
            if z ~= 0 then
                addr @t1, vmm_kern_root_pa
                src = mem64[t1]
                src += t0
                i = 256
                while i <u 512 do
                    t1 = mem64[src + i * 8]
                    mem64[dst + i * 8] = t1
                    i += 1
                end
            end
            r0 = err.OK
            ret
        end

    // vmm_ensure_user_table(arg0=tbl_pa, arg1=idx) -> ret0=child_pa (or 0 on OOM)
    align 4
    contract vmm_ensure_user_table
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    vmm_ensure_user_table:
        do
            let tbl_pa @ abi.arg0, idx @ abi.arg1
            let s_tbl @ abi.s0, s_idx @ abi.s1, va @ abi.arg2, ent @ abi.ret0, m @ abi.t0, raw @ abi.arg3

            movi @va, typ.GROUDON_HHDM_BASE
            va += tbl_pa
            raw = mem64[va + idx * 8]
            m = raw
            m &= 1
            if m ~= 0 then
                movi @m, VMM_ADDR_MASK
                ent = raw
                ent &= m
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                s_tbl = tbl_pa
                s_idx = idx
                invoke vmm_alloc_pt_page
                if ent ~= 0 then
                    movi @va, typ.GROUDON_HHDM_BASE
                    va += s_tbl
                    m = ent
                    m |= VMM_USER_TABLE
                    mem64[va + s_idx * 8] = m
                end
            end
            ret
        end

    // vmm_map_user_page(arg0=root_pa, arg1=va, arg2=pa, arg3=prot, cpu) -> ret0=OK or ERR_INVAL/ERR_OOM
    // Strict W^X + user-canonical enforcement + nG=1 + PXN=1 + U/S on every level.
    align 4
    contract vmm_map_user_page
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_user_page:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1, in_pa @ abi.arg2, in_prot @ abi.arg3
            let root @ abi.s0, va @ abi.s1, pa @ abi.s2, flg @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_va
            t0 |= in_pa
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            // Strict W^X check
            t0 = in_prot
            t0 &= mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
            if t0 == mm.VM_PROT_WRITE | mm.VM_PROT_EXEC then
                r0 = err.ERR_INVAL
                ret
            end
            if in_prot == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            // Bounds: [USER_NULL_GUARD_END, USER_SPACE_END) or SYSPAGE_VA (RO only)
            movi @t0, typ.USER_NULL_GUARD_END
            if in_va <u t0 then
                r0 = err.ERR_INVAL
                ret
            end
            movi @t0, typ.SYSPAGE_VA
            if in_va == t0 then
                if in_prot ~= mm.VM_PROT_READ then
                    r0 = err.ERR_INVAL
                    ret
                end
            else
                movi @t0, typ.USER_SPACE_END
                if in_va >=u t0 then
                    r0 = err.ERR_INVAL
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                root = in_root
                va = in_va
                pa = in_pa
                if in_prot == mm.VM_PROT_READ | mm.VM_PROT_EXEC then
                    movi @flg, VMM_USER_RX
                elseif in_prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                    movi @flg, VMM_USER_RW
                else
                    movi @flg, VMM_USER_RO
                end

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                a0 := root
                a1 = va
                a1 >>= 39
                a1 &= 0x1ff
                invoke vmm_ensure_user_table
                if r0 == 0 then
                    r0 = err.ERR_OOM
                    goto .u_rel
                end
                a0 := r0
                a1 = va
                a1 >>= 30
                a1 &= 0x1ff
                invoke vmm_ensure_user_table
                if r0 == 0 then
                    r0 = err.ERR_OOM
                    goto .u_rel
                end
                a0 := r0
                a1 = va
                a1 >>= 21
                a1 &= 0x1ff
                invoke vmm_ensure_user_table
                if r0 == 0 then
                    r0 = err.ERR_OOM
                    goto .u_rel
                end
                movi @t0, typ.GROUDON_HHDM_BASE
                t0 += r0
                t1 = va
                t1 >>= 12
                t1 &= 0x1ff
                a2 = pa
                a2 |= flg
                mem64[t0 + t1 * 8] = a2
                r0 = err.OK
            .u_rel:
                pa := r0
                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := pa
            end
            ret
        end

    // vmm_unmap_user_page(arg0=root_pa, arg1=va, cpu) -> ret0=old_pa (0 if not mapped)
    align 4
    contract vmm_unmap_user_page
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    vmm_unmap_user_page:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1
            let root @ abi.s0, va @ abi.s1, saved @ abi.s2, old_pa @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                root = in_root
                va = in_va
                old_pa = 0

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                movi @t0, typ.GROUDON_HHDM_BASE
                t1 = root
                t1 += t0
                a0 = va
                a0 >>= 39
                a0 &= 0x1ff
                a1 = mem64[t1 + a0 * 8]
                a2 = a1
                a2 &= 1
                if a2 == 0 then
                    goto .un_rel
                end
                movi @a2, VMM_ADDR_MASK
                a1 &= a2
                t1 = a1
                t1 += t0
                a0 = va
                a0 >>= 30
                a0 &= 0x1ff
                a1 = mem64[t1 + a0 * 8]
                a2 = a1
                a2 &= 1
                if a2 == 0 then
                    goto .un_rel
                end
                movi @a2, VMM_ADDR_MASK
                a1 &= a2
                t1 = a1
                t1 += t0
                a0 = va
                a0 >>= 21
                a0 &= 0x1ff
                a1 = mem64[t1 + a0 * 8]
                a2 = a1
                a2 &= 1
                if a2 == 0 then
                    goto .un_rel
                end
                movi @a2, VMM_ADDR_MASK
                a1 &= a2
                t1 = a1
                t1 += t0
                a0 = va
                a0 >>= 12
                a0 &= 0x1ff
                a1 = mem64[t1 + a0 * 8]
                a2 = a1
                a2 &= 1
                if a2 ~= 0 then
                    movi @a2, VMM_ADDR_MASK
                    old_pa = a1
                    old_pa &= a2
                    a2 = 0
                    mem64[t1 + a0 * 8] = a2
                    a0 := va
                    invoke tlb.tlb_flush_page
                end
            .un_rel:
                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := old_pa
            end
            ret
        end

    // vmm_hhdm_set_ro(arg0=pa, arg1=make_ro, cpu) -> ret0=OK(0)
    // Downgrades HHDM alias of `pa` to RO+NX when sealing a VmObj for exec (make_ro=1),
    // or restores RW+NX on teardown (make_ro=0). Caller triggers global TLB shootdown.
    align 4
    contract vmm_hhdm_set_ro
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_hhdm_set_ro:
        do
            let in_pa @ abi.arg0, in_ro @ abi.arg1
            let pa @ abi.s0, flg @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pa = in_pa
                if in_ro ~= 0 then
                    movi @flg, VMM_RO_NX_LEAF
                else
                    movi @flg, VMM_RW_NX_LEAF
                end

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                movi @a1, typ.GROUDON_HHDM_BASE
                a1 += pa
                a2 := pa
                a3 = typ.PAGE_SIZE
                a4 := flg
                invoke vmm_map_raw
                res := r0
                if res == err.OK then
                    movi @a0, typ.GROUDON_HHDM_BASE
                    a0 += pa
                    invoke tlb.tlb_flush_page
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end
end
