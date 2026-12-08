// user/apps/about.asm — Interactive Standalone Dual-Arch "About Groudon" App
// Emergent, real hardware specs read directly from read-only GroudonSysPage (SYSPAGE_VA) + live WIN_MSG_READY display metrics:
//   - Unified metallic toolbar (`WIN_F_UNIFIED_TITLE`) with clickable [Overview | Displays | Storage] tabs
//   - Live circular OS medallion (`DRAW_OP_OS_EMBLEM`, Day in Light / Night in Dark)
//   - Two-weight 28pt MTSDF display hero: SemiBold "Groudon " + Regular "OS"
//   - Real emergent Processor (live CPU count + arch), Memory (live physical RAM), Display (live WxH), Page Size
//   - Interactive `[ System Report... ]` (opens Activity Monitor via WIN_MSG_ACTION) and `[ Software Update... ]`
//   - Zero display, input, console, or filesystem handles (ONLY Slot 3 H_APP_WINDOW; 0% idle CPU)

import "l0/types.asm" as typ
import "l0/syspage.asm" as spg
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/window_messages.asm" as wmsg
import "user/lib/window.asm" as win

if_arch x86
    bits 64
end

export _start

H_SLOT_SELF_JOB = (1 << 16) | 2

region rodata, alloc, align=8
    str_title:    byte "About Groudon", 0
    str_tab0:     byte "Overview", 0
    str_tab1:     byte "Displays", 0
    str_tab2:     byte "Storage", 0
    str_h1a:      byte "Groudon ", 0
    str_h1b:      byte "OS", 0
    str_ver:      byte "Version 0.1.0", 0
    str_mod_x64:  byte "Groudon (x86_64)", 0
    str_mod_a64:  byte "Groudon (ARM64)", 0
    str_arch_x64: byte "x86_64", 0
    str_arch_a64: byte "ARM64", 0
    str_core_x64: byte "-Core x86_64", 0
    str_core_a64: byte "-Core ARM64", 0
    str_mb_sfx:   byte " MB", 0
    str_gb_sfx:   byte " GB", 0
    str_kb_sfx:   byte " KB", 0
    str_x_sep:    byte " x ", 0
    str_disp_sfx: byte " (32-bit sRGB)", 0
    str_k1:       byte "Processor", 0
    str_k2:       byte "Memory", 0
    str_k3:       byte "Display", 0
    str_k4:       byte "Startup Disk", 0
    str_v4:       byte "Groudon HD", 0
    str_k5:       byte "Page Size", 0
    str_btn1:     byte "System Report...", 0
    str_btn2:     byte "Software Update...", 0
    str_upd_ok:   byte "Your system is up to date - Groudon 0.1.0", 0
    str_rep_ok:   byte "Opened Activity Monitor.", 0
    str_footer:   byte "TM and (C) 2026 Groudon OS Project. All Rights Reserved.", 0

    // Tab 1: Displays
    str_d_hdr:    byte "Built-in Display", 0
    str_d_k1:     byte "Resolution", 0
    str_d_k2:     byte "Color Depth", 0
    str_d_v2:     byte "32-bit Linear sRGB", 0
    str_d_k3:     byte "Architecture", 0

    // Tab 2: Storage
    str_s_hdr:    byte "Groudon HD", 0
    str_s_sub:    byte "GFS Copy-on-Write Volume", 0
    str_s_k1:     byte "File System", 0
    str_s_v1:     byte "GFS", 0
    str_s_k2:     byte "Memory", 0
    str_s_k3:     byte "Processor", 0
end

region bss, write, nobits, align=16
    port_h:       reserve u64
    active_tab:   reserve u64
    status_mode:  reserve u64
    frame_seq:    reserve u64
    arch_id:      reserve u64
    cpu_count:    reserve u64
    mem_bytes:    reserve u64
    page_bytes:   reserve u64
    scr_w:        reserve u64
    scr_h:        reserve u64
    buf_proc:     reserve u8[48]
    buf_mem:      reserve u8[48]
    buf_disp:     reserve u8[48]
    buf_disp_sub: reserve u8[64]
    buf_page:     reserve u8[32]
    msg_buf:      reserve u8[2048]
    rx_buf:       reserve u8[128]
    ev_buf:       reserve u8[4 * ipc.PortEvent.SIZE]
end

region text, exec, align=16

    // fmt_u64(arg0=dst, arg1=val) -> ret0=end_ptr (writes decimal ASCII, no trailing NUL)
    // Pure subtraction powers-of-10 formatter (zero hardware div, portable x86_64 + aarch64!)
    align 4
    fmt_u64:
        do
            let dst @ abi.s0, val @ abi.s1, started @ abi.s2, divv @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dst = a0
                val = a1
                started = 0
                if val == 0 then
                    t0 = 48
                    mem8[dst] = t0
                    dst += 1
                    r0 := dst
                    goto .done
                end
                movi @divv, 1000000000
                while divv >=u 1 do
                    t0 = 0
                    while val >=u divv do
                        val -= divv
                        t0 += 1
                    end
                    if t0 ~= 0 then
                        started = 1
                    end
                    if started ~= 0 then
                        t0 += 48
                        mem8[dst] = t0
                        dst += 1
                    end
                    // divv /= 10 via clean step ladder
                    movi @t1, 1000000000
                    if divv == t1 then
                        movi @divv, 100000000
                    else
                        movi @t1, 100000000
                        if divv == t1 then
                            movi @divv, 10000000
                        else
                            movi @t1, 10000000
                            if divv == t1 then
                                movi @divv, 1000000
                            else
                                movi @t1, 1000000
                                if divv == t1 then
                                    movi @divv, 100000
                                else
                                    movi @t1, 100000
                                    if divv == t1 then
                                        movi @divv, 10000
                                    else
                                        movi @t1, 10000
                                        if divv == t1 then
                                            movi @divv, 1000
                                        else
                                            movi @t1, 1000
                                            if divv == t1 then
                                                movi @divv, 100
                                            else
                                                movi @t1, 100
                                                if divv == t1 then
                                                    divv = 10
                                                elseif divv == 10 then
                                                    divv = 1
                                                else
                                                    divv = 0
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
                r0 := dst
            .done:
            end
            ret
        end

    // fmt_cstr(arg0=dst, arg1=src) -> ret0=end_ptr (copies NUL-terminated string, writes NUL)
    align 4
    fmt_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
        .loop:
            t0 = mem8[a1]
            mem8[a0] = t0
            if t0 == 0 then
                goto .done
            end
            a0 += 1
            a1 += 1
            goto .loop
        .done:
            r0 := a0
            ret
        end

    // rebuild_sys_strings() — formats all emergent hardware strings from live SysPage + Display metrics!
    align 4
    rebuild_sys_strings:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                // 1. Processor: "<cpu_count>-Core x86_64" or "<cpu_count>-Core ARM64"
                addr @a0, buf_proc
                addr @t0, cpu_count
                a1 = mem64[t0]
                if a1 == 0 then
                    a1 = 1
                end
                invoke fmt_u64
                a0 := r0
                addr @t0, arch_id
                t1 = mem64[t0]
                if t1 == 2 then
                    addr @a1, str_core_a64
                else
                    addr @a1, str_core_x64
                end
                invoke fmt_cstr

                // 2. Memory: "<N> MB" (or "<N> GB" when >= 1024 MB), rounded to nearest MB
                addr @t0, mem_bytes
                t1 = mem64[t0]
                movi @t0, 524288
                t1 += t0
                t1 >>= 20                           // MiB
                if t1 == 0 then
                    t1 = 1
                end
                movi @t0, 1024
                if t1 >=u t0 then
                    t1 += 512
                    t1 >>= 10                       // GiB
                    addr @a0, buf_mem
                    a1 := t1
                    invoke fmt_u64
                    a0 := r0
                    addr @a1, str_gb_sfx
                    invoke fmt_cstr
                else
                    addr @a0, buf_mem
                    a1 := t1
                    invoke fmt_u64
                    a0 := r0
                    addr @a1, str_mb_sfx
                    invoke fmt_cstr
                end

                // 3. Display: "<scr_w> x <scr_h>" & Displays subtitle "<scr_w> x <scr_h> (32-bit sRGB)"
                addr @a0, buf_disp
                addr @t0, scr_w
                a1 = mem64[t0]
                invoke fmt_u64
                a0 := r0
                addr @a1, str_x_sep
                invoke fmt_cstr
                a0 := r0
                addr @t0, scr_h
                a1 = mem64[t0]
                invoke fmt_u64
                t0 = 0
                mem8[r0] = t0

                addr @a0, buf_disp_sub
                addr @a1, buf_disp
                invoke fmt_cstr
                a0 := r0
                addr @a1, str_disp_sfx
                invoke fmt_cstr

                // 4. Page Size: "<page_kb> KB"
                addr @a0, buf_page
                addr @t0, page_bytes
                a1 = mem64[t0]
                a1 >>= 10
                if a1 == 0 then
                    a1 = 4
                end
                invoke fmt_u64
                a0 := r0
                addr @a1, str_kb_sfx
                invoke fmt_cstr
            end
            ret
        end

    // paint_scene() — builds & commits retained AppKit draw list for active_tab (0, 1, or 2)
    align 4
    paint_scene:
        do
            let pos @ abi.s0, tab @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, active_tab
                tab = mem64[t0]
                pos = 0

                // ---- Top Unified Toolbar Segmented Control (Overview | Displays | Storage) ----
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (148 << 16) | 0xFFEA
                movi @a3, (224 << 16) | 18
                a4 = wmsg.WIDGET_SEG_TRACK
                a5 = 3
                invoke win.win_draw_widget
                pos := r0

                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                if tab == 0 then
                    movi @a2, (148 << 16) | 0xFFEA
                    movi @a3, (75 << 16) | 18
                elseif tab == 1 then
                    movi @a2, (222 << 16) | 0xFFEA
                    movi @a3, (76 << 16) | 18
                else
                    movi @a2, (297 << 16) | 0xFFEA
                    movi @a3, (75 << 16) | 18
                end
                a4 = wmsg.WIDGET_SEG_ACTIVE
                a5 = 0
                invoke win.win_draw_widget
                pos := r0

                // Toolbar Tab Labels (11pt Regular — active inverts via semantic theme color)
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (162 << 16) | 0xFFEC
                if tab == 0 then
                    a3 = wmsg.THEME_COL_SEG_ACT_TEXT
                else
                    a3 = wmsg.THEME_COL_SEG_INA_TEXT
                end
                addr @a4, str_tab0
                movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                invoke win.win_draw_text_styled
                pos := r0

                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (238 << 16) | 0xFFEC
                if tab == 1 then
                    a3 = wmsg.THEME_COL_SEG_ACT_TEXT
                else
                    a3 = wmsg.THEME_COL_SEG_INA_TEXT
                end
                addr @a4, str_tab1
                movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                invoke win.win_draw_text_styled
                pos := r0

                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (314 << 16) | 0xFFEC
                if tab == 2 then
                    a3 = wmsg.THEME_COL_SEG_ACT_TEXT
                else
                    a3 = wmsg.THEME_COL_SEG_INA_TEXT
                end
                addr @a4, str_tab2
                movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                invoke win.win_draw_text_styled
                pos := r0

                if tab == 0 then
                    // ==================== TAB 0: OVERVIEW ====================
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (32 << 16) | 40
                    a3 = 128
                    a4 = 0
                    invoke win.win_draw_os_emblem
                    pos := r0

                    // 28pt MTSDF Two-Weight Display Hero: "Groudon " (SemiBold) + "OS" (Regular)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 22
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_h1a
                    movi @a5, (28 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (309 << 16) | 22
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_h1b
                    movi @a5, (28 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 56
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_ver
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 80
                    a3 = wmsg.THEME_COL_LABEL
                    addr @t0, arch_id
                    t1 = mem64[t0]
                    if t1 == 2 then
                        addr @a4, str_mod_a64
                    else
                        addr @a4, str_mod_x64
                    end
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // 5 emergent 11pt inline key+value hardware spec rows
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 100
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_k1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (252 << 16) | 100
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_proc
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 117
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_k2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (242 << 16) | 117
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_mem
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 134
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_k3
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (238 << 16) | 134
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_disp
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 151
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_k4
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (268 << 16) | 151
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_v4
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 168
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_k5
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (252 << 16) | 168
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_page
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // 19pt Raised Push Buttons
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 195
                    movi @a3, (108 << 16) | 19
                    a4 = wmsg.WIDGET_PUSH_BTN
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (201 << 16) | 198
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_btn1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (310 << 16) | 195
                    movi @a3, (122 << 16) | 19
                    a4 = wmsg.WIDGET_PUSH_BTN
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (321 << 16) | 198
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_btn2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @t0, status_mode
                    t1 = mem64[t0]
                    if t1 == 1 then
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (190 << 16) | 222
                        a3 = wmsg.THEME_COL_ACCENT
                        addr @a4, str_rep_ok
                        movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                        invoke win.win_draw_text_styled
                        pos := r0
                    elseif t1 == 2 then
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (190 << 16) | 222
                        a3 = wmsg.THEME_COL_ACCENT
                        addr @a4, str_upd_ok
                        movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                        invoke win.win_draw_text_styled
                        pos := r0
                    end
                elseif tab == 1 then
                    // ==================== TAB 1: DISPLAYS ====================
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (228 << 16) | 18
                    a3 = 64
                    a4 = wmsg.ICON_ID_SETTINGS
                    invoke win.win_draw_icon
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (196 << 16) | 88
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_d_hdr
                    movi @a5, (17 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (182 << 16) | 112
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, buf_disp_sub
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (36 << 16) | 138
                    movi @a3, (448 << 16) | 86
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 150
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_d_k1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (148 << 16) | 150
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_disp
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 172
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_d_k2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (148 << 16) | 172
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_d_v2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 194
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_d_k3
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (148 << 16) | 194
                    a3 = wmsg.THEME_COL_LABEL
                    addr @t0, arch_id
                    t1 = mem64[t0]
                    if t1 == 2 then
                        addr @a4, str_arch_a64
                    else
                        addr @a4, str_arch_x64
                    end
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0
                else
                    // ==================== TAB 2: STORAGE ====================
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (36 << 16) | 30
                    a3 = 56
                    a4 = wmsg.ICON_ID_DISK
                    invoke win.win_draw_icon
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (108 << 16) | 34
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_hdr
                    movi @a5, (16 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (108 << 16) | 58
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_s_sub
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (36 << 16) | 112
                    movi @a3, (448 << 16) | 100
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 126
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_k1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (148 << 16) | 126
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_v1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 152
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_k2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (148 << 16) | 152
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_mem
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 178
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_k3
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (148 << 16) | 178
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, buf_proc
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0
                end

                // ---- Shared Copyright Footer ----
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (124 << 16) | 243
                a3 = wmsg.THEME_COL_TERTIARY
                addr @a4, str_footer
                movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                invoke win.win_draw_text_styled
                pos := r0

                // Commit draw list atomically
                addr @t0, frame_seq
                t1 = mem64[t0]
                t1 += 1
                mem64[t0] = t1
                movi @a0, win.H_APP_WINDOW
                addr @a1, msg_buf
                a2 := pos
                a3 := t1
                invoke win.win_show_drawing
            end
            ret
        end

    align 4
    _start:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 0. Read live hardware topology directly from read-only GroudonSysPage (zero syscalls!)
            movi @t0, typ.SYSPAGE_VA
            t1:32 = mem32[t0 + spg.GroudonSysPage.arch_id]
            addr @a0, arch_id
            mem64[a0] = t1
            t1:32 = mem32[t0 + spg.GroudonSysPage.cpu_count]
            addr @a0, cpu_count
            mem64[a0] = t1
            t1:32 = mem32[t0 + spg.GroudonSysPage.page_size]
            addr @a0, page_bytes
            mem64[a0] = t1
            t1 = mem64[t0 + spg.GroudonSysPage.mem_total_bytes]
            addr @a0, mem_bytes
            mem64[a0] = t1
            // Default display size until WIN_MSG_READY delivers live compositor resolution
            movi @t1, 1024
            addr @a0, scr_w
            mem64[a0] = t1
            movi @t1, 768
            addr @a0, scr_h
            mem64[a0] = t1
            invoke rebuild_sys_strings

            // 1. Open 520x268 utility window (unified toolbar, non-resizable)
            movi @a0, win.H_APP_WINDOW
            movi @a1, 520
            movi @a2, 268
            a3 = wmsg.WIN_F_CLOSABLE | wmsg.WIN_F_UNIFIED_TITLE
            addr @a4, str_title
            invoke win.win_open
            if r0 ~= err.OK then
                goto .exit
            end

            // 2. Render initial Overview tab
            invoke paint_scene

            // 3. Create Port & sleep at 0% CPU until WIN_MSG_READY, WIN_MSG_MOUSE, or WIN_MSG_PLEASE_CLOSE
            a0 = sc.SYS_PORT_CREATE
            movi @a1, H_SLOT_SELF_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit
            end
            addr @t0, port_h
            mem64[t0] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, win.H_APP_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = 1
            a5 = 0
            invoke usys.u_syscall5

        .wait_loop:
            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 4
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit
            end

        .drain_ev:
            movi @a0, win.H_APP_WINDOW
            addr @a1, rx_buf
            a2 = 128
            invoke win.win_recv_event
            if r1 == err.OK then
                if r0 >=u wmsg.WinMsgHeader.SIZE then
                    addr @t0, rx_buf
                    t1 = mem16[t0 + wmsg.WinMsgHeader.kind]
                    if t1 == wmsg.WIN_MSG_PLEASE_CLOSE then
                        goto .exit
                    elseif t1 == wmsg.WIN_MSG_READY then
                        // Live display resolution packed in hdr.aux = (scr_w << 16) | scr_h!
                        a1:32 = mem32[t0 + wmsg.WinMsgHeader.aux]
                        a2 := a1
                        a2 >>= 16
                        a3 := a1
                        movi @t1, 0xFFFF
                        a3 &= t1
                        if a2 ~= 0 then
                            if a3 ~= 0 then
                                addr @t1, scr_w
                                mem64[t1] = a2
                                addr @t1, scr_h
                                mem64[t1] = a3
                                invoke rebuild_sys_strings
                                invoke paint_scene
                            end
                        end
                    elseif t1 == wmsg.WIN_MSG_MOUSE then
                        if r0 >=u wmsg.WinMouseEv.SIZE then
                            a1:32 = mem32[t0 + wmsg.WinMouseEv.down]
                            a2:32 = mem32[t0 + wmsg.WinMouseEv.btn]
                            if a1 == 1 then
                                if a2 == 1 then
                                    a3:32 = mem32[t0 + wmsg.WinMouseEv.x]
                                    a4:32 = mem32[t0 + wmsg.WinMouseEv.y]
                                    movi @t1, 0x80000000
                                    if a3 >=u t1 then
                                        movi @t1, 0x100000000
                                        a3 -= t1
                                    end
                                    movi @t1, 0x80000000
                                    if a4 >=u t1 then
                                        movi @t1, 0x100000000
                                        a4 -= t1
                                    end

                                    // Top Toolbar Segmented Tabs (y in [-24 .. -1], x in [148 .. 372])
                                    movi @t1, -24
                                    if a4 >=s t1 then
                                        movi @t1, -1
                                        if a4 <=s t1 then
                                            movi @t1, 148
                                            if a3 >=s t1 then
                                                movi @t1, 223
                                                if a3 <s t1 then
                                                    addr @t1, active_tab
                                                    a5 = 0
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 297
                                                if a3 <s t1 then
                                                    addr @t1, active_tab
                                                    a5 = 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 372
                                                if a3 <=s t1 then
                                                    addr @t1, active_tab
                                                    a5 = 2
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // Overview Push Buttons (active_tab == 0, y in [194 .. 216])
                                    addr @t1, active_tab
                                    a5 = mem64[t1]
                                    if a5 == 0 then
                                        movi @t1, 194
                                        if a4 >=s t1 then
                                            movi @t1, 216
                                            if a4 <=s t1 then
                                                movi @t1, 190
                                                if a3 >=s t1 then
                                                    movi @t1, 298
                                                    if a3 <=s t1 then
                                                        addr @t1, status_mode
                                                        a5 = 1
                                                        mem64[t1] = a5
                                                        movi @a0, win.H_APP_WINDOW
                                                        a1 = 1
                                                        invoke win.win_send_action
                                                        invoke paint_scene
                                                        goto .drain_ev
                                                    end
                                                end
                                                movi @t1, 310
                                                if a3 >=s t1 then
                                                    movi @t1, 432
                                                    if a3 <=s t1 then
                                                        addr @t1, status_mode
                                                        a5 = 2
                                                        mem64[t1] = a5
                                                        invoke paint_scene
                                                        goto .drain_ev
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
                goto .drain_ev
            end
            movi @t0, err.ERR_PEER_CLOSED
            if r1 == t0 then
                goto .exit
            end
            goto .wait_loop

        .exit:
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        end

    emit usys.text
    emit win.text
end
