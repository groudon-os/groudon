// user/tools/gimg/tests/gimg_host_test.asm — Native Linux x86_64 Host Test Suite (`build/gimg_host_test`)
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/gimg_host_test user/tools/gimg/tests/gimg_host_test.asm

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/tools/gimg/core/image_ops.asm" as img
import "user/tools/gimg/cli/host_io.asm" as io
import "user/tools/gimg/tests/test_core.asm" as tests

IN_CAP      = 16 * 1024 * 1024
OUT_CAP     = 16 * 1024 * 1024
SCRATCH_CAP = 32 * 1024 * 1024
RGBA1_CAP   = 16 * 1024 * 1024
RGBA2_CAP   = 16 * 1024 * 1024
REF_CAP     = 16 * 1024 * 1024

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

_start:
    and rsp, -16
    lea rdi, [rip + test_bufs]
    lea rax, [rip + in_buf]
    mov qword [rdi + tests.TestBuffers.in_buf], rax
    mov qword [rdi + tests.TestBuffers.in_cap], IN_CAP
    lea rax, [rip + out_buf]
    mov qword [rdi + tests.TestBuffers.out_buf], rax
    mov qword [rdi + tests.TestBuffers.out_cap], OUT_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdi + tests.TestBuffers.scratch_buf], rax
    mov qword [rdi + tests.TestBuffers.scratch_cap], SCRATCH_CAP
    lea rax, [rip + rgba1_buf]
    mov qword [rdi + tests.TestBuffers.rgba1_buf], rax
    mov qword [rdi + tests.TestBuffers.rgba1_cap], RGBA1_CAP
    lea rax, [rip + rgba2_buf]
    mov qword [rdi + tests.TestBuffers.rgba2_buf], rax
    mov qword [rdi + tests.TestBuffers.rgba2_cap], RGBA2_CAP
    lea rax, [rip + ref_buf]
    mov qword [rdi + tests.TestBuffers.ref_buf], rax
    mov qword [rdi + tests.TestBuffers.ref_cap], REF_CAP

    call tests.run_all_tests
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
emit tests.text

align 8
emit deflate.rodata
emit png.rodata
emit tests.rodata

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits — demand-paged lazily by Linux)
// ============================================================================

test_bufs   = text_end
in_buf      = test_bufs + 4096
out_buf     = in_buf + IN_CAP
scratch_buf = out_buf + OUT_CAP
rgba1_buf   = scratch_buf + SCRATCH_CAP
rgba2_buf   = rgba1_buf + RGBA1_CAP
ref_buf     = rgba2_buf + RGBA2_CAP
mem_end     = ref_buf + REF_CAP
