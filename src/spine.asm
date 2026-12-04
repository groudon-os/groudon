// src/spine.asm — Root composition spine above L0..L5
// Emits strict 3-PT_LOAD W^X higher-half ELF64 kernel image at 0xffffffff80000000
// Spec: docs/spec/08-kyogre-toolchain-and-gaps.md §1

if_arch x86
    bits 64
elseif_arch aarch64
else
    assert 0
end

// Image-wide CpuLocal register pin (enforced across all portable do ... end blocks from M0)
pin cpu @ sysv_x64:r15, aapcs64:x28

import "std/abi/elf64.asm" as elf
import "l0/types.asm" as typ
import "l1/mmio.asm" as mmio
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l5/kmain.asm" as kmain_mod

org typ.GROUDON_KERNEL_VBASE

// ---- Strict 3-PT_LOAD W^X ELF64 Header (RX .text, RO .rodata, RW .data+.bss, NX stack) ----
ehdr:
    byte elf.ELF_MAG0, elf.ELF_MAG1, elf.ELF_MAG2, elf.ELF_MAG3
    byte elf.ELFCLASS64, elf.ELFDATA2LSB, elf.EV_CURRENT, elf.ELFOSABI_NONE
    fill 8, 0
    word elf.ET_EXEC
if_arch aarch64
    word elf.EM_AARCH64
elseif_arch x86
    word elf.EM_X86_64
end
    dword elf.EV_CURRENT
    qword kmain_mod.kmain                   // e_entry
    qword phdr - ehdr                       // e_phoff = 64
    qword 0                                 // e_shoff = 0
    dword 0                                 // e_flags = 0
    word elf.Elf64Ehdr.SIZE                 // e_ehsize = 64
    word elf.Elf64Phdr.SIZE                 // e_phentsize = 56
    word 4                                  // e_phnum = 4 (RX + RO + RW + PT_GNU_STACK)
    word 0, 0, 0

assert $ - ehdr == elf.Elf64Ehdr.SIZE

phdr:
    // PT_LOAD[0]: PF_R | PF_X (.text + ELF headers)
    dword elf.PT_LOAD
    dword elf.PF_R | elf.PF_X
    qword 0
    qword ehdr
    qword ehdr
    qword text_end - ehdr
    qword text_end - ehdr
    qword typ.PAGE_SIZE

    // PT_LOAD[1]: PF_R (.rodata, non-executable, page-separated from .text)
    dword elf.PT_LOAD
    dword elf.PF_R
    qword rodata_start - ehdr
    qword rodata_start
    qword rodata_start
    qword rodata_end - rodata_start
    qword rodata_end - rodata_start
    qword typ.PAGE_SIZE

    // PT_LOAD[2]: PF_R | PF_W (.data + nobits .bss, non-executable, page-separated from .rodata)
    dword elf.PT_LOAD
    dword elf.PF_R | elf.PF_W
    qword rw_start - ehdr
    qword rw_start
    qword rw_start
    qword data_end - rw_start
    qword bss_end - rw_start
    qword typ.PAGE_SIZE

    // PT_GNU_STACK: PF_R | PF_W (non-executable stack)
    dword elf.PT_GNU_STACK
    dword elf.PF_R | elf.PF_W
    qword 0, 0, 0, 0, 0, 16

assert $ - phdr == 4 * elf.Elf64Phdr.SIZE

// ---- Segment 0: Executable .text (PF_R | PF_X) ----
align 16
emit kmain_mod.text
emit serial.text
emit plat.text
emit bv.text
emit mmio.text
text_end:

// ---- Segment 1: Immutable .rodata (PF_R, page-separated) ----
align typ.PAGE_SIZE
rodata_start:
emit kmain_mod.rodata
emit serial.rodata
rodata_end:

// ---- Segment 2: Mutable .data + zero-file-cost nobits .bss (PF_R | PF_W, page-separated) ----
align typ.PAGE_SIZE
rw_start:
kernel_image_marker:
    qword 0x47524f55444f4e30
data_end:

// Trailing nobits .bss emits 0 bytes to the ELF file while advancing VMA for p_memsz
emit kmain_mod.bss
emit serial.bss

region bss_tail, nobits, align=8
    bss_end: reserve u8[0]
end
emit bss_tail
