// src/spine.asm — Root composition spine above L0..L5
// Emits strict W^X higher-half GEX1 kernel image at 0xFFFF_FFFF_8000_0000 via --emit gex.
// Spec: docs/spec/08-kyogre-toolchain-and-gaps.md §1, 11-gex-executable-format.md

if_arch x86
    bits 64
elseif_arch aarch64
else
    assert 0
end

// Image-wide CpuLocal register pin (statically enforced across whole image & native arms)
pin cpu @ sysv_x64:r15, aapcs64:x28

import "std/arena.asm" as std_arena
import "std/atomic.asm" as std_atom
import "std/slab.asm" as std_slab
import "l0/types.asm" as typ
import "l1/mmio.asm" as mmio
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps
import "l1/tlb.asm" as tlb
import "l1/timer.asm" as timer
import "l1/lock.asm" as lock_hal
import "l1/smp.asm" as smp_hal
import "l1/fpu.asm" as fpu_hal
import "l1/context.asm" as ctx_hal
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/heap.asm" as heap
import "l2/syspage.asm" as sysp
import "l3/smp_stress.asm" as smp_core
import "l5/kmain.asm" as kmain_mod
import "l5/ktest.asm" as ktest_mod

org typ.GROUDON_KERNEL_VBASE
export _start

// ---- Segment 0 (SEG_RX): Executable .text ----
region text, exec, align=16
kernel_rx_start:
// Architectural entry: calls contract-proven kmain_init, pivots SP onto VM_GUARD_BOTH slot 0, enters ktest_main.
if_arch aarch64
    contract _start
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 896
        stack_net 0
        noreturn
        raw_entry
    end
elseif_arch x86
    contract _start
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 896
        stack_net 0
        noreturn
        raw_entry
    end
end
_start:
if_arch x86
    mov rbx, rdi                            // preserve boot_va
    lea rsi, [rel kernel_ro_start]
    lea rdx, [rel kernel_rx_start]
    sub rsi, rdx                            // arg1 = rx_bytes
    lea rdx, [rel kernel_rw_start]
    lea rcx, [rel kernel_ro_start]
    sub rdx, rcx                            // arg2 = ro_bytes
    call kmain_mod.kmain_init               // -> rax = boot_flags, rdx = bsp_kstack_top (0xfffff00000005000)
    mov rsp, rdx // advise:stack-reset
    mov rdi, rbx                            // arg0 = boot_va
    mov rsi, rax                            // arg1 = boot_flags
    call ktest_mod.ktest_main
elseif_arch aarch64
    mov x19, x0                             // preserve boot_va
    adrp x1, kernel_ro_start
    add x1, x1, (kernel_ro_start & 0xfff)
    adrp x2, kernel_rx_start
    add x2, x2, (kernel_rx_start & 0xfff)
    sub x1, x1, x2                          // arg1 = rx_bytes
    adrp x2, kernel_rw_start
    add x2, x2, (kernel_rw_start & 0xfff)
    adrp x3, kernel_ro_start
    add x3, x3, (kernel_ro_start & 0xfff)
    sub x2, x2, x3                          // arg2 = ro_bytes
    bl kmain_mod.kmain_init                 // -> x0 = boot_flags, x1 = bsp_kstack_top
    mov sp, x1 // advise:stack-reset
    mov x1, x0                              // arg1 = boot_flags
    mov x0, x19                             // arg0 = boot_va
    bl ktest_mod.ktest_main
end

emit kmain_mod.text
emit ktest_mod.text
emit smp_core.text
emit pmm.text
emit vmm.text
emit heap.text
emit sysp.text
emit std_arena.text
emit std_atom.text
emit std_slab.text
emit serial.text
emit plat.text
emit bv.text
emit cpu_hal.text
emit uacc.text
emit traps.text
emit tlb.text
emit timer.text
emit lock_hal.text
emit smp_hal.text
emit fpu_hal.text
emit fpu_hal.fpu_simd
emit ctx_hal.text
emit mmio.text
end

// ---- Segment 1 (SEG_RO): Immutable .rodata (page-separated, non-executable) ----
region rodata, alloc, align=16
kernel_ro_start:
emit kmain_mod.rodata
emit ktest_mod.rodata
emit serial.rodata
emit uacc.rodata
emit smp_hal.rodata
end

// ---- Segment 2 (SEG_RW): Initialized .data + zero-file-cost nobits .bss ----
region data, write, align=16
kernel_rw_start:
kernel_image_marker:
    qword 0x47524f55444f4e30
end

region bss, write, nobits, align=16
emit kmain_mod.bss
emit serial.bss
emit cpu_hal.bss
emit traps.bss
emit timer.bss
emit lock_hal.bss
emit pmm.bss
emit vmm.bss
emit sysp.bss
emit heap.bss
emit smp_core.bss
end
