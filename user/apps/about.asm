// user/apps/about.asm — Standalone Dual-Arch Graphical App ("About Groudon")
// Authentic macOS Catalina "About This Mac" utility window:
//   - Unified Catalina metallic toolbar (`WIN_F_UNIFIED_TITLE`) with neutral segmented tabs
//   - Live circular Catalina Island OS medallion (`DRAW_OP_OS_EMBLEM`, Day in Light / Night in Dark!)
//   - Two-weight 28pt MTSDF display hero: SemiBold "Groudon " + Regular "Catalina"
//   - Tight 11pt Catalina hardware specification table + raised push buttons + footer
//   - Zero display, input, console, or filesystem handles (ONLY Slot 3 H_APP_WINDOW!)
//   - Sleeps at 0% CPU on a single Port until `WIN_MSG_PLEASE_CLOSE`, then exits cleanly.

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
    str_title:  byte "About Groudon", 0
    str_tab0:   byte "Overview", 0
    str_tab1:   byte "Displays", 0
    str_tab2:   byte "Storage", 0
    str_h1a:    byte "Groudon ", 0
    str_h1b:    byte "Catalina", 0
    str_ver:    byte "Version 10.15.7 (Groudon SMP W^X)", 0
    str_model:  byte "Groudon Workstation (Dual-Arch x86_64 / arm64)", 0
    str_k1:     byte "Processor", 0
    str_v1:     byte "4-Core 64-bit SMP (x86_64 / arm64)", 0
    str_k2:     byte "Memory", 0
    str_v2:     byte "256 MB Physical RAM (Zero-Leak)", 0
    str_k3:     byte "Graphics", 0
    str_v3:     byte "VirtIO-GPU / GOP Catalina Glass", 0
    str_k4:     byte "Storage", 0
    str_v4:     byte "GFS v2 Copy-on-Write Volume", 0
    str_k5:     byte "Security", 0
    str_v5:     byte "W^X GEX1 + Capability Isolation", 0
    str_btn1:   byte "System Report...", 0
    str_btn2:   byte "Software Update...", 0
    str_footer: byte "TM and (C) 2026 Groudon OS Project. All Rights Reserved.", 0
end

region bss, write, nobits, align=16
    port_h:    reserve u64
    msg_buf:   reserve u8[2048]
    rx_buf:    reserve u8[128]
    ev_buf:    reserve u8[4 * ipc.PortEvent.SIZE]
end

region text, exec, align=16
    align 4
    _start:
        do
            let pos @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            // 1. Open authentic 520x268 Catalina utility window (non-resizable, unified toolbar!)
            movi @a0, win.H_APP_WINDOW
            movi @a1, 520
            movi @a2, 268
            a3 = wmsg.WIN_F_CLOSABLE | wmsg.WIN_F_UNIFIED_TITLE
            addr @a4, str_title
            invoke win.win_open
            if r0 ~= err.OK then
                goto .exit
            end

            // 2. Build retained theme-aware Catalina draw list at msg_buf + 16 (zero pixel VMO!)
            pos = 0

            // ---- Top Unified Toolbar Neutral Catalina Segmented Control (y = -22..0, centered in 520pt!) ----
            // Outer border pill (x=148, y=-22, w=224, h=18, r=4)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (148 << 16) | 0xFFEA
            movi @a3, (224 << 16) | 18
            a4 = 4
            a5 = wmsg.THEME_COL_BTN_BORDER
            invoke win.win_draw_round_rect
            pos := r0

            // Inner recessed track (x=149, y=-21, w=222, h=16, r=3)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (149 << 16) | 0xFFEB
            movi @a3, (222 << 16) | 16
            a4 = 3
            a5 = wmsg.THEME_COL_CONTROL_BG
            invoke win.win_draw_round_rect
            pos := r0

            // Vertical 1pt segment dividers at x=223 and x=297
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (223 << 16) | 0xFFEC
            movi @a3, (1 << 16) | 14
            a4 = wmsg.THEME_COL_BTN_BORDER
            invoke win.win_draw_fill
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (297 << 16) | 0xFFEC
            movi @a3, (1 << 16) | 14
            a4 = wmsg.THEME_COL_BTN_BORDER
            invoke win.win_draw_fill
            pos := r0

            // Active neutral Catalina pill for "Overview" (x=149, y=-21, w=74, h=16, r=3)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (149 << 16) | 0xFFEB
            movi @a3, (74 << 16) | 16
            a4 = 3
            a5 = wmsg.THEME_COL_TAB_ACTIVE
            invoke win.win_draw_round_rect
            pos := r0

            // Segmented tab labels (11pt crisp FontService, centered horizontally & vertically!)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (161 << 16) | 0xFFEC
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_tab0
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
            invoke win.win_draw_text_styled
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (238 << 16) | 0xFFEC
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_tab1
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (314 << 16) | 0xFFEC
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_tab2
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // ---- Left Column: Lush Circular Catalina Island OS Medallion (128pt diameter) ----
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (32 << 16) | 40
            a3 = 128
            a4 = 0
            invoke win.win_draw_os_emblem
            pos := r0

            // ---- Right Column: Authentic Catalina Two-Weight 28pt MTSDF Display Hero ----
            // "Groudon " (28pt SemiBold, width ~119pt) + "Catalina" (28pt Regular)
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

            // Version subtitle (11pt Regular)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (190 << 16) | 56
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_ver
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Hardware model line (11pt SemiBold)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (190 << 16) | 80
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_model
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS_BOLD
            invoke win.win_draw_text_styled
            pos := r0

            // ---- Tight Catalina 11pt Two-Column Hardware Specs (17pt row pitch) ----
            // Row 1: Processor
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
            movi @a2, (256 << 16) | 100
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_v1
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Row 2: Memory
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
            movi @a2, (256 << 16) | 117
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_v2
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Row 3: Graphics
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
            movi @a2, (256 << 16) | 134
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_v3
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Row 4: Storage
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
            movi @a2, (256 << 16) | 151
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_v4
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Row 5: Security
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
            movi @a2, (256 << 16) | 168
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_v5
            movi @a5, (11 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // ---- Raised Catalina Push Buttons: [ System Report... ]  [ Software Update... ] ----
            // Button 1 border + white/graphite fill (x=190, y=196, w=114, h=22)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (190 << 16) | 196
            movi @a3, (114 << 16) | 22
            a4 = 5
            a5 = wmsg.THEME_COL_BTN_BORDER
            invoke win.win_draw_round_rect
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (191 << 16) | 197
            movi @a3, (112 << 16) | 20
            a4 = 4
            a5 = wmsg.THEME_COL_CARD_BG
            invoke win.win_draw_round_rect
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (203 << 16) | 200
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_btn1
            movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Button 2 border + white/graphite fill (x=314, y=196, w=126, h=22)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (314 << 16) | 196
            movi @a3, (126 << 16) | 22
            a4 = 5
            a5 = wmsg.THEME_COL_BTN_BORDER
            invoke win.win_draw_round_rect
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (315 << 16) | 197
            movi @a3, (124 << 16) | 20
            a4 = 4
            a5 = wmsg.THEME_COL_CARD_BG
            invoke win.win_draw_round_rect
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (327 << 16) | 200
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_btn2
            movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // ---- Subtle Catalina Copyright Footer (10pt Regular, centered) ----
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (130 << 16) | 240
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_footer
            movi @a5, (10 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // 3. Commit retained draw list atomically!
            movi @a0, win.H_APP_WINDOW
            addr @a1, msg_buf
            a2 := pos
            a3 = 1
            invoke win.win_show_drawing

            // 4. Create Port & sleep at 0% CPU until WIN_MSG_PLEASE_CLOSE or peer close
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

            a0 = sc.SYS_PORT_BIND
            a1 := r0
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
                    a0 = mem16[t0 + wmsg.WinMsgHeader.kind]
                    if a0 == wmsg.WIN_MSG_PLEASE_CLOSE then
                        goto .exit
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
