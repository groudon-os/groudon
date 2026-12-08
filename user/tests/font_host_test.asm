// user/tests/font_host_test.asm — Native Linux x86_64 Host Verification Suite for user/lib/gfx/font.asm
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/font_host_test user/tests/font_host_test.asm
// Run:   ./build/font_host_test

bits 64
org 0x400000

import "std/abi/elf64.asm" as elf
import "std/os/linux.asm" as linux
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/font.asm" as font

CANVAS_W    = 512
CANVAS_H    = 128
CANVAS_PX   = CANVAS_W * CANVAS_H
PACK_CAP    = 2 * 1024 * 1024
CACHE_CAP   = 2 * 1024 * 1024
GUARD_WORDS = 1024
GUARD_MAGIC = 0xDEADBEEF
AT_FDCWD    = -100

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// Test Runner & Canvas Helpers
// ============================================================================

// print_str(rdi=ptr, rsi=len)
print_str:
    push rdi
    push rsi
    mov rdx, rsi
    mov rsi, rdi
    mov edi, 1
    call linux.write_all
    pop rsi
    pop rdi
    ret

// record_pass(rdi=name, rsi=name_len)
record_pass:
    push rdi
    push rsi
    lea rdi, [rip + s_pass]
    mov esi, 7
    call print_str
    pop rsi
    pop rdi
    call print_str
    lea rdi, [rip + s_nl]
    mov esi, 1
    call print_str
    inc qword [rip + n_pass]
    ret

// record_fail(rdi=name, rsi=name_len)
record_fail:
    push rdi
    push rsi
    lea rdi, [rip + s_fail]
    mov esi, 7
    call print_str
    pop rsi
    pop rdi
    call print_str
    lea rdi, [rip + s_nl]
    mov esi, 1
    call print_str
    inc qword [rip + n_fail]
    ret

// clear_canvas(edi=argb32)
clear_canvas:
    lea rsi, [rip + canvas_buf]
    mov ecx, CANVAS_PX
.loop:
    mov dword [rsi], edi
    add rsi, 4
    dec rcx
    jnz .loop
    ret

// init_canvas_surf() -> 512x128 full clip
init_canvas_surf:
    lea rdi, [rip + canvas_surf]
    lea rsi, [rip + canvas_buf]
    mov edx, CANVAS_W
    mov ecx, CANVAS_H
    mov r8d, CANVAS_W
    call blit.blit_surface_init
    ret

// fill_guards() -> fill guard_top and guard_bot with GUARD_MAGIC
fill_guards:
    lea rsi, [rip + guard_top]
    mov ecx, GUARD_WORDS
    mov eax, GUARD_MAGIC
.top:
    mov dword [rsi], eax
    add rsi, 4
    dec rcx
    jnz .top
    lea rsi, [rip + guard_bot]
    mov ecx, GUARD_WORDS
.bot:
    mov dword [rsi], eax
    add rsi, 4
    dec rcx
    jnz .bot
    ret

// check_guards() -> eax=1 if untouched, 0 if corrupted
check_guards:
    lea rsi, [rip + guard_top]
    mov ecx, GUARD_WORDS
    mov edx, GUARD_MAGIC
.top:
    cmp dword [rsi], edx
    jne .bad
    add rsi, 4
    dec rcx
    jnz .top
    lea rsi, [rip + guard_bot]
    mov ecx, GUARD_WORDS
.bot:
    cmp dword [rsi], edx
    jne .bad
    add rsi, 4
    dec rcx
    jnz .bot
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

// load_font_pack() -> rax=bytes read (<= 0 on error)
load_font_pack:
    push rbx
    push r12
    push r13

    mov rdi, AT_FDCWD
    lea rsi, [rip + s_pack_path]
    xor edx, edx                // O_RDONLY
    xor ecx, ecx
    call linux.openat
    test rax, rax
    js .fail_open
    mov rbx, rax                // fd

    xor r12, r12                // total bytes read
    lea r13, [rip + pack_buf]
.read_loop:
    mov edx, PACK_CAP
    sub rdx, r12
    jbe .close_ok
    mov rdi, rbx
    lea rsi, [r13 + r12]
    call linux.read
    test rax, rax
    js .fail_read
    jz .close_ok
    add r12, rax
    jmp .read_loop

.close_ok:
    mov rdi, rbx
    call linux.close
    mov [rip + pack_len], r12
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    ret

.fail_read:
    mov rdi, rbx
    call linux.close
.fail_open:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    ret

// count_canvas_pixels(edi=bg_argb, esi=fg_argb)
// Writes: out_full (exact fg count), out_aa (intermediate AA count), out_non_gray (R!=B count)
count_canvas_pixels:
    push rbx
    push r12
    push r13
    push r14
    xor r8d, r8d                // full
    xor r9d, r9d                // aa
    xor r10d, r10d              // non_gray
    lea rbx, [rip + canvas_buf]
    mov ecx, CANVAS_PX
.lp:
    mov eax, dword [rbx]
    cmp eax, edi
    je .next
    cmp eax, esi
    jne .is_aa
    inc r8d
    jmp .next
.is_aa:
    inc r9d
    mov r12d, eax
    shr r12d, 16
    and r12d, 0xFF              // R
    mov r13d, eax
    and r13d, 0xFF              // B
    cmp r12d, r13d
    je .next
    inc r10d
.next:
    add rbx, 4
    dec rcx
    jnz .lp
    mov dword [rip + cnt_full], r8d
    mov dword [rip + cnt_aa], r9d
    mov dword [rip + cnt_nongray], r10d
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 1: font.init validation (valid pack + rejected truncated/corrupted packs)
// ============================================================================

test_init_validation:
    push rbx

    // 1a. Reject null service
    xor edi, edi
    lea rsi, [rip + pack_buf]
    mov rdx, [rip + pack_len]
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jz .fail

    // 1b. Reject too-small cache
    lea rdi, [rip + font_svc]
    lea rsi, [rip + pack_buf]
    mov rdx, [rip + pack_len]
    lea rcx, [rip + cache_buf]
    mov r8d, 4096
    call font.init
    cmp rax, font.ERR_CACHE_TOO_SMALL
    jne .fail

    // 1c. Reject truncated pack (16 bytes)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + pack_buf]
    mov edx, 16
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1d. Reject truncated pack (actual_len - 128)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + pack_buf]
    mov rdx, [rip + pack_len]
    sub rdx, 128
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1e. Reject corrupted magic byte ('G' -> 'X')
    lea rsi, [rip + pack_buf]
    lea rdi, [rip + bad_pack_buf]
    mov ecx, 256
.cp_bad:
    mov al, byte [rsi]
    mov byte [rdi], al
    inc rsi
    inc rdi
    dec rcx
    jnz .cp_bad
    lea rdi, [rip + bad_pack_buf]
    mov byte [rdi], 0x58        // 'X' instead of 'G'

    lea rdi, [rip + font_svc]
    lea rsi, [rip + bad_pack_buf]
    mov edx, 256
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1f. Valid assets/rayquaza/fonts/fonts.gfnt must succeed (OK = 0)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + pack_buf]
    mov rdx, [rip + pack_len]
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    // Verify 5 faces loaded & service valid
    lea rbx, [rip + font_svc]
    cmp dword [rbx + font.Service.valid], 1
    jne .fail
    cmp dword [rbx + font.Service.num_faces], 5
    jne .fail

    lea rdi, [rip + tn_init]
    mov rsi, tn_init_e - tn_init
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_init]
    mov rsi, tn_init_e - tn_init
    call record_fail
    pop rbx
    ret

// ============================================================================
// Test 2: font.line_metrics on all 5 faces at 13pt, 16pt, 36pt
// ============================================================================

test_line_metrics:
    push rbx
    push r12
    push r13
    push r14

    xor ebx, ebx                // face = 0..4
.face_loop:
    cmp ebx, 5
    jae .check_invalid_face

    // 13pt
    lea rdi, [rip + font_svc]
    mov esi, ebx
    mov edx, 13 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail

    lea r12, [rip + line_met]
    mov r13d, dword [r12 + font.LineMetrics.ascent_px]
    cmp r13d, 0
    jle .fail
    mov eax, dword [r12 + font.LineMetrics.line_h_px]
    cmp eax, r13d
    jle .fail
    mov eax, dword [r12 + font.LineMetrics.mono_adv]
    cmp eax, 0
    jle .fail

    // 16pt
    lea rdi, [rip + font_svc]
    mov esi, ebx
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail

    mov r14d, dword [r12 + font.LineMetrics.ascent_px]
    cmp r14d, r13d
    jle .fail                   // ascent(16pt) > ascent(13pt)
    mov eax, dword [r12 + font.LineMetrics.line_h_px]
    cmp eax, r14d
    jle .fail
    mov eax, dword [r12 + font.LineMetrics.mono_adv]
    cmp eax, 0
    jle .fail

    // 36pt
    lea rdi, [rip + font_svc]
    mov esi, ebx
    mov edx, 36 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail

    mov eax, dword [r12 + font.LineMetrics.ascent_px]
    cmp eax, r14d
    jle .fail                   // ascent(36pt) > ascent(16pt)
    mov ecx, dword [r12 + font.LineMetrics.line_h_px]
    cmp ecx, eax
    jle .fail
    mov eax, dword [r12 + font.LineMetrics.mono_adv]
    cmp eax, 0
    jle .fail

    inc ebx
    jmp .face_loop

.check_invalid_face:
    // Out-of-range face (5) must return ERR_INVALID_FACE
    lea rdi, [rip + font_svc]
    mov esi, 5
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    cmp rax, font.ERR_INVALID_FACE
    jne .fail

    lea rdi, [rip + tn_metrics]
    mov rsi, tn_metrics_e - tn_metrics
    call record_pass
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_metrics]
    mov rsi, tn_metrics_e - tn_metrics
    call record_fail
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 3: font.measure_text (GPOS kerning, FLAG_NO_KERN, UTF-8 symbols, Mono)
// ============================================================================

test_measure_text:
    push rbx
    push r12
    push r13

    // Setup params: Inter Regular (0) at 16pt, kerning enabled
    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_REGULAR
    mov dword [rbx + font.DrawParams.ppem_q6], 16 * 64
    mov dword [rbx + font.DrawParams.x_q6], 0
    mov dword [rbx + font.DrawParams.base_y], 0
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF000000
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0
    mov dword [rbx + font.DrawParams._pad], 0

    // Measure "A"
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_A]
    mov ecx, 1
    call font.measure_text
    mov r12d, eax
    cmp r12d, 0
    jle .fail

    // Measure "V"
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_V]
    mov ecx, 1
    call font.measure_text
    cmp eax, 0
    jle .fail
    add r12d, eax               // r12d = measure("A") + measure("V")

    // Measure "AV" with kerning enabled -> MUST be strictly < measure("A") + measure("V")
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    mov r13d, eax
    cmp r13d, 0
    jle .fail
    cmp r13d, r12d
    jge .fail

    // Measure "AV" with FLAG_NO_KERN -> MUST be > kerned width and ~= measure("A") + measure("V")
    mov dword [rbx + font.DrawParams.flags], font.FLAG_NO_KERN
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    cmp eax, r13d
    jle .fail
    // Allow +-1 subpixel difference between sum of truncated shifts vs combined shift
    sub eax, r12d
    cmp eax, -1
    jl .fail
    cmp eax, 1
    jg .fail

    // Measure UTF-8 symbols "× ✓ — …" on Inter Regular
    mov dword [rbx + font.DrawParams.flags], 0
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_utf8_syms]
    mov ecx, str_utf8_syms_e - str_utf8_syms
    call font.measure_text
    cmp eax, 20 * 64            // 4 wide symbols + 3 spaces at 16pt > 20px
    jle .fail

    // Monospace equal-width on Face 4 (Roboto Mono Regular) at 14pt: measure("iii") == measure("WWW")
    mov dword [rbx + font.DrawParams.face], font.FACE_MONO_REGULAR
    mov dword [rbx + font.DrawParams.ppem_q6], 14 * 64
    mov dword [rbx + font.DrawParams.flags], 0
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_iii]
    mov ecx, 3
    call font.measure_text
    mov r12d, eax
    cmp r12d, 0
    jle .fail

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_WWW]
    mov ecx, 3
    call font.measure_text
    cmp eax, r12d
    jne .fail

    // Verify FLAG_MONO_GRID measurement: 3 chars * cell_w(12) * 64 = 2304
    mov dword [rbx + font.DrawParams.flags], font.FLAG_MONO_GRID
    mov dword [rbx + font.DrawParams.cell_w], 12
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_iii]
    mov ecx, 3
    call font.measure_text
    cmp eax, 3 * 12 * 64
    jne .fail

    lea rdi, [rip + tn_measure]
    mov rsi, tn_measure_e - tn_measure
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_measure]
    mov rsi, tn_measure_e - tn_measure
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 4: Outline rasterizer (< 28 ppem), grayscale AA default, light & dark, cache hits
// ============================================================================

test_draw_outline_gray_and_cache:
    push rbx
    push r12
    push r13

    lea rdi, [rip + font_svc]
    call font.reset_cache

    // Light background 0xFFF5F5F5, dark text 0xFF1A1A1A, 14pt Inter Regular, flags=0 (grayscale AA)
    mov edi, 0xFFF5F5F5
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_REGULAR
    mov dword [rbx + font.DrawParams.ppem_q6], 14 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 48
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF1A1A1A
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    // Measure expected width
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_sample]
    mov ecx, str_sample_e - str_sample
    call font.measure_text
    mov r12d, eax
    add r12d, 16 * 64           // expected end_x_q6

    // First draw
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text
    cmp eax, r12d
    jne .fail

    // Verify full-coverage interior AND intermediate grayscale AA edge pixels (R == B!)
    mov edi, 0xFFF5F5F5
    mov esi, 0xFF1A1A1A
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 50
    jb .fail
    cmp dword [rip + cnt_aa], 50
    jb .fail
    cmp dword [rip + cnt_nongray], 0
    jne .fail                   // Grayscale AA default on neutral bg/fg MUST have R == B!

    // Check stats after first draw
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    lea r12, [rip + font_stats]
    cmp dword [r12 + font.Stats.outline_rasts], 0
    je .fail
    cmp dword [r12 + font.Stats.msdf_rasts], 0
    jne .fail
    mov r13d, dword [r12 + font.Stats.hits]

    // Second identical draw -> MUST hit coverage cache!
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    mov eax, dword [r12 + font.Stats.hits]
    cmp eax, r13d
    jbe .fail                   // cache hits MUST strictly increase on second draw!

    // Also render light text 0xFFF0F0F0 on dark surface 0xFF1E1E1E
    mov edi, 0xFF1E1E1E
    call clear_canvas
    mov dword [rbx + font.DrawParams.fg_argb], 0xFFF0F0F0
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    mov edi, 0xFF1E1E1E
    mov esi, 0xFFF0F0F0
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 50
    jb .fail
    cmp dword [rip + cnt_aa], 50
    jb .fail
    cmp dword [rip + cnt_nongray], 0
    jne .fail

    // Also verify translucent destination surface (0x00000000) + FLAG_TOP_Y:
    // Drawing white text 0xFFFFFFFF at top_y=12 leaves rows 0..9 empty and produces pure white RGB over alpha>0!
    xor edi, edi
    call clear_canvas
    mov dword [rbx + font.DrawParams.fg_argb], 0xFFFFFFFF
    mov dword [rbx + font.DrawParams.flags], font.FLAG_TOP_Y
    mov dword [rbx + font.DrawParams.base_y], 12
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    lea r12, [rip + canvas_buf]
    mov r13d, 10 * CANVAS_W
.chk_top_empty:
    cmp dword [r12], 0
    jne .fail
    add r12, 4
    dec r13d
    jnz .chk_top_empty

    xor r13d, r13d
    lea r12, [rip + canvas_buf + 12 * CANVAS_W * 4]
    mov ecx, 32 * CANVAS_W
.chk_trans:
    mov eax, dword [r12]
    test eax, eax
    jz .chk_trans_next
    mov edx, eax
    and edx, 0x00FFFFFF
    cmp edx, 0x00FFFFFF
    jne .fail
    inc r13d
.chk_trans_next:
    add r12, 4
    dec ecx
    jnz .chk_trans
    cmp r13d, 80
    jb .fail

    lea rdi, [rip + tn_outline]
    mov rsi, tn_outline_e - tn_outline
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_outline]
    mov rsi, tn_outline_e - tn_outline
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 5: Opt-in 3x RGB LCD subpixel AA (FLAG_LCD_RGB)
// ============================================================================

test_draw_lcd_rgb:
    push rbx

    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_REGULAR
    mov dword [rbx + font.DrawParams.ppem_q6], 14 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 48
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF111111
    mov dword [rbx + font.DrawParams.flags], font.FLAG_LCD_RGB
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text
    cmp eax, 16 * 64
    jle .fail

    mov edi, 0xFFFFFFFF
    mov esi, 0xFF111111
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 30
    jb .fail
    cmp dword [rip + cnt_aa], 50
    jb .fail
    // Subpixel RGB LCD MUST produce distinct R vs B channel coverages along vertical stems!
    cmp dword [rip + cnt_nongray], 20
    jb .fail

    lea rdi, [rip + tn_lcd]
    mov rsi, tn_lcd_e - tn_lcd
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_lcd]
    mov rsi, tn_lcd_e - tn_lcd
    call record_fail
    pop rbx
    ret

// ============================================================================
// Test 6: Chlumsky MTSDF evaluator (>= 28 ppem, 40pt display typography)
// ============================================================================

test_draw_msdf_display:
    push rbx
    push r12
    push r13

    lea rdi, [rip + font_svc]
    call font.reset_cache

    // Snapshot msdf_rasts before draw
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    lea r12, [rip + font_stats]
    mov r13d, dword [r12 + font.Stats.msdf_rasts]

    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_BOLD
    mov dword [rbx + font.DrawParams.ppem_q6], 40 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 88
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF101010
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_rayquaza]
    mov r8d, str_rayquaza_e - str_rayquaza
    call font.draw_text
    cmp eax, 16 * 64
    jle .fail

    // Verify stats.msdf_rasts increased (at least 6 unique letters in "Rayquaza")
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    mov eax, dword [r12 + font.Stats.msdf_rasts]
    sub eax, r13d
    cmp eax, 6
    jb .fail

    // Verify clean full-coverage interior AND smooth AA edges
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 500
    jb .fail
    cmp dword [rip + cnt_aa], 150
    jb .fail

    lea rdi, [rip + tn_msdf]
    mov rsi, tn_msdf_e - tn_msdf
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_msdf]
    mov rsi, tn_msdf_e - tn_msdf
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 7: Clipping & out-of-bounds safety (negative coords, overflow, tight clip)
// ============================================================================

test_clipping_safety:
    push rbx
    push r12
    push r13

    call fill_guards
    mov edi, 0xFF334455
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_BOLD
    mov dword [rbx + font.DrawParams.ppem_q6], 40 * 64
    mov dword [rbx + font.DrawParams.fg_argb], 0xFFFFFFFF
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    // 7a. Top-left negative coordinates (partially off-screen left & top)
    mov dword [rbx + font.DrawParams.x_q6], -30 * 64
    mov dword [rbx + font.DrawParams.base_y], 12
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_rayquaza]
    mov r8d, str_rayquaza_e - str_rayquaza
    call font.draw_text

    // 7b. Bottom-right overflow coordinates
    mov dword [rbx + font.DrawParams.x_q6], (CANVAS_W - 24) * 64
    mov dword [rbx + font.DrawParams.base_y], CANVAS_H + 10
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_rayquaza]
    mov r8d, str_rayquaza_e - str_rayquaza
    call font.draw_text

    // 7c. Negative coordinates in LCD RGB mode
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_REGULAR
    mov dword [rbx + font.DrawParams.ppem_q6], 14 * 64
    mov dword [rbx + font.DrawParams.x_q6], -12 * 64
    mov dword [rbx + font.DrawParams.base_y], 4
    mov dword [rbx + font.DrawParams.flags], font.FLAG_LCD_RGB
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    // Verify guard bands above & below canvas_buf are 100% untouched!
    call check_guards
    test eax, eax
    jz .fail

    // 7d. Strict sub-rect clip: [64, 160) x [32, 64)
    mov edi, 0xFF223344
    call clear_canvas
    lea rdi, [rip + canvas_surf]
    mov esi, 64
    mov edx, 32
    mov ecx, 160
    mov r8d, 64
    call blit.blit_set_clip

    mov dword [rbx + font.DrawParams.x_q6], 0
    mov dword [rbx + font.DrawParams.base_y], 54
    mov dword [rbx + font.DrawParams.flags], 0
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    // Scan entire canvas: every pixel outside [64, 160) x [32, 64) MUST equal 0xFF223344;
    // at least 20 pixels inside MUST differ!
    xor r12d, r12d              // y = 0..CANVAS_H-1
    xor r13d, r13d              // drawn_inside count
    lea rbx, [rip + canvas_buf]
.clip_y:
    cmp r12d, CANVAS_H
    jae .clip_done
    xor ecx, ecx                // x = 0..CANVAS_W-1
.clip_x:
    cmp ecx, CANVAS_W
    jae .clip_next_y
    mov eax, dword [rbx]
    add rbx, 4

    cmp ecx, 64
    jb .must_bg
    cmp ecx, 160
    jae .must_bg
    cmp r12d, 32
    jb .must_bg
    cmp r12d, 64
    jae .must_bg
    // Inside clip rect
    cmp eax, 0xFF223344
    je .clip_next_x
    inc r13d
    jmp .clip_next_x
.must_bg:
    cmp eax, 0xFF223344
    jne .fail
.clip_next_x:
    inc ecx
    jmp .clip_x
.clip_next_y:
    inc r12d
    jmp .clip_y

.clip_done:
    cmp r13d, 20
    jb .fail
    call check_guards
    test eax, eax
    jz .fail

    lea rdi, [rip + tn_clip]
    mov rsi, tn_clip_e - tn_clip
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_clip]
    mov rsi, tn_clip_e - tn_clip
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Entry Point
// ============================================================================

_start:
    lea rdi, [rip + s_banner]
    mov rsi, s_banner_e - s_banner
    call print_str

    call load_font_pack
    test rax, rax
    jle .load_fail

    call test_init_validation
    call test_line_metrics
    call test_measure_text
    call test_draw_outline_gray_and_cache
    call test_draw_lcd_rgb
    call test_draw_msdf_display
    call test_clipping_safety

    mov rax, [rip + n_fail]
    test rax, rax
    jnz .exit_fail
    lea rdi, [rip + s_all_ok]
    mov rsi, s_all_ok_e - s_all_ok
    call print_str
    xor edi, edi
    call linux.exit

.load_fail:
    lea rdi, [rip + s_load_fail]
    mov rsi, s_load_fail_e - s_load_fail
    call print_str
    mov edi, 2
    call linux.exit

.exit_fail:
    lea rdi, [rip + s_some_fail]
    mov rsi, s_some_fail_e - s_some_fail
    call print_str
    mov edi, 1
    call linux.exit

// ============================================================================
// Emitted Library Code & Read-Only Data
// ============================================================================

emit linux.text
emit blit.text
emit deflate.text
emit math.text
emit color.text
emit font.text

align 8
emit deflate.rodata
emit math.rodata
emit color.rodata

// ============================================================================
// Test Read-Only Data & Strings
// ============================================================================

align 8
s_pack_path:    byte "assets/rayquaza/fonts/fonts.gfnt", 0
str_A:          byte "A"
str_V:          byte "V"
str_AV:         byte "AV"
str_iii:        byte "iii"
str_WWW:        byte "WWW"
str_utf8_syms:  byte 0xC3, 0x97, 0x20, 0xE2, 0x9C, 0x93, 0x20, 0xE2, 0x80, 0x94, 0x20, 0xE2, 0x80, 0xA6  // "× ✓ — …"
str_utf8_syms_e:
str_sample:     byte "Rayquaza Desktop 123"
str_sample_e:
str_rayquaza:   byte "Rayquaza"
str_rayquaza_e:

s_banner:       byte "=== Rayquaza FontService (user/lib/gfx/font.asm) Host Verification ===\n"
s_banner_e:
s_pass:         byte "[PASS] "
s_fail:         byte "[FAIL] "
s_nl:           byte "\n"
s_load_fail:    byte "[FATAL] Failed to open/read assets/rayquaza/fonts/fonts.gfnt\n"
s_load_fail_e:
s_all_ok:       byte "=== ALL 7 FONT HOST TESTS PASSED ===\n"
s_all_ok_e:
s_some_fail:    byte "=== SOME FONT HOST TESTS FAILED ===\n"
s_some_fail_e:

tn_init:        byte "1. font.init: valid fonts.gfnt (5 faces) + rejects truncated/corrupted magic/small cache"
tn_init_e:
tn_metrics:     byte "2. font.line_metrics: all 5 faces at 13pt/16pt/36pt + out-of-range face rejection"
tn_metrics_e:
tn_measure:     byte "3. font.measure_text: GPOS kerning ('AV'), FLAG_NO_KERN, UTF-8 symbols, Mono equal-width"
tn_measure_e:
tn_outline:     byte "4. font.draw_text (<28 ppem outline, grayscale AA default): light/dark crisp AA + cache hits"
tn_outline_e:
tn_lcd:         byte "5. font.draw_text (FLAG_LCD_RGB opt-in): opaque 3x subpixel RGB LCD output"
tn_lcd_e:
tn_msdf:        byte "6. font.draw_text (>=28 ppem Chlumsky MTSDF at 40pt): msdf_rasts>0 + smooth AA"
tn_msdf_e:
tn_clip:        byte "7. font.draw_text clipping safety: negative/overflow coords + guard bands + strict clip rect"
tn_clip_e:

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits)
// ============================================================================

pack_buf     = text_end
cache_buf    = pack_buf + PACK_CAP
guard_top    = cache_buf + CACHE_CAP
canvas_buf   = guard_top + GUARD_WORDS * 4
guard_bot    = canvas_buf + CANVAS_PX * 4
bad_pack_buf = guard_bot + GUARD_WORDS * 4
font_svc     = bad_pack_buf + 512
canvas_surf  = font_svc + 256
draw_params  = canvas_surf + 64
line_met     = draw_params + 64
font_stats   = line_met + 64
pack_len     = font_stats + 64
cnt_full     = pack_len + 8
cnt_aa       = cnt_full + 8
cnt_nongray  = cnt_aa + 8
n_pass       = cnt_nongray + 8
n_fail       = n_pass + 8
mem_end      = n_fail + 4096
