// user/tools/gimg/cli/gimg_host.asm — Standalone Linux x86_64 Host CLI Executable (`build/gimg-tool`)
// Build: ../kyogre/kyogre build --target sysv_x64 -I . -o build/gimg-tool user/tools/gimg/cli/gimg_host.asm

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/tools/gimg/core/image_ops.asm" as img
import "user/tools/gimg/cli/host_io.asm" as io
import "user/tools/gimg/cli/cli_core.asm" as cli

IN_CAP      = 32 * 1024 * 1024              // 32 MiB max input image file
OUT_CAP     = 96 * 1024 * 1024              // 96 MiB max encoded output (covers worst-case 4096x4096 QOI/PNG)
SCRATCH_CAP = 168 * 1024 * 1024             // 168 MiB scratch (64 MiB RGBA8 + 104 MiB codec scratch for up to 32 MiB 4096x4096 PNG)

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

_start:
    // Linux x86_64 initial stack: [rsp] = argc, [rsp+8] = argv[0], rsp is 16-byte aligned
    mov rdi, qword [rsp]
    lea rsi, [rsp + 8]
    and rsp, -16

    lea rdx, [rip + cli_bufs]
    lea rax, [rip + in_buf]
    mov qword [rdx + cli.CliBuffers.in_buf], rax
    mov qword [rdx + cli.CliBuffers.in_cap], IN_CAP
    lea rax, [rip + out_buf]
    mov qword [rdx + cli.CliBuffers.out_buf], rax
    mov qword [rdx + cli.CliBuffers.out_cap], OUT_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdx + cli.CliBuffers.scratch_buf], rax
    mov qword [rdx + cli.CliBuffers.scratch_cap], SCRATCH_CAP

    call cli.run_cli
    mov rdi, rax
    call io.exit_process

// ============================================================================
// Emitted Freestanding Code & Read-Only Data
// ============================================================================

emit deflate.text
emit png.text
emit qoi.text
emit jpeg.text
emit img.text
emit io.text
emit cli.text

align 8
emit deflate.rodata
emit png.rodata
emit cli.rodata

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits — demand-paged lazily by Linux)
// ============================================================================

cli_bufs    = text_end
in_buf      = cli_bufs + 4096
out_buf     = in_buf + IN_CAP
scratch_buf = out_buf + OUT_CAP
mem_end     = scratch_buf + SCRATCH_CAP
