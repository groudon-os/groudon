// src/l1_hal/context.asm — L1 HAL: Context Switch (sched_switch_ctx) & First Ring-3/EL0 Entry
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §1, §4
// CRITICAL: NEVER saves/restores pinned r15 (x64) / x28 (arm64) so migrated threads always keep target CPU's CpuLocal!

import "l0/types.asm" as typ
import "l0/trap_types.asm" as tt

region text
    // sched_switch_ctx(arg0=prev_sp_ptr, arg1=next_sp, arg2=next_kstack_top, arg3=next_tls, cpu)
    // Saves non-pinned callee-saved GPRs onto prev stack, pivots SP onto next thread's guarded kernel stack,
    // updates CpuLocal.kstack_top / TSS.rsp0 / user TLS (IA32_FS_BASE / TPIDR_EL0), and restores next GPRs.
    align 16
if_arch x86
    contract sched_switch_ctx
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   none
        clobbers  rax, rbx, rcx, rdx, rsi, rdi, rbp, r10, r12, r13, r14, flags
        stack_max 112
        stack_net 0
        naked
    end
elseif_arch aarch64
    contract sched_switch_ctx
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   none
        clobbers  x0, x1, x2, x3, x9, x19, x20, x21, x22, x23, x24, x25, x26, x27, x29, x30, flags
        stack_max 112
        stack_net 0
        naked
    end
end
    sched_switch_ctx:
    if_arch x86
        // Save non-pinned callee-saved GPRs (NEVER push/pop r15!)
        push rbp
        push rbx
        push r12
        push r13
        push r14
        mov qword [rdi], rsp                            // *prev_sp_ptr = current RSP
        mov rsp, rsi // advise:stack-reset 40

        // Update CpuLocal.kstack_top & TSS.rsp0
        mov qword [r15 + tt.CpuLocal.kstack_top], rdx
        mov r10, qword [r15 + tt.CpuLocal.arch_tss_or_gicr]
        mov qword [r10 + 4], rdx

        // Validate user TLS canonical lower-half (< 0x0000800000000000) before wrmsr IA32_FS_BASE (no Ring 0 #GP!)
        mov rax, rcx
        mov r10, rax
        shr r10, 47
        test r10, r10
        jz .ctx_tls_ok
        xor eax, eax
    .ctx_tls_ok:
        mov rdx, rax
        shr rdx, 32
        mov ecx, 0xc0000100
        wrmsr

        // Restore next thread's non-pinned callee-saved GPRs and resume
        pop r14
        pop r13
        pop r12
        pop rbx
        pop rbp
        ret
    elseif_arch aarch64
        // Save non-pinned callee-saved GPRs x19..x27, x29, x30 (NEVER touch x28!)
        stp x19, x20, [sp, -96]!
        stp x21, x22, [sp, 16]
        stp x23, x24, [sp, 32]
        stp x25, x26, [sp, 48]
        stp x27, x29, [sp, 64]
        str x30, [sp, 80]
        mov x9, sp
        str x9, [x0]                                    // *prev_sp_ptr = current SP
        mov sp, x1 // advise:stack-reset 96

        // Update CpuLocal.kstack_top & user TLS (TPIDR_EL0)
        str x2, [x28, tt.CpuLocal.kstack_top]
        msr tpidr_el0, x3

        // Restore next thread's non-pinned callee-saved GPRs and resume
        ldr x30, [sp, 80]
        ldp x27, x29, [sp, 64]
        ldp x25, x26, [sp, 48]
        ldp x23, x24, [sp, 32]
        ldp x21, x22, [sp, 16]
        ldp x19, x20, [sp], 96
        ret
    end

    // sched_prepare_kstack(arg0=kstack_top, arg1=trampoline_va) -> ret0=initial_saved_sp
    // Builds initial saved frame on a fresh thread's kernel stack matching sched_switch_ctx's pop layout.
    align 4
    contract sched_prepare_kstack
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    sched_prepare_kstack:
        do
            let top @ abi.arg0, tramp @ abi.arg1, r0 @ abi.ret0, z @ abi.t0
            z = 0
            if_arch x86
                // Layout (48 bytes): [r14, r13, r12, rbx, rbp, ret_pc]
                sub @top, 48
                mov qword [@top + 0], @z
                mov qword [@top + 8], @z
                mov qword [@top + 16], @z
                mov qword [@top + 24], @z
                mov qword [@top + 32], @z
                mov qword [@top + 40], @tramp
                mov @r0, @top
            elseif_arch aarch64
                // Layout (96 bytes): x19..x27, x29=0, x30=tramp
                sub @top, @top, 96
                stp @z, @z, [@top, 0]
                stp @z, @z, [@top, 16]
                stp @z, @z, [@top, 32]
                stp @z, @z, [@top, 48]
                stp @z, @z, [@top, 64]
                str @tramp, [@top, 80]
            end
            ret
        end

    // enter_user_first(arg0=user_pc, arg1=user_sp, arg2=user_arg0, arg3=user_tls) -> noreturn
    // Drops cleanly from Ring 0/EL1 into Ring 3/EL0 for a brand-new user thread.
    // Zeroes all GPRs (including r15/x28!) so zero kernel pointers ever leak to userspace.
    align 16
if_arch x86
    contract enter_user_first
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  rax, rbx, rcx, rdx, rsi, rdi, rbp, r8, r9, r10, r11, r12, r13, r14, r15, flags
        stack_max 64
        stack_net 40
        naked
    end
elseif_arch aarch64
    contract enter_user_first
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15, x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30, flags
        stack_max 64
        stack_net 0
        naked
    end
end
    enter_user_first:
    if_arch x86
        cli
        // Validate canonical user-space bounds for user_pc, user_sp, and user_tls before wrmsr / swapgs; iretq
        // Invalid values are clamped to 0 (canonical lower-half null guard) so Ring 0 never #GP's and Ring 3 faults cleanly.
        mov r8, rdi                                     // user_pc
        mov r9, rsi                                     // user_sp
        mov r10, rdx                                    // user_arg0
        cmp r8, typ.USER_NULL_GUARD_END
        jb .x64_bad_pc
        mov r11, typ.USER_SPACE_END
        cmp r8, r11
        jb .x64_pc_ok
    .x64_bad_pc:
        xor r8d, r8d
    .x64_pc_ok:
        mov r11, typ.USER_SPACE_END
        cmp r9, r11
        jbe .x64_sp_ok
        xor r9d, r9d
    .x64_sp_ok:
        mov rax, rcx                                    // user_tls
        mov r11, rax
        shr r11, 47
        test r11, r11
        jz .x64_tls_ok
        xor eax, eax
    .x64_tls_ok:
        mov rdx, rax
        shr rdx, 32
        mov ecx, 0xc0000100
        wrmsr

        // Build iretq frame: SS=0x1B (udata64|3), RSP, RFLAGS=0x202 (IF=1, AC=0), CS=0x23 (ucode64|3), RIP
        push 0x1b
        push r9
        push 0x202
        push 0x23
        push r8

        // Zero all GPRs except rdi=user_arg0; swapgs so KERNEL_GS_BASE holds &CpuLocal in Ring 3!
        mov rdi, r10
        xor eax, eax
        xor ebx, ebx
        xor ecx, ecx
        xor edx, edx
        xor esi, esi
        xor ebp, ebp
        xor r8d, r8d
        xor r9d, r9d
        xor r10d, r10d
        xor r11d, r11d
        xor r12d, r12d
        xor r13d, r13d
        xor r14d, r14d
        xor r15d, r15d // advise:ignore pin-clobber
        swapgs
        iretq
    elseif_arch aarch64
        msr daifset, 0xf
        // Validate canonical user-space bounds for user_pc (x0), user_sp (x1), and user_tls (x3)
        mov x9, typ.USER_NULL_GUARD_END
        cmp x0, x9
        b.lo .a64_bad_pc
        mov x9, 0x00007fffffffffff
        and x9, x9, -65536                              // typ.USER_SPACE_END
        cmp x0, x9
        b.lo .a64_pc_ok
    .a64_bad_pc:
        mov x0, 0
    .a64_pc_ok:
        mov x9, 0x00007fffffffffff
        and x9, x9, -65536
        cmp x1, x9
        b.ls .a64_sp_ok
        mov x1, 0
    .a64_sp_ok:
        lsr x9, x3, 47
        cbz x9, .a64_tls_ok
        mov x3, 0
    .a64_tls_ok:
        msr tpidr_el0, x3
        msr sp_el0, x1
        msr elr_el1, x0
        msr spsr_el1, xzr                               // EL0t, DAIF=0, PAN=0
        mov x0, x2                                      // user_arg0
        mov x1, 0
        mov x2, 0
        mov x3, 0
        mov x4, 0
        mov x5, 0
        mov x6, 0
        mov x7, 0
        mov x8, 0
        mov x9, 0
        mov x10, 0
        mov x11, 0
        mov x12, 0
        mov x13, 0
        mov x14, 0
        mov x15, 0
        mov x16, 0
        mov x17, 0
        mov x18, 0
        mov x19, 0
        mov x20, 0
        mov x21, 0
        mov x22, 0
        mov x23, 0
        mov x24, 0
        mov x25, 0
        mov x26, 0
        mov x27, 0
        mov x28, 0 // advise:ignore pin-clobber
        mov x29, 0
        mov x30, 0
        eret
    end
end
