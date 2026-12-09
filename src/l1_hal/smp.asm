// src/l1_hal/smp.asm — L1 HAL: ACPI MADT & FDT /cpus Discovery, AP Trampolines & PSCI CPU_ON
// Spec: docs/spec/02-boot-and-platform.md §4, 04-arch-hal-traps-and-scheduling.md §1–§2
// Pure L1 leaf: imports only L0 + std/atomic.asm (strict acyclic DAG).

import "std/mem.asm" as mem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt

AP_TRAMP_PA_X64 = 0x8000
AP_MBOX_PA_X64  = 0x8200
AP_SIPI_VEC_X64 = 0x08

region rodata, align=16
if_arch x86
ap_tramp16_blob:
    incbin "ap_tramp16_x64.bin"
ap_tramp16_blob_end:
end
end

region text
    // smp_copy_x64_trampoline(arg0=dst_va) — copy 16->32->64 AP trampoline to HHDM + 0x8000 (no-op on arm64)
    align 4
    contract smp_copy_x64_trampoline
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    smp_copy_x64_trampoline:
        do
            if_arch x86
                lea rsi, [rel ap_tramp16_blob]
                mov rdx, ap_tramp16_blob_end - ap_tramp16_blob
                jmp mem.copy
            elseif_arch aarch64
                ret
            end
        end

    // smp_acpi_cksum(arg0=ptr, arg1=len) -> ret0=byte_sum & 0xff (0 if valid)
    align 4
    contract smp_acpi_cksum
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    smp_acpi_cksum:
        do
            let ptr @ abi.arg0, len @ abi.arg1, i @ abi.arg2
            let sum @ abi.t1, b @ abi.t0, r0 @ abi.ret0
            i = 0
            sum = 0
            while i <u len do
                b = mem8[ptr + i]
                sum += b
                i += 1
            end
            sum &= 0xff
            r0 := sum
            ret
        end

    // smp_parse_rsdp(arg0=rsdp_va) -> (ret0=sdt_pa [0 on err], ret1=is_xsdt [1=XSDT, 0=RSDT])
    // Validates "RSD PTR " signature and ACPI v1 (20B) + v2 (36B) checksums.
    align 4
    contract smp_parse_rsdp
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    smp_parse_rsdp:
        do
            let in_rsdp @ abi.arg0, rsdp @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, rev @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                rsdp = in_rsdp
                // Check 8-byte signature "RSD PTR " (0x2052545020445352 LE)
                t0 = mem64[rsdp]
                movi @t1, 0x2052545020445352
                if t0 ~= t1 then
                    goto .bad
                end
                a0 := rsdp
                a1 = 20
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    goto .bad
                end

                rev = mem8[rsdp + 15]
                if rev >=u 2 then
                    t1 = mem64[rsdp + 24]               // xsdt_address
                    if t1 ~= 0 then
                        a0 := rsdp
                        a1 = 36
                        invoke smp_acpi_cksum
                        if r0 == 0 then
                            r0 = mem64[rsdp + 24]
                            r1 = 1
                            goto .done
                        end
                    end
                end
                // Fallback: 32-bit RSDT at +16
                r0:32 = mem32[rsdp + 16]
                r1 = 0
                goto .done
            .bad:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // smp_sdt_entry_count(arg0=sdt_va, arg1=is_xsdt) -> ret0=entry_count (0 on invalid header/checksum)
    align 4
    contract smp_sdt_entry_count
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    smp_sdt_entry_count:
        do
            let in_sdt @ abi.arg0, in_x @ abi.arg1
            let len @ abi.s0, is_x @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                is_x = in_x
                len:32 = mem32[in_sdt + 4]
                movi @t0, 65536
                if len <u 36 then
                    r0 = 0
                    goto .done
                end
                if len >u t0 then
                    r0 = 0
                    goto .done
                end
                a1 := len
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    r0 = 0
                    goto .done
                end
                len -= 36
                if is_x ~= 0 then
                    len >>= 3
                else
                    len >>= 2
                end
                r0 := len
            .done:
            end
            ret
        end

    // smp_sdt_get_entry(arg0=sdt_va, arg1=is_xsdt, arg2=idx) -> ret0=child_sdt_pa
    align 4
    contract smp_sdt_get_entry
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    smp_sdt_get_entry:
        do
            let sdt @ abi.arg0, is_x @ abi.arg1, idx @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            t0 = sdt
            t0 += 36
            if is_x ~= 0 then
                idx <<= 3
                r0 = mem64[t0 + idx]
            else
                idx <<= 2
                r0:32 = mem32[t0 + idx]
            end
            ret
        end

    // smp_parse_madt(arg0=madt_va, arg1=bsp_hw_id, arg2=out_hw_ids, arg3=max_aps) -> ret0=ap_count
    // Validates "APIC" signature + checksum, extracts enabled secondary CPUs:
    //   - x86_64: Type 0 (LAPIC, flags bit 0 Enabled)
    //   - aarch64: Type 0x0B (GICC, flags bit 0 Enabled, 64-bit MPIDR at +68)
    align 4
    contract smp_parse_madt
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    smp_parse_madt:
        do
            let in_madt @ abi.arg0, in_bsp @ abi.arg1, in_out @ abi.arg2, in_max @ abi.arg3
            let madt @ abi.s0, bsp @ abi.s1, out @ abi.s2, maxn @ abi.s3
            let off @ abi.arg0, mlen @ abi.arg1, cnt @ abi.arg2, rtype @ abi.arg3
            let rlen @ abi.arg4, hwid @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                madt = in_madt
                bsp = in_bsp
                out = in_out
                maxn = in_max

                // Signature must be "APIC" (0x43495041 LE), length >= 44
                t0:32 = mem32[madt]
                movi @t1, 0x43495041
                if t0:32 ~= t1:32 then
                    r0 = 0
                    goto .done
                end
                mlen:32 = mem32[madt + 4]
                if mlen <u 44 then
                    r0 = 0
                    goto .done
                end
                movi @t0, 65536
                if mlen >u t0 then
                    r0 = 0
                    goto .done
                end
                // Verify ACPI checksum
                off := madt
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    r0 = 0
                    goto .done
                end
                mlen:32 = mem32[madt + 4]

                cnt = 0
                off = 44
                while off <u mlen do
                    t0 = off
                    t0 += 2
                    if t0 >u mlen then
                        break
                    end
                    t0 = madt
                    t0 += off
                    rtype = mem8[t0]
                    rlen = mem8[t0 + 1]
                    if rlen <u 2 then
                        break
                    end
                    t0 = off
                    t0 += rlen
                    if t0 >u mlen then
                        break
                    end

                    if_arch x86
                        cmp @rtype, 0                       // Type 0 = Processor Local APIC
                        jne .chk_x2apic
                        cmp @rlen, 8
                        jb .next_rec
                        mov @t0:32, dword [@madt + @off + 4]
                        test @t0:32, 3                      // Enabled (bit 0) or Online Capable (bit 1)
                        jz .next_rec
                        movzx @hwid:32, byte [@madt + @off + 3]
                        jmp .rec_x64_cpu
                    .chk_x2apic:
                        cmp @rtype, 9                       // Type 9 = Processor Local x2APIC
                        jne .next_rec
                        cmp @rlen, 16
                        jb .next_rec
                        mov @t0:32, dword [@madt + @off + 8]
                        test @t0:32, 3                      // Enabled (bit 0) or Online Capable (bit 1)
                        jz .next_rec
                        mov @hwid:32, dword [@madt + @off + 4]
                    .rec_x64_cpu:
                        cmp @hwid, @bsp
                        je .next_rec
                        cmp @cnt, @maxn
                        jae .next_rec
                        mov qword [@out + @cnt * 8], @hwid
                        inc @cnt
                    .next_rec:
                    elseif_arch aarch64
                        cmp @rtype, 0x0b                    // Type 0x0B = GICC
                        b.ne .next_rec
                        cmp @rlen, 76
                        b.lo .next_rec
                        add @t1, @madt, @off
                        ldr @t0:32, [@t1, 12]
                        tst @t0:32, 1                       // Enabled (bit 0)
                        b.ne .gicc_ok
                        tst @t0:32, 8                       // Online Capable (bit 3)
                        b.eq .next_rec
                    .gicc_ok:
                        ldr @hwid, [@t1, 68]                // MPIDR at +68
                        movz @t0, 0xffff
                        movk @t0, 0x00ff, lsl 16
                        movk @t0, 0xff00, lsl 32
                        and @hwid, @hwid, @t0
                        cmp @hwid, @bsp
                        b.eq .next_rec
                        cmp @cnt, @maxn
                        b.hs .next_rec
                        str @hwid, [@out, @cnt, lsl 3]
                        add @cnt, @cnt, 1
                    .next_rec:
                    end
                    off += rlen
                end
                r0 := cnt
            .done:
            end
            ret
        end

    // smp_parse_fdt_cpus(arg0=dtb_va, arg1=bsp_hw_id, arg2=out_hw_ids, arg3=max_aps) -> ret0=ap_count
    // Minimal read-only big-endian FDT /cpus/cpu@* reg scanner for aarch64 direct-boot SMP discovery.
    align 4
    contract smp_parse_fdt_cpus
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    smp_parse_fdt_cpus:
        do
            if_arch x86
                xor eax, eax
                ret
            elseif_arch aarch64
                stp x19, x20, [sp, -80]!
                stp x21, x22, [sp, 16]
                stp x23, x24, [sp, 32]
                stp x25, x26, [sp, 48]
                str x30, [sp, 64]
                mov x19, x0                                 // dtb_va
                mov x20, x1                                 // bsp_hw_id
                mov x21, x2                                 // out_hw_ids
                mov x22, x3                                 // max_aps
                mov x23, 0                                  // count
                mov x26, 0                                  // pending cpu reg
                cbz x19, .fdt_ret
                ldr w9, [x19, 0]
                rev w9, w9
                movz w10, 0xfeed
                movk w10, 0xd00d, lsl 16
                cmp w9, w10
                b.ne .fdt_ret
                ldr w24, [x19, 8]
                rev w24, w24
                add x24, x19, x24                           // struct_ptr
                ldr w25, [x19, 12]
                rev w25, w25
                add x25, x19, x25                           // strings_ptr
                mov x4, 0                                   // depth
                mov x5, 0                                   // bits[1:0]: 1=/cpus 2=/cpus/cpu@; bit2=has_reg; bit3=disabled
            .fdt_tok:
                ldr w9, [x24], 4
                rev w9, w9
                cmp w9, 9                                   // FDT_END
                b.eq .fdt_ret
                cmp w9, 4                                   // FDT_NOP
                b.eq .fdt_tok
                cmp w9, 2                                   // FDT_END_NODE
                b.ne .fdt_chk_bn
                sub x4, x4, 1
                cmp x4, 2
                b.ne .fdt_chk_d1
                and x9, x5, 3
                cmp x9, 2
                b.ne .fdt_tok
                // Emit pending CPU iff has_reg(bit2) && !disabled(bit3)
                tst x5, 4
                b.eq .fdt_end_cpu
                tst x5, 8
                b.ne .fdt_end_cpu
                cmp x26, x20
                b.eq .fdt_end_cpu
                cmp x23, x22
                b.hs .fdt_end_cpu
                str x26, [x21, x23, lsl 3]
                add x23, x23, 1
            .fdt_end_cpu:
                mov x5, 1
                b .fdt_tok
            .fdt_chk_d1:
                cmp x4, 1
                b.hi .fdt_tok
                mov x5, 0
                b .fdt_tok
            .fdt_chk_bn:
                cmp w9, 1                                   // FDT_BEGIN_NODE
                b.ne .fdt_chk_pr
                add x4, x4, 1
                cmp x4, 2
                b.ne .fdt_chk_d3
                ldr w10, [x24, 0]                           // "cpus" LE = 0x73757063
                movz w9, 0x7063
                movk w9, 0x7375, lsl 16
                cmp w10, w9
                b.ne .fdt_skip_n
                ldrb w10, [x24, 4]
                cbnz w10, .fdt_skip_n
                mov x5, 1
                b .fdt_skip_n
            .fdt_chk_d3:
                cmp x4, 3
                b.ne .fdt_skip_n
                cmp x5, 1
                b.ne .fdt_skip_n
                ldr w10, [x24, 0]                           // "cpu@" LE = 0x40757063
                movz w9, 0x7063
                movk w9, 0x4075, lsl 16
                cmp w10, w9
                b.ne .fdt_skip_n
                mov x5, 2
                mov x26, 0
            .fdt_skip_n:
                ldrb w10, [x24], 1
                cbnz w10, .fdt_skip_n
                add x24, x24, 3
                and x24, x24, -4
                b .fdt_tok
            .fdt_chk_pr:
                cmp w9, 3                                   // FDT_PROP
                b.ne .fdt_ret
                ldr w10, [x24], 4
                rev w10, w10                                // len
                ldr w9, [x24], 4
                rev w9, w9                                  // nameoff
                add x2, x25, x9
                mov x3, x24
                add x9, x10, 3
                and x9, x9, -4
                add x24, x24, x9
                and x9, x5, 3
                cmp x9, 2
                b.ne .fdt_tok
                // Match property name == "reg\0" (0x00676572 LE)
                ldr w1, [x2, 0]
                movz w9, 0x6572
                movk w9, 0x0067, lsl 16
                cmp w1, w9
                b.ne .fdt_chk_status
                cmp w10, 8
                b.eq .fdt_u64
                cmp w10, 4
                b.ne .fdt_tok
                ldr w0, [x3, 0]
                rev w0, w0
                b .fdt_rec_cpu
            .fdt_u64:
                ldr w0, [x3, 0]
                rev w0, w0
                ldr w1, [x3, 4]
                rev w1, w1
                orr x0, x1, x0, lsl 32
            .fdt_rec_cpu:
                mov x26, x0
                orr x5, x5, 4
                b .fdt_tok
            .fdt_chk_status:
                // Match property name == "status\0" ("stat" LE = 0x74617473, "us\0")
                movz w9, 0x7473
                movk w9, 0x7461, lsl 16
                cmp w1, w9
                b.ne .fdt_tok
                ldrb w9, [x2, 4]
                cmp w9, 'u'
                b.ne .fdt_tok
                ldrb w9, [x2, 5]
                cmp w9, 's'
                b.ne .fdt_tok
                ldrb w9, [x2, 6]
                cbnz w9, .fdt_tok
                // status property present: must start with "ok" ('o', 'k') to remain enabled
                cmp w10, 2
                b.lo .fdt_mark_dis
                ldrb w9, [x3, 0]
                cmp w9, 'o'
                b.ne .fdt_mark_dis
                ldrb w9, [x3, 1]
                cmp w9, 'k'
                b.eq .fdt_tok
            .fdt_mark_dis:
                orr x5, x5, 8
                b .fdt_tok
            .fdt_ret:
                mov x0, x23
                ldr x30, [sp, 64]
                ldp x25, x26, [sp, 48]
                ldp x23, x24, [sp, 32]
                ldp x21, x22, [sp, 16]
                ldp x19, x20, [sp], 80
                ret
            end
        end

    // smp_a64_clean_poc(arg0=va, arg1=len) — clean D-cache to PoC for MMU-off aarch64 AP boot (no-op on x64)
    align 4
    contract smp_a64_clean_poc
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, flags
        stack_max 0
        stack_net 0
    end
    smp_a64_clean_poc:
        do
            if_arch x86
            elseif_arch aarch64
                add x1, x0, x1
                and x0, x0, -64
            .cl_loop:
                cmp x0, x1
                b.hs .cl_done
                dc cvac, x0
                add x0, x0, 64
                b .cl_loop
            .cl_done:
                dsb sy
                isb
            end
            ret
        end

    // smp_psci_cpu_on(arg0=mpidr, arg1=entry_pa, arg2=ctx_pa, arg3=use_hvc) -> ret0=psci_status
    align 4
    contract smp_psci_cpu_on
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    smp_psci_cpu_on:
        do
            if_arch x86
                xor eax, eax
            elseif_arch aarch64
                mov x9, x3
                mov x3, x2                                  // context_id = ap_boot_info_pa
                mov x2, x1                                  // entry_pa
                mov x1, x0                                  // target_mpidr
                movz x0, 0x0003
                movk x0, 0xc400, lsl 16                     // PSCI_CPU_ON (SMC64/HVC64)
                cbnz x9, .do_hvc
                smc 0
                ret
            .do_hvc:
                hvc 0
            end
            ret
        end

    // smp_a64_disable_ttbr0() — set TCR_EL1.EPD0=1 and flush TLB on aarch64 AP after entering higher half
    align 4
    contract smp_a64_disable_ttbr0
        inputs    none
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    smp_a64_disable_ttbr0:
        do
            if_arch x86
            elseif_arch aarch64
                mrs x9, tcr_el1
                orr x9, x9, (1 << 7)
                msr tcr_el1, x9
                isb
                tlbi vmalle1
                dsb nsh
                isb
            end
            ret
        end

    // smp_a64_tramp_va() -> ret0=ap_trampoline_a64 VA (0 on x64)
    align 4
    contract smp_a64_tramp_va
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    smp_a64_tramp_va:
        do
            if_arch x86
                xor eax, eax
            elseif_arch aarch64
                adrp x0, ap_trampoline_a64
                add x0, x0, (ap_trampoline_a64 & 0xfff)
            end
            ret
        end

if_arch aarch64
    // Physical AP entry called by PSCI CPU_ON with MMU OFF and x0 = ap_boot_info_pa
    align 16
    ap_trampoline_a64:
        msr daifset, 0xf
        mov x19, x0                                         // preserve ap_boot_info_pa
        mrs x1, currentel
        ubfx x1, x1, 2, 2
        cmp x1, 2
        b.ne .ap_el1
        mov x1, 0x80000000
        msr hcr_el2, x1
        mov x1, 3
        msr cnthctl_el2, x1
        msr cntvoff_el2, xzr
        msr cptr_el2, xzr
        movz x1, 0x0800
        movk x1, 0x30d0, lsl 16
        msr sctlr_el1, x1
        mov x1, 0x3c5
        msr spsr_el2, x1
        adr x1, .ap_el1
        msr elr_el2, x1
        isb
        eret
    .ap_el1:
        msr cpacr_el1, xzr
        isb
        movz x10, 0x44ff
        msr mair_el1, x10
        mrs x10, id_aa64mmfr0_el1
        and x11, x10, 0xf
        cmp x11, 5
        b.ls .ap_ips_ok
        mov x11, 5
    .ap_ips_ok:
        lsl x11, x11, 32
        ubfx x12, x10, 4, 4
        cmp x12, 2
        b.ne .ap_asid8
        orr x11, x11, (1 << 36)
    .ap_asid8:
        movz x12, 0x3510
        movk x12, 0xb510, lsl 16
        orr x11, x11, x12
        msr tcr_el1, x11
        ldr x10, [x19, lt.ApBootInfo.root_lo_pa]
        msr ttbr0_el1, x10
        ldr x10, [x19, lt.ApBootInfo.root_hi_pa]
        msr ttbr1_el1, x10
        dsb ishst
        ic iallu
        tlbi vmalle1
        dsb nsh
        isb
        ldr x0, [x19, lt.ApBootInfo.cpu_id]
        ldr x1, [x19, lt.ApBootInfo.kstack_top]
        ldr x2, [x19, lt.ApBootInfo.entry_va]
        mrs x3, sctlr_el1
        orr x3, x3, 1
        orr x3, x3, (1 << 2)
        orr x3, x3, (1 << 12)
        msr sctlr_el1, x3
        isb
        mov sp, x1
        br x2
end
end
