// user/tools/gcheck/tests/gcheck_host_test.asm — Native Linux x86_64 Host Test Suite (`build/gcheck_host_test`)
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/gcheck_host_test user/tools/gcheck/tests/gcheck_host_test.asm

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/hash/crc32c.asm" as crc32c
import "user/tools/gcheck/core/check_bins.asm" as bins
import "user/tools/gcheck/core/lint_and_g1.asm" as lg1
import "user/tools/gcheck/cli/host_io.asm" as io
import "user/tools/gcheck/cli/cli_core.asm" as cli
import "user/tools/gcheck/tests/test_io.asm" as tio
import "user/tools/gcheck/tests/test_core.asm" as tests

IN_CAP      = 16 * 1024 * 1024
IN2_CAP     = 16 * 1024 * 1024
SCRATCH_CAP = 4 * 1024 * 1024

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

_start:
    mov rdi, qword [rsp]
    lea rsi, [rsp + 8]
    lea rcx, [rsi + rdi * 8 + 8]
    and rsp, -16

    lea rdi, [rip + test_bufs]
    lea rax, [rip + in_buf]
    mov qword [rdi + cli.CliBuffers.in_buf], rax
    mov qword [rdi + cli.CliBuffers.in_cap], IN_CAP
    lea rax, [rip + in2_buf]
    mov qword [rdi + cli.CliBuffers.in2_buf], rax
    mov qword [rdi + cli.CliBuffers.in2_cap], IN2_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdi + cli.CliBuffers.scratch_buf], rax
    mov qword [rdi + cli.CliBuffers.scratch_cap], SCRATCH_CAP
    mov qword [rdi + cli.CliBuffers.envp], rcx

    call tests.run_all_tests
    mov rdi, rax
    call io.exit_process

// ============================================================================
// Emitted Freestanding Code & Read-Only Data
// ============================================================================

emit crc32c.text
emit bins.text
emit lg1.text
emit io.text
emit cli.text
emit tio.text
emit tests.text

align 8
emit crc32c.rodata
emit bins.rodata
emit lg1.rodata
emit cli.rodata
emit tests.rodata

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits — demand-paged lazily by Linux)
// ============================================================================

test_bufs   = text_end
in_buf      = test_bufs + 4096
in2_buf     = in_buf + IN_CAP
scratch_buf = in2_buf + IN2_CAP
mem_end     = scratch_buf + SCRATCH_CAP
