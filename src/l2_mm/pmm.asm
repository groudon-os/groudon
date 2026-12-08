// src/l2_mm/pmm.asm — L2 MM: Order 0..10 binary buddy PMM over sparse PageFrame[]
// Spec: docs/spec/03-memory-and-vmm.md §2, §4

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l1/lock.asm" as lck

if_arch x86
    bits 64
    PMM_SKIP_TRAMP_PFN = 8                  // Reserve PA 0x8000 for x86_64 real-mode AP SIPI trampoline
elseif_arch aarch64
    PMM_SKIP_TRAMP_PFN = 0
end

PMM_MAG_CAP   = 64                          // Per-CPU order-0 magazine cap
PMM_MAG_BATCH = 32                          // Refill / drain batch size

region bss, nobits, align=64
    pmm_lock:           reserve u8[lt.SpinLock.SIZE]
    pmm_cpu_table:      reserve u64
    pmm_free_heads:     reserve u64[mm.PMM_NUM_ORDERS]
    pmm_total_pages:    reserve u64
    pmm_free_pages:     reserve u64
    pmm_reserve_pages:  reserve u64
    pmm_admissible:     reserve u64
    pmm_max_pfn:        reserve u64
    pmm_bump_base:      reserve u64
    pmm_bump_end:       reserve u64
    pmm_bump_used_end:  reserve u64
    pmm_quarantined_pages: reserve u64
end

region text
    // pmm_find_bump_window(arg0=boot_va) -> (ret0=base_pa, ret1=end_pa)
    // Picks the largest USABLE span (< 64 TiB) for pre-buddy canonical PT & PageFrame[] bump allocation.
    align 4
    contract pmm_find_bump_window
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    pmm_find_bump_window:
        do
            let boot @ abi.arg0, cur @ abi.arg1, cnt @ abi.arg2
            let best_base @ abi.arg3, best_len @ abi.arg4, kind @ abi.arg5
            let base_v @ abi.t0, len_v @ abi.t1, r0 @ abi.ret0, r1 @ abi.ret1

            cur = mem64[boot + bi.GroudonBootInfo.mmap_phys]
            movi @base_v, typ.GROUDON_HHDM_BASE
            cur += base_v
            cnt:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]
            best_base = 0
            best_len = 0

            while cnt ~= 0 do
                kind:32 = mem32[cur + bi.GroudonMemRegion.kind]
                if kind:32 == bi.MEM_REGION_USABLE then
                    base_v = mem64[cur + bi.GroudonMemRegion.base]
                    len_v = mem64[cur + bi.GroudonMemRegion.len]
                    if len_v >u best_len then
                        best_base = base_v
                        best_len = len_v
                    end
                end
                cur += bi.GroudonMemRegion.SIZE
                cnt -= 1
            end

            addr @cur, pmm_bump_base
            mem64[cur] = best_base
            base_v = best_base
            base_v += best_len
            addr @cur, pmm_bump_end
            mem64[cur] = base_v
            r0 := best_base
            r1 := base_v
            ret
        end

    // pmm_list_push(arg0=pfn, arg1=order) — internal helper: push free block onto pmm_free_heads[order]
    align 4
    contract pmm_list_push
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    pmm_list_push:
        do
            let pfn @ abi.arg0, ord @ abi.arg1
            let pf @ abi.arg2, heads @ abi.arg3, old_head @ abi.arg4, z @ abi.t0

            // pf = GROUDON_PAGEFRAME_BASE + pfn * 32
            movi @pf, typ.GROUDON_PAGEFRAME_BASE
            z = pfn
            z <<= 5
            pf += z

            addr @heads, pmm_free_heads
            old_head = mem64[heads + ord * 8]
            mem64[pf + mm.PageFrame.link_next_or_owner] = old_head
            z = 0
            mem64[pf + mm.PageFrame.link_prev_or_meta] = z
            mem8[pf + mm.PageFrame.state] = z
            mem8[pf + mm.PageFrame.order] = ord
            mem32[pf + mm.PageFrame.ref_count] = z:32
            mem32[pf + mm.PageFrame.pin_count] = z:32
            if old_head ~= 0 then
                mem64[old_head + mm.PageFrame.link_prev_or_meta] = pf
            end
            mem64[heads + ord * 8] = pf
            ret
        end

    // pmm_list_remove(arg0=pf_va, arg1=order) — internal helper: unlink PageFrame* from pmm_free_heads[order]
    align 4
    contract pmm_list_remove
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    pmm_list_remove:
        do
            let pf @ abi.arg0, ord @ abi.arg1
            let prev @ abi.arg2, nxt @ abi.arg3, heads @ abi.arg4, z @ abi.t0

            prev = mem64[pf + mm.PageFrame.link_prev_or_meta]
            nxt = mem64[pf + mm.PageFrame.link_next_or_owner]
            if prev ~= 0 then
                mem64[prev + mm.PageFrame.link_next_or_owner] = nxt
            else
                addr @heads, pmm_free_heads
                mem64[heads + ord * 8] = nxt
            end
            if nxt ~= 0 then
                mem64[nxt + mm.PageFrame.link_prev_or_meta] = prev
            end
            z = 0
            mem64[pf + mm.PageFrame.link_next_or_owner] = z
            mem64[pf + mm.PageFrame.link_prev_or_meta] = z
            ret
        end

    // pmm_seed_span(arg0=start_pa, arg1=end_pa) — seed maximal aligned order 0..10 blocks into buddy lists
    align 4
    contract pmm_seed_span
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    pmm_seed_span:
        do
            let in_s @ abi.arg0, in_e @ abi.arg1
            let pfn @ abi.s0, end_pfn @ abi.s1, ord @ abi.s2, blk @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pfn = in_s
                pfn >>= typ.PAGE_SHIFT
                end_pfn = in_e
                end_pfn >>= typ.PAGE_SHIFT

                while pfn <u end_pfn do
                    // Reserve PA 0x8000 (PFN 8) on x86_64 for AP SIPI trampoline
                    t0 = PMM_SKIP_TRAMP_PFN
                    if t0 ~= 0 then
                        if pfn == t0 then
                            pfn += 1
                            continue
                        end
                    end

                    // Find largest order 0..10 aligned to pfn and fitting within end_pfn - pfn (never crossing PFN 8)
                    ord = mm.PMM_MAX_ORDER
                    while ord ~= 0 do
                        blk = 1
                        if_arch x86
                            mov ecx, @ord:32
                            shl @blk, cl
                        elseif_arch aarch64
                            lsl @blk, @blk, @ord
                        end
                        t0 = blk
                        t0 -= 1
                        t0 &= pfn
                        if t0 == 0 then
                            t1 = end_pfn
                            t1 -= pfn
                            if t1 >=u blk then
                                t0 = PMM_SKIP_TRAMP_PFN
                                if t0 == 0 then
                                    break
                                end
                                if pfn >u t0 then
                                    break
                                end
                                t1 = pfn
                                t1 += blk
                                if t1 <=u t0 then
                                    break
                                end
                            end
                        end
                        ord -= 1
                    end
                    blk = 1
                    if_arch x86
                        mov ecx, @ord:32
                        shl @blk, cl
                    elseif_arch aarch64
                        lsl @blk, @blk, @ord
                    end

                    a0 := pfn
                    a1 := ord
                    invoke pmm_list_push

                    // Track total_pages & free_pages
                    addr @t0, pmm_total_pages
                    t1 = mem64[t0]
                    t1 += blk
                    mem64[t0] = t1
                    addr @t0, pmm_free_pages
                    t1 = mem64[t0]
                    t1 += blk
                    mem64[t0] = t1

                    pfn += blk
                end
            end
            ret
        end

    // pmm_init(arg0=boot_va, arg1=bump_base, arg2=bump_used_end) -> ret0=OK(0) or ERR_OOM
    // Must be called AFTER canonical PageFrame[] is mapped & active at 0xffffd00000000000.
    align 4
    contract pmm_init
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    pmm_init:
        do
            let in_boot @ abi.arg0, in_bb @ abi.arg1, in_bu @ abi.arg2
            let cur @ abi.s0, cnt @ abi.s1, bbase @ abi.s2, bused @ abi.s3, boot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, base_v @ abi.arg2, end_v @ abi.arg3
            let kind @ abi.arg4, pf @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(end_s: u64), align 16
                boot = in_boot
                bbase = in_bb
                bused = in_bu

                addr @t0, pmm_bump_used_end
                mem64[t0] = bused

                // Initialize global PhysAlloc ticket lock
                addr @a0, pmm_lock
                invoke lck.lock_init

                // Zero buddy free lists & counters
                addr @t0, pmm_free_heads
                a0 = 0
                t1 = 0
                while a0 <u mm.PMM_NUM_ORDERS do
                    mem64[t0 + a0 * 8] = t1
                    a0 += 1
                end
                addr @t0, pmm_total_pages
                mem64[t0] = t1
                addr @t0, pmm_free_pages
                mem64[t0] = t1
                addr @t0, pmm_max_pfn
                mem64[t0] = t1

                // Pass 1: mark every PageFrame in every Direct-Mappable RAM span as PF_STATE_RESERVED first
                // (prevents zeroed PageFrame pages from ever looking PF_STATE_FREE!)
                cur = mem64[boot + bi.GroudonBootInfo.mmap_phys]
                movi @t0, typ.GROUDON_HHDM_BASE
                cur += t0
                cnt:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]

                while cnt ~= 0 do
                    kind:32 = mem32[cur + bi.GroudonMemRegion.kind]
                    if kind:32 == bi.MEM_REGION_USABLE then
                        goto .mark_span
                    elseif kind:32 == bi.MEM_REGION_ACPI_RECLAIM then
                        goto .mark_span
                    elseif kind:32 == bi.MEM_REGION_BOOT_RECLAIM then
                        goto .mark_span
                    elseif kind:32 == bi.MEM_REGION_KERNEL_IMAGE then
                        goto .mark_span
                    end
                    goto .next_p1
                .mark_span:
                    base_v = mem64[cur + bi.GroudonMemRegion.base]
                    end_v = mem64[cur + bi.GroudonMemRegion.len]
                    end_v += base_v
                    // Align outward to 4 KiB PFNs
                    base_v >>= typ.PAGE_SHIFT
                    end_v += typ.PAGE_OFFSET_MASK
                    end_v >>= typ.PAGE_SHIFT
                    addr @t0, pmm_max_pfn
                    t1 = mem64[t0]
                    if end_v >u t1 then
                        mem64[t0] = end_v
                    end
                    movi @pf, typ.GROUDON_PAGEFRAME_BASE
                    t0 = base_v
                    t0 <<= 5
                    pf += t0
                    t1 = mm.PF_STATE_RESERVED
                    while base_v <u end_v do
                        mem8[pf + mm.PageFrame.state] = t1
                        pf += mm.PageFrame.SIZE
                        base_v += 1
                    end
                .next_p1:
                    cur += bi.GroudonMemRegion.SIZE
                    cnt -= 1
                end

                // Pass 2: seed ONLY remaining USABLE spans (strictly excluding [bbase, bused))
                cur = mem64[boot + bi.GroudonBootInfo.mmap_phys]
                movi @t0, typ.GROUDON_HHDM_BASE
                cur += t0
                cnt:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]

                while cnt ~= 0 do
                    kind:32 = mem32[cur + bi.GroudonMemRegion.kind]
                    if kind:32 == bi.MEM_REGION_USABLE then
                        base_v = mem64[cur + bi.GroudonMemRegion.base]
                        end_v = mem64[cur + bi.GroudonMemRegion.len]
                        end_v += base_v
                        // Check overlap with boot-bumped [bbase, bused)
                        if bused <=u base_v then
                            a0 := base_v
                            a1 := end_v
                            invoke pmm_seed_span
                        elseif bbase >=u end_v then
                            a0 := base_v
                            a1 := end_v
                            invoke pmm_seed_span
                        else
                            // Seed left [base_v, bbase) and right [bused, end_v)
                            mem64[stack + frame.end_s] = end_v
                            if base_v <u bbase then
                                a0 := base_v
                                a1 := bbase
                                invoke pmm_seed_span
                            end
                            end_v = mem64[stack + frame.end_s]
                            if bused <u end_v then
                                a0 := bused
                                a1 := end_v
                                invoke pmm_seed_span
                            end
                        end
                    end
                    cur += bi.GroudonMemRegion.SIZE
                    cnt -= 1
                end

                // Compute PMM_KERNEL_RESERVE = clamp(1% RAM, 16 MiB, 128 MiB), bounded by free/4 on small VMs
                addr @t0, pmm_free_pages
                a0 = mem64[t0]
                if a0 == 0 then
                    r0 = err.ERR_OOM
                    goto .done
                end
                // 1% of free_pages ~ free_pages >> 7 (approx 0.78%) or floor 4096 pages (16 MiB)
                a1 = a0
                a1 >>= 7
                movi @t0, 4096                          // 16 MiB in 4 KiB pages
                if a1 <u t0 then
                    a1 = t0
                end
                movi @t0, 131072                        // 512 MiB upper cap in 4 KiB pages
                if a1 >u t0 then
                    a1 = t0
                end
                // Never let reserve exceed 25% of total free pages on small 128 MiB CI guests
                t0 = a0
                t0 >>= 2
                if a1 >u t0 then
                    a1 = t0
                end
                addr @t0, pmm_reserve_pages
                mem64[t0] = a1
                a0 -= a1
                addr @t0, pmm_admissible
                mem64[t0] = a0
                r0 = err.OK
            .done:
            end
            ret
        end

    // pmm_set_cpu_table(arg0=cpu_locals_va) — register CpuLocal[] base so pmm_stats sums cached magazines
    align 4
    contract pmm_set_cpu_table
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    pmm_set_cpu_table:
        do
            let tbl @ abi.arg0, p @ abi.t0
            addr @p, pmm_cpu_table
            mem64[p] = tbl
            ret
        end

    // pmm_alloc_order_locked(arg0=order, arg1=from_reserve) -> (ret0=pa, ret1=err)
    // Caller MUST hold pmm_lock (LOCK_RANK_PHYS_ALLOC).
    align 4
    contract pmm_alloc_order_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    pmm_alloc_order_locked:
        do
            let in_ord @ abi.arg0, in_resv @ abi.arg1
            let ord @ abi.s0, cur_ord @ abi.s1, pfn @ abi.s2, pages @ abi.s3, resv @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, heads @ abi.arg2, pf @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ord = in_ord
                resv = in_resv
                if ord >u mm.PMM_MAX_ORDER then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                pages = 1
                if_arch x86
                    mov ecx, @ord:32
                    shl @pages, cl
                elseif_arch aarch64
                    lsl @pages, @pages, @ord
                end

                // Gate against admissible_free (user/normal) or free_pages (kernel recovery reserve)
                if resv == 0 then
                    addr @t0, pmm_admissible
                    t1 = mem64[t0]
                    if t1 <u pages then
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                else
                    addr @t0, pmm_free_pages
                    t1 = mem64[t0]
                    if t1 <u pages then
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                end

                // Find smallest non-empty buddy list cur_ord >= ord
                addr @heads, pmm_free_heads
                cur_ord = ord
                while cur_ord <=u mm.PMM_MAX_ORDER do
                    pf = mem64[heads + cur_ord * 8]
                    if pf ~= 0 then
                        break
                    end
                    cur_ord += 1
                end
                if cur_ord >u mm.PMM_MAX_ORDER then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end

                // Compute pfn BEFORE pmm_list_remove clobbers volatile pf!
                movi @t0, typ.GROUDON_PAGEFRAME_BASE
                pfn = pf
                pfn -= t0
                pfn >>= 5

                // Pop head block
                a0 := pf
                a1 := cur_ord
                invoke pmm_list_remove

                // Split upper halves top-down until cur_ord == ord
                while cur_ord >u ord do
                    cur_ord -= 1
                    t0 = 1
                    if_arch x86
                        mov ecx, @cur_ord:32
                        shl @t0, cl
                    elseif_arch aarch64
                        lsl @t0, @t0, @cur_ord
                    end
                    a0 = pfn
                    a0 += t0
                    a1 := cur_ord
                    invoke pmm_list_push
                end

                // Mark allocated head PageFrame
                movi @pf, typ.GROUDON_PAGEFRAME_BASE
                t0 = pfn
                t0 <<= 5
                pf += t0
                t0 = mm.PF_STATE_ALLOC_KERN
                mem8[pf + mm.PageFrame.state] = t0
                mem8[pf + mm.PageFrame.order] = ord
                t0 = 1
                mem32[pf + mm.PageFrame.ref_count] = t0:32
                t0 = 0
                mem32[pf + mm.PageFrame.pin_count] = t0:32
                if resv ~= 0 then
                    t0 = mm.PF_F_KERN_RESERVE
                end
                mem32[pf + mm.PageFrame.flags] = t0:32

                // Update free_pages & admissible_free
                addr @t0, pmm_free_pages
                t1 = mem64[t0]
                t1 -= pages
                mem64[t0] = t1
                addr @t0, pmm_admissible
                t1 = mem64[t0]
                if t1 >=u pages then
                    t1 -= pages
                else
                    t1 = 0
                end
                mem64[t0] = t1

                r0 = pfn
                r0 <<= typ.PAGE_SHIFT
                r1 = err.OK
            .done:
            end
            ret
        end

    // pmm_free_order_locked(arg0=pa, arg1=order) -> ret0=OK(0) or ERR_INVAL/ERR_RANGE
    // Caller MUST hold pmm_lock (LOCK_RANK_PHYS_ALLOC).
    align 4
    contract pmm_free_order_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    pmm_free_order_locked:
        do
            let in_pa @ abi.arg0, in_ord @ abi.arg1
            let pfn @ abi.s0, ord @ abi.s1, pages @ abi.s2, max_pfn @ abi.s3, pf_base @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, buddy_pfn @ abi.arg2, pf @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                if in_ord >u mm.PMM_MAX_ORDER then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = in_pa
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                pfn = in_pa
                pfn >>= typ.PAGE_SHIFT
                ord = in_ord

                // Check alignment to 2^order pages and bounds < pmm_max_pfn
                pages = 1
                if_arch x86
                    mov ecx, @ord:32
                    shl @pages, cl
                elseif_arch aarch64
                    lsl @pages, @pages, @ord
                end
                t0 = pages
                t0 -= 1
                t0 &= pfn
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                addr @t0, pmm_max_pfn
                max_pfn = mem64[t0]
                t0 = pfn
                t0 += pages
                if t0 >u max_pfn then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                movi @pf_base, typ.GROUDON_PAGEFRAME_BASE
                pf = pfn
                pf <<= 5
                pf += pf_base

                // Reject double-free, quarantined/reserved frames, wrong order, or pinned DMA frames
                t0 = mem8[pf + mm.PageFrame.state]
                if t0 ~= mm.PF_STATE_ALLOC_KERN then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = mem8[pf + mm.PageFrame.order]
                if t0 ~= ord then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0:32 = mem32[pf + mm.PageFrame.pin_count]
                if t0:32 ~= 0 then
                    r0 = err.ERR_BUSY
                    goto .done
                end
                t0:32 = mem32[pf + mm.PageFrame.flags]
                t0:32 &= mm.PF_F_IN_MAG
                if t0:32 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Iteratively coalesce with XOR buddy while free & matching order
                while ord <u mm.PMM_MAX_ORDER do
                    t0 = 1
                    if_arch x86
                        mov ecx, @ord:32
                        shl @t0, cl
                    elseif_arch aarch64
                        lsl @t0, @t0, @ord
                    end
                    buddy_pfn = pfn
                    buddy_pfn ~= t0
                    t1 = buddy_pfn
                    t1 += t0
                    if t1 >u max_pfn then
                        break
                    end
                    pf = buddy_pfn
                    pf <<= 5
                    pf += pf_base
                    t1 = mem8[pf + mm.PageFrame.state]
                    if t1 ~= mm.PF_STATE_FREE then
                        break
                    end
                    t1 = mem8[pf + mm.PageFrame.order]
                    if t1 ~= ord then
                        break
                    end
                    // Update merged pfn BEFORE pmm_list_remove clobbers volatile buddy_pfn!
                    if buddy_pfn <u pfn then
                        pfn = buddy_pfn
                    end
                    a0 := pf
                    a1 := ord
                    invoke pmm_list_remove
                    ord += 1
                end

                a0 := pfn
                a1 := ord
                invoke pmm_list_push

                // Restore free_pages & recalculate admissible_free = max(0, free_pages - reserve_pages)
                addr @t0, pmm_free_pages
                t1 = mem64[t0]
                t1 += pages
                mem64[t0] = t1
                addr @a0, pmm_reserve_pages
                a1 = mem64[a0]
                if t1 >=u a1 then
                    t1 -= a1
                else
                    t1 = 0
                end
                addr @t0, pmm_admissible
                mem64[t0] = t1

                r0 = err.OK
            .done:
            end
            ret
        end

    // pmm_alloc_order(arg0=order, arg1=from_reserve, cpu) -> (ret0=pa, ret1=err)
    // Fast path: order-0 normal alloc pops directly from CpuLocal.page_mag_head (lock-free, local IRQ mask).
    align 4
    contract pmm_alloc_order
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    pmm_alloc_order:
        do
            let in_ord @ abi.arg0, in_resv @ abi.arg1
            let ord @ abi.s0, resv @ abi.s1, saved @ abi.s2, pf @ abi.s3, batch @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ord = in_ord
                resv = in_resv

                if ord == 0 then
                    if resv == 0 then
                        // Fast path: try local per-CPU magazine under local IRQ mask
                        if_arch x86
                            pushfq
                            pop @saved
                            cli
                        elseif_arch aarch64
                            mrs @saved, daif
                            msr daifset, 0xf
                        end
                        t0:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                        if t0:32 ~= 0 then
                            pf = mem64[cpu + tt.CpuLocal.page_mag_head]
                            t1 = mem64[pf + mm.PageFrame.link_next_or_owner]
                            mem64[cpu + tt.CpuLocal.page_mag_head] = t1
                            t0:32 -= 1
                            mem32[cpu + tt.CpuLocal.page_mag_count] = t0:32
                            t1 = 0
                            mem64[pf + mm.PageFrame.link_next_or_owner] = t1
                            mem32[pf + mm.PageFrame.flags] = t1:32
                            if_arch x86
                                test @saved, (1 << 9)
                                jz .fast_a_done
                                sti
                            .fast_a_done:
                            elseif_arch aarch64
                                msr daif, @saved
                            end
                            movi @t0, typ.GROUDON_PAGEFRAME_BASE
                            r0 = pf
                            r0 -= t0
                            r0 >>= 5
                            r0 <<= typ.PAGE_SHIFT
                            r1 = err.OK
                            goto .done
                        end
                        // Restore IRQs before taking ranked pmm_lock for batch refill
                        if_arch x86
                            test @saved, (1 << 9)
                            jz .refill_start
                            sti
                        .refill_start:
                        elseif_arch aarch64
                            msr daif, @saved
                        end

                        addr @a0, pmm_lock
                        a1 = lt.LOCK_RANK_PHYS_ALLOC
                        invoke lck.lock_take
                        saved := r0

                        // Allocate 1 page directly + refill up to PMM_MAG_BATCH - 1 into local magazine
                        a0 = 0
                        a1 = 0
                        invoke pmm_alloc_order_locked
                        if r1 ~= err.OK then
                            ord := r1
                            addr @a0, pmm_lock
                            a1 := saved
                            a2 = lt.LOCK_RANK_PHYS_ALLOC
                            invoke lck.lock_release
                            r0 = 0
                            r1 := ord
                            goto .done
                        end
                        pf := r0                                // return PA saved in pf
                        batch = PMM_MAG_BATCH - 1
                        while batch ~= 0 do
                            t0:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                            if t0:32 >=u PMM_MAG_CAP then
                                break
                            end
                            a0 = 0
                            a1 = 0
                            invoke pmm_alloc_order_locked
                            if r1 ~= err.OK then
                                break
                            end
                            // Push r0 (PA) onto cpu.page_mag_head with PF_F_IN_MAG
                            t0 = r0
                            t0 >>= typ.PAGE_SHIFT
                            t0 <<= 5
                            movi @t1, typ.GROUDON_PAGEFRAME_BASE
                            t0 += t1
                            t1 = mem64[cpu + tt.CpuLocal.page_mag_head]
                            mem64[t0 + mm.PageFrame.link_next_or_owner] = t1
                            mem64[cpu + tt.CpuLocal.page_mag_head] = t0
                            t1 = mm.PF_F_IN_MAG
                            mem32[t0 + mm.PageFrame.flags] = t1:32
                            t1:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                            mem8[t0 + mm.PageFrame.cpu_mag] = t1
                            t1:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                            t1:32 += 1
                            mem32[cpu + tt.CpuLocal.page_mag_count] = t1:32
                            batch -= 1
                        end

                        addr @a0, pmm_lock
                        a1 := saved
                        a2 = lt.LOCK_RANK_PHYS_ALLOC
                        invoke lck.lock_release
                        r0 := pf
                        r1 = err.OK
                        goto .done
                    end
                end

                // Slow / higher-order / reserve path under pmm_lock
                addr @a0, pmm_lock
                a1 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_take
                saved := r0

                a0 := ord
                a1 := resv
                invoke pmm_alloc_order_locked
                pf := r0
                batch := r1

                addr @a0, pmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_release

                r0 := pf
                r1 := batch
            .done:
            end
            ret
        end

    // pmm_free_order(arg0=pa, arg1=order, cpu) -> ret0=OK(0) or ERR_INVAL/ERR_RANGE/ERR_BUSY
    // Fast path: valid order-0 non-reserve page pushes onto CpuLocal.page_mag_head (drains batch on full).
    align 4
    contract pmm_free_order
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    pmm_free_order:
        do
            let in_pa @ abi.arg0, in_ord @ abi.arg1
            let pa @ abi.s0, ord @ abi.s1, saved @ abi.s2, pf @ abi.s3, batch @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pa = in_pa
                ord = in_ord

                if ord == 0 then
                    t0 = pa
                    t0 &= typ.PAGE_OFFSET_MASK
                    if t0 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t0 = pa
                    t0 >>= typ.PAGE_SHIFT
                    addr @t1, pmm_max_pfn
                    t1 = mem64[t1]
                    if t0 >=u t1 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end
                    pf = t0
                    pf <<= 5
                    movi @t1, typ.GROUDON_PAGEFRAME_BASE
                    pf += t1

                    t0 = mem8[pf + mm.PageFrame.state]
                    if t0 ~= mm.PF_STATE_ALLOC_KERN then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t0 = mem8[pf + mm.PageFrame.order]
                    if t0 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t0:32 = mem32[pf + mm.PageFrame.pin_count]
                    if t0:32 ~= 0 then
                        r0 = err.ERR_BUSY
                        goto .done
                    end
                    t0:32 = mem32[pf + mm.PageFrame.flags]
                    t1 = t0
                    t1 &= mm.PF_F_IN_MAG
                    if t1 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t1 = t0
                    t1 &= mm.PF_F_KERN_RESERVE
                    if t1 == 0 then
                        // Fast path: push to local magazine under local IRQ mask
                        if_arch x86
                            pushfq
                            pop @saved
                            cli
                        elseif_arch aarch64
                            mrs @saved, daif
                            msr daifset, 0xf
                        end
                        t0:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                        if t0:32 <u PMM_MAG_CAP then
                            t1 = mem64[cpu + tt.CpuLocal.page_mag_head]
                            mem64[pf + mm.PageFrame.link_next_or_owner] = t1
                            mem64[cpu + tt.CpuLocal.page_mag_head] = pf
                            t1 = mm.PF_F_IN_MAG
                            mem32[pf + mm.PageFrame.flags] = t1:32
                            t1:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                            mem8[pf + mm.PageFrame.cpu_mag] = t1
                            t0:32 += 1
                            mem32[cpu + tt.CpuLocal.page_mag_count] = t0:32
                            if_arch x86
                                test @saved, (1 << 9)
                                jz .fast_f_done
                                sti
                            .fast_f_done:
                            elseif_arch aarch64
                                msr daif, @saved
                            end
                            r0 = err.OK
                            goto .done
                        end
                        // Restore IRQs then drain PMM_MAG_BATCH pages under pmm_lock + free current page
                        if_arch x86
                            test @saved, (1 << 9)
                            jz .drain_start
                            sti
                        .drain_start:
                        elseif_arch aarch64
                            msr daif, @saved
                        end

                        addr @a0, pmm_lock
                        a1 = lt.LOCK_RANK_PHYS_ALLOC
                        invoke lck.lock_take
                        saved := r0

                        batch = PMM_MAG_BATCH
                        while batch ~= 0 do
                            t0:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                            if t0:32 == 0 then
                                break
                            end
                            pf = mem64[cpu + tt.CpuLocal.page_mag_head]
                            t1 = mem64[pf + mm.PageFrame.link_next_or_owner]
                            mem64[cpu + tt.CpuLocal.page_mag_head] = t1
                            t0:32 -= 1
                            mem32[cpu + tt.CpuLocal.page_mag_count] = t0:32
                            t1 = 0
                            mem64[pf + mm.PageFrame.link_next_or_owner] = t1
                            mem32[pf + mm.PageFrame.flags] = t1:32
                            movi @t0, typ.GROUDON_PAGEFRAME_BASE
                            a0 = pf
                            a0 -= t0
                            a0 >>= 5
                            a0 <<= typ.PAGE_SHIFT
                            a1 = 0
                            invoke pmm_free_order_locked
                            batch -= 1
                        end

                        a0 := pa
                        a1 = 0
                        invoke pmm_free_order_locked
                        pf := r0

                        addr @a0, pmm_lock
                        a1 := saved
                        a2 = lt.LOCK_RANK_PHYS_ALLOC
                        invoke lck.lock_release
                        r0 := pf
                        goto .done
                    end
                end

                // Slow / higher-order / reserve path under pmm_lock
                addr @a0, pmm_lock
                a1 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_take
                saved := r0

                a0 := pa
                a1 := ord
                invoke pmm_free_order_locked
                pf := r0

                addr @a0, pmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_release
                r0 := pf
            .done:
            end
            ret
        end

    // pmm_get_total_pages() -> ret0=pmm_total_pages (usable physical RAM pages)
    align 4
    contract pmm_get_total_pages
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    pmm_get_total_pages:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, pmm_total_pages
            r0 = mem64[p]
            ret
        end

    // pmm_stats() -> (ret0=total_free_pages [buddy + all per-CPU magazines], ret1=admissible_free)
    align 4
    contract pmm_stats
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    pmm_stats:
        do
            let p @ abi.arg0, cur @ abi.arg1, i @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            addr @p, pmm_free_pages
            t0 = mem64[p]
            addr @p, pmm_cpu_table
            cur = mem64[p]
            if cur ~= 0 then
                i = 0
                while i <u tt.MAX_CPUS do
                    t1:32 = mem32[cur + tt.CpuLocal.online_flags]
                    t1:32 &= tt.CPU_FLAG_ONLINE
                    if t1:32 ~= 0 then
                        t1:32 = mem32[cur + tt.CpuLocal.page_mag_count]
                        t0 += t1
                    end
                    cur += tt.CpuLocal.SIZE
                    i += 1
                end
            end
            addr @p, pmm_reserve_pages
            t1 = mem64[p]
            r0 := t0
            if t0 >=u t1 then
                r1 = t0
                r1 -= t1
            else
                r1 = 0
            end
            ret
        end

    // pmm_alloc_zero_page(arg0=allow_reserve, cpu) -> (ret0=pa, ret1=err)
    // Allocates an order-0 4 KiB physical page and zeroes all 4096 bytes via HHDM.
    align 4
    contract pmm_alloc_zero_page
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    pmm_alloc_zero_page:
        do
            let in_resv @ abi.arg0
            let a0 @ abi.arg0, a1 @ abi.arg1, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                a1 := in_resv
                a0 = 0
                invoke pmm_alloc_order
                if r1 == err.OK then
                    movi @t0, typ.GROUDON_HHDM_BASE
                    t0 += r0
                    a3 = t0
                    t1 = typ.PAGE_SIZE
                    a3 += t1
                    t1 = 0
                    while t0 <u a3 do
                        mem64[t0] = t1
                        t0 += 8
                    end
                end
            end
            ret
        end

    // pmm_drain_local_mag(cpu) — drain calling CPU's order-0 page magazine back to global buddy pool
    align 4
    contract pmm_drain_local_mag
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    pmm_drain_local_mag:
        do
            let saved @ abi.s0, pf @ abi.s1, pfn @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @a0, pmm_lock
                a1 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_take
                saved := r0

                t0:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                while t0:32 ~= 0 do
                    pf = mem64[cpu + tt.CpuLocal.page_mag_head]
                    t1 = mem64[pf + mm.PageFrame.link_next_or_owner]
                    mem64[cpu + tt.CpuLocal.page_mag_head] = t1
                    t0:32 -= 1
                    mem32[cpu + tt.CpuLocal.page_mag_count] = t0:32
                    t1 = 0
                    mem32[pf + mm.PageFrame.flags] = t1:32
                    movi @t1, typ.GROUDON_PAGEFRAME_BASE
                    pfn = pf
                    pfn -= t1
                    pfn >>= 5
                    a0 = pfn
                    a0 <<= typ.PAGE_SHIFT
                    a1 = 0
                    invoke pmm_free_order_locked
                    t0:32 = mem32[cpu + tt.CpuLocal.page_mag_count]
                end

                addr @a0, pmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_release
            end
            ret
        end

    // pmm_pin_frame(arg0=pa, cpu) -> ret0=err (pins an allocated frame for active DMA)
    align 4
    contract pmm_pin_frame
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    pmm_pin_frame:
        do
            let in_pa @ abi.arg0
            let pa @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                res = err.OK
                addr @a0, pmm_lock
                a1 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_take
                saved := r0

                t0 = pa
                t0 >>= typ.PAGE_SHIFT
                addr @t1, pmm_max_pfn
                t1 = mem64[t1]
                if t0 >=u t1 then
                    res = err.ERR_RANGE
                else
                    t0 <<= 5
                    movi @t1, typ.GROUDON_PAGEFRAME_BASE
                    t0 += t1
                    t1 = mem8[t0 + mm.PageFrame.state]
                    if t1 == mm.PF_STATE_QUARANTINED then
                        res = err.ERR_DEVICE_LOST
                    elseif t1 ~= mm.PF_STATE_ALLOC_KERN then
                        res = err.ERR_INVAL
                    else
                        t1:32 = mem32[t0 + mm.PageFrame.pin_count]
                        t1:32 += 1
                        mem32[t0 + mm.PageFrame.pin_count] = t1:32
                    end
                end

                addr @a0, pmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // pmm_unpin_frame(arg0=pa, cpu) -> ret0=err
    align 4
    contract pmm_unpin_frame
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    pmm_unpin_frame:
        do
            let in_pa @ abi.arg0
            let pa @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                res = err.OK
                addr @a0, pmm_lock
                a1 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_take
                saved := r0

                t0 = pa
                t0 >>= typ.PAGE_SHIFT
                addr @t1, pmm_max_pfn
                t1 = mem64[t1]
                if t0 >=u t1 then
                    res = err.ERR_RANGE
                else
                    t0 <<= 5
                    movi @t1, typ.GROUDON_PAGEFRAME_BASE
                    t0 += t1
                    t1:32 = mem32[t0 + mm.PageFrame.pin_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + mm.PageFrame.pin_count] = t1:32
                    end
                end

                addr @a0, pmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // pmm_quarantine_frame(arg0=pa, cpu) -> ret0=err (B5: permanently remove frame from allocation)
    align 4
    contract pmm_quarantine_frame
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    pmm_quarantine_frame:
        do
            let in_pa @ abi.arg0
            let pa @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                res = err.OK
                addr @a0, pmm_lock
                a1 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_take
                saved := r0

                t0 = pa
                t0 >>= typ.PAGE_SHIFT
                addr @t1, pmm_max_pfn
                t1 = mem64[t1]
                if t0 >=u t1 then
                    res = err.ERR_RANGE
                else
                    t0 <<= 5
                    movi @t1, typ.GROUDON_PAGEFRAME_BASE
                    t0 += t1
                    t1 = mem8[t0 + mm.PageFrame.state]
                    if t1 ~= mm.PF_STATE_QUARANTINED then
                        t1 = mm.PF_STATE_QUARANTINED
                        mem8[t0 + mm.PageFrame.state] = t1
                        t1:32 = mem32[t0 + mm.PageFrame.flags]
                        t1:32 |= mm.PF_F_QUARANTINED
                        mem32[t0 + mm.PageFrame.flags] = t1:32
                        addr @t0, pmm_quarantined_pages
                        t1 = mem64[t0]
                        t1 += 1
                        mem64[t0] = t1
                    end
                end

                addr @a0, pmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PHYS_ALLOC
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // pmm_get_quarantined_pages() -> ret0=count
    align 4
    contract pmm_get_quarantined_pages
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    pmm_get_quarantined_pages:
        do
            let r0 @ abi.ret0
            addr @r0, pmm_quarantined_pages
            r0 = mem64[r0]
            ret
        end

    // pmm_get_frame_state(arg0=pa) -> (ret0=state, ret1=pin_count)
    align 4
    contract pmm_get_frame_state
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    pmm_get_frame_state:
        do
            let pa @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            t0 = pa
            t0 >>= typ.PAGE_SHIFT
            addr @r1, pmm_max_pfn
            r1 = mem64[r1]
            if t0 >=u r1 then
                r0 = mm.PF_STATE_RESERVED
                r1 = 0
                ret
            end
            t0 <<= 5
            movi @r1, typ.GROUDON_PAGEFRAME_BASE
            t0 += r1
            r0 = mem8[t0 + mm.PageFrame.state]
            r1:32 = mem32[t0 + mm.PageFrame.pin_count]
            ret
        end
end
