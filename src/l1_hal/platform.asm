// src/l1_hal/platform.asm — L1 HAL: PlatformInfo storage, ACPI/PSCI shutdown/reboot & QEMU debug-exit
// Spec: docs/spec/02-boot-and-platform.md, 09-bringup-milestones-and-verification.md §5.1

import "l0/boot_info.asm" as bi
import "l0/platform_types.asm" as pt

ISA_DEBUG_EXIT_PORT  = 0xf4
PCI_RESET_PORT       = 0xcf9
ACPI_PM1_SLP_EN      = 1 << 13
PSCI_SYSTEM_OFF_ID   = 0x84000008
PSCI_SYSTEM_RESET_ID = 0x84000009

region bss, nobits, align=16
    plat_info: reserve u8[pt.PlatformInfo.SIZE]
end

region text
    // plat_get_info() -> ret0=&plat_info (firmware-probed PlatformInfo struct)
    align 4
    contract plat_get_info
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    plat_get_info:
        do
            let r0 @ abi.ret0
            addr @r0, plat_info
            ret
        end

    // plat_shutdown() -> noreturn
    // x86_64: ACPI FADT PM1a/PM1b S5 poweroff, then halt
    // aarch64: PSCI SYSTEM_OFF via HVC or SMC per PLAT_F_PSCI_HVC, then halt
    align 4
    contract plat_shutdown
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
        noreturn
    end
    plat_shutdown:
        do
            if_arch x86
                cli
                lea rdi, [rel plat_info]
                mov rax, qword [rdi + pt.PlatformInfo.flags]
                test rax, pt.PLAT_F_FADT_S5
                jz .shut_halt
                mov rdx, qword [rdi + pt.PlatformInfo.fadt_pm1a_cnt]
                test rdx, rdx
                jz .shut_halt
                cmp rdx, 0xffff
                ja .shut_halt
                movzx eax, byte [rdi + pt.PlatformInfo.fadt_slp_typa]
                shl eax, 10
                or eax, ACPI_PM1_SLP_EN
                out dx, ax
                mov rdx, qword [rdi + pt.PlatformInfo.fadt_pm1b_cnt]
                test rdx, rdx
                jz .shut_halt
                cmp rdx, 0xffff
                ja .shut_halt
                movzx eax, byte [rdi + pt.PlatformInfo.fadt_slp_typb]
                shl eax, 10
                or eax, ACPI_PM1_SLP_EN
                out dx, ax
            .shut_halt:
                hlt
                jmp .shut_halt
            elseif_arch aarch64
                msr daifset, 0xf
                adrp x9, plat_info
                add x9, x9, (plat_info & 0xfff)
                ldr x1, [x9, pt.PlatformInfo.flags]
                tst x1, pt.PLAT_F_PSCI_HVC
                movz w0, 0x0008
                movk w0, 0x8400, lsl 16                 // PSCI_SYSTEM_OFF
                b.ne .shut_hvc
                smc 0
                b .shut_wfi
            .shut_hvc:
                hvc 0
            .shut_wfi:
                wfi
                b .shut_wfi
            end
        end

    // plat_reboot() -> noreturn
    // x86_64: ACPI FADT Reset Register (PIO), fallback PCI 0xCF9 reset, fallback 8042 reset, then halt
    // aarch64: PSCI SYSTEM_RESET via HVC or SMC per PLAT_F_PSCI_HVC, then halt
    align 4
    contract plat_reboot
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
        noreturn
    end
    plat_reboot:
        do
            if_arch x86
                cli
                lea rdi, [rel plat_info]
                mov rax, qword [rdi + pt.PlatformInfo.flags]
                test rax, pt.PLAT_F_FADT_RESET
                jz .try_cf9
                movzx eax, byte [rdi + pt.PlatformInfo.fadt_reset_space]
                cmp eax, pt.ACPI_GAS_PIO
                jne .try_cf9
                mov rdx, qword [rdi + pt.PlatformInfo.fadt_reset_addr]
                test rdx, rdx
                jz .try_cf9
                cmp rdx, 0xffff
                ja .try_cf9
                mov al, byte [rdi + pt.PlatformInfo.fadt_reset_val]
                out dx, al
            .try_cf9:
                mov dx, PCI_RESET_PORT
                mov al, 0x06
                out dx, al
                mov al, 0x0e
                out dx, al
                mov al, 0xfe
                out 0x64, al
            .reb_halt:
                hlt
                jmp .reb_halt
            elseif_arch aarch64
                msr daifset, 0xf
                adrp x9, plat_info
                add x9, x9, (plat_info & 0xfff)
                ldr x1, [x9, pt.PlatformInfo.flags]
                tst x1, pt.PLAT_F_PSCI_HVC
                movz w0, 0x0009
                movk w0, 0x8400, lsl 16                 // PSCI_SYSTEM_RESET
                b.ne .reb_hvc
                smc 0
                b .reb_wfi
            .reb_hvc:
                hvc 0
            .reb_wfi:
                wfi
                b .reb_wfi
            end
        end

    // exit_vm(arg0=exit_code, arg1=boot_flags) -> noreturn
    // x86_64: writes (exit_code & 0xff) to QEMU isa-debug-exit (0xF4) for ktest codes (or when FADT S5 absent),
    //         falling through to real ACPI FADT PM1a S5 poweroff & halt on bare metal
    // aarch64: invokes PSCI SYSTEM_OFF via hvc #0 or smc #0 honoring PLAT_F_PSCI_HVC (fallback boot_flags), then halts
    align 4
    contract exit_vm
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, flags
        stack_max 0
        stack_net 0
        noreturn
    end
    exit_vm:
        do
            let code @ abi.arg0, bflags @ abi.arg1
            if_arch x86
                cli
                lea rsi, [rel plat_info]
                mov rax, qword [rsi + pt.PlatformInfo.flags]
                test @code:32, @code:32
                jnz .do_debug_exit
                test rax, pt.PLAT_F_FADT_S5
                jnz .try_fadt_s5
            .do_debug_exit:
                mov eax, @code:32
                mov dx, ISA_DEBUG_EXIT_PORT
                out dx, al
                // On real hardware (no QEMU isa-debug-exit), fall through to ACPI S5 poweroff if available
                mov rax, qword [rsi + pt.PlatformInfo.flags]
                test rax, pt.PLAT_F_FADT_S5
                jz .halt_x64
            .try_fadt_s5:
                mov rdx, qword [rsi + pt.PlatformInfo.fadt_pm1a_cnt]
                test rdx, rdx
                jz .halt_x64
                cmp rdx, 0xffff
                ja .halt_x64
                movzx eax, byte [rsi + pt.PlatformInfo.fadt_slp_typa]
                shl eax, 10
                or eax, ACPI_PM1_SLP_EN
                out dx, ax
                mov rdx, qword [rsi + pt.PlatformInfo.fadt_pm1b_cnt]
                test rdx, rdx
                jz .halt_x64
                cmp rdx, 0xffff
                ja .halt_x64
                movzx eax, byte [rsi + pt.PlatformInfo.fadt_slp_typb]
                shl eax, 10
                or eax, ACPI_PM1_SLP_EN
                out dx, ax
            .halt_x64:
                hlt
                jmp .halt_x64
            elseif_arch aarch64
                adrp x2, plat_info
                add x2, x2, (plat_info & 0xfff)
                ldr x2, [x2, pt.PlatformInfo.flags]
                tst x2, (pt.PLAT_F_ACPI | pt.PLAT_F_DTB)
                b.eq .use_bflags
                tst x2, pt.PLAT_F_PSCI_HVC
                b .do_psci_off
            .use_bflags:
                tst @bflags, bi.BOOT_FLAG_PSCI_HVC
            .do_psci_off:
                movz w0, 0x0008
                movk w0, 0x8400, lsl 16
                b.ne .use_hvc
                smc 0
                b .halt_a64
            .use_hvc:
                hvc 0
            .halt_a64:
                msr daifset, 0xf
            .wfi_loop:
                wfi
                b .wfi_loop
            end
        end

    // halt_forever() -> noreturn
    align 4
    contract halt_forever
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
        noreturn
    end
    halt_forever:
        do
            if_arch x86
                cli
            .h_x64:
                hlt
                jmp .h_x64
            elseif_arch aarch64
                msr daifset, 0xf
            .h_a64:
                wfi
                b .h_a64
            end
        end
end
