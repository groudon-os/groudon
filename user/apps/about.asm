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
    str_h1:    byte "Groudon OS 0.1", 0
    str_sub:   byte "Bare-Metal Dual-Arch OS", 0
    str_l1:    byte "Engine : Kyogre + Hydro (W^X)", 0
    str_l2:    byte "Desktop: Catalina Compositor", 0
    str_l3:    byte "Mode   : Draw-List Client", 0
    str_l4:    byte "Isolation: Window Channel Only", 0
end

region bss, write, nobits, align=16
    port_h:    reserve u64
    msg_buf:   reserve u8[1024]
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

            // 1. Request a 356x210 Catalina window titled "About Groudon"
            movi @a0, win.H_APP_WINDOW
            movi @a1, 356
            movi @a2, 210
            a3 = wmsg.WIN_F_RESIZABLE | wmsg.WIN_F_CLOSABLE
            addr @a4, str_title
            invoke win.win_open
            if r0 ~= err.OK then
                goto .exit
            end

            // 2. Build retained theme-aware draw list at msg_buf + 16 (zero pixel VMO!)
            pos = 0

            // Header ruby gem emblem
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (42 << 16) | 40
            a3 = 20
            movi @a4, wmsg.DRAW_COL_RAW | 0xE11D48
            invoke win.win_draw_circle
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (42 << 16) | 40
            a3 = 9
            movi @a4, wmsg.DRAW_COL_RAW | 0xFFD1DC
            invoke win.win_draw_circle
            pos := r0

            // Title & subtitle (auto Light/Dark via THEME_COL_LABEL / THEME_COL_SECONDARY!)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (78 << 16) | 22
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_h1
            a5 = 1
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (78 << 16) | 42
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_sub
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            // Rounded Catalina info card (THEME_COL_CARD_BG)
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (16 << 16) | 74
            movi @a3, (324 << 16) | 106
            a4 = 8
            a5 = wmsg.THEME_COL_CARD_BG
            invoke win.win_draw_round_rect
            pos := r0

            // Four clean info lines inside the card
            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (28 << 16) | 84
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_l1
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (28 << 16) | 106
            a3 = wmsg.THEME_COL_ACCENT
            addr @a4, str_l2
            a5 = 1
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (28 << 16) | 128
            a3 = wmsg.THEME_COL_LABEL
            addr @a4, str_l3
            a5 = 0
            invoke win.win_draw_text
            pos := r0

            addr @a0, msg_buf
            a0 += wmsg.WinMsgHeader.SIZE
            a1 := pos
            movi @a2, (28 << 16) | 150
            a3 = wmsg.THEME_COL_SECONDARY
            addr @a4, str_l4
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
