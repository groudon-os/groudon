// user/tests/vector_host_test.asm — Native Linux x86_64 Host Test Suite & CLI for GVEC v1 (`user/lib/gfx/vector.asm`)
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -o build/vector_host_test user/tests/vector_host_test.asm
// Usage:
//   ./build/vector_host_test
//   ./build/vector_host_test --pack <gvp> --icon <name> --size <N> [--tint <hex>] [--out-ppm <path>]
//   ./build/vector_host_test --file <gvec> --size <N> [--tint <hex>] [--stretch] [--validate-only] [--check-tx] [--out-ppm <path>]

bits 64
org 0x400000

import "std/abi/elf64.asm" as elf
import "std/abi/linux.asm" as sys
import "std/os/linux.asm" as linux
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "std/gfx/ppm.asm" as ppm
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/vector.asm" as vector

MAX_DIM       = 512
SCRATCH_BYTES = 4194304             // 4 MiB scratch arena
FILE_BUF_CAP  = 4194304             // 4 MiB input file buffer
PPM_BUF_CAP   = 1048576             // 1 MiB PPM output buffer
TX_SENTINEL   = 0xFF123456

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// I/O, String & Number Formatting Helpers
// ============================================================================

// print_str(rdi=ptr, rsi=len)
print_str:
    push rdi
    push rsi
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, 1
    call linux.write_all
    pop rsi
    pop rdi
    ret

// cstr_len(rdi=cstr) -> rax=len
cstr_len:
    xor eax, eax
.lp:
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .lp
.done:
    ret

// cstr_eq(rdi=s1, rsi=s2) -> eax=1 equal, 0 not
cstr_eq:
    xor ecx, ecx
.lp:
    mov al, byte [rdi + rcx]
    mov dl, byte [rsi + rcx]
    cmp al, dl
    jne .no
    test al, al
    jz .yes
    inc rcx
    jmp .lp
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

// print_u64(rdi=val)
print_u64:
    sub rsp, 32
    lea rsi, [rsp + 31]
    xor ecx, ecx
    mov rax, rdi
    test rax, rax
    jnz .lp
    mov byte [rsi], '0'
    mov ecx, 1
    jmp .emit
.lp:
    test rax, rax
    jz .emit
    xor edx, edx
    mov r8, 10
    div r8
    add dl, '0'
    mov byte [rsi], dl
    dec rsi
    inc ecx
    jmp .lp
.emit:
    lea rdi, [rsp + 32]
    sub rdi, rcx
    mov rsi, rcx
    call print_str
    add rsp, 32
    ret

// parse_u64_dec(rdi=cstr) -> rax=val
parse_u64_dec:
    xor eax, eax
.lp:
    movzx edx, byte [rdi]
    test dl, dl
    jz .done
    sub dl, '0'
    cmp dl, 9
    ja .done
    imul rax, rax, 10
    add rax, rdx
    inc rdi
    jmp .lp
.done:
    ret

// parse_hex_argb(rdi=cstr) -> eax=argb32 (supports optional '#' or '0x', 6 or 8 hex digits)
parse_hex_argb:
    mov al, byte [rdi]
    cmp al, '#'
    jne .chk0x
    inc rdi
    jmp .go
.chk0x:
    cmp al, '0'
    jne .go
    mov al, byte [rdi + 1]
    cmp al, 'x'
    je .skip2
    cmp al, 'X'
    jne .go
.skip2:
    add rdi, 2
.go:
    xor eax, eax
    xor ecx, ecx
.lp:
    movzx edx, byte [rdi]
    test dl, dl
    jz .done
    cmp dl, '0'
    jb .done
    cmp dl, '9'
    jbe .dig
    cmp dl, 'A'
    jb .done
    cmp dl, 'F'
    jbe .up
    cmp dl, 'a'
    jb .done
    cmp dl, 'f'
    ja .done
    sub dl, 'a' - 10
    jmp .acc
.up:
    sub dl, 'A' - 10
    jmp .acc
.dig:
    sub dl, '0'
.acc:
    shl eax, 4
    or eax, edx
    inc ecx
    inc rdi
    jmp .lp
.done:
    cmp ecx, 6
    jne .ret
    or eax, 0xFF000000
.ret:
    ret

// read_entire_file(rdi=path_cstr, rsi=dst_buf, rdx=max_cap) -> rax=bytes_read or -1
read_entire_file:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rsi                    // dst_buf
    mov r13, rdx                    // cap
    mov rsi, rdi                    // path_cstr
    mov rdi, sys.AT_FDCWD
    mov edx, sys.O_RDONLY
    xor ecx, ecx
    call linux.openat
    test rax, rax
    js .fail
    mov rbx, rax                    // fd
    xor r14d, r14d                  // total read
.rd_lp:
    mov rdx, r13
    sub rdx, r14
    jz .rd_done
    mov rdi, rbx
    lea rsi, [r12 + r14]
    call linux.read
    test rax, rax
    js .rd_err
    jz .rd_done
    add r14, rax
    jmp .rd_lp
.rd_done:
    mov rdi, rbx
    call linux.close
    mov rax, r14
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.rd_err:
    mov rdi, rbx
    call linux.close
.fail:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// write_ppm_file(rdi=path_cstr, rsi=argb_pixels, edx=width, ecx=height) -> eax=0 ok, -1 err
write_ppm_file:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    // path
    mov r13, rsi                    // pixels
    mov r14d, edx                   // w
    mov r15d, ecx                   // h

    // Write P6 header into ppm_buf
    lea rdi, [rip + ppm_buf]
    mov esi, r14d
    mov edx, r15d
    call ppm.write_header
    mov rbx, rax                    // header bytes

    // Convert straight ARGB8888 (0xAARRGGBB) -> premultiplied-over-black RGB24 for accurate PPM visual output
    mov eax, r14d
    imul eax, r15d
    mov ecx, eax                    // total pixels
    lea rdi, [rip + ppm_buf]
    add rdi, rbx
    xor r8d, r8d                    // idx
.px_lp:
    cmp r8d, ecx
    jae .px_done
    mov eax, dword [r13 + r8 * 4]
    mov r9d, eax
    shr r9d, 24                     // alpha (0..255)
    // R = (R * A + 128) / 255
    mov edx, eax
    shr edx, 16
    and edx, 0xFF
    imul edx, r9d
    add edx, 128
    mov r10d, edx
    shr r10d, 8
    add edx, r10d
    shr edx, 8
    mov byte [rdi], dl
    // G
    mov edx, eax
    shr edx, 8
    and edx, 0xFF
    imul edx, r9d
    add edx, 128
    mov r10d, edx
    shr r10d, 8
    add edx, r10d
    shr edx, 8
    mov byte [rdi + 1], dl
    // B
    mov edx, eax
    and edx, 0xFF
    imul edx, r9d
    add edx, 128
    mov r10d, edx
    shr r10d, 8
    add edx, r10d
    shr edx, 8
    mov byte [rdi + 2], dl
    add rdi, 3
    inc r8d
    jmp .px_lp
.px_done:
    lea rax, [rip + ppm_buf]
    sub rdi, rax
    mov r14, rdi                    // total bytes to write

    mov rdi, sys.AT_FDCWD
    mov rsi, r12
    mov edx, sys.O_WRCREAT
    mov ecx, 0x1A4                  // 0644
    call linux.openat
    test rax, rax
    js .fail
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rip + ppm_buf]
    mov rdx, r14
    call linux.write_all
    push rax
    mov rdi, rbx
    call linux.close
    pop rax
    test rax, rax
    js .fail
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    mov eax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// record_pass(rdi=name, rsi=len)
record_pass:
    push rdi
    push rsi
    lea rdi, [rip + s_pass]
    mov rsi, 7
    call print_str
    pop rsi
    pop rdi
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_pass]
    ret

// record_fail(rdi=name, rsi=len)
record_fail:
    push rdi
    push rsi
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    pop rsi
    pop rdi
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]
    ret

// init_surf(edi=w, esi=h, edx=clear_argb)
init_surf:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    mov r13d, edx

    mov eax, ebx
    imul eax, r12d
    mov rcx, rax
    lea rdi, [rip + canvas_buf]
.clr:
    test rcx, rcx
    jz .clr_done
    mov dword [rdi], r13d
    add rdi, 4
    dec rcx
    jmp .clr
.clr_done:
    lea rdi, [rip + canvas_surf]
    lea rsi, [rip + canvas_buf]
    mov edx, ebx
    mov ecx, r12d
    mov r8d, ebx
    call blit.blit_surface_init
    pop r13
    pop r12
    pop rbx
    ret

// get_px(edi=x, esi=y, edx=w) -> eax=argb32
get_px:
    imul esi, edx
    add esi, edi
    lea rcx, [rip + canvas_buf]
    mov eax, dword [rcx + rsi * 4]
    ret

// count_nonzero_px(edi=w, esi=h) -> rax=count of pixels with alpha > 0
count_nonzero_px:
    imul edi, esi
    xor eax, eax
    xor ecx, ecx
    lea rdx, [rip + canvas_buf]
.lp:
    cmp ecx, edi
    jae .done
    mov r8d, dword [rdx + rcx * 4]
    shr r8d, 24
    test r8d, r8d
    jz .nx
    inc rax
.nx:
    inc ecx
    jmp .lp
.done:
    ret

// render_doc_helper(rdi=src_ptr, rsi=src_len, edx=size, ecx=tint_argb, r8d=flags) -> eax=err
render_doc_helper:
    lea r9, [rip + render_spec]
    mov qword [r9 + vector.RenderSpec.src_ptr], rdi
    mov qword [r9 + vector.RenderSpec.src_len], rsi
    lea rax, [rip + scratch_buf]
    mov qword [r9 + vector.RenderSpec.scratch_ptr], rax
    mov qword [r9 + vector.RenderSpec.scratch_len], SCRATCH_BYTES
    mov dword [r9 + vector.RenderSpec.dst_x], 0
    mov dword [r9 + vector.RenderSpec.dst_y], 0
    mov dword [r9 + vector.RenderSpec.dst_width], edx
    mov dword [r9 + vector.RenderSpec.dst_height], edx
    mov dword [r9 + vector.RenderSpec.tint_argb], ecx
    mov dword [r9 + vector.RenderSpec.flags], r8d
    lea rax, [rip + diag_buf]
    mov qword [r9 + vector.RenderSpec.out_diag], rax

    lea rdi, [rip + canvas_surf]
    mov rsi, r9
    call vector.render
    ret

// ============================================================================
// Built-In Unit Test Suite (Run when invoked with no CLI args)
// ============================================================================

test_primitives_and_winding:
    // Test 1: rect, roundrect, squircle, circle, ellipse, polygon + winding nonzero vs evenodd
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_winding]
    mov rsi, gvec_winding_e - gvec_winding
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Left square (nonzero): center (16, 32) MUST be red 0xFFFF0000 (filled!)
    mov edi, 16
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail

    // Right square (evenodd): outer ring (36, 32) MUST be green 0xFF00FF00, inner hole (48, 32) MUST be black 0xFF000000!
    mov edi, 36
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail

    mov edi, 48
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    // Squircle vs roundrect test
    mov edi, 64
    mov esi, 64
    xor edx, edx
    call init_surf
    lea rdi, [rip + gvec_shapes]
    mov rsi, gvec_shapes_e - gvec_shapes
    mov edx, 64
    mov ecx, 0xFF112233
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail
    // Center of circle at (48, 16) -> blue 0xFF0000FF
    mov edi, 48
    mov esi, 16
    mov edx, 64
    call get_px
    cmp eax, 0xFF0000FF
    jne .fail
    // Center of squircle at (16, 48) -> white 0xFFFFFFFF
    mov edi, 16
    mov esi, 48
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail
    // Center of triangle polygon at (48, 48) -> yellow 0xFFFFFF00
    mov edi, 48
    mov esi, 48
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFF00
    jne .fail

    lea rdi, [rip + tn_prim]
    mov rsi, tn_prim_e - tn_prim
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_prim]
    mov rsi, tn_prim_e - tn_prim
    call record_fail
    ret

test_curves_arcs_strokes:
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_strokes]
    mov rsi, gvec_strokes_e - gvec_strokes
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Dashed horizontal line at y=10: dash 0 8 8 from x=4 to x=60 -> x=8 is ON (white), x=16 is OFF (black), x=24 is ON (white)!
    mov edi, 8
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, 16
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    mov edi, 24
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    // Isolated zero-length contour with round cap at (16, 52) MUST draw a cyan dot!
    mov edi, 16
    mov esi, 52
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FFFF
    jne .fail

    // Arc semicircle filled green at (48, 44)
    mov edi, 48
    mov esi, 44
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail

    lea rdi, [rip + tn_stroke]
    mov rsi, tn_stroke_e - tn_stroke
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_stroke]
    mov rsi, tn_stroke_e - tn_stroke
    call record_fail
    ret

test_gradients_linear_srgb_conic:
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_grads]
    mov rsi, gvec_grads_e - gvec_grads
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Top band (y=8, x=32): linear-light midpoint of #000000 -> #FFFFFF MUST be ~#BCBCBC (185..192, NOT 128!)
    mov edi, 32
    mov esi, 8
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 180
    jb .fail
    cmp eax, 196
    ja .fail

    // Second band (y=24, x=32): `space srgb` midpoint of #000000 -> #FFFFFF MUST be ~#808080 (124..134!)
    mov edi, 32
    mov esi, 24
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 122
    jb .fail
    cmp eax, 136
    ja .fail

    // Bottom-left radial glow centered at (16, 48): center is bright white, outer edge is darker
    mov edi, 16
    mov esi, 48
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 240
    jb .fail

    // Bottom-right conic wheel centered at (48, 48): right (56, 48) is reddish (R>200), left (40, 48) is bluish (B>200)
    mov edi, 56
    mov esi, 48
    mov edx, 64
    call get_px
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF
    cmp ecx, 200
    jb .fail

    mov edi, 40
    mov esi, 48
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 200
    jb .fail

    lea rdi, [rip + tn_grads]
    mov rsi, tn_grads_e - tn_grads
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_grads]
    mov rsi, tn_grads_e - tn_grads
    call record_fail
    ret

test_clip_layer_define_tint:
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_struct]
    mov rsi, gvec_struct_e - gvec_struct
    mov edx, 64
    mov ecx, 0xFF3689E6             // Aqua Blue 500 tint!
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Clipped rect: inside clip (16, 16) is tinted Aqua Blue 0xFF3689E6, outside clip (2, 2) is black!
    mov edi, 16
    mov esi, 16
    mov edx, 64
    call get_px
    cmp eax, 0xFF3689E6
    jne .fail
    mov edi, 2
    mov esi, 2
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    // Layer (alpha=0.5) containing two overlapping opaque white rects at (44, 16):
    // MUST composite ONCE at 50% linear alpha -> ~#BCBCBC (NOT double-blended > 210!)
    mov edi, 44
    mov esi, 16
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 180
    jb .fail
    cmp eax, 196
    ja .fail

    // Define/draw replayed green square at (48, 48)
    mov edi, 48
    mov esi, 48
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail

    lea rdi, [rip + tn_struct]
    mov rsi, tn_struct_e - tn_struct
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_struct]
    mov rsi, tn_struct_e - tn_struct
    call record_fail
    ret

test_effects_mask_raster:
    mov edi, 64
    mov esi, 64
    mov edx, 0xFFFFFFFF
    call init_surf

    lea rdi, [rip + gvec_ext]
    mov rsi, gvec_ext_e - gvec_ext
    mov edx, 64
    mov ecx, 0xFF000000
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Shadow: red box at (8,8,16,16) with shadow 4 4 2 #00000080 -> pixel (25, 25) darkened (< 255)!
    mov edi, 25
    mov esi, 25
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 250
    jae .fail

    // Blur: blue box at (40,8,12,12) with blur 2 -> 1px outside at (39, 14) has blue tint (R < B)!
    mov edi, 39
    mov esi, 14
    mov edx, 64
    call get_px
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF                   // R
    and eax, 0xFF                   // B
    cmp eax, ecx
    jbe .fail

    // Blend multiply: green over red at (16, 44) -> near black (R < 30, G < 30, B < 30)!
    mov edi, 16
    mov esi, 44
    mov edx, 64
    call get_px
    mov ecx, eax
    and ecx, 0x00FFFFFF
    test ecx, ecx
    jnz .fail

    // Mask: circle mask over blue rect at (48, 48) -> center (48, 48) is blue, corner (38, 38) is untouched white!
    mov edi, 48
    mov esi, 48
    mov edx, 64
    call get_px
    cmp eax, 0xFF0000FF
    jne .fail
    mov edi, 38
    mov esi, 38
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    // Embedded base64 PNG raster test!
    mov edi, 16
    mov esi, 16
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_png]
    mov rsi, gvec_png_e - gvec_png
    mov edx, 16
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail
    // 1x1 red PNG stretched to 16x16 -> center pixel (8, 8) MUST be red 0xFFFF0000!
    mov edi, 8
    mov esi, 8
    mov edx, 16
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail

    lea rdi, [rip + tn_ext]
    mov rsi, tn_ext_e - tn_ext
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_ext]
    mov rsi, tn_ext_e - tn_ext
    call record_fail
    ret

test_transactional_and_deflate:
    // 1. Transactional rollback: valid rect followed by invalid command MUST return error AND keep sentinel untouched!
    mov edi, 32
    mov esi, 32
    mov edx, TX_SENTINEL
    call init_surf

    lea rdi, [rip + gvec_bad_tx]
    mov rsi, gvec_bad_tx_e - gvec_bad_tx
    mov edx, 32
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jz .fail

    // Check ALL 32*32 destination pixels remain exact TX_SENTINEL!
    lea rsi, [rip + canvas_buf]
    mov ecx, 32 * 32
.tx_chk:
    cmp dword [rsi], TX_SENTINEL
    jne .fail
    add rsi, 4
    dec ecx
    jnz .tx_chk

    // 2. Deflate round-trip: compress gvec_winding via deflate.deflate_compress, render with RENDER_DEFLATE!
    lea rdi, [rip + gvec_winding]
    mov rsi, gvec_winding_e - gvec_winding
    lea rdx, [rip + file_buf]
    mov rcx, FILE_BUF_CAP
    lea r8, [rip + scratch_buf]
    call deflate.deflate_compress
    test rdx, rdx
    jz .fail
    push rax                        // compressed len

    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    pop rsi
    lea rdi, [rip + file_buf]
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    mov r8d, vector.RENDER_DEFLATE
    call render_doc_helper
    test eax, eax
    jnz .fail

    mov edi, 16
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail

    lea rdi, [rip + tn_tx]
    mov rsi, tn_tx_e - tn_tx
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_tx]
    mov rsi, tn_tx_e - tn_tx
    call record_fail
    ret

test_arc_micro_and_small_lam:
    // 7a. Micro-arc (lam == 0 in Q16) & sub-ULP micro-arc must NOT explode into 180/360 deg semicircles!
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_micro_arc]
    mov rsi, gvec_micro_arc_e - gvec_micro_arc
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Interior (32, 32) must be white
    mov edi, 32
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    // Exterior pixels where old lam==0 semicircle exploded MUST remain black!
    mov edi, 56
    mov esi, 20
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    mov edi, 32
    mov esi, 6
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    mov edi, 10
    mov esi, 20
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    // 7b. Small-lam arc (chord=1, r=40 -> sagitta=0.003 px): must stay flat without bulging!
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_small_lam_arc]
    mov rsi, gvec_small_lam_arc_e - gvec_small_lam_arc
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Interior (32, 42) must be white
    mov edi, 32
    mov esi, 42
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 2px above chord at (32, 30) must remain black (no small-lam bulge!)
    mov edi, 32
    mov esi, 30
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    lea rdi, [rip + tn_arc_reg]
    mov rsi, tn_arc_reg_e - tn_arc_reg
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_arc_reg]
    mov rsi, tn_arc_reg_e - tn_arc_reg
    call record_fail
    ret

test_cubic_and_small_det_invert:
    // 8a. flatten_cubic 4x tolerance regression:
    //     Cubic arch from (0,32) with c1=(0,31.6667), c2=(64,31.6667), end=(64,32) has |3*y1-2*y0-y3| = 1.0 px
    //     and midpoint y(0.5) = 31.75 (0.25 px into row y=31). Old tol16 (=1.0) skipped subdivision completely!
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_cubic_tol]
    mov rsi, gvec_cubic_tol_e - gvec_cubic_tol
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Pixel (32, 31) MUST have non-trivial AA coverage (> 80 in linear-light sRGB) from the 0.25px arch!
    mov edi, 32
    mov esi, 31
    mov edx, 64
    call get_px
    and eax, 0xFF
    cmp eax, 80
    jb .fail

    // 8b. Small-determinant mat_invert regression (scale 0.002 0.002 -> a=d=131 Q16, old det truncated to 0 -> identity!):
    //     Gradient runs from local x=0 (#FF0000) to x=32000 (#0000FF), mapped onto [0..64] via scale 0.002.
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_small_det]
    mov rsi, gvec_small_det_e - gvec_small_det
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    // Left (8, 32): red-dominant (R > 200, B < 160)
    mov edi, 8
    mov esi, 32
    mov edx, 64
    call get_px
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF                   // R
    and eax, 0xFF                   // B
    cmp ecx, 200
    jb .fail
    cmp eax, 160
    ja .fail

    // Right (56, 32): blue-dominant (B > 200, R < 160) — old identity fallback produced pure red here!
    mov edi, 56
    mov esi, 32
    mov edx, 64
    call get_px
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF                   // R
    and eax, 0xFF                   // B
    cmp eax, 200
    jb .fail
    cmp ecx, 160
    ja .fail

    lea rdi, [rip + tn_cub_inv]
    mov rsi, tn_cub_inv_e - tn_cub_inv
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_cub_inv]
    mov rsi, tn_cub_inv_e - tn_cub_inv
    call record_fail
    ret

test_subpixel_blur_rounding:
    // 9a. blur 0.25 (< 0.5px) rounds to 0 -> crisp edge, zero bleed at (15, 32)
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_blur_sub]
    mov rsi, gvec_blur_sub_e - gvec_blur_sub
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    mov edi, 15
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    mov edi, 16
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 9b. blur 0.5 (>= 0.5px) rounds to 1 -> visible bleed at (15, 32)
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf

    lea rdi, [rip + gvec_blur_half]
    mov rsi, gvec_blur_half_e - gvec_blur_half
    mov edx, 64
    mov ecx, 0xFFFFFFFF
    xor r8d, r8d
    call render_doc_helper
    test eax, eax
    jnz .fail

    mov edi, 15
    mov esi, 32
    mov edx, 64
    call get_px
    and eax, 0xFF
    test eax, eax
    jz .fail

    lea rdi, [rip + tn_blur_sub]
    mov rsi, tn_blur_sub_e - tn_blur_sub
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_blur_sub]
    mov rsi, tn_blur_sub_e - tn_blur_sub
    call record_fail
    ret

test_surface_bordered_box_ex:
    // 10a. Per-corner radii (TL=10, TR=0, BR=6, BL=0) + 3px border + inner highlight at ry==3
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF202020
    call init_surf

    lea rsi, [rip + corner_box_spec]
    mov dword [rsi + surface.CornerBoxSpec.x], 4
    mov dword [rsi + surface.CornerBoxSpec.y], 4
    mov dword [rsi + surface.CornerBoxSpec.width], 56
    mov dword [rsi + surface.CornerBoxSpec.height], 56
    mov dword [rsi + surface.CornerBoxSpec.radius_tl], 10
    mov dword [rsi + surface.CornerBoxSpec.radius_tr], 0
    mov dword [rsi + surface.CornerBoxSpec.radius_br], 6
    mov dword [rsi + surface.CornerBoxSpec.radius_bl], 0
    mov dword [rsi + surface.CornerBoxSpec.fill_top_argb], 0xFF406080
    mov dword [rsi + surface.CornerBoxSpec.fill_bottom_argb], 0xFF406080
    mov dword [rsi + surface.CornerBoxSpec.border_argb], 0xFF101010
    mov dword [rsi + surface.CornerBoxSpec.border_width_px], 3
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], 0
    mov dword [rsi + surface.CornerBoxSpec.inner_highlight_argb], 0xFFFFFFFF

    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    // TL (4, 4) rounded -> untouched background 0xFF202020
    mov edi, 4
    mov esi, 4
    mov edx, 64
    call get_px
    cmp eax, 0xFF202020
    jne .fail
    // TR (59, 4) square -> border 0xFF101010
    mov edi, 59
    mov esi, 4
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    // BR (59, 59) rounded -> untouched background 0xFF202020
    mov edi, 59
    mov esi, 59
    mov edx, 64
    call get_px
    cmp eax, 0xFF202020
    jne .fail
    // BL (4, 59) square -> border 0xFF101010
    mov edi, 4
    mov esi, 59
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    // 3px top border: (32, 4), (32, 5), (32, 6) == 0xFF101010
    mov edi, 32
    mov esi, 4
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 32
    mov esi, 6
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    // Inner top highlight right inside 3px border at (32, 7) == 0xFFFFFFFF
    mov edi, 32
    mov esi, 7
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail
    // Interior (32, 32) == 0xFF406080
    mov edi, 32
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFF406080
    jne .fail

    // 10b. Linked-button border_sides_mask (TOP|RIGHT|BOTTOM = 0x7, skipping LEFT seam) + 2px border
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF202020
    call init_surf

    lea rsi, [rip + corner_box_spec]
    mov dword [rsi + surface.CornerBoxSpec.x], 10
    mov dword [rsi + surface.CornerBoxSpec.y], 10
    mov dword [rsi + surface.CornerBoxSpec.width], 40
    mov dword [rsi + surface.CornerBoxSpec.height], 30
    mov dword [rsi + surface.CornerBoxSpec.radius_tl], 0
    mov dword [rsi + surface.CornerBoxSpec.radius_tr], 6
    mov dword [rsi + surface.CornerBoxSpec.radius_br], 6
    mov dword [rsi + surface.CornerBoxSpec.radius_bl], 0
    mov dword [rsi + surface.CornerBoxSpec.fill_top_argb], 0xFFE0E0E0
    mov dword [rsi + surface.CornerBoxSpec.fill_bottom_argb], 0xFFE0E0E0
    mov dword [rsi + surface.CornerBoxSpec.border_argb], 0xFF101010
    mov dword [rsi + surface.CornerBoxSpec.border_width_px], 2
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], 7
    mov dword [rsi + surface.CornerBoxSpec.inner_highlight_argb], 0

    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    // Left edge (10, 25) and (11, 25) MUST be fill (no left border!)
    mov edi, 10
    mov esi, 25
    mov edx, 64
    call get_px
    cmp eax, 0xFFE0E0E0
    jne .fail
    mov edi, 11
    mov esi, 25
    mov edx, 64
    call get_px
    cmp eax, 0xFFE0E0E0
    jne .fail
    // Top (30, 11), Right (48, 25), Bottom (30, 38) MUST be 2px border 0xFF101010
    mov edi, 30
    mov esi, 11
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 48
    mov esi, 25
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 30
    mov esi, 38
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail
    // TR (49, 10) rounded -> background 0xFF202020; TL (10, 10) square -> top border 0xFF101010
    mov edi, 49
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF202020
    jne .fail
    mov edi, 10
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF101010
    jne .fail

    lea rdi, [rip + tn_box_ex]
    mov rsi, tn_box_ex_e - tn_box_ex
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_box_ex]
    mov rsi, tn_box_ex_e - tn_box_ex
    call record_fail
    ret

run_builtin_tests:
    lea rdi, [rip + s_banner]
    mov rsi, s_banner_e - s_banner
    call print_str

    call test_primitives_and_winding
    call test_curves_arcs_strokes
    call test_gradients_linear_srgb_conic
    call test_clip_layer_define_tint
    call test_effects_mask_raster
    call test_transactional_and_deflate
    call test_arc_micro_and_small_lam
    call test_cubic_and_small_det_invert
    call test_subpixel_blur_rounding
    call test_surface_bordered_box_ex

    mov rax, qword [rip + n_fail]
    test rax, rax
    jnz .fail
    lea rdi, [rip + s_all_ok]
    mov rsi, s_all_ok_e - s_all_ok
    call print_str
    xor rdi, rdi
    call linux.exit
.fail:
    lea rdi, [rip + s_some_fail]
    mov rsi, s_some_fail_e - s_some_fail
    call print_str
    mov rdi, 1
    call linux.exit

// ============================================================================
// CLI Entry Point
// ============================================================================

_start:
    mov r12, qword [rsp]            // argc
    lea r13, [rsp + 8]              // argv
    and rsp, -16                    // ensure 16-byte stack alignment for C ABI

    cmp r12, 1
    jbe run_builtin_tests

    // Initialize CLI options
    mov qword [rip + opt_pack], 0
    mov qword [rip + opt_icon], 0
    mov qword [rip + opt_file], 0
    mov qword [rip + opt_ppm], 0
    mov qword [rip + opt_size], 64
    mov dword [rip + opt_tint], 0xFF333333
    mov dword [rip + opt_flags], 0
    mov dword [rip + opt_val_only], 0
    mov dword [rip + opt_check_tx], 0

    // Parse argv[1 .. argc-1]
    mov rbx, 1
.arg_lp:
    cmp rbx, r12
    jae .arg_done
    mov r14, qword [r13 + rbx * 8]

    mov rdi, r14
    lea rsi, [rip + flag_pack]
    call cstr_eq
    test eax, eax
    jnz .take_pack

    mov rdi, r14
    lea rsi, [rip + flag_icon]
    call cstr_eq
    test eax, eax
    jnz .take_icon

    mov rdi, r14
    lea rsi, [rip + flag_file]
    call cstr_eq
    test eax, eax
    jnz .take_file

    mov rdi, r14
    lea rsi, [rip + flag_size]
    call cstr_eq
    test eax, eax
    jnz .take_size

    mov rdi, r14
    lea rsi, [rip + flag_tint]
    call cstr_eq
    test eax, eax
    jnz .take_tint

    mov rdi, r14
    lea rsi, [rip + flag_ppm]
    call cstr_eq
    test eax, eax
    jnz .take_ppm

    mov rdi, r14
    lea rsi, [rip + flag_val]
    call cstr_eq
    test eax, eax
    jnz .set_val

    mov rdi, r14
    lea rsi, [rip + flag_tx]
    call cstr_eq
    test eax, eax
    jnz .set_tx

    mov rdi, r14
    lea rsi, [rip + flag_stretch]
    call cstr_eq
    test eax, eax
    jnz .set_stretch

    inc rbx
    jmp .arg_lp

.take_pack:
    inc rbx
    cmp rbx, r12
    jae .cli_bad
    mov rax, qword [r13 + rbx * 8]
    mov qword [rip + opt_pack], rax
    inc rbx
    jmp .arg_lp
.take_icon:
    inc rbx
    cmp rbx, r12
    jae .cli_bad
    mov rax, qword [r13 + rbx * 8]
    mov qword [rip + opt_icon], rax
    inc rbx
    jmp .arg_lp
.take_file:
    inc rbx
    cmp rbx, r12
    jae .cli_bad
    mov rax, qword [r13 + rbx * 8]
    mov qword [rip + opt_file], rax
    inc rbx
    jmp .arg_lp
.take_size:
    inc rbx
    cmp rbx, r12
    jae .cli_bad
    mov rdi, qword [r13 + rbx * 8]
    call parse_u64_dec
    mov qword [rip + opt_size], rax
    inc rbx
    jmp .arg_lp
.take_tint:
    inc rbx
    cmp rbx, r12
    jae .cli_bad
    mov rdi, qword [r13 + rbx * 8]
    call parse_hex_argb
    mov dword [rip + opt_tint], eax
    inc rbx
    jmp .arg_lp
.take_ppm:
    inc rbx
    cmp rbx, r12
    jae .cli_bad
    mov rax, qword [r13 + rbx * 8]
    mov qword [rip + opt_ppm], rax
    inc rbx
    jmp .arg_lp
.set_val:
    mov dword [rip + opt_val_only], 1
    inc rbx
    jmp .arg_lp
.set_tx:
    mov dword [rip + opt_check_tx], 1
    inc rbx
    jmp .arg_lp
.set_stretch:
    or dword [rip + opt_flags], vector.RENDER_STRETCH
    inc rbx
    jmp .arg_lp

.arg_done:
    // Dispatch: --pack vs --file
    mov rdi, qword [rip + opt_pack]
    test rdi, rdi
    jnz .mode_pack
    mov rdi, qword [rip + opt_file]
    test rdi, rdi
    jnz .mode_file
.cli_bad:
    mov rdi, 2
    call linux.exit

// ---- Mode: --pack <gvp> --icon <name> ----
.mode_pack:
    lea rsi, [rip + file_buf]
    mov rdx, FILE_BUF_CAP
    call read_entire_file
    test rax, rax
    js .cli_bad
    mov r14, rax                    // pack_len

    mov rdi, qword [rip + opt_icon]
    test rdi, rdi
    jz .cli_bad
    call cstr_len
    mov rcx, rax                    // name_len

    lea rdi, [rip + file_buf]
    mov rsi, r14
    mov rdx, qword [rip + opt_icon]
    lea r8, [rip + pack_entry]
    call vector.pack_find
    test eax, eax
    jnz .print_err_code

    // Set src_ptr / src_len / deflate flag from pack_entry
    lea rbx, [rip + pack_entry]
    mov r14, qword [rbx + vector.PackEntry.payload_ptr]
    mov r15d, dword [rbx + vector.PackEntry.payload_len]
    movzx eax, byte [rbx + vector.PackEntry.kind]
    cmp eax, vector.PACK_KIND_DEFLATE
    jne .pack_render
    or dword [rip + opt_flags], vector.RENDER_DEFLATE
.pack_render:
    jmp .do_render_src

// ---- Mode: --file <gvec> ----
.mode_file:
    lea rsi, [rip + file_buf]
    mov rdx, FILE_BUF_CAP
    call read_entire_file
    test rax, rax
    js .cli_bad
    lea r14, [rip + file_buf]
    mov r15, rax

    // Check --validate-only
    cmp dword [rip + opt_val_only], 0
    je .do_render_src

    mov rdi, r14
    mov rsi, r15
    lea rdx, [rip + diag_buf]
    call vector.validate
    test eax, eax
    jnz .print_err_diag

    lea rdi, [rip + s_ok]
    mov rsi, s_ok_e - s_ok
    call print_str
    xor rdi, rdi
    call linux.exit

.do_render_src:
    mov rax, qword [rip + opt_size]
    cmp rax, 1
    jb .cli_bad
    cmp rax, MAX_DIM
    ja .cli_bad
    mov edi, eax
    mov esi, eax
    xor edx, edx
    cmp dword [rip + opt_check_tx], 0
    je .clr_go
    mov edx, TX_SENTINEL
.clr_go:
    call init_surf

    mov rdi, r14
    mov rsi, r15
    mov edx, dword [rip + opt_size]
    mov ecx, dword [rip + opt_tint]
    mov r8d, dword [rip + opt_flags]
    call render_doc_helper
    test eax, eax
    jnz .render_failed

    // Print OK + nonzero pixel count
    lea rdi, [rip + s_ok_px]
    mov rsi, s_ok_px_e - s_ok_px
    call print_str
    mov edi, dword [rip + opt_size]
    mov esi, edi
    call count_nonzero_px
    mov rdi, rax
    call print_u64
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str

    // Optional --out-ppm
    mov rdi, qword [rip + opt_ppm]
    test rdi, rdi
    jz .exit_ok
    lea rsi, [rip + canvas_buf]
    mov edx, dword [rip + opt_size]
    mov ecx, edx
    call write_ppm_file
    test eax, eax
    jnz .cli_bad
.exit_ok:
    xor rdi, rdi
    call linux.exit

.render_failed:
    push rax
    // If --check-tx: verify EVERY pixel of destination surface is still TX_SENTINEL!
    cmp dword [rip + opt_check_tx], 0
    je .skip_tx_chk
    mov eax, dword [rip + opt_size]
    imul eax, eax
    mov ecx, eax
    lea rsi, [rip + canvas_buf]
.tx_v_lp:
    cmp dword [rsi], TX_SENTINEL
    jne .tx_corrupt
    add rsi, 4
    dec ecx
    jnz .tx_v_lp
.skip_tx_chk:
    pop rax
    jmp .print_err_diag

.tx_corrupt:
    lea rdi, [rip + s_tx_bad]
    mov rsi, s_tx_bad_e - s_tx_bad
    call print_str
    mov rdi, 99
    call linux.exit

.print_err_code:
    push rax
    lea rdi, [rip + s_err_code]
    mov rsi, s_err_code_e - s_err_code
    call print_str
    pop rdi
    call print_u64
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    mov rdi, 1
    call linux.exit

.print_err_diag:
    push rax
    lea rdi, [rip + s_err_code]
    mov rsi, s_err_code_e - s_err_code
    call print_str
    pop rdi
    push rdi
    call print_u64
    lea rdi, [rip + s_err_lc]
    mov rsi, s_err_lc_e - s_err_lc
    call print_str
    mov edi, dword [rip + diag_buf + vector.Diagnostic.line]
    call print_u64
    lea rdi, [rip + s_err_col]
    mov rsi, s_err_col_e - s_err_col
    call print_str
    mov edi, dword [rip + diag_buf + vector.Diagnostic.column]
    call print_u64
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    pop rdi
    test rdi, rdi
    jnz .ex1
    mov rdi, 1
.ex1:
    call linux.exit

// ============================================================================
// Emitted Library Code & Read-Only Data
// ============================================================================

emit linux.text
emit codec.text
emit deflate.text
emit png.text
emit blit.text
emit ppm.text
emit math.text
emit color.text
emit surface.text
emit effects.text
emit vector.text

align 8
emit codec.rodata
emit deflate.rodata
emit png.rodata
emit math.rodata
emit color.rodata
emit vector.rodata

// ============================================================================
// Built-In GVEC v1 Test Fixtures & Strings
// ============================================================================

align 8
gvec_winding:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "fill #FF0000\n"
    byte "winding nonzero\n"
    byte "path\n"
    byte "    move 4 16\n"
    byte "    line 28 16\n"
    byte "    line 28 48\n"
    byte "    line 4 48\n"
    byte "    close\n"
    byte "    move 10 22\n"
    byte "    line 22 22\n"
    byte "    line 22 42\n"
    byte "    line 10 42\n"
    byte "    close\n"
    byte "end\n"
    byte "fill #00FF00\n"
    byte "winding evenodd\n"
    byte "path\n"
    byte "    move 34 16\n"
    byte "    line 62 16\n"
    byte "    line 62 48\n"
    byte "    line 34 48\n"
    byte "    close\n"
    byte "    move 40 22\n"
    byte "    line 56 22\n"
    byte "    line 56 42\n"
    byte "    line 40 42\n"
    byte "    close\n"
    byte "end\n"
gvec_winding_e:

gvec_shapes:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "fill #FF0000\n"
    byte "roundrect 4 4 24 24 6\n"
    byte "fill #0000FF\n"
    byte "circle 48 16 10\n"
    byte "fill #FFFFFF\n"
    byte "squircle 4 36 24 24 8\n"
    byte "fill #FFFF00\n"
    byte "polygon 48 36 60 58 36 58\n"
gvec_shapes_e:

gvec_strokes:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "fill none\n"
    byte "stroke #FFFFFF\n"
    byte "width 4\n"
    byte "cap butt\n"
    byte "dash 0 8 8\n"
    byte "path\n"
    byte "    M 4 10\n"
    byte "    L 60 10\n"
    byte "end\n"
    byte "dash none\n"
    byte "stroke #FF8800\n"
    byte "width 3\n"
    byte "join miter\n"
    byte "miter 2\n"
    byte "path\n"
    byte "    move 6 24\n"
    byte "    quad 18 16 30 28\n"
    byte "    cubic 36 34 46 18 58 26\n"
    byte "end\n"
    byte "stroke #00FFFF\n"
    byte "width 8\n"
    byte "cap round\n"
    byte "path\n"
    byte "    move 16 52\n"
    byte "    line 16 52\n"
    byte "end\n"
    byte "fill #00FF00\n"
    byte "stroke none\n"
    byte "path\n"
    byte "    move 36 48\n"
    byte "    arc 12 12 0 1 1 60 48\n"
    byte "    close\n"
    byte "end\n"
gvec_strokes_e:

gvec_grads:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "linear lin_bw 0 0 64 0\n"
    byte "    stop 0 #000000\n"
    byte "    stop 1 #FFFFFF\n"
    byte "end\n"
    byte "linear srgb_bw 0 0 64 0\n"
    byte "    space srgb\n"
    byte "    stop 0 #000000\n"
    byte "    stop 1 #FFFFFF\n"
    byte "end\n"
    byte "radial glow 16 48 14\n"
    byte "    stop 0 #FFFFFF\n"
    byte "    stop 1 #000000\n"
    byte "end\n"
    byte "conic wheel 48 48 0\n"
    byte "    stop 0 #FF0000\n"
    byte "    stop 0.5 #0000FF\n"
    byte "    stop 1 #FF0000\n"
    byte "end\n"
    byte "fill @lin_bw\n"
    byte "rect 0 0 64 16\n"
    byte "fill @srgb_bw\n"
    byte "rect 0 16 64 16\n"
    byte "fill @glow\n"
    byte "rect 0 32 32 32\n"
    byte "fill @wheel\n"
    byte "rect 32 32 32 32\n"
gvec_grads_e:

gvec_struct:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "define green_box\n"
    byte "    fill #00FF00\n"
    byte "    rect 0 0 16 16\n"
    byte "end\n"
    byte "clip nonzero\n"
    byte "    move 8 8\n"
    byte "    line 24 8\n"
    byte "    line 24 24\n"
    byte "    line 8 24\n"
    byte "    close\n"
    byte "end\n"
    byte "fill current\n"
    byte "rect 0 0 32 32\n"
    byte "unclip\n"
    byte "layer 32 0 32 32 0.5\n"
    byte "    fill #FFFFFF\n"
    byte "    rect 36 4 16 24\n"
    byte "    rect 40 8 16 16\n"
    byte "end\n"
    byte "push\n"
    byte "translate 40 40\n"
    byte "draw @green_box\n"
    byte "pop\n"
gvec_struct_e:

gvec_ext:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "shadow 4 4 2 #00000080\n"
    byte "fill #FF0000\n"
    byte "rect 8 8 16 16\n"
    byte "shadow none\n"
    byte "blur 2\n"
    byte "fill #0000FF\n"
    byte "rect 40 8 12 12\n"
    byte "blur 0\n"
    byte "fill #FF0000\n"
    byte "rect 8 36 16 16\n"
    byte "blend multiply\n"
    byte "fill #00FF00\n"
    byte "rect 8 36 16 16\n"
    byte "blend source-over\n"
    byte "mask 36 36 24 24\n"
    byte "    fill #FFFFFF\n"
    byte "    circle 48 48 8\n"
    byte "content\n"
    byte "    fill #0000FF\n"
    byte "    rect 36 36 24 24\n"
    byte "end\n"
gvec_ext_e:

// Valid 1x1 opaque red (#FF0000) PNG base64
gvec_png:
    byte "gvec 1\n"
    byte "canvas 16 16\n"
    byte "raster red1 png\n"
    byte "    iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC\n"
    byte "end\n"
    byte "image @red1 0 0 16 16\n"
gvec_png_e:

gvec_bad_tx:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "fill #FF0000\n"
    byte "rect 0 0 32 32\n"
    byte "unknown_bad_cmd 1 2 3\n"
gvec_bad_tx_e:

gvec_micro_arc:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "fill #FFFFFF\n"
    byte "path\n"
    byte "    move 20 20\n"
    byte "    line 44 20\n"
    byte "    arc 20 20 0 0 0 44.01 20.01\n"
    byte "    line 44 44\n"
    byte "    arc 50 50 0 0 1 43.9999 44\n"
    byte "    line 20 44\n"
    byte "    close\n"
    byte "end\n"
gvec_micro_arc_e:

gvec_small_lam_arc:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "fill #FFFFFF\n"
    byte "path\n"
    byte "    move 20 32\n"
    byte "    line 31.5 32\n"
    byte "    arc 40 40 0 0 1 32.5 32\n"
    byte "    line 44 32\n"
    byte "    line 44 52\n"
    byte "    line 20 52\n"
    byte "    close\n"
    byte "end\n"
gvec_small_lam_arc_e:

gvec_cubic_tol:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "fill #FFFFFF\n"
    byte "path\n"
    byte "    move 0 32\n"
    byte "    cubic 0 31.6667 64 31.6667 64 32\n"
    byte "    line 64 48\n"
    byte "    line 0 48\n"
    byte "    close\n"
    byte "end\n"
gvec_cubic_tol_e:

gvec_small_det:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "linear wide 0 0 32000 0\n"
    byte "    stop 0 #FF0000\n"
    byte "    stop 1 #0000FF\n"
    byte "end\n"
    byte "push\n"
    byte "scale 0.002 0.002\n"
    byte "fill @wide\n"
    byte "rect 0 0 32000 32000\n"
    byte "pop\n"
gvec_small_det_e:

gvec_blur_sub:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "blur 0.25\n"
    byte "fill #FFFFFF\n"
    byte "rect 16 16 32 32\n"
gvec_blur_sub_e:

gvec_blur_half:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "blur 0.5\n"
    byte "fill #FFFFFF\n"
    byte "rect 16 16 32 32\n"
gvec_blur_half_e:

s_banner:       byte "=== GVEC v1 (user/lib/gfx/vector*.asm) Built-In Host Verification ===\n"
s_banner_e:
s_pass:         byte "[PASS] "
s_fail:         byte "[FAIL] "
s_nl:           byte "\n"
s_all_ok:       byte "=== ALL 6 GVEC BUILT-IN HOST TESTS PASSED ===\n"
s_all_ok_e:
s_some_fail:    byte "=== SOME GVEC BUILT-IN HOST TESTS FAILED ===\n"
s_some_fail_e:
s_ok:           byte "OK\n"
s_ok_e:
s_ok_px:        byte "OK nonzero="
s_ok_px_e:
s_err_code:     byte "ERR code="
s_err_code_e:
s_err_lc:       byte " line="
s_err_lc_e:
s_err_col:      byte " col="
s_err_col_e:
s_tx_bad:       byte "TX_CORRUPTED\n"
s_tx_bad_e:

tn_prim:        byte "1. primitives & winding (rect, roundrect, squircle, circle, polygon, nonzero vs evenodd)"
tn_prim_e:
tn_stroke:      byte "2. curves, arcs & strokes (quad, cubic, arc, dash, miter, zero-len round cap)"
tn_stroke_e:
tn_grads:       byte "3. gradients (linear-light vs space srgb midpoint, radial glow, conic wheel)"
tn_grads_e:
tn_struct:      byte "4. clip/unclip, isolated layer alpha, define/draw replay & symbolic current tint"
tn_struct_e:
tn_ext:         byte "5. extended effects (shadow, blur, blend multiply, mask/content, embedded PNG raster)"
tn_ext_e:
tn_tx:          byte "6. transactional rollback on error & RENDER_DEFLATE decompression round-trip"
tn_tx_e:
tn_arc_reg:     byte "7. regression: flatten_arc lam==0 micro-arc & small-lam precision (no semicircle/bulge)"
tn_arc_reg_e:
tn_cub_inv:     byte "8. regression: flatten_cubic tol4 flatness & small-det mat_invert (scale 0.002)"
tn_cub_inv_e:
tn_blur_sub:    byte "9. regression: sub-pixel blur rounding (<0.5px crisp, >=0.5px blurs)"
tn_blur_sub_e:
tn_box_ex:      byte "10. regression: surface.draw_bordered_box_ex (per-corner radii, multi-px border, side mask)"
tn_box_ex_e:

flag_pack:      byte "--pack", 0
flag_icon:      byte "--icon", 0
flag_file:      byte "--file", 0
flag_size:      byte "--size", 0
flag_tint:      byte "--tint", 0
flag_ppm:       byte "--out-ppm", 0
flag_val:       byte "--validate-only", 0
flag_tx:        byte "--check-tx", 0
flag_stretch:   byte "--stretch", 0

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits)
// ============================================================================

canvas_buf   = text_end
scratch_buf  = canvas_buf + MAX_DIM * MAX_DIM * 4
file_buf     = scratch_buf + SCRATCH_BYTES
ppm_buf      = file_buf + FILE_BUF_CAP
canvas_surf  = ppm_buf + PPM_BUF_CAP
render_spec  = canvas_surf + 64
diag_buf     = render_spec + 64
pack_entry   = diag_buf + 64
opt_pack     = pack_entry + 64
opt_icon     = opt_pack + 8
opt_file     = opt_icon + 8
opt_ppm      = opt_file + 8
opt_size     = opt_ppm + 8
opt_tint     = opt_size + 8
opt_flags    = opt_tint + 8
opt_val_only = opt_flags + 8
opt_check_tx = opt_val_only + 8
n_pass       = opt_check_tx + 8
n_fail       = n_pass + 8
corner_box_spec = n_fail + 8
mem_end      = corner_box_spec + 4096
