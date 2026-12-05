// src/l5_sys/kmain.asm — L5 SYS: higher-half kernel early bootstrap & validation
// Spec: docs/spec/02-boot-and-platform.md §1, §6; 09-bringup-milestones-and-verification.md §3

import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps

if_arch x86
    bits 64
end

region rodata
    align 8
msg_nl:
    byte "\n", 0
msg_boot_fail:
    byte "[BOOT-FAIL] code=", 0
msg_bss_fail:
    byte "[BOOT-FAIL] bss_not_zero\n", 0
msg_ktest_fail:
    byte "[KTEST-RESULT] FAIL passed=0 failed=1\n", 0
end

region bss, nobits, align=8
    kmain_bss_canary: reserve u64
end

region text
    // kmain_init(arg0=boot_va) -> ret0=boot_flags (exits with [BOOT-FAIL] on contract failure)
    align 4
    contract kmain_init
        inputs    abi.arg0
        outputs   abi.ret0, cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    kmain_init:
        do
            let boot_in @ abi.arg0
            let boot @ abi.s0, bflags @ abi.s1, errc @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                boot = boot_in
                bflags = bi.BOOT_FLAG_PSCI_HVC

                // 1. Safe fallback diagnostic UART before reading boot_info
                invoke serial.init_default

                // 2. Verify nobits .bss was zeroed by boot adapter
                addr @a0, kmain_bss_canary
                a1 = mem64[a0]
                if a1 ~= 0 then
                    addr @a0, msg_bss_fail
                    invoke serial.write_cstr
                    addr @a0, msg_ktest_fail
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_FAIL
                    a1 := bflags
                    invoke plat.exit_vm
                end

                // 3. Validate GroudonBootInfo v1 contract (all 5 spec §6 checks)
                a0 := boot
                invoke bv.validate_boot_info
                if r0 ~= bv.BF_OK then
                    errc := r0
                    if errc >u bv.BF_BAD_BOOT_PTR then
                        bflags = mem64[boot + bi.GroudonBootInfo.flags]
                    end
                    addr @a0, msg_boot_fail
                    invoke serial.write_cstr
                    a0 := errc
                    invoke serial.write_hex64
                    addr @a0, msg_nl
                    invoke serial.write_cstr
                    addr @a0, msg_ktest_fail
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_FAIL
                    a1 := bflags
                    invoke plat.exit_vm
                end

                // 4. Switch to validated boot_info UART if specified
                bflags = mem64[boot + bi.GroudonBootInfo.flags]
                a0:32 = mem32[boot + bi.GroudonBootInfo.uart_kind]
                a1 = mem64[boot + bi.GroudonBootInfo.uart_addr]
                if a0:32 ~= bi.UART_KIND_NONE then
                    invoke serial.init
                end

                // 5. Bring up BSP CpuLocal[0], higher-half GDT/TSS/IST1..3, pinned cpu reg, & G3 defenses
                a0:32 = mem32[boot + bi.GroudonBootInfo.bsp_hw_id]
                a1 = 0
                invoke cpu_hal.cpu_init_bsp
                invoke cpu_hal.cpu_enable_hardening

                // 6. Install IDT / VBAR_EL1 with static sorted ExFixupTable[] (IRQs remain masked)
                invoke uacc.uaccess_fixup_info
                a0 := r0
                a1 := r1
                invoke traps.traps_init_bsp

                r0 := bflags
            end
            ret
        end
end
