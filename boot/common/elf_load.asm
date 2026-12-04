// boot/common/elf_load.asm — Portable ELF64 W^X loader & GroudonMemRegion normalizer
// Shared across boot/direct/{x86_64_pvh,aarch64_fdt}.asm (M0) and boot/uefi/ (M2).

import "std/abi/elf64.asm" as elf
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

if_arch x86
    bits 64
end

ELF_PLAN_MAX_SEGS = 4

struct ElfSegPlan
    vaddr:  u64
    offset: u64
    filesz: u64
    memsz:  u64
    flags:  u32
    pad:    u32
end
assert ElfSegPlan.SIZE == 40

struct ElfLoadPlan
    entry_va:    u64
    kernel_size: u64
    seg_count:   u32
    pad:         u32
    segs:        u8[160]    // 4 * ElfSegPlan.SIZE
end
assert ElfLoadPlan.SIZE == 184
assert ElfLoadPlan.segs == 24

region text
    // elf_inspect(arg0=elf_ptr, arg1=elf_len, arg2=expected_machine, arg3=out_plan) -> ret0=0 OK else err
    align 4
    contract elf_inspect
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    elf_inspect:
        do
            let in_ptr @ abi.arg0, in_len @ abi.arg1, in_mach @ abi.arg2, in_plan @ abi.arg3
            let eptr @ abi.s0, elen @ abi.s1, plan @ abi.s2, kbase @ abi.s3, max_end @ abi.s4
            let tmp @ abi.arg0, tmp2 @ abi.arg1, ph @ abi.arg2
            let phnum @ abi.arg3, scnt @ abi.arg4, dst @ abi.arg5
            let entry_ok @ abi.t0, vaddr @ abi.t1
            let res @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(entry_va: u64, off_v: u64, fsz: u64, msz: u64), align 16
                eptr = in_ptr
                elen = in_len
                plan = in_plan
                movi @kbase, typ.GROUDON_KERNEL_VBASE

                if elen <u elf.Elf64Ehdr.SIZE then
                    res = 1
                    goto .done
                end

                // Check 0x7f 'E' 'L' 'F' (0x464c457f LE)
                tmp:32 = mem32[eptr]
                movi @tmp2, 0x464c457f
                if tmp:32 ~= tmp2:32 then
                    res = 2
                    goto .done
                end

                // ELFCLASS64 (2), ELFDATA2LSB (1), EV_CURRENT (1)
                tmp = mem8[eptr + 4]
                if tmp:32 ~= elf.ELFCLASS64 then
                    res = 3
                    goto .done
                end
                tmp = mem8[eptr + 5]
                if tmp:32 ~= elf.ELFDATA2LSB then
                    res = 3
                    goto .done
                end

                // ET_EXEC (2) & expected e_machine
                tmp = mem16[eptr + elf.Elf64Ehdr.e_type]
                if tmp:32 ~= elf.ET_EXEC then
                    res = 4
                    goto .done
                end
                tmp = mem16[eptr + elf.Elf64Ehdr.e_machine]
                if tmp:32 ~= in_mach:32 then
                    res = 5
                    goto .done
                end

                // Verify e_phentsize == 56 and program header table within elf_len
                tmp = mem16[eptr + elf.Elf64Ehdr.e_phentsize]
                if tmp:32 ~= elf.Elf64Phdr.SIZE then
                    res = 6
                    goto .done
                end
                phnum = mem16[eptr + elf.Elf64Ehdr.e_phnum]
                if phnum == 0 then
                    res = 6
                    goto .done
                end
                ph = mem64[eptr + elf.Elf64Ehdr.e_phoff]
                tmp = phnum
                tmp2 = elf.Elf64Phdr.SIZE
                tmp *= tmp2
                tmp += ph
                if tmp <u ph then
                    res = 6
                    goto .done
                end
                if tmp >u elen then
                    res = 6
                    goto .done
                end

                tmp = mem64[eptr + elf.Elf64Ehdr.e_entry]
                mem64[stack + frame.entry_va] = tmp
                mem64[plan + ElfLoadPlan.entry_va] = tmp

                ph += eptr
                dst = plan
                dst += ElfLoadPlan.segs
                scnt = 0
                max_end = 0
                entry_ok = 0

                repeat
                    tmp:32 = mem32[ph + elf.Elf64Phdr.p_type]
                    if tmp:32 == elf.PT_LOAD then
                        if scnt >=u ELF_PLAN_MAX_SEGS then
                            res = 7
                            goto .done
                        end
                        // Reject RWX
                        tmp:32 = mem32[ph + elf.Elf64Phdr.p_flags]
                        tmp2:32 = tmp:32
                        tmp2:32 &= 3             // PF_W | PF_X
                        if tmp2:32 == 3 then
                            res = 8
                            goto .done
                        end
                        mem32[dst + ElfSegPlan.flags] = tmp:32
                        tmp2 = 0
                        mem32[dst + ElfSegPlan.pad] = tmp2:32

                        vaddr = mem64[ph + elf.Elf64Phdr.p_vaddr]
                        if vaddr <u kbase then
                            res = 9
                            goto .done
                        end
                        tmp = mem64[ph + elf.Elf64Phdr.p_offset]
                        mem64[stack + frame.off_v] = tmp

                        // Offset/vaddr page congruence
                        tmp2 = vaddr
                        tmp2 ~= tmp
                        tmp2 &= typ.PAGE_OFFSET_MASK
                        if tmp2 ~= 0 then
                            res = 10
                            goto .done
                        end

                        tmp = mem64[ph + elf.Elf64Phdr.p_filesz]
                        tmp2 = mem64[ph + elf.Elf64Phdr.p_memsz]
                        if tmp >u tmp2 then
                            res = 11
                            goto .done
                        end
                        mem64[stack + frame.fsz] = tmp
                        mem64[stack + frame.msz] = tmp2

                        // Check file range within elf_len
                        tmp = mem64[stack + frame.off_v]
                        tmp2 = mem64[stack + frame.fsz]
                        tmp2 += tmp
                        if tmp2 <u tmp then
                            res = 12
                            goto .done
                        end
                        if tmp2 >u elen then
                            res = 12
                            goto .done
                        end

                        // Check if e_entry lies inside this file-backed RX segment
                        tmp:32 = mem32[dst + ElfSegPlan.flags]
                        if tmp:32 == 5 then      // PF_R | PF_X
                            tmp = mem64[stack + frame.entry_va]
                            if tmp >=u vaddr then
                                tmp2 = mem64[stack + frame.fsz]
                                tmp2 += vaddr
                                if tmp <u tmp2 then
                                    entry_ok = 1
                                end
                            end
                        end

                        // Track max(vaddr - kbase + memsz)
                        tmp = vaddr
                        tmp -= kbase
                        tmp2 = mem64[stack + frame.msz]
                        tmp += tmp2
                        if tmp >u max_end then
                            max_end = tmp
                        end

                        mem64[dst + ElfSegPlan.vaddr] = vaddr
                        tmp = mem64[stack + frame.off_v]
                        mem64[dst + ElfSegPlan.offset] = tmp
                        tmp = mem64[stack + frame.fsz]
                        mem64[dst + ElfSegPlan.filesz] = tmp
                        tmp = mem64[stack + frame.msz]
                        mem64[dst + ElfSegPlan.memsz] = tmp

                        dst += ElfSegPlan.SIZE
                        scnt += 1
                    end
                    ph += elf.Elf64Phdr.SIZE
                    phnum -= 1
                until phnum == 0 // advise:ignore repeat-zero-test

                if scnt == 0 then
                    res = 13
                    goto .done
                end
                if entry_ok == 0 then
                    res = 14
                    goto .done
                end

                // Page-align kernel_size upward
                max_end += typ.PAGE_OFFSET_MASK
                movi @tmp, typ.PAGE_MASK
                max_end &= tmp
                mem64[plan + ElfLoadPlan.kernel_size] = max_end
                mem32[plan + ElfLoadPlan.seg_count] = scnt:32
                tmp = 0
                mem32[plan + ElfLoadPlan.pad] = tmp:32
                res = 0
            .done:
            end
            ret
        end

    // elf_load_segments(arg0=elf_ptr, arg1=plan_ptr, arg2=kernel_phys_base)
    align 4
    contract elf_load_segments
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    elf_load_segments:
        do
            let in_elf @ abi.arg0, in_plan @ abi.arg1, in_kphys @ abi.arg2
            let eptr @ abi.s0, kphys @ abi.s1, kbase @ abi.s2
            let seg @ abi.arg0, cnt @ abi.arg1, dst @ abi.arg2
            let src @ abi.arg3, n @ abi.arg4, bval @ abi.arg5
            let zlen @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                eptr = in_elf
                kphys = in_kphys
                movi @kbase, typ.GROUDON_KERNEL_VBASE

                seg = in_plan
                cnt:32 = mem32[seg + ElfLoadPlan.seg_count]
                seg += ElfLoadPlan.segs

                while cnt ~= 0 do
                    dst = mem64[seg + ElfSegPlan.vaddr]
                    dst -= kbase
                    dst += kphys

                    src = mem64[seg + ElfSegPlan.offset]
                    src += eptr
                    n = mem64[seg + ElfSegPlan.filesz]
                    zlen = mem64[seg + ElfSegPlan.memsz]
                    zlen -= n

                    // Copy file-backed bytes
                    while n ~= 0 do
                        bval = mem8[src]
                        mem8[dst] = bval
                        src += 1
                        dst += 1
                        n -= 1
                    end

                    // Zero trailing .bss bytes [p_filesz .. p_memsz)
                    bval = 0
                    while zlen ~= 0 do
                        mem8[dst] = bval
                        dst += 1
                        zlen -= 1
                    end

                    seg += ElfSegPlan.SIZE
                    cnt -= 1
                end
            end
            ret
        end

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

            assert_distinct out_n, orig_cnt
            assert_distinct i, orig_cnt

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(k_base: u64, k_len: u64, k_meta: u64, n_tmp: u64), align 16
                arr = in_arr
                orig_cnt = in_cnt
                movi @limit, typ.GROUDON_HHDM_LIMIT
                movi @pmask, typ.PAGE_MASK

                // Pass 1: sanitize, clip RAM at 64 TiB, trim USABLE inward to 4 KiB, compact non-empty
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
                            // Clip direct-mappable RAM at 64 TiB exclusive limit
                            if kind:32 == bi.MEM_REGION_USABLE then
                                if base_v >=u limit then
                                    goto .skip_entry
                                end
                                if end_v >u limit then
                                    end_v = limit
                                end
                                // Trim USABLE inward to 4 KiB
                                base_v += typ.PAGE_OFFSET_MASK
                                base_v &= pmask
                                end_v &= pmask
                                if end_v <=u base_v then
                                    goto .skip_entry
                                end
                            elseif kind:32 == bi.MEM_REGION_ACPI_RECLAIM then
                                if base_v >=u limit then
                                    goto .skip_entry
                                end
                                if end_v >u limit then
                                    end_v = limit
                                end
                            elseif kind:32 == bi.MEM_REGION_BOOT_RECLAIM then
                                if base_v >=u limit then
                                    goto .skip_entry
                                end
                                if end_v >u limit then
                                    end_v = limit
                                end
                            elseif kind:32 == bi.MEM_REGION_KERNEL_IMAGE then
                                if base_v >=u limit then
                                    goto .skip_entry
                                end
                                if end_v >u limit then
                                    end_v = limit
                                end
                            end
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
                    mem64[stack + frame.k_base] = base_v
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
                        // Shift cur -> dst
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
                end_v = 1                        // final count
                while i <u out_n do
                    base_v = mem64[dst + bi.GroudonMemRegion.base]
                    kind = mem64[dst + bi.GroudonMemRegion.len]
                    base_v += kind
                    kind = mem64[cur + bi.GroudonMemRegion.base]
                    flg = mem64[dst + bi.GroudonMemRegion.kind]
                    mem64[stack + frame.k_meta] = flg
                    flg = mem64[cur + bi.GroudonMemRegion.kind]
                    if base_v == kind then
                        base_v = mem64[stack + frame.k_meta]
                        if base_v == flg then
                            base_v = mem64[dst + bi.GroudonMemRegion.len]
                            kind = mem64[cur + bi.GroudonMemRegion.len]
                            base_v += kind
                            mem64[dst + bi.GroudonMemRegion.len] = base_v
                            goto .next_coal
                        end
                    end
                    dst += bi.GroudonMemRegion.SIZE
                    if dst ~= cur then
                        mem64[dst + bi.GroudonMemRegion.base] = kind
                        base_v = mem64[cur + bi.GroudonMemRegion.len]
                        mem64[dst + bi.GroudonMemRegion.len] = base_v
                        mem64[dst + bi.GroudonMemRegion.kind] = flg
                    end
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
    // Splits/removes any overlap with [carve_base, carve_base + carve_len) and inserts the carved region, then normalizes.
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
                cbase = in_cbase
                mem64[stack + frame.clen] = in_clen
                mem64[stack + frame.ckind] = in_ckind
                if in_clen == 0 then
                    r0 := cnt
                    goto .done
                end
                cend = cbase
                cend += in_clen

                i = 0
                cur = arr
                while i <u cnt do
                    ebase = mem64[cur + bi.GroudonMemRegion.base]
                    eend = mem64[cur + bi.GroudonMemRegion.len]
                    if eend == 0 then
                        goto .next_e
                    end
                    eend += ebase
                    // No overlap if eend <= cbase or ebase >= cend
                    if eend <=u cbase then
                        goto .next_e
                    end
                    if ebase >=u cend then
                        goto .next_e
                    end

                    // Case 1: fully covered -> zero length (dropped by normalize)
                    if ebase >=u cbase then
                        if eend <=u cend then
                            tmp = 0
                            mem64[cur + bi.GroudonMemRegion.len] = tmp
                            goto .next_e
                        end
                    end

                    // Case 2: strictly splits into [ebase, cbase) and [cend, eend)
                    if ebase <u cbase then
                        if eend >u cend then
                            // Trim left in place
                            tmp = cbase
                            tmp -= ebase
                            mem64[cur + bi.GroudonMemRegion.len] = tmp
                            // Append right tail if cap allows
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
                            goto .next_e
                        end
                    end

                    // Case 3: overlaps right side -> trim to [ebase, cbase)
                    if ebase <u cbase then
                        tmp = cbase
                        tmp -= ebase
                        mem64[cur + bi.GroudonMemRegion.len] = tmp
                        goto .next_e
                    end

                    // Case 4: overlaps left side -> trim to [cend, eend)
                    mem64[cur + bi.GroudonMemRegion.base] = cend
                    tmp = eend
                    tmp -= cend
                    mem64[cur + bi.GroudonMemRegion.len] = tmp

                .next_e:
                    cur += bi.GroudonMemRegion.SIZE
                    i += 1
                end

                // Append the carved region itself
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

                // Normalize (sort, drop zeroed, coalesce)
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
                    // Page-align candidate upward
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
end
