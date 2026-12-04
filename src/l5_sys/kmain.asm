// src/l5_sys/kmain.asm — L5 SYS: single higher-half kernel entry point (M0 heartbeat)
// Spec: docs/spec/02-boot-and-platform.md §1, §6; 09-bringup-milestones-and-verification.md §3

import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv

if_arch x86
    bits 64
end

region rodata
    align 8
if_arch x86
msg_m0_ok:
    byte "[GROUDON] M0 OK arch=x86_64 kphys=", 0
elseif_arch aarch64
msg_m0_ok:
    byte "[GROUDON] M0 OK arch=aarch64 kphys=", 0
end
msg_ksize:
    byte " ksize=", 0
msg_mmap:
    byte " mmap=", 0
msg_nl:
    byte "\n", 0
msg_ktest_pass:
    byte "[KTEST-RESULT] PASS passed=1 failed=0\n", 0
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
    // kmain(arg0=boot_va) -> noreturn
    align 4
    contract kmain
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.lr, flags
        stack_max 192
        stack_net 0
        noreturn
    end
    kmain:
        do
            let boot_in @ abi.arg0
            let boot @ abi.s0, bflags @ abi.s1, errc @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                boot = boot_in
                // Safe default exit flags (HVC on QEMU virt aarch64 if boot_info is unreadable)
                bflags = bi.BOOT_FLAG_PSCI_HVC

                // 1. Bring up safe architectural fallback UART before reading boot_info
                invoke serial.init_default

                // 2. Verify nobits .bss was zeroed by the boot adapter
                addr.near @a0, kmain_bss_canary
                a1 = mem64[a0]
                if a1 ~= 0 then
                    addr.near @a0, msg_bss_fail
                    invoke serial.write_cstr
                    addr.near @a0, msg_ktest_fail
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_FAIL
                    a1 = bflags
                    invoke plat.exit_vm
                end

                // 3. Validate GroudonBootInfo v1 contract (all 5 spec §6 checks)
                a0 := boot
                invoke bv.validate_boot_info
                if r0 ~= bv.BF_OK then
                    errc := r0
                    // If boot pointer itself passed bounds check (errc > BF_BAD_BOOT_PTR), use its PSCI flag
                    if errc >u bv.BF_BAD_BOOT_PTR then
                        bflags = mem64[boot + bi.GroudonBootInfo.flags]
                    end
                    addr.near @a0, msg_boot_fail
                    invoke serial.write_cstr
                    a0 := errc
                    invoke serial.write_hex64
                    addr.near @a0, msg_nl
                    invoke serial.write_cstr
                    addr.near @a0, msg_ktest_fail
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_FAIL
                    a1 = bflags
                    invoke plat.exit_vm
                end

                // 4. Switch to validated boot_info UART if specified
                bflags = mem64[boot + bi.GroudonBootInfo.flags]
                a0:32 = mem32[boot + bi.GroudonBootInfo.uart_kind]
                a1 = mem64[boot + bi.GroudonBootInfo.uart_addr]
                if a0:32 ~= bi.UART_KIND_NONE then
                    invoke serial.init
                end

                // 5. Emit deterministic M0 higher-half heartbeat banner
                addr.near @a0, msg_m0_ok
                invoke serial.write_cstr
                a0 = mem64[boot + bi.GroudonBootInfo.kernel_phys_base]
                invoke serial.write_hex64
                addr.near @a0, msg_ksize
                invoke serial.write_cstr
                a0 = mem64[boot + bi.GroudonBootInfo.kernel_size]
                invoke serial.write_hex64
                addr.near @a0, msg_mmap
                invoke serial.write_cstr
                a0:32 = mem32[boot + bi.GroudonBootInfo.mmap_count]
                invoke serial.write_hex64
                addr.near @a0, msg_nl
                invoke serial.write_cstr
                addr.near @a0, msg_ktest_pass
                invoke serial.write_cstr

                invoke serial.drain
                a0 = typ.KTEST_EXIT_PASS
                a1 = bflags
                invoke plat.exit_vm
            end
        end
end
