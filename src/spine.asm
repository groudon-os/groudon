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
import "l5/kmain.asm" as kmain_mod

org typ.GROUDON_KERNEL_VBASE
export _start

// ---- Segment 0 (SEG_RX): Executable .text ----
region text, exec, align=16
    contract _start
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.lr, flags
        stack_max 192
        stack_net 0
        noreturn
    end
_start:
    do
        tail_invoke kmain_mod.kmain
    end

emit kmain_mod.text
emit serial.text
emit plat.text
emit bv.text
emit mmio.text
end

// ---- Segment 1 (SEG_RO): Immutable .rodata (page-separated, non-executable) ----
region rodata, alloc, align=16
emit kmain_mod.rodata
emit serial.rodata
end

// ---- Segment 2 (SEG_RW): Initialized .data + zero-file-cost nobits .bss ----
region data, write, align=16
kernel_image_marker:
    qword 0x47524f55444f4e30
end

region bss, write, nobits, align=16
emit kmain_mod.bss
emit serial.bss
end
