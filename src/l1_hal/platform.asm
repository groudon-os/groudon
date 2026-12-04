// src/l1_hal/platform.asm — L1 HAL: deterministic QEMU/PSCI shutdown & halt
// Spec: docs/spec/02-boot-and-platform.md, 09-bringup-milestones-and-verification.md §5.1

import "l0/boot_info.asm" as bi

if_arch x86
    bits 64
end

ISA_DEBUG_EXIT_PORT = 0xf4
PSCI_SYSTEM_OFF_ID  = 0x84000008

region text
    // exit_vm(arg0=exit_code, arg1=boot_flags) -> noreturn
    // x86_64: writes (exit_code & 0xff) to QEMU isa-debug-exit (0xF4), then halts
    // aarch64: invokes PSCI SYSTEM_OFF via hvc #0 (if BOOT_FLAG_PSCI_HVC) or smc #0, then halts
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
                mov eax, @code:32
                mov dx, ISA_DEBUG_EXIT_PORT
                out dx, al
                cli
            .halt_x64:
                hlt
                jmp .halt_x64
            elseif_arch aarch64
                tst @bflags, bi.BOOT_FLAG_PSCI_HVC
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
