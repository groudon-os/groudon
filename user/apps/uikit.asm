// user/apps/uikit.asm — Interactive Standalone Dual-Arch macOS Catalina UI Kit Showcase Board
// Demonstrates EVERY native Catalina AppKit widget, control state, dropdown, input, slider, swatch & typography scale:
//   - Tab 0 (Showcase): Full 2x2 interactive board — Push/Primary/Toolbar/Disabled buttons, Segmented controls,
//     live Pop-Up Menu dropdown overlay, Pull-Down button, Checkboxes (Unchecked/Checked/Mixed '-'), Radio group,
//     all 8 live Catalina Accent Color swatches, Text Field + Placeholder + Search Field (focus halo),
//     Disclosure triangle, Capsule Badges, Continuous Slider, Tick-Marked Pentagon Slider, Stepper, Progress & Scrollbar!
//   - Tab 1 (States & Menus): Complete visual regression matrix of Normal / Hover / Pressed / Inactive / Disabled / Focused!
//   - Tab 2 (Typography): Full macOS Catalina 10.15 HIG type ramp (26pt..10pt Sans/Bold/Serif/Mono) + Theme Colors + Icons!
//
// Zero display, input, console, or filesystem handles — ONLY Slot 3 H_APP_WINDOW (100% capability-isolated, 0% idle CPU).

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
    str_title:     byte "UI Kit", 0
    str_tab0:      byte "Showcase", 0
    str_tab1:      byte "States", 0
    str_tab2:      byte "Typography", 0

    str_hero:      byte "Groudon UI Kit", 0
    str_hero_sub:  byte "Native reusable widget & typography board", 0
    str_bdg_ver:   byte "0.1.0", 0
    str_bdg_live:  byte "Live", 0
    str_btn_theme: byte "Appearance", 0

    // Quadrant Headers
    str_q1:        byte "Buttons, Tabs & Menus", 0
    str_q2:        byte "Selection & System Accent", 0
    str_q3:        byte "Text Fields, Search & Badges", 0
    str_q4:        byte "Sliders, Stepper & Progress", 0

    // Q1 strings
    str_save:      byte "Save", 0
    str_cancel:    byte "Cancel", 0
    str_share:     byte "Share", 0
    str_off:       byte "Off", 0
    str_seg_a:     byte "Day", 0
    str_seg_b:     byte "Auto", 0
    str_seg_c:     byte "Night", 0
    str_pop0:      byte "Vibrant Glass", 0
    str_pop1:      byte "Tinted Accent", 0
    str_pop2:      byte "Classic Solid", 0
    str_pulldown:  byte "Actions", 0
    str_disc:      byte "Capability details", 0
    str_disc_info: byte "Slot 3 IPC only - Zero VMO, 100% W^X PIC", 0
    str_pop_chk:   byte "*", 0

    // Q2 strings
    str_cb0:       byte "Translucent vibrancy", 0
    str_cb1:       byte "Subpixel LCD antialiasing", 0
    str_cb2:       byte "Mixed permissions (click)", 0
    str_rad0:      byte "Small", 0
    str_rad1:      byte "Medium", 0
    str_rad2:      byte "Large", 0
    str_accent_l:  byte "Live System Accent (click any swatch):", 0

    // Q3 strings
    str_tf_val:    byte "Groudon HD", 0
    str_tf_ph:     byte "Enter server address...", 0
    str_srch_val:  byte "Groudon", 0
    str_b_appkit:  byte "AppKit", 0
    str_b_wx:      byte "W^X PIC", 0
    str_b_alert:   byte "Alert", 0
    str_b_dual:    byte "Dual-Arch", 0

    // Q4 strings
    str_sl_cont:   byte "Continuous Slider + Stepper:", 0
    str_sl_tick:   byte "Tick-Marked Pentagon Slider:", 0
    str_prog_lbl:  byte "Determinate Progress:", 0
    str_slow:      byte "Slow", 0
    str_fast:      byte "Fast", 0

    // Tab 1: States Matrix
    str_st_hdr:    byte "Control States Matrix (Normal / Hover / Pressed / Inactive / Disabled)", 0
    str_st_norm:   byte "Normal", 0
    str_st_hov:    byte "Hover", 0
    str_st_prs:    byte "Pressed", 0
    str_st_ina:    byte "Inactive", 0
    str_st_dis:    byte "Disabled", 0
    str_st_pri:    byte "Primary", 0
    str_st_push:   byte "Push", 0
    str_st_tb:     byte "Toolbar", 0
    str_st_chk:    byte "Checked", 0
    str_st_mix:    byte "Mixed", 0
    str_st_unchk:  byte "Off", 0
    str_st_f_tf:   byte "Focused field", 0
    str_st_n_tf:   byte "Unfocused field", 0
    str_st_d_tf:   byte "Disabled field", 0
    str_st_pop_a:  byte "Pop-Up Active", 0
    str_st_pop_i:  byte "Pop-Up Inactive", 0
    str_st_pop_d:  byte "Pop-Up Disabled", 0
    str_st_pd_a:   byte "Pull-Down", 0
    str_st_pd_d:   byte "Pull-Down Off", 0

    // Tab 2: Typography & Theme
    str_t_26:      byte "26pt Large Title - Groudon 0.1.0", 0
    str_t_22:      byte "22pt Title 1 - Window Heading", 0
    str_t_17:      byte "17pt Title 2 - Sheet & Panel Header", 0
    str_t_15:      byte "15pt Title 3 - Card Section Title", 0
    str_t_13b:     byte "13pt Headline SemiBold - Menu Bar & Alert Lead", 0
    str_t_13:      byte "13pt Body Regular - Standard UI & Control Labels", 0
    str_t_12:      byte "12pt Callout - Finder List & Toolbar Text", 0
    str_t_11:      byte "11pt Subheadline - Sidebar & Small Controls", 0
    str_t_10:      byte "10pt Footnote / Tertiary Caption - Status & Metadata", 0
    str_t_serif:   byte "14pt IBM Plex Serif - Notes & Editorial Reading", 0
    str_t_mono:    byte "11pt IBM Plex Mono - 0123456789  ABCDEF  monospace", 0
    str_t_cols:    byte "Semantic Theme Palette & Vector Icons:", 0

    str_footer:    byte "Click any control, swatch, dropdown, slider, stepper, or tab to test live Groudon UI Kit behavior.", 0
end

region bss, write, nobits, align=16
    port_h:      reserve u64
    active_tab:  reserve u64
    seg_choice:  reserve u64
    popup_idx:   reserve u64
    popup_open:  reserve u64
    cb0_val:     reserve u64
    cb1_val:     reserve u64
    cb2_val:     reserve u64
    radio_idx:   reserve u64
    disc_open:   reserve u64
    focus_fld:   reserve u64    // 0 = text field focused, 1 = search field focused
    slider_pct:  reserve u64
    tick_pct:    reserve u64
    step_prs:    reserve u64
    frame_seq:   reserve u64
    msg_buf:     reserve u8[wmsg.WinMsgHeader.SIZE + wmsg.WIN_MAX_DRAW_BYTES]
    rx_buf:      reserve u8[128]
    ev_buf:      reserve u8[4 * ipc.PortEvent.SIZE]
end

region text, exec, align=16

    // paint_scene() — renders retained draw-list for active_tab (0=Showcase, 1=States, 2=Typography)
    align 4
    paint_scene:
        do
            let pos @ abi.s0, tab @ abi.s1, tmp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, active_tab
                tab = mem64[t0]
                pos = 0

                // ---- Unified Catalina Toolbar 3-Tab Segmented Control (x=184..484, y=-22, h=18) ----
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (184 << 16) | 0xFFEA
                movi @a3, (300 << 16) | 18
                a4 = wmsg.WIDGET_SEG_TRACK
                a5 = 3
                invoke win.win_draw_widget
                pos := r0

                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                if tab == 0 then
                    movi @a2, (184 << 16) | 0xFFEA
                    movi @a3, (101 << 16) | 18
                elseif tab == 1 then
                    movi @a2, (284 << 16) | 0xFFEA
                    movi @a3, (101 << 16) | 18
                else
                    movi @a2, (384 << 16) | 0xFFEA
                    movi @a3, (100 << 16) | 18
                end
                a4 = wmsg.WIDGET_SEG_ACTIVE
                a5 = 0
                invoke win.win_draw_widget
                pos := r0

                // Toolbar tab labels (active inverts automatically via THEME_COL_SEG_ACT_TEXT!)
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (206 << 16) | 0xFFEC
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
                movi @a2, (316 << 16) | 0xFFEC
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
                movi @a2, (403 << 16) | 0xFFEC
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
                    // ==================== TAB 0: FULL INTERACTIVE SHOWCASE BOARD ====================
                    // Hero Strip (y=10..46)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (18 << 16) | 10
                    a3 = 32
                    a4 = wmsg.ICON_ID_ICONS
                    invoke win.win_draw_icon
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (58 << 16) | 9
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_hero
                    movi @a5, (17 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (58 << 16) | 30
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_hero_sub
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (206 << 16) | 11
                    movi @a3, (42 << 16) | 16
                    movi @a4, (0 << 8) | wmsg.WIDGET_BADGE
                    addr @a5, str_bdg_ver
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (254 << 16) | 11
                    movi @a3, (36 << 16) | 16
                    movi @a4, (3 << 8) | wmsg.WIDGET_BADGE
                    addr @a5, str_bdg_live
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (552 << 16) | 14
                    movi @a3, (100 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_btn_theme
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // ---- Q1 Group Box (x=16..326, y=54..234): Buttons, Tabs & Menus ----
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (16 << 16) | 54
                    movi @a3, (310 << 16) | 180
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 62
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_q1
                    movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Q1 Row 1: Primary, Standard Push, Toolbar, Disabled Push
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 84
                    movi @a3, (68 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_PRIMARY_BTN
                    addr @a5, str_save
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (104 << 16) | 84
                    movi @a3, (68 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_cancel
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (180 << 16) | 84
                    movi @a3, (66 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_TOOLBAR_BTN
                    addr @a5, str_share
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (254 << 16) | 84
                    movi @a3, (58 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_off
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Q1 Row 2: In-Window Accent Segmented Control [Day | Auto | Night]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 116
                    movi @a3, (284 << 16) | 22
                    a4 = wmsg.WIDGET_SEG_TRACK
                    movi @a5, 0x103
                    invoke win.win_draw_widget
                    pos := r0

                    addr @t0, seg_choice
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    if tmp == 0 then
                        movi @a2, (28 << 16) | 116
                        movi @a3, (95 << 16) | 22
                    elseif tmp == 1 then
                        movi @a2, (122 << 16) | 116
                        movi @a3, (96 << 16) | 22
                    else
                        movi @a2, (217 << 16) | 116
                        movi @a3, (95 << 16) | 22
                    end
                    a4 = wmsg.WIDGET_SEG_ACTIVE
                    a5 = 1
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (62 << 16) | 120
                    if tmp == 0 then
                        movi @a3, wmsg.DRAW_COL_RAW | 0xFFFFFF
                    else
                        a3 = wmsg.THEME_COL_LABEL
                    end
                    addr @a4, str_seg_a
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (156 << 16) | 120
                    if tmp == 1 then
                        movi @a3, wmsg.DRAW_COL_RAW | 0xFFFFFF
                    else
                        a3 = wmsg.THEME_COL_LABEL
                    end
                    addr @a4, str_seg_b
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (248 << 16) | 120
                    if tmp == 2 then
                        movi @a3, wmsg.DRAW_COL_RAW | 0xFFFFFF
                    else
                        a3 = wmsg.THEME_COL_LABEL
                    end
                    addr @a4, str_seg_c
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Q1 Row 3: Interactive Pop-Up Menu Button + Pull-Down Button
                    addr @t0, popup_idx
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 148
                    movi @a3, (162 << 16) | 20
                    movi @a4, (0 << 8) | wmsg.WIDGET_POPUP_BTN
                    if tmp == 0 then
                        addr @a5, str_pop0
                    elseif tmp == 1 then
                        addr @a5, str_pop1
                    else
                        addr @a5, str_pop2
                    end
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (200 << 16) | 148
                    movi @a3, (112 << 16) | 20
                    movi @a4, (0 << 8) | wmsg.WIDGET_PULLDOWN_BTN
                    addr @a5, str_pulldown
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Q1 Row 4: Interactive Disclosure Triangle
                    addr @t0, disc_open
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (34 << 16) | 186
                    movi @a3, (12 << 16) | 12
                    a4 := tmp
                    a4 <<= 8
                    a4 |= wmsg.WIDGET_DISCLOSURE
                    addr @a5, str_disc
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    if tmp ~= 0 then
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (44 << 16) | 204
                        a3 = wmsg.THEME_COL_SECONDARY
                        addr @a4, str_disc_info
                        movi @a5, (10 << 8) | wmsg.FONT_FACE_MONO
                        invoke win.win_draw_text_styled
                        pos := r0
                    end

                    // ---- Q2 Group Box (x=342..652, y=54..234): Selection & System Accent ----
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (342 << 16) | 54
                    movi @a3, (310 << 16) | 180
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 62
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_q2
                    movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // 3 Interactive Checkboxes (cb2 starts Mixed = 2!)
                    addr @t0, cb0_val
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 84
                    movi @a3, (14 << 16) | 14
                    a4 := tmp
                    a4 <<= 8
                    a4 |= wmsg.WIDGET_CHECKBOX
                    addr @a5, str_cb0
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @t0, cb1_val
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 106
                    movi @a3, (14 << 16) | 14
                    a4 := tmp
                    a4 <<= 8
                    a4 |= wmsg.WIDGET_CHECKBOX
                    addr @a5, str_cb1
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @t0, cb2_val
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 128
                    movi @a3, (14 << 16) | 14
                    a4 := tmp
                    a4 <<= 8
                    a4 |= wmsg.WIDGET_CHECKBOX
                    addr @a5, str_cb2
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // 3 Mutually-Exclusive Radio Buttons
                    addr @t0, radio_idx
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 154
                    movi @a3, (16 << 16) | 16
                    if tmp == 0 then
                        movi @a4, (1 << 8) | wmsg.WIDGET_RADIO
                    else
                        movi @a4, (0 << 8) | wmsg.WIDGET_RADIO
                    end
                    addr @a5, str_rad0
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (446 << 16) | 154
                    movi @a3, (16 << 16) | 16
                    if tmp == 1 then
                        movi @a4, (1 << 8) | wmsg.WIDGET_RADIO
                    else
                        movi @a4, (0 << 8) | wmsg.WIDGET_RADIO
                    end
                    addr @a5, str_rad1
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (548 << 16) | 154
                    movi @a3, (16 << 16) | 16
                    if tmp == 2 then
                        movi @a4, (1 << 8) | wmsg.WIDGET_RADIO
                    else
                        movi @a4, (0 << 8) | wmsg.WIDGET_RADIO
                    end
                    addr @a5, str_rad2
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Live 8-Color Catalina Accent Swatch Row (x=366 + i*28, y=208)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 180
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_accent_l
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    tmp = 0
                    while tmp <u 8 do
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        // x = 366 + tmp * 28
                        t0 := tmp
                        t1 = 28
                        t0 *= t1
                        t0 += 366
                        t0 <<= 16
                        t1 = 208
                        t0 |= t1
                        a2 := t0
                        movi @a3, (16 << 16) | 16
                        a4 = wmsg.WIDGET_ACCENT_SWATCH
                        a5 := tmp
                        a5 |= 0x200
                        invoke win.win_draw_widget
                        pos := r0
                        tmp += 1
                    end

                    // ---- Q3 Group Box (x=16..326, y=246..430): Text Fields, Search & Badges ----
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (16 << 16) | 246
                    movi @a3, (310 << 16) | 184
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 254
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_q3
                    movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @t0, focus_fld
                    tmp = mem64[t0]

                    // Value Text Field (focused when focus_fld == 0)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 278
                    movi @a3, (284 << 16) | 22
                    if tmp == 0 then
                        movi @a4, (wmsg.WIDGET_ST_FOCUSED << 8) | wmsg.WIDGET_TEXT_FIELD
                    else
                        movi @a4, (0 << 8) | wmsg.WIDGET_TEXT_FIELD
                    end
                    addr @a5, str_tf_val
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Placeholder Text Field
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 310
                    movi @a3, (284 << 16) | 22
                    movi @a4, (2 << 8) | wmsg.WIDGET_TEXT_FIELD
                    addr @a5, str_tf_ph
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Live Search Field (focused when focus_fld == 1)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 342
                    movi @a3, (284 << 16) | 22
                    if tmp == 1 then
                        movi @a4, (wmsg.WIDGET_ST_FOCUSED << 8) | wmsg.WIDGET_SEARCH
                    else
                        movi @a4, (0 << 8) | wmsg.WIDGET_SEARCH
                    end
                    addr @a5, str_srch_val
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Row of 4 Catalina Capsule Status Badges
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 382
                    movi @a3, (58 << 16) | 18
                    movi @a4, (0 << 8) | wmsg.WIDGET_BADGE
                    addr @a5, str_b_appkit
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (94 << 16) | 382
                    movi @a3, (66 << 16) | 18
                    movi @a4, (3 << 8) | wmsg.WIDGET_BADGE
                    addr @a5, str_b_wx
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (168 << 16) | 382
                    movi @a3, (50 << 16) | 18
                    movi @a4, (1 << 8) | wmsg.WIDGET_BADGE
                    addr @a5, str_b_alert
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (226 << 16) | 382
                    movi @a3, (74 << 16) | 18
                    movi @a4, (2 << 8) | wmsg.WIDGET_BADGE
                    addr @a5, str_b_dual
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // ---- Q4 Group Box (x=342..652, y=246..430): Sliders, Stepper, Progress & Scrollbar ----
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (342 << 16) | 246
                    movi @a3, (310 << 16) | 184
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 254
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_q4
                    movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Continuous Slider (w=200pt for zero-division click math!) + Stepper
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 274
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_sl_cont
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @t0, slider_pct
                    tmp = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 290
                    movi @a3, (200 << 16) | 18
                    a4 = wmsg.WIDGET_SLIDER
                    a5 := tmp
                    invoke win.win_draw_widget
                    pos := r0

                    addr @t0, step_prs
                    t1 = mem64[t0]
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (574 << 16) | 287
                    movi @a3, (15 << 16) | 22
                    a4 = wmsg.WIDGET_STEPPER
                    a5 := t1
                    invoke win.win_draw_widget
                    pos := r0

                    // Tick-Marked Pentagon Slider
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 322
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_sl_tick
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @t0, tick_pct
                    t1 = mem64[t0]
                    t1 |= 0x100
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 338
                    movi @a3, (200 << 16) | 22
                    a4 = wmsg.WIDGET_SLIDER
                    a5 := t1
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 364
                    a3 = wmsg.THEME_COL_TERTIARY
                    addr @a4, str_slow
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (534 << 16) | 364
                    a3 = wmsg.THEME_COL_TERTIARY
                    addr @a4, str_fast
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Determinate Progress Bar synced with slider_pct
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 384
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_prog_lbl
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (356 << 16) | 402
                    movi @a3, (200 << 16) | 6
                    a4 = wmsg.WIDGET_PROGRESS
                    a5 := tmp
                    invoke win.win_draw_widget
                    pos := r0

                    // Overlay Scrollbar synced with slider_pct
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (626 << 16) | 274
                    movi @a3, (10 << 16) | 138
                    a4 = wmsg.WIDGET_SCROLLBAR
                    a5 := tmp
                    movi @t0, 0x12400
                    a5 |= t0
                    invoke win.win_draw_widget
                    pos := r0

                    // ---- Optional Live Floating Pop-Up Dropdown Menu Overlay ----
                    addr @t0, popup_open
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (27 << 16) | 170
                        movi @a3, (164 << 16) | 66
                        a4 = 6
                        a5 = wmsg.THEME_COL_BTN_BORDER
                        invoke win.win_draw_round_rect
                        pos := r0

                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (28 << 16) | 171
                        movi @a3, (162 << 16) | 64
                        a4 = 5
                        a5 = wmsg.THEME_COL_CARD_BG
                        invoke win.win_draw_round_rect
                        pos := r0

                        addr @t0, popup_idx
                        tmp = mem64[t0]
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        if tmp == 0 then
                            movi @a2, (29 << 16) | 175
                        elseif tmp == 1 then
                            movi @a2, (29 << 16) | 194
                        else
                            movi @a2, (29 << 16) | 213
                        end
                        movi @a3, (160 << 16) | 19
                        a4 = wmsg.THEME_COL_ACCENT
                        invoke win.win_draw_fill
                        pos := r0

                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (42 << 16) | 177
                        if tmp == 0 then
                            movi @a3, wmsg.DRAW_COL_RAW | 0xFFFFFF
                        else
                            a3 = wmsg.THEME_COL_LABEL
                        end
                        addr @a4, str_pop0
                        movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
                        invoke win.win_draw_text_styled
                        pos := r0

                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (42 << 16) | 196
                        if tmp == 1 then
                            movi @a3, wmsg.DRAW_COL_RAW | 0xFFFFFF
                        else
                            a3 = wmsg.THEME_COL_LABEL
                        end
                        addr @a4, str_pop1
                        movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
                        invoke win.win_draw_text_styled
                        pos := r0

                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        movi @a2, (42 << 16) | 215
                        if tmp == 2 then
                            movi @a3, wmsg.DRAW_COL_RAW | 0xFFFFFF
                        else
                            a3 = wmsg.THEME_COL_LABEL
                        end
                        addr @a4, str_pop2
                        movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
                        invoke win.win_draw_text_styled
                        pos := r0
                    end

                elseif tab == 1 then
                    // ==================== TAB 1: COMPLETE STATES MATRIX ====================
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (20 << 16) | 14
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_st_hdr
                    movi @a5, (13 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Box 1: Button States (Normal / Hover / Pressed / Inactive / Disabled)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (16 << 16) | 38
                    movi @a3, (636 << 16) | 132
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    // Column headers
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (118 << 16) | 48
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_st_norm
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (226 << 16) | 48
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_st_hov
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (330 << 16) | 48
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_st_prs
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (438 << 16) | 48
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_st_ina
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (544 << 16) | 48
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_st_dis
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Row 1: Primary Button across 5 states
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 72
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_st_pri
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (100 << 16) | 68
                    movi @a3, (92 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_PRIMARY_BTN
                    addr @a5, str_st_pri
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (206 << 16) | 68
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_HOVER << 8) | wmsg.WIDGET_PRIMARY_BTN
                    addr @a5, str_st_hov
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (312 << 16) | 68
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_PRESSED << 8) | wmsg.WIDGET_PRIMARY_BTN
                    addr @a5, str_st_prs
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (418 << 16) | 68
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_INACTIVE << 8) | wmsg.WIDGET_PRIMARY_BTN
                    addr @a5, str_st_ina
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (524 << 16) | 68
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_PRIMARY_BTN
                    addr @a5, str_st_dis
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Row 2: Standard Push Button across 5 states
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 104
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_st_push
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (100 << 16) | 100
                    movi @a3, (92 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_st_norm
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (206 << 16) | 100
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_HOVER << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_st_hov
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (312 << 16) | 100
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_PRESSED << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_st_prs
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (418 << 16) | 100
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_INACTIVE << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_st_ina
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (524 << 16) | 100
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_PUSH_BTN
                    addr @a5, str_st_dis
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Row 3: Toolbar Button across 5 states
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 136
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_st_tb
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (100 << 16) | 132
                    movi @a3, (92 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_TOOLBAR_BTN
                    addr @a5, str_st_norm
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (206 << 16) | 132
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_HOVER << 8) | wmsg.WIDGET_TOOLBAR_BTN
                    addr @a5, str_st_hov
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (312 << 16) | 132
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_PRESSED << 8) | wmsg.WIDGET_TOOLBAR_BTN
                    addr @a5, str_st_prs
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (418 << 16) | 132
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_INACTIVE << 8) | wmsg.WIDGET_TOOLBAR_BTN
                    addr @a5, str_st_ina
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (524 << 16) | 132
                    movi @a3, (92 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_TOOLBAR_BTN
                    addr @a5, str_st_dis
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Box 2: Selection, Menus & Inputs States (y=184..430)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (16 << 16) | 184
                    movi @a3, (636 << 16) | 246
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    // Checkboxes: Off / Checked / Mixed / Disabled
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 202
                    movi @a3, (14 << 16) | 14
                    movi @a4, (0 << 8) | wmsg.WIDGET_CHECKBOX
                    addr @a5, str_st_unchk
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (140 << 16) | 202
                    movi @a3, (14 << 16) | 14
                    movi @a4, (1 << 8) | wmsg.WIDGET_CHECKBOX
                    addr @a5, str_st_chk
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (270 << 16) | 202
                    movi @a3, (14 << 16) | 14
                    movi @a4, (2 << 8) | wmsg.WIDGET_CHECKBOX
                    addr @a5, str_st_mix
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (390 << 16) | 202
                    movi @a3, (14 << 16) | 14
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_CHECKBOX
                    addr @a5, str_st_dis
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Radios: Off / On / Disabled
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 234
                    movi @a3, (16 << 16) | 16
                    movi @a4, (0 << 8) | wmsg.WIDGET_RADIO
                    addr @a5, str_st_unchk
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (140 << 16) | 234
                    movi @a3, (16 << 16) | 16
                    movi @a4, (1 << 8) | wmsg.WIDGET_RADIO
                    addr @a5, str_st_chk
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (270 << 16) | 234
                    movi @a3, (16 << 16) | 16
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_RADIO
                    addr @a5, str_st_dis
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Pop-Up & Pull-Down States
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 270
                    movi @a3, (150 << 16) | 20
                    movi @a4, (0 << 8) | wmsg.WIDGET_POPUP_BTN
                    addr @a5, str_st_pop_a
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (190 << 16) | 270
                    movi @a3, (150 << 16) | 20
                    movi @a4, (wmsg.WIDGET_ST_INACTIVE << 8) | wmsg.WIDGET_POPUP_BTN
                    addr @a5, str_st_pop_i
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (352 << 16) | 270
                    movi @a3, (150 << 16) | 20
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_POPUP_BTN
                    addr @a5, str_st_pop_d
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (514 << 16) | 270
                    movi @a3, (124 << 16) | 20
                    movi @a4, (0 << 8) | wmsg.WIDGET_PULLDOWN_BTN
                    addr @a5, str_st_pd_a
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Text Field States: Normal / Focused / Disabled
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 310
                    movi @a3, (186 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_TEXT_FIELD
                    addr @a5, str_st_n_tf
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (232 << 16) | 310
                    movi @a3, (186 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_FOCUSED << 8) | wmsg.WIDGET_TEXT_FIELD
                    addr @a5, str_st_f_tf
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (436 << 16) | 310
                    movi @a3, (186 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_TEXT_FIELD
                    addr @a5, str_st_d_tf
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Stepper States + Search Field States
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 356
                    movi @a3, (15 << 16) | 22
                    a4 = wmsg.WIDGET_STEPPER
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (56 << 16) | 356
                    movi @a3, (15 << 16) | 22
                    a4 = wmsg.WIDGET_STEPPER
                    a5 = 1
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (84 << 16) | 356
                    movi @a3, (15 << 16) | 22
                    a4 = wmsg.WIDGET_STEPPER
                    a5 = 2
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (112 << 16) | 356
                    movi @a3, (15 << 16) | 22
                    a4 = wmsg.WIDGET_STEPPER
                    movi @a5, wmsg.WIDGET_ST_DISABLED
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (152 << 16) | 356
                    movi @a3, (180 << 16) | 22
                    movi @a4, (0 << 8) | wmsg.WIDGET_SEARCH
                    a5 = 0
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (352 << 16) | 356
                    movi @a3, (180 << 16) | 22
                    movi @a4, (wmsg.WIDGET_ST_FOCUSED << 8) | wmsg.WIDGET_SEARCH
                    addr @a5, str_srch_val
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (548 << 16) | 356
                    movi @a3, (90 << 16) | 20
                    movi @a4, (wmsg.WIDGET_ST_DISABLED << 8) | wmsg.WIDGET_PULLDOWN_BTN
                    addr @a5, str_st_pd_d
                    invoke win.win_draw_widget_labeled
                    pos := r0

                    // Progress bar spectrum (15%, 50%, 88%)
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 402
                    movi @a3, (180 << 16) | 6
                    a4 = wmsg.WIDGET_PROGRESS
                    a5 = 15
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (232 << 16) | 402
                    movi @a3, (180 << 16) | 6
                    a4 = wmsg.WIDGET_PROGRESS
                    a5 = 50
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (436 << 16) | 402
                    movi @a3, (180 << 16) | 6
                    a4 = wmsg.WIDGET_PROGRESS
                    a5 = 88
                    invoke win.win_draw_widget
                    pos := r0

                else
                    // ==================== TAB 2: CATALINA HIG TYPOGRAPHY & THEME RAMP ====================
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (16 << 16) | 12
                    movi @a3, (636 << 16) | 334
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 20
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_26
                    movi @a5, (26 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 56
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_22
                    movi @a5, (22 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 88
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_17
                    movi @a5, (17 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 114
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_15
                    movi @a5, (15 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 140
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_13b
                    movi @a5, (13 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 164
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_13
                    movi @a5, (13 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 188
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_12
                    movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 212
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_t_11
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 236
                    a3 = wmsg.THEME_COL_TERTIARY
                    addr @a4, str_t_10
                    movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 264
                    a3 = wmsg.THEME_COL_LABEL
                    addr @a4, str_t_serif
                    movi @a5, (14 << 8) | wmsg.FONT_FACE_SERIF
                    invoke win.win_draw_text_styled
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 296
                    a3 = wmsg.THEME_COL_ACCENT
                    addr @a4, str_t_mono
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_MONO
                    invoke win.win_draw_text_styled
                    pos := r0

                    // Bottom Strip: Semantic Theme Swatches + Canonical GVEC System Icons
                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (16 << 16) | 356
                    movi @a3, (636 << 16) | 74
                    a4 = wmsg.WIDGET_GROUP_BOX
                    a5 = 0
                    invoke win.win_draw_widget
                    pos := r0

                    addr @a0, msg_buf
                    a0 += wmsg.WinMsgHeader.SIZE
                    a1 := pos
                    movi @a2, (28 << 16) | 364
                    a3 = wmsg.THEME_COL_SECONDARY
                    addr @a4, str_t_cols
                    movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
                    invoke win.win_draw_text_styled
                    pos := r0

                    // 8 Semantic Swatch Chips (THEME_COL_WINDOW_BG..THEME_COL_TAB_ACTIVE)
                    tmp = 0
                    while tmp <u 8 do
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        t0 := tmp
                        t0 <<= 5
                        t0 += 28
                        t0 <<= 16
                        movi @t1, 386
                        t0 |= t1
                        a2 := t0
                        movi @a3, (24 << 16) | 24
                        a4 = 4
                        a5 := tmp
                        a5 += 1
                        invoke win.win_draw_round_rect
                        pos := r0
                        tmp += 1
                    end

                    // 8 Canonical GVEC System Icons (1..8)
                    tmp = 0
                    while tmp <u 8 do
                        addr @a0, msg_buf
                        a0 += wmsg.WinMsgHeader.SIZE
                        a1 := pos
                        t0 := tmp
                        t1 = 38
                        t0 *= t1
                        t0 += 326
                        t0 <<= 16
                        movi @t1, 382
                        t0 |= t1
                        a2 := t0
                        a3 = 30
                        a4 := tmp
                        a4 += 1
                        invoke win.win_draw_icon
                        pos := r0
                        tmp += 1
                    end
                end

                // ---- Shared Catalina Footer ----
                addr @a0, msg_buf
                a0 += wmsg.WinMsgHeader.SIZE
                a1 := pos
                movi @a2, (86 << 16) | 444
                a3 = wmsg.THEME_COL_TERTIARY
                addr @a4, str_footer
                movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
                invoke win.win_draw_text_styled
                pos := r0

                // Commit draw list atomically!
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

            // Initialize rich interactive default states
            addr @t0, cb0_val
            t1 = 1
            mem64[t0] = t1
            addr @t0, cb1_val
            mem64[t0] = t1
            addr @t0, cb2_val
            t1 = 2                          // Mixed '-' state visible by default!
            mem64[t0] = t1
            addr @t0, radio_idx
            t1 = 1                          // Medium selected
            mem64[t0] = t1
            addr @t0, disc_open
            t1 = 1
            mem64[t0] = t1
            addr @t0, slider_pct
            t1 = 64
            mem64[t0] = t1
            addr @t0, tick_pct
            t1 = 50
            mem64[t0] = t1

            // 1. Open spacious 668x468 Catalina UI Kit Gallery window (unified toolbar!)
            movi @a0, win.H_APP_WINDOW
            movi @a1, 668
            movi @a2, 468
            a3 = wmsg.WIN_F_CLOSABLE | wmsg.WIN_F_UNIFIED_TITLE
            addr @a4, str_title
            invoke win.win_open
            if r0 ~= err.OK then
                goto .exit
            end

            // 2. Render initial Showcase board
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
                            if a1 == 0 then
                                addr @t1, step_prs
                                a5 = 0
                                mem64[t1] = a5
                                goto .drain_ev
                            end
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

                                    // 1. Top Unified Toolbar Segmented Tabs (y in [-24..-1], x in [184..484])
                                    movi @t1, -24
                                    if a4 >=s t1 then
                                        movi @t1, -1
                                        if a4 <=s t1 then
                                            movi @t1, 184
                                            if a3 >=s t1 then
                                                movi @t1, 284
                                                if a3 <s t1 then
                                                    addr @t1, active_tab
                                                    a5 = 0
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 384
                                                if a3 <s t1 then
                                                    addr @t1, active_tab
                                                    a5 = 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 484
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

                                    // Only handle Showcase controls on Tab 0
                                    addr @t1, active_tab
                                    a5 = mem64[t1]
                                    if a5 ~= 0 then
                                        goto .drain_ev
                                    end

                                    // 2. Open Pop-Up Dropdown Overlay Clicks (y in [170..236], x in [28..190])
                                    addr @t1, popup_open
                                    a5 = mem64[t1]
                                    if a5 ~= 0 then
                                        a5 = 0
                                        mem64[t1] = a5
                                        movi @t1, 28
                                        if a3 >=s t1 then
                                            movi @t1, 190
                                            if a3 <=s t1 then
                                                movi @t1, 174
                                                if a4 >=s t1 then
                                                    movi @t1, 194
                                                    if a4 <s t1 then
                                                        addr @t1, popup_idx
                                                        a5 = 0
                                                        mem64[t1] = a5
                                                    else
                                                        movi @t1, 213
                                                        if a4 <s t1 then
                                                            addr @t1, popup_idx
                                                            a5 = 1
                                                            mem64[t1] = a5
                                                        else
                                                            movi @t1, 234
                                                            if a4 <=s t1 then
                                                                addr @t1, popup_idx
                                                                a5 = 2
                                                                mem64[t1] = a5
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                        invoke paint_scene
                                        goto .drain_ev
                                    end

                                    // 3. Appearance Toggle Button (x in [552..652], y in [14..38])
                                    movi @t1, 14
                                    if a4 >=s t1 then
                                        movi @t1, 38
                                        if a4 <=s t1 then
                                            movi @t1, 552
                                            if a3 >=s t1 then
                                                movi @t1, 652
                                                if a3 <=s t1 then
                                                    movi @a0, win.H_APP_WINDOW
                                                    a1 = wmsg.WIN_ACT_TOGGLE_THEME
                                                    invoke win.win_send_action
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 4. Q1 In-Window Segmented Control [Day | Auto | Night] (x in [28..312], y in [116..138])
                                    movi @t1, 116
                                    if a4 >=s t1 then
                                        movi @t1, 138
                                        if a4 <=s t1 then
                                            movi @t1, 28
                                            if a3 >=s t1 then
                                                movi @t1, 122
                                                if a3 <s t1 then
                                                    addr @t1, seg_choice
                                                    a5 = 0
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 217
                                                if a3 <s t1 then
                                                    addr @t1, seg_choice
                                                    a5 = 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 312
                                                if a3 <=s t1 then
                                                    addr @t1, seg_choice
                                                    a5 = 2
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 5. Q1 Pop-Up Button (x in [28..190], y in [148..170]) -> opens floating menu!
                                    movi @t1, 148
                                    if a4 >=s t1 then
                                        movi @t1, 170
                                        if a4 <=s t1 then
                                            movi @t1, 28
                                            if a3 >=s t1 then
                                                movi @t1, 190
                                                if a3 <=s t1 then
                                                    addr @t1, popup_open
                                                    a5 = 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 6. Q1 Disclosure Triangle (x in [26..180], y in [176..198])
                                    movi @t1, 176
                                    if a4 >=s t1 then
                                        movi @t1, 198
                                        if a4 <=s t1 then
                                            movi @t1, 26
                                            if a3 >=s t1 then
                                                movi @t1, 180
                                                if a3 <=s t1 then
                                                    addr @t1, disc_open
                                                    a5 = mem64[t1]
                                                    a5 ^= 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 7. Q2 Checkboxes (x in [356..620], y=84/106/128)
                                    movi @t1, 356
                                    if a3 >=s t1 then
                                        movi @t1, 620
                                        if a3 <=s t1 then
                                            movi @t1, 82
                                            if a4 >=s t1 then
                                                movi @t1, 102
                                                if a4 <s t1 then
                                                    addr @t1, cb0_val
                                                    a5 = mem64[t1]
                                                    a5 ^= 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 124
                                                if a4 <s t1 then
                                                    addr @t1, cb1_val
                                                    a5 = mem64[t1]
                                                    a5 ^= 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 146
                                                if a4 <s t1 then
                                                    addr @t1, cb2_val
                                                    a5 = mem64[t1]
                                                    a5 += 1
                                                    if a5 >=u 3 then
                                                        a5 = 0
                                                    end
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 8. Q2 Radio Buttons (y in [150..174])
                                    movi @t1, 150
                                    if a4 >=s t1 then
                                        movi @t1, 174
                                        if a4 <=s t1 then
                                            movi @t1, 354
                                            if a3 >=s t1 then
                                                movi @t1, 440
                                                if a3 <s t1 then
                                                    addr @t1, radio_idx
                                                    a5 = 0
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 540
                                                if a3 <s t1 then
                                                    addr @t1, radio_idx
                                                    a5 = 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                                movi @t1, 636
                                                if a3 <=s t1 then
                                                    addr @t1, radio_idx
                                                    a5 = 2
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 9. Q2 Live 8-Color Catalina Accent Swatches (x=366 + i*28, y=208 +/- 12)
                                    movi @t1, 196
                                    if a4 >=s t1 then
                                        movi @t1, 222
                                        if a4 <=s t1 then
                                            a5 = 0
                                            while a5 <u 8 do
                                                t0 := a5
                                                t1 = 28
                                                t0 *= t1
                                                t0 += 354
                                                if a3 >=s t0 then
                                                    t0 += 24
                                                    if a3 <=s t0 then
                                                        a1 := a5
                                                        a1 += wmsg.WIN_ACT_SET_ACCENT_0
                                                        movi @a0, win.H_APP_WINDOW
                                                        invoke win.win_send_action
                                                        goto .drain_ev
                                                    end
                                                end
                                                a5 += 1
                                            end
                                        end
                                    end

                                    // 10. Q3 Text Field vs Search Field Focus Toggle
                                    movi @t1, 28
                                    if a3 >=s t1 then
                                        movi @t1, 312
                                        if a3 <=s t1 then
                                            movi @t1, 276
                                            if a4 >=s t1 then
                                                movi @t1, 304
                                                if a4 <=s t1 then
                                                    addr @t1, focus_fld
                                                    a5 = 0
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                            movi @t1, 340
                                            if a4 >=s t1 then
                                                movi @t1, 366
                                                if a4 <=s t1 then
                                                    addr @t1, focus_fld
                                                    a5 = 1
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 11. Q4 Continuous Slider Scrub (x in [356..556], y in [286..312]) -> w=200 shift-only!
                                    movi @t1, 286
                                    if a4 >=s t1 then
                                        movi @t1, 312
                                        if a4 <=s t1 then
                                            movi @t1, 356
                                            if a3 >=s t1 then
                                                movi @t1, 556
                                                if a3 <=s t1 then
                                                    a5 := a3
                                                    movi @t1, 356
                                                    a5 -= t1
                                                    a5 += 1
                                                    a5 >>= 1
                                                    if a5 >u 100 then
                                                        a5 = 100
                                                    end
                                                    addr @t1, slider_pct
                                                    mem64[t1] = a5
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                            // Q4 Stepper (x in [572..592], top half +5%, bottom half -5%)
                                            movi @t1, 572
                                            if a3 >=s t1 then
                                                movi @t1, 592
                                                if a3 <=s t1 then
                                                    addr @t1, slider_pct
                                                    a5 = mem64[t1]
                                                    movi @t0, 298
                                                    if a4 <s t0 then
                                                        a5 += 5
                                                        if a5 >u 100 then
                                                            a5 = 100
                                                        end
                                                        mem64[t1] = a5
                                                        addr @t1, step_prs
                                                        a5 = 1
                                                        mem64[t1] = a5
                                                    else
                                                        if a5 >=u 5 then
                                                            a5 -= 5
                                                        else
                                                            a5 = 0
                                                        end
                                                        mem64[t1] = a5
                                                        addr @t1, step_prs
                                                        a5 = 2
                                                        mem64[t1] = a5
                                                    end
                                                    invoke paint_scene
                                                    goto .drain_ev
                                                end
                                            end
                                        end
                                    end

                                    // 12. Q4 Tick-Marked Pentagon Slider (x in [356..556], y in [334..364]) -> snap to 0/25/50/75/100!
                                    movi @t1, 334
                                    if a4 >=s t1 then
                                        movi @t1, 364
                                        if a4 <=s t1 then
                                            movi @t1, 356
                                            if a3 >=s t1 then
                                                movi @t1, 556
                                                if a3 <=s t1 then
                                                    a5 := a3
                                                    movi @t1, 356
                                                    a5 -= t1
                                                    if a5 <u 25 then
                                                        a5 = 0
                                                    elseif a5 <u 75 then
                                                        a5 = 25
                                                    elseif a5 <u 125 then
                                                        a5 = 50
                                                    elseif a5 <u 175 then
                                                        a5 = 75
                                                    else
                                                        a5 = 100
                                                    end
                                                    addr @t1, tick_pct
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
