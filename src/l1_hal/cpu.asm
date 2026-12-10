// src/l1_hal/cpu.asm — L1 HAL: BSP CpuLocal[MAX_CPUS], GDT/TSS/IST1..3, r15/x28 pin & G3 hardening
// Spec: docs/spec/03-memory-and-vmm.md §5, 04-arch-hal-traps-and-scheduling.md §1–§2

import "l0/errors.asm" as err
import "l0/trap_types.asm" as tt

region bss, nobits, align=64
    cpu_locals:       reserve u8[tt.MAX_CPUS * tt.CpuLocal.SIZE]
if_arch x86
    // 4-page private block matching AP layout: +0=TSS, +0x100=GDT, +0x140=GDTR, +0x1000..0x4000=IST1..3
    bsp_priv_block:   reserve u8[4 * 4096]
end
    cpu_smap_enabled: reserve u32
    cpu_smap_pad:     reserve u32
end

region text
if_arch x86
    // Architectural helper: far-reload CS=0x08 without touching caller frame
    align 4
    contract x64_reload_cs
        inputs    none
        outputs   none
        clobbers  abi.ret0, flags
        stack_max 16
        stack_net 0
        naked
    end
    x64_reload_cs:
        pop rax
        push 0x08
        push rax
        retfq
        pop rax
        ret
end

    // cpu_init_bsp(arg0=hw_id, arg1=kstack_top) — install higher-half GDT/TSS/IST, GS/TPIDR, & pinned cpu reg
    align 4
    contract cpu_init_bsp
        inputs    abi.arg0, abi.arg1
        outputs   cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    cpu_init_bsp:
        do
            let in_hw @ abi.arg0, in_kst @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, tmp @ abi.t0

            frame save abi.lr, align 16
                a2 := in_kst
                a1 := in_hw
                a0 = 0
                if_arch x86
                    lea @a3, [rel bsp_priv_block]
                elseif_arch aarch64
                    mov @a3, 0
                end
                invoke cpu_init_ap
                tmp = tt.CPU_FLAG_ONLINE
                mem32[cpu + tt.CpuLocal.online_flags] = tmp:32
            end
            ret
        end

if_arch x86
    // x64_smep_smap_mask() -> rcx = supported CR4 SMEP|SMAP bits, r10d = CPUID(7,0).EBX (0 if max leaf < 7)
    align 4
    contract x64_smep_smap_mask
        inputs    none
        outputs   abi.arg3, abi.t0
        clobbers  abi.ret0, abi.arg2, abi.arg3, abi.t0, flags
        stack_max 8
        stack_net 0
    end
    x64_smep_smap_mask:
        push rbx
        xor eax, eax
        cpuid
        cmp eax, 7
        jb .no_leaf7
        mov eax, 7
        xor ecx, ecx
        cpuid
        mov r10d, ebx
        pop rbx
        xor ecx, ecx
        test r10d, (1 << 7)
        jz .no_smep
        or rcx, (1 << 20)                               // CR4.SMEP
    .no_smep:
        test r10d, (1 << 20)
        jz .no_smap
        or rcx, (1 << 21)                               // CR4.SMAP
    .no_smap:
        ret
    .no_leaf7:
        pop rbx
        xor ecx, ecx
        xor r10d, r10d
        ret
end

    // cpu_has_smap() -> ret0=1 if x86_64 SMAP is supported and enabled in CR4.SMAP, else 0
    align 4
    contract cpu_has_smap
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    cpu_has_smap:
        do
            let r0 @ abi.ret0
            addr @r0, cpu_smap_enabled
            r0:32 = mem32[r0]
            ret
        end

    // cpu_enable_hardening() — enable G3 defenses: WP/NXE/SMEP/SMAP (x64) or SPAN=0/PAN/EL0VCTEN (a64)
    align 4
    contract cpu_enable_hardening
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    cpu_enable_hardening:
        do
            if_arch x86
                // Guard IA32_PAT write with CPUID(0).EAX >= 1 && CPUID(1).EDX[16] (PAT)
                push rbx
                xor eax, eax
                cpuid
                cmp eax, 1
                jb .skip_pat
                mov eax, 1
                cpuid
                test edx, (1 << 16)
                jz .skip_pat
                // Re-assert IA32_PAT: PAT0=WB(06), PAT1=WC(01), PAT2=UC(00)
                mov ecx, 0x277
                mov eax, 0x00000106
                mov edx, 0x00000106
                wrmsr
            .skip_pat:
                // Ensure CR0.WP (bit 16)
                mov rax, cr0
                or rax, 0x10000
                mov cr0, rax
                // Guard IA32_EFER.NXE (bit 11) with CPUID(0x80000001).EDX[20] (NX)
                mov eax, 0x80000000
                cpuid
                cmp eax, 0x80000001
                jb .skip_nxe
                mov eax, 0x80000001
                cpuid
                test edx, (1 << 20)
                jz .skip_nxe
                mov ecx, 0xc0000080
                rdmsr
                or eax, 0x800
                wrmsr
            .skip_nxe:
                pop rbx
                call x64_smep_smap_mask
                mov rax, cr4
                or rax, rcx
                mov cr4, rax
                cld
                lea rax, [rel cpu_smap_enabled]
                test r10d, (1 << 20)
                jz .no_clac
                mov dword [rax], 1
                clac
                jmp .smap_done
            .no_clac:
                mov dword [rax], 0
            .smap_done:
            elseif_arch aarch64
                // Clear SCTLR_EL1.SPAN (bit 23) so exceptions automatically assert PAN=1 on ARMv8.1+
                mrs x0, sctlr_el1
                bic x0, x0, (1 << 23)
                msr sctlr_el1, x0
                isb
                // Assert HW PAN iff ID_AA64MMFR1_EL1.PAN[23:20] != 0 (safe on ARMv8.0 Cortex-A72)
                mrs x0, id_aa64mmfr1_el1
                ubfx x0, x0, 20, 4
                cbz x0, .no_hw_pan
                msr pan, 1
                isb
            .no_hw_pan:
                // Enable CNTKCTL_EL1.EL0VCTEN (bit 1) for future SysPage CNTVCT_EL0 reads
                mrs x0, cntkctl_el1
                orr x0, x0, 2
                msr cntkctl_el1, x0
                isb
            end
            ret
        end

    // cpu_audit_hardening() -> ret0=OK(0) if G3 privilege defenses & pinned cpu are active, else ERR_INVAL
    align 4
    contract cpu_audit_hardening
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    cpu_audit_hardening:
        do
            let self_v @ abi.arg0, r0 @ abi.ret0
            self_v = mem64[cpu + tt.CpuLocal.self_va]
            if self_v ~= cpu then
                r0 = err.ERR_INVAL
                ret
            end
            if_arch x86
                // Verify CR0.WP, every supported CR4.SMEP/SMAP, supported EFER.NXE, and RFLAGS.AC == 0
                mov rax, cr0
                test rax, 0x10000
                jz .audit_fail
                call x64_smep_smap_mask
                mov rax, cr4
                and rax, rcx
                cmp rax, rcx
                jne .audit_fail
                // Only require EFER.NXE if CPUID(0x80000001).EDX[20] reports hardware NX support
                push rbx
                mov eax, 0x80000000
                cpuid
                cmp eax, 0x80000001
                jb .audit_nxe_ok
                mov eax, 0x80000001
                cpuid
                test edx, (1 << 20)
                jz .audit_nxe_ok
                pop rbx
                mov ecx, 0xc0000080
                rdmsr
                test eax, 0x800
                jz .audit_fail
                jmp .audit_ac
            .audit_nxe_ok:
                pop rbx
            .audit_ac:
                call cpu_read_ac_flag
                test eax, eax
                jnz .audit_fail
                xor eax, eax
                jmp .audit_done
            .audit_fail:
                mov rax, err.ERR_INVAL
            .audit_done:
            elseif_arch aarch64
                // Verify TPIDR_EL1 == x28, SCTLR_EL1.SPAN == 0, and PAN == 1 when supported
                mrs x1, tpidr_el1
                cmp x1, x28
                b.ne .a64_fail
                mrs x1, sctlr_el1
                tst x1, (1 << 23)
                b.ne .a64_fail
                mrs x1, id_aa64mmfr1_el1
                ubfx x1, x1, 20, 4
                cbz x1, .a64_ok
                mrs x1, pan
                tst x1, (1 << 22)
                b.eq .a64_fail
            .a64_ok:
                mov x0, 0
                b .a64_done
            .a64_fail:
                mov x0, err.ERR_INVAL
            .a64_done:
            end
            ret
        end

    // cpu_get_table() -> ret0=&cpu_locals[0]
    align 4
    contract cpu_get_table
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    cpu_get_table:
        do
            let r0 @ abi.ret0
            addr @r0, cpu_locals
            ret
        end

    // cpu_get_local(arg0=cpu_id) -> ret0=&cpu_locals[cpu_id] (or 0 if cpu_id >= MAX_CPUS)
    align 4
    contract cpu_get_local
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    cpu_get_local:
        do
            let cid @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if cid >=u tt.MAX_CPUS then
                r0 = 0
                ret
            end
            t0 = cid
            t0 <<= 8                                // * CpuLocal.SIZE (256)
            addr @r0, cpu_locals
            r0 += t0
            ret
        end

    // cpu_init_ap(arg0=cpu_id, arg1=hw_id, arg2=kstack_top, arg3=ap_priv_va) -> outputs cpu
    // x86_64: ap_priv_va = 4-page private block (+0=TSS, +0x100=GDT, +0x140=GDTR, +0x1000..0x4000=IST1..3).
    // aarch64: ap_priv_va = matched GICR redistributor VA for this AP.
    align 4
    contract cpu_init_ap
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    cpu_init_ap:
        do
            let in_cid @ abi.arg0, in_hw @ abi.arg1, in_kst @ abi.arg2, in_priv @ abi.arg3
            let base @ abi.arg4, t0 @ abi.t0, t1 @ abi.t1

            if in_cid >=u tt.MAX_CPUS then
                if_arch x86
                    xor r15d, r15d // advise:ignore pin-clobber
                elseif_arch aarch64
                    mov x28, 0 // advise:ignore pin-clobber
                end
                ret
            end

            // Compute &CpuLocal[cpu_id] and zero all 256 bytes
            t0 = in_cid
            t0 <<= 8
            addr @base, cpu_locals
            base += t0
            t0 = 0
            t1 = 0
            while t0 <u tt.CpuLocal.SIZE do
                mem64[base + t0] = t1
                t0 += 8
            end

            mem64[base + tt.CpuLocal.self_va] = base
            mem64[base + tt.CpuLocal.kstack_top] = in_kst
            mem32[base + tt.CpuLocal.cpu_id] = in_cid:32
            mem32[base + tt.CpuLocal.hw_id] = in_hw:32

            if_arch x86
                // Zero 104-byte per-AP TSS at ap_priv_va + 0 and wire rsp0 + distinct IST1..IST3
                // Note: @in_priv is rcx on sysv_x64 — save it to r11 before `mov ecx, 13; rep stosq`!
                mov r11, @in_priv
                mov rdi, r11
                xor eax, eax
                mov ecx, 13
                rep stosq
                mov qword [r11 + 4], @in_kst                // rsp0
                lea rax, [r11 + 0x2000]
                mov qword [r11 + 36], rax                   // ist1 (#DF top)
                lea rax, [r11 + 0x3000]
                mov qword [r11 + 44], rax                   // ist2 (NMI top)
                lea rax, [r11 + 0x4000]
                mov qword [r11 + 52], rax                   // ist3 (#MC top)
                mov word [r11 + 102], 104
                mov qword [@base + tt.CpuLocal.arch_tss_or_gicr], r11
                lea rax, [r11 + 0x1000]
                mov qword [@base + tt.CpuLocal.arch_ist_stack], rax

                // Populate per-AP GDT at ap_priv_va + 0x100
                lea rdi, [r11 + 0x100]
                xor eax, eax
                mov qword [rdi + 0x00], rax
                mov rax, 0x00af9b000000ffff                 // 0x08: kcode64
                mov qword [rdi + 0x08], rax
                mov rax, 0x00cf93000000ffff                 // 0x10: kdata64
                mov qword [rdi + 0x10], rax
                mov rax, 0x00cff3000000ffff                 // 0x18: udata64
                mov qword [rdi + 0x18], rax
                mov rax, 0x00affb000000ffff                 // 0x20: ucode64
                mov qword [rdi + 0x20], rax

                // Available 64-bit TSS descriptor at +0x28 pointing to r11
                mov rax, r11
                mov rcx, rax
                and rcx, 0xffffff
                shl rcx, 16
                or rcx, 103
                mov r10, 0x0000890000000000
                or rcx, r10
                mov r10, rax
                shr r10, 24
                and r10, 0xff
                shl r10, 56
                or rcx, r10
                mov qword [rdi + 0x28], rcx
                mov r10, rax
                shr r10, 32
                mov qword [rdi + 0x30], r10

                // Load per-AP GDTR at ap_priv_va + 0x140
                lea rax, [r11 + 0x140]
                mov word [rax], 55
                mov qword [rax + 2], rdi
                lgdt [rax]

                call x64_reload_cs
                mov eax, 0x10
                mov ds, ax
                mov es, ax
                mov ss, ax
                xor eax, eax
                mov fs, ax
                mov gs, ax
                mov ax, 0x28
                ltr ax

                // Program IA32_GS_BASE = &CpuLocal[cpu_id], IA32_KERNEL_GS_BASE = 0, pin r15
                mov rax, @base
                mov rdx, rax
                shr rdx, 32
                mov ecx, 0xc0000101
                wrmsr
                xor eax, eax
                xor edx, edx
                mov ecx, 0xc0000102
                wrmsr
                mov r15, @base // advise:ignore pin-clobber
            elseif_arch aarch64
                str @in_priv, [@base, tt.CpuLocal.arch_tss_or_gicr]
                msr tpidr_el1, @base
                isb
                mov x28, @base // advise:ignore pin-clobber
            end
            ret
        end

    // cpu_torture_clobber_under_irq(arg0=target_irqs, arg1=poison_val, cpu) -> ret0=OK(0) or ERR_INVAL/ERR_TIMED_OUT
    // Deliberately poisons pinned r15/x28 while IRQs + IPIs fire on this CPU, proving:
    //   1. IDT / VBAR_EL1 entry stubs unconditionally reload CpuLocal from [gs:0] / tpidr_el1
    //   2. ISRs increment this CPU's CpuLocal.irq_count without faulting on the poisoned register
    //   3. iretq / eret preserves the interrupted register verbatim (still == poison_val on return)
    align 4
    contract cpu_torture_clobber_under_irq
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    cpu_torture_clobber_under_irq:
        do
            if_arch x86
                push rbx
                mov rbx, r15                                // save real CpuLocal*
                mov r8, qword [rbx + tt.CpuLocal.irq_count]
                add r8, rdi                                 // target irq_count
                mov r9, 40000000                            // bounded spin watchdog
                mov r15, rsi // advise:ignore pin-clobber   // POISON pinned register!
            .x64_tort_loop:
                cmp r15, rsi
                jne .x64_corrupt
                mov rax, qword [rbx + tt.CpuLocal.irq_count]
                cmp rax, r8
                jae .x64_ok
                pause
                dec r9
                jnz .x64_tort_loop
                mov rax, err.ERR_TIMED_OUT
                jmp .x64_ret
            .x64_corrupt:
                mov rax, err.ERR_INVAL
                jmp .x64_ret
            .x64_ok:
                xor eax, eax
            .x64_ret:
                mov r15, rbx // advise:ignore pin-clobber
                pop rbx
                ret
            elseif_arch aarch64
                stp x19, x30, [sp, -16]!
                mov x19, x28                                // save real CpuLocal*
                ldr x2, [x19, tt.CpuLocal.irq_count]
                add x2, x2, x0                              // target irq_count
                movz x3, 0x5800
                movk x3, 0x0262, lsl 16                     // 40,000,000 spin watchdog
                mov x28, x1 // advise:ignore pin-clobber    // POISON pinned register!
            .a64_tort_loop:
                cmp x28, x1
                b.ne .a64_corrupt
                ldr x9, [x19, tt.CpuLocal.irq_count]
                cmp x9, x2
                b.hs .a64_ok
                yield
                subs x3, x3, 1
                b.ne .a64_tort_loop
                mov x0, err.ERR_TIMED_OUT
                b .a64_ret
            .a64_corrupt:
                mov x0, err.ERR_INVAL
                b .a64_ret
            .a64_ok:
                mov x0, 0
            .a64_ret:
                mov x28, x19 // advise:ignore pin-clobber
                ldp x19, x30, [sp], 16
                ret
            end
        end

    // cpu_set_kstack_top(arg0=top_va) — update cpu.kstack_top & TSS.rsp0
    align 4
    contract cpu_set_kstack_top
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg1, flags
        stack_max 0
        stack_net 0
    end
    cpu_set_kstack_top:
        do
            let top @ abi.arg0, tss @ abi.arg1
            mem64[cpu + tt.CpuLocal.kstack_top] = top
            if_arch x86
                mov @tss, qword [@cpu + tt.CpuLocal.arch_tss_or_gicr]
                mov qword [@tss + 4], @top
            elseif_arch aarch64
            end
            ret
        end

    // cpu_read_ac_flag() -> ret0=1 if x86 RFLAGS.AC is set else 0 (always 0 on aarch64)
    align 4
    contract cpu_read_ac_flag
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 8
        stack_net 0
    end
    cpu_read_ac_flag:
        do
            if_arch x86
                pushfq
                pop rax
                shr rax, 18
                and eax, 1
            elseif_arch aarch64
                mov x0, 0
            end
            ret
        end

    // irq_disable() / irq_enable()
    align 4
    contract irq_disable
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    irq_disable:
        do
            if_arch x86
                cli
            elseif_arch aarch64
                msr daifset, 2
            end
            ret
        end

    align 4
    contract irq_enable
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    irq_enable:
        do
            if_arch x86
                sti
            elseif_arch aarch64
                msr daifclr, 2
            end
            ret
        end
end
