// src/l1_hal/timer.asm — L1 HAL: LAPIC+HPET (x86_64) & GICv3+CNTV Generic Timer (aarch64)
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §2, 09-bringup-milestones-and-verification.md §3

import "l0/errors.asm" as err
import "l0/trap_types.asm" as tt

if_arch x86
    bits 64
end

Q35_HPET_PA     = 0xfed00000
VIRT_GICD_PA    = 0x08000000
VIRT_GICR_PA    = 0x080a0000

region bss, nobits, align=16
    timer_ctrl_va:      reserve u64             // LAPIC VA (x64) or GICD VA (a64)
    timer_aux_va:       reserve u64             // HPET VA (x64) or GICR VA (a64)
    timer_ticks_per_ms: reserve u64             // Calibrated LAPIC ticks/ms (x64) or CNTFRQ/1000 (a64)
    hpet_ns_per_tick:   reserve u64             // HPET ns/tick (x64)
end

region text
    // timer_hw_addrs() -> (ret0=ctrl_pa, ret1=aux_pa)
    // Returns physical MMIO bases for L5 to map via vmm_map_mmio(MEM_ATTR_UC) before calling timer_init.
    align 4
    contract timer_hw_addrs
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg3, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    timer_hw_addrs:
        do
            if_arch x86
                mov ecx, 0x1b                           // IA32_APIC_BASE
                rdmsr
                shl rdx, 32
                or rax, rdx
                mov r10, 0x000ffffffffff000
                and rax, r10                            // ret0 = LAPIC PA
                mov edx, Q35_HPET_PA                    // ret1 = HPET PA
            elseif_arch aarch64
                mov x0, VIRT_GICD_PA                    // ret0 = GICD PA
                mov x1, VIRT_GICR_PA                    // ret1 = GICR PA
            end
            ret
        end

    // timer_init(arg0=ctrl_va, arg1=aux_va) -> ret0=OK(0) or ERR_IO
    align 4
    contract timer_init
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    timer_init:
        do
            let ctrl @ abi.arg0, aux @ abi.arg1, p @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            addr @p, timer_ctrl_va
            mem64[p] = ctrl
            addr @p, timer_aux_va
            mem64[p] = aux

            if_arch x86
                // 1. Mask legacy 8259 PIC completely so no spurious legacy IRQs fire
                mov al, 0xff
                out 0xa1, al
                out 0x21, al

                // 2. Enable LAPIC SVR (bit 8 = APIC enable, spurious vector = 255) & clear TPR
                mov dword [@ctrl + 0x80], 0             // TPR = 0
                mov dword [@ctrl + 0xf0], 0x1ff         // SVR = 0x100 | 0xff

                // 3. Read HPET GCAP_ID period (fs/tick in bits 63..32) and enable main counter
                mov rax, qword [@aux + 0x00]
                shr rax, 32
                test rax, rax
                jz .x64_err
                // ns_per_tick = period_fs / 1_000_000 (exact 10 ns on QEMU Q35)
                xor edx, edx
                mov rcx, 1000000
                div rcx
                test rax, rax
                jnz .ns_ok
                mov eax, 1
            .ns_ok:
                lea @p, [rel hpet_ns_per_tick]
                mov qword [@p], rax
                mov r10, rax                            // r10 = ns_per_tick

                // Enable HPET main counter (GEN_CONF bit 0)
                mov rax, qword [@aux + 0x10]
                or rax, 1
                mov qword [@aux + 0x10], rax

                // 4. Calibrate LAPIC timer (DIV=16, LVT masked) over 5 ms (5_000_000 ns) on HPET
                mov dword [@ctrl + 0x3e0], 0x3          // DIV = 16
                mov dword [@ctrl + 0x320], 0x10000      // LVT_TIMER masked
                mov r8, qword [@aux + 0xf0]             // hpet start
                mov eax, 5000000
                xor edx, edx
                div r10                                 // rax = hpet ticks for 5 ms
                add r8, rax                             // r8 = target hpet count
                mov dword [@ctrl + 0x380], 0xffffffff   // start LAPIC countdown
            .cal_wait:
                mov rax, qword [@aux + 0xf0]
                cmp rax, r8
                jb .cal_wait
                mov eax, dword [@ctrl + 0x390]          // LAPIC current count
                mov dword [@ctrl + 0x380], 0            // stop countdown
                mov ecx, 0xffffffff
                sub ecx, eax                            // elapsed LAPIC ticks in 5 ms
                mov eax, ecx
                xor edx, edx
                mov ecx, 5
                div rcx                                 // ticks_per_ms
                test rax, rax
                jnz .cal_ok
                mov eax, 1000
            .cal_ok:
                lea @p, [rel timer_ticks_per_ms]
                mov qword [@p], rax

                // Arm LVT_TIMER in one-shot mode on VEC_TIMER_X64 (32), unmasked
                mov dword [@ctrl + 0x320], tt.VEC_TIMER_X64
                xor eax, eax
                jmp .x64_done
            .x64_err:
                mov rax, err.ERR_IO
            .x64_done:
            elseif_arch aarch64
                // 1. Enable GICD (ARE_NS | EnableGrp1NS)
                mov w9, 0x12
                str w9, [@ctrl, 0]
                dmb oshst

                // 2. Wake BSP GICR (clear ProcessorSleep bit 1, wait ChildrenAsleep bit 2 == 0)
                ldr w9, [@aux, 0x14]
                bic w9, w9, 2
                str w9, [@aux, 0x14]
                dmb oshst
            .wake_gicr:
                ldr w9, [@aux, 0x14]
                dmb oshld
                tst w9, 4
                b.ne .wake_gicr

                // 3. Configure PPI 27 on SGI_base (gicr_va + 0x10000): Group 1 NS & Enable
                add x10, @aux, 0x10000
                ldr w9, [x10, 0x80]
                orr w9, w9, (1 << tt.PPI_VTIMER_A64)
                str w9, [x10, 0x80]                     // GICR_IGROUPR0
                mov w9, (1 << tt.PPI_VTIMER_A64)
                str w9, [x10, 0x100]                    // GICR_ISENABLER0
                dmb oshst

                // 4. Enable GICv3 CPU interface (named sysregs from kyogre #32)
                mov x9, 1
                msr icc_sre_el1, x9
                isb
                mov x9, 0xff
                msr icc_pmr_el1, x9
                msr icc_bpr1_el1, xzr
                mov x9, 1
                msr icc_igrpen1_el1, x9
                isb

                // 5. Mask virtual timer initially & cache ticks_per_ms = CNTFRQ_EL0 / 1000
                mov x9, 3
                msr cntv_ctl_el0, x9
                isb
                mrs x9, cntfrq_el0
                mov x10, 1000
                udiv x9, x9, x10
                adrp x10, timer_ticks_per_ms
                add x10, x10, (timer_ticks_per_ms & 0xfff)
                str x9, [x10]
                mov x0, 0
            end
            ret
        end

    // timer_now_ns() -> ret0=monotonic nanoseconds
    align 4
    contract timer_now_ns
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    timer_now_ns:
        do
            if_arch x86
                lea rdi, [rel timer_aux_va]
                mov rdi, qword [rdi]
                mov rax, qword [rdi + 0xf0]             // HPET main counter
                lea rsi, [rel hpet_ns_per_tick]
                imul rax, qword [rsi]
            elseif_arch aarch64
                isb
                mrs x0, cntvct_el0
                mrs x1, cntfrq_el0
                // (cnt / freq) * 1e9 + ((cnt % freq) * 1e9) / freq
                udiv x2, x0, x1
                msub x9, x2, x1, x0
                movz x10, 0xca00
                movk x10, 0x3b9a, lsl 16                // 1_000_000_000
                mul x2, x2, x10
                mul x9, x9, x10
                udiv x9, x9, x1
                add x0, x2, x9
            end
            ret
        end

    // timer_arm_oneshot_ms(arg0=ms) — arm local one-shot timer for `ms` milliseconds
    align 4
    contract timer_arm_oneshot_ms
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    timer_arm_oneshot_ms:
        do
            let ms @ abi.arg0, tpm @ abi.arg1, base @ abi.arg2, tmp @ abi.t0
            addr @base, timer_ticks_per_ms
            tpm = mem64[base]
            ms *= tpm
            if_arch x86
                lea @base, [rel timer_ctrl_va]
                mov @base, qword [@base]
                mov dword [@base + 0x380], @ms:32       // LAPIC_INIT_CNT
            elseif_arch aarch64
                isb
                mrs @tmp, cntvct_el0
                add @tmp, @tmp, @ms
                msr cntv_cval_el0, @tmp
                mov @tmp, 1                             // ENABLE=1, IMASK=0
                msr cntv_ctl_el0, @tmp
                isb
            end
            ret
        end

    // timer_wait_irq() — put CPU in low-power halt until next interrupt fires
    align 4
    contract timer_wait_irq
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    timer_wait_irq:
        do
            if_arch x86
                hlt
            elseif_arch aarch64
                wfi
            end
            ret
        end
end
