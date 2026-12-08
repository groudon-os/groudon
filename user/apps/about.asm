// user/apps/about.asm — Interactive Standalone Dual-Arch macOS Catalina "About Groudon" App
// Demonstrates Groudon's capability-isolated Ring-3 graphical app model + interactive Catalina AppKit widgets:
//   - Unified Catalina metallic toolbar (`WIN_F_UNIFIED_TITLE`) with LIVE clickable [Overview | Displays | Storage] tabs!
//   - Live circular Catalina Island OS medallion (`DRAW_OP_OS_EMBLEM`, Day in Light / Night in Dark!)
//   - Two-weight 28pt MTSDF display hero: SemiBold "Groudon " + Regular "Catalina"
//   - Interactive `[ System Report... ]` (launches Activity Monitor via WIN_MSG_ACTION!) and `[ Software Update... ]`
//   - Zero display, input, console, or filesystem handles (ONLY Slot 3 H_APP_WINDOW!)
//   - Sleeps at 0% CPU on a single Port until `WIN_MSG_MOUSE` or `WIN_MSG_PLEASE_CLOSE`.

import "l0/types.asm" as typ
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
    str_title:   byte "About Groudon", 0
    str_tab0:    byte "Overview", 0
    str_tab1:    byte "Displays", 0
    str_tab2:    byte "Storage", 0
    str_h1a:     byte "Groudon ", 0
    str_h1b:     byte "Catalina", 0
    str_ver:     byte "Version 10.15.7 (Groudon SMP W^X)", 0
    str_model:   byte "Groudon Workstation (Dual-Arch x86_64 / arm64)", 0
    str_k1:      byte "Processor", 0
    str_v1:      byte "4-Core 64-bit SMP (x86_64 / arm64)", 0
    str_k2:      byte "Memory", 0
    str_v2:      byte "256 MB Physical RAM (Zero-Leak)", 0
    str_k3:      byte "Graphics", 0
    str_v3:      byte "VirtIO-GPU / GOP Catalina Glass", 0
    str_k4:      byte "Storage", 0
    str_v4:      byte "GFS v2 Copy-on-Write Volume", 0
    str_k5:      byte "Security", 0
    str_v5:      byte "W^X GEX1 + Capability Isolation", 0
    str_btn1:    byte "System Report...", 0
    str_btn2:    byte "Software Update...", 0
    str_upd_ok:  byte "Your system is up to date - Groudon Catalina 10.15.7", 0
    str_rep_ok:  byte "Opened Activity Monitor System Report.", 0
    str_footer:  byte "TM and (C) 2026 Groudon OS Project. All Rights Reserved.", 0

    // Tab 1: Displays
    str_d_hdr:   byte "Built-in Retina Display", 0
    str_d_sub:   byte "Native HiDPI Linear-Light Compositor (12-bit sRGB)", 0
    str_d_k1:    byte "Graphics", 0
    str_d_v1:    byte "VirtIO-GPU 2D / UEFI GOP Catalina Glass", 0
    str_d_k2:    byte "Scaling", 0
    str_d_v2:    byte "Arbitrary Fixed-Point HiDPI + ClearType LCD", 0
    str_d_k3:    byte "Typography", 0
    str_d_v3:    byte "Hybrid Signed-Area Outline + 48px MTSDF", 0

    // Tab 2: Storage
    str_s_hdr:   byte "Groudon HD", 0
    str_s_sub:   byte "16.0 MB GFS v2 Copy-on-Write Volume  (10.2 MB available)", 0
    str_s_l1:    byte "System 3.5 MB", 0
    str_s_l2:    byte "Apps 0.9 MB", 0
    str_s_l3:    byte "Assets 1.4 MB", 0
    str_s_k1:    byte "Format", 0
    str_s_v1:    byte "GFS v2 Copy-on-Write (CRC32C Verified)", 0
    str_s_k2:    byte "Integrity", 0
    str_s_v2:    byte "Atomic Superblock + Zero-Flash Ledger", 0
end

region bss, write, nobits, align=16
    port_h:      reserve u64
    active_tab:  reserve u64
    status_mode: reserve u64
    frame_seq:   reserve u64
    msg_buf:     reserve u8[2048]
    rx_buf:      reserve u8[128]
    ev_buf:      reserve u8[4 * ipc.PortEvent.SIZE]
end

region text, exec, align=16
    // paint_scene() — builds & commits retained Catalina AppKit draw list for active_tab (0, 1, or 2)!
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

                // ---- Top Unified Toolbar Neutral Catalina Segmented Control (Overview | Displays | Storage) ----
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (148 << 16) | 0xFFEA
                movi @a3, (224 << 16) | 18
                a4 = wmsg.WIDGET_SEG_TRACK
                a5 = 3
                invoke win.win_draw_widget
                pos := r0

                // Active neutral Catalina toolbar pill (occludes adjacent dividers cleanly!)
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

                // Authentic Catalina Toolbar Tab Labels (11pt Regular — active inverts to white/dark!)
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

                    // 28pt MTSDF Two-Weight Display Hero: "Groudon " (SemiBold) + "Catalina" (Regular)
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
                    addr @a4, str_model
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // 5 tight Catalina 11pt inline key+value spec rows (512pixels ~9pt inline gap!)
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
                    addr @a4, str_v1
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
                    addr @a4, str_v2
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
                    movi @a2, (246 << 16) | 134
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_v3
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
                    movi @a2, (240 << 16) | 151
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
                    movi @a2, (243 << 16) | 168
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_v5
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Authentic 19pt Catalina Raised Push Buttons (11pt Regular weight!)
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

                    // Optional live feedback caption from clicking [System Report...] or [Software Update...]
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
                    movi @a2, (172 << 16) | 88
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_d_hdr
                    movi @a5, (17 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (124 << 16) | 112
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_d_sub
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Authentic Catalina Inset Group Box with display specs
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
                    addr @a4, str_d_v1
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
                    addr @a4, str_d_v3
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
                    a4 = wmsg.ICON_ID_FOLDER
                    invoke win.win_draw_icon
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (108 << 16) | 32
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_hdr
                    movi @a5, (16 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (108 << 16) | 56
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_s_sub
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Authentic Catalina Segmented Storage Usage Bar (System Red + Apps Blue + Assets Orange + Free!)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (108 << 16) | 84
                    movi @a3, (376 << 16) | 18
                    a4 = 4
                    a5 = wmsg.THEME_COL_CONTROL_BG
                    invoke win.win_draw_round_rect
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (109 << 16) | 85
                    movi @a3, (88 << 16) | 16
                    a4 = 3
                    movi @a5, 0xFFE55552
                    invoke win.win_draw_round_rect
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (199 << 16) | 85
                    movi @a3, (36 << 16) | 16
                    movi @a4, 0xFF2F7BF7
                    invoke win.win_draw_fill
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (237 << 16) | 85
                    movi @a3, (52 << 16) | 16
                    movi @a4, 0xFFF08833
                    invoke win.win_draw_fill
                    pos := r0

                    // Color legend dots + labels
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (114 << 16) | 116
                    a3 = 4
                    movi @a4, 0xFFE55552
                    invoke win.win_draw_circle
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (124 << 16) | 110
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_s_l1
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (226 << 16) | 116
                    a3 = 4
                    movi @a4, 0xFF2F7BF7
                    invoke win.win_draw_circle
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (236 << 16) | 110
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_s_l2
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (324 << 16) | 116
                    a3 = 4
                    movi @a4, 0xFFF08833
                    invoke win.win_draw_circle
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (334 << 16) | 110
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_s_l3
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Storage Details Catalina Inset Group Box
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (36 << 16) | 146
                    movi @a3, (448 << 16) | 74
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 160
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_k1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (132 << 16) | 160
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_v1
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 184
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_k2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (132 << 16) | 184
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_s_v2
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0
                end

                // ---- Shared Catalina Copyright Footer (subtle tertiary gray, centered) ----
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (124 << 16) | 243
                a3 = wmsg.THEME_COL_TERTIARY
                addr @a4, str_footer
                movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                invoke win.win_draw_text_styled
                pos := r0

                // Commit draw list atomically with incremented frame_seq!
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

            // 1. Open authentic 520x268 Catalina utility window (unified toolbar, non-resizable!)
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

            // 3. Create Port & sleep at 0% CPU until WIN_MSG_MOUSE or WIN_MSG_PLEASE_CLOSE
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

            // Reload port_h cleanly (avoids aapcs64 a0/r0 x0 alias clobber!)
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
                    elseif t1 == wmsg.WIN_MSG_MOUSE then
                        if r0 >=u wmsg.WinMouseEv.SIZE then
                            a1:32 = mem32[t0 + wmsg.WinMouseEv.down]
                            a2:32 = mem32[t0 + wmsg.WinMouseEv.btn]
                            if a1 == 1 then
                                if a2 == 1 then
                                    // Signed 32-bit logical coords (y < 0 in unified toolbar!)
                                    a3:32 = mem32[t0 + wmsg.WinMouseEv.x]
                                    a4:32 = mem32[t0 + wmsg.WinMouseEv.y]
                                    // Portable 32 -> 64 sign extension (zero arch-specific syntax!)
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

                                    // Check Top Toolbar Segmented Tabs (y in [-24 .. -1], x in [148 .. 372])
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

                                    // Check Overview Push Buttons (active_tab == 0, y in [194 .. 216])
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
                                                        // [ System Report... ] -> open Activity Monitor live!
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
                                                        // [ Software Update... ] -> show up-to-date status!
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
