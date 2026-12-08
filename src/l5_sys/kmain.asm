// src/l5_sys/kmain.asm — L5 SYS: higher-half kernel early bootstrap (M0/M1 bring-up)
// Spec: docs/spec/02-boot-and-platform.md §1, §6; 03-memory-and-vmm.md; 04-arch-hal-traps-and-scheduling.md

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/fpu.asm" as fpu_hal
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/heap.asm" as heap
import "l2/syspage.asm" as sysp
import "l3/smp_stress.asm" as smp_core

if_arch x86
    bits 64
    TIMER_CTRL_MMIO_LEN = 0x1000
    TIMER_AUX_MMIO_LEN  = 0x1000
elseif_arch aarch64
    TIMER_CTRL_MMIO_LEN = 0x10000
    TIMER_AUX_MMIO_LEN  = 0x20000
end

region rodata
    align 8
msg_nl:
    byte "\n", 0
msg_boot_fail:
    byte "[BOOT-FAIL] code=", 0
msg_bss_fail:
    byte "[BOOT-FAIL] bss_not_zero\n", 0
msg_mm_fail:
    byte "[BOOT-FAIL] mm_init_failed\n", 0
msg_ktest_fail:
    byte "[KTEST-RESULT] FAIL passed=0 failed=1\n", 0
end

region bss, nobits, align=8
    kmain_bss_canary: reserve u64
end

region text
    // kmain_init(arg0=boot_va, arg1=rx_bytes, arg2=ro_bytes) -> (ret0=boot_flags, ret1=bsp_kstack_top)
    // Brings up early UART, validates GroudonBootInfo v1, installs BSP CpuLocal + GDT/TSS/IST + G3 defenses,
    // installs IDT/VBAR_EL1 + ExFixupTable[], builds canonical W^X VMM + sparse PageFrame[], seeds PMM buddy,
    // supplies runtime PT cache, and allocates VM_GUARD_BOTH BSP kernel stack slot 0.
    align 4
    contract kmain_init
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1, cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 768
        stack_net 0
    end
    kmain_init:
        do
            let boot_in @ abi.arg0, rx_in @ abi.arg1, ro_in @ abi.arg2
            let boot @ abi.s0, bflags @ abi.s1, bbase @ abi.s2, bused @ abi.s3, cnt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rx_sz: u64, ro_sz: u64, p0: u64, p1: u64, p2: u64, p3: u64), align 16
                boot = boot_in
                mem64[stack + frame.rx_sz] = rx_in
                mem64[stack + frame.ro_sz] = ro_in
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
                    bbase := r0
                    if bbase >u bv.BF_BAD_BOOT_PTR then
                        bflags = mem64[boot + bi.GroudonBootInfo.flags]
                    end
                    addr @a0, msg_boot_fail
                    invoke serial.write_cstr
                    a0 := bbase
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

                // 6. Install IDT / VBAR_EL1 with static sorted ExFixupTable[], FPU & SYSCALL MSRs (IRQs masked)
                invoke uacc.uaccess_fixup_info
                a0 := r0
                a1 := r1
                invoke traps.traps_init_bsp
                invoke fpu_hal.fpu_init_cpu
                invoke traps.traps_init_syscall

                // 7. Find pre-buddy bump window & build canonical W^X VMM + sparse PageFrame[] + unmap trampoline
                a0 := boot
                invoke pmm.pmm_find_bump_window
                if r0 == 0 then
                    goto .mm_fail
                end
                bbase := r0
                a2 := r1
                a0 := boot
                a1 := bbase
                a3 = mem64[stack + frame.rx_sz]
                a4 = mem64[stack + frame.ro_sz]
                invoke vmm.vmm_init_kernel
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                bused := r0

                // 8. Initialize Order 0..10 buddy PMM over remaining USABLE pages & wire CpuLocal[] for magazine stats
                a0 := boot
                a1 := bbase
                a2 := bused
                invoke pmm.pmm_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end
                invoke cpu_hal.cpu_get_table
                a0 := r0
                invoke pmm.pmm_set_cpu_table

                // 9. Supply 128 runtime PT pages from PMM reserve to VMM for kstacks, APs, FW tables & MMIO
                cnt = 128
                while cnt ~= 0 do
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .mm_fail
                    end
                    a0 := r0
                    invoke vmm.vmm_supply_pt_page
                    cnt -= 1
                end

                // 10. Allocate 4 pages (16 KiB) & map VM_GUARD_BOTH BSP kernel stack slot 0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p0] = r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p1] = r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p2] = r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p3] = r0

                a0 = 0
                a1 = mem64[stack + frame.p0]
                a2 = mem64[stack + frame.p1]
                a3 = mem64[stack + frame.p2]
                a4 = mem64[stack + frame.p3]
                invoke vmm.vmm_map_kstack_slot
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                bbase := r0                             // bsp_kstack_top = 0xfffff00000005000
                a0 := bbase
                invoke cpu_hal.cpu_set_kstack_top

                // 11. Initialize kernel scratch arena (std/arena.asm) & 64 B slab pool over HHDM PMM pages
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                a2 = r0
                movi @a0, typ.GROUDON_HHDM_BASE
                a0 += a2
                a1 = typ.PAGE_SIZE
                invoke heap.karena_init

                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                // 4096 B backing holds 56 x 64 B slots + 56 * 4 B next_table = 3808 B <= 4096 B
                movi @a3, typ.GROUDON_HHDM_BASE
                a3 += r0
                a0 = 0
                a1 = 64
                a2 = 56
                a4 = typ.PAGE_SIZE
                invoke heap.kslab_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // 12. Map interrupt controller & local timer MMIO (UC) via VMM and initialize timer HAL
                // Supply 4 more PT pages if needed for MMIO mappings
                cnt = 4
                while cnt ~= 0 do
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .mm_fail
                    end
                    a0 := r0
                    invoke vmm.vmm_supply_pt_page
                    cnt -= 1
                end

                invoke timer.timer_hw_addrs
                mem64[stack + frame.p0] = r0            // ctrl_pa (LAPIC / GICD)
                mem64[stack + frame.p1] = r1            // aux_pa  (HPET / GICR)

                a0 = mem64[stack + frame.p0]
                movi @a1, TIMER_CTRL_MMIO_LEN
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p2] = r0            // ctrl_va

                a0 = mem64[stack + frame.p1]
                movi @a1, TIMER_AUX_MMIO_LEN
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p3] = r0            // aux_va

                a0 = mem64[stack + frame.p2]
                invoke traps.traps_set_timer_eoi_va

                a0 = mem64[stack + frame.p2]
                a1 = mem64[stack + frame.p3]
                invoke timer.timer_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // 13. Discover & bring up secondary CPUs (ACPI MADT / FDT /cpus -> INIT-SIPI-SIPI / PSCI CPU_ON)
                a0 := boot
                invoke smp_core.smp_bringup_all

                // 14. Allocate and publish RO GroudonSysPage (Cache Line 0 topology + SeqLock clock)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p0] = r0
                invoke pmm.pmm_get_total_pages
                r0 <<= 12
                mem64[stack + frame.p1] = r0
                invoke smp_core.smp_online_count
                a1 := r0
                a0 = mem64[stack + frame.p0]
                a2 = 0
                a3 = mem64[stack + frame.p1]
                invoke sysp.syspage_init

                r0 := bflags
                r1 := bbase
                goto .ok_ret

            .mm_fail:
                addr @a0, msg_mm_fail
                invoke serial.write_cstr
                addr @a0, msg_ktest_fail
                invoke serial.write_cstr
                invoke serial.drain
                a0 = typ.KTEST_EXIT_FAIL
                a1 := bflags
                invoke plat.exit_vm
            .ok_ret:
            end
            ret
        end
end
