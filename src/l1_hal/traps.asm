// src/l1_hal/traps.asm — L1 HAL: IDT / VBAR_EL1, naked trap/IRQ stubs & ExFixupTable dispatch
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §1–§2

import "l0/types.asm" as typ
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt

if_arch x86
    bits 64
end

region bss, nobits, align=16
    fixup_tbl_ptr:   reserve u64
    fixup_tbl_cnt:   reserve u64
    fixup_hit_count: reserve u64
    last_fault_addr: reserve u64
    last_fault_pc:   reserve u64
    timer_eoi_va:    reserve u64
    tlb_req_ptr:     reserve u64
if_arch x86
    idt_table:       reserve u8[256 * 16]
    idtr_kern:       reserve u8[16]
end
end

region text
    // traps_set_timer_eoi_va(arg0=lapic_base_va) — configure x86_64 LAPIC MMIO base for EOI
    align 4
    contract traps_set_timer_eoi_va
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1
        stack_max 0
        stack_net 0
    end
    traps_set_timer_eoi_va:
        do
            let va @ abi.arg0, p @ abi.arg1
            addr @p, timer_eoi_va
            mem64[p] = va
            ret
        end

    // traps_set_tlb_req(arg0=tlb_req_ptr) — register shared TlbShootdownReq mailbox pointer
    align 4
    contract traps_set_tlb_req
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1
        stack_max 0
        stack_net 0
    end
    traps_set_tlb_req:
        do
            let ptr @ abi.arg0, p @ abi.arg1
            addr @p, tlb_req_ptr
            mem64[p] = ptr
            ret
        end

    // traps_load_ap() — load already-initialized shared IDT / VBAR_EL1 on secondary AP
    align 4
    contract traps_load_ap
        inputs    none
        outputs   none
        clobbers  abi.arg0, flags
        stack_max 0
        stack_net 0
    end
    traps_load_ap:
        do
            if_arch x86
                lea rdi, [rel idtr_kern]
                lidt [rdi]
            elseif_arch aarch64
                adrp x0, a64_vbar_table
                add x0, x0, (a64_vbar_table & 0xfff)
                msr vbar_el1, x0
                isb
            end
            ret
        end

    // traps_get_fixup_hits() -> (ret0=fixup_hit_count, ret1=last_fault_addr)
    align 4
    contract traps_get_fixup_hits
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1
        stack_max 0
        stack_net 0
    end
    traps_get_fixup_hits:
        do
            let p @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1
            addr @p, fixup_hit_count
            r0 = mem64[p]
            addr @p, last_fault_addr
            r1 = mem64[p]
            ret
        end

    // trap_dispatch(arg0=tf_ptr, cpu) — portable exception/IRQ dispatcher
    align 4
    contract trap_dispatch
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    trap_dispatch:
        do
            let tf @ abi.arg0, tbl @ abi.arg1, lo @ abi.arg2, hi @ abi.arg3
            let mid @ abi.arg4, pc @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            // Distinguish IRQ vs Exception
            if_arch x86
                mov @t0, qword [@tf + tt.TrapFrameX64.flags]
            elseif_arch aarch64
                ldr @t0:32, [@tf, tt.TrapFrameArm64.flags]
            end

            if t0:32 == tt.TRAP_KIND_IRQ then
                // Increment irq_depth (0->1), irq_count, tick_count
                t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                t1:32 += 1
                mem32[cpu + tt.CpuLocal.irq_depth] = t1:32
                t1 = mem64[cpu + tt.CpuLocal.irq_count]
                t1 += 1
                mem64[cpu + tt.CpuLocal.irq_count] = t1

                if_arch x86
                    mov @t0, qword [@tf + tt.TrapFrameX64.vector]
                    cmp @t0, tt.VEC_TIMER_X64
                    jne .x64_chk_tlb
                    inc qword [@cpu + tt.CpuLocal.tick_count]
                    jmp .x64_irq_eoi
                .x64_chk_tlb:
                    cmp @t0, tt.VEC_TLB_SHOOTDOWN_X64
                    jne .x64_chk_resched
                    lea @tbl, [rel tlb_req_ptr]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_irq_eoi
                    mov @lo, qword [@tbl + lt.TlbShootdownReq.gen]
                    mov @hi, qword [@tbl + lt.TlbShootdownReq.op]
                    cmp @hi, lt.TLB_OP_PAGE
                    jne .x64_tlb_all
                    mov @pc, qword [@tbl + lt.TlbShootdownReq.va]
                    mov @mid, qword [@tbl + lt.TlbShootdownReq.pages]
                .x64_tlb_pg:
                    test @mid, @mid
                    jz .x64_tlb_ack
                    invlpg [@pc]
                    add @pc, typ.PAGE_SIZE
                    dec @mid
                    jmp .x64_tlb_pg
                .x64_tlb_all:
                    mov @pc, cr3
                    mov cr3, @pc
                .x64_tlb_ack:
                    mov qword [@cpu + tt.CpuLocal.tlb_gen], @lo
                    jmp .x64_irq_eoi
                .x64_chk_resched:
                    cmp @t0, tt.VEC_RESCHED_X64
                    jne .x64_chk_halt
                    inc dword [@cpu + tt.CpuLocal.need_resched]
                    jmp .x64_irq_eoi
                .x64_chk_halt:
                    cmp @t0, tt.VEC_PROC_HALT_X64
                    je .x64_do_halt
                    cmp @t0, tt.VEC_PANIC_HALT_X64
                    jne .x64_irq_eoi
                .x64_do_halt:
                    lea @tbl, [rel timer_eoi_va]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_halt_spin
                    mov dword [@tbl + 0xb0], 0
                .x64_halt_spin:
                    cli
                    hlt
                    jmp .x64_halt_spin
                .x64_irq_eoi:
                    lea @tbl, [rel timer_eoi_va]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_irq_done
                    mov dword [@tbl + 0xb0], 0          // LAPIC EOI
                .x64_irq_done:
                elseif_arch aarch64
                    ldr @t0:32, [@tf, tt.TrapFrameArm64.irq_id]
                    cmp @t0:32, 1020
                    b.hs .a64_irq_done                  // spurious INTID >= 1020
                    cmp @t0:32, tt.PPI_VTIMER_A64
                    b.ne .a64_chk_tlb
                    ldr @t1, [@cpu, tt.CpuLocal.tick_count]
                    add @t1, @t1, 1
                    str @t1, [@cpu, tt.CpuLocal.tick_count]
                    // Mask virtual timer PPI before EOI to prevent IRQ storm
                    mov @t1, 3
                    msr cntv_ctl_el0, @t1
                    isb
                    b .a64_irq_eoi
                .a64_chk_tlb:
                    cmp @t0:32, tt.SGI_TLB_SHOOTDOWN_A64
                    b.ne .a64_chk_resched
                    adrp @tbl, tlb_req_ptr
                    add @tbl, @tbl, (tlb_req_ptr & 0xfff)
                    ldr @tbl, [@tbl]
                    cbz @tbl, .a64_irq_eoi
                    ldar @lo, [@tbl]                    // acquire req.gen
                    isb                                 // synchronize sender's tlbi ...is
                    add @hi, @cpu, tt.CpuLocal.tlb_gen
                    stlr @lo, [@hi]                     // release ack cpu.tlb_gen
                    b .a64_irq_eoi
                .a64_chk_resched:
                    cmp @t0:32, tt.SGI_RESCHED_A64
                    b.ne .a64_chk_halt
                    ldr @t1:32, [@cpu, tt.CpuLocal.need_resched]
                    add @t1:32, @t1:32, 1
                    str @t1:32, [@cpu, tt.CpuLocal.need_resched]
                    b .a64_irq_eoi
                .a64_chk_halt:
                    cmp @t0:32, tt.SGI_PROC_HALT_A64
                    b.eq .a64_do_halt
                    cmp @t0:32, tt.SGI_PANIC_HALT_A64
                    b.ne .a64_irq_eoi
                .a64_do_halt:
                    msr icc_eoir1_el1, @t0
                    isb
                    msr daifset, 0xf
                .a64_halt_spin:
                    wfi
                    b .a64_halt_spin
                .a64_irq_eoi:
                    msr icc_eoir1_el1, @t0
                    isb
                .a64_irq_done:
                end

                t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                t1:32 -= 1
                mem32[cpu + tt.CpuLocal.irq_depth] = t1:32
                ret
            end

            // Synchronous exception: extract fault PC & fault address
            if_arch x86
                mov @pc, qword [@tf + tt.TrapFrameX64.rip]
                mov @r0, qword [@tf + tt.TrapFrameX64.cr2]
            elseif_arch aarch64
                ldr @pc, [@tf, tt.TrapFrameArm64.elr_el1]
                ldr @r0, [@tf, tt.TrapFrameArm64.far_el1]
            end

            // Binary-search static sorted ExFixupTable[0..fixup_tbl_cnt)
            addr @t0, fixup_tbl_ptr
            tbl = mem64[t0]
            addr @t0, fixup_tbl_cnt
            hi = mem64[t0]
            lo = 0

            while lo <u hi do
                mid = hi
                mid -= lo
                mid >>= 1
                mid += lo
                t0 = mid
                t0 <<= 4                                // * ExFixupEntry.SIZE (16)
                t0 += tbl
                t1 = mem64[t0 + tt.ExFixupEntry.fault_pc]
                if t1 == pc then
                    // Matched audited user-access / probe PC! Record telemetry and redirect.
                    t1 = mem64[t0 + tt.ExFixupEntry.fixup_pc]
                    addr @lo, last_fault_pc
                    mem64[lo] = pc
                    addr @lo, last_fault_addr
                    mem64[lo] = r0
                    addr @lo, fixup_hit_count
                    hi = mem64[lo]
                    hi += 1
                    mem64[lo] = hi

                    if_arch x86
                        mov qword [@tf + tt.TrapFrameX64.rip], @t1
                        // Clear saved RFLAGS.AC (bit 18) so iretq cannot leak AC=1 after fault
                        mov @lo, qword [@tf + tt.TrapFrameX64.rflags]
                        and @lo, ~(1 << 18)
                        mov qword [@tf + tt.TrapFrameX64.rflags], @lo
                    elseif_arch aarch64
                        str @t1, [@tf, tt.TrapFrameArm64.elr_el1]
                    end
                    ret
                elseif t1 <u pc then
                    lo = mid
                    lo += 1
                else
                    hi = mid
                end
            end

            // Unhandled fatal kernel exception: exit QEMU with PANIC code (0x12 -> raw 37) and halt
            if_arch x86
                mov al, typ.KTEST_EXIT_PANIC
                mov dx, 0xf4
                out dx, al
                cli
            .panic_x64:
                hlt
                jmp .panic_x64
            elseif_arch aarch64
                msr daifset, 0xf
            .panic_a64:
                wfi
                b .panic_a64
            end
        end

if_arch x86
    // ---- x86_64 Naked Exception & IRQ Entry Stubs ----
    // Common frame layout matches TrapFrameX64 (192 bytes) exactly.
    align 16
    contract x64_trap_common
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, cpu, flags
        stack_max 352
        stack_net -24
        naked
    end
    x64_trap_common:
        // Hardware pushed ss/rsp/rflags/cs/rip (+ err_code), stub pushed vector + flags (0=EXC, 1=IRQ)
        cld
        clac
        // Conditional swapgs iff interrupted CPL == 3 (cs at [rsp + 32])
        test qword [rsp + 32], 3
        jz .no_swap_in
        swapgs
    .no_swap_in:
        sub rsp, 8                                      // slot for cr2 (TrapFrameX64.cr2)
        push rdi
        push rsi
        push rdx
        push rcx
        push rax
        push r8
        push r9
        push r10
        push r11
        push rbx
        push rbp
        push r12
        push r13
        push r14
        push r15                                        // save interrupted r15 BEFORE reloading cpu
        // Populate cr2 if #PF (vector == 14), else 0
        xor eax, eax
        cmp qword [rsp + tt.TrapFrameX64.vector], 14
        jne .no_cr2
        mov rax, cr2
    .no_cr2:
        mov qword [rsp + tt.TrapFrameX64.cr2], rax
        // Mandatory IRQ/trap reload invariant: unconditionally reload r15 from gs:[0]
        mov r15, qword [gs:0] // advise:ignore pin-clobber
        mov rdi, rsp                                    // arg0 = *TrapFrameX64 (16-byte aligned)
        call trap_dispatch
        pop r15 // advise:ignore pin-clobber
        pop r14
        pop r13
        pop r12
        pop rbp
        pop rbx
        pop r11
        pop r10
        pop r9
        pop r8
        pop rax
        pop rcx
        pop rdx
        pop rsi
        pop rdi
        add rsp, 32                                     // discard cr2, flags, vector, err_code
        test qword [rsp + 8], 3
        jz .no_swap_out
        swapgs
    .no_swap_out:
        iretq

    // Per-vector minimal entry trampolines (pushed: err_code [if synthetic], vector, flags)
    align 16
    x64_exc_noerr:
        push 0                                          // synthetic err_code
        push 0                                          // vector=0 generic
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_nmi:
        push 0
        push 2
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_df:
        push 8                                          // hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_gp:
        push 13
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_pf:
        push 14
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_mc:
        push 0
        push 18
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_irq_timer:
        push 0
        push tt.VEC_TIMER_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_tlb:
        push 0
        push tt.VEC_TLB_SHOOTDOWN_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_resched:
        push 0
        push tt.VEC_RESCHED_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_proc_halt:
        push 0
        push tt.VEC_PROC_HALT_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_panic_halt:
        push 0
        push tt.VEC_PANIC_HALT_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_spurious:
        iretq

    // x64_set_idt_gate(arg0=vec, arg1=handler_va, arg2=ist_idx)
    align 4
    contract x64_set_idt_gate
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    x64_set_idt_gate:
        do
            let vec @ abi.arg0, hnd @ abi.arg1, ist @ abi.arg2
            let dst @ abi.arg3, tmp @ abi.t0
            addr @dst, idt_table
            vec <<= 4
            dst += vec
            // offset[15:0]
            mem16[dst + 0] = hnd
            // selector = 0x08 (kcode64)
            tmp = 0x08
            mem16[dst + 2] = tmp
            // ist[2:0]
            mem8[dst + 4] = ist
            // type_attr = 0x8E (Present, DPL=0, 64-bit Interrupt Gate -> clears IF on entry)
            tmp = 0x8e
            mem8[dst + 5] = tmp
            // offset[31:16]
            tmp = hnd
            tmp >>= 16
            mem16[dst + 6] = tmp
            // offset[63:32]
            tmp = hnd
            tmp >>= 32
            mem32[dst + 8] = tmp:32
            tmp = 0
            mem32[dst + 12] = tmp:32
            ret
        end

elseif_arch aarch64
    // ---- AArch64 2048-byte Aligned VBAR_EL1 Vector Table (16 x 128 B slots) ----
    align 2048
    a64_vbar_table:
        // Current EL with SP0 (4 x 128B: forbidden -> fatal)
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        // Current EL with SPx: Sync (+0x200), IRQ (+0x280), FIQ (+0x300), SError (+0x380)
        b a64_vec_spx_sync
        align 128
        b a64_vec_spx_irq
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        // Lower EL AArch64 (4 x 128B: M4 userspace)
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        // Lower EL AArch32 (4 x 128B: forbidden -> fatal)
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128

    assert ($ - a64_vbar_table) == 2048

    align 4
    contract a64_vec_spx_sync
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, cpu, flags
        stack_max 448
        stack_net 0
        naked
    end
    a64_vec_spx_sync:
        sub sp, sp, tt.TrapFrameArm64.SIZE
        stp x0, x1, [sp, 0]
        stp x2, x3, [sp, 16]
        stp x4, x5, [sp, 32]
        stp x6, x7, [sp, 48]
        stp x8, x9, [sp, 64]
        stp x10, x11, [sp, 80]
        stp x12, x13, [sp, 96]
        stp x14, x15, [sp, 112]
        stp x16, x17, [sp, 128]
        stp x18, x19, [sp, 144]
        stp x20, x21, [sp, 160]
        stp x22, x23, [sp, 176]
        stp x24, x25, [sp, 192]
        stp x26, x27, [sp, 208]
        stp x28, x29, [sp, 224]
        str x30, [sp, 240]
        mrs x0, sp_el0
        mrs x1, elr_el1
        mrs x2, spsr_el1
        mrs x3, esr_el1
        mrs x4, far_el1
        stp x0, x1, [sp, tt.TrapFrameArm64.sp_el0]
        stp x2, x3, [sp, tt.TrapFrameArm64.spsr_el1]
        str x4, [sp, tt.TrapFrameArm64.far_el1]
        str wzr, [sp, tt.TrapFrameArm64.irq_id]
        mov w0, tt.TRAP_KIND_EXC
        str w0, [sp, tt.TrapFrameArm64.flags]
        // Mandatory reload invariant
        mrs x28, tpidr_el1 // advise:ignore pin-clobber
        mov x0, sp
        bl trap_dispatch
        b a64_trap_ret

    align 4
    contract a64_vec_spx_irq
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, cpu, flags
        stack_max 448
        stack_net 0
        naked
    end
    a64_vec_spx_irq:
        sub sp, sp, tt.TrapFrameArm64.SIZE
        stp x0, x1, [sp, 0]
        stp x2, x3, [sp, 16]
        stp x4, x5, [sp, 32]
        stp x6, x7, [sp, 48]
        stp x8, x9, [sp, 64]
        stp x10, x11, [sp, 80]
        stp x12, x13, [sp, 96]
        stp x14, x15, [sp, 112]
        stp x16, x17, [sp, 128]
        stp x18, x19, [sp, 144]
        stp x20, x21, [sp, 160]
        stp x22, x23, [sp, 176]
        stp x24, x25, [sp, 192]
        stp x26, x27, [sp, 208]
        stp x28, x29, [sp, 224]
        str x30, [sp, 240]
        mrs x0, sp_el0
        mrs x1, elr_el1
        mrs x2, spsr_el1
        stp x0, x1, [sp, tt.TrapFrameArm64.sp_el0]
        str x2, [sp, tt.TrapFrameArm64.spsr_el1]
        mrs x0, icc_iar1_el1
        str w0, [sp, tt.TrapFrameArm64.irq_id]
        mov w1, tt.TRAP_KIND_IRQ
        str w1, [sp, tt.TrapFrameArm64.flags]
        mrs x28, tpidr_el1 // advise:ignore pin-clobber
        mov x0, sp
        bl trap_dispatch
    a64_trap_ret:
        ldp x0, x1, [sp, tt.TrapFrameArm64.sp_el0]
        ldr x2, [sp, tt.TrapFrameArm64.spsr_el1]
        msr sp_el0, x0
        msr elr_el1, x1
        msr spsr_el1, x2
        ldp x0, x1, [sp, 0]
        ldp x2, x3, [sp, 16]
        ldp x4, x5, [sp, 32]
        ldp x6, x7, [sp, 48]
        ldp x8, x9, [sp, 64]
        ldp x10, x11, [sp, 80]
        ldp x12, x13, [sp, 96]
        ldp x14, x15, [sp, 112]
        ldp x16, x17, [sp, 128]
        ldp x18, x19, [sp, 144]
        ldp x20, x21, [sp, 160]
        ldp x22, x23, [sp, 176]
        ldp x24, x25, [sp, 192]
        ldp x26, x27, [sp, 208]
        ldp x28, x29, [sp, 224] // advise:ignore pin-clobber
        ldr x30, [sp, 240]
        add sp, sp, tt.TrapFrameArm64.SIZE
        eret

    align 4
    a64_vec_fatal:
        msr daifset, 0xf
    .f_loop:
        wfi
        b .f_loop
end

    // traps_init_bsp(arg0=fixup_tbl_ptr, arg1=fixup_tbl_cnt) — install IDT / VBAR_EL1 (IRQs remain masked)
    align 4
    contract traps_init_bsp
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    traps_init_bsp:
        do
            let in_tbl @ abi.arg0, in_cnt @ abi.arg1
            let p @ abi.arg2, vec @ abi.s0, hnd @ abi.arg1, ist @ abi.arg2
            let a0 @ abi.arg0

            frame save abi.lr, abi.s0, align 16
                addr @p, fixup_tbl_ptr
                mem64[p] = in_tbl
                addr @p, fixup_tbl_cnt
                mem64[p] = in_cnt

                if_arch x86
                    // Fill all 256 IDT gates with default no-err handler
                    xor ebx, ebx
                .fill_idt:
                    mov rdi, rbx
                    lea rsi, [rel x64_exc_noerr]
                    xor edx, edx
                    call x64_set_idt_gate
                    inc rbx
                    cmp rbx, 256
                    jb .fill_idt

                    // Wire architectural exceptions with distinct emergency IST1(#DF), IST2(NMI), IST3(#MC)
                    mov edi, 2
                    lea rsi, [rel x64_exc_nmi]
                    mov edx, 2                          // IST2 = NMI
                    call x64_set_idt_gate

                    mov edi, 8
                    lea rsi, [rel x64_exc_df]
                    mov edx, 1                          // IST1 = #DF
                    call x64_set_idt_gate

                    mov edi, 13
                    lea rsi, [rel x64_exc_gp]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, 14
                    lea rsi, [rel x64_exc_pf]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, 18
                    lea rsi, [rel x64_exc_mc]
                    mov edx, 3                          // IST3 = #MC
                    call x64_set_idt_gate

                    // Wire local timer IRQ (vec 32), SMP IPIs (240..243), and spurious IRQ (255)
                    mov edi, tt.VEC_TIMER_X64
                    lea rsi, [rel x64_irq_timer]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, tt.VEC_TLB_SHOOTDOWN_X64
                    lea rsi, [rel x64_irq_tlb]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, tt.VEC_RESCHED_X64
                    lea rsi, [rel x64_irq_resched]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, tt.VEC_PROC_HALT_X64
                    lea rsi, [rel x64_irq_proc_halt]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, tt.VEC_PANIC_HALT_X64
                    lea rsi, [rel x64_irq_panic_halt]
                    xor edx, edx
                    call x64_set_idt_gate

                    mov edi, tt.VEC_SPURIOUS_X64
                    lea rsi, [rel x64_irq_spurious]
                    xor edx, edx
                    call x64_set_idt_gate

                    // Load IDTR (256 * 16 - 1 = 4095)
                    lea rax, [rel idtr_kern]
                    mov word [rax], 4095
                    lea rcx, [rel idt_table]
                    mov qword [rax + 2], rcx
                    lidt [rax]
                elseif_arch aarch64
                    adrp x0, a64_vbar_table
                    add x0, x0, (a64_vbar_table & 0xfff)
                    msr vbar_el1, x0
                    isb
                end
            end
            ret
        end
end
