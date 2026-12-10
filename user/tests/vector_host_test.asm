// user/tests/vector_host_test.asm — Native Linux x86_64 Host Test Suite & CLI for GVEC v1 (`user/lib/gfx/vector.asm`)
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/vector_host_test user/tests/vector_host_test.asm
// Usage:
//   ./build/vector_host_test
//   ./build/vector_host_test --pack <gvp> --icon <name> --size <N> [--tint <hex>] [--out-ppm <path>]
//   ./build/vector_host_test --file <gvec> --size <N> [--tint <hex>] [--stretch] [--validate-only] [--check-tx] [--out-ppm <path>]

org 0x400000

import "std/abi/elf64.asm" as elf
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
import "user/tests/host_harness.asm" as harness

MAX_DIM       = 512
SCRATCH_BYTES = 4194304             // 4 MiB scratch arena
FILE_BUF_CAP  = 4194304             // 4 MiB input file buffer
PPM_BUF_CAP   = 1048576             // 1 MiB PPM output buffer
TX_SENTINEL   = 0xFF123456

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// String & Number Parsing Helpers
// ============================================================================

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
    mov rdx, rdi                    // total bytes to write
    mov rdi, r12
    lea rsi, [rip + ppm_buf]
    call harness.write_entire_file
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// record_pass(rdi=name, rsi=len)
record_pass:
    inc qword [rip + n_pass]
    jmp harness.report_pass

// record_fail(rdi=name, rsi=len)
record_fail:
    inc qword [rip + n_fail]
    jmp harness.report_fail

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
    call blit.surface_init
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

// inspect_doc_helper(rdi=src_ptr, rsi=src_len, edx=flags, ecx=use_scratch) -> eax=err
inspect_doc_helper:
    lea r9, [rip + render_spec]
    mov qword [r9 + vector.RenderSpec.src_ptr], rdi
    mov qword [r9 + vector.RenderSpec.src_len], rsi
    xor eax, eax
    mov qword [r9 + vector.RenderSpec.scratch_ptr], rax
    mov qword [r9 + vector.RenderSpec.scratch_len], rax
    test ecx, ecx
    jz .no_scr
    lea rax, [rip + scratch_buf]
    mov qword [r9 + vector.RenderSpec.scratch_ptr], rax
    mov qword [r9 + vector.RenderSpec.scratch_len], SCRATCH_BYTES
.no_scr:
    mov dword [r9 + vector.RenderSpec.flags], edx
    lea rax, [rip + diag_buf]
    mov qword [r9 + vector.RenderSpec.out_diag], rax
    mov rdi, r9
    lea rsi, [rip + doc_info_buf]
    call vector.inspect
    ret

// frame_at_helper(rdi=src_ptr, rsi=src_len, edx=time_ms) -> eax=err
frame_at_helper:
    lea r9, [rip + render_spec]
    mov qword [r9 + vector.RenderSpec.src_ptr], rdi
    mov qword [r9 + vector.RenderSpec.src_len], rsi
    xor eax, eax
    mov qword [r9 + vector.RenderSpec.scratch_ptr], rax
    mov qword [r9 + vector.RenderSpec.scratch_len], rax
    mov dword [r9 + vector.RenderSpec.flags], eax
    lea rax, [rip + diag_buf]
    mov qword [r9 + vector.RenderSpec.out_diag], rax
    mov rdi, r9
    mov esi, edx
    lea rdx, [rip + frame_timing_buf]
    call vector.frame_at
    ret

// render_at_helper(rdi=src_ptr, rsi=src_len, edx=size, ecx=time_ms, r8d=frame_idx) -> eax=err
render_at_helper:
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
    mov dword [r9 + vector.RenderSpec.tint_argb], 0xFFFFFFFF
    mov dword [r9 + vector.RenderSpec.flags], 0
    lea rax, [rip + diag_buf]
    mov qword [r9 + vector.RenderSpec.out_diag], rax

    lea rdi, [rip + canvas_surf]
    mov rsi, r9
    mov edx, ecx
    mov ecx, r8d
    call vector.render_at
    ret

// check_tx_sentinel(edi=size) -> eax=1 all TX_SENTINEL, 0 corrupted
check_tx_sentinel:
    imul edi, edi
    lea rsi, [rip + canvas_buf]
.lp:
    test edi, edi
    jz .ok
    cmp dword [rsi], TX_SENTINEL
    jne .bad
    add rsi, 4
    dec edi
    jmp .lp
.ok:
    mov eax, 1
    ret
.bad:
    xor eax, eax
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

    // 2. Deflate round-trip: compress gvec_winding via deflate.compress, render with RENDER_DEFLATE!
    lea rdi, [rip + gvec_winding]
    mov rsi, gvec_winding_e - gvec_winding
    lea rdx, [rip + file_buf]
    mov ecx, FILE_BUF_CAP
    lea r8, [rip + scratch_buf]
    call deflate.compress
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

// ============================================================================
// Wave 1A: Animated GVEC (Spec 13 §13) Unit Tests
// ============================================================================

test_anim_hotspot_and_inspect:
    // 11a. Valid hotspot 4.5 12.25 with scratch_ptr = 0 (uncompressed inspect!)
    lea rdi, [rip + gvec_hotspot_ok]
    mov rsi, gvec_hotspot_ok_e - gvec_hotspot_ok
    xor edx, edx
    xor ecx, ecx                    // scratch_ptr = 0!
    call inspect_doc_helper
    test eax, eax
    jnz .fail

    lea rbx, [rip + doc_info_buf]
    mov rax, 64 << 16
    cmp qword [rbx + vector.DocumentInfo.canvas_w_q16], rax
    jne .fail
    cmp qword [rbx + vector.DocumentInfo.canvas_h_q16], rax
    jne .fail
    mov rax, (4 << 16) + 32768      // 4.5 Q16
    cmp qword [rbx + vector.DocumentInfo.hotspot_x_q16], rax
    jne .fail
    mov rax, (12 << 16) + 16384     // 12.25 Q16
    cmp qword [rbx + vector.DocumentInfo.hotspot_y_q16], rax
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.frame_count], 1
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.total_duration_ms], 0
    jne .fail
    cmp word [rbx + vector.DocumentInfo.loop_mode], vector.LOOP_INFINITE
    jne .fail
    cmp word [rbx + vector.DocumentInfo.loop_count], 0
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.flags], vector.DOC_FLAG_HAS_HOTSPOT
    jne .fail

    // 11b. Compressed RENDER_DEFLATE inspect round-trip
    lea rdi, [rip + gvec_hotspot_ok]
    mov rsi, gvec_hotspot_ok_e - gvec_hotspot_ok
    lea rdx, [rip + file_buf]
    mov ecx, FILE_BUF_CAP
    lea r8, [rip + scratch_buf]
    call deflate.compress
    test rdx, rdx
    jz .fail
    mov rsi, rax
    lea rdi, [rip + file_buf]
    mov edx, vector.RENDER_DEFLATE
    mov ecx, 1                      // provide scratch_buf for deflate
    call inspect_doc_helper
    test eax, eax
    jnz .fail
    lea rbx, [rip + doc_info_buf]
    mov rax, (4 << 16) + 32768
    cmp qword [rbx + vector.DocumentInfo.hotspot_x_q16], rax
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.flags], vector.DOC_FLAG_HAS_HOTSPOT
    jne .fail

    // 11c. Duplicate hotspot -> ERR_SYNTAX in inspect, validate, and render_at
    lea rdi, [rip + gvec_hotspot_dup]
    mov rsi, gvec_hotspot_dup_e - gvec_hotspot_dup
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_SYNTAX
    jne .fail
    lea rdi, [rip + gvec_hotspot_dup]
    mov rsi, gvec_hotspot_dup_e - gvec_hotspot_dup
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_SYNTAX
    jne .fail

    // 11d. Out-of-range hotspot (2000000 > MAX_COORD) -> ERR_RANGE
    lea rdi, [rip + gvec_hotspot_oor]
    mov rsi, gvec_hotspot_oor_e - gvec_hotspot_oor
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_RANGE
    jne .fail
    lea rdi, [rip + gvec_hotspot_oor]
    mov rsi, gvec_hotspot_oor_e - gvec_hotspot_oor
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_RANGE
    jne .fail

    // 11e. Hotspot after drawing command -> ERR_SYNTAX
    lea rdi, [rip + gvec_hotspot_late]
    mov rsi, gvec_hotspot_late_e - gvec_hotspot_late
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_SYNTAX
    jne .fail
    lea rdi, [rip + gvec_hotspot_late]
    mov rsi, gvec_hotspot_late_e - gvec_hotspot_late
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_SYNTAX
    jne .fail

    lea rdi, [rip + tn_anim_hs]
    mov rsi, tn_anim_hs_e - tn_anim_hs
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_anim_hs]
    mov rsi, tn_anim_hs_e - tn_anim_hs
    call record_fail
    ret

test_anim_frames_and_timing:
    // 12a. Inspect 3-frame discrete animation (delays 40, 60, 100 = 200ms, shared define & gradient)
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    test eax, eax
    jnz .fail
    lea rbx, [rip + doc_info_buf]
    cmp dword [rbx + vector.DocumentInfo.frame_count], 3
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.total_duration_ms], 200
    jne .fail
    cmp word [rbx + vector.DocumentInfo.loop_mode], vector.LOOP_INFINITE
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.flags], vector.DOC_FLAG_HAS_HOTSPOT | vector.DOC_FLAG_ANIM_FRAMES
    jne .fail

    // 12b. frame_at: LOOP_INFINITE boundaries ([40, 60, 100])
    lea rbx, [rip + frame_timing_buf]
    // t=0 -> idx=0, delay=40, next=40, fin=0
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 0
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 0
    jne .fail
    cmp dword [rbx + vector.FrameTiming.delay_ms], 40
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 40
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 0
    jne .fail

    // t=39 -> idx=0, delay=40, next=1, fin=0
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 39
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 0
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 1
    jne .fail

    // t=40 -> idx=1, delay=60, next=60, fin=0
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 40
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 1
    jne .fail
    cmp dword [rbx + vector.FrameTiming.delay_ms], 60
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 60
    jne .fail

    // t=100 -> idx=2, delay=100, next=100, fin=0
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 100
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 2
    jne .fail
    cmp dword [rbx + vector.FrameTiming.delay_ms], 100
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 100
    jne .fail

    // t=250 (wraps 250 % 200 = 50) -> idx=1, delay=60, next=50, fin=0
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 250
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 1
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 50
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 0
    jne .fail

    // 12c. frame_at: LOOP_ONCE ([40, 60, 100])
    // t=150 -> idx=2, delay=100, next=50, fin=0
    lea rdi, [rip + gvec_frames_once]
    mov rsi, gvec_frames_once_e - gvec_frames_once
    mov edx, 150
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 2
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 50
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 0
    jne .fail

    // t=200 -> idx=2, delay=100, next=0xFFFFFFFF, fin=1
    lea rdi, [rip + gvec_frames_once]
    mov rsi, gvec_frames_once_e - gvec_frames_once
    mov edx, 200
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 2
    jne .fail
    cmp dword [rbx + vector.FrameTiming.delay_ms], 100
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 0xFFFFFFFF
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 1
    jne .fail

    // 12d. frame_at: LOOP_PINGPONG ([40, 60, 100] -> F0(40), F1(60), F2(100), F1(60), period=260)
    // t=200 -> idx=1 (reverse interior!), delay=60, next=60, fin=0
    lea rdi, [rip + gvec_frames_pp]
    mov rsi, gvec_frames_pp_e - gvec_frames_pp
    mov edx, 200
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 1
    jne .fail
    cmp dword [rbx + vector.FrameTiming.delay_ms], 60
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 60
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 0
    jne .fail

    // t=259 -> idx=1, next=1, fin=0
    lea rdi, [rip + gvec_frames_pp]
    mov rsi, gvec_frames_pp_e - gvec_frames_pp
    mov edx, 259
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 1
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 1
    jne .fail

    // t=260 -> wraps back to idx=0, delay=40, next=40, fin=0
    lea rdi, [rip + gvec_frames_pp]
    mov rsi, gvec_frames_pp_e - gvec_frames_pp
    mov edx, 260
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 0
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 40
    jne .fail

    // 12e. frame_at & inspect: LOOP_COUNT (loop 2 -> total 400ms)
    lea rdi, [rip + gvec_frames_cnt2]
    mov rsi, gvec_frames_cnt2_e - gvec_frames_cnt2
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    test eax, eax
    jnz .fail
    lea rax, [rip + doc_info_buf]
    cmp word [rax + vector.DocumentInfo.loop_mode], vector.LOOP_COUNT
    jne .fail
    cmp word [rax + vector.DocumentInfo.loop_count], 2
    jne .fail

    // t=240 (2nd cycle, 240 % 200 = 40) -> idx=1, delay=60, next=60, fin=0
    lea rdi, [rip + gvec_frames_cnt2]
    mov rsi, gvec_frames_cnt2_e - gvec_frames_cnt2
    mov edx, 240
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 1
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 60
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 0
    jne .fail

    // t=399 -> idx=2, next=1, fin=0
    lea rdi, [rip + gvec_frames_cnt2]
    mov rsi, gvec_frames_cnt2_e - gvec_frames_cnt2
    mov edx, 399
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 2
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 1
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 0
    jne .fail

    // t=400 -> idx=2, next=0xFFFFFFFF, fin=1
    lea rdi, [rip + gvec_frames_cnt2]
    mov rsi, gvec_frames_cnt2_e - gvec_frames_cnt2
    mov edx, 400
    call frame_at_helper
    test eax, eax
    jnz .fail
    cmp dword [rbx + vector.FrameTiming.frame_index], 2
    jne .fail
    cmp dword [rbx + vector.FrameTiming.next_change_ms], 0xFFFFFFFF
    jne .fail
    cmp dword [rbx + vector.FrameTiming.finished], 1
    jne .fail

    // 12f. render_at: frame 0 (t=10, FRAME_AUTO) draws left box via shared @dot (red) + shared @bg grad
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 64
    mov ecx, 10
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    // Frame 0: @dot at (8, 32) is red 0xFFFF0000; frame 1 pos (32, 32) is NOT green (blue grad bg!)
    mov edi, 8
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 32
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    je .fail

    // 12g. render_at: frame 1 (t=50, FRAME_AUTO) draws center green box at (32, 32), NOT red at (8, 32)!
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 64
    mov ecx, 50
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    mov edi, 32
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail
    mov edi, 8
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    je .fail

    // 12h. render_at: explicit frame_idx=2 draws right yellow box at (52, 32); frame_idx=3 returns ERR_RANGE!
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 64
    mov ecx, 0
    mov r8d, 2
    call render_at_helper
    test eax, eax
    jnz .fail
    mov edi, 52
    mov esi, 32
    mov edx, 64
    call get_px
    cmp eax, 0xFFFFFF00
    jne .fail

    lea rdi, [rip + gvec_frames_inf]
    mov rsi, gvec_frames_inf_e - gvec_frames_inf
    mov edx, 64
    mov ecx, 0
    mov r8d, 3
    call render_at_helper
    cmp eax, vector.ERR_RANGE
    jne .fail

    lea rdi, [rip + tn_anim_fr]
    mov rsi, tn_anim_fr_e - tn_anim_fr
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_anim_fr]
    mov rsi, tn_anim_fr_e - tn_anim_fr
    call record_fail
    ret

test_anim_continuous_transforms:
    // 13a. inspect continuous doc: duration 1000, loop once, DOC_FLAG_ANIM_CONTINUOUS
    lea rdi, [rip + gvec_cont_xform]
    mov rsi, gvec_cont_xform_e - gvec_cont_xform
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    test eax, eax
    jnz .fail
    lea rbx, [rip + doc_info_buf]
    cmp dword [rbx + vector.DocumentInfo.frame_count], 1
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.total_duration_ms], 1000
    jne .fail
    cmp word [rbx + vector.DocumentInfo.loop_mode], vector.LOOP_ONCE
    jne .fail
    cmp dword [rbx + vector.DocumentInfo.flags], vector.DOC_FLAG_ANIM_CONTINUOUS
    jne .fail

    // 13b. translate_to 0 0 32 0 (red 12x12 at y=4..16): t=0 -> x=6, t=500 -> x=22, t=1000 -> x=38
    // Also rotate_to 0 90 around (32, 44) (green 8x8 at local +12, -4): t=0 -> (48, 44), t=1000 -> (32, 60)
    // Also scale_to 1 1 2 2 (blue 8x8 at 0, 24 -> local 0..8): t=0 -> (6, 26), t=1000 -> (14, 30)
    // --- t = 0 ---
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_xform]
    mov rsi, gvec_cont_xform_e - gvec_cont_xform
    mov edx, 64
    mov ecx, 0
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    // Red translated rect at t=0: (6, 10) red, (22, 10) black, (38, 10) black
    mov edi, 6
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 22
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    // Green rotated marker at t=0 (0 deg): (48, 44) green, (32, 60) black
    mov edi, 48
    mov esi, 44
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail
    mov edi, 32
    mov esi, 60
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    // Blue scaled box at t=0 (scale 1 -> 8x8 at 4..12, 24..32): (8, 28) blue, (16, 36) black
    mov edi, 8
    mov esi, 28
    mov edx, 64
    call get_px
    cmp eax, 0xFF0000FF
    jne .fail
    mov edi, 16
    mov esi, 36
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    // --- t = 500 ---
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_xform]
    mov rsi, gvec_cont_xform_e - gvec_cont_xform
    mov edx, 64
    mov ecx, 500
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    // Red translated rect at t=500 (tx=16): (6, 10) black, (22, 10) red, (38, 10) black
    mov edi, 6
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    mov edi, 22
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 38
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    // Green rotated marker at t=500 (45 deg CW around (32,44), r=16 -> (32+11.3, 44+11.3) = (43, 55))
    mov edi, 43
    mov esi, 55
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail
    mov edi, 48
    mov esi, 44
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    // Blue scaled box at t=500 (scale 1.5 -> 12x12 at 4..16, 24..36): (14, 34) blue, (18, 38) black
    mov edi, 14
    mov esi, 34
    mov edx, 64
    call get_px
    cmp eax, 0xFF0000FF
    jne .fail
    mov edi, 18
    mov esi, 38
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    // --- t = 1000 ---
    mov edi, 64
    mov esi, 64
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_xform]
    mov rsi, gvec_cont_xform_e - gvec_cont_xform
    mov edx, 64
    mov ecx, 1000
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    // Red translated rect at t=1000 (tx=32): (38, 10) red, (22, 10) black
    mov edi, 38
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 22
    mov esi, 10
    mov edx, 64
    call get_px
    cmp eax, 0xFF000000
    jne .fail
    // Green rotated marker at t=1000 (90 deg CW -> (32, 60)): green!
    mov edi, 32
    mov esi, 60
    mov edx, 64
    call get_px
    cmp eax, 0xFF00FF00
    jne .fail
    // Blue scaled box at t=1000 (scale 2.0 -> 16x16 at 4..20, 24..40): (18, 38) blue!
    mov edi, 18
    mov esi, 38
    mov edx, 64
    call get_px
    cmp eax, 0xFF0000FF
    jne .fail

    // 13c. opacity_to 0 1 (white over black): t=0 -> 0, t=500 -> ~188 (180..196 linear), t=1000 -> 255
    mov edi, 32
    mov esi, 32
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_opac]
    mov rsi, gvec_cont_opac_e - gvec_cont_opac
    mov edx, 32
    mov ecx, 0
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    mov edi, 16
    mov esi, 16
    mov edx, 32
    call get_px
    cmp eax, 0xFF000000
    jne .fail

    mov edi, 32
    mov esi, 32
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_opac]
    mov rsi, gvec_cont_opac_e - gvec_cont_opac
    mov edx, 32
    mov ecx, 500
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    mov edi, 16
    mov esi, 16
    mov edx, 32
    call get_px
    and eax, 0xFF
    cmp eax, 180
    jb .fail
    cmp eax, 196
    ja .fail

    mov edi, 32
    mov esi, 32
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_opac]
    mov rsi, gvec_cont_opac_e - gvec_cont_opac
    mov edx, 32
    mov ecx, 1000
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    mov edi, 16
    mov esi, 16
    mov edx, 32
    call get_px
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 13d. Continuous pingpong at t=1500 (duration 1000, period 2000 -> t'=500): matches midpoint ~188!
    mov edi, 32
    mov esi, 32
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_cont_opac_pp]
    mov rsi, gvec_cont_opac_pp_e - gvec_cont_opac_pp
    mov edx, 32
    mov ecx, 1500
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail
    mov edi, 16
    mov esi, 16
    mov edx, 32
    call get_px
    and eax, 0xFF
    cmp eax, 180
    jb .fail
    cmp eax, 196
    ja .fail

    lea rdi, [rip + tn_anim_cont]
    mov rsi, tn_anim_cont_e - tn_anim_cont
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_anim_cont]
    mov rsi, tn_anim_cont_e - tn_anim_cont
    call record_fail
    ret

test_anim_errors_and_transactional:
    // 14a. Nested frame inside frame -> ERR_SYNTAX
    lea rdi, [rip + gvec_err_nest_fr]
    mov rsi, gvec_err_nest_fr_e - gvec_err_nest_fr
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_SYNTAX
    jne .fail
    lea rdi, [rip + gvec_err_nest_fr]
    mov rsi, gvec_err_nest_fr_e - gvec_err_nest_fr
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_SYNTAX
    jne .fail

    // 14b. Delay < 16 ms (frame 15) -> ERR_RANGE
    lea rdi, [rip + gvec_err_delay_lo]
    mov rsi, gvec_err_delay_lo_e - gvec_err_delay_lo
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_RANGE
    jne .fail
    lea rdi, [rip + gvec_err_delay_lo]
    mov rsi, gvec_err_delay_lo_e - gvec_err_delay_lo
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_RANGE
    jne .fail

    // 14c. Transactional validation: syntax error in NON-ACTIVE frame #2 MUST fail render_at(frame=0) with 0 surface writes!
    mov edi, 32
    mov esi, 32
    mov edx, TX_SENTINEL
    call init_surf
    lea rdi, [rip + gvec_err_bad_f2]
    mov rsi, gvec_err_bad_f2_e - gvec_err_bad_f2
    mov edx, 32
    mov ecx, 0
    mov r8d, 0                      // render frame 0 while frame 1 is malformed!
    call render_at_helper
    cmp eax, vector.ERR_SYNTAX
    jne .fail
    mov edi, 32
    call check_tx_sentinel
    test eax, eax
    jz .fail

    // 14d. Zero scale after scale_to lerp (`scale_to -1 1 1 1` at t=500 -> sx=0 -> ERR_RANGE & TX untouched; t=0 succeeds!)
    mov edi, 32
    mov esi, 32
    mov edx, TX_SENTINEL
    call init_surf
    lea rdi, [rip + gvec_err_scale0]
    mov rsi, gvec_err_scale0_e - gvec_err_scale0
    mov edx, 32
    mov ecx, 500
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    cmp eax, vector.ERR_RANGE
    jne .fail
    mov edi, 32
    call check_tx_sentinel
    test eax, eax
    jz .fail

    // Verify the exact same document SUCCEEDS at t=0 (sx = -1 != 0)!
    mov edi, 32
    mov esi, 32
    mov edx, 0xFF000000
    call init_surf
    lea rdi, [rip + gvec_err_scale0]
    mov rsi, gvec_err_scale0_e - gvec_err_scale0
    mov edx, 32
    mov ecx, 0
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    test eax, eax
    jnz .fail

    // 14e. Unbalanced push inside frame -> ERR_UNBALANCED (validate + render_at with TX intact!)
    mov edi, 32
    mov esi, 32
    mov edx, TX_SENTINEL
    call init_surf
    lea rdi, [rip + gvec_err_unbal_fr]
    mov rsi, gvec_err_unbal_fr_e - gvec_err_unbal_fr
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_UNBALANCED
    jne .fail
    lea rdi, [rip + gvec_err_unbal_fr]
    mov rsi, gvec_err_unbal_fr_e - gvec_err_unbal_fr
    mov edx, 32
    mov ecx, 0
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    cmp eax, vector.ERR_UNBALANCED
    jne .fail
    mov edi, 32
    call check_tx_sentinel
    test eax, eax
    jz .fail

    // 14f. Invalid opacity_to endpoint (> 1.0) -> ERR_RANGE
    lea rdi, [rip + gvec_err_opac_oor]
    mov rsi, gvec_err_opac_oor_e - gvec_err_opac_oor
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_RANGE
    jne .fail

    lea rdi, [rip + tn_anim_err]
    mov rsi, tn_anim_err_e - tn_anim_err
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_anim_err]
    mov rsi, tn_anim_err_e - tn_anim_err
    call record_fail
    ret

test_anim_review_regressions:
    // 15a. `scale_to 1 1 0 0` MUST fail validate() AND render_at(t=0) with ERR_RANGE (0 surface writes)
    lea rdi, [rip + gvec_err_scale_end0]
    mov rsi, gvec_err_scale_end0_e - gvec_err_scale_end0
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_RANGE
    jne .fail

    mov edi, 32
    mov esi, 32
    mov edx, TX_SENTINEL
    call init_surf
    lea rdi, [rip + gvec_err_scale_end0]
    mov rsi, gvec_err_scale_end0_e - gvec_err_scale_end0
    mov edx, 32
    mov ecx, 0
    mov r8d, vector.FRAME_AUTO
    call render_at_helper
    cmp eax, vector.ERR_RANGE
    jne .fail
    mov edi, 32
    call check_tx_sentinel
    test eax, eax
    jz .fail

    // 15b. `scale_to 1 1 5000 5000` (> MAX_CTM_LINEAR 4096) MUST fail validate() with ERR_RANGE
    lea rdi, [rip + gvec_err_scale_hi]
    mov rsi, gvec_err_scale_hi_e - gvec_err_scale_hi
    lea rdx, [rip + diag_buf]
    call vector.validate
    cmp eax, vector.ERR_RANGE
    jne .fail

    // 15c. `inspect` & `frame_at` MUST reject `frame` inside `push` (ERR_SYNTAX) and inside open `clip` (ERR_UNBALANCED)
    lea rdi, [rip + gvec_err_fr_in_push]
    mov rsi, gvec_err_fr_in_push_e - gvec_err_fr_in_push
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_SYNTAX
    jne .fail
    lea rdi, [rip + gvec_err_fr_in_push]
    mov rsi, gvec_err_fr_in_push_e - gvec_err_fr_in_push
    mov edx, 0
    call frame_at_helper
    cmp eax, vector.ERR_SYNTAX
    jne .fail

    lea rdi, [rip + gvec_err_fr_in_clip]
    mov rsi, gvec_err_fr_in_clip_e - gvec_err_fr_in_clip
    xor edx, edx
    xor ecx, ecx
    call inspect_doc_helper
    cmp eax, vector.ERR_UNBALANCED
    jne .fail
    lea rdi, [rip + gvec_err_fr_in_clip]
    mov rsi, gvec_err_fr_in_clip_e - gvec_err_fr_in_clip
    mov edx, 0
    call frame_at_helper
    cmp eax, vector.ERR_UNBALANCED
    jne .fail

    // 15d. Inactive-frame `draw @NAME` caller-CTM overflow MUST fail render_at(frame=0) transactionally (ERR_RANGE, TX intact!)
    mov edi, 32
    mov esi, 32
    mov edx, TX_SENTINEL
    call init_surf
    lea rdi, [rip + gvec_err_inact_draw]
    mov rsi, gvec_err_inact_draw_e - gvec_err_inact_draw
    mov edx, 32
    mov ecx, 0
    mov r8d, 0                      // frame 0 is valid; inactive frame 1 overflows via draw @big_box!
    call render_at_helper
    cmp eax, vector.ERR_RANGE
    jne .fail
    mov edi, 32
    call check_tx_sentinel
    test eax, eax
    jz .fail

    lea rdi, [rip + tn_anim_rev]
    mov rsi, tn_anim_rev_e - tn_anim_rev
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_anim_rev]
    mov rsi, tn_anim_rev_e - tn_anim_rev
    call record_fail
    ret

run_builtin_tests:
    lea rdi, [rip + s_banner]
    mov esi, s_banner_e - s_banner
    call harness.write_stdout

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
    call test_anim_hotspot_and_inspect
    call test_anim_frames_and_timing
    call test_anim_continuous_transforms
    call test_anim_errors_and_transactional
    call test_anim_review_regressions

    mov rax, qword [rip + n_fail]
    test rax, rax
    jnz .fail
    lea rdi, [rip + s_all_ok]
    mov esi, s_all_ok_e - s_all_ok
    call harness.write_stdout
    xor edi, edi
    call harness.exit_process
.fail:
    lea rdi, [rip + s_some_fail]
    mov esi, s_some_fail_e - s_some_fail
    call harness.write_stdout
    mov edi, 1
    call harness.exit_process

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
    mov ebx, 1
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
    mov edi, 2
    call harness.exit_process

// ---- Mode: --pack <gvp> --icon <name> ----
.mode_pack:
    lea rsi, [rip + file_buf]
    mov edx, FILE_BUF_CAP
    call harness.read_entire_file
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
    mov edx, FILE_BUF_CAP
    call harness.read_entire_file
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
    mov esi, s_ok_e - s_ok
    call harness.write_stdout
    xor edi, edi
    call harness.exit_process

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
    mov esi, s_ok_px_e - s_ok_px
    call harness.write_stdout
    mov edi, dword [rip + opt_size]
    mov esi, edi
    call count_nonzero_px
    mov rdi, rax
    call harness.print_u64
    lea rdi, [rip + s_nl]
    mov esi, 1
    call harness.write_stdout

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
    xor edi, edi
    call harness.exit_process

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
    mov esi, s_tx_bad_e - s_tx_bad
    call harness.write_stdout
    mov edi, 99
    call harness.exit_process

.print_err_code:
    push rax
    lea rdi, [rip + s_err_code]
    mov esi, s_err_code_e - s_err_code
    call harness.write_stdout
    pop rdi
    call harness.print_u64
    lea rdi, [rip + s_nl]
    mov esi, 1
    call harness.write_stdout
    mov edi, 1
    call harness.exit_process

.print_err_diag:
    push rax
    lea rdi, [rip + s_err_code]
    mov esi, s_err_code_e - s_err_code
    call harness.write_stdout
    pop rdi
    push rdi
    call harness.print_u64
    lea rdi, [rip + s_err_lc]
    mov esi, s_err_lc_e - s_err_lc
    call harness.write_stdout
    mov edi, dword [rip + diag_buf + vector.Diagnostic.line]
    call harness.print_u64
    lea rdi, [rip + s_err_col]
    mov esi, s_err_col_e - s_err_col
    call harness.write_stdout
    mov edi, dword [rip + diag_buf + vector.Diagnostic.column]
    call harness.print_u64
    lea rdi, [rip + s_nl]
    mov esi, 1
    call harness.write_stdout
    pop rdi
    test rdi, rdi
    jnz .ex1
    mov edi, 1
.ex1:
    call harness.exit_process

// ============================================================================
// Emitted Library Code & Read-Only Data
// ============================================================================

emit harness.text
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
emit harness.rodata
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

gvec_hotspot_ok:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "hotspot 4.5 12.25\n"
    byte "fill #FFFFFF\n"
    byte "rect 0 0 16 16\n"
gvec_hotspot_ok_e:

gvec_hotspot_dup:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "hotspot 1 2\n"
    byte "hotspot 3 4\n"
    byte "rect 0 0 10 10\n"
gvec_hotspot_dup_e:

gvec_hotspot_oor:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "hotspot 2000000 0\n"
    byte "rect 0 0 10 10\n"
gvec_hotspot_oor_e:

gvec_hotspot_late:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "rect 0 0 10 10\n"
    byte "hotspot 1 2\n"
gvec_hotspot_late_e:

gvec_frames_inf:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "hotspot 2 2\n"
    byte "loop infinite\n"
    byte "linear bg 0 0 0 64\n"
    byte "    stop 0 #000080\n"
    byte "    stop 1 #0000FF\n"
    byte "end\n"
    byte "define red_dot\n"
    byte "    fill #FF0000\n"
    byte "    rect 2 24 12 16\n"
    byte "end\n"
    byte "frame 40\n"
    byte "    fill @bg\n"
    byte "    rect 0 0 64 64\n"
    byte "    draw @red_dot\n"
    byte "end\n"
    byte "frame 60\n"
    byte "    fill @bg\n"
    byte "    rect 0 0 64 64\n"
    byte "    fill #00FF00\n"
    byte "    rect 24 24 16 16\n"
    byte "end\n"
    byte "frame 100\n"
    byte "    fill #FFFF00\n"
    byte "    rect 44 24 16 16\n"
    byte "end\n"
gvec_frames_inf_e:

gvec_frames_once:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "loop once\n"
    byte "frame 40\n"
    byte "    rect 0 0 8 8\n"
    byte "end\n"
    byte "frame 60\n"
    byte "    rect 8 0 8 8\n"
    byte "end\n"
    byte "frame 100\n"
    byte "    rect 16 0 8 8\n"
    byte "end\n"
gvec_frames_once_e:

gvec_frames_pp:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "loop pingpong\n"
    byte "frame 40\n"
    byte "    rect 0 0 8 8\n"
    byte "end\n"
    byte "frame 60\n"
    byte "    rect 8 0 8 8\n"
    byte "end\n"
    byte "frame 100\n"
    byte "    rect 16 0 8 8\n"
    byte "end\n"
gvec_frames_pp_e:

gvec_frames_cnt2:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "loop 2\n"
    byte "frame 40\n"
    byte "    rect 0 0 8 8\n"
    byte "end\n"
    byte "frame 60\n"
    byte "    rect 8 0 8 8\n"
    byte "end\n"
    byte "frame 100\n"
    byte "    rect 16 0 8 8\n"
    byte "end\n"
gvec_frames_cnt2_e:

gvec_cont_xform:
    byte "gvec 1\n"
    byte "canvas 64 64\n"
    byte "duration 1000\n"
    byte "loop once\n"
    byte "push\n"
    byte "    translate_to 0 0 32 0\n"
    byte "    fill #FF0000\n"
    byte "    rect 0 4 12 12\n"
    byte "pop\n"
    byte "push\n"
    byte "    translate 32 44\n"
    byte "    rotate_to 0 90\n"
    byte "    fill #00FF00\n"
    byte "    rect 12 -4 8 8\n"
    byte "pop\n"
    byte "push\n"
    byte "    translate 4 24\n"
    byte "    scale_to 1 1 2 2\n"
    byte "    fill #0000FF\n"
    byte "    rect 0 0 8 8\n"
    byte "pop\n"
gvec_cont_xform_e:

gvec_cont_opac:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "duration 1000\n"
    byte "loop once\n"
    byte "opacity_to 0 1\n"
    byte "fill #FFFFFF\n"
    byte "rect 0 0 32 32\n"
gvec_cont_opac_e:

gvec_cont_opac_pp:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "duration 1000\n"
    byte "loop pingpong\n"
    byte "opacity_to 0 1\n"
    byte "fill #FFFFFF\n"
    byte "rect 0 0 32 32\n"
gvec_cont_opac_pp_e:

gvec_err_nest_fr:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "frame 40\n"
    byte "    frame 40\n"
    byte "        rect 0 0 8 8\n"
    byte "    end\n"
    byte "end\n"
gvec_err_nest_fr_e:

gvec_err_delay_lo:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "frame 15\n"
    byte "    rect 0 0 8 8\n"
    byte "end\n"
gvec_err_delay_lo_e:

gvec_err_bad_f2:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "frame 40\n"
    byte "    fill #FF0000\n"
    byte "    rect 0 0 32 32\n"
    byte "end\n"
    byte "frame 40\n"
    byte "    totally_invalid_opcode 1 2\n"
    byte "end\n"
gvec_err_bad_f2_e:

gvec_err_scale0:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "duration 1000\n"
    byte "loop once\n"
    byte "translate 16 16\n"
    byte "scale_to -1 1 1 1\n"
    byte "fill #FF0000\n"
    byte "rect -4 -4 8 8\n"
gvec_err_scale0_e:

gvec_err_unbal_fr:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "frame 40\n"
    byte "    push\n"
    byte "    rect 0 0 16 16\n"
    byte "end\n"
gvec_err_unbal_fr_e:

gvec_err_opac_oor:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "duration 1000\n"
    byte "opacity_to 0 1.5\n"
    byte "rect 0 0 16 16\n"
gvec_err_opac_oor_e:

gvec_err_scale_end0:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "duration 1000\n"
    byte "scale_to 1 1 0 0\n"
    byte "fill #FF0000\n"
    byte "rect 0 0 16 16\n"
gvec_err_scale_end0_e:

gvec_err_scale_hi:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "duration 1000\n"
    byte "scale_to 1 1 5000 5000\n"
    byte "rect 0 0 16 16\n"
gvec_err_scale_hi_e:

gvec_err_fr_in_push:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "push\n"
    byte "frame 40\n"
    byte "    rect 0 0 8 8\n"
    byte "end\n"
    byte "pop\n"
gvec_err_fr_in_push_e:

gvec_err_fr_in_clip:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "clip nonzero\n"
    byte "    move 0 0\n"
    byte "    line 16 0\n"
    byte "    line 16 16\n"
    byte "    close\n"
    byte "end\n"
    byte "frame 40\n"
    byte "    rect 0 0 8 8\n"
    byte "end\n"
    byte "unclip\n"
gvec_err_fr_in_clip_e:

gvec_err_inact_draw:
    byte "gvec 1\n"
    byte "canvas 32 32\n"
    byte "define big_box\n"
    byte "    fill #FF0000\n"
    byte "    rect 0 0 1000 1000\n"
    byte "end\n"
    byte "frame 40\n"
    byte "    scale 0.01 0.01\n"
    byte "    draw @big_box\n"
    byte "end\n"
    byte "frame 40\n"
    byte "    scale 2000 2000\n"
    byte "    draw @big_box\n"
    byte "end\n"
gvec_err_inact_draw_e:

s_banner:       byte "=== GVEC v1 (user/lib/gfx/vector*.asm) Built-In Host Verification ===\n"
s_banner_e:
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
tn_anim_hs:     byte "11. anim: hotspot metadata, vector.inspect (raw + deflate), duplicate/OOR/late rejection"
tn_anim_hs_e:
tn_anim_fr:     byte "12. anim: discrete frame sequences, frame_at (infinite/once/pingpong/count) & render_at"
tn_anim_fr_e:
tn_anim_cont:   byte "13. anim: continuous *_to transforms (translate_to/rotate_to/scale_to/opacity_to + pingpong)"
tn_anim_cont_e:
tn_anim_err:    byte "14. anim: errors & transactional rollback (nested frame, delay<16, bad inactive frame, scale->0, unbal push)"
tn_anim_err_e:
tn_anim_rev:    byte "15. anim: regressions (scale_to endpoint checks, inspect frame in push/clip, inactive-frame draw overflow)"
tn_anim_rev_e:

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
doc_info_buf    = corner_box_spec + 128
frame_timing_buf = doc_info_buf + 64
mem_end         = frame_timing_buf + 4096
