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
        stack_max 96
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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                eptr = in_ptr
                elen = in_len
                plan = in_plan
                movi @kbase, typ.GROUDON_KERNEL_VBASE
                res = 1

                if elen <u elf.Elf64Ehdr.SIZE then
                    goto .done
                end
                // Check \x7fELF + ELFCLASS64(2) + ELFDATA2LSB(1) + EV_CURRENT(1) + OSABI(0)
                tmp = mem64[eptr]
                movi @tmp2, 0x00010102464c457f
                if tmp ~= tmp2 then
                    goto .done
                end
                // Check ET_EXEC(2) + expected e_machine in one 32-bit load at +0x10
                tmp:32 = mem32[eptr + elf.Elf64Ehdr.e_type]
                tmp2:32 = in_mach:32
                tmp2:32 <<= 16
                tmp2:32 |= elf.ET_EXEC
                if tmp:32 ~= tmp2:32 then
                    goto .done
                end
                tmp = mem16[eptr + elf.Elf64Ehdr.e_phentsize]
                if tmp:32 ~= elf.Elf64Phdr.SIZE then
                    goto .done
                end
                phnum = mem16[eptr + elf.Elf64Ehdr.e_phnum]
                if phnum == 0 then
                    goto .done
                end
                ph = mem64[eptr + elf.Elf64Ehdr.e_phoff]
                tmp = phnum
                tmp2 = elf.Elf64Phdr.SIZE
                tmp *= tmp2
                tmp += ph
                if tmp <u ph then
                    goto .done
                end
                if tmp >u elen then
                    goto .done
                end

                tmp = mem64[eptr + elf.Elf64Ehdr.e_entry]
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
                            goto .done
                        end
                        tmp:32 = mem32[ph + elf.Elf64Phdr.p_flags]
                        tmp2:32 = tmp:32
                        tmp2:32 &= 3
                        if tmp2:32 == 3 then
                            goto .done
                        end
                        mem32[dst + ElfSegPlan.flags] = tmp:32
                        tmp2 = 0
                        mem32[dst + ElfSegPlan.pad] = tmp2:32

                        vaddr = mem64[ph + elf.Elf64Phdr.p_vaddr]
                        if vaddr <u kbase then
                            goto .done
                        end
                        mem64[dst + ElfSegPlan.vaddr] = vaddr
                        tmp = mem64[ph + elf.Elf64Phdr.p_offset]
                        mem64[dst + ElfSegPlan.offset] = tmp
                        tmp2 = vaddr
                        tmp2 ~= tmp
                        tmp2 &= typ.PAGE_OFFSET_MASK
                        if tmp2 ~= 0 then
                            goto .done
                        end

                        tmp = mem64[ph + elf.Elf64Phdr.p_filesz]
                        tmp2 = mem64[ph + elf.Elf64Phdr.p_memsz]
                        if tmp >u tmp2 then
                            goto .done
                        end
                        mem64[dst + ElfSegPlan.filesz] = tmp
                        mem64[dst + ElfSegPlan.memsz] = tmp2

                        tmp2 = mem64[dst + ElfSegPlan.offset]
                        tmp += tmp2
                        if tmp <u tmp2 then
                            goto .done
                        end
                        if tmp >u elen then
                            goto .done
                        end

                        tmp:32 = mem32[dst + ElfSegPlan.flags]
                        if tmp:32 == 5 then
                            tmp = mem64[plan + ElfLoadPlan.entry_va]
                            if tmp >=u vaddr then
                                tmp2 = mem64[dst + ElfSegPlan.filesz]
                                tmp2 += vaddr
                                if tmp <u tmp2 then
                                    entry_ok = 1
                                end
                            end
                        end

                        tmp = vaddr
                        tmp -= kbase
                        tmp2 = mem64[dst + ElfSegPlan.memsz]
                        tmp += tmp2
                        if tmp >u max_end then
                            max_end = tmp
                        end

                        dst += ElfSegPlan.SIZE
                        scnt += 1
                    end
                    ph += elf.Elf64Phdr.SIZE
                    phnum -= 1
                until phnum == 0 // advise:ignore repeat-zero-test

                if scnt == 0 then
                    goto .done
                end
                if entry_ok == 0 then
                    goto .done
                end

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

            // Copy file-backed bytes, then zero trailing .bss [p_filesz .. p_memsz)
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
                    while n ~= 0 do
                        bval = mem8[src]
                        mem8[dst] = bval
                        src += 1
                        dst += 1
                        n -= 1
                    end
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
                            // Direct-mappable RAM kinds {1,3,6,7}: clip at 64 TiB, trim USABLE to 4 KiB
                            if kind:32 == bi.MEM_REGION_USABLE then
                                goto .clip_ram
                            end
                            if kind:32 == bi.MEM_REGION_ACPI_RECLAIM then
                                goto .clip_ram
                            end
                            if kind:32 == bi.MEM_REGION_BOOT_RECLAIM then
                                goto .clip_ram
                            end
                            if kind:32 == bi.MEM_REGION_KERNEL_IMAGE then
                                goto .clip_ram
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
                    // ebase < cbase: trim left to [ebase, cbase), and split right tail if eend > cend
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

    // boot_load_kernel(arg0=elf, arg1=elf_len, arg2=mmap, arg3=cnt, arg4=plan, arg5=min_pa)
    // Returns (ret0=new_mmap_cnt [0 on error], ret1=kernel_phys_base)
    align 4
    contract boot_load_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    boot_load_kernel:
        do
            let in_elf @ abi.arg0, in_len @ abi.arg1, in_mmap @ abi.arg2
            let in_cnt @ abi.arg3, in_plan @ abi.arg4, in_min @ abi.arg5
            let eptr @ abi.s0, mmap @ abi.s1, plan @ abi.s2, cnt @ abi.s3, kphys @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(min_pa: u64, ksize: u64), align 16
                eptr = in_elf
                mmap = in_mmap
                cnt = in_cnt
                plan = in_plan
                mem64[stack + frame.min_pa] = in_min

                a2 = elf.ELF_HOST_MACHINE
                a3 := plan
                invoke elf_inspect
                if r0 ~= 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                a3 = mem64[plan + ElfLoadPlan.kernel_size]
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
                a0 := eptr
                a1 := plan
                a2 := kphys
                invoke elf_load_segments

                a0 := mmap
                a1 := cnt
                a2 = 64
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
