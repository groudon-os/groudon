// src/l1_hal/fpu.asm — L1 HAL: Eager FPU/SIMD Context Save/Restore & I-Cache Sync
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §3, 03-memory-and-vmm.md §2
// Note: Vector/FPU instructions live exclusively inside `region fpu_simd, exec, allow_simd` (G0 --no-simd).

region text
    // fpu_init_cpu() — enable user/kernel FPU/SSE (x64) or FP/AdvSIMD CPACR_EL1.FPEN=11 (arm64)
    align 4
    contract fpu_init_cpu
        inputs    none
        outputs   none
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    fpu_init_cpu:
        do
            if_arch x86
                mov rax, cr0
                and rax, ~0x0c                          // clear EM (bit 2) and TS (bit 3)
                or rax, 0x22                            // set MP (bit 1) and NE (bit 5)
                mov cr0, rax
                mov rax, cr4
                or rax, 0x600                           // set OSFXSR (bit 9) and OSXMMEXCPT (bit 10)
                mov cr4, rax
            elseif_arch aarch64
                mov x9, (3 << 20)                       // CPACR_EL1.FPEN = 0b11 (no EL0/EL1 FP trap)
                msr cpacr_el1, x9
                isb
            end
            ret
        end

    // icache_sync_range(arg0=va, arg1=len) — ARMv8 PoU D-cache clean + I-cache invalidate (no-op on x64)
    align 4
    contract icache_sync_range
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    icache_sync_range:
        do
            if_arch x86
            elseif_arch aarch64
                cbz x1, .ic_ret
                stp x10, x11, [sp, -16]!
                add x1, x0, x1                          // end_va
                mrs x10, ctr_el0
                ubfx x11, x10, 16, 4                    // CTR_EL0.DminLine [19:16]
                mov x9, 4
                lsl x11, x9, x11                        // dline = 4 << DminLine
                sub x9, x11, 1
                bic x9, x0, x9                          // align start down to dline
            .dc_p:
                cmp x9, x1
                b.hs .dc_d
                dc cvau, x9
                add x9, x9, x11
                b .dc_p
            .dc_d:
                dsb ish
                and x11, x10, 0xf                       // CTR_EL0.IminLine [3:0]
                mov x9, 4
                lsl x11, x9, x11                        // iline = 4 << IminLine
                sub x9, x11, 1
                bic x9, x0, x9                          // align start down to iline
            .ic_p:
                cmp x9, x1
                b.hs .ic_d
                ic ivau, x9
                add x9, x9, x11
                b .ic_p
            .ic_d:
                dsb ish
                isb
                ldp x10, x11, [sp], 16
            .ic_ret:
            end
            ret
        end
end

region fpu_simd, exec, allow_simd
    // fpu_init_state(arg0=buf_16b_aligned) — zero 544-byte FpuState & seed default FCW/MXCSR
    align 4
    contract fpu_init_state
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    fpu_init_state:
        do
            let buf @ abi.arg0, i @ abi.arg1, z @ abi.t0
            i = 0
            z = 0
            while i <u 544 do
                mem64[buf + i] = z
                i += 8
            end
            if_arch x86
                mov word [@buf + 0], 0x037f             // default x87 FCW
                mov dword [@buf + 24], 0x1f80           // default MXCSR (all exceptions masked)
            elseif_arch aarch64
            end
            ret
        end

    // fpu_save(arg0=buf_16b_aligned) — eagerly save FPU/SIMD state on context switch
    align 4
    contract fpu_save
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, flags
        stack_max 0
        stack_net 0
    end
    fpu_save:
        do
            if_arch x86
                fxsave64 [rdi]
            elseif_arch aarch64
                stp q0, q1, [x0, 0]
                stp q2, q3, [x0, 32]
                stp q4, q5, [x0, 64]
                stp q6, q7, [x0, 96]
                stp q8, q9, [x0, 128]
                stp q10, q11, [x0, 160]
                stp q12, q13, [x0, 192]
                stp q14, q15, [x0, 224]
                stp q16, q17, [x0, 256]
                stp q18, q19, [x0, 288]
                stp q20, q21, [x0, 320]
                stp q22, q23, [x0, 352]
                stp q24, q25, [x0, 384]
                stp q26, q27, [x0, 416]
                stp q28, q29, [x0, 448]
                stp q30, q31, [x0, 480]
                mrs x9, fpcr
                str x9, [x0, 512]
                mrs x9, fpsr
                str x9, [x0, 520]
            end
            ret
        end

    // fpu_restore(arg0=buf_16b_aligned) — eagerly restore FPU/SIMD state on context switch
    align 4
if_arch aarch64
    contract fpu_restore
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 0
        stack_net 0
    end
elseif_arch x86
    contract fpu_restore
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, flags
        stack_max 0
        stack_net 0
    end
end
    fpu_restore:
        do
            if_arch x86
                fxrstor64 [rdi]
            elseif_arch aarch64
                ldp q0, q1, [x0, 0]
                ldp q2, q3, [x0, 32]
                ldp q4, q5, [x0, 64]
                ldp q6, q7, [x0, 96]
                ldp q8, q9, [x0, 128]
                ldp q10, q11, [x0, 160]
                ldp q12, q13, [x0, 192]
                ldp q14, q15, [x0, 224]
                ldp q16, q17, [x0, 256]
                ldp q18, q19, [x0, 288]
                ldp q20, q21, [x0, 320]
                ldp q22, q23, [x0, 352]
                ldp q24, q25, [x0, 384]
                ldp q26, q27, [x0, 416]
                ldp q28, q29, [x0, 448]
                ldp q30, q31, [x0, 480]
                ldr x9, [x0, 512]
                msr fpcr, x9
                ldr x9, [x0, 520]
                msr fpsr, x9
            end
            ret
        end
end
