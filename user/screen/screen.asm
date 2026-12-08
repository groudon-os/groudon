// user/screen/screen.asm — Groudon macOS Catalina-Inspired Graphical Desktop & Smart Compositor
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X `GEX_KIND_USER`
//
// Pre-wired handle slots (granted by PID 1 supervisor):
//   Slot 0 (H_SLOT_SELF_PROC)  : Self Process
//   Slot 1 (H_SLOT_SELF_SPACE) : Self VmSpace
//   Slot 2 (H_SLOT_SELF_JOB)   : Self Job
//   Slot 3 (H_FB_DISP)         : DEV_KIND_DISPLAY handle
//   Slot 4 (H_FB_SERIAL)       : Physical full-duplex serial ByteStream
//   Slot 5 (H_FB_SHELL_IO)     : Shell-side console ByteStream
//   Slot 6 (H_FB_INPUT)        : Optional canonical seat DEV_KIND_INPUT handle
//
// Architecture:
//   - Negotiates 1024x768 (fallback 800x600 -> 640x480) via MODESET_COMMIT, allocating ONE
//     shared scanout VMO (3.0 MiB @ 1024x768).
//   - Delegates all Catalina Light/Dark UI rendering, window management, damage coalescing,
//     pointer hit-testing, and ANSI terminal cells to `user/screen/desktop_core.hydro`.
//   - Uses instant port-readiness wake-ups (`SIG_READABLE` on `H_FB_INPUT`, `H_FB_SERIAL`,
//     `H_FB_SHELL_IO`) and damage-only `IO_OP_PRESENT` with 2-credit frame pacing.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/window_messages.asm" as wmsg
import "user/screen/font8x16.asm" as font
import "user/screen/screen_math.asm" as smath
import "user/screen/font_service.asm" as fsvc
import "user/screen/aqua_gfx.asm" as agfx
import "user/screen/gvec_lut.asm" as gv_lut
import "user/screen/gvec.asm" as gvec
import "user/screen/desk_types.asm" as dt
import "user/screen/desk_theme.asm" as dth
import "user/screen/desk_widgets.asm" as dw
import "user/screen/desk_assets.asm" as da
import "user/screen/desk_chrome.asm" as dc
import "user/screen/desk_apps.asm" as dap
import "user/screen/desk_prefs.asm" as dp
import "user/screen/desktop_core.asm" as desk

if_arch x86
    bits 64
end

export _start

// ---- Pre-Wired Handle Constants ----
H_SLOT_SELF_SPACE = (1 << 16) | 1
H_SLOT_SELF_JOB   = (1 << 16) | 2
H_FB_DISP         = (1 << 16) | 3
H_FB_SERIAL       = (1 << 16) | 4
H_FB_SHELL_IO     = (1 << 16) | 5
H_FB_INPUT        = (1 << 16) | 6
H_FB_SUP          = (1 << 16) | 7
H_FB_ASSETS       = (1 << 16) | 8
H_FB_FULL_ICONS   = (1 << 16) | 9

// ---- Port User Keys ----
KEY_SERIAL        = 1
KEY_SHELL_IO      = 2
KEY_PRESENT       = 3
KEY_RETRY_TIMER   = 4
KEY_INPUT         = 5
KEY_CLOCK_TIMER   = 6
KEY_SUP           = 7
KEY_CLIENT_BASE   = 10                      // 10..33 -> client slots 0..23

MAX_CLIENTS       = wmsg.WIN_MAX_CLIENTS

// ---- Constants ----
RETRY_DELAY_NS    = 8000000                 // 8 ms retry if present busy/ERR_AGAIN
CLOCK_TICK_NS     = 1000000000              // 1 s menu bar / Clock window tick
SH_TX_CAP         = 4096
SH_TX_MASK        = 4095
IN_READ_BATCH     = 16

region rodata, alloc, align=8
    str_splash_1:
        byte "Groudon Desktop Ready\n", 0
    str_splash_2:
        byte "Type 'help' for commands or 'power off' to shut down.\n\n", 0
    str_kbd_online:
        byte "[screen] keyboard ready\n", 0
    str_desk_pre:
        byte "[screen] desktop ready ", 0
    str_desk_scale:
        byte " scale=", 0
    str_desk_mb:
        byte " mb=", 0
    str_desk_dock:
        byte " dock=", 0
    str_cli_open:
        byte "[screen] opened app: ", 0
    str_cli_bye:
        byte "[screen] closed app\n", 0

    // Classic macOS 12x19 arrow cursor sprite (0=transparent, 1=white outline, 2=black fill)
    ptr_sprite_ro:
        byte 1,0,0,0,0,0,0,0,0,0,0,0
        byte 1,1,0,0,0,0,0,0,0,0,0,0
        byte 1,2,1,0,0,0,0,0,0,0,0,0
        byte 1,2,2,1,0,0,0,0,0,0,0,0
        byte 1,2,2,2,1,0,0,0,0,0,0,0
        byte 1,2,2,2,2,1,0,0,0,0,0,0
        byte 1,2,2,2,2,2,1,0,0,0,0,0
        byte 1,2,2,2,2,2,2,1,0,0,0,0
        byte 1,2,2,2,2,2,2,2,1,0,0,0
        byte 1,2,2,2,2,2,2,2,2,1,0,0
        byte 1,2,2,2,2,2,2,2,2,2,1,0
        byte 1,2,2,2,2,2,1,1,1,1,1,1
        byte 1,2,2,1,2,2,1,0,0,0,0,0
        byte 1,2,1,0,1,2,2,1,0,0,0,0
        byte 1,1,0,0,1,2,2,1,0,0,0,0
        byte 1,0,0,0,0,1,2,2,1,0,0,0
        byte 0,0,0,0,0,1,2,2,1,0,0,0
        byte 0,0,0,0,0,0,1,1,0,0,0,0
        byte 0,0,0,0,0,0,0,0,0,0,0,0

    // USB HID Keyboard Usage Page 0x07 (0x1E..0x38, 27 entries) -> unshifted / shifted ASCII
    hid_sym_lo:
        byte '1', '2', '3', '4', '5', '6', '7', '8', '9', '0'
        byte 0x0d, 0x1b, 0x7f, 0x09, ' '
        byte '-', '=', '[', ']', 0x5c, 0, ';', 0x27, 0x60, ',', '.', '/'
    hid_sym_hi:
        byte '!', '@', '#', '$', '%', '^', '&', '*', '(', ')'
        byte 0x0d, 0x1b, 0x7f, 0x09, ' '
        byte '_', '+', '{', '}', '|', 0, ':', '"', '~', '<', '>', '?'

    emit deflate.rodata
    emit png.rodata
    emit font.rodata
    emit gv_lut.rodata
    emit gvec.rodata
    emit dw.rodata
    emit da.rodata
    emit dc.rodata
    emit dap.rodata
    emit dp.rodata
    emit desk.rodata
end

region bss, write, nobits, align=16
    // Capability flags
    has_disp:     reserve u64
    has_serial:   reserve u64
    has_shell_io: reserve u64
    has_input:    reserve u64
    has_sup:      reserve u64
    disp_ready:   reserve u64
    in_ready:     reserve u64
    shell_eof:    reserve u64

    // Display & Port state
    port_h:       reserve u64
    fb_vmo_h:     reserve u64
    fb_va:        reserve u64
    backing_id:   reserve u64
    scr_w:        reserve u64
    scr_h:        reserve u64
    scr_stride:   reserve u64
    present_seq:  reserve u64
    in_flight:    reserve u64
    got_fb:       reserve u64
    got_rel:      reserve u64
    retry_armed:  reserve u64
    uptime_s:     reserve u64

    // Kernel ABI structs & I/O buffers
    dev_info:     reserve u8[devt.DevInfo.SIZE]
    preq:         reserve u8[devt.PresentReq.SIZE]
    io_sq:        reserve u8[ipc.IoSubmitEntry.SIZE]
    ev_buf:       reserve u8[8 * ipc.PortEvent.SIZE]
    rx_buf:       reserve u8[256]
    in_ev_buf:    reserve u8[IN_READ_BATCH * devt.InputEvent.SIZE]
    in_snap_buf:  reserve u8[devt.InputOverflowSnapshot.SIZE]
    sh_tx_head:   reserve u64
    sh_tx_tail:   reserve u64
    sh_tx_buf:    reserve u8[SH_TX_CAP]
    sh_tx_chunk:  reserve u8[64]
    num_buf:      reserve u8[32]

    // Desktop Compositor Context & Backing Arrays (wallpaper LUTs & cursor save-under dynamically allocated in gfx_cache_va!)
    desk_ctx:     reserve u8[dt.DeskCtx.SIZE]
    desk_wins:    reserve u8[dt.MAX_WINS * dt.DeskWin.SIZE]
    desk_draws:   reserve u8[dt.MAX_WINS * dt.DRAW_BUF_SIZE]
    term_cells:   reserve u8[dt.TERM_CELLS]
    term_attr:    reserve u8[dt.TERM_CELLS]
    dmg_rects:    reserve u32[16 * 4]
    desk_log_buf: reserve u8[128]
    ledger_buf:   reserve u8[4096]
    ledger_tx:    reserve u8[4096]
    assets_va:    reserve u64
    assets_len:   reserve u64
    full_gvp_va:  reserve u64
    full_gvp_len: reserve u64
    wall_va:        reserve u64
    gfx_cache_va:   reserve u64
    bar_cache_off:  reserve u64
    dock_cache_off: reserve u64
    sky_lut_off:    reserve u64
    isl_top_off:    reserve u64
    isl_bot_off:    reserve u64
    isl_ridge_off:  reserve u64
    ptr_save_off:   reserve u64
    bar_cache_h_v:  reserve u64
    dock_cache_h_v: reserve u64
    font_cache_va:  reserve u64
    png_tmp_va:     reserve u64
    png_tmp_cap:    reserve u64
    png_rgba_va:    reserve u64
    png_rgba_cap:   reserve u64

    // External Graphical Client Window Table (MAX_CLIENTS = wmsg.WIN_MAX_CLIENTS)
    last_kbd_mods:           reserve u64
    cli_in_use:              reserve u64[MAX_CLIENTS]
    cli_chan_h:              reserve u64[MAX_CLIENTS]
    cli_win_idx:             reserve u64[MAX_CLIENTS]
    cli_vmo_h:               reserve u64[MAX_CLIENTS]
    cli_vmo_va:              reserve u64[MAX_CLIENTS]
    cli_vmo_len:             reserve u64[MAX_CLIENTS]
    cli_bufs:                reserve u64[MAX_CLIENTS]
    // Staged pending pixel VMO pool (promoted atomically on WIN_MSG_SHOW_PIXELS)
    cli_pend_vmo_h:          reserve u64[MAX_CLIENTS]
    cli_pend_vmo_va:         reserve u64[MAX_CLIENTS]
    cli_pend_vmo_len:        reserve u64[MAX_CLIENTS]
    cli_pend_bufs:           reserve u64[MAX_CLIENTS]
    cli_pend_w:              reserve u64[MAX_CLIENTS]
    cli_pend_h:              reserve u64[MAX_CLIENTS]
    cli_pend_stride:         reserve u64[MAX_CLIENTS]
    cli_pend_slot_off:       reserve u64[MAX_CLIENTS]
    cli_pend_fmt:            reserve u64[MAX_CLIENTS]
    cli_pend_gen:            reserve u64[MAX_CLIENTS]
    // Post-compose FRAME_SHOWN & PIXELS_FREE lifetime tracking
    cli_shown_slot:          reserve u64[MAX_CLIENTS]
    cli_pending_free_slot:   reserve u64[MAX_CLIENTS]
    cli_pending_free_serial: reserve u64[MAX_CLIENTS]
    cli_pending_shown_serial: reserve u64[MAX_CLIENTS]
    cli_pending_shown_flag:  reserve u64[MAX_CLIENTS]
    cli_desc:                reserve u8[ipc.ChanMsgDesc.SIZE]
    cli_h_rx:                reserve u64[4]
    cli_rx_buf:              reserve u8[4096]
    cli_tx_buf:              reserve u8[64]
end

region text, exec, align=16

    // probe_handle(arg0=handle) -> ret0=1 if slot occupied (OK or ERR_ACCESS), else 0
    align 4
    probe_handle:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_INSPECT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 = 1
                else
                    movi @a0, err.ERR_ACCESS
                    if r1 == a0 then
                        r0 = 1
                    else
                        r0 = 0
                    end
                end
            end
            ret
        end

    // stream_write_all(arg0=stream_h, arg1=buf_ptr, arg2=len)
    align 4
    stream_write_all:
        do
            let h @ abi.s0, p @ abi.s1, rem @ abi.s2, tries @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                h = a0
                p = a1
                rem = a2
                tries = 0
                while rem ~= 0 do
                    a0 = sc.SYS_STREAM_WRITE
                    a1 := h
                    a2 := p
                    a3 := rem
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 == 0 then
                            break
                        end
                        p += r0
                        rem -= r0
                        tries = 0
                    else
                        movi @a0, err.ERR_AGAIN
                        if r1 == a0 then
                            tries += 1
                            if tries >=u 8 then
                                break
                            end
                            a0 = sc.SYS_THREAD_YIELD
                            a1 = 0
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        else
                            break
                        end
                    end
                end
            end
            ret
        end

    // serial_write_cstr(arg0=cstr_ptr)
    align 4
    serial_write_cstr:
        do
            let sptr @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                sptr = a0
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                n = 0
                while n <u 128 do
                    t0 = mem8[sptr + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                if n ~= 0 then
                    movi @a0, H_FB_SERIAL
                    a1 := sptr
                    a2 := n
                    invoke stream_write_all
                end
            .done:
            end
            ret
        end

    // serial_write_u32(arg0=val)
    align 4
    serial_write_u32:
        do
            let v @ abi.s0, cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                v = a0
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                cnt = 0
                if v == 0 then
                    addr @t0, num_buf
                    t1 = '0'
                    mem8[t0] = t1
                    cnt = 1
                else
                    while v ~= 0 do
                        a0 := v
                        a1 = 10
                        if_arch x86
                            mov rax, @a0
                            xor edx, edx
                            div @a1
                            mov @v, rax
                            mov @t1, rdx
                        elseif_arch aarch64
                            udiv @t0, @a0, @a1
                            msub @t1, @t0, @a1, @a0
                            mov @v, @t0
                        end
                        t1 += 48
                        addr @t0, num_buf
                        mem8[t0 + cnt] = t1
                        cnt += 1
                    end
                    // Reverse num_buf[0..cnt)
                    a0 = 0
                    a1 = cnt
                    a1 -= 1
                    addr @t0, num_buf
                    while a0 <u a1 do
                        t1 = mem8[t0 + a0]
                        a2 = mem8[t0 + a1]
                        mem8[t0 + a0] = a2
                        mem8[t0 + a1] = t1
                        a0 += 1
                        a1 -= 1
                    end
                end
                movi @a0, H_FB_SERIAL
                addr @a1, num_buf
                a2 := cnt
                invoke stream_write_all
            .done:
            end
            ret
        end

    // flush_desk_log() — writes any plain-English desktop event log line in desk_ctx.log_buf to serial
    align 4
    flush_desk_log:
        do
            let n @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, desk_ctx
                n:32 = mem32[t0 + dt.DeskCtx.log_len]
                if n == 0 then
                    goto .done
                end
                a0 = 0
                mem32[t0 + dt.DeskCtx.log_len] = a0:32
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                movi @a0, H_FB_SERIAL
                addr @a1, desk_log_buf
                a2 := n
                invoke stream_write_all
            .done:
            end
            ret
        end

    // arm_retry_timer() — arms 8 ms absolute-deadline retry timer if present busy / ERR_AGAIN
    align 4
    arm_retry_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, retry_armed
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                a2 := r0
                movi @t0, RETRY_DELAY_NS
                a2 += t0
                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a3 = KEY_RETRY_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, retry_armed
                    t1 = 1
                    mem64[t0] = t1
                end
            .done:
            end
            ret
        end

    // arm_clock_timer() — arms exact 1s absolute-deadline menu bar / Clock window tick timer
    align 4
    arm_clock_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                a2 := r0
                movi @t0, CLOCK_TICK_NS
                a2 += t0
                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a3 = KEY_CLOCK_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // try_present_now() — composes only dirty regions via desktop_core and submits damage-only IO_OP_PRESENT!
    align 4
    try_present_now:
        do
            let seq @ abi.s0, bid @ abi.s1, dcnt @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, disp_ready
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, in_flight
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end

                // 1. Run Hydro Catalina damage-only compositor!
                addr @a0, desk_ctx
                invoke desk.desk_compose
                dcnt := r0
                // Compositor has finished reading all client pixel VMOs -> flush post-compose FRAME_SHOWN & PIXELS_FREE!
                invoke flush_post_compose_clients
                movi @t0, 0xFFFF
                if dcnt == t0 then
                    goto .done
                end

                // 2. Advance monotonic present_id
                addr @t0, present_seq
                seq = mem64[t0]
                seq += 1
                mem64[t0] = seq

                addr @t0, backing_id
                bid = mem64[t0]

                // 3. Zero & fill 64B PresentReq with exact damage rect list!
                addr @t0, preq
                t1 = 0
                a0 = 0
                while a0 <u devt.PresentReq.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                mem64[t0 + devt.PresentReq.backing_id] = bid
                addr @a0, scr_w
                t1 = mem64[a0]
                mem32[t0 + devt.PresentReq.width] = t1:32
                addr @a0, scr_h
                t1 = mem64[a0]
                mem32[t0 + devt.PresentReq.height] = t1:32
                addr @a0, scr_stride
                t1 = mem64[a0]
                mem32[t0 + devt.PresentReq.stride_bytes] = t1:32
                t1 = devt.FMT_XRGB8888
                mem16[t0 + devt.PresentReq.format] = t1
                mem64[t0 + devt.PresentReq.present_id] = seq
                if dcnt ~= 0 then
                    addr @a1, dmg_rects
                    mem64[t0 + devt.PresentReq.damage_ptr] = a1
                    mem32[t0 + devt.PresentReq.damage_count] = dcnt:32
                end

                // 4. Fill 64B IoSubmitEntry for IO_OP_PRESENT
                addr @t0, io_sq
                t1 = KEY_PRESENT
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, H_FB_DISP
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_PRESENT
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                addr @t1, preq
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                t1 = devt.PresentReq.SIZE
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                mem64[t0 + ipc.IoSubmitEntry.req_id] = seq

                // 5. Submit IO_OP_PRESENT
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t0, port_h
                a1 = mem64[t0]
                addr @a2, io_sq
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 == 1 then
                        addr @t0, in_flight
                        t1 = 1
                        mem64[t0] = t1
                        addr @t0, got_fb
                        t1 = 0
                        mem64[t0] = t1
                        addr @t0, got_rel
                        mem64[t0] = t1
                        // Reset desk_ctx.dmg_cnt for next frame accumulation
                        addr @t0, desk_ctx
                        mem32[t0 + dt.DeskCtx.dmg_cnt] = t1:32
                        goto .done
                    end
                end

                // Retry shortly on ERR_AGAIN
                addr @t0, desk_ctx
                t1 = 1
                mem32[t0 + dt.DeskCtx.scene_dirty] = t1:32
                invoke arm_retry_timer
            .done:
            end
            ret
        end

    // ---- Unified Non-Blocking Shell TX Ring (Serial + Keyboard -> shell.gex) ----
    align 4
    enqueue_shell_byte:
        do
            let cbyte @ abi.arg0
            let h @ abi.t0, n @ abi.t1, t @ abi.arg1
            addr @t, has_shell_io
            t = mem64[t]
            if t == 0 then
                ret
            end
            addr @h, sh_tx_head
            h = mem64[h]
            n = h
            n += 1
            n &= SH_TX_MASK
            addr @t, sh_tx_tail
            t = mem64[t]
            if n == t then
                ret
            end
            addr @t, sh_tx_buf
            mem8[t + h] = cbyte
            addr @t, sh_tx_head
            mem64[t] = n
            ret
        end

    align 4
    enqueue_shell_bytes:
        do
            let p @ abi.s0, n @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                p = a0
                n = a1
                i = 0
                while i <u n do
                    a0 = mem8[p + i]
                    invoke enqueue_shell_byte
                    i += 1
                end
            end
            ret
        end

    align 4
    flush_shell_tx:
        do
            let cnt @ abi.s0, tail @ abi.s1, head @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, has_shell_io
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
            .more:
                addr @t0, sh_tx_tail
                tail = mem64[t0]
                addr @t0, sh_tx_head
                head = mem64[t0]
                if tail == head then
                    goto .done
                end
                cnt = 0
                a0 := tail
                while a0 ~= head do
                    if cnt >=u 64 then
                        break
                    end
                    addr @t0, sh_tx_buf
                    t1 = mem8[t0 + a0]
                    addr @t0, sh_tx_chunk
                    mem8[t0 + cnt] = t1
                    a0 += 1
                    a0 &= SH_TX_MASK
                    cnt += 1
                end
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_FB_SHELL_IO
                addr @a2, sh_tx_chunk
                a3 := cnt
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 >u 0 then
                        tail += r0
                        tail &= SH_TX_MASK
                        addr @t0, sh_tx_tail
                        mem64[t0] = tail
                        goto .more
                    end
                end
            .done:
            end
            ret
        end

    // ---- Physical Input Seat Setup & HID Key Translation ----
    align 4
    setup_input:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, in_ready
                t1 = 0
                mem64[t0] = t1
                addr @t0, has_input
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                movi @a1, H_FB_INPUT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, in_ready
                t1 = 1
                mem64[t0] = t1
                addr @a0, str_kbd_online
                invoke serial_write_cstr
            .done:
            end
            ret
        end

    // translate_hid_key(arg0=hid_usage, arg1=mods)
    align 4
    translate_hid_key:
        do
            let hid @ abi.s0, mods @ abi.s1, shift @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(seq: u8[8]), align 16
                hid = a0
                mods = a1
                shift = 0
                t0 = mods
                t0 &= devt.MOD_SHIFT
                if t0 ~= 0 then
                    shift = 1
                end

                // Letters A..Z (0x04..0x1D)
                if hid >=u 0x04 then
                    if hid <=u 0x1D then
                        t0 = mods
                        t0 &= devt.MOD_CTRL
                        if t0 ~= 0 then
                            a0 = hid
                            a0 -= 3
                            invoke enqueue_shell_byte
                            goto .done
                        end
                        t0 = mods
                        t0 &= devt.MOD_CAPS
                        if t0 ~= 0 then
                            shift ^= 1
                        end
                        a0 = hid
                        a0 -= 4
                        if shift ~= 0 then
                            a0 += 'A'
                        else
                            a0 += 'a'
                        end
                        invoke enqueue_shell_byte
                        goto .done
                    end
                end

                // Digits, punctuation, Enter/Esc/Backspace/Tab/Space (0x1E..0x38)
                if hid >=u 0x1E then
                    if hid <=u 0x38 then
                        t1 = hid
                        t1 -= 0x1E
                        if shift ~= 0 then
                            addr @t0, hid_sym_hi
                        else
                            addr @t0, hid_sym_lo
                        end
                        a0 = mem8[t0 + t1]
                        if a0 ~= 0 then
                            invoke enqueue_shell_byte
                        end
                        goto .done
                    end
                end

                // Arrow keys & Home/End/Delete -> VT100 escape sequences
                addr_stack @a0, frame.seq
                t0 = 0x1B
                mem8[a0 + 0] = t0
                t0 = '['
                mem8[a0 + 1] = t0
                if hid == 0x52 then
                    t0 = 'A'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke enqueue_shell_bytes
                elseif hid == 0x51 then
                    t0 = 'B'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke enqueue_shell_bytes
                elseif hid == 0x4F then
                    t0 = 'C'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke enqueue_shell_bytes
                elseif hid == 0x50 then
                    t0 = 'D'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke enqueue_shell_bytes
                elseif hid == 0x4A then
                    t0 = 'H'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke enqueue_shell_bytes
                elseif hid == 0x4D then
                    t0 = 'F'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke enqueue_shell_bytes
                elseif hid == 0x4C then
                    t0 = '3'
                    mem8[a0 + 2] = t0
                    t0 = '~'
                    mem8[a0 + 3] = t0
                    a1 = 4
                    invoke enqueue_shell_bytes
                end
            .done:
            end
            ret
        end

    // drain_input() — reads batched InputEvents (keyboard + tablet/mouse) and drives desktop_core!
    align 4
    drain_input:
        do
            let nread @ abi.s0, idx @ abi.s1, evp @ abi.s2, tries @ abi.s3, need_draw @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                need_draw = 0
                addr @t0, in_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                tries = 0
                while tries <u 8 do
                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, H_FB_INPUT
                    a2 = devt.DEV_OP_INPUT_READ
                    addr @a3, in_ev_buf
                    a4 = IN_READ_BATCH
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    if r0 == 0 then
                        break
                    end
                    nread = r0
                    idx = 0
                    while idx <u nread do
                        evp = idx
                        t0 = devt.InputEvent.SIZE
                        evp *= t0
                        addr @t0, in_ev_buf
                        evp += t0

                        t0 = mem16[evp + devt.InputEvent.kind]
                        if t0 == devt.IN_OVERFLOW_RESET then
                            a4:32 = mem32[evp + devt.InputEvent.b]
                            a4 <<= 32
                            t1:32 = mem32[evp + devt.InputEvent.a]
                            a4 |= t1
                            a0 = sc.SYS_DEV_CONTROL
                            movi @a1, H_FB_INPUT
                            a2 = devt.DEV_OP_INPUT_SNAPSHOT
                            addr @a3, in_snap_buf
                            a5 = 0
                            invoke usys.u_syscall5
                        elseif t0 == devt.IN_KEY then
                            // Track latest modifier mask for WinPointerEv.mods
                            t1:32 = mem32[evp + devt.InputEvent.mods]
                            addr @t0, last_kbd_mods
                            mem64[t0] = t1
                            // Route physical keyboard keys: Global Catalina Shortcuts / Spotlight / Menus first, then Editor, Terminal, or CSD client!
                            t1 = mem16[evp + devt.InputEvent.flags]
                            t0 = devt.KEY_DOWN | devt.KEY_REPEAT
                            t1 &= t0
                            if t1 ~= 0 then
                                addr @a0, desk_ctx
                                a1:32 = mem32[evp + devt.InputEvent.code]
                                a1 &= 0xffff
                                a2:32 = mem32[evp + devt.InputEvent.mods]
                                invoke desk.desk_on_global_key
                                if r0 ~= 0 then
                                    need_draw |= r0
                                    invoke flush_desk_log
                                    invoke flush_ledger_save
                                    addr @t0, desk_ctx
                                    a0:32 = mem32[t0 + dt.DeskCtx.last_ev_kind]
                                    if a0 == wmsg.WIN_MSG_PLEASE_CLOSE then
                                        a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                        invoke notify_client_close
                                    elseif a0 == wmsg.WIN_MSG_RESIZED then
                                        a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                        invoke notify_client_resized
                                    end
                                    goto .next_ev
                                end
                                addr @a0, desk_ctx
                                invoke desk.desk_editor_is_focused
                                if r0 ~= 0 then
                                    addr @a0, desk_ctx
                                    a1:32 = mem32[evp + devt.InputEvent.code]
                                    a1 &= 0xffff
                                    a2:32 = mem32[evp + devt.InputEvent.mods]
                                    invoke desk.desk_editor_key
                                    need_draw |= r0
                                    invoke flush_desk_log
                                    invoke flush_ledger_save
                                else
                                    addr @a0, desk_ctx
                                    invoke desk.desk_term_is_focused
                                    if r0 ~= 0 then
                                        a0:32 = mem32[evp + devt.InputEvent.code]
                                        a0 &= 0xffff
                                        a1:32 = mem32[evp + devt.InputEvent.mods]
                                        invoke translate_hid_key
                                    else
                                        a0 := evp
                                        invoke notify_focused_csd_input
                                    end
                                end
                            else
                                // Forward key-up to focused CSD window when no desktop modal/menu overlay is open
                                addr @t0, desk_ctx
                                t1:32 = mem32[t0 + dt.DeskCtx.alert_open]
                                a0:32 = mem32[t0 + dt.DeskCtx.spot_open]
                                t1 |= a0
                                a0:32 = mem32[t0 + dt.DeskCtx.ctx_open]
                                t1 |= a0
                                a0:32 = mem32[t0 + dt.DeskCtx.popup_open]
                                t1 |= a0
                                if t1 == 0 then
                                    a0:32 = mem32[t0 + dt.DeskCtx.open_menu]
                                    movi @t1, 0x80000000
                                    a0 &= t1
                                    if a0 ~= 0 then
                                        a0 := evp
                                        invoke notify_focused_csd_input
                                    end
                                end
                            end
                        elseif t0 == devt.IN_POINTER_MOVE then
                            t1 = mem16[evp + devt.InputEvent.flags]
                            t1 &= devt.PTR_F_ABS
                            if t1 ~= 0 then
                                a1:32 = mem32[evp + devt.InputEvent.c]
                                addr @t0, scr_w
                                t0 = mem64[t0]
                                a1 *= t0
                                a1 >>= 15
                                a2:32 = mem32[evp + devt.InputEvent.d]
                                addr @t0, scr_h
                                t0 = mem64[t0]
                                a2 *= t0
                                a2 >>= 15
                            else
                                // Signed i32 relative delta added to desk_ctx.ptr_x / ptr_y
                                a1:32 = mem32[evp + devt.InputEvent.a]
                                a0 := a1
                                movi @t0, 0x80000000
                                a0 &= t0
                                if a0 ~= 0 then
                                    movi @t0, 0xffffffff00000000
                                    a1 |= t0
                                end
                                addr @t0, desk_ctx
                                t1:32 = mem32[t0 + dt.DeskCtx.ptr_x]
                                a1 += t1
                                a2:32 = mem32[evp + devt.InputEvent.b]
                                a0 := a2
                                movi @t0, 0x80000000
                                a0 &= t0
                                if a0 ~= 0 then
                                    movi @t0, 0xffffffff00000000
                                    a2 |= t0
                                end
                                addr @t0, desk_ctx
                                t1:32 = mem32[t0 + dt.DeskCtx.ptr_y]
                                a2 += t1
                            end
                            addr @a0, desk_ctx
                            invoke desk.desk_on_pointer_move
                            need_draw |= r0
                            invoke flush_pointer_events
                            addr @t0, desk_ctx
                            a0:32 = mem32[t0 + dt.DeskCtx.last_ev_kind]
                            if a0 == wmsg.WIN_MSG_RESIZED then
                                a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                invoke notify_client_resized
                            end
                        elseif t0 == devt.IN_POINTER_BTN then
                            a1:32 = mem32[evp + devt.InputEvent.code]
                            a2 = mem16[evp + devt.InputEvent.flags]
                            a2 &= devt.KEY_DOWN
                            if a2 ~= 0 then
                                a2 = 1
                            else
                                a2 = 0
                            end
                            addr @a0, desk_ctx
                            invoke desk.desk_on_pointer_btn
                            need_draw |= r0
                            invoke flush_desk_log
                            invoke flush_ledger_save
                            invoke flush_pointer_events
                            // Forward red-button close, resize, or mouse click events to external IPC client if applicable!
                            addr @t0, desk_ctx
                            a0:32 = mem32[t0 + dt.DeskCtx.last_ev_kind]
                            if a0 == wmsg.WIN_MSG_PLEASE_CLOSE then
                                a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                invoke notify_client_close
                            elseif a0 == wmsg.WIN_MSG_RESIZED then
                                a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                invoke notify_client_resized
                            elseif a0 == wmsg.WIN_MSG_MOUSE then
                                a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                invoke notify_client_mouse
                            end
                        end
                    .next_ev:
                        idx += 1
                    end
                    tries += 1
                end
                invoke flush_shell_tx
                if need_draw ~= 0 then
                    invoke try_present_now
                end
            .done:
            end
            ret
        end

    // drain_serial() — forwards serial stdin directly to shell.gex regardless of GUI focus
    align 4
    drain_serial:
        do
            let nread @ abi.s0, has_sh @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, has_shell_io
                has_sh = mem64[t0]
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, H_FB_SERIAL
                addr @a2, rx_buf
                a3 = 256
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end
                nread = r0
                if has_sh ~= 0 then
                    addr @a0, rx_buf
                    a1 := nread
                    invoke enqueue_shell_bytes
                end
                goto .loop
            .done:
                invoke flush_shell_tx
            end
            ret
        end

    // drain_shell_io() — mirrors shell output to serial AND feeds Terminal window!
    align 4
    drain_shell_io:
        do
            let nread @ abi.s0, has_ser @ abi.s1, got_any @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, has_serial
                has_ser = mem64[t0]
                got_any = 0
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, H_FB_SHELL_IO
                addr @a2, rx_buf
                a3 = 256
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 == 0 then
                        goto .done
                    end
                    nread = r0
                    got_any = 1
                    if has_ser ~= 0 then
                        movi @a0, H_FB_SERIAL
                        addr @a1, rx_buf
                        a2 := nread
                        invoke stream_write_all
                    end
                    addr @t0, disp_ready
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        addr @a0, desk_ctx
                        addr @a1, rx_buf
                        a2 := nread
                        invoke desk.desk_term_feed
                    end
                    goto .loop
                else
                    movi @t0, err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        addr @t0, shell_eof
                        a0 = 1
                        mem64[t0] = a0
                    end
                    goto .done
                end
            .done:
                if got_any ~= 0 then
                    invoke try_present_now
                end
            end
            ret
        end

    // try_modeset(arg0=w, arg1=h) -> ret0=1 if MODESET_COMMIT succeeded, else 0
    align 4
    try_modeset:
        do
            let w @ abi.s0, h @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, align 16
                w = a0
                h = a1
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, H_FB_DISP
                a2 = devt.DEV_OP_MODESET_COMMIT
                a3 := w
                a3 <<= 32
                a3 |= h
                a4 = devt.FMT_XRGB8888
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 = 1
                else
                    r0 = 0
                end
            end
            ret
        end

    // setup_display() — negotiates native display mode (fallback 1024x768 -> 800x600 -> 640x480), maps VMOs, initializes Catalina desktop!
    align 4
    setup_display:
        do
            let fb_bytes @ abi.s0, w @ abi.s1, h @ abi.s2, cur @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, disp_ready
                t1 = 0
                mem64[t0] = t1

                addr @t0, has_disp
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

                // 1. Query Display device info
                a0 = sc.SYS_DEV_QUERY
                movi @a1, H_FB_DISP
                addr @a2, dev_info
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                // 2. Acquire exclusive display lease
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                movi @a1, H_FB_DISP
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                // 3. Adopt native display mode reported by DevInfo (any even WxH >= 640x480 accepted by display!)
                addr @t0, dev_info
                w:32 = mem32[t0 + devt.DevInfo.block_bytes]
                h:32 = mem32[t0 + devt.DevInfo.aux0]
                // Ensure even width and minimum 640x480 (no artificial upper resolution cap!)
                w &= (~1)
                if w <u 640 then
                    movi @w, 1024
                    movi @h, 768
                elseif h <u 480 then
                    movi @w, 1024
                    movi @h, 768
                end
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 == 0 then
                    movi @w, 1024
                    movi @h, 768
                    a0 := w
                    a1 := h
                    invoke try_modeset
                    if r0 == 0 then
                        movi @w, 800
                        movi @h, 600
                        a0 := w
                        a1 := h
                        invoke try_modeset
                        if r0 == 0 then
                            movi @w, 640
                            movi @h, 480
                            a0 := w
                            a1 := h
                            invoke try_modeset
                        end
                    end
                end

                addr @t0, scr_w
                mem64[t0] = w
                addr @t0, scr_h
                mem64[t0] = h
                t1 := w
                t1 <<= 2
                addr @t0, scr_stride
                mem64[t0] = t1

                // Page-aligned framebuffer byte size
                fb_bytes := t1
                fb_bytes *= h
                fb_bytes += 4095
                fb_bytes >>= 12
                fb_bytes <<= 12

                // 4. Create single scanout backing VmObj
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                a2 := fb_bytes
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, fb_vmo_h
                mem64[t0] = r0

                // 5. Map VmObj RW into self VmSpace via 6-arg u_sys_vm_map!
                movi @a0, H_SLOT_SELF_SPACE
                a1 = 0
                addr @t0, fb_vmo_h
                a2 = mem64[t0]
                a3 = 0
                a4 := fb_bytes
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, fb_va
                mem64[t0] = r0

                // 6. Import backing into Display endpoint
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, H_FB_DISP
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                addr @t0, fb_vmo_h
                a3 = mem64[t0]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, backing_id
                mem64[t0] = r0

                // 6b. Map optional Slot 8 (H_FB_ASSETS = desktop.grd) read-only & allocate graphics cache VMOs!
                movi @a0, H_FB_ASSETS
                invoke probe_handle
                if r0 ~= 0 then
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    movi @a2, H_FB_ASSETS
                    a3 = 0
                    movi @a4, typ.PAGE_SIZE
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        a3 := r0
                        t0 = mem64[a3 + 0]                  // exact byte_len of desktop.grd
                        addr @t1, assets_len
                        mem64[t1] = t0
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, H_SLOT_SELF_SPACE
                        a2 := a3
                        movi @a3, typ.PAGE_SIZE
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        addr @t0, assets_len
                        a4 = mem64[t0]
                        if a4 ~= 0 then
                            a4 += 8
                            a4 += 4095
                            a4 >>= 12
                            a4 <<= 12
                            movi @a0, H_SLOT_SELF_SPACE
                            a1 = 0
                            movi @a2, H_FB_ASSETS
                            a3 = 0
                            a5 = mm.VM_PROT_READ
                            invoke usys.u_sys_vm_map
                            if r1 == err.OK then
                                r0 += 8                     // skip u64 length prefix -> GRD1 header!
                                addr @t0, assets_va
                                mem64[t0] = r0
                            end
                        end
                    end
                end

                // Optional Slot 9 (H_FB_FULL_ICONS = full 6,758-ID WhiteSur+McMojave GVP1 pack assembled from GFS!)
                movi @a0, H_FB_FULL_ICONS
                invoke probe_handle
                if r0 ~= 0 then
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    movi @a2, H_FB_FULL_ICONS
                    a3 = 0
                    movi @a4, typ.PAGE_SIZE
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        a3 := r0
                        t0 = mem64[a3 + 0]
                        addr @t1, full_gvp_len
                        mem64[t1] = t0
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, H_SLOT_SELF_SPACE
                        a2 := a3
                        movi @a3, typ.PAGE_SIZE
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        addr @t0, full_gvp_len
                        a4 = mem64[t0]
                        if a4 ~= 0 then
                            a4 += 8
                            a4 += 4095
                            a4 >>= 12
                            a4 <<= 12
                            movi @a0, H_SLOT_SELF_SPACE
                            a1 = 0
                            movi @a2, H_FB_FULL_ICONS
                            a3 = 0
                            a5 = mm.VM_PROT_READ
                            invoke usys.u_sys_vm_map
                            if r1 == err.OK then
                                r0 += 8
                                addr @t0, full_gvp_va
                                mem64[t0] = r0
                            end
                        end
                    end
                end

                // Allocate wall_va (fb_bytes), gfx_cache_va (3.0 MiB), ttf_ws_va (TTF_WORKSPACE_SZ), png_tmp_va (4.5 MiB)
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                a2 := fb_bytes
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    a2 := r0
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    a3 = 0
                    a4 := fb_bytes
                    a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        addr @t0, wall_va
                        mem64[t0] = r0
                    end
                end

                // Dynamically size gfx_cache_va for negotiated (w, h):
                //   atlas (512K) + icon arena (4M) + bar (w*bar_cache_h*4) + dock (w*dock_cache_h*4)
                //   + sky_lut (h*4) + isl_top/bot/ridge (3*w*2) + ptr_save (96*152*4 = 58,368 B for up to 8x cursor!)
                a0 := h
                a1 = 6
                invoke smath.udiv32
                if r0 <u 64 then
                    r0 = 64
                end
                addr @t0, bar_cache_h_v
                mem64[t0] = r0

                a0 := h
                a1 = 3
                invoke smath.udiv32
                if r0 <u 160 then
                    r0 = 160
                end
                addr @t0, dock_cache_h_v
                mem64[t0] = r0

                movi @cur, 4718592                          // atlas 512K + icon arena 4M
                addr @t0, bar_cache_off
                mem64[t0] = cur
                addr @t0, bar_cache_h_v
                a2 = mem64[t0]
                a2 *= w
                a2 <<= 2
                a2 += 4095
                a2 >>= 12
                a2 <<= 12
                cur += a2

                addr @t0, dock_cache_off
                mem64[t0] = cur
                addr @t0, dock_cache_h_v
                a2 = mem64[t0]
                a2 *= w
                a2 <<= 2
                a2 += 4095
                a2 >>= 12
                a2 <<= 12
                cur += a2

                addr @t0, sky_lut_off
                mem64[t0] = cur
                a2 := h
                a2 <<= 2
                a2 += 15
                a2 >>= 4
                a2 <<= 4
                cur += a2

                addr @t0, isl_top_off
                mem64[t0] = cur
                a2 := w
                a2 <<= 1
                a2 += 15
                a2 >>= 4
                a2 <<= 4
                cur += a2

                addr @t0, isl_bot_off
                mem64[t0] = cur
                cur += a2

                addr @t0, isl_ridge_off
                mem64[t0] = cur
                cur += a2

                addr @t0, ptr_save_off
                mem64[t0] = cur
                movi @t1, 58368                             // 96 * 152 * 4 (up to 8x cursor save-under)
                cur += t1

                cur += 4095
                cur >>= 12
                cur <<= 12
                // Save total gfx_cache_bytes in scratch via png_tmp_cap temporarily
                addr @t0, png_tmp_cap
                mem64[t0] = cur

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                a2 := cur
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    a2 := r0
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    a3 = 0
                    addr @t0, png_tmp_cap
                    a4 = mem64[t0]
                    a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        addr @t0, gfx_cache_va
                        mem64[t0] = r0
                    end
                end

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                movi @a2, 2097152                           // 2.0 MiB unified FontService LRU coverage cache + MTSDF scratch
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    a2 := r0
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    a3 = 0
                    movi @a4, 2097152
                    a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        addr @t0, font_cache_va
                        mem64[t0] = r0
                    end
                end

                // Dynamically size PNG/blur scratch & RGBA decode buffers: max(8 MiB, fb_bytes) -> handles 1080p..5K!
                movi @a2, 8388608
                if fb_bytes >u a2 then
                    a2 := fb_bytes
                end
                addr @t0, png_tmp_cap
                mem64[t0] = a2
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    a2 := r0
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    a3 = 0
                    addr @t0, png_tmp_cap
                    a4 = mem64[t0]
                    a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        addr @t0, png_tmp_va
                        mem64[t0] = r0
                    end
                end

                movi @a2, 8388608
                if fb_bytes >u a2 then
                    a2 := fb_bytes
                end
                addr @t0, png_rgba_cap
                mem64[t0] = a2
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    a2 := r0
                    movi @a0, H_SLOT_SELF_SPACE
                    a1 = 0
                    a3 = 0
                    addr @t0, png_rgba_cap
                    a4 = mem64[t0]
                    a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        addr @t0, png_rgba_va
                        mem64[t0] = r0
                    end
                end

                // 7. Wire DeskCtx pointers & initialize macOS Catalina desktop!
                addr @t0, desk_ctx
                addr @t1, fb_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.fb_va] = t1
                addr @t1, font.font8x16_glyphs
                mem64[t0 + dt.DeskCtx.font_va] = t1
                addr @t1, desk_wins
                mem64[t0 + dt.DeskCtx.wins] = t1
                addr @t1, desk_draws
                mem64[t0 + dt.DeskCtx.draw_bufs] = t1
                addr @t1, term_cells
                mem64[t0 + dt.DeskCtx.term_cells] = t1
                addr @t1, term_attr
                mem64[t0 + dt.DeskCtx.term_attr] = t1
                addr @t1, dmg_rects
                mem64[t0 + dt.DeskCtx.dmg_rects] = t1
                addr @t1, ptr_sprite_ro
                mem64[t0 + dt.DeskCtx.cursor_sprite] = t1
                addr @t1, desk_log_buf
                mem64[t0 + dt.DeskCtx.log_buf] = t1
                addr @t1, ledger_buf
                mem64[t0 + dt.DeskCtx.ledger_buf] = t1
                addr @t1, assets_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.assets_va] = t1
                addr @t1, assets_len
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.assets_len] = t1
                addr @t1, full_gvp_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.full_gvp_va] = t1
                addr @t1, full_gvp_len
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.full_gvp_len] = t1
                addr @t1, wall_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.wall_va] = t1
                addr @t1, gfx_cache_va
                a0 = mem64[t1]
                if a0 ~= 0 then
                    mem64[t0 + dt.DeskCtx.atlas_va] = a0
                    movi @t1, 524288
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.icon_cache_va] = t1
                    movi @t1, 4194304
                    mem32[t0 + dt.DeskCtx.icon_arena_cap] = t1:32
                    addr @t1, bar_cache_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.bar_va] = t1
                    addr @t1, dock_cache_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.dock_va] = t1
                    addr @t1, sky_lut_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.sky_lut] = t1
                    addr @t1, isl_top_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.isl_top] = t1
                    addr @t1, isl_bot_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.isl_bot] = t1
                    addr @t1, isl_ridge_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.isl_ridge] = t1
                    addr @t1, ptr_save_off
                    t1 = mem64[t1]
                    t1 += a0
                    mem64[t0 + dt.DeskCtx.ptr_save] = t1
                    movi @t1, 14592
                    mem32[t0 + dt.DeskCtx.ptr_save_cap_px] = t1:32
                    addr @t1, bar_cache_h_v
                    t1 = mem64[t1]
                    mem32[t0 + dt.DeskCtx.bar_cache_h] = t1:32
                    addr @t1, dock_cache_h_v
                    t1 = mem64[t1]
                    mem32[t0 + dt.DeskCtx.dock_cache_h] = t1:32
                end
                addr @t1, font_cache_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.font_cache_va] = t1
                movi @t1, 2097152
                mem64[t0 + dt.DeskCtx.font_cache_cap] = t1
                addr @t1, png_tmp_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.png_tmp_va] = t1
                addr @t1, png_tmp_cap
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.png_tmp_cap] = t1
                addr @t1, png_rgba_va
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.png_rgba_va] = t1
                addr @t1, png_rgba_cap
                t1 = mem64[t1]
                mem64[t0 + dt.DeskCtx.png_rgba_cap] = t1

                addr @a0, desk_ctx
                a1 := w
                a2 := h
                invoke desk.desk_init

                // Seed Terminal splash banner
                addr @a0, desk_ctx
                addr @a1, str_splash_1
                a2 = 22
                invoke desk.desk_term_feed
                addr @a0, desk_ctx
                addr @a1, str_splash_2
                a2 = 55
                invoke desk.desk_term_feed

                addr @t0, disp_ready
                t1 = 1
                mem64[t0] = t1

                // Log plain-English desktop readiness banner + scaled layout beacon for CI & user telemetry!
                addr @a0, str_desk_pre
                invoke serial_write_cstr
                a0 := w
                invoke serial_write_u32
                addr @t0, num_buf
                t1 = 'x'
                mem8[t0] = t1
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, num_buf
                    a2 = 1
                    invoke stream_write_all
                end
                a0 := h
                invoke serial_write_u32
                addr @a0, str_desk_scale
                invoke serial_write_cstr
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.ui_scale]
                invoke serial_write_u32
                addr @a0, str_desk_mb
                invoke serial_write_cstr
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.menubar_h]
                invoke serial_write_u32
                addr @a0, str_desk_dock
                invoke serial_write_cstr
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.dock_x]
                invoke serial_write_u32
                addr @t0, num_buf
                t1 = ','
                mem8[t0] = t1
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, num_buf
                    a2 = 1
                    invoke stream_write_all
                end
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.dock_h]
                t1 := h
                t1 -= a0
                a0 := t1
                invoke serial_write_u32
                addr @t0, num_buf
                t1 = ','
                mem8[t0] = t1
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, num_buf
                    a2 = 1
                    invoke stream_write_all
                end
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.dock_w]
                invoke serial_write_u32
                addr @t0, num_buf
                t1 = ','
                mem8[t0] = t1
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, num_buf
                    a2 = 1
                    invoke stream_write_all
                end
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.dock_h]
                invoke serial_write_u32
                addr @t0, num_buf
                t1 = 10
                mem8[t0] = t1
                addr @t0, has_serial
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, num_buf
                    a2 = 1
                    invoke stream_write_all
                end
            .done:
            end
            ret
        end

    // ---- External Graphical Client IPC Server (MAX_CLIENTS = wmsg.WIN_MAX_CLIENTS, Wayland+X11 hybrid!) ----
    // client_send_simple(arg0=chan_h, arg1=kind, arg2=serial, arg3=aux)
    align 4
    client_send_simple:
        do
            let h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                h = a0
                addr @t0, cli_tx_buf
                mem16[t0 + wmsg.WinMsgHeader.kind] = a1
                t1 = 0
                mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                t1 = wmsg.WinMsgHeader.SIZE
                mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                mem32[t0 + wmsg.WinMsgHeader.serial] = a2:32
                mem32[t0 + wmsg.WinMsgHeader.aux] = a3:32

                addr @t1, cli_desc
                mem64[t1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                a0 = wmsg.WinMsgHeader.SIZE
                mem32[t1 + ipc.ChanMsgDesc.bytes_len] = a0:32
                a0 = 0
                mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = a0
                mem32[t1 + ipc.ChanMsgDesc.handles_len] = a0:32
                mem32[t1 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t1 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := h
                a2 := t1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // client_send_config(arg0=client_idx, arg1=msg_kind) — sends 48B WinConfigEv to active client!
    align 4
    client_send_config:
        do
            let c @ abi.s0, kind @ abi.s1, wp @ abi.s2, wi @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                c = a0
                kind = a1
                if c >=u MAX_CLIENTS then
                    goto .done
                end
                addr @t0, cli_in_use
                t1 = mem64[t0 + c * 8]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, cli_win_idx
                wi = mem64[t0 + c * 8]
                if wi >=u dt.MAX_WINS then
                    goto .done
                end
                wp := wi
                movi @t0, dt.DeskWin.SIZE
                wp *= t0
                addr @t0, desk_wins
                wp += t0
                t1:32 = mem32[wp + dt.DeskWin.in_use]
                if t1:32 == 0 then
                    goto .done
                end

                addr @t0, cli_tx_buf
                mem16[t0 + wmsg.WinMsgHeader.kind] = kind
                t1 = 0
                mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                t1 = wmsg.WinConfigEv.SIZE
                mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                t1:32 = mem32[wp + dt.DeskWin.config_serial]
                mem32[t0 + wmsg.WinMsgHeader.serial] = t1:32
                // Preserve hdr.aux = (scr_w << 16) | scr_h on WIN_MSG_READY for v1 about.asm compatibility!
                if kind == wmsg.WIN_MSG_READY then
                    addr @a2, desk_ctx
                    t1:32 = mem32[a2 + dt.DeskCtx.scr_w]
                    t1 <<= 16
                    a3:32 = mem32[a2 + dt.DeskCtx.scr_h]
                    movi @a4, 0xffff
                    a3 &= a4
                    t1 |= a3
                else
                    t1 = 0
                end
                mem32[t0 + wmsg.WinMsgHeader.aux] = t1:32

                // Logical window geometry (width = log_w, height = log_h)
                t1:32 = mem32[wp + dt.DeskWin.log_w]
                mem32[t0 + wmsg.WinConfigEv.width] = t1:32
                t1:32 = mem32[wp + dt.DeskWin.log_h]
                mem32[t0 + wmsg.WinConfigEv.height] = t1:32

                addr @a2, desk_ctx
                t1:32 = mem32[a2 + dt.DeskCtx.theme]
                mem32[t0 + wmsg.WinConfigEv.theme] = t1:32
                t1:32 = mem32[a2 + dt.DeskCtx.focused_win]
                if t1 == wi then
                    t1 = 1
                else
                    t1 = 0
                end
                mem32[t0 + wmsg.WinConfigEv.focused] = t1:32
                t1:32 = mem32[a2 + dt.DeskCtx.scale_q16]
                mem32[t0 + wmsg.WinConfigEv.scale_q16] = t1:32

                // Authoritative win_flags & exact physical content backing (native_w, native_h)
                a3:32 = mem32[wp + dt.DeskWin.flags]
                mem32[t0 + wmsg.WinConfigEv.win_flags] = a3:32
                a4:32 = mem32[wp + dt.DeskWin.w]
                a5:32 = mem32[wp + dt.DeskWin.h]
                t1 := a3
                t1 &= wmsg.WIN_F_CLIENT_DECORATED
                if t1 == 0 then
                    if a4 >u 2 then
                        a4 -= 2
                    else
                        a4 = 1
                    end
                    t1 := a3
                    t1 &= wmsg.WIN_F_UNIFIED_TITLE
                    if t1 ~= 0 then
                        if a5 >u 2 then
                            a5 -= 2
                        else
                            a5 = 1
                        end
                    else
                        t1:32 = mem32[a2 + dt.DeskCtx.title_h]
                        t1 += 1
                        if a5 >u t1 then
                            a5 -= t1
                        else
                            a5 = 1
                        end
                    end
                end
                mem32[t0 + wmsg.WinConfigEv.native_w] = a4:32
                mem32[t0 + wmsg.WinConfigEv.native_h] = a5:32

                addr @t1, cli_desc
                mem64[t1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                a0 = wmsg.WinConfigEv.SIZE
                mem32[t1 + ipc.ChanMsgDesc.bytes_len] = a0:32
                a0 = 0
                mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = a0
                mem32[t1 + ipc.ChanMsgDesc.handles_len] = a0:32
                mem32[t1 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t1 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_SEND
                addr @t0, cli_chan_h
                a1 = mem64[t0 + c * 8]
                a2 := t1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    // flush_scale_broadcast() — if desk_ctx.scale_broadcast_req != 0, broadcasts WIN_MSG_SCALE to every active client!
    align 4
    flush_scale_broadcast:
        do
            let c @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, desk_ctx
                t1:32 = mem32[t0 + dt.DeskCtx.scale_broadcast_req]
                if t1:32 == 0 then
                    goto .done
                end
                t1 = 0
                mem32[t0 + dt.DeskCtx.scale_broadcast_req] = t1:32
                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 ~= 0 then
                        a0 := c
                        a1 = wmsg.WIN_MSG_SCALE
                        invoke client_send_config
                    end
                    c += 1
                end
            .done:
            end
            ret
        end

    // notify_client_resized(arg0=win_idx) — sends 48B WIN_MSG_RESIZED to client owning win_idx
    align 4
    notify_client_resized:
        do
            let wi @ abi.s0, c @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                wi = a0
                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 ~= 0 then
                        addr @t0, cli_win_idx
                        t1 = mem64[t0 + c * 8]
                        if t1 == wi then
                            a0 := c
                            a1 = wmsg.WIN_MSG_RESIZED
                            invoke client_send_config
                            break
                        end
                    end
                    c += 1
                end
            end
            ret
        end

    // client_release_pending_pool(arg0=cslot) — unmaps & closes any staged unpromoted pending VMO pool!
    align 4
    client_release_pending_pool:
        do
            let c @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                c = a0
                if c >=u MAX_CLIENTS then
                    goto .done
                end
                addr @t0, cli_pend_vmo_va
                a2 = mem64[t0 + c * 8]
                t1 = 0
                mem64[t0 + c * 8] = t1
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SLOT_SELF_SPACE
                    addr @t0, cli_pend_vmo_len
                    a3 = mem64[t0 + c * 8]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                addr @t0, cli_pend_vmo_h
                a1 = mem64[t0 + c * 8]
                t1 = 0
                mem64[t0 + c * 8] = t1
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                t1 = 0
                addr @t0, cli_pend_vmo_len
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_bufs
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_w
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_stride
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_slot_off
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_fmt
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_gen
                mem64[t0 + c * 8] = t1
            .done:
            end
            ret
        end

    // client_promote_pending_pool(arg0=cslot) — atomically promotes cli_pend_* -> cli_vmo_*, updates DeskWin, retires old pool!
    align 4
    client_promote_pending_pool:
        do
            let c @ abi.s0, old_va @ abi.s1, old_len @ abi.s2, old_h @ abi.s3, wi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                c = a0
                if c >=u MAX_CLIENTS then
                    goto .done
                end
                addr @t0, cli_pend_vmo_va
                t1 = mem64[t0 + c * 8]
                if t1 == 0 then
                    goto .done
                end

                // Save old active pool before swapping
                addr @t0, cli_vmo_va
                old_va = mem64[t0 + c * 8]
                addr @t0, cli_vmo_len
                old_len = mem64[t0 + c * 8]
                addr @t0, cli_vmo_h
                old_h = mem64[t0 + c * 8]

                // Promote cli_pend_* -> cli_vmo_*
                addr @t0, cli_pend_vmo_h
                t1 = mem64[t0 + c * 8]
                addr @t0, cli_vmo_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_va
                t1 = mem64[t0 + c * 8]
                addr @t0, cli_vmo_va
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_len
                t1 = mem64[t0 + c * 8]
                addr @t0, cli_vmo_len
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_bufs
                t1 = mem64[t0 + c * 8]
                addr @t0, cli_bufs
                mem64[t0 + c * 8] = t1

                // Attach newly active pool to DeskWin BEFORE unmapping old pool!
                addr @t0, cli_win_idx
                wi = mem64[t0 + c * 8]
                if wi <u dt.MAX_WINS then
                    addr @t0, cli_pend_w
                    a3 = mem64[t0 + c * 8]
                    a3 <<= 32
                    addr @t0, cli_pend_h
                    t1 = mem64[t0 + c * 8]
                    movi @t0, 0xffffffff
                    t1 &= t0
                    a3 |= t1
                    addr @t0, cli_vmo_va
                    a2 = mem64[t0 + c * 8]
                    addr @t0, cli_pend_stride
                    a4 = mem64[t0 + c * 8]
                    addr @t0, cli_pend_slot_off
                    a5 = mem64[t0 + c * 8]
                    addr @a0, desk_ctx
                    a1 := wi
                    invoke desk.desk_set_pixels

                    addr @t0, cli_pend_fmt
                    a2 = mem64[t0 + c * 8]
                    addr @t0, cli_pend_gen
                    a3 = mem64[t0 + c * 8]
                    addr @a0, desk_ctx
                    a1 := wi
                    invoke desk.desk_set_pixel_meta
                end

                // Clear pending pool metadata (ownership moved to active pool!) & reset slot tracking for new pool
                t1 = 0
                addr @t0, cli_pend_vmo_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_va
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_len
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_bufs
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_w
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_stride
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_slot_off
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_fmt
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_gen
                mem64[t0 + c * 8] = t1
                movi @t1, 0xffffffff
                addr @t0, cli_shown_slot
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_free_slot
                mem64[t0 + c * 8] = t1

                // Unmap & close retired old pool
                if old_va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SLOT_SELF_SPACE
                    a2 := old_va
                    a3 := old_len
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if old_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := old_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .done:
            end
            ret
        end

    // flush_post_compose_clients() — sends queued WIN_MSG_FRAME_SHOWN & WIN_MSG_PIXELS_FREE AFTER desk_compose!
    align 4
    flush_post_compose_clients:
        do
            let c @ abi.s0, chan_h @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 ~= 0 then
                        addr @t0, cli_chan_h
                        chan_h = mem64[t0 + c * 8]
                        addr @t0, cli_pending_shown_flag
                        t1 = mem64[t0 + c * 8]
                        if t1 ~= 0 then
                            t1 = 0
                            mem64[t0 + c * 8] = t1
                            a0 := chan_h
                            a1 = wmsg.WIN_MSG_FRAME_SHOWN
                            addr @t0, cli_pending_shown_serial
                            a2 = mem64[t0 + c * 8]
                            a3 = 0
                            invoke client_send_simple
                        end
                        addr @t0, cli_pending_free_slot
                        a3 = mem64[t0 + c * 8]
                        movi @t1, 0xffffffff
                        if a3 ~= t1 then
                            mem64[t0 + c * 8] = t1
                            a0 := chan_h
                            a1 = wmsg.WIN_MSG_PIXELS_FREE
                            addr @t0, cli_pending_free_serial
                            a2 = mem64[t0 + c * 8]
                            invoke client_send_simple
                        end
                    end
                    c += 1
                end
            end
            ret
        end

    // send_client_pointer_ev(arg0=win_idx, arg1=kind, arg2=x_q8, arg3=y_q8, arg4=btn, arg5=serial)
    align 4
    send_client_pointer_ev:
        do
            let wi @ abi.s0, kind @ abi.s1, xq @ abi.s2, yq @ abi.s3, btn @ abi.s4, ser @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                wi = a0
                kind = a1
                xq = a2
                yq = a3
                btn = a4
                ser = a5
                a4 = 0
                while a4 <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + a4 * 8]
                    if t1 ~= 0 then
                        addr @t0, cli_win_idx
                        t1 = mem64[t0 + a4 * 8]
                        if t1 == wi then
                            addr @t0, cli_tx_buf
                            t1 = wmsg.WIN_MSG_POINTER
                            mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                            t1 = 0
                            mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                            t1 = wmsg.WinPointerEv.SIZE
                            mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                            mem32[t0 + wmsg.WinMsgHeader.serial] = ser:32
                            t1 = 0
                            mem32[t0 + wmsg.WinMsgHeader.aux] = t1:32
                            mem32[t0 + wmsg.WinPointerEv.kind] = kind:32
                            mem32[t0 + wmsg.WinPointerEv.x_q8] = xq:32
                            mem32[t0 + wmsg.WinPointerEv.y_q8] = yq:32
                            mem32[t0 + wmsg.WinPointerEv.btn] = btn:32
                            addr @t1, last_kbd_mods
                            t1 = mem64[t1]
                            mem32[t0 + wmsg.WinPointerEv.mods] = t1:32
                            mem32[t0 + wmsg.WinPointerEv.press_serial] = ser:32

                            addr @t1, cli_desc
                            mem64[t1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                            a0 = wmsg.WinPointerEv.SIZE
                            mem32[t1 + ipc.ChanMsgDesc.bytes_len] = a0:32
                            a0 = 0
                            mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = a0
                            mem32[t1 + ipc.ChanMsgDesc.handles_len] = a0:32
                            mem32[t1 + ipc.ChanMsgDesc.flags] = a0:32
                            mem32[t1 + ipc.ChanMsgDesc.pad] = a0:32

                            a0 = sc.SYS_CHAN_SEND
                            addr @t0, cli_chan_h
                            a1 = mem64[t0 + a4 * 8]
                            a2 := t1
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            break
                        end
                    end
                    a4 += 1
                end
            end
            ret
        end

    // flush_pointer_events() — drains desk_ctx.ptr_leave_win & ptr_ev_* into 40B WIN_MSG_POINTER IPC frames!
    align 4
    flush_pointer_events:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, desk_ctx
                a0:32 = mem32[t0 + dt.DeskCtx.ptr_leave_win]
                if a0 <u dt.MAX_WINS then
                    movi @t1, 0xffffffff
                    mem32[t0 + dt.DeskCtx.ptr_leave_win] = t1:32
                    a1 = wmsg.PTR_EV_LEAVE
                    a2:32 = mem32[t0 + dt.DeskCtx.ptr_leave_x_q8]
                    a3:32 = mem32[t0 + dt.DeskCtx.ptr_leave_y_q8]
                    a4 = 0
                    a5 = 0
                    invoke send_client_pointer_ev
                end
                addr @t0, desk_ctx
                a1:32 = mem32[t0 + dt.DeskCtx.ptr_ev_kind]
                if a1 ~= 0 then
                    a0:32 = mem32[t0 + dt.DeskCtx.ptr_ev_win]
                    t1 = 0
                    mem32[t0 + dt.DeskCtx.ptr_ev_kind] = t1:32
                    movi @t1, 0xffffffff
                    mem32[t0 + dt.DeskCtx.ptr_ev_win] = t1:32
                    if a0 <u dt.MAX_WINS then
                        a2:32 = mem32[t0 + dt.DeskCtx.ptr_ev_x_q8]
                        a3:32 = mem32[t0 + dt.DeskCtx.ptr_ev_y_q8]
                        a4:32 = mem32[t0 + dt.DeskCtx.ptr_ev_btn]
                        a5:32 = mem32[t0 + dt.DeskCtx.ptr_ev_serial]
                        invoke send_client_pointer_ev
                    end
                end
            end
            ret
        end

    // notify_focused_csd_input(arg0=evp) — forwards 64B WIN_MSG_INPUT (16B hdr + 48B InputEvent) to focused CSD client!
    align 4
    notify_focused_csd_input:
        do
            let evp @ abi.s0, wi @ abi.s1, c @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                evp = a0
                addr @t0, desk_ctx
                wi:32 = mem32[t0 + dt.DeskCtx.focused_win]
                if wi >=u dt.MAX_WINS then
                    goto .done
                end
                a1 := wi
                movi @t0, dt.DeskWin.SIZE
                a1 *= t0
                addr @t0, desk_wins
                a1 += t0
                t1:32 = mem32[a1 + dt.DeskWin.in_use]
                if t1:32 == 0 then
                    goto .done
                end
                t1:32 = mem32[a1 + dt.DeskWin.app_kind]
                if t1:32 ~= dt.APP_EXTERNAL then
                    goto .done
                end
                t1:32 = mem32[a1 + dt.DeskWin.flags]
                t1 &= wmsg.WIN_F_CLIENT_DECORATED
                if t1 == 0 then
                    goto .done
                end

                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 ~= 0 then
                        addr @t0, cli_win_idx
                        t1 = mem64[t0 + c * 8]
                        if t1 == wi then
                            addr @t0, cli_tx_buf
                            t1 = wmsg.WIN_MSG_INPUT
                            mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                            t1 = 0
                            mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                            t1 = wmsg.WinMsgHeader.SIZE + devt.InputEvent.SIZE
                            mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                            t1 = 0
                            mem32[t0 + wmsg.WinMsgHeader.serial] = t1:32
                            mem32[t0 + wmsg.WinMsgHeader.aux] = t1:32

                            // Copy 48B InputEvent into cli_tx_buf + 16
                            a2 := t0
                            a2 += wmsg.WinMsgHeader.SIZE
                            a3 = 0
                            while a3 <u devt.InputEvent.SIZE do
                                t1 = mem64[evp + a3]
                                mem64[a2 + a3] = t1
                                a3 += 8
                            end

                            addr @t1, cli_desc
                            mem64[t1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                            a0 = wmsg.WinMsgHeader.SIZE + devt.InputEvent.SIZE
                            mem32[t1 + ipc.ChanMsgDesc.bytes_len] = a0:32
                            a0 = 0
                            mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = a0
                            mem32[t1 + ipc.ChanMsgDesc.handles_len] = a0:32
                            mem32[t1 + ipc.ChanMsgDesc.flags] = a0:32
                            mem32[t1 + ipc.ChanMsgDesc.pad] = a0:32

                            a0 = sc.SYS_CHAN_SEND
                            addr @t0, cli_chan_h
                            a1 = mem64[t0 + c * 8]
                            a2 := t1
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            break
                        end
                    end
                    c += 1
                end
            .done:
            end
            ret
        end

    // handle_client_use_pixels(arg0=cslot, arg1=blen) -> ret0=1 if immediate promote needs draw, else 0
    // Pure 64-bit overflow-checked validation (no artificial 4096/64MiB caps!), staged into cli_pend_*!
    align 4
    handle_client_use_pixels:
        do
            let c @ abi.s0, blen @ abi.s1, new_h @ abi.s2, map_len @ abi.s3, slot_off @ abi.s4, bufs @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(mapped_va: u64, pix_w: u64, pix_h: u64, pix_stride: u64, pix_fmt: u64, pix_gen: u64), align 16
                c = a0
                blen = a1
                addr @t0, cli_h_rx
                new_h = mem64[t0]

                // 1. Inspect attached handle and verify OBJ_VMOBJ
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := new_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail_close
                end
                movi @t1, 0xffff
                t0 := r0
                t0 &= t1
                if t0 ~= typ.OBJ_VMOBJ then
                    goto .fail_close
                end

                // 2. Pure 64-bit overflow-checked validation (quota enforced by SYS_VM_MAP / kernel VMO!)
                addr @t0, cli_rx_buf
                a1:32 = mem32[t0 + wmsg.WinPixelsReq.width]
                a2:32 = mem32[t0 + wmsg.WinPixelsReq.stride_bytes]
                a3:32 = mem32[t0 + wmsg.WinPixelsReq.height]
                bufs:32 = mem32[t0 + wmsg.WinPixelsReq.buffers]
                if a1 == 0 then
                    goto .fail_close
                end
                if a3 == 0 then
                    goto .fail_close
                end
                if bufs == 0 then
                    goto .fail_close
                end
                if bufs >u 4 then
                    goto .fail_close
                end
                t1 := a1
                t1 <<= 2                                // min_stride = width * 4 (no u64 overflow)
                if a2 <u t1 then
                    goto .fail_close
                end
                t1 := a2
                t1 &= 3
                if t1 ~= 0 then
                    goto .fail_close
                end

                // Save validated geometry + optional v2 metadata to stack locals
                addr_stack @t1, frame.pix_w
                mem64[t1] = a1
                addr_stack @t1, frame.pix_h
                mem64[t1] = a3
                addr_stack @t1, frame.pix_stride
                mem64[t1] = a2

                a4 = wmsg.PIX_FMT_XRGB8888
                a5 = 0
                if blen >=u wmsg.WinPixelsReq.SIZE then
                    a4:32 = mem32[t0 + wmsg.WinPixelsReq.pixel_format]
                    a5:32 = mem32[t0 + wmsg.WinPixelsReq.pool_gen]
                    if a4 >u wmsg.PIX_FMT_ARGB8888_PREMUL then
                        goto .fail_close
                    end
                end
                addr_stack @t1, frame.pix_fmt
                mem64[t1] = a4
                addr_stack @t1, frame.pix_gen
                mem64[t1] = a5

                // frame_bytes = stride_bytes * height (u32 * u32 <= 2^64 - 5*2^32 + 4: zero overflow!)
                map_len := a2
                map_len *= a3
                slot_off = 0
                if bufs >u 1 then
                    slot_off = mem64[t0 + wmsg.WinPixelsReq.slot_stride]
                    if slot_off <u map_len then
                        goto .fail_close
                    end
                    t1 := slot_off
                    t1 &= 3
                    if t1 ~= 0 then
                        goto .fail_close
                    end
                    // Overflow-checked: map_len = frame_bytes + (bufs - 1) * slot_off
                    a4 := bufs
                    a4 -= 1
                    while a4 ~= 0 do
                        movi @t1, 0xffffffffffffffff
                        t1 -= map_len
                        if slot_off >u t1 then
                            goto .fail_close
                        end
                        map_len += slot_off
                        a4 -= 1
                    end
                end

                // Overflow-checked page alignment: map_len <= 0xFFFFFFFFFFFFF000
                movi @t1, 0xfffffffffffff000
                if map_len >u t1 then
                    goto .fail_close
                end
                map_len += 4095
                map_len >>= 12
                map_len <<= 12
                if map_len == 0 then
                    goto .fail_close
                end

                // 3. Map new VMO strictly READ-ONLY into pending slot FIRST (active pool stays untouched!)
                movi @a0, H_SLOT_SELF_SPACE
                a1 = 0
                a2 := new_h
                a3 = 0
                a4 := map_len
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail_close
                end
                addr_stack @t1, frame.mapped_va
                mem64[t1] = r0

                // 4. Release only any previous UNPROMOTED pending pool, then install new staged pool!
                a0 := c
                invoke client_release_pending_pool

                addr @t0, cli_pend_vmo_h
                mem64[t0 + c * 8] = new_h
                addr_stack @t1, frame.mapped_va
                t1 = mem64[t1]
                addr @t0, cli_pend_vmo_va
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_len
                mem64[t0 + c * 8] = map_len
                addr @t0, cli_pend_bufs
                mem64[t0 + c * 8] = bufs
                addr_stack @t1, frame.pix_w
                t1 = mem64[t1]
                addr @t0, cli_pend_w
                mem64[t0 + c * 8] = t1
                addr_stack @t1, frame.pix_h
                t1 = mem64[t1]
                addr @t0, cli_pend_h
                mem64[t0 + c * 8] = t1
                addr_stack @t1, frame.pix_stride
                t1 = mem64[t1]
                addr @t0, cli_pend_stride
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_slot_off
                mem64[t0 + c * 8] = slot_off
                addr_stack @t1, frame.pix_fmt
                t1 = mem64[t1]
                addr @t0, cli_pend_fmt
                mem64[t0 + c * 8] = t1
                addr_stack @t1, frame.pix_gen
                t1 = mem64[t1]
                addr @t0, cli_pend_gen
                mem64[t0 + c * 8] = t1

                // 5. If client has NO active pool yet, promote immediately; else keep old active pool until SHOW_PIXELS!
                addr @t0, cli_vmo_va
                t1 = mem64[t0 + c * 8]
                if t1 == 0 then
                    a0 := c
                    invoke client_promote_pending_pool
                    r0 = 1
                else
                    r0 = 0
                end
                goto .done

            .fail_close:
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := new_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 = 0
            .done:
            end
            ret
        end

    // handle_client_show_pixels(arg0=cslot, arg1=blen) -> ret0=1 if OK (needs draw), 0 if disconnected
    align 4
    handle_client_show_pixels:
        do
            let c @ abi.s0, blen @ abi.s1, wi @ abi.s2, new_slot @ abi.s3, dmg_cnt @ abi.s4, idx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                c = a0
                blen = a1
                addr @t0, cli_win_idx
                wi = mem64[t0 + c * 8]
                if wi >=u dt.MAX_WINS then
                    a0 := c
                    invoke client_disconnect
                    r0 = 0
                    goto .done
                end

                // 1. Promote staged pending pool atomically if present!
                addr @t0, cli_pend_vmo_va
                t1 = mem64[t0 + c * 8]
                if t1 ~= 0 then
                    a0 := c
                    invoke client_promote_pending_pool
                end

                // 2. Validate slot against active pool buffer count
                addr @t0, cli_rx_buf
                new_slot:32 = mem32[t0 + wmsg.WinShowPixelsReq.slot]
                addr @t1, cli_bufs
                t1 = mem64[t1 + c * 8]
                if new_slot >=u t1 then
                    a0 := c
                    invoke client_disconnect
                    r0 = 0
                    goto .done
                end

                // 3. Acknowledge config_serial if hdr.aux != 0
                a2:32 = mem32[t0 + wmsg.WinMsgHeader.aux]
                if a2 ~= 0 then
                    addr @a0, desk_ctx
                    a1 := wi
                    invoke desk.desk_ack_config
                end

                // 4. Queue post-compose PIXELS_FREE & FRAME_SHOWN (NEVER sent before desk_compose!)
                addr @t0, cli_bufs
                a1 = mem64[t0 + c * 8]                  // bufs
                addr @t0, cli_rx_buf
                a2:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                if a1 >=u 2 then
                    addr @t0, cli_shown_slot
                    a3 = mem64[t0 + c * 8]              // old_slot
                    if a3 <u a1 then
                        if a3 ~= new_slot then
                            // If a prior uncomposed pending_free_slot differs from old_slot, release it so credits never leak
                            addr @t0, cli_pending_free_slot
                            t1 = mem64[t0 + c * 8]
                            movi @a0, 0xffffffff
                            if t1 ~= a0 then
                                if t1 ~= a3 then
                                    addr @t0, cli_chan_h
                                    a0 = mem64[t0 + c * 8]
                                    a1 = wmsg.WIN_MSG_PIXELS_FREE
                                    addr @t0, cli_pending_free_serial
                                    a2 = mem64[t0 + c * 8]
                                    a3 := t1
                                    invoke client_send_simple
                                    addr @t0, cli_rx_buf
                                    a2:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                                    addr @t0, cli_shown_slot
                                    a3 = mem64[t0 + c * 8]
                                end
                            end
                            addr @t0, cli_pending_free_slot
                            mem64[t0 + c * 8] = a3
                            addr @t0, cli_pending_free_serial
                            mem64[t0 + c * 8] = a2
                        end
                    end
                else
                    // Single-buffered: release new_slot ONLY AFTER desk_compose finishes reading it!
                    addr @t0, cli_pending_free_slot
                    mem64[t0 + c * 8] = new_slot
                    addr @t0, cli_pending_free_serial
                    mem64[t0 + c * 8] = a2
                end
                addr @t0, cli_shown_slot
                mem64[t0 + c * 8] = new_slot
                addr @t0, cli_pending_shown_serial
                mem64[t0 + c * 8] = a2
                t1 = 1
                addr @t0, cli_pending_shown_flag
                mem64[t0 + c * 8] = t1

                // 5. Consume inline WinRectU32[0..dmg_count] damage rects (or full drawable if dmg_count == 0)
                addr @t0, cli_rx_buf
                dmg_cnt:32 = mem32[t0 + wmsg.WinShowPixelsReq.dmg_count]
                a0 = 0
                if dmg_cnt >u 0 then
                    if dmg_cnt <=u wmsg.WIN_MAX_DAMAGE then
                        t1 := dmg_cnt
                        t1 <<= 4
                        t1 += wmsg.WinShowPixelsReq.SIZE
                        if blen >=u t1 then
                            a0 = 1
                        end
                    end
                end
                if a0 ~= 0 then
                    addr @a0, desk_ctx
                    a1 := wi
                    a2 := new_slot
                    invoke desk.desk_set_pixel_slot
                    idx = 0
                    while idx <u dmg_cnt do
                        t0 := idx
                        t0 <<= 4
                        t0 += wmsg.WinShowPixelsReq.SIZE
                        addr @t1, cli_rx_buf
                        t0 += t1
                        a2:32 = mem32[t0 + wmsg.WinRectU32.x]
                        a2 <<= 32
                        t1:32 = mem32[t0 + wmsg.WinRectU32.y]
                        a2 |= t1
                        a3:32 = mem32[t0 + wmsg.WinRectU32.w]
                        a3 <<= 32
                        t1:32 = mem32[t0 + wmsg.WinRectU32.h]
                        a3 |= t1
                        addr @a0, desk_ctx
                        a1 := wi
                        invoke desk.desk_damage_client_rect
                        idx += 1
                    end
                else
                    addr @a0, desk_ctx
                    a1 := wi
                    a2 := new_slot
                    invoke desk.desk_show_pixel_slot
                end
                r0 = 1
            .done:
            end
            ret
        end

    // client_disconnect(arg0=cslot) — safely closes window, unmaps active+pending RO VMOs, closes channel, frees slot!
    align 4
    client_disconnect:
        do
            let c @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                c = a0
                if c >=u MAX_CLIENTS then
                    goto .done
                end
                addr @t0, cli_in_use
                t1 = mem64[t0 + c * 8]
                if t1 == 0 then
                    goto .done
                end
                t1 = 0
                mem64[t0 + c * 8] = t1

                // Close desktop window if still open (also cancels any active grab/capture owned by window!)
                addr @t0, cli_win_idx
                a1 = mem64[t0 + c * 8]
                movi @t1, 0xffffffff
                mem64[t0 + c * 8] = t1
                if a1 <u dt.MAX_WINS then
                    addr @a0, desk_ctx
                    invoke desk.desk_close_window
                end

                // Release any staged pending RO pixel VMO
                a0 := c
                invoke client_release_pending_pool

                // Unmap & close active RO pixel VMO if attached
                addr @t0, cli_vmo_va
                a2 = mem64[t0 + c * 8]
                t1 = 0
                mem64[t0 + c * 8] = t1
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SLOT_SELF_SPACE
                    addr @t0, cli_vmo_len
                    a3 = mem64[t0 + c * 8]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                addr @t0, cli_vmo_h
                a1 = mem64[t0 + c * 8]
                t1 = 0
                mem64[t0 + c * 8] = t1
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                t1 = 0
                addr @t0, cli_vmo_len
                mem64[t0 + c * 8] = t1
                addr @t0, cli_bufs
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_shown_flag
                mem64[t0 + c * 8] = t1
                movi @t1, 0xffffffff
                addr @t0, cli_shown_slot
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_free_slot
                mem64[t0 + c * 8] = t1

                // Close client ChannelEnd
                addr @t0, cli_chan_h
                a1 = mem64[t0 + c * 8]
                t1 = 0
                mem64[t0 + c * 8] = t1
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                addr @a0, str_cli_bye
                invoke serial_write_cstr
                invoke try_present_now
            .done:
            end
            ret
        end

    // notify_client_close(arg0=win_idx) — sends WIN_MSG_PLEASE_CLOSE to client owning win_idx
    align 4
    notify_client_close:
        do
            let wi @ abi.s0, c @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                wi = a0
                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 ~= 0 then
                        addr @t0, cli_win_idx
                        t1 = mem64[t0 + c * 8]
                        if t1 == wi then
                            addr @t0, cli_chan_h
                            a0 = mem64[t0 + c * 8]
                            a1 = wmsg.WIN_MSG_PLEASE_CLOSE
                            a2 = 0
                            a3 = 0
                            invoke client_send_simple
                            break
                        end
                    end
                    c += 1
                end
            end
            ret
        end

    // notify_client_mouse(arg0=win_idx) — sends 32B WIN_MSG_MOUSE to client owning win_idx
    align 4
    notify_client_mouse:
        do
            let wi @ abi.s0, c @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                wi = a0
                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 ~= 0 then
                        addr @t0, cli_win_idx
                        t1 = mem64[t0 + c * 8]
                        if t1 == wi then
                            addr @t0, cli_tx_buf
                            t1 = wmsg.WIN_MSG_MOUSE
                            mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                            t1 = 0
                            mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                            t1 = wmsg.WinMouseEv.SIZE
                            mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                            t1 = 0
                            mem32[t0 + wmsg.WinMsgHeader.serial] = t1:32
                            mem32[t0 + wmsg.WinMsgHeader.aux] = t1:32
                            addr @a2, desk_ctx
                            t1:32 = mem32[a2 + dt.DeskCtx.last_ev_x]
                            mem32[t0 + wmsg.WinMouseEv.x] = t1:32
                            t1:32 = mem32[a2 + dt.DeskCtx.last_ev_y]
                            mem32[t0 + wmsg.WinMouseEv.y] = t1:32
                            t1:32 = mem32[a2 + dt.DeskCtx.last_ev_a]
                            mem32[t0 + wmsg.WinMouseEv.btn] = t1:32
                            t1:32 = mem32[a2 + dt.DeskCtx.last_ev_b]
                            mem32[t0 + wmsg.WinMouseEv.down] = t1:32

                            addr @t1, cli_desc
                            mem64[t1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                            a0 = wmsg.WinMouseEv.SIZE
                            mem32[t1 + ipc.ChanMsgDesc.bytes_len] = a0:32
                            a0 = 0
                            mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = a0
                            mem32[t1 + ipc.ChanMsgDesc.handles_len] = a0:32
                            mem32[t1 + ipc.ChanMsgDesc.flags] = a0:32
                            mem32[t1 + ipc.ChanMsgDesc.pad] = a0:32

                            a0 = sc.SYS_CHAN_SEND
                            addr @t0, cli_chan_h
                            a1 = mem64[t0 + c * 8]
                            a2 := t1
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            break
                        end
                    end
                    c += 1
                end
            end
            ret
        end

    // close_rx_handles(arg0=start_idx, arg1=count) — closes cli_h_rx[start_idx..count-1] cleanly
    align 4
    close_rx_handles:
        do
            let idx @ abi.s0, cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                idx = a0
                cnt = a1
                if cnt >u 4 then
                    cnt = 4
                end
                while idx <u cnt do
                    addr @t0, cli_h_rx
                    a1 = mem64[t0 + idx * 8]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    idx += 1
                end
            end
            ret
        end

    // drain_client(arg0=cslot) — drains framed window protocol messages from client slot c!
    align 4
    drain_client:
        do
            let c @ abi.s0, chan @ abi.s1, blen @ abi.s2, nh @ abi.s3, need_draw @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                c = a0
                need_draw = 0
                if c >=u MAX_CLIENTS then
                    goto .done
                end
                addr @t0, cli_in_use
                t1 = mem64[t0 + c * 8]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, cli_chan_h
                chan = mem64[t0 + c * 8]

            .rx_loop:
                addr @t0, cli_desc
                addr @t1, cli_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                movi @t1, 4096
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, cli_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 4
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := chan
                addr @a2, cli_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    movi @t0, err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        a0 := c
                        invoke client_disconnect
                    end
                    goto .finish
                end

                blen := r0
                movi @t0, 0xffffffff
                blen &= t0
                nh := r0
                nh >>= 32
                if nh >u 4 then
                    nh = 4
                end

                if blen <u wmsg.WinMsgHeader.SIZE then
                    // Malformed tiny message -> close ALL received handles & disconnect hostile client!
                    if nh ~= 0 then
                        a0 = 0
                        a1 := nh
                        invoke close_rx_handles
                    end
                    a0 := c
                    invoke client_disconnect
                    goto .finish
                end

                addr @t0, cli_rx_buf
                a0 = mem16[t0 + wmsg.WinMsgHeader.kind]

                // Close unexpected handles attached to non-USE_PIXELS messages so no handle slots leak
                if a0 ~= wmsg.WIN_MSG_USE_PIXELS then
                    if nh ~= 0 then
                        a0 = 0
                        a1 := nh
                        invoke close_rx_handles
                        addr @t0, cli_rx_buf
                        a0 = mem16[t0 + wmsg.WinMsgHeader.kind]
                    end
                end

                if a0 == wmsg.WIN_MSG_OPEN then
                    if blen <u wmsg.WinOpenReq.SIZE then
                        a0 := c
                        invoke client_disconnect
                        goto .finish
                    end
                    // Validate dimensions against live display work area (min 160x100, max scr_w x scr_h)
                    a1:32 = mem32[t0 + wmsg.WinOpenReq.width]
                    a2:32 = mem32[t0 + wmsg.WinOpenReq.height]
                    if a1 <u 160 then
                        a1 = 160
                    end
                    addr @t1, scr_w
                    t1 = mem64[t1]
                    if t1 >u 32 then
                        t1 -= 32
                        if a1 >u t1 then
                            a1 := t1
                        end
                    end
                    if a2 <u 100 then
                        a2 = 100
                    end
                    addr @t1, scr_h
                    t1 = mem64[t1]
                    if t1 >u 160 then
                        t1 -= 160
                        if a2 >u t1 then
                            a2 := t1
                        end
                    end
                    // NUL-terminate title safely at +title + min(title_len, 47)
                    a3:32 = mem32[t0 + wmsg.WinOpenReq.title_len]
                    if a3 >u 47 then
                        a3 = 47
                    end
                    a3 += wmsg.WinOpenReq.title
                    t1 = 0
                    mem8[t0 + a3] = t1

                    // Scale external client logical (w, h) by Q16.16 scale_q16, then add server title_h for SSD windows!
                    addr @t1, desk_ctx
                    t1:32 = mem32[t1 + dt.DeskCtx.scale_q16]
                    movi @a3, 32768
                    a1 *= t1
                    a1 += a3
                    a1 >>= 16
                    a2 *= t1
                    a2 += a3
                    a2 >>= 16
                    a4:32 = mem32[t0 + wmsg.WinOpenReq.win_flags]
                    a4 &= wmsg.WIN_F_CLIENT_DECORATED
                    if a4 == 0 then
                        addr @t1, desk_ctx
                        t1:32 = mem32[t1 + dt.DeskCtx.title_h]
                        a2 += t1
                    end

                    // Viewport-safe wrapped cascade placement:
                    //   c == 0 -> exact (136, 76); higher slots wrap (c % 8) and clamp within live work area!
                    a3 := c
                    a3 &= 7
                    t1 = 36
                    a3 *= t1
                    a3 += 136
                    addr @t1, scr_w
                    t1 = mem64[t1]
                    t1 -= a1
                    t1 -= 16
                    if t1 <s 16 then
                        t1 = 16
                    end
                    if a3 >s t1 then
                        a3 := t1
                    end
                    a3 <<= 32

                    a4 := c
                    a4 &= 7
                    t1 = 28
                    a4 *= t1
                    a4 += 76
                    addr @t1, scr_h
                    t1 = mem64[t1]
                    t1 -= a2
                    addr @a5, desk_ctx
                    a5:32 = mem32[a5 + dt.DeskCtx.dock_h]
                    t1 -= a5
                    t1 -= 16
                    addr @a5, desk_ctx
                    a5:32 = mem32[a5 + dt.DeskCtx.menubar_h]
                    a5 += 8
                    if t1 <s a5 then
                        t1 := a5
                    end
                    if a4 >s t1 then
                        a4 := t1
                    end
                    a3 |= a4                                // xy = (x<<32)|y
                    a1 <<= 32
                    a1 |= a2                                // wh = (w<<32)|h

                    a4:32 = mem32[t0 + wmsg.WinOpenReq.win_flags]
                    movi @t1, 0x7E8
                    a4 &= t1
                    a4 |= wmsg.WIN_F_CLOSABLE
                    addr @a5, cli_rx_buf
                    a5 += wmsg.WinOpenReq.title
                    addr @a0, desk_ctx
                    a2 := a3                                // arg2 = xy
                    a3 := a1                                // arg3 = wh
                    a1 = dt.APP_EXTERNAL                    // arg1 = app_kind
                    invoke desk.desk_create_window
                    if r0 <s 0 then
                        a0 := c
                        invoke client_disconnect
                        goto .finish
                    end
                    addr @t0, cli_win_idx
                    mem64[t0 + c * 8] = r0

                    // Honor client WinOpenReq.min_w / min_h (scaled by Q16.16 scale_q16, floored at >= 120x80)
                    addr @t0, cli_rx_buf
                    a2:32 = mem32[t0 + wmsg.WinOpenReq.min_w]
                    a3:32 = mem32[t0 + wmsg.WinOpenReq.min_h]
                    addr @t1, desk_ctx
                    t0:32 = mem32[t1 + dt.DeskCtx.scale_q16]
                    if a2 == 0 then
                        a2 = 240
                    else
                        movi @a4, 8192
                        if a2 >u a4 then
                            a2 := a4
                        end
                        a2 *= t0
                        movi @a4, 32768
                        a2 += a4
                        a2 >>= 16
                    end
                    if a3 == 0 then
                        a3 = 160
                    else
                        movi @a4, 8192
                        if a3 >u a4 then
                            a3 := a4
                        end
                        a3 *= t0
                        movi @a4, 32768
                        a3 += a4
                        a3 >>= 16
                        addr @a4, cli_rx_buf
                        a4:32 = mem32[a4 + wmsg.WinOpenReq.win_flags]
                        a4 &= wmsg.WIN_F_CLIENT_DECORATED
                        if a4 == 0 then
                            a4:32 = mem32[t1 + dt.DeskCtx.title_h]
                            a3 += a4
                        end
                    end
                    addr @t0, cli_win_idx
                    a1 = mem64[t0 + c * 8]
                    addr @a0, desk_ctx
                    invoke desk.desk_set_win_min_size
                    need_draw = 1

                    // Log "[screen] opened app: <title>\n"
                    addr @a0, str_cli_open
                    invoke serial_write_cstr
                    addr @a0, cli_rx_buf
                    a0 += wmsg.WinOpenReq.title
                    invoke serial_write_cstr
                    addr @t0, num_buf
                    t1 = 10
                    mem8[t0] = t1
                    addr @t0, has_serial
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        movi @a0, H_FB_SERIAL
                        addr @a1, num_buf
                        a2 = 1
                        invoke stream_write_all
                    end

                    // Reply 48B WinConfigEv WIN_MSG_READY (with hdr.aux = (scr_w<<16)|scr_h for v1 about.asm compatibility!)
                    a0 := c
                    a1 = wmsg.WIN_MSG_READY
                    invoke client_send_config
                elseif a0 == wmsg.WIN_MSG_SHOW_DRAWING then
                    addr @t1, cli_win_idx
                    a1 = mem64[t1 + c * 8]
                    if a1 <u dt.MAX_WINS then
                        a2 := t0
                        a2 += wmsg.WinMsgHeader.SIZE
                        a3 := blen
                        a3 -= wmsg.WinMsgHeader.SIZE
                        addr @a0, desk_ctx
                        invoke desk.desk_set_draw_list
                        need_draw = 1
                        a0 := chan
                        a1 = wmsg.WIN_MSG_FRAME_SHOWN
                        addr @t0, cli_rx_buf
                        a2:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                        a3 = 0
                        invoke client_send_simple
                    end
                elseif a0 == wmsg.WIN_MSG_USE_PIXELS then
                    addr @t1, cli_win_idx
                    a1 = mem64[t1 + c * 8]
                    if a1 >=u dt.MAX_WINS then
                        if nh ~= 0 then
                            a0 = 0
                            a1 := nh
                            invoke close_rx_handles
                        end
                        a0 := c
                        invoke client_disconnect
                        goto .finish
                    end
                    if blen <u wmsg.WIN_PIXELS_V1_SIZE then
                        if nh ~= 0 then
                            a0 = 0
                            a1 := nh
                            invoke close_rx_handles
                        end
                        a0 := c
                        invoke client_disconnect
                        goto .finish
                    end
                    if nh == 0 then
                        a0 := c
                        invoke client_disconnect
                        goto .finish
                    end
                    if nh >u 1 then
                        a0 = 1
                        a1 := nh
                        invoke close_rx_handles
                    end
                    a0 := c
                    a1 := blen
                    invoke handle_client_use_pixels
                    need_draw |= r0
                elseif a0 == wmsg.WIN_MSG_SHOW_PIXELS then
                    if blen <u wmsg.WinShowPixelsReq.SIZE then
                        a0 := c
                        invoke client_disconnect
                        goto .finish
                    end
                    a0 := c
                    a1 := blen
                    invoke handle_client_show_pixels
                    if r0 == 0 then
                        goto .finish
                    end
                    need_draw = 1
                elseif a0 == wmsg.WIN_MSG_START_MOVE then
                    addr @t1, cli_win_idx
                    a1 = mem64[t1 + c * 8]
                    if a1 <u dt.MAX_WINS then
                        a2:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                        addr @a0, desk_ctx
                        invoke desk.desk_client_start_move
                        if r0 ~= 0 then
                            need_draw = 1
                            invoke flush_pointer_events
                        end
                    end
                elseif a0 == wmsg.WIN_MSG_START_RESIZE then
                    addr @t1, cli_win_idx
                    a1 = mem64[t1 + c * 8]
                    if a1 <u dt.MAX_WINS then
                        a2:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                        a3:32 = mem32[t0 + wmsg.WinMsgHeader.aux]
                        addr @a0, desk_ctx
                        invoke desk.desk_client_start_resize
                        if r0 ~= 0 then
                            need_draw = 1
                            invoke flush_pointer_events
                        end
                    end
                elseif a0 == wmsg.WIN_MSG_SET_STATE then
                    addr @t1, cli_win_idx
                    a1 = mem64[t1 + c * 8]
                    if a1 <u dt.MAX_WINS then
                        a2:32 = mem32[t0 + wmsg.WinMsgHeader.aux]
                        addr @a0, desk_ctx
                        invoke desk.desk_client_set_state
                        if r0 ~= 0 then
                            need_draw = 1
                            addr @t0, desk_ctx
                            a0:32 = mem32[t0 + dt.DeskCtx.last_ev_kind]
                            if a0 == wmsg.WIN_MSG_RESIZED then
                                a0:32 = mem32[t0 + dt.DeskCtx.last_ev_win]
                                invoke notify_client_resized
                            end
                        end
                    end
                elseif a0 == wmsg.WIN_MSG_ACTION then
                    addr @t0, cli_rx_buf
                    a1:32 = mem32[t0 + wmsg.WinMsgHeader.aux]
                    if a1 == wmsg.WIN_ACT_OPEN_ACTMON then
                        addr @a0, desk_ctx
                        invoke desk.desk_open_activity_monitor
                        need_draw = 1
                    elseif a1 == wmsg.WIN_ACT_TOGGLE_THEME then
                        addr @a0, desk_ctx
                        invoke desk.desk_toggle_theme
                        invoke flush_desk_log
                        need_draw = 1
                    elseif a1 >=u wmsg.WIN_ACT_SET_ACCENT_0 then
                        if a1 <u (wmsg.WIN_ACT_SET_ACCENT_0 + 8) then
                            a1 -= wmsg.WIN_ACT_SET_ACCENT_0
                            addr @a0, desk_ctx
                            invoke desk.desk_set_accent
                            need_draw = 1
                        end
                    end
                elseif a0 == wmsg.WIN_MSG_ACK_CONFIG then
                    addr @t1, cli_win_idx
                    a1 = mem64[t1 + c * 8]
                    if a1 <u dt.MAX_WINS then
                        a2:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                        addr @a0, desk_ctx
                        invoke desk.desk_ack_config
                    end
                elseif a0 == wmsg.WIN_MSG_CLOSE then
                    a0 := c
                    invoke client_disconnect
                    goto .finish
                end
                goto .rx_loop

            .finish:
                if need_draw ~= 0 then
                    invoke try_present_now
                end
            .done:
            end
            ret
        end

    // flush_ledger_save() — if desk_ctx.ledger_save_req != 0, sends SUP_MSG_SAVE_LEDGER (205) over Slot 7!
    align 4
    flush_ledger_save:
        do
            let dlen @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, desk_ctx
                t1:32 = mem32[t0 + dt.DeskCtx.ledger_save_req]
                if t1:32 == 0 then
                    goto .done
                end
                t1 = 0
                mem32[t0 + dt.DeskCtx.ledger_save_req] = t1:32
                addr @t1, has_sup
                t1 = mem64[t1]
                if t1 == 0 then
                    goto .done
                end
                dlen:32 = mem32[t0 + dt.DeskCtx.ledger_len]
                movi @t1, dt.LEDGER_BUF_CAP
                if dlen >u t1 then
                    dlen := t1
                end

                addr @t0, ledger_tx
                t1 = wmsg.SUP_MSG_SAVE_LEDGER
                mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                t1 = 0
                mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                t1 := dlen
                t1 += wmsg.WinMsgHeader.SIZE
                mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                t1 = 0
                mem32[t0 + wmsg.WinMsgHeader.serial] = t1:32
                mem32[t0 + wmsg.WinMsgHeader.aux] = dlen:32

                t0 += wmsg.WinMsgHeader.SIZE
                addr @a1, ledger_buf
                a2 = 0
                while a2 <u dlen do
                    t1 = mem8[a1 + a2]
                    mem8[t0 + a2] = t1
                    a2 += 1
                end

                addr @t0, cli_desc
                addr @t1, ledger_tx
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 := dlen
                t1 += wmsg.WinMsgHeader.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, H_FB_SUP
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            .done:
                // Also flush any supervisor action request from Global Menu Bar (1=About app, 2=Shut Down)!
                addr @t0, desk_ctx
                dlen:32 = mem32[t0 + dt.DeskCtx.sup_action_req]
                if dlen:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + dt.DeskCtx.sup_action_req] = t1:32
                    addr @t1, has_sup
                    t1 = mem64[t1]
                    if t1 ~= 0 then
                        addr @t0, ledger_tx
                        if dlen:32 == 2 then
                            t1 = wmsg.SUP_MSG_SHUTDOWN
                        else
                            t1 = wmsg.SUP_MSG_LAUNCH_APP
                        end
                        mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                        t1 = 0
                        mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                        t1 = wmsg.WinMsgHeader.SIZE
                        mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                        t1 = 0
                        mem32[t0 + wmsg.WinMsgHeader.serial] = t1:32
                        mem32[t0 + wmsg.WinMsgHeader.aux] = dlen:32
                        addr @t0, cli_desc
                        addr @t1, ledger_tx
                        mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                        t1 = wmsg.WinMsgHeader.SIZE
                        mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                        t1 = 0
                        mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                        mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                        mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                        mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32
                        a0 = sc.SYS_CHAN_SEND
                        movi @a1, H_FB_SUP
                        a2 := t0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                invoke flush_scale_broadcast
            end
            ret
        end

    // drain_sup_ctl() — accepts launched client ChannelEnds & /icons.toml ledger pushes from supervisor (Slot 7)!
    align 4
    drain_sup_ctl:
        do
            let c @ abi.s0, new_h @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, has_sup
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
            .loop:
                addr @t0, cli_desc
                addr @t1, cli_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                movi @t1, 4096
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, cli_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 4
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, H_FB_SUP
                addr @a2, cli_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                t0 := r0
                t0 >>= 32
                if t0 == 0 then
                    // Handle non-handle supervisor messages (e.g. SUP_MSG_LEDGER_DATA = 204!)
                    a2 := r0
                    movi @t1, 0xffffffff
                    a2 &= t1
                    if a2 >=u wmsg.WinMsgHeader.SIZE then
                        addr @t1, cli_rx_buf
                        t0 = mem16[t1 + wmsg.WinMsgHeader.kind]
                        if t0 == wmsg.SUP_MSG_LEDGER_DATA then
                            a2 -= wmsg.WinMsgHeader.SIZE
                            addr @a0, desk_ctx
                            addr @a1, cli_rx_buf
                            a1 += wmsg.WinMsgHeader.SIZE
                            invoke desk.desk_load_ledger_toml
                            invoke flush_desk_log
                            invoke flush_scale_broadcast
                            invoke try_present_now
                        end
                    end
                    goto .loop
                end
                addr @t0, cli_h_rx
                new_h = mem64[t0]

                // Find free client slot 0..MAX_CLIENTS-1
                c = 0
                while c <u MAX_CLIENTS do
                    addr @t0, cli_in_use
                    t1 = mem64[t0 + c * 8]
                    if t1 == 0 then
                        goto .got_slot
                    end
                    c += 1
                end
                // No free client slot -> close handle cleanly
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := new_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                goto .loop

            .got_slot:
                t1 = 1
                addr @t0, cli_in_use
                mem64[t0 + c * 8] = t1
                addr @t0, cli_chan_h
                mem64[t0 + c * 8] = new_h
                movi @t1, 0xffffffff
                addr @t0, cli_win_idx
                mem64[t0 + c * 8] = t1
                t1 = 0
                addr @t0, cli_vmo_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_vmo_va
                mem64[t0 + c * 8] = t1
                addr @t0, cli_vmo_len
                mem64[t0 + c * 8] = t1
                addr @t0, cli_bufs
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_va
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_vmo_len
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_bufs
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_w
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_h
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_stride
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_slot_off
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_fmt
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pend_gen
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_shown_flag
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_shown_serial
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_free_serial
                mem64[t0 + c * 8] = t1
                movi @t1, 0xffffffff
                addr @t0, cli_shown_slot
                mem64[t0 + c * 8] = t1
                addr @t0, cli_pending_free_slot
                mem64[t0 + c * 8] = t1

                // Bind client ChannelEnd to Port (KEY_CLIENT_BASE + c)
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                a2 := new_h
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 := c
                a4 += KEY_CLIENT_BASE
                a5 = 0
                invoke usys.u_syscall5

                a0 := c
                invoke drain_client
                goto .loop
            .done:
            end
            ret
        end

    // flush_and_exit() — finishes any final in-flight frame cleanly and exits 0
    align 4
    flush_and_exit:
        do
            let tries @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, disp_ready
                t0 = mem64[t0]
                if t0 ~= 0 then
                    invoke try_present_now
                    tries = 0
                    while tries <u 4 do
                        addr @t0, in_flight
                        t0 = mem64[t0]
                        if t0 == 0 then
                            break
                        end
                        a0 = sc.SYS_PORT_WAIT
                        addr @t0, port_h
                        a1 = mem64[t0]
                        addr @a2, ev_buf
                        a3 = 8
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            break
                        end
                        tries += 1
                    end
                end
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // ---- Entry Point ----
    align 4
    _start:
        do
            let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, ev_kind @ abi.s3, ev_key @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Probe pre-wired handle slots
            movi @a0, H_FB_DISP
            invoke probe_handle
            addr @t0, has_disp
            mem64[t0] = r0

            movi @a0, H_FB_SERIAL
            invoke probe_handle
            addr @t0, has_serial
            mem64[t0] = r0

            movi @a0, H_FB_SHELL_IO
            invoke probe_handle
            addr @t0, has_shell_io
            mem64[t0] = r0

            movi @a0, H_FB_INPUT
            invoke probe_handle
            addr @t0, has_input
            mem64[t0] = r0

            movi @a0, H_FB_SUP
            invoke probe_handle
            addr @t0, has_sup
            mem64[t0] = r0

            // 2. Zero runtime flags
            t1 = 0
            addr @t0, in_flight
            mem64[t0] = t1
            addr @t0, got_fb
            mem64[t0] = t1
            addr @t0, got_rel
            mem64[t0] = t1
            addr @t0, retry_armed
            mem64[t0] = t1
            addr @t0, present_seq
            mem64[t0] = t1
            addr @t0, shell_eof
            mem64[t0] = t1
            addr @t0, uptime_s
            mem64[t0] = t1
            addr @t0, sh_tx_head
            mem64[t0] = t1
            addr @t0, sh_tx_tail
            mem64[t0] = t1

            // 3. Setup display (1024x768 Catalina Desktop) & physical input seat
            invoke setup_display
            invoke setup_input

            // If neither display nor shell_io is present, exit cleanly
            addr @t0, disp_ready
            t0 = mem64[t0]
            addr @t1, has_shell_io
            t1 = mem64[t1]
            t0 |= t1
            if t0 == 0 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end

            // 4. Create single Port (capacity 64 == PORT_MAX_CQ)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, H_SLOT_SELF_JOB
            a2 = 64
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            addr @t0, port_h
            mem64[t0] = r0

            // 5. Bind H_FB_SERIAL, H_FB_SHELL_IO, and H_FB_INPUT (zero polling timers!)
            addr @t0, has_serial
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_SERIAL
                a3 = ipc.SIG_READABLE
                a4 = KEY_SERIAL
                a5 = 0
                invoke usys.u_syscall5
            end

            addr @t0, has_shell_io
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_SHELL_IO
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_SHELL_IO
                a5 = 0
                invoke usys.u_syscall5
            end

            addr @t0, in_ready
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_INPUT
                a3 = ipc.SIG_READABLE
                a4 = KEY_INPUT
                a5 = 0
                invoke usys.u_syscall5
            end

            addr @t0, has_sup
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_SUP
                a3 = ipc.SIG_READABLE
                a4 = KEY_SUP
                a5 = 0
                invoke usys.u_syscall5
            end

            // 6. Present initial Catalina desktop frame immediately!
            invoke try_present_now

            // 7. Initial drain + arm 1s clock tick
            addr @t0, has_shell_io
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke drain_shell_io
            end
            addr @t0, has_serial
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke drain_serial
            end
            invoke drain_input
            addr @t0, disp_ready
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke arm_clock_timer
            end

            // 8. Event-driven Single-Port Loop (0% Idle CPU)
        .event_loop:
            addr @t0, shell_eof
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke flush_and_exit
            end

            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 8
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .event_loop
            end

            drained = r0
            i = 0
            while i <u drained do
                ev_ptr = i
                ev_ptr <<= 6
                addr @t0, ev_buf
                ev_ptr += t0

                ev_kind = mem16[ev_ptr + ipc.PortEvent.kind]
                ev_key  = mem64[ev_ptr + ipc.PortEvent.user_key]

                if ev_kind == ipc.PORT_EV_PRESENT_FB then
                    addr @t0, got_fb
                    t1 = 1
                    mem64[t0] = t1
                    addr @t0, got_rel
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @t0, in_flight
                        t1 = 0
                        mem64[t0] = t1
                        invoke try_present_now
                    end
                elseif ev_kind == ipc.PORT_EV_BUF_RELEASE then
                    addr @t0, got_rel
                    t1 = 1
                    mem64[t0] = t1
                    addr @t0, got_fb
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @t0, in_flight
                        t1 = 0
                        mem64[t0] = t1
                        invoke try_present_now
                    end
                elseif ev_kind == ipc.PORT_EV_TIMER then
                    if ev_key == KEY_RETRY_TIMER then
                        addr @t0, retry_armed
                        t1 = 0
                        mem64[t0] = t1
                        invoke try_present_now
                    elseif ev_key == KEY_CLOCK_TIMER then
                        addr @t0, uptime_s
                        t1 = mem64[t0]
                        t1 += 1
                        mem64[t0] = t1
                        addr @a0, desk_ctx
                        a1 := t1
                        invoke desk.desk_tick_sec
                        invoke try_present_now
                        invoke arm_clock_timer
                    end
                elseif ev_key == KEY_INPUT then
                    invoke drain_input
                elseif ev_key == KEY_SUP then
                    invoke drain_sup_ctl
                elseif ev_key >=u KEY_CLIENT_BASE then
                    a0 := ev_key
                    a0 -= KEY_CLIENT_BASE
                    if a0 <u MAX_CLIENTS then
                        t0 = mem64[ev_ptr + ipc.PortEvent.result0]
                        t0 &= ipc.SIG_PEER_CLOSED
                        if t0 ~= 0 then
                            invoke client_disconnect
                        else
                            invoke drain_client
                        end
                    end
                elseif ev_key == KEY_SERIAL then
                    invoke drain_serial
                elseif ev_key == KEY_SHELL_IO then
                    invoke drain_shell_io
                    t0 = mem64[ev_ptr + ipc.PortEvent.result0]
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        addr @t0, shell_eof
                        t1 = 1
                        mem64[t0] = t1
                    end
                    t0 = mem16[ev_ptr + ipc.PortEvent.flags]
                    t0 &= ipc.EV_F_PEER_CLOSED
                    if t0 ~= 0 then
                        addr @t0, shell_eof
                        t1 = 1
                        mem64[t0] = t1
                    end
                end

                i += 1
            end
            goto .event_loop
        end

    emit usys.text
    emit deflate.text
    emit png.text
    emit smath.text
    emit fsvc.text
    emit agfx.text
    emit blit.text
    emit gv_lut.text
    emit gvec.text
    emit dt.text
    emit dth.text
    emit dw.text
    emit da.text
    emit dc.text
    emit dap.text
    emit dp.text
    emit desk.text
end
