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

import "l0/types.asm" as typ
import "l1/mmio.asm" as mmio
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps
import "l1/tlb.asm" as tlb
import "l5/kmain.asm" as kmain_mod
import "l5/ktest.asm" as ktest_mod

org typ.GROUDON_KERNEL_VBASE
export _start

// ---- Segment 0 (SEG_RX): Executable .text ----
region text, exec, align=16
    contract _start
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 384
        stack_net 0
        noreturn
    end
_start:
    do
        let boot_in @ abi.arg0, boot @ abi.s0
        let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
        frame save abi.lr, abi.s0, align 16
            boot = boot_in
            invoke kmain_mod.kmain_init
            a0 := boot
            a1 := r0
            invoke ktest_mod.ktest_main
        end
    end

emit kmain_mod.text
emit ktest_mod.text
emit serial.text
emit plat.text
emit bv.text
emit cpu_hal.text
emit uacc.text
emit traps.text
emit tlb.text
emit mmio.text
end

// ---- Segment 1 (SEG_RO): Immutable .rodata (page-separated, non-executable) ----
region rodata, alloc, align=16
emit kmain_mod.rodata
emit ktest_mod.rodata
emit serial.rodata
emit uacc.rodata
end

// ---- Segment 2 (SEG_RW): Initialized .data + zero-file-cost nobits .bss ----
region data, write, align=16
kernel_image_marker:
    qword 0x47524f55444f4e30
end

region bss, write, nobits, align=16
emit kmain_mod.bss
emit serial.bss
emit cpu_hal.bss
emit traps.bss
end
