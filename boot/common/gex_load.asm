// boot/common/gex_load.asm — Portable GEX1 kernel loader & GroudonMemRegion normalizer
// Reuses Kyogre's audited freestanding std/gex.asm (zero custom executable header parser).
// Shared across boot/direct/{x86_64_pvh,aarch64_fdt}.asm (M0) and boot/uefi/ (M2).

import "std/abi/gex.asm" as gex
import "std/gex.asm" as sgex
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

if_arch x86
    bits 64
    GEX_HOST_ARCH = gex.GEX_ARCH_X64
elseif_arch aarch64
    GEX_HOST_ARCH = gex.GEX_ARCH_ARM64
end

BOOT_MMAP_CAP = 1024
// Direct-Mappable RAM kinds: USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6), KERNEL_IMAGE(7)
DIRECT_RAM_MASK = (1 << 1) | (1 << 3) | (1 << 6) | (1 << 7)

region text
    // mmap_normalize(arg0=entries_ptr, arg1=count) -> ret0=new_count
    // Clips Direct-Mappable RAM at 64 TiB, trims USABLE inward to 4 KiB, sorts ascending, coalesces adjacent identical kinds.
    align 4
    contract mmap_normalize
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    mmap_normalize:
        do
            let in_arr @ abi.arg0, in_cnt @ abi.arg1
            let arr @ abi.s0, limit @ abi.s1, pmask @ abi.s2, orig_cnt @ abi.s3
            let i @ abi.arg0, out_n @ abi.arg1, cur @ abi.arg2, dst @ abi.arg3
            let base_v @ abi.arg4, end_v @ abi.arg5, kind @ abi.t0, flg @ abi.t1
            let res @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(k_len: u64, k_meta: u64, n_tmp: u64), align 16
                arr = in_arr
                orig_cnt = in_cnt
                movi @limit, typ.GROUDON_HHDM_LIMIT
                movi @pmask, typ.PAGE_MASK

                i = 0
                out_n = 0
                cur = arr
                dst = arr
                while i <u orig_cnt do
                    base_v = mem64[cur + bi.GroudonMemRegion.base]
                    end_v = mem64[cur + bi.GroudonMemRegion.len]
                    kind:32 = mem32[cur + bi.GroudonMemRegion.kind]
                    flg:32 = mem32[cur + bi.GroudonMemRegion.flags]
                    if end_v ~= 0 then
                        end_v += base_v
                        if end_v >u base_v then
                            if kind:32 <u 16 then
                                // Test if Direct-Mappable RAM (kinds 1,3,6,7)
                                if kind:32 == bi.MEM_REGION_USABLE then
                                    goto .clip_ram
                                elseif kind:32 == bi.MEM_REGION_ACPI_RECLAIM then
                                    goto .clip_ram
                                elseif kind:32 == bi.MEM_REGION_BOOT_RECLAIM then
                                    goto .clip_ram
                                elseif kind:32 == bi.MEM_REGION_KERNEL_IMAGE then
                                    goto .clip_ram
                                end
                            end
                            goto .keep_entry
                        .clip_ram:
                            if base_v >=u limit then
                                goto .skip_entry
                            end
                            if end_v >u limit then
                                end_v = limit
                            end
                            if kind:32 == bi.MEM_REGION_USABLE then
                                base_v += typ.PAGE_OFFSET_MASK
                                base_v &= pmask
                                end_v &= pmask
                                if end_v <=u base_v then
                                    goto .skip_entry
                                end
                            end
                        .keep_entry:
                            end_v -= base_v
                            mem64[dst + bi.GroudonMemRegion.base] = base_v
                            mem64[dst + bi.GroudonMemRegion.len] = end_v
                            mem32[dst + bi.GroudonMemRegion.kind] = kind:32
                            mem32[dst + bi.GroudonMemRegion.flags] = flg:32
                            dst += bi.GroudonMemRegion.SIZE
                            out_n += 1
                        end
                    end
                .skip_entry:
                    cur += bi.GroudonMemRegion.SIZE
                    i += 1
                end

                if out_n <=u 1 then
                    res := out_n
                    goto .done
                end

                // Pass 2: insertion sort ascending by base
                mem64[stack + frame.n_tmp] = out_n
                i = 1
                while i <u out_n do
                    cur = i
                    kind = bi.GroudonMemRegion.SIZE
                    cur *= kind
                    cur += arr
                    base_v = mem64[cur + bi.GroudonMemRegion.base]
                    end_v = mem64[cur + bi.GroudonMemRegion.len]
                    flg = mem64[cur + bi.GroudonMemRegion.kind]
                    mem64[stack + frame.k_len] = end_v
                    mem64[stack + frame.k_meta] = flg

                    dst = cur
                    while dst >u arr do
                        cur = dst
                        cur -= bi.GroudonMemRegion.SIZE
                        end_v = mem64[cur + bi.GroudonMemRegion.base]
                        if end_v <=u base_v then
                            break
                        end
                        mem64[dst + bi.GroudonMemRegion.base] = end_v
                        kind = mem64[cur + bi.GroudonMemRegion.len]
                        mem64[dst + bi.GroudonMemRegion.len] = kind
                        flg = mem64[cur + bi.GroudonMemRegion.kind]
                        mem64[dst + bi.GroudonMemRegion.kind] = flg
                        dst = cur
                    end
                    mem64[dst + bi.GroudonMemRegion.base] = base_v
                    end_v = mem64[stack + frame.k_len]
                    mem64[dst + bi.GroudonMemRegion.len] = end_v
                    flg = mem64[stack + frame.k_meta]
                    mem64[dst + bi.GroudonMemRegion.kind] = flg
                    i += 1
                end

                // Pass 3: coalesce adjacent identical-kind regions
                out_n = mem64[stack + frame.n_tmp]
                i = 1
                dst = arr
                cur = arr
                cur += bi.GroudonMemRegion.SIZE
                end_v = 1
                while i <u out_n do
                    base_v = mem64[dst + bi.GroudonMemRegion.base]
                    kind = mem64[dst + bi.GroudonMemRegion.len]
                    base_v += kind
                    kind = mem64[cur + bi.GroudonMemRegion.base]
                    flg = mem64[cur + bi.GroudonMemRegion.kind]
                    if base_v == kind then
                        base_v = mem64[dst + bi.GroudonMemRegion.kind]
                        if base_v == flg then
                            base_v = mem64[dst + bi.GroudonMemRegion.len]
                            kind = mem64[cur + bi.GroudonMemRegion.len]
                            base_v += kind
                            mem64[dst + bi.GroudonMemRegion.len] = base_v
                            goto .next_coal
                        end
                    end
                    dst += bi.GroudonMemRegion.SIZE
                    mem64[dst + bi.GroudonMemRegion.base] = kind
                    base_v = mem64[cur + bi.GroudonMemRegion.len]
                    mem64[dst + bi.GroudonMemRegion.len] = base_v
                    mem64[dst + bi.GroudonMemRegion.kind] = flg
                    end_v += 1
                .next_coal:
                    cur += bi.GroudonMemRegion.SIZE
                    i += 1
                end
                res := end_v
            .done:
            end
            ret
        end

    // mmap_carve(arg0=arr, arg1=cnt, arg2=cap, arg3=carve_base, arg4=carve_len, arg5=carve_kind) -> ret0=new_cnt
    // Outward-aligns [carve_base, carve_base+carve_len) to 4 KiB pages, splits overlaps, appends carved entry, normalizes.
    align 4
    contract mmap_carve
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    mmap_carve:
        do
            let in_arr @ abi.arg0, in_cnt @ abi.arg1, in_cap @ abi.arg2
            let in_cbase @ abi.arg3, in_clen @ abi.arg4, in_ckind @ abi.arg5
            let arr @ abi.s0, cnt @ abi.s1, cap @ abi.s2, cbase @ abi.s3, cend @ abi.s4
            let i @ abi.arg0, cur @ abi.arg1, ebase @ abi.arg2, eend @ abi.arg3
            let tmp @ abi.arg4, dst @ abi.arg5, ekind @ abi.t0, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(clen: u64, ckind: u64), align 16
                arr = in_arr
                cnt = in_cnt
                cap = in_cap
                mem64[stack + frame.ckind] = in_ckind
                if in_clen == 0 then
                    r0 := cnt
                    goto .done
                end
                // Page-align [in_cbase, in_cbase + in_clen) outward
                movi @ekind, typ.PAGE_MASK
                cbase = in_cbase
                cbase &= ekind
                cend = in_cbase
                cend += in_clen
                cend += typ.PAGE_OFFSET_MASK
                cend &= ekind
                tmp = cend
                tmp -= cbase
                mem64[stack + frame.clen] = tmp

                i = 0
                cur = arr
                while i <u cnt do
                    ebase = mem64[cur + bi.GroudonMemRegion.base]
                    eend = mem64[cur + bi.GroudonMemRegion.len]
                    if eend == 0 then
                        goto .next_e
                    end
                    eend += ebase
                    if eend <=u cbase then
                        goto .next_e
                    end
                    if ebase >=u cend then
                        goto .next_e
                    end
                    if ebase >=u cbase then
                        if eend <=u cend then
                            tmp = 0
                            mem64[cur + bi.GroudonMemRegion.len] = tmp
                        else
                            mem64[cur + bi.GroudonMemRegion.base] = cend
                            tmp = eend
                            tmp -= cend
                            mem64[cur + bi.GroudonMemRegion.len] = tmp
                        end
                        goto .next_e
                    end
                    tmp = cbase
                    tmp -= ebase
                    mem64[cur + bi.GroudonMemRegion.len] = tmp
                    if eend >u cend then
                        if cnt <u cap then
                            dst = cnt
                            tmp = bi.GroudonMemRegion.SIZE
                            dst *= tmp
                            dst += arr
                            mem64[dst + bi.GroudonMemRegion.base] = cend
                            tmp = eend
                            tmp -= cend
                            mem64[dst + bi.GroudonMemRegion.len] = tmp
                            ekind = mem64[cur + bi.GroudonMemRegion.kind]
                            mem64[dst + bi.GroudonMemRegion.kind] = ekind
                            cnt += 1
                        end
                    end
                .next_e:
                    cur += bi.GroudonMemRegion.SIZE
                    i += 1
                end

                if cnt <u cap then
                    dst = cnt
                    tmp = bi.GroudonMemRegion.SIZE
                    dst *= tmp
                    dst += arr
                    mem64[dst + bi.GroudonMemRegion.base] = cbase
                    tmp = mem64[stack + frame.clen]
                    mem64[dst + bi.GroudonMemRegion.len] = tmp
                    tmp = mem64[stack + frame.ckind]
                    mem32[dst + bi.GroudonMemRegion.kind] = tmp:32
                    tmp = 0
                    mem32[dst + bi.GroudonMemRegion.flags] = tmp:32
                    cnt += 1
                end

                i := arr
                cur := cnt
                invoke mmap_normalize
            .done:
            end
            ret
        end

    // mmap_find_usable(arg0=arr, arg1=cnt, arg2=min_pa, arg3=size_bytes) -> ret0=aligned PA or 0
    align 4
    contract mmap_find_usable
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    mmap_find_usable:
        do
            let cur @ abi.arg0, cnt @ abi.arg1, min_pa @ abi.arg2, need @ abi.arg3
            let cand @ abi.arg4, eend @ abi.arg5, kind @ abi.t0, res @ abi.ret0

            while cnt ~= 0 do
                kind:32 = mem32[cur + bi.GroudonMemRegion.kind]
                if kind:32 == bi.MEM_REGION_USABLE then
                    cand = mem64[cur + bi.GroudonMemRegion.base]
                    eend = mem64[cur + bi.GroudonMemRegion.len]
                    eend += cand
                    if cand <u min_pa then
                        cand = min_pa
                    end
                    cand += typ.PAGE_OFFSET_MASK
                    kind = ~typ.PAGE_OFFSET_MASK
                    cand &= kind
                    if cand <u eend then
                        kind = eend
                        kind -= cand
                        if kind >=u need then
                            res := cand
                            ret
                        end
                    end
                end
                cur += bi.GroudonMemRegion.SIZE
                cnt -= 1
            end
            res = 0
            ret
        end

    // gex_validate_kernel(arg0=gex_ptr, arg1=gex_len, arg2=out_info) -> ret0=GEX_OK(0) or error
    // Shared by both direct shims (via gex_load_kernel) and UEFI loaders (pre-ExitBootServices).
    align 4
    contract gex_validate_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 896
        stack_net 0
    end
    gex_validate_kernel:
        do
            let in_gex @ abi.arg0, in_len @ abi.arg1, in_info @ abi.arg2
            let info @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, locals(pol: sgex.GexPolicy), align 16
                info = in_info
                addr_stack @a2, frame.pol
                t0 = 0
                mem64[a2 + 0] = t0
                mem64[a2 + 8] = t0
                t0 = GEX_HOST_ARCH
                mem8[a2 + sgex.GexPolicy.expected_arch] = t0
                t0 = gex.GEX_KIND_KERNEL
                mem8[a2 + sgex.GexPolicy.expected_kind] = t0
                t0 = typ.PAGE_SHIFT
                mem8[a2 + sgex.GexPolicy.host_page_shift] = t0

                a3 := info
                invoke sgex.gex_validate
                if r0 ~= gex.GEX_OK then
                    goto .done
                end

                t0 = mem64[info + sgex.GexInfo.image_base]
                movi @t1, typ.GROUDON_KERNEL_VBASE
                if t0 ~= t1 then
                    r0 = gex.GEX_ERR_INVAL
                    goto .done
                end
                t0:32 = mem32[info + sgex.GexInfo.flags]
                t0:32 &= gex.GEX_F_FIXED
                if t0:32 == 0 then
                    r0 = gex.GEX_ERR_INVAL
                    goto .done
                end
                r0 = gex.GEX_OK
            .done:
            end
            ret
        end

    // gex_copy_segments(arg0=gex_ptr, arg1=info, arg2=kphys)
    // Copies file-backed segments and zeroes trailing .bss [file_size .. mem_size).
    align 4
    contract gex_copy_segments
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    gex_copy_segments:
        do
            let gptr @ abi.arg0, info @ abi.arg1, kphys @ abi.arg2
            let dst @ abi.arg3, src @ abi.arg4, rem @ abi.arg5, seg @ abi.t0, n @ abi.t1

            n = mem8[info + sgex.GexInfo.seg_count]
            seg = gptr
            seg += gex.GexHeader.SIZE
            while n ~= 0 do
                dst = mem64[seg + gex.GexSegment.vaddr_rva]
                dst += kphys
                rem:32 = mem32[seg + gex.GexSegment.file_size]
                if rem ~= 0 then
                    src = mem64[seg + gex.GexSegment.file_off]
                    src += gptr
                    while rem ~= 0 do
                        info = mem8[src]
                        mem8[dst] = info
                        src += 1
                        dst += 1
                        rem -= 1
                    end
                end
                rem:32 = mem32[seg + gex.GexSegment.file_size]
                src = mem64[seg + gex.GexSegment.mem_size]
                src -= rem
                info = 0
                while src ~= 0 do
                    mem8[dst] = info
                    dst += 1
                    src -= 1
                end
                seg += gex.GexSegment.SIZE
                n -= 1
            end
            ret
        end

    // gex_load_kernel(arg0=gex_ptr, arg1=gex_len, arg2=mmap, arg3=cnt, arg4=out_info, arg5=min_pa)
    // Direct-shim helper: validate, allocate from USABLE mmap, copy segments, carve KERNEL_IMAGE.
    // Returns (ret0=new_mmap_cnt [0 on error], ret1=kernel_phys_base)
    align 4
    contract gex_load_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1024
        stack_net 0
    end
    gex_load_kernel:
        do
            let in_gex @ abi.arg0, in_len @ abi.arg1, in_mmap @ abi.arg2
            let in_cnt @ abi.arg3, in_info @ abi.arg4, in_min @ abi.arg5
            let gptr @ abi.s0, mmap @ abi.s1, info @ abi.s2, cnt @ abi.s3, kphys @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(min_pa: u64, ksize: u64), align 16
                gptr = in_gex
                mmap = in_mmap
                cnt = in_cnt
                info = in_info
                mem64[stack + frame.min_pa] = in_min

                a2 := info
                invoke gex_validate_kernel
                if r0 ~= gex.GEX_OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                a3 = mem64[info + sgex.GexInfo.image_span]
                mem64[stack + frame.ksize] = a3
                a0 := mmap
                a1 := cnt
                a2 = mem64[stack + frame.min_pa]
                invoke mmap_find_usable
                if r0 == 0 then
                    r1 = 0
                    goto .done
                end
                kphys := r0

                a0 := gptr
                a1 := info
                a2 := kphys
                invoke gex_copy_segments

                a0 := mmap
                a1 := cnt
                a2 = BOOT_MMAP_CAP
                a3 := kphys
                a4 = mem64[stack + frame.ksize]
                a5 = bi.MEM_REGION_KERNEL_IMAGE
                invoke mmap_carve
                r1 := kphys
            .done:
            end
            ret
        end
end
