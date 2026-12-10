// src/l1_hal/tlb.asm — L1 HAL: TLB invalidation, kernel root switch & trampoline teardown
// Spec: docs/spec/02-boot-and-platform.md §5, 03-memory-and-vmm.md §5

region text
    // tlb_flush_page(arg0=va)
    align 4
    contract tlb_flush_page
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, flags
        stack_max 0
        stack_net 0
    end
    tlb_flush_page:
        do
            let va @ abi.arg0
            if_arch x86
                invlpg [@va]
            elseif_arch aarch64
                dsb ishst
                ubfx @va, @va, 12, 44                   // VA[55:12] with ARMv8.4+ FEAT_TTL bits [47:44] = 0
                tlbi vaae1is, @va
                dsb ish
                isb
            end
            ret
        end

    // tlb_flush_all() — full global + non-global TLB invalidation
    align 4
    contract tlb_flush_all
        inputs    none
        outputs   none
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    tlb_flush_all:
        do
            if_arch x86
                // Toggle CR4.PGE (bit 7) if set; otherwise reload CR3 so APs (booted with PGE=0) ALWAYS flush!
                mov rax, cr4
                test rax, 0x80
                jz .flush_cr3
                mov r10, rax
                and rax, ~0x80
                mov cr4, rax
                mov cr4, r10
                jmp .flush_done
            .flush_cr3:
                mov rax, cr3
                mov cr3, rax
            .flush_done:
            elseif_arch aarch64
                dsb ishst
                tlbi vmalle1is
                dsb ish
                isb
            end
            ret
        end

    // tlb_switch_kernel_root(arg0=new_root_pa)
    // Activates canonical kernel page tables AND tears down boot 1-page identity trampoline.
    // On aarch64: sets TCR_EL1.EPD0 = 1 before flushing so TTBR0 never walks PA 0!
    align 4
    contract tlb_switch_kernel_root
        inputs    abi.arg0
        outputs   none
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    tlb_switch_kernel_root:
        do
            let root @ abi.arg0
            if_arch x86
                mov cr3, @root
                // Toggle CR4.PGE to purge stale global boot-PT entries
                mov rax, cr4
                mov r10, rax
                and rax, ~0x80
                mov cr4, rax
                mov cr4, r10
            elseif_arch aarch64
                dsb ishst
                msr ttbr1_el1, @root
                mrs x9, tcr_el1
                orr x9, x9, (1 << 7)                    // TCR_EL1.EPD0 = 1 (disable TTBR0 walks)
                msr tcr_el1, x9
                isb
                tlbi vmalle1
                dsb ish
                isb
            end
            ret
        end

    // tlb_read_kernel_root() -> ret0=active CR3 / TTBR1_EL1 physical root address
    align 4
    contract tlb_read_kernel_root
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    tlb_read_kernel_root:
        do
            if_arch x86
                mov rax, cr3
                mov r10, 0x000ffffffffff000
                and rax, r10
            elseif_arch aarch64
                mrs x0, ttbr1_el1
                and x0, x0, 0x0000fffffffff000
            end
            ret
        end

    // tlb_switch_user_root(arg0=root_pa, arg1=asid) — activate user VmSpace (CR3 on x64, TTBR0_EL1 + EPD0=0 on arm64)
    // Pass root_pa == 0 on aarch64 to disable TTBR0 walks (EPD0 = 1) for kernel-only / idle threads.
    align 4
    contract tlb_switch_user_root
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    tlb_switch_user_root:
        do
            if_arch x86
                test rdi, rdi
                jz .x64_skip_cr3
                mov cr3, rdi
            .x64_skip_cr3:
            elseif_arch aarch64
                cbz x0, .dis_u
                mrs x9, id_aa64mmfr0_el1
                ubfx x9, x9, 4, 4                       // ASIDBits [7:4]: 0 -> 8-bit, 2 -> 16-bit
                cmp x9, 2
                b.eq .asid_16
                and x1, x1, 0xff
                b .asid_ok
            .asid_16:
                and x1, x1, 0xffff
            .asid_ok:
                and x0, x0, 0x0000fffffffff000
                lsl x9, x1, 48
                orr x9, x9, x0
                dsb ishst
                msr ttbr0_el1, x9
                mrs x9, tcr_el1
                bic x9, x9, (1 << 7)                    // EPD0 = 0 (enable TTBR0 user walks)
                msr tcr_el1, x9
                isb
                ret
            .dis_u:
                mrs x9, tcr_el1
                orr x9, x9, (1 << 7)                    // EPD0 = 1 (disable TTBR0 walks)
                msr tcr_el1, x9
                isb
            end
            ret
        end

    // tlb_flush_user_asid(arg0=asid) — invalidate all user TLB entries for ASID (arm64) / reload CR3 (x64)
    align 4
    contract tlb_flush_user_asid
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    tlb_flush_user_asid:
        do
            if_arch x86
                mov r10, cr3
                mov cr3, r10
            elseif_arch aarch64
                mrs x9, id_aa64mmfr0_el1
                ubfx x9, x9, 4, 4                       // ASIDBits [7:4]: 0 -> 8-bit, 2 -> 16-bit
                cmp x9, 2
                b.eq .fasid_16
                and x0, x0, 0xff
                b .fasid_ok
            .fasid_16:
                and x0, x0, 0xffff
            .fasid_ok:
                dsb ishst
                lsl x9, x0, 48
                tlbi aside1is, x9
                dsb ish
                isb
            end
            ret
        end
end
