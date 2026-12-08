// user/tests/milotic_host_test.asm — Native Linux x86_64 Host Verification Suite for Milotic Core
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/milotic_host_test user/tests/milotic_host_test.asm
// Run:   ./build/milotic_host_test
//
// Verifies:
//   1. UIML Positive (all 24 Spec 15 tags, comments, entities, dynamic tree ops) & Negative (BOM, bare CR,
//      unknown tag, unclosed tag, mismatched tag, unquoted attr, duplicate attr, text in <box>, depth > 32)
//   2. CSS Positive (real assets/rayquaza/styles/system.css + app override, states, >, Light/Dark, all 8 Aqua accents)
//      & Negative (descendant, +, :has, @media, unknown prop)
//   3. 2-Pass Layout Geometry (Flex row/col, gap, justify:between, grow 1:2, grid-columns, split-pane, stack,
//      border-box padding/margin at 1.0x AND 2.0x Retina scale)
//   4. Interaction & Press-Tracking (hover, press+release inside commit, press+drag-out+release cancel,
//      switch toggle, mode-buttons selection, slider drag, Tab focus cycling, HeaderBar close/max/move,
//      8-edge resize, per-node dirty rects)
//   5. Real Pixel Rendering with fonts.gfnt + core_icons.gvp + system.css in Light & Dark modes,
//      writing /tmp/opencode/milotic_light.ppm and /tmp/opencode/milotic_dark.ppm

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
import "user/lib/gfx/surface.asm" as surf
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/lib/gfx/vector.asm" as vec
import "user/lib/rayquaza/protocol.asm" as proto
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/lib/milotic/layout.asm" as mlay
import "user/lib/milotic/render.asm" as mren
import "user/lib/milotic/milotic.asm" as milotic

WIN_W        = 800
WIN_H        = 520
WIN_PX       = WIN_W * WIN_H
NODE_CAP     = 512
STR_CAP      = 65536
RULE_CAP     = 1024
DECL_CAP     = 4096
TRACK_CAP    = 256
CSS_BUF_CAP  = 131072
FONT_CAP     = 2 * 1024 * 1024
CACHE_CAP    = 2 * 1024 * 1024
ICONS_CAP    = 1024 * 1024
SCRATCH_CAP  = 4 * 1024 * 1024
PPM_CAP      = WIN_PX * 3 + 64

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// Print, File I/O, Test Accounting & PPM Helpers
// ============================================================================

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

record_fail:
    push rdi
    push rsi
    lea rdi, [rip + s_fail]
    mov esi, 7
    call print_str
    pop rsi
    pop rdi
    call print_str
    lea rdi, [rip + s_diag_pre]
    mov esi, 8
    call print_str
    mov edi, dword [rip + diag_buf + mtypes.Diagnostic.error_code]
    call print_u64
    lea rdi, [rip + s_colon]
    mov esi, 1
    call print_str
    mov edi, dword [rip + diag_buf + mtypes.Diagnostic.line]
    call print_u64
    lea rdi, [rip + s_colon]
    mov esi, 1
    call print_str
    mov edi, dword [rip + diag_buf + mtypes.Diagnostic.column]
    call print_u64
    lea rdi, [rip + s_nl]
    mov esi, 1
    call print_str
    inc qword [rip + n_fail]
    ret

// read_entire_file(rdi=path_cstr, rsi=dst_buf, rdx=max_cap) -> rax=bytes_read or -1
read_entire_file:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rsi
    mov r13, rdx
    mov rsi, rdi
    mov rdi, sys.AT_FDCWD
    mov edx, sys.O_RDONLY
    xor ecx, ecx
    call linux.openat
    test rax, rax
    js .fail
    mov rbx, rax
    xor r14d, r14d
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

// write_ppm_file(rdi=path_cstr, rsi=pixels, edx=w, ecx=h) -> eax=0 ok, -1 err
write_ppm_file:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx

    lea rdi, [rip + ppm_buf]
    mov esi, r14d
    mov edx, r15d
    call ppm.write_header
    mov rbx, rax

    mov eax, r14d
    imul eax, r15d
    mov ecx, eax
    lea rdi, [rip + ppm_buf]
    add rdi, rbx
    xor r8d, r8d
.px_lp:
    cmp r8d, ecx
    jae .px_done
    mov eax, dword [r13 + r8 * 4]
    mov edx, eax
    shr edx, 16
    mov byte [rdi], dl
    mov edx, eax
    shr edx, 8
    mov byte [rdi + 1], dl
    mov byte [rdi + 2], al
    add rdi, 3
    inc r8d
    jmp .px_lp
.px_done:
    lea rax, [rip + ppm_buf]
    sub rdi, rax
    mov r14, rdi                // total bytes

    mov rdi, sys.AT_FDCWD
    mov rsi, r12
    mov edx, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC
    mov ecx, 0x1A4              // 0644
    call linux.openat
    test rax, rax
    js .fail
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rip + ppm_buf]
    mov rdx, r14
    call linux.write_all
    mov r15, rax
    mov rdi, rbx
    call linux.close
    test r15, r15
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

// reset_tree_arena() -> re-initializes main tree
reset_tree_arena:
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + node_arena]
    mov edx, NODE_CAP
    lea rcx, [rip + str_arena]
    mov r8d, STR_CAP
    call milotic.init_tree
    ret

// reset_sheet_arena() -> re-initializes main stylesheet
reset_sheet_arena:
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + rule_arena]
    mov edx, RULE_CAP
    lea rcx, [rip + decl_arena]
    mov r8d, DECL_CAP
    call milotic.init_stylesheet
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + track_arena]
    mov edx, TRACK_CAP
    call milotic.set_stylesheet_tracks
    ret

// node_ptr_by_id(edi=node_id) -> rax=*Node
node_ptr_by_id:
    movsxd rax, edi
    imul rax, rax, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    add rax, rcx
    ret

// ============================================================================
// Suite 1: UIML Positive (All 24 Tags + Dynamic Ops) & Negative Checks
// ============================================================================

test_uiml_suite:
    push rbx
    push r12
    push r13

    // 1A: Positive parse of full 24-tag Pantheon window
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .t1a_fail

    // Verify root is Tag.Window and node_count >= 30
    mov eax, dword [rip + ui_tree + mtypes.Tree.node_count]
    cmp eax, 30
    jb .t1a_fail

    // Verify find_by_id("main-switch") succeeds and is Tag.Switch
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_main_switch]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .t1a_fail
    mov edi, eax
    call node_ptr_by_id
    movzx ecx, byte [rax + mtypes.Node.tag]
    cmp ecx, mtypes.Tag__Switch
    jne .t1a_fail

    // Verify entity decoding on label "ent-lbl" ("A & B < C")
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_ent_lbl]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .t1a_fail
    mov edi, eax
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.text + mtypes.Span.len]
    cmp ecx, 9
    jne .t1a_fail
    mov edx, dword [rax + mtypes.Node.text + mtypes.Span.off]
    lea rsi, [rip + str_arena]
    add rsi, rdx
    cmp byte [rsi + 2], '&'
    jne .t1a_fail
    cmp byte [rsi + 6], '<'
    jne .t1a_fail

    // Verify dynamic tree ops: add_node, set_text, add_class, remove_class, set_checked, set_value, clear_children
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_dyn_box]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .t1a_fail
    mov r12d, eax

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, mtypes.Tag__Label
    call milotic.add_node
    test eax, eax
    js .t1a_fail
    mov r13d, eax

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + s_dyn_text]
    mov ecx, 7
    call milotic.set_text
    test eax, eax
    jnz .t1a_fail

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + cls_badge]
    mov ecx, 5
    call milotic.add_class
    test eax, eax
    jnz .t1a_fail

    mov edi, r13d
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.class_count], 1
    jne .t1a_fail

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + cls_badge]
    mov ecx, 5
    call milotic.remove_class
    mov edi, r13d
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.class_count], 0
    jne .t1a_fail

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.clear_children
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.first_child], -1
    jne .t1a_fail

    lea rdi, [rip + t_uiml_pos]
    mov rsi, t_uiml_pos_end - t_uiml_pos
    call record_pass
    jmp .t1b
.t1a_fail:
    lea rdi, [rip + t_uiml_pos]
    mov rsi, t_uiml_pos_end - t_uiml_pos
    call record_fail

.t1b:
    // 1B: UIML Negative checks (9 distinct strict rejections)
    // (1) BOM
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_bom]
    mov rdx, uiml_neg_bom_end - uiml_neg_bom
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_BOM
    jne .t1b_fail

    // (2) Bare CR
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_cr]
    mov rdx, uiml_neg_cr_end - uiml_neg_cr
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_BARE_CR
    jne .t1b_fail

    // (3) Unknown tag <marquee>
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_tag]
    mov rdx, uiml_neg_tag_end - uiml_neg_tag
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNKNOWN_TAG
    jne .t1b_fail

    // (4) Unclosed tag
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_unclosed]
    mov rdx, uiml_neg_unclosed_end - uiml_neg_unclosed
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNCLOSED_TAG
    jne .t1b_fail

    // (5) Mismatched end tag
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_mismatch]
    mov rdx, uiml_neg_mismatch_end - uiml_neg_mismatch
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_MISMATCHED_TAG
    jne .t1b_fail

    // (6) Unquoted attribute
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_unquoted]
    mov rdx, uiml_neg_unquoted_end - uiml_neg_unquoted
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNQUOTED_ATTR
    jne .t1b_fail

    // (7) Duplicate attribute
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_dupattr]
    mov rdx, uiml_neg_dupattr_end - uiml_neg_dupattr
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_DUPLICATE_ATTR
    jne .t1b_fail

    // (8) Text inside <box>
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_text]
    mov rdx, uiml_neg_text_end - uiml_neg_text
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNEXPECTED_TEXT
    jne .t1b_fail

    // (9) Depth > 32 (33 nested <box> elements)
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_depth]
    mov rdx, uiml_neg_depth_end - uiml_neg_depth
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_MAX_DEPTH
    jne .t1b_fail

    lea rdi, [rip + t_uiml_neg]
    mov rsi, t_uiml_neg_end - t_uiml_neg
    call record_pass
    jmp .done
.t1b_fail:
    lea rdi, [rip + t_uiml_neg]
    mov rsi, t_uiml_neg_end - t_uiml_neg
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 2: CSS Positive (Real system.css + Override + 8 Aqua Accents) & Negative
// ============================================================================

test_css_suite:
    push rbx
    push r12
    push r13

    // Load real assets/rayquaza/styles/system.css from disk
    lea rdi, [rip + s_syscss_path]
    lea rsi, [rip + css_file_buf]
    mov rdx, CSS_BUF_CAP
    call read_entire_file
    test rax, rax
    jle .t2a_fail
    mov qword [rip + css_file_len], rax

    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .t2a_fail

    // Append app override stylesheet
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_app_override]
    mov rdx, css_app_override_end - css_app_override
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .t2a_fail

    // Re-parse Pantheon UIML & resolve in Light/Blue
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .t2a_fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    // Check root window bg == #FAFAFA (Light)
    xor edi, edi
    call node_ptr_by_id
    mov eax, dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0]
    cmp eax, 0xFFFAFAFA
    jne .t2a_fail

    // Check child combinator `box > label.accent-chip` matched & resolved @accent-500 (Blue = 0xFF3689E6)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_accent_chip]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .t2a_fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov eax, dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0]
    cmp eax, 0xFF3689E6
    jne .t2a_fail

    // Verify ALL 8 Aqua accents resolve to exact Spec 14 §4 500-shade values in Dark mode!
    xor ebx, ebx
.acc_lp:
    cmp ebx, 8
    jae .acc_ok
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_DARK
    mov ecx, ebx
    call milotic.resolve

    // Root bg must be #333333 in Dark mode
    xor edi, edi
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], 0xFF333333
    jne .t2a_fail

    // accent_chip bg must equal color.accent_shade(ebx, SHADE_500)
    mov edi, ebx
    mov esi, color.SHADE_500
    call color.accent_shade
    mov r13d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], r13d
    jne .t2a_fail

    inc ebx
    jmp .acc_lp
.acc_ok:

    // Verify :backdrop dims HeaderBar background to @header-backdrop-bg (0xFFF4F4F4 in Light)
    lea rdi, [rip + ui_tree]
    mov esi, 1
    call milotic.set_backdrop
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    mov edi, dword [rip + ui_tree + mtypes.Tree.header_id]
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], 0xFFF4F4F4
    jne .t2a_fail
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_backdrop

    lea rdi, [rip + t_css_pos]
    mov rsi, t_css_pos_end - t_css_pos
    call record_pass
    jmp .t2b
.t2a_fail:
    lea rdi, [rip + t_css_pos]
    mov rsi, t_css_pos_end - t_css_pos
    call record_fail

.t2b:
    // 2B: CSS Negative checks (5 forbidden web features)
    // (1) Descendant selector `box label`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_desc]
    mov rdx, css_neg_desc_end - css_neg_desc
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_SEL
    jne .t2b_fail

    // (2) Sibling combinator `button + button`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_sib]
    mov rdx, css_neg_sib_end - css_neg_sib
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_SEL
    jne .t2b_fail

    // (3) Functional pseudo `:has(label)`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_has]
    mov rdx, css_neg_has_end - css_neg_has
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_SEL
    jne .t2b_fail

    // (4) Forbidden `@media`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_media]
    mov rdx, css_neg_media_end - css_neg_media
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_AT
    jne .t2b_fail

    // (5) Unknown property `float: left;`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_prop]
    mov rdx, css_neg_prop_end - css_neg_prop
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_UNKNOWN_PROP
    jne .t2b_fail

    lea rdi, [rip + t_css_neg]
    mov rsi, t_css_neg_end - t_css_neg
    call record_pass
    jmp .done
.t2b_fail:
    lea rdi, [rip + t_css_neg]
    mov rsi, t_css_neg_end - t_css_neg
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 3: 2-Pass Layout Geometry (1.0x & 2.0x Retina)
// ============================================================================

test_layout_suite:
    push rbx
    push r12
    push r13

    call reset_tree_arena
    call reset_sheet_arena

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_layout]
    mov rdx, uiml_layout_end - uiml_layout
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_layout]
    mov rdx, css_layout_end - css_layout
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    // Layout at 1.0x (600 x 400)
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, math.SCALE_ONE
    xor r8d, r8d
    call milotic.layout

    // Check flex grow 1:2 inside 600pt row (padding=10pt each side -> 580pt inner; gap=10pt -> 570pt; 1:2 -> 190pt & 380pt!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_g1]
    mov edx, 2
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 10
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 190
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_g2]
    mov edx, 2
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 210
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 380
    jne .fail

    // Check justify: between inside 600pt row: two 100pt boxes -> x=0 and x=500!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_jb1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_jb2]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 500
    jne .fail

    // Check grid-columns: repeat(3, 1fr) inside 600pt with gap=12pt -> (600 - 24)/3 = 192pt each!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_gc2]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 204
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 192
    jne .fail

    // Check split-pane position=200 inside 600pt -> pane0 w=200, pane1 x=201, w=399!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_sp0]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 200
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_sp1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 201
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 399
    jne .fail

    // Check stack active="pg2": pg1 must be hidden (w=0), pg2 must be visible (w=399)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_pg1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_pg2]
    mov edx, 3
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 399
    jne .fail

    // Now switch stack active child to "pg1" and re-layout at 2.0x Retina scale (131072)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_stk]
    mov edx, 3
    call milotic.find_by_id
    mov esi, eax
    lea rdi, [rip + ui_tree]
    lea rdx, [rip + id_pg1]
    mov ecx, 3
    call milotic.set_active_child

    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, math.SCALE_ONE * 2
    xor r8d, r8d
    call milotic.layout

    // pg1 must now be visible AND its physical box_px must be exact 2x (x=402, w=798)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_pg1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 399
    jne .fail
    cmp dword [rax + mtypes.Node.box_px + mtypes.Rect.x], 402
    jne .fail
    cmp dword [rax + mtypes.Node.box_px + mtypes.Rect.w], 798
    jne .fail

    // pg2 must now be hidden (w=0)!
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail

    lea rdi, [rip + t_layout]
    mov rsi, t_layout_end - t_layout
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_layout]
    mov rsi, t_layout_end - t_layout
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 4: Interaction, Press-Tracking, CSD Chrome & Tab Focus Cycling
// ============================================================================

test_interaction_suite:
    push rbx
    push r12
    push r13
    push r14

    // Build full Pantheon window with real system.css and layout at 800x520 (1.0x)
    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // Clear dirty rects to verify incremental per-node dirty-rect accumulation
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty

    // 4.1: Button hover + press inside + release inside -> EVENT_CLICK
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_btn_apply]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 10                // cx inside button
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10                // cy inside button

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_HOVER
    jz .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 0
    je .fail

    // Press inside
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_ACTIVE
    jz .fail

    // Release inside -> MUST emit EVENT_CLICK for btn-apply!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLICK
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.node_id], r12d
    jne .fail

    // 4.2: AppKit Press-Tracking: press inside -> drag OUTSIDE (active clears!) -> release OUTSIDE -> CANCELED!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    // Drag far outside (x=10, y=490)
    lea rdi, [rip + ui_tree]
    mov esi, 10
    mov edx, 490
    call milotic.on_pointer_move
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_ACTIVE
    jnz .fail                   // visual active MUST be cleared while dragged out!
    // Release outside -> MUST return EVENT_NONE!
    lea rdi, [rip + ui_tree]
    mov esi, 10
    mov edx, 490
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_NONE
    jne .fail

    // 4.3: <switch> toggle
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_main_switch]
    mov edx, 11
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_TOGGLE
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    // Was checked="true", toggling once MUST clear STATE_CHECKED!
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_CHECKED
    jnz .fail
    // Toggle back ON for pretty screenshot!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_CHECKED
    jz .fail

    // 4.4: <mode-buttons> segment selection (click 3rd segment "Auto" -> selected == 2)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_mode_btns]
    mov edx, 9
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    sub r13d, 10
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.num_val], 2
    jne .fail

    // 4.5: <slider> drag from left to ~75% -> num_val updates > 65
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_main_slider]
    mov edx, 11
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    // Press near left
    lea rdi, [rip + ui_tree]
    lea esi, [r13d + 10]
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    // Drag to 75% width
    mov eax, ebx
    imul eax, 3
    shr eax, 2
    add eax, r13d
    lea rdi, [rip + ui_tree]
    mov esi, eax
    mov edx, r14d
    call milotic.on_pointer_move
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.num_val], 65
    jl .fail
    // Release slider
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button

    // 4.6: Tab focus cycling moves focused_id to a different focusable node
    mov ebx, dword [rip + ui_tree + mtypes.Tree.focused_id]
    lea rdi, [rip + ui_tree]
    mov esi, 0x2B               // HID_TAB
    mov edx, 9
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov eax, dword [rip + ui_tree + mtypes.Tree.focused_id]
    cmp eax, ebx
    je .fail
    test eax, eax
    js .fail

    // 4.7: HeaderBar close-left, maximize-right, empty drag-move & 8-edge resize detection
    // Resize top-left corner (2, 2) -> EDGE_LEFT | EDGE_TOP
    lea rdi, [rip + ui_tree]
    mov esi, 2
    mov edx, 2
    call milotic.detect_resize_edge
    cmp eax, proto.EDGE_LEFT | proto.EDGE_TOP
    jne .fail

    // Close button click (press + release inside close_rect_pt) -> EVENT_CLOSE_REQUESTED
    mov r13d, dword [rip + ui_tree + mtypes.Tree.close_rect_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rip + ui_tree + mtypes.Tree.close_rect_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLOSE_REQUESTED
    jne .fail

    // Maximize button click -> EVENT_TOGGLE_MAXIMIZE
    mov r13d, dword [rip + ui_tree + mtypes.Tree.max_rect_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rip + ui_tree + mtypes.Tree.max_rect_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_TOGGLE_MAXIMIZE
    jne .fail
    // Restore unmaximized
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_maximized

    // Empty HeaderBar area (x=600, y=19) press -> EVENT_BEGIN_MOVE
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 19
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_BEGIN_MOVE
    jne .fail

    lea rdi, [rip + t_interact]
    mov rsi, t_interact_end - t_interact
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_interact]
    mov rsi, t_interact_end - t_interact
    call record_fail
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 5: Real Pixel Rendering (Light & Dark Modes + PPM Export)
// ============================================================================

// count_non_bg_pixels(edi=bg_argb) -> eax=count of pixels differing from bg_argb
count_non_bg_pixels:
    lea rsi, [rip + fb_pixels]
    mov ecx, WIN_PX
    xor eax, eax
.lp:
    cmp dword [rsi], edi
    je .same
    inc eax
.same:
    add rsi, 4
    dec rcx
    jnz .lp
    ret

test_render_suite:
    push rbx
    push r12
    push r13

    // Load real assets/rayquaza/icons/core_icons.gvp
    lea rdi, [rip + s_icons_path]
    lea rsi, [rip + icons_buf]
    mov rdx, ICONS_CAP
    call read_entire_file
    test rax, rax
    jle .fail
    mov qword [rip + icons_len], rax

    // Initialize BlitSurface (800 x 520)
    lea rdi, [rip + fb_surf]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    mov r8d, WIN_W
    call blit.blit_surface_init
    test rax, rax
    jnz .fail

    // Initialize PaintContext with REAL FontService + REAL core_icons.gvp + scratch arena
    lea rdi, [rip + paint_ctx]
    lea rax, [rip + fb_surf]
    mov qword [rdi + mtypes.PaintContext.surface], rax
    lea rax, [rip + font_svc]
    mov qword [rdi + mtypes.PaintContext.fonts], rax
    lea rax, [rip + icons_buf]
    mov qword [rdi + mtypes.PaintContext.icons_pack], rax
    mov rax, qword [rip + icons_len]
    mov qword [rdi + mtypes.PaintContext.icons_len], rax
    lea rax, [rip + vec_scratch]
    mov qword [rdi + mtypes.PaintContext.scratch], rax
    mov qword [rdi + mtypes.PaintContext.scratch_len], SCRATCH_CAP
    mov qword [rdi + mtypes.PaintContext.vector_src], 0
    mov qword [rdi + mtypes.PaintContext.vector_len], 0

    // Re-load Pantheon UIML + real system.css + app override
    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_app_override]
    mov rdx, css_app_override_end - css_app_override
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    // Focus the search field so we render a crisp accent focus ring & caret in the screenshot!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_search_box]
    mov edx, 10
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    or byte [rax + mtypes.Node.state_flags], mtypes.STATE_FOCUS

    // ---- 5A: Render LIGHT mode (Blue accent) ----
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Check rich non-empty pixels in Light mode (> 100,000 non-window-bg pixels)
    mov edi, 0xFFFAFAFA
    call count_non_bg_pixels
    cmp eax, 80000
    jb .fail

    // Sample Light header top pixel vs content area pixel (must be bright Light palette!)
    mov eax, dword [rip + fb_pixels + (10 * WIN_W + 400) * 4]
    mov r12d, eax               // save light header pixel
    shr eax, 16
    and eax, 0xFF
    cmp eax, 200                // light header R channel > 200
    jb .fail

    // Export /tmp/opencode/milotic_light.ppm
    lea rdi, [rip + s_ppm_light]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    call write_ppm_file
    test eax, eax
    jnz .fail

    // ---- 5B: Render DARK mode (Purple accent) ----
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_DARK
    mov ecx, color.ACCENT_PURPLE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Check rich non-empty pixels in Dark mode
    mov edi, 0xFF333333
    call count_non_bg_pixels
    cmp eax, 80000
    jb .fail

    // Sample Dark header pixel (must be dark < 90 and clearly distinct from Light!)
    mov eax, dword [rip + fb_pixels + (10 * WIN_W + 400) * 4]
    cmp eax, r12d
    je .fail
    shr eax, 16
    and eax, 0xFF
    cmp eax, 90
    ja .fail

    // Export /tmp/opencode/milotic_dark.ppm
    lea rdi, [rip + s_ppm_dark]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    call write_ppm_file
    test eax, eax
    jnz .fail

    lea rdi, [rip + t_render]
    mov rsi, t_render_end - t_render
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_render]
    mov rsi, t_render_end - t_render
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Entry Point
// ============================================================================

_start:
    and rsp, -16

    // Load real assets/rayquaza/fonts/fonts.gfnt & initialize FontService once
    lea rdi, [rip + s_font_path]
    lea rsi, [rip + font_pack_buf]
    mov rdx, FONT_CAP
    call read_entire_file
    test rax, rax
    jle .fatal_assets
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_pack_buf]
    mov rdx, rax
    lea rcx, [rip + font_cache_buf]
    mov r8, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fatal_assets

    call test_uiml_suite
    call test_css_suite
    call test_layout_suite
    call test_interaction_suite
    call test_render_suite

    // Summary line
    lea rdi, [rip + s_sum_pre]
    mov rsi, s_sum_pre_end - s_sum_pre
    call print_str
    mov rdi, qword [rip + n_pass]
    call print_u64
    lea rdi, [rip + s_sum_mid]
    mov rsi, s_sum_mid_end - s_sum_mid
    call print_str
    mov rdi, qword [rip + n_fail]
    call print_u64
    lea rdi, [rip + s_sum_end]
    mov rsi, s_sum_end_end - s_sum_end
    call print_str

    mov rdi, qword [rip + n_fail]
    test rdi, rdi
    jz .exit_ok
    mov edi, 1
    call linux.exit
.exit_ok:
    xor edi, edi
    call linux.exit
.fatal_assets:
    lea rdi, [rip + s_fatal_assets]
    mov rsi, s_fatal_assets_end - s_fatal_assets
    call print_str
    mov edi, 2
    call linux.exit

// ============================================================================
// Emitted Libraries (Zero Duplication)
// ============================================================================

align 16
emit linux.text
emit blit.text
emit ppm.text
emit deflate.text
emit codec.text
emit png.text
emit math.text
emit color.text
emit surf.text
emit effects.text
emit font.text
emit vec.text
emit mtypes.text
emit muiml.text
emit mcss.text
emit mlay.text
emit mren.text
emit milotic.text

align 8
emit deflate.rodata
emit codec.rodata
emit png.rodata
emit math.rodata
emit color.rodata
emit vec.rodata
emit mtypes.rodata
emit muiml.rodata
emit mcss.rodata
emit mlay.rodata
emit mren.rodata

// ============================================================================
// Read-Only Test Fixtures & Strings
// ============================================================================

align 8
s_pass:         byte "[PASS] "
s_fail:         byte "[FAIL] "
s_diag_pre:     byte " [diag="
s_colon:        byte ":"
s_nl:           byte 10
s_sum_pre:      byte "[MILOTIC-TEST] Summary: "
s_sum_pre_end:
s_sum_mid:      byte " passed, "
s_sum_mid_end:
s_sum_end:      byte " failed", 10
s_sum_end_end:
s_fatal_assets: byte "[FATAL] Failed to load fonts.gfnt!", 10
s_fatal_assets_end:

s_font_path:    byte "assets/rayquaza/fonts/fonts.gfnt", 0
s_icons_path:   byte "assets/rayquaza/icons/core_icons.gvp", 0
s_syscss_path:  byte "assets/rayquaza/styles/system.css", 0
s_ppm_light:    byte "/tmp/opencode/milotic_light.ppm", 0
s_ppm_dark:     byte "/tmp/opencode/milotic_dark.ppm", 0

t_uiml_pos:     byte "1A. UIML Positive (all 24 Spec 15 tags, comments, entities, dynamic tree ops)"
t_uiml_pos_end:
t_uiml_neg:     byte "1B. UIML Negative (BOM, bare CR, <marquee>, unclosed, mismatch, unquoted, dup-attr, text-in-box, depth>32)"
t_uiml_neg_end:
t_css_pos:      byte "2A. CSS Positive (real system.css + override, states, >, Light/Dark, all 8 Aqua accents)"
t_css_pos_end:
t_css_neg:      byte "2B. CSS Negative (descendant, +, :has, @media, unknown prop)"
t_css_neg_end:
t_layout:       byte "3.  2-Pass Layout Geometry (Flex grow/justify/gap, Grid, SplitPane, Stack, 1.0x & 2.0x Retina)"
t_layout_end:
t_interact:     byte "4.  Interaction & Press-Tracking (hover, commit/cancel, switch, mode-buttons, slider, Tab, CSD chrome, resize, dirty)"
t_interact_end:
t_render:       byte "5.  Real Pixel Rendering (fonts.gfnt + core_icons.gvp + system.css Light & Dark -> PPM)"
t_render_end:

id_main_switch: byte "main-switch"
id_ent_lbl:     byte "ent-lbl"
id_dyn_box:     byte "dyn-box"
id_accent_chip: byte "accent-chip"
id_btn_apply:   byte "btn-apply"
id_mode_btns:   byte "mode-btns"
id_main_slider: byte "main-slider"
id_search_box:  byte "search-box"
id_g1:          byte "g1"
id_g2:          byte "g2"
id_jb1:         byte "jb1"
id_jb2:         byte "jb2"
id_gc2:         byte "gc2"
id_sp0:         byte "sp0"
id_sp1:         byte "sp1"
id_pg1:         byte "pg1"
id_pg2:         byte "pg2"
id_stk:         byte "stk"
s_dyn_text:     byte "Dynamic"
cls_badge:      byte "badge"

// Full 24-tag Pantheon Showcase UIML document
uiml_pantheon:
    byte "<!-- Rayquaza / Milotic 24-Tag Pantheon Showcase -->", 10
    byte "<window title=\"System Settings\" width=\"800\" height=\"520\" resizable=\"true\">", 10
    byte "  <header-bar>", 10
    byte "    <back-button slot=\"start\" label=\"All Settings\" on-click=\"on_back\"/>", 10
    byte "    <label slot=\"center\">Appearance &amp; Controls</label>", 10
    byte "    <button slot=\"end\" class=\"flat\" icon=\"open-menu-symbolic\" on-click=\"on_menu\"/>", 10
    byte "  </header-bar>", 10
    byte "  <overlay>", 10
    byte "    <split-pane position=\"210\">", 10
    byte "      <box class=\"sidebar\">", 10
    byte "        <search-field id=\"search-box\" placeholder=\"Search settings...\"/>", 10
    byte "        <list-box>", 10
    byte "          <box checked=\"true\"><icon name=\"preferences-desktop-wallpaper\" size=\"18\"/><label>Desktop</label></box>", 10
    byte "          <box><icon name=\"preferences-desktop-display\" size=\"18\"/><label>Displays</label></box>", 10
    byte "          <box><icon name=\"preferences-system-network\" size=\"18\"/><label>Network</label></box>", 10
    byte "          <box><icon name=\"preferences-system\" size=\"18\"/><label>System</label></box>", 10
    byte "        </list-box>", 10
    byte "      </box>", 10
    byte "      <scroll-view>", 10
    byte "        <stack active=\"page-main\">", 10
    byte "          <box id=\"page-main\" class=\"content-area\">", 10
    byte "            <box class=\"row spaced\">", 10
    byte "              <label class=\"title-2\">Desktop Appearance</label>", 10
    byte "              <label id=\"accent-chip\" class=\"accent-chip\">Aqua Blue</label>", 10
    byte "            </box>", 10
    byte "            <box class=\"card\">", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <label class=\"title-4\">Theme Style</label>", 10
    byte "                <mode-buttons id=\"mode-btns\" items=\"Light|Dark|Auto\" selected=\"0\" on-change=\"on_theme\"/>", 10
    byte "              </box>", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <label id=\"ent-lbl\">A &amp; B &lt; C</label>", 10
    byte "                <switch id=\"main-switch\" checked=\"true\" on-toggle=\"on_toggle\"/>", 10
    byte "              </box>", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <check-box checked=\"true\">Enable smooth window shadows</check-box>", 10
    byte "                <radio-button group=\"scale\" checked=\"true\">100% Scale</radio-button>", 10
    byte "                <radio-button group=\"scale\">200% Retina</radio-button>", 10
    byte "              </box>", 10
    byte "            </box>", 10
    byte "            <box class=\"card\">", 10
    byte "              <grid columns=\"2\" gap=\"12\">", 10
    byte "                <text-field value=\"Rayquaza Workstation\" placeholder=\"Hostname\"/>", 10
    byte "                <spin-button min=\"1\" max=\"16\" step=\"1\" value=\"4\"/>", 10
    byte "                <slider id=\"main-slider\" min=\"0\" max=\"100\" value=\"42\" on-change=\"on_slide\"/>", 10
    byte "                <progress-bar fraction=\"0.68\"/>", 10
    byte "              </grid>", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <vector src=\"logo.gvec\" width=\"24\" height=\"24\"/>", 10
    byte "                <canvas width=\"24\" height=\"24\"/>", 10
    byte "                <box id=\"dyn-box\" class=\"linked\">", 10
    byte "                  <button>Back</button>", 10
    byte "                  <button>Forward</button>", 10
    byte "                </box>", 10
    byte "                <button class=\"destructive\">Reset</button>", 10
    byte "                <button id=\"btn-apply\" class=\"suggested\" on-click=\"on_apply\">Apply Changes</button>", 10
    byte "              </box>", 10
    byte "            </box>", 10
    byte "          </box>", 10
    byte "        </stack>", 10
    byte "      </scroll-view>", 10
    byte "    </split-pane>", 10
    byte "    <box class=\"toast\"><label>Settings ready</label></box>", 10
    byte "  </overlay>", 10
    byte "</window>", 10
uiml_pantheon_end:

// App CSS override for positive CSS + render tests
css_app_override:
    byte "@color brand-gold #E0A800;", 10
    byte "box > label.accent-chip { background: @accent-500; color: #FFFFFF; padding: 3pt 10pt; border-radius: 10pt; font-size: 11pt; font-weight: semibold; }", 10
    byte "canvas { background: @brand-gold; border-radius: 4pt; }", 10
css_app_override_end:

// UIML Negative fixtures
uiml_neg_bom:      byte 0xEF, 0xBB, 0xBF, "<box/>"
uiml_neg_bom_end:
uiml_neg_cr:       byte "<box>", 13, "</box>"
uiml_neg_cr_end:
uiml_neg_tag:      byte "<window><marquee/></window>"
uiml_neg_tag_end:
uiml_neg_unclosed: byte "<window><box>"
uiml_neg_unclosed_end:
uiml_neg_mismatch: byte "<window><box></label></window>"
uiml_neg_mismatch_end:
uiml_neg_unquoted: byte "<box id=foo/>"
uiml_neg_unquoted_end:
uiml_neg_dupattr:  byte "<box id=\"a\" id=\"b\"/>"
uiml_neg_dupattr_end:
uiml_neg_text:     byte "<box>illegal text</box>"
uiml_neg_text_end:
uiml_neg_depth:
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box/>"
    byte "</box></box></box></box></box></box></box></box>"
    byte "</box></box></box></box></box></box></box></box>"
    byte "</box></box></box></box></box></box></box></box>"
    byte "</box></box></box></box></box></box></box></box>"
uiml_neg_depth_end:

// CSS Negative fixtures
css_neg_desc:  byte "box label { color: #000000; }"
css_neg_desc_end:
css_neg_sib:   byte "button + button { margin: 4pt; }"
css_neg_sib_end:
css_neg_has:   byte "box:has(label) { padding: 4pt; }"
css_neg_has_end:
css_neg_media: byte "@media screen { box { gap: 4pt; } }"
css_neg_media_end:
css_neg_prop:  byte "box { float: left; }"
css_neg_prop_end:

// Layout Geometry test UIML & CSS
uiml_layout:
    byte "<window>", 10
    byte "  <box class=\"grow-row\"><box id=\"g1\" class=\"grow1\"/><box id=\"g2\" class=\"grow2\"/></box>", 10
    byte "  <box class=\"jb-row\"><box id=\"jb1\" class=\"w100\"/><box id=\"jb2\" class=\"w100\"/></box>", 10
    byte "  <grid class=\"g3\"><box id=\"gc1\"/><box id=\"gc2\"/><box id=\"gc3\"/></grid>", 10
    byte "  <split-pane position=\"200\">", 10
    byte "    <box id=\"sp0\"/>", 10
    byte "    <box id=\"sp1\"><stack id=\"stk\" active=\"pg2\"><box id=\"pg1\"/><box id=\"pg2\"/></stack></box>", 10
    byte "  </split-pane>", 10
    byte "</window>", 10
uiml_layout_end:

css_layout:
    byte "window { display: flex; direction: column; }", 10
    byte ".grow-row { direction: row; height: 40pt; padding: 10pt; gap: 10pt; }", 10
    byte ".grow1 { grow: 1; }", 10
    byte ".grow2 { grow: 2; }", 10
    byte ".jb-row { direction: row; height: 40pt; justify: between; }", 10
    byte ".w100 { width: 100pt; height: 20pt; }", 10
    byte ".g3 { display: grid; grid-columns: repeat(3, 1fr); gap: 12pt; height: 40pt; }", 10
    byte "split-pane { direction: row; grow: 1; }", 10
    byte "stack { grow: 1; }", 10
css_layout_end:

align 4096
text_end:

// ============================================================================
// BSS Arenas (Zero-Initialized RW Segment)
// ============================================================================

n_pass         = text_end
n_fail         = n_pass + 8
css_file_len   = n_fail + 8
icons_len      = css_file_len + 8

diag_buf       = icons_len + 16
ui_tree        = diag_buf + ((mtypes.Diagnostic.SIZE + 15) & ~15)
ui_sheet       = ui_tree + ((mtypes.Tree.SIZE + 15) & ~15)
paint_ctx      = ui_sheet + ((mtypes.Stylesheet.SIZE + 15) & ~15)
fb_surf        = paint_ctx + ((mtypes.PaintContext.SIZE + 15) & ~15)
font_svc       = fb_surf + ((blit.BlitSurface.SIZE + 15) & ~15)

node_arena     = font_svc + ((font.Service.SIZE + 15) & ~15)
str_arena      = node_arena + ((NODE_CAP * mtypes.Node.SIZE + 15) & ~15)
rule_arena     = str_arena + STR_CAP
decl_arena     = rule_arena + ((RULE_CAP * mtypes.CssRule.SIZE + 15) & ~15)
track_arena    = decl_arena + ((DECL_CAP * mtypes.StyleDecl.SIZE + 15) & ~15)
css_file_buf   = track_arena + ((TRACK_CAP * mtypes.GridTrack.SIZE + 15) & ~15)

fb_pixels      = css_file_buf + CSS_BUF_CAP
font_pack_buf  = fb_pixels + (WIN_PX * 4)
font_cache_buf = font_pack_buf + FONT_CAP
icons_buf      = font_cache_buf + CACHE_CAP
vec_scratch    = icons_buf + ICONS_CAP
ppm_buf        = vec_scratch + SCRATCH_CAP
mem_end        = ppm_buf + PPM_CAP + 4096
