// user/apps/canvas.asm — Standalone Dual-Arch Retina CSD Pixel-Surface Showcase App
// Demonstrates the full Groudon v2 Window Protocol with zero ambient capabilities (ONLY Slot 3 H_APP_WINDOW):
//   - Client-Side Decorated window (`win_open_csd`: 420x280 pt, min 240x160 pt, resizable, closable, AA corner clip)
//   - Double-buffered native-resolution Retina VMO backing pool (`WIN_MSG_USE_PIXELS` + `WIN_MSG_SHOW_PIXELS`)
//     with atomic config acknowledgement (passing `config_serial` in `win_show_pixels`), safe old-VMO unmap/close
//     only AFTER presenting the new pool, and live resize / scale / theme / focus adaptation
//   - Pure-integer native-resolution CSD scene (crisp at 1x / 1.5x / 2x / 3x):
//       * 32pt brushed metallic/dark CSD titlebar + 1px bottom hairline + circular Red/Yellow/Green CSD buttons
//       * Live scale-badge indicator bar on titlebar right (length proportional to scale_q16)
//       * Smooth diagonal RGB gradient + crisp 1-physical-pixel 24pt Retina hairline grid
//       * Subtle 3-line diagonal bottom-right resize grip + interactive click crosshair marker
//   - Full CSD pointer & keyboard interaction (`WIN_MSG_POINTER` Q24.8 + `WIN_MSG_INPUT` HID):
//       * Close / Minimize / Zoom-Restore toggle / Left-edge & Bottom-right resize / Titlebar move
//       * Canvas click marker with alternate-slot redraw and inline partial `WinRectU32` damage submission
//       * 'q'/ESC clean exit; 'h' bogus-serial `win_start_move(0xDEAD)` compositor rejection test
//   - Single-Port 0%-CPU event loop; 100% PIC, Strict W^X, ~1 page static BSS

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/window_messages.asm" as wmsg
import "user/lib/window.asm" as win

if_arch x86
    bits 64
end

export _start

H_SLOT_SELF_SPACE = (1 << 16) | 1
H_SLOT_SELF_JOB   = (1 << 16) | 2

HID_KEY_H         = 0x0B
HID_KEY_Q         = 0x14
HID_KEY_ESC       = 0x29

region rodata, alloc, align=8
    str_title:    byte "Retina Canvas", 0
end

region bss, write, nobits, align=16
    port_h:         reserve u64
    log_w:          reserve u64
    log_h:          reserve u64
    nat_w:          reserve u64
    nat_h:          reserve u64
    scale_q16:      reserve u64
    cur_theme:      reserve u64
    cur_focused:    reserve u64
    cur_flags:      reserve u64
    vmo_h:          reserve u64
    vmo_va:         reserve u64
    vmo_len:        reserve u64
    slot_stride:    reserve u64
    row_stride:     reserve u64
    pool_gen:       reserve u64
    cur_slot:       reserve u64
    frame_seq:      reserve u64
    marker_on:      reserve u64
    marker_x_pt:    reserve u64
    marker_y_pt:    reserve u64
    prev_marker_on: reserve u64
    prev_marker_x:  reserve u64
    prev_marker_y:  reserve u64
    rx_buf:         reserve u8[256]
    ev_buf:         reserve u8[4 * ipc.PortEvent.SIZE]
end

region text, exec, align=16

    // udiv_u32(arg0=num (< 2^32), arg1=den) -> ret0=quot
    // Portable 32-bit unsigned integer division (zero arch-specific ops, zero variable shifts).
    align 4
    udiv_u32:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            if a1 == 0 then
                r0 = 0
                ret
            end
            a2 = 0                              // quot
            a3 = 0                              // rem
            movi @a4, 0x80000000                // bit cursor
            while a4 ~= 0 do
                a3 <<= 1
                t0 := a0
                t0 &= a4
                if t0 ~= 0 then
                    a3 |= 1
                end
                a2 <<= 1
                if a3 >=u a1 then
                    a3 -= a1
                    a2 |= 1
                end
                a4 >>= 1
            end
            r0 := a2
            ret
        end

    // q24_8_to_i64(arg0=raw_u32_q24_8) -> ret0=signed_i64_floor
    // Portable signed Q24.8 -> signed integer logical point conversion (exact arithmetic >> 8).
    align 4
    q24_8_to_i64:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 := a0
            movi @t1, 0x80000000
            if t0 >=u t1 then
                t0 >>= 8
                movi @t1, 0x01000000
                t0 -= t1
            else
                t0 >>= 8
            end
            r0 := t0
            ret
        end

    // draw_fill_rect(arg0=buf_va, arg1=x, arg2=y, arg3=w, arg4=h, arg5=color)
    // Clipped solid XRGB8888 rectangle fill into active native pixel buffer.
    align 4
    draw_fill_rect:
        do
            let bva @ abi.s0, rx @ abi.s1, ry @ abi.s2, rw @ abi.s3, rh @ abi.s4, col @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                bva := a0
                rx := a1
                ry := a2
                rw := a3
                rh := a4
                col := a5

                addr @t0, nat_w
                a0 = mem64[t0]
                addr @t0, nat_h
                a1 = mem64[t0]
                if rx >=u a0 then
                    goto .done
                end
                if ry >=u a1 then
                    goto .done
                end
                t0 := a0
                t0 -= rx
                if rw >u t0 then
                    rw := t0
                end
                t0 := a1
                t0 -= ry
                if rh >u t0 then
                    rh := t0
                end
                if rw == 0 then
                    goto .done
                end
                if rh == 0 then
                    goto .done
                end

                addr @t0, row_stride
                a2 = mem64[t0]
                a3 := ry
                a3 *= a2
                t0 := rx
                t0 <<= 2
                a3 += t0
                a3 += bva                       // row pointer at (rx, ry)

                a4 = 0
                while a4 <u rh do
                    a5 := a3
                    t0 = 0
                    while t0 <u rw do
                        mem32[a5] = col:32
                        a5 += 4
                        t0 += 1
                    end
                    a3 += a2
                    a4 += 1
                end
            .done:
            end
            ret
        end

    // draw_circle(arg0=buf_va, arg1=ccx, arg2=ccy, arg3=rad, arg4=fill_col, arg5=rim_col)
    // Pure-integer clipped filled circle with 1px outer rim for crisp Retina CSD controls.
    align 4
    draw_circle:
        do
            let bva @ abi.s0, ccx @ abi.s1, ccy @ abi.s2, rad @ abi.s3, fcol @ abi.s4, rcol @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(r2: u64, ir2: u64, diam: u64, nw: u64, nh: u64, rstr: u64, iy: u64, dy2: u64, rptr: u64), align 16
                bva := a0
                ccx := a1
                ccy := a2
                rad := a3
                fcol := a4
                rcol := a5

                if rad == 0 then
                    goto .done
                end
                t0 := rad
                t0 *= rad
                mem64[stack + frame.r2] = t0
                if rad >u 1 then
                    t0 := rad
                    t0 -= 1
                    t0 *= t0
                else
                    t0 = 0
                end
                mem64[stack + frame.ir2] = t0
                t0 := rad
                t0 <<= 1
                mem64[stack + frame.diam] = t0

                addr @t0, nat_w
                t1 = mem64[t0]
                mem64[stack + frame.nw] = t1
                addr @t0, nat_h
                t1 = mem64[t0]
                mem64[stack + frame.nh] = t1
                addr @t0, row_stride
                t1 = mem64[t0]
                mem64[stack + frame.rstr] = t1

                a0 = 0                          // iy = 0 .. 2*rad
                mem64[stack + frame.iy] = a0
                a3 = mem64[stack + frame.diam]
                while a0 <=u a3 do
                    a1 := ccy
                    a1 += a0
                    a1 -= rad                   // y = ccy + iy - rad
                    t0 = mem64[stack + frame.nh]
                    if a1 <u t0 then
                        t0 := a0
                        t0 -= rad               // dy = iy - rad (2's complement; dy*dy is exact)
                        t0 *= t0
                        mem64[stack + frame.dy2] = t0

                        t1 = mem64[stack + frame.rstr]
                        a1 *= t1
                        a1 += bva
                        mem64[stack + frame.rptr] = a1

                        a2 = 0                  // ix = 0 .. 2*rad
                        a4 = mem64[stack + frame.nw]
                        a5 = mem64[stack + frame.r2]
                        while a2 <=u a3 do
                            t0 := ccx
                            t0 += a2
                            t0 -= rad           // x = ccx + ix - rad
                            if t0 <u a4 then
                                t1 := a2
                                t1 -= rad
                                t1 *= t1        // dx*dx
                                a0 = mem64[stack + frame.dy2]
                                t1 += a0
                                if t1 <=u a5 then
                                    a0 = mem64[stack + frame.rptr]
                                    t0 <<= 2
                                    t0 += a0
                                    a0 = mem64[stack + frame.ir2]
                                    if t1 >u a0 then
                                        mem32[t0] = rcol:32
                                    else
                                        mem32[t0] = fcol:32
                                    end
                                end
                            end
                            a2 += 1
                        end
                    end
                    a0 = mem64[stack + frame.iy]
                    a0 += 1
                    mem64[stack + frame.iy] = a0
                    a3 = mem64[stack + frame.diam]
                end
            .done:
            end
            ret
        end

    // render_titlebar(arg0=buf_va, arg1=tb_px)
    // Draws 32pt brushed metallic/dark CSD titlebar, 1px hairline, 3 traffic lights, and scale-badge bar.
    align 4
    render_titlebar:
        do
            let bva @ abi.s0, tb @ abi.s1, nw @ abi.s2, rstr @ abi.s3, step @ abi.s4, yy @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rt: u64, gt: u64, bt: u64, rd: u64, gd: u64, bd: u64, hair: u64, scq: u64, foc: u64, rad: u64, cx2: u64, bar_w: u64, bar_h: u64, bar_x: u64, bar_y: u64), align 16
                bva := a0
                tb := a1
                if tb == 0 then
                    goto .done
                end
                addr @t0, nat_w
                nw = mem64[t0]
                addr @t0, row_stride
                rstr = mem64[t0]
                addr @t0, scale_q16
                t1 = mem64[t0]
                mem64[stack + frame.scq] = t1
                addr @t0, cur_focused
                t1 = mem64[t0]
                mem64[stack + frame.foc] = t1

                // Select theme/focus metallic gradient endpoints (top >= bottom on all channels)
                addr @t0, cur_theme
                t1 = mem64[t0]
                t0 = mem64[stack + frame.foc]
                if t1 == wmsg.THEME_DARK then
                    if t0 ~= 0 then
                        a0 = 64
                        a1 = 66
                        a2 = 72
                        a3 = 24                 // 64 -> 40
                        a4 = 24                 // 66 -> 42
                        a5 = 24                 // 72 -> 48
                    else
                        a0 = 50
                        a1 = 52
                        a2 = 56
                        a3 = 12                 // 50 -> 38
                        a4 = 12                 // 52 -> 40
                        a5 = 12                 // 56 -> 44
                    end
                    movi @t0, 0xFF1E2026
                else
                    if t0 ~= 0 then
                        a0 = 238
                        a1 = 238
                        a2 = 242
                        a3 = 30                 // 238 -> 208
                        a4 = 28                 // 238 -> 210
                        a5 = 26                 // 242 -> 216
                    else
                        a0 = 244
                        a1 = 244
                        a2 = 247
                        a3 = 16                 // 244 -> 228
                        a4 = 14                 // 244 -> 230
                        a5 = 13                 // 247 -> 234
                    end
                    movi @t0, 0xFFB4B8C0
                end
                mem64[stack + frame.rt] = a0
                mem64[stack + frame.gt] = a1
                mem64[stack + frame.bt] = a2
                mem64[stack + frame.rd] = a3
                mem64[stack + frame.gd] = a4
                mem64[stack + frame.bd] = a5
                mem64[stack + frame.hair] = t0

                // step_q16 = (255 << 16) / tb
                movi @a0, 255 << 16
                a1 := tb
                invoke udiv_u32
                step := r0

                yy = 0
                while yy <u tb do
                    t0 := tb
                    t0 -= 1
                    if yy == t0 then
                        a3 = mem64[stack + frame.hair]
                    else
                        a0 := yy
                        a0 *= step
                        a0 >>= 16               // t in [0..255]

                        t0 = mem64[stack + frame.rd]
                        t0 *= a0
                        t0 >>= 8
                        a1 = mem64[stack + frame.rt]
                        a1 -= t0                // R

                        t0 = mem64[stack + frame.gd]
                        t0 *= a0
                        t0 >>= 8
                        a2 = mem64[stack + frame.gt]
                        a2 -= t0                // G

                        t0 = mem64[stack + frame.bd]
                        t0 *= a0
                        t0 >>= 8
                        a4 = mem64[stack + frame.bt]
                        a4 -= t0                // B

                        movi @a3, 0xFF000000
                        a1 <<= 16
                        a2 <<= 8
                        a3 |= a1
                        a3 |= a2
                        a3 |= a4
                    end

                    a4 := yy
                    a4 *= rstr
                    a4 += bva
                    t0 = 0
                    while t0 <u nw do
                        mem32[a4] = a3:32
                        a4 += 4
                        t0 += 1
                    end
                    yy += 1
                end

                // ---- 3 Custom Circular CSD Controls at (16pt, 16pt), (36pt, 16pt), (56pt, 16pt) ----
                t0 = mem64[stack + frame.scq]
                a2 := tb
                a2 >>= 1                        // ccy = tb / 2
                a3 = 6
                a3 *= t0
                a3 >>= 16
                if a3 <u 4 then
                    a3 = 4
                end
                if a2 >u 2 then
                    t1 := a2
                    t1 -= 1
                    if a3 >u t1 then
                        a3 := t1
                    end
                end
                mem64[stack + frame.rad] = a3

                // Red Close button (16pt)
                t0 = mem64[stack + frame.scq]
                a1 = 16
                a1 *= t0
                a1 >>= 16
                a0 := bva
                a2 := tb
                a2 >>= 1
                a3 = mem64[stack + frame.rad]
                t1 = mem64[stack + frame.foc]
                if t1 ~= 0 then
                    movi @a4, 0xFFFF5F56
                    movi @a5, 0xFFE0443E
                else
                    movi @a4, 0xFFD47670
                    movi @a5, 0xFFB05852
                end
                invoke draw_circle

                // Yellow Minimize button (36pt)
                t0 = mem64[stack + frame.scq]
                a1 = 36
                a1 *= t0
                a1 >>= 16
                a0 := bva
                a2 := tb
                a2 >>= 1
                a3 = mem64[stack + frame.rad]
                t1 = mem64[stack + frame.foc]
                if t1 ~= 0 then
                    movi @a4, 0xFFFFBD2E
                    movi @a5, 0xFFDEA123
                else
                    movi @a4, 0xFFD8AE58
                    movi @a5, 0xFFB48C3C
                end
                invoke draw_circle

                // Green Zoom button (56pt)
                t0 = mem64[stack + frame.scq]
                a1 = 56
                a1 *= t0
                a1 >>= 16
                mem64[stack + frame.cx2] = a1
                a0 := bva
                a2 := tb
                a2 >>= 1
                a3 = mem64[stack + frame.rad]
                t1 = mem64[stack + frame.foc]
                if t1 ~= 0 then
                    movi @a4, 0xFF27C93F
                    movi @a5, 0xFF1AAB29
                else
                    movi @a4, 0xFF56B464
                    movi @a5, 0xFF3E904A
                end
                invoke draw_circle

                // ---- Scale-Badge Indicator Bar (titlebar right, length proportional to scale_q16) ----
                t0 = mem64[stack + frame.scq]
                a0 = 36
                a0 *= t0
                a0 >>= 16                       // bar_w = 36pt * scale (1x=36px, 2x=72px, 3x=108px)
                if a0 <u 12 then
                    a0 = 12
                end
                a1 = 12
                a1 *= t0
                a1 >>= 16                       // right padding
                if a1 <u 6 then
                    a1 = 6
                end
                t1 = mem64[stack + frame.cx2]
                a2 = mem64[stack + frame.rad]
                t1 += a2
                t1 += a1
                t1 += 20
                if nw <=u t1 then
                    goto .done
                end
                t0 := nw
                t0 -= t1                        // max_bar_w
                if a0 >u t0 then
                    a0 := t0
                end
                mem64[stack + frame.bar_w] = a0

                t0 = mem64[stack + frame.scq]
                a2 = 10
                a2 *= t0
                a2 >>= 16                       // bar_h
                if a2 <u 6 then
                    a2 = 6
                end
                if tb >u 10 then
                    t0 := tb
                    t0 -= 6
                    if a2 >u t0 then
                        a2 := t0
                    end
                else
                    a2 := tb
                    a2 >>= 1
                end
                mem64[stack + frame.bar_h] = a2

                t0 := nw
                t1 = mem64[stack + frame.bar_w]
                t0 -= t1
                t0 -= a1
                mem64[stack + frame.bar_x] = t0
                t0 := tb
                t0 -= a2
                t0 >>= 1
                mem64[stack + frame.bar_y] = t0

                // Outer frame + bright Retina cyan-blue body + crisp 1px specular top edge
                a0 := bva
                a1 = mem64[stack + frame.bar_x]
                a2 = mem64[stack + frame.bar_y]
                a3 = mem64[stack + frame.bar_w]
                a4 = mem64[stack + frame.bar_h]
                movi @a5, 0xFF0055B8
                invoke draw_fill_rect

                t0 = mem64[stack + frame.bar_w]
                t1 = mem64[stack + frame.bar_h]
                if t0 >u 2 then
                    if t1 >u 2 then
                        a0 := bva
                        a1 = mem64[stack + frame.bar_x]
                        a1 += 1
                        a2 = mem64[stack + frame.bar_y]
                        a2 += 1
                        a3 = mem64[stack + frame.bar_w]
                        a3 -= 2
                        a4 = mem64[stack + frame.bar_h]
                        a4 -= 2
                        movi @a5, 0xFF0A84FF
                        invoke draw_fill_rect

                        a0 := bva
                        a1 = mem64[stack + frame.bar_x]
                        a1 += 1
                        a2 = mem64[stack + frame.bar_y]
                        a2 += 1
                        a3 = mem64[stack + frame.bar_w]
                        a3 -= 2
                        a4 = 1
                        movi @a5, 0xFF64D2FF
                        invoke draw_fill_rect

                        // 1px white scale tick every 36 physical px so 1x / 2x / 3x segments are immediately visible
                        yy = 36
                        t1 = mem64[stack + frame.bar_w]
                        while yy <u t1 do
                            t0 := yy
                            t0 += 1
                            if t0 <u t1 then
                                a0 := bva
                                a1 = mem64[stack + frame.bar_x]
                                a1 += yy
                                a2 = mem64[stack + frame.bar_y]
                                a2 += 1
                                a3 = 1
                                a4 = mem64[stack + frame.bar_h]
                                a4 -= 2
                                movi @a5, 0xFFE6F4FF
                                invoke draw_fill_rect
                            end
                            yy += 36
                            t1 = mem64[stack + frame.bar_w]
                        end
                    end
                end
            .done:
            end
            ret
        end

    // render_body(arg0=buf_va, arg1=tb_px)
    // Renders smooth diagonal RGB gradient + crisp 1-physical-pixel 24pt Retina hairline grid (zero div/mul in inner loop!).
    align 4
    render_body:
        do
            let rptr @ abi.s0, xrem @ abi.s1, dxq @ abi.s2, xacc @ abi.s3, gxc @ abi.s4, gstep @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bva: u64, nw: u64, nh: u64, rstr: u64, cur_y: u64, dyq: u64, yacc: u64, gyc: u64, thm: u64), align 16
                mem64[stack + frame.bva] = a0
                mem64[stack + frame.cur_y] = a1

                addr @t0, nat_w
                t1 = mem64[t0]
                mem64[stack + frame.nw] = t1
                addr @t0, nat_h
                t0 = mem64[t0]
                mem64[stack + frame.nh] = t0
                if t1 == 0 then
                    goto .done
                end
                if a1 >=u t0 then
                    goto .done
                end
                addr @t0, row_stride
                t1 = mem64[t0]
                mem64[stack + frame.rstr] = t1
                addr @t0, cur_theme
                t1 = mem64[t0]
                mem64[stack + frame.thm] = t1

                // Precompute dx_q16 = (255<<16)/nat_w and dy_q16 = (255<<16)/body_h ONCE per frame
                movi @a0, 255 << 16
                a1 = mem64[stack + frame.nw]
                invoke udiv_u32
                dxq := r0

                movi @a0, 255 << 16
                a1 = mem64[stack + frame.nh]
                t0 = mem64[stack + frame.cur_y]
                a1 -= t0
                invoke udiv_u32
                mem64[stack + frame.dyq] = r0

                // 24pt Retina grid pitch in exact physical pixels (clamped >= 8)
                addr @t0, scale_q16
                gstep = mem64[t0]
                t1 = 24
                gstep *= t1
                gstep >>= 16
                if gstep <u 8 then
                    gstep = 8
                end

                t0 = 0
                mem64[stack + frame.yacc] = t0
                mem64[stack + frame.gyc] = t0

                // Starting row pointer = bva + tb_px * row_stride
                rptr = mem64[stack + frame.cur_y]
                t0 = mem64[stack + frame.rstr]
                rptr *= t0
                t0 = mem64[stack + frame.bva]
                rptr += t0

                t0 = mem64[stack + frame.cur_y]
                t1 = mem64[stack + frame.nh]
                while t0 <u t1 do
                    a0 = mem64[stack + frame.yacc]
                    a0 >>= 16                   // gy in [0..255]
                    t0 = mem64[stack + frame.gyc]
                    if t0 == 0 then
                        a1 = 1                  // horizontal 1px hairline row
                    else
                        a1 = 0
                    end
                    a2 = mem64[stack + frame.thm]
                    xrem = mem64[stack + frame.nw]
                    xacc = 0
                    gxc = 0

                    while xrem ~= 0 do
                        t0 := xacc
                        t0 >>= 16               // gx in [0..255]
                        if a2 == wmsg.THEME_DARK then
                            // Rich dark diagonal twilight gradient (R: 16..143, G: 20..83, B: 40..199)
                            a3 := t0
                            a3 >>= 1
                            a3 += 16

                            a4 = 255
                            a4 -= t0
                            a4 += a0
                            a4 >>= 3
                            a4 += 20

                            a5 := a0
                            a5 >>= 1
                            t1 := a0
                            t1 >>= 3
                            a5 += t1
                            a5 += 40
                        else
                            // Rich light diagonal RGB gradient (R: 32..223, G: 48..175, B: 96..255)
                            a3 := t0
                            t1 := t0
                            t1 <<= 1
                            a3 += t1
                            a3 >>= 2
                            a3 += 32

                            a4 = 255
                            a4 -= t0
                            a4 += a0
                            a4 >>= 2
                            a4 += 48

                            a5 := a0
                            a5 >>= 1
                            t1 := a0
                            t1 >>= 3
                            a5 += t1
                            a5 += 96
                        end

                        // Crisp 1-physical-pixel Retina hairline grid (every 24pt)
                        t1 := a1
                        if gxc == 0 then
                            t1 = 1
                        end
                        if t1 ~= 0 then
                            if a2 == wmsg.THEME_DARK then
                                a3 += 180
                                a3 >>= 1
                                a4 += 210
                                a4 >>= 1
                                a5 += 255
                                a5 >>= 1
                            else
                                a3 += 255
                                a3 >>= 1
                                a4 += 255
                                a4 >>= 1
                                a5 += 255
                                a5 >>= 1
                            end
                        end

                        movi @t0, 0xFF000000
                        a3 <<= 16
                        a4 <<= 8
                        t0 |= a3
                        t0 |= a4
                        t0 |= a5
                        mem32[rptr] = t0:32

                        rptr += 4
                        xacc += dxq
                        gxc += 1
                        if gxc == gstep then
                            gxc = 0
                        end
                        xrem -= 1
                    end

                    t0 = mem64[stack + frame.yacc]
                    t1 = mem64[stack + frame.dyq]
                    t0 += t1
                    mem64[stack + frame.yacc] = t0
                    t0 = mem64[stack + frame.gyc]
                    t0 += 1
                    if t0 == gstep then
                        t0 = 0
                    end
                    mem64[stack + frame.gyc] = t0
                    t0 = mem64[stack + frame.cur_y]
                    t0 += 1
                    mem64[stack + frame.cur_y] = t0
                    t1 = mem64[stack + frame.nh]
                end
            .done:
            end
            ret
        end

    // render_resize_grip(arg0=buf_va, arg1=tb_px)
    // Draws a crisp 3-line diagonal resize grip in the bottom-right corner.
    align 4
    render_resize_grip:
        do
            let bva @ abi.s0, tb @ abi.s1, nw @ abi.s2, nh @ abi.s3, rstr @ abi.s4, li @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(mrg: u64, scq: u64), align 16
                bva := a0
                tb := a1
                addr @t0, nat_w
                nw = mem64[t0]
                addr @t0, nat_h
                nh = mem64[t0]
                addr @t0, row_stride
                rstr = mem64[t0]
                addr @t0, scale_q16
                t1 = mem64[t0]
                mem64[stack + frame.scq] = t1

                a0 = 3
                a0 *= t1
                a0 >>= 16
                if a0 <u 2 then
                    a0 = 2
                end
                mem64[stack + frame.mrg] = a0

                li = 0
                while li <u 3 do
                    // len = ((4 + li * 4) * scale_q16) >> 16
                    a0 := li
                    a0 <<= 2
                    a0 += 4
                    t0 = mem64[stack + frame.scq]
                    a0 *= t0
                    a0 >>= 16
                    if a0 <u 3 then
                        a0 = 3
                    end
                    a1 = 0                      // k = 0 .. len
                    while a1 <=u a0 do
                        // px = nw - 1 - mrg - k; py = nh - 1 - mrg - (len - k)
                        t1 = mem64[stack + frame.mrg]
                        a2 := nw
                        a2 -= 1
                        a2 -= t1
                        a2 -= a1
                        a3 := nh
                        a3 -= 1
                        a3 -= t1
                        t0 := a0
                        t0 -= a1
                        a3 -= t0
                        if a2 <u nw then
                            if a3 >=u tb then
                                if a3 <u nh then
                                    a4 := a3
                                    a4 *= rstr
                                    a4 += bva
                                    t0 := a2
                                    t0 <<= 2
                                    movi @t1, 0xFFE8EEF8
                                    mem32[a4 + t0] = t1:32
                                    a5 := a2
                                    a5 += 1
                                    if a5 <u nw then
                                        t0 := a5
                                        t0 <<= 2
                                        movi @t1, 0xFF1E222B
                                        mem32[a4 + t0] = t1:32
                                    end
                                end
                            end
                        end
                        a1 += 1
                    end
                    li += 1
                end
            end
            ret
        end

    // render_marker(arg0=buf_va, arg1=tb_px)
    // If marker_on != 0, draws a contrasting gold/black square + white/dark crosshair at (marker_x_pt, marker_y_pt).
    align 4
    render_marker:
        do
            let bva @ abi.s0, tb @ abi.s1, mx @ abi.s2, my @ abi.s3, arm @ abi.s4, boxr @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(nw: u64, nh: u64, rstr: u64, lim: u64), align 16
                bva := a0
                tb := a1

                addr @t0, marker_on
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, nat_w
                t1 = mem64[t0]
                mem64[stack + frame.nw] = t1
                addr @t0, nat_h
                t1 = mem64[t0]
                mem64[stack + frame.nh] = t1
                addr @t0, row_stride
                t1 = mem64[t0]
                mem64[stack + frame.rstr] = t1

                addr @t0, scale_q16
                a0 = mem64[t0]
                addr @t0, marker_x_pt
                mx = mem64[t0]
                mx *= a0
                mx >>= 16
                addr @t0, marker_y_pt
                my = mem64[t0]
                my *= a0
                my >>= 16

                arm = 10
                arm *= a0
                arm >>= 16
                if arm <u 6 then
                    arm = 6
                end
                boxr = 4
                boxr *= a0
                boxr >>= 16
                if boxr <u 3 then
                    boxr = 3
                end

                // Horizontal crosshair arm (1px white at my + 1px dark shadow at my+1)
                a0 = 0
                a1 := arm
                a1 <<= 1
                while a0 <=u a1 do
                    a2 := mx
                    a2 += a0
                    a2 -= arm
                    t0 = mem64[stack + frame.nw]
                    if a2 <u t0 then
                        t0 = mem64[stack + frame.nh]
                        if my >=u tb then
                            if my <u t0 then
                                t1 = mem64[stack + frame.rstr]
                                a3 := my
                                a3 *= t1
                                a3 += bva
                                t0 := a2
                                t0 <<= 2
                                movi @t1, 0xFFFFFFFF
                                mem32[a3 + t0] = t1:32
                            end
                        end
                        a4 := my
                        a4 += 1
                        t0 = mem64[stack + frame.nh]
                        if a4 >=u tb then
                            if a4 <u t0 then
                                t1 = mem64[stack + frame.rstr]
                                a3 := a4
                                a3 *= t1
                                a3 += bva
                                t0 := a2
                                t0 <<= 2
                                movi @t1, 0xFF101010
                                mem32[a3 + t0] = t1:32
                            end
                        end
                    end
                    a0 += 1
                end

                // Vertical crosshair arm (1px white at mx + 1px dark shadow at mx+1)
                a0 = 0
                a1 := arm
                a1 <<= 1
                while a0 <=u a1 do
                    a2 := my
                    a2 += a0
                    a2 -= arm
                    t0 = mem64[stack + frame.nh]
                    if a2 >=u tb then
                        if a2 <u t0 then
                            t1 = mem64[stack + frame.rstr]
                            a3 := a2
                            a3 *= t1
                            a3 += bva
                            t0 = mem64[stack + frame.nw]
                            if mx <u t0 then
                                t0 := mx
                                t0 <<= 2
                                movi @t1, 0xFFFFFFFF
                                mem32[a3 + t0] = t1:32
                            end
                            a4 := mx
                            a4 += 1
                            t0 = mem64[stack + frame.nw]
                            if a4 <u t0 then
                                t0 := a4
                                t0 <<= 2
                                movi @t1, 0xFF101010
                                mem32[a3 + t0] = t1:32
                            end
                        end
                    end
                    a0 += 1
                end

                // Center contrasting square: 1px dark outline + bright yellow-gold interior
                a0 := boxr
                a0 <<= 1
                mem64[stack + frame.lim] = a0
                a1 = 0                          // iy = 0 .. 2*boxr
                a5 = mem64[stack + frame.lim]
                while a1 <=u a5 do
                    a2 := my
                    a2 += a1
                    a2 -= boxr
                    t0 = mem64[stack + frame.nh]
                    if a2 >=u tb then
                        if a2 <u t0 then
                            t1 = mem64[stack + frame.rstr]
                            a3 := a2
                            a3 *= t1
                            a3 += bva
                            a4 = 0              // ix = 0 .. 2*boxr
                            while a4 <=u a5 do
                                t0 := mx
                                t0 += a4
                                t0 -= boxr
                                t1 = mem64[stack + frame.nw]
                                if t0 <u t1 then
                                    t0 <<= 2
                                    if a1 == 0 then
                                        movi @t1, 0xFF101010
                                    elseif a1 == a5 then
                                        movi @t1, 0xFF101010
                                    elseif a4 == 0 then
                                        movi @t1, 0xFF101010
                                    elseif a4 == a5 then
                                        movi @t1, 0xFF101010
                                    else
                                        movi @t1, 0xFFFFE600
                                    end
                                    mem32[a3 + t0] = t1:32
                                end
                                a4 += 1
                            end
                        end
                    end
                    a1 += 1
                    a5 = mem64[stack + frame.lim]
                end
            .done:
            end
            ret
        end

    // render_scene(arg0=buf_va) — paints complete native-resolution CSD frame into buf_va.
    align 4
    render_scene:
        do
            let bva @ abi.s0, tb @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                bva := a0
                if bva == 0 then
                    goto .done
                end
                addr @t0, nat_w
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, nat_h
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

                // Compute 32pt CSD titlebar height in physical px, clamped to [20 .. nat_h / 2]
                addr @t0, scale_q16
                tb = mem64[t0]
                tb <<= 5                        // 32 * scale_q16
                tb >>= 16
                if tb <u 20 then
                    tb = 20
                end
                t1 >>= 1                        // nat_h / 2
                if tb >u t1 then
                    tb := t1
                end

                a0 := bva
                a1 := tb
                invoke render_titlebar

                a0 := bva
                a1 := tb
                invoke render_body

                a0 := bva
                a1 := tb
                invoke render_resize_grip

                a0 := bva
                a1 := tb
                invoke render_marker
            .done:
            end
            ret
        end

    // present_full(arg0=cfg_serial) — flips to alternate slot, redraws full scene, presents full-surface damage.
    align 4
    present_full:
        do
            let cser @ abi.s0, slot @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                cser := a0
                addr @t0, vmo_va
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, cur_slot
                slot = mem64[t0]
                slot ^= 1
                mem64[t0] = slot

                a0 := t1
                if slot ~= 0 then
                    addr @t0, slot_stride
                    t1 = mem64[t0]
                    a0 += t1
                end
                invoke render_scene

                addr @t0, frame_seq
                a2 = mem64[t0]
                a2 += 1
                mem64[t0] = a2

                movi @a0, win.H_APP_WINDOW
                a1 := slot
                a3 := cser
                a4 = 0
                a5 = 0
                invoke win.win_show_pixels
            .done:
            end
            ret
        end

    // handle_config_ev() — processes 48B WinConfigEv (READY / RESIZED / SCALE / THEME).
    // Reallocates 2-slot backing pool when (native_w, native_h) changed; unmaps & closes old VMO ONLY AFTER presenting new pool!
    align 4
    handle_config_ev:
        do
            let nw @ abi.s0, nh @ abi.s1, cser @ abi.s2, new_h @ abi.s3, new_va @ abi.s4, sstr @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(old_h: u64, old_va: u64, old_len: u64, stride: u64, total: u64, px_req: u8[wmsg.WinPixelsReq.SIZE]), align 16
                addr @t0, rx_buf
                cser:32 = mem32[t0 + wmsg.WinMsgHeader.serial]
                a0:32 = mem32[t0 + wmsg.WinConfigEv.width]
                a1:32 = mem32[t0 + wmsg.WinConfigEv.height]
                a2:32 = mem32[t0 + wmsg.WinConfigEv.theme]
                a3:32 = mem32[t0 + wmsg.WinConfigEv.focused]
                a4:32 = mem32[t0 + wmsg.WinConfigEv.scale_q16]
                nw:32 = mem32[t0 + wmsg.WinConfigEv.native_w]
                nh:32 = mem32[t0 + wmsg.WinConfigEv.native_h]
                a5:32 = mem32[t0 + wmsg.WinConfigEv.win_flags]

                if a0 == 0 then
                    movi @a0, 420
                end
                if a1 == 0 then
                    movi @a1, 280
                end
                if nw == 0 then
                    nw := a0
                    nh := a1
                    movi @a4, 65536
                elseif nh == 0 then
                    nw := a0
                    nh := a1
                    movi @a4, 65536
                end
                if a4 == 0 then
                    movi @a4, 65536
                end
                movi @t1, 4096
                if nw >u t1 then
                    nw := t1
                end
                if nh >u t1 then
                    nh := t1
                end

                addr @t1, log_w
                mem64[t1] = a0
                addr @t1, log_h
                mem64[t1] = a1
                addr @t1, cur_theme
                mem64[t1] = a2
                addr @t1, cur_focused
                mem64[t1] = a3
                addr @t1, scale_q16
                mem64[t1] = a4
                addr @t1, cur_flags
                mem64[t1] = a5

                // Determine whether we must allocate a fresh 2-slot VMO pool
                a0 = 0
                addr @t1, vmo_va
                t0 = mem64[t1]
                if t0 == 0 then
                    a0 = 1
                else
                    addr @t1, nat_w
                    t0 = mem64[t1]
                    if nw ~= t0 then
                        a0 = 1
                    end
                    addr @t1, nat_h
                    t0 = mem64[t1]
                    if nh ~= t0 then
                        a0 = 1
                    end
                end

                if a0 == 0 then
                    // Same backing dimensions (e.g. WIN_MSG_THEME): flip alternate slot, redraw, present
                    a0 := cser
                    invoke present_full
                    goto .done
                end

                // Save previous VMO so we only release it AFTER the new pool is presented!
                addr @t1, vmo_h
                t0 = mem64[t1]
                mem64[stack + frame.old_h] = t0
                addr @t1, vmo_va
                t0 = mem64[t1]
                mem64[stack + frame.old_va] = t0
                addr @t1, vmo_len
                t0 = mem64[t1]
                mem64[stack + frame.old_len] = t0

                // stride = nw * 4; slot_stride = page_align(stride * nh); total_bytes = slot_stride * 2
                t0 := nw
                t0 <<= 2
                mem64[stack + frame.stride] = t0
                sstr := t0
                sstr *= nh
                movi @t1, 4095
                sstr += t1
                sstr >>= 12
                sstr <<= 12
                t0 := sstr
                t0 <<= 1
                mem64[stack + frame.total] = t0

                // 1. Allocate fresh 2-slot writable VmObj
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                new_h := r0

                // 2. Map writable into self VmSpace
                movi @a0, H_SLOT_SELF_SPACE
                a1 = 0
                a2 := new_h
                a3 = 0
                a4 = mem64[stack + frame.total]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := new_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .done
                end
                new_va := r0

                // 3. Commit new pool metadata & increment pool_gen
                addr @t1, nat_w
                mem64[t1] = nw
                addr @t1, nat_h
                mem64[t1] = nh
                addr @t1, row_stride
                t0 = mem64[stack + frame.stride]
                mem64[t1] = t0
                addr @t1, slot_stride
                mem64[t1] = sstr
                addr @t1, vmo_h
                mem64[t1] = new_h
                addr @t1, vmo_va
                mem64[t1] = new_va
                addr @t1, vmo_len
                t0 = mem64[stack + frame.total]
                mem64[t1] = t0
                addr @t1, cur_slot
                t0 = 0
                mem64[t1] = t0
                addr @t1, pool_gen
                t0 = mem64[t1]
                t0 += 1
                mem64[t1] = t0

                // 4. Fill 48-byte WinPixelsReq & attach via WIN_MSG_USE_PIXELS (compositor receives RO grant)
                addr_stack @a2, frame.px_req
                a0 = 0
                t1 = 0
                while a0 <u wmsg.WinPixelsReq.SIZE do
                    mem64[a2 + a0] = t1
                    a0 += 8
                end
                mem32[a2 + wmsg.WinMsgHeader.serial] = t0:32
                mem32[a2 + wmsg.WinPixelsReq.width] = nw:32
                mem32[a2 + wmsg.WinPixelsReq.height] = nh:32
                t1 = mem64[stack + frame.stride]
                mem32[a2 + wmsg.WinPixelsReq.stride_bytes] = t1:32
                t1 = 2
                mem32[a2 + wmsg.WinPixelsReq.buffers] = t1:32
                mem64[a2 + wmsg.WinPixelsReq.slot_stride] = sstr
                t1 = wmsg.PIX_FMT_XRGB8888
                mem32[a2 + wmsg.WinPixelsReq.pixel_format] = t1:32
                mem32[a2 + wmsg.WinPixelsReq.pool_gen] = t0:32

                movi @a0, win.H_APP_WINDOW
                a1 := new_h
                invoke win.win_use_pixels

                // 5. Render full native scene into slot 0 & present with config_serial atomic ack
                a0 := new_va
                invoke render_scene

                addr @t1, frame_seq
                a2 = mem64[t1]
                a2 += 1
                mem64[t1] = a2

                movi @a0, win.H_APP_WINDOW
                a1 = 0
                a3 := cser
                a4 = 0
                a5 = 0
                invoke win.win_show_pixels

                // 6. ONLY AFTER presenting the new pool, unmap & close any previous VMO!
                a2 = mem64[stack + frame.old_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SLOT_SELF_SPACE
                    a3 = mem64[stack + frame.old_len]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.old_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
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

    // handle_canvas_click(arg0=lx, arg1=ly)
    // Records marker at (lx, ly), redraws alternate slot, and submits a tight inline partial WinRectU32 damage rect.
    align 4
    handle_canvas_click:
        do
            let lx @ abi.s0, ly @ abi.s1, slot @ abi.s2, pad @ abi.s3, nw @ abi.s4, nh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(min_x: u64, min_y: u64, max_x: u64, max_y: u64, dmg: u8[wmsg.WinRectU32.SIZE]), align 16
                lx := a0
                ly := a1

                // Preserve previous marker state for unioned damage rect
                addr @t0, marker_on
                t1 = mem64[t0]
                addr @a0, prev_marker_on
                mem64[a0] = t1
                addr @t0, marker_x_pt
                t1 = mem64[t0]
                addr @a0, prev_marker_x
                mem64[a0] = t1
                addr @t0, marker_y_pt
                t1 = mem64[t0]
                addr @a0, prev_marker_y
                mem64[a0] = t1

                // Record new marker
                addr @t0, marker_x_pt
                mem64[t0] = lx
                addr @t0, marker_y_pt
                mem64[t0] = ly
                addr @t0, marker_on
                t1 = 1
                mem64[t0] = t1

                addr @t0, vmo_va
                a0 = mem64[t0]
                if a0 == 0 then
                    goto .done
                end
                addr @t0, nat_w
                nw = mem64[t0]
                addr @t0, nat_h
                nh = mem64[t0]
                if nw == 0 then
                    goto .done
                end
                if nh == 0 then
                    goto .done
                end

                // Flip to alternate slot & paint full consistent scene
                addr @t0, cur_slot
                slot = mem64[t0]
                slot ^= 1
                mem64[t0] = slot
                if slot ~= 0 then
                    addr @t0, slot_stride
                    t1 = mem64[t0]
                    a0 += t1
                end
                invoke render_scene

                // Compute physical pixel damage rect covering new marker (unioned with old marker if any)
                addr @t0, scale_q16
                a0 = mem64[t0]
                pad = 10
                pad *= a0
                pad >>= 16
                if pad <u 6 then
                    pad = 6
                end
                pad += 2                        // crosshair arm + 1px shadow + 1px margin

                // New marker center in physical pixels
                a1 := lx
                a1 *= a0
                a1 >>= 16
                a2 := ly
                a2 *= a0
                a2 >>= 16

                if a1 >u pad then
                    t0 := a1
                    t0 -= pad
                else
                    t0 = 0
                end
                mem64[stack + frame.min_x] = t0
                if a2 >u pad then
                    t0 := a2
                    t0 -= pad
                else
                    t0 = 0
                end
                mem64[stack + frame.min_y] = t0

                t0 := a1
                t0 += pad
                t0 += 1
                if t0 >u nw then
                    t0 := nw
                end
                mem64[stack + frame.max_x] = t0
                t0 := a2
                t0 += pad
                t0 += 1
                if t0 >u nh then
                    t0 := nh
                end
                mem64[stack + frame.max_y] = t0

                // Union with previous marker rect so stale marker pixels in the prior slot are also damaged
                addr @t0, prev_marker_on
                t1 = mem64[t0]
                if t1 ~= 0 then
                    addr @t0, scale_q16
                    a0 = mem64[t0]
                    addr @t0, prev_marker_x
                    a1 = mem64[t0]
                    a1 *= a0
                    a1 >>= 16
                    addr @t0, prev_marker_y
                    a2 = mem64[t0]
                    a2 *= a0
                    a2 >>= 16

                    if a1 >u pad then
                        t0 := a1
                        t0 -= pad
                    else
                        t0 = 0
                    end
                    t1 = mem64[stack + frame.min_x]
                    if t0 <u t1 then
                        mem64[stack + frame.min_x] = t0
                    end
                    if a2 >u pad then
                        t0 := a2
                        t0 -= pad
                    else
                        t0 = 0
                    end
                    t1 = mem64[stack + frame.min_y]
                    if t0 <u t1 then
                        mem64[stack + frame.min_y] = t0
                    end

                    t0 := a1
                    t0 += pad
                    t0 += 1
                    if t0 >u nw then
                        t0 := nw
                    end
                    t1 = mem64[stack + frame.max_x]
                    if t0 >u t1 then
                        mem64[stack + frame.max_x] = t0
                    end
                    t0 := a2
                    t0 += pad
                    t0 += 1
                    if t0 >u nh then
                        t0 := nh
                    end
                    t1 = mem64[stack + frame.max_y]
                    if t0 >u t1 then
                        mem64[stack + frame.max_y] = t0
                    end
                end

                // Clamp & populate inline WinRectU32
                a0 = mem64[stack + frame.min_x]
                a1 = mem64[stack + frame.min_y]
                a2 = mem64[stack + frame.max_x]
                a3 = mem64[stack + frame.max_y]
                if a0 >=u nw then
                    a0 = 0
                    a2 := nw
                end
                if a1 >=u nh then
                    a1 = 0
                    a3 := nh
                end
                if a2 <=u a0 then
                    a0 = 0
                    a2 := nw
                end
                if a3 <=u a1 then
                    a1 = 0
                    a3 := nh
                end
                a2 -= a0                        // w
                a3 -= a1                        // h

                addr_stack @a4, frame.dmg
                mem32[a4 + wmsg.WinRectU32.x] = a0:32
                mem32[a4 + wmsg.WinRectU32.y] = a1:32
                mem32[a4 + wmsg.WinRectU32.w] = a2:32
                mem32[a4 + wmsg.WinRectU32.h] = a3:32

                addr @t0, frame_seq
                a2 = mem64[t0]
                a2 += 1
                mem64[t0] = a2

                movi @a0, win.H_APP_WINDOW
                a1 := slot
                a3 = 0                          // config_serial = 0 (not a config ack)
                a5 = 1                          // dmg_count = 1 inline WinRectU32
                invoke win.win_show_pixels
            .done:
            end
            ret
        end

    // handle_pointer_ev() -> ret0 = 1 if app should exit, 0 otherwise
    // Handles 40-byte WinPointerEv with portable signed Q24.8 decoding and full CSD hit-testing.
    align 4
    handle_pointer_ev:
        do
            let lx @ abi.s0, ly @ abi.s1, pser @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, rx_buf
                a0:32 = mem32[t0 + wmsg.WinPointerEv.kind]
                a1:32 = mem32[t0 + wmsg.WinPointerEv.btn]
                if a0 ~= wmsg.PTR_EV_DOWN then
                    r0 = 0
                    goto .done
                end
                if a1 ~= 1 then
                    r0 = 0
                    goto .done
                end

                pser:32 = mem32[t0 + wmsg.WinPointerEv.press_serial]
                a0:32 = mem32[t0 + wmsg.WinPointerEv.x_q8]
                invoke q24_8_to_i64
                lx := r0

                addr @t0, rx_buf
                a0:32 = mem32[t0 + wmsg.WinPointerEv.y_q8]
                invoke q24_8_to_i64
                ly := r0

                // Reject negative local coords
                if lx <s 0 then
                    r0 = 0
                    goto .done
                end
                if ly <s 0 then
                    r0 = 0
                    goto .done
                end

                // 1. Custom CSD Traffic-Light Controls (ly in [6..26])
                if ly >=s 6 then
                    if ly <=s 26 then
                        // Close button: lx in [8..24] -> send WIN_MSG_CLOSE and exit cleanly
                        if lx >=s 8 then
                            if lx <=s 24 then
                                movi @a0, win.H_APP_WINDOW
                                a1 = wmsg.WIN_MSG_CLOSE
                                a2 = 0
                                a3 = 0
                                invoke win.win_send_hdr
                                r0 = 1
                                goto .done
                            end
                        end
                        // Minimize button: lx in [28..44] -> WIN_STATE_MINIMIZE
                        if lx >=s 28 then
                            if lx <=s 44 then
                                movi @a0, win.H_APP_WINDOW
                                a1 = wmsg.WIN_STATE_MINIMIZE
                                invoke win.win_set_state
                                r0 = 0
                                goto .done
                            end
                        end
                        // Zoom button: lx in [48..64] -> toggle WIN_STATE_ZOOM / WIN_STATE_RESTORE
                        if lx >=s 48 then
                            if lx <=s 64 then
                                addr @t0, cur_flags
                                t1 = mem64[t0]
                                t1 &= wmsg.WIN_F_ZOOMED
                                movi @a0, win.H_APP_WINDOW
                                if t1 ~= 0 then
                                    a1 = wmsg.WIN_STATE_RESTORE
                                else
                                    a1 = wmsg.WIN_STATE_ZOOM
                                end
                                invoke win.win_set_state
                                r0 = 0
                                goto .done
                            end
                        end
                    end
                end

                // 2. Left Resize Border (lx < 8)
                if lx <s 8 then
                    movi @a0, win.H_APP_WINDOW
                    a1 := pser
                    a2 = wmsg.WIN_EDGE_LEFT
                    invoke win.win_start_resize
                    r0 = 0
                    goto .done
                end

                // 3. Bottom-Right Resize Grip (lx >= log_w - 20 and ly >= log_h - 20)
                addr @t0, log_w
                t1 = mem64[t0]
                if t1 >u 20 then
                    t1 -= 20
                else
                    t1 = 0
                end
                if lx >=s t1 then
                    addr @t0, log_h
                    t1 = mem64[t0]
                    if t1 >u 20 then
                        t1 -= 20
                    else
                        t1 = 0
                    end
                    if ly >=s t1 then
                        movi @a0, win.H_APP_WINDOW
                        a1 := pser
                        a2 = wmsg.WIN_EDGE_RIGHT | wmsg.WIN_EDGE_BOTTOM
                        invoke win.win_start_resize
                        r0 = 0
                        goto .done
                    end
                end

                // 4. Custom CSD Titlebar Move (ly < 32)
                if ly <s 32 then
                    movi @a0, win.H_APP_WINDOW
                    a1 := pser
                    invoke win.win_start_move
                    r0 = 0
                    goto .done
                end

                // 5. Canvas Body Click (ly >= 32, within logical window bounds)
                addr @t0, log_w
                t1 = mem64[t0]
                if lx <s t1 then
                    addr @t0, log_h
                    t1 = mem64[t0]
                    if ly <s t1 then
                        a0 := lx
                        a1 := ly
                        invoke handle_canvas_click
                    end
                end
                r0 = 0
            .done:
            end
            ret
        end

    // handle_input_ev() -> ret0 = 1 if app should exit, 0 otherwise
    // Handles WIN_MSG_INPUT (16B WinMsgHeader + 48B InputEvent): 'q'/ESC exits; 'h' sends bogus serial 0xDEAD.
    align 4
    handle_input_ev:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, rx_buf
                t0 += wmsg.WinMsgHeader.SIZE
                t1 = mem16[t0 + devt.InputEvent.kind]
                if t1 ~= devt.IN_KEY then
                    r0 = 0
                    goto .done
                end
                t1 = mem16[t0 + devt.InputEvent.flags]
                t1 &= devt.KEY_DOWN
                if t1 == 0 then
                    r0 = 0
                    goto .done
                end
                t1:32 = mem32[t0 + devt.InputEvent.code]
                movi @a0, 0xFFFF
                t1 &= a0

                if t1 == HID_KEY_Q then
                    movi @a0, win.H_APP_WINDOW
                    a1 = wmsg.WIN_MSG_CLOSE
                    a2 = 0
                    a3 = 0
                    invoke win.win_send_hdr
                    r0 = 1
                    goto .done
                elseif t1 == HID_KEY_ESC then
                    movi @a0, win.H_APP_WINDOW
                    a1 = wmsg.WIN_MSG_CLOSE
                    a2 = 0
                    a3 = 0
                    invoke win.win_send_hdr
                    r0 = 1
                    goto .done
                elseif t1 == HID_KEY_H then
                    // Intentional bogus press_serial (0xDEAD) so compositor tests verify safe rejection
                    movi @a0, win.H_APP_WINDOW
                    movi @a1, 0xDEAD
                    invoke win.win_start_move
                end
                r0 = 0
            .done:
            end
            ret
        end

    align 4
    _start:
        do
            let blen @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // Initialize sensible defaults before WIN_MSG_READY arrives
            movi @t1, 420
            addr @t0, log_w
            mem64[t0] = t1
            movi @t1, 280
            addr @t0, log_h
            mem64[t0] = t1
            movi @t1, 65536
            addr @t0, scale_q16
            mem64[t0] = t1
            t1 = 1
            addr @t0, cur_focused
            mem64[t0] = t1

            // 1. Open 420x280pt CSD window (min 240x160pt, resizable, closable, AA corner clip)
            movi @a0, win.H_APP_WINDOW
            movi @a1, 420
            movi @a2, 280
            movi @a3, wmsg.WIN_F_RESIZABLE | wmsg.WIN_F_CLOSABLE | wmsg.WIN_F_CORNER_CLIP
            addr @a4, str_title
            movi @a5, (240 << 16) | 160
            invoke win.win_open_csd
            if r0 ~= err.OK then
                goto .exit
            end

            // 2. Create Port & bind H_APP_WINDOW for 0%-CPU event loop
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
            if r1 ~= err.OK then
                goto .exit
            end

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
            a2 = 256
            invoke win.win_recv_event
            if r1 == err.OK then
                blen := r0
                if blen >=u wmsg.WinMsgHeader.SIZE then
                    addr @t0, rx_buf
                    t1 = mem16[t0 + wmsg.WinMsgHeader.kind]
                    if t1 == wmsg.WIN_MSG_PLEASE_CLOSE then
                        goto .exit
                    elseif t1 == wmsg.WIN_MSG_READY then
                        if blen >=u wmsg.WinConfigEv.SIZE then
                            invoke handle_config_ev
                        end
                    elseif t1 == wmsg.WIN_MSG_RESIZED then
                        if blen >=u wmsg.WinConfigEv.SIZE then
                            invoke handle_config_ev
                        end
                    elseif t1 == wmsg.WIN_MSG_SCALE then
                        if blen >=u wmsg.WinConfigEv.SIZE then
                            invoke handle_config_ev
                        end
                    elseif t1 == wmsg.WIN_MSG_THEME then
                        if blen >=u wmsg.WinConfigEv.SIZE then
                            invoke handle_config_ev
                        end
                    elseif t1 == wmsg.WIN_MSG_FOCUS then
                        if blen >=u wmsg.WinConfigEv.SIZE then
                            a0:32 = mem32[t0 + wmsg.WinConfigEv.focused]
                        else
                            a0:32 = mem32[t0 + wmsg.WinMsgHeader.aux]
                        end
                        addr @t1, cur_focused
                        mem64[t1] = a0
                        a0 = 0
                        invoke present_full
                    elseif t1 == wmsg.WIN_MSG_POINTER then
                        if blen >=u wmsg.WinPointerEv.SIZE then
                            invoke handle_pointer_ev
                            if r0 ~= 0 then
                                goto .exit
                            end
                        end
                    elseif t1 == wmsg.WIN_MSG_INPUT then
                        movi @a0, wmsg.WinMsgHeader.SIZE + devt.InputEvent.SIZE
                        if blen >=u a0 then
                            invoke handle_input_ev
                            if r0 ~= 0 then
                                goto .exit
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
