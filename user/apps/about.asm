// user/apps/about.asm — Standalone Dual-Arch Graphical App ("About Groudon")
// Demonstrates Groudon's plain-English graphical client framework (`user/lib/window.asm`):
//   - Zero display, input, console, or filesystem handles (ONLY Slot 3 H_APP_WINDOW!)
//   - Uses semantic theme colors (`THEME_COL_*`) inside a tiny retained draw-list so toggling
//     Light/Dark Catalina appearance recolors the app automatically on the compositor!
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
    str_title: byte "About Groudon", 0
    str_tab0:  byte "Overview", 0
    str_tab1:  byte "Displays", 0
    str_tab2:  byte "Storage", 0
    str_h1:    byte "Groudon OS", 0
    str_ver:   byte "Catalina  -  Version 1.0 (SMP W^X)", 0
    str_k1:    byte "Processor", 0
    str_v1:    byte "4-Core Dual-Arch (x86_64 / arm64)", 0
    str_k2:    byte "Memory", 0
    str_v2:    byte "256 MB Physical RAM (Zero-Leak)", 0
    str_k3:    byte "Graphics", 0
    str_v3:    byte "VirtIO-GPU / GOP Catalina Glass", 0
    str_k4:    byte "Storage", 0
    str_v4:    byte "GFS v2 Copy-on-Write Volume", 0
    str_k5:    byte "Security", 0
    str_v5:    byte "W^X GEX1 + Capability Isolation", 0
    str_btn1:  byte "System Report...", 0
    str_btn2:  byte "Software Update...", 0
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

            // 1. Request an authentic 480x252 Catalina "About This Mac" window titled "About Groudon"
            movi @a0, win.H_APP_WINDOW
            movi @a1, 480
            movi @a2, 252
            a3 = wmsg.WIN_F_RESIZABLE | wmsg.WIN_F_CLOSABLE
            addr @a4, str_title
            invoke win.win_open
            if r0 ~= err.OK then
                goto .exit
            end

            // 2. Build retained theme-aware Catalina draw list at msg_buf + 16 (zero pixel VMO!)
            pos = 0

            // Top Catalina Segmented Tabs: [Overview] | Displays | Storage
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (118 << 16) | 12
            movi @a3, (244 << 16) | 24
            a4 = 5
            a5 = wmsg.THEME_COL_CONTROL_BG
            invoke win.win_draw_round_rect
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (119 << 16) | 13
            movi @a3, (80 << 16) | 22
            a4 = 4
            a5 = wmsg.THEME_COL_ACCENT
            invoke win.win_draw_round_rect
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (127 << 16) | 16
            movi @a3, 0xFFFFFFFF
            addr @a4, str_tab0
            a5 = 1
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (214 << 16) | 16
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_tab1
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (296 << 16) | 16
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_tab2
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            // Left Catalina System Emblem Badge + Canonical Vector Icon (auto WhiteSur/McMojave!)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (42 << 16) | 74
            movi @a3, (88 << 16) | 88
            a4 = 44
            a5 = wmsg.THEME_COL_CARD_BG
            invoke win.win_draw_round_rect
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (54 << 16) | 86
            a3 = 64
            a4 = wmsg.ICON_ID_INFO
            invoke win.win_draw_icon
            pos := r0

            // Right Header: 26pt SemiBold MTSDF Display Hero "Groudon OS" + 12pt Version caption
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 46
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_h1
            movi @a5, (26 << 8) | wmsg.FONT_FACE_SANS_BOLD
            invoke win.win_draw_text_styled
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 78
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_ver
            movi @a5, (12 << 8) | wmsg.FONT_FACE_SANS
            invoke win.win_draw_text_styled
            pos := r0

            // Two-column Catalina Hardware Specs
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 102
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_k1
            a5 = 1
            invoke win.win_draw_text
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (238 << 16) | 102
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_v1
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 122
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_k2
            a5 = 1
            invoke win.win_draw_text
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (238 << 16) | 122
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_v2
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 142
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_k3
            a5 = 1
            invoke win.win_draw_text
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (238 << 16) | 142
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_v3
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 162
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_k4
            a5 = 1
            invoke win.win_draw_text
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (238 << 16) | 162
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_v4
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 182
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_k5
            a5 = 1
            invoke win.win_draw_text
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (238 << 16) | 182
            a3 = wmsg.THEME_COL_ACCENT
            addr @a4, str_v5
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            // Bottom Catalina push buttons: [System Report...]  [Software Update...]
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (166 << 16) | 212
            movi @a3, (124 << 16) | 24
            a4 = 5
            a5 = wmsg.THEME_COL_CONTROL_BG
            invoke win.win_draw_round_rect
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (176 << 16) | 216
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_btn1
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (300 << 16) | 212
            movi @a3, (142 << 16) | 24
            a4 = 5
            a5 = wmsg.THEME_COL_CONTROL_BG
            invoke win.win_draw_round_rect
            pos := r0
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (312 << 16) | 216
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_btn2
            a5 = 0
            invoke win.win_draw_text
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
