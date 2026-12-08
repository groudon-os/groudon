// user/lib/window.asm — Plain-English Graphical App Client Library (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X
//
// Any graphical app receives ONLY Slot 3 (H_APP_WINDOW = private ChannelEnd to screen.gex).
// Supports BOTH retained draw-list mode (zero pixel VMO needed, auto Light/Dark theme colors!)
// AND shared-memory RO-VMO zero-copy pixel surface mode (2-credit frame pacing).

import "l0/types.asm" as typ
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/window_messages.asm" as wmsg

H_APP_WINDOW = (1 << 16) | 3

region text, exec, align=16

    // win_send_raw(arg0=win_h, arg1=buf_ptr, arg2=len, arg3=opt_ro_vmo_handle_or_0) -> ret0=err
    align 4
    win_send_raw:
        do
            let h @ abi.s0, bptr @ abi.s1, blen @ abi.s2, oh @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(desc: u8[ipc.ChanMsgDesc.SIZE], gr: u8[st.HandleGrant.SIZE]), align 16
                h = a0
                bptr = a1
                blen = a2
                oh = a3

                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = bptr
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = blen:32
                if oh ~= 0 then
                    addr_stack @a0, frame.gr
                    mem64[a0 + st.HandleGrant.src_handle] = oh
                    t1 = 0
                    mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                          // GRANT_DUP (client retains writable VMO; compositor gets RO!)
                    mem32[a0 + st.HandleGrant.flags] = t1:32
                    mem32[a0 + st.HandleGrant.pad] = t1:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    a0 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                else
                    a0 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                end
                a0 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // win_open_ex(arg0=win_h, arg1=w, arg2=h, arg3=flags, arg4=title_sptr, arg5=min_wh) -> ret0=err
    // min_wh = (min_w << 16) | (min_h & 0xFFFF)
    align 4
    win_open_ex:
        do
            let h @ abi.s0, ww @ abi.s1, wh @ abi.s2, flg @ abi.s3, tp @ abi.s4, mwh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(req: u8[wmsg.WinOpenReq.SIZE]), align 16
                h = a0
                ww = a1
                wh = a2
                flg = a3
                tp = a4
                mwh = a5

                addr_stack @t0, frame.req
                a0 = 0
                t1 = 0
                while a0 <u wmsg.WinOpenReq.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = wmsg.WIN_MSG_OPEN
                mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                t1 = wmsg.WinOpenReq.SIZE
                mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                mem32[t0 + wmsg.WinOpenReq.width] = ww:32
                mem32[t0 + wmsg.WinOpenReq.height] = wh:32
                movi @a0, 0xFFFF
                t1 := mwh
                t1 >>= 16
                t1 &= a0
                mem32[t0 + wmsg.WinOpenReq.min_w] = t1:32
                t1 := mwh
                t1 &= a0
                mem32[t0 + wmsg.WinOpenReq.min_h] = t1:32
                mem32[t0 + wmsg.WinOpenReq.win_flags] = flg:32

                // Copy NUL-terminated title (up to 47 bytes)
                a0 = 0
                if tp ~= 0 then
                    a1 := t0
                    a1 += wmsg.WinOpenReq.title
                    while a0 <u 47 do
                        t1 = mem8[tp + a0]
                        if t1 == 0 then
                            break
                        end
                        mem8[a1 + a0] = t1
                        a0 += 1
                    end
                end
                mem32[t0 + wmsg.WinOpenReq.title_len] = a0:32

                a0 := h
                addr_stack @a1, frame.req
                a2 = wmsg.WinOpenReq.SIZE
                a3 = 0
                invoke win_send_raw
            end
            ret
        end

    // win_open(arg0=win_h, arg1=w, arg2=h, arg3=flags, arg4=title_sptr) -> ret0=err
    align 4
    win_open:
        do
            let a5 @ abi.arg5
            frame save abi.lr, align 16
                movi @a5, (220 << 16) | 140
                invoke win_open_ex
            end
            ret
        end

    // win_draw_fill(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=(w<<16)|h, arg4=color) -> ret0=new_pos
    align 4
    win_draw_fill:
        do
            let bptr @ abi.arg0, pos @ abi.arg1, xy @ abi.arg2, wh @ abi.arg3, col @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES - 16
            if pos >u t0 then
                r0 := pos
                ret
            end
            t0 := bptr
            t0 += pos
            t1 = wmsg.DRAW_OP_FILL
            mem8[t0 + 0] = t1
            t1 = 0
            mem8[t0 + 1] = t1
            t1 = 16
            mem16[t0 + 2] = t1
            t1 := xy
            t1 >>= 16
            mem16[t0 + 4] = t1
            mem16[t0 + 6] = xy
            t1 := wh
            t1 >>= 16
            mem16[t0 + 8] = t1
            mem16[t0 + 10] = wh
            mem32[t0 + 12] = col:32
            r0 := pos
            r0 += 16
            ret
        end

    // win_draw_round_rect(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=(w<<16)|h, arg4=radius, arg5=color) -> ret0=new_pos
    align 4
    win_draw_round_rect:
        do
            let bptr @ abi.arg0, pos @ abi.arg1, xy @ abi.arg2, wh @ abi.arg3, rad @ abi.arg4, col @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES - 20
            if pos >u t0 then
                r0 := pos
                ret
            end
            t0 := bptr
            t0 += pos
            t1 = wmsg.DRAW_OP_ROUND_RECT
            mem8[t0 + 0] = t1
            t1 = 0
            mem8[t0 + 1] = t1
            t1 = 20
            mem16[t0 + 2] = t1
            t1 := xy
            t1 >>= 16
            mem16[t0 + 4] = t1
            mem16[t0 + 6] = xy
            t1 := wh
            t1 >>= 16
            mem16[t0 + 8] = t1
            mem16[t0 + 10] = wh
            mem16[t0 + 12] = rad
            t1 = 0
            mem16[t0 + 14] = t1
            mem32[t0 + 16] = col:32
            r0 := pos
            r0 += 20
            ret
        end

    // win_draw_circle(arg0=buf, arg1=pos, arg2=(cx<<16)|cy, arg3=radius, arg4=color) -> ret0=new_pos
    align 4
    win_draw_circle:
        do
            let bptr @ abi.arg0, pos @ abi.arg1, xy @ abi.arg2, rad @ abi.arg3, col @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES - 16
            if pos >u t0 then
                r0 := pos
                ret
            end
            t0 := bptr
            t0 += pos
            t1 = wmsg.DRAW_OP_CIRCLE
            mem8[t0 + 0] = t1
            t1 = 0
            mem8[t0 + 1] = t1
            t1 = 16
            mem16[t0 + 2] = t1
            t1 := xy
            t1 >>= 16
            mem16[t0 + 4] = t1
            mem16[t0 + 6] = xy
            mem16[t0 + 8] = rad
            t1 = 0
            mem16[t0 + 10] = t1
            mem32[t0 + 12] = col:32
            r0 := pos
            r0 += 16
            ret
        end

    // win_draw_icon(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=size_px, arg4=icon_id) -> ret0=new_pos
    // Apps consume canonical u32 icon IDs; compositor renders native vector icon in active theme & scale!
    align 4
    win_draw_icon:
        do
            let bptr @ abi.arg0, pos @ abi.arg1, xy @ abi.arg2, sz @ abi.arg3, iid @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES - 16
            if pos >u t0 then
                r0 := pos
                ret
            end
            t0 := bptr
            t0 += pos
            t1 = wmsg.DRAW_OP_ICON
            mem8[t0 + 0] = t1
            t1 = 0
            mem8[t0 + 1] = t1
            t1 = 16
            mem16[t0 + 2] = t1
            t1 := xy
            t1 >>= 16
            mem16[t0 + 4] = t1
            mem16[t0 + 6] = xy
            mem16[t0 + 8] = sz
            t1 = 0
            mem16[t0 + 10] = t1
            mem32[t0 + 12] = iid:32
            r0 := pos
            r0 += 16
            ret
        end

    // win_draw_text(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=color, arg4=sptr, arg5=bold) -> ret0=new_pos
    align 4
    win_draw_text:
        do
            let bptr @ abi.s0, pos @ abi.s1, sptr @ abi.s2, n @ abi.s3, dptr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                bptr = a0
                pos = a1
                sptr = a4
                movi @t0, wmsg.WIN_MAX_DRAW_BYTES
                if pos >u t0 then
                    r0 := pos
                    goto .done
                end
                n = 0
                if sptr ~= 0 then
                    while n <u 255 do
                        t0 = mem8[sptr + n]
                        if t0 == 0 then
                            break
                        end
                        n += 1
                    end
                end
                // Align record length up to 4 bytes
                t1 := n
                t1 += 19
                t1 &= (~3)
                movi @t0, wmsg.WIN_MAX_DRAW_BYTES
                t0 -= pos
                if t1 >u t0 then
                    r0 := pos
                    goto .done
                end
                dptr := bptr
                dptr += pos
                t0 = wmsg.DRAW_OP_TEXT
                mem8[dptr + 0] = t0
                mem8[dptr + 1] = a5
                mem16[dptr + 2] = t1
                t0 := a2
                t0 >>= 16
                mem16[dptr + 4] = t0
                mem16[dptr + 6] = a2
                mem32[dptr + 8] = a3:32
                mem16[dptr + 12] = n
                t0 = 0
                mem16[dptr + 14] = t0
                a0 := dptr
                a0 += 16
                a2 = 0
                while a2 <u n do
                    t0 = mem8[sptr + a2]
                    mem8[a0 + a2] = t0
                    a2 += 1
                end
                r0 := pos
                r0 += t1
            .done:
            end
            ret
        end

    // win_draw_text_styled(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=color, arg4=sptr, arg5=(ppem_pt<<8)|face) -> ret0=new_pos
    // Uses Groudon's general desktop FontService (exact area + ClearType LCD + GPOS kerning + MTSDF >= 28px + 12-bit linear gamma!)
    align 4
    win_draw_text_styled:
        do
            let bptr @ abi.s0, pos @ abi.s1, sptr @ abi.s2, n @ abi.s3, dptr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                bptr = a0
                pos = a1
                sptr = a4
                movi @t0, wmsg.WIN_MAX_DRAW_BYTES
                if pos >u t0 then
                    r0 := pos
                    goto .done
                end
                n = 0
                if sptr ~= 0 then
                    while n <u 255 do
                        t0 = mem8[sptr + n]
                        if t0 == 0 then
                            break
                        end
                        n += 1
                    end
                end
                t1 := n
                t1 += 23
                t1 &= (~3)
                movi @t0, wmsg.WIN_MAX_DRAW_BYTES
                t0 -= pos
                if t1 >u t0 then
                    r0 := pos
                    goto .done
                end
                dptr := bptr
                dptr += pos
                t0 = wmsg.DRAW_OP_TEXT_STYLED
                mem8[dptr + 0] = t0
                t0 := a5
                t0 &= 0xFF
                mem8[dptr + 1] = t0
                mem16[dptr + 2] = t1
                t0 := a2
                t0 >>= 16
                mem16[dptr + 4] = t0
                mem16[dptr + 6] = a2
                mem32[dptr + 8] = a3:32
                t0 := a5
                t0 >>= 8
                t0 &= 0xFFFF
                mem16[dptr + 12] = t0
                mem16[dptr + 14] = n
                t0 = 0
                mem32[dptr + 16] = t0:32
                a0 := dptr
                a0 += 20
                a2 = 0
                while a2 <u n do
                    t0 = mem8[sptr + a2]
                    mem8[a0 + a2] = t0
                    a2 += 1
                end
                r0 := pos
                r0 += t1
            .done:
            end
            ret
        end

    // win_draw_os_emblem(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=diameter_pt, arg4=style) -> ret0=new_pos
    // Renders a live circular Catalina Island OS medallion with crisp AA white bezel & soft drop shadow!
    align 4
    win_draw_os_emblem:
        do
            let bptr @ abi.arg0, pos @ abi.arg1, xy @ abi.arg2, diam @ abi.arg3, sty @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES - 16
            if pos >u t0 then
                r0 := pos
                ret
            end
            t0 := bptr
            t0 += pos
            t1 = wmsg.DRAW_OP_OS_EMBLEM
            mem8[t0 + 0] = t1
            t1 = 0
            mem8[t0 + 1] = t1
            t1 = 16
            mem16[t0 + 2] = t1
            t1 := xy
            t1 >>= 16
            mem16[t0 + 4] = t1
            mem16[t0 + 6] = xy
            mem16[t0 + 8] = diam
            t1 = 0
            mem16[t0 + 10] = t1
            mem32[t0 + 12] = sty:32
            r0 := pos
            r0 += 16
            ret
        end

    // win_draw_widget(arg0=buf, arg1=pos, arg2=(x<<16)|y, arg3=(w<<16)|h, arg4=kind, arg5=extra) -> ret0=new_pos
    // Renders a pixel-perfect macOS Catalina AppKit widget (push button, segmented control, checkbox, radio, search, popup)!
    align 4
    win_draw_widget:
        do
            let bptr @ abi.arg0, pos @ abi.arg1, xy @ abi.arg2, wh @ abi.arg3, kind @ abi.arg4, extra @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES - 20
            if pos >u t0 then
                r0 := pos
                ret
            end
            t0 := bptr
            t0 += pos
            t1 = wmsg.DRAW_OP_WIDGET
            mem8[t0 + 0] = t1
            t1 = 0
            mem8[t0 + 1] = t1
            t1 = 20
            mem16[t0 + 2] = t1
            t1 := xy
            t1 >>= 16
            mem16[t0 + 4] = t1
            mem16[t0 + 6] = xy
            t1 := wh
            t1 >>= 16
            mem16[t0 + 8] = t1
            mem16[t0 + 10] = wh
            mem32[t0 + 12] = kind:32
            mem32[t0 + 16] = extra:32
            r0 := pos
            r0 += 20
            ret
        end

    // win_draw_widget_labeled(arg0=buf, arg1=pos, arg2=(x<<16)|(y&0xFFFF), arg3=(w<<16)|h, arg4=(extra<<8)|(kind&0xFF), arg5=sptr_or_0) -> ret0=new_pos
    // Backward-compatible DRAW_OP_WIDGET with optional inline NUL-terminated UTF-8 label at +20 (4-byte aligned)!
    align 4
    win_draw_widget_labeled:
        do
            let bptr @ abi.s0, pos @ abi.s1, sptr @ abi.s2, n @ abi.s3, dptr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                bptr = a0
                pos = a1
                sptr = a5
                movi @t0, wmsg.WIN_MAX_DRAW_BYTES
                if pos >u t0 then
                    r0 := pos
                    goto .done
                end
                if sptr == 0 then
                    n = 0
                    t1 = 20
                else
                    n = 0
                    while n <u 63 do
                        t0 = mem8[sptr + n]
                        if t0 == 0 then
                            break
                        end
                        n += 1
                    end
                    t1 := n
                    t1 += 24
                    t1 &= (~3)
                end
                movi @t0, wmsg.WIN_MAX_DRAW_BYTES
                t0 -= pos
                if t1 >u t0 then
                    r0 := pos
                    goto .done
                end
                dptr := bptr
                dptr += pos
                t0 = wmsg.DRAW_OP_WIDGET
                mem8[dptr + 0] = t0
                mem8[dptr + 1] = n
                mem16[dptr + 2] = t1
                t0 := a2
                t0 >>= 16
                mem16[dptr + 4] = t0
                mem16[dptr + 6] = a2
                t0 := a3
                t0 >>= 16
                mem16[dptr + 8] = t0
                mem16[dptr + 10] = a3
                t0 := a4
                t0 &= 0xFF
                mem32[dptr + 12] = t0:32
                t0 := a4
                t0 >>= 8
                mem32[dptr + 16] = t0:32
                if sptr ~= 0 then
                    a0 := dptr
                    a0 += 20
                    a2 = 0
                    while a2 <u n do
                        t0 = mem8[sptr + a2]
                        mem8[a0 + a2] = t0
                        a2 += 1
                    end
                    t0 = 0
                    mem8[a0 + n] = t0
                end
                r0 := pos
                r0 += t1
            .done:
            end
            ret
        end

    // win_send_action(arg0=chan, arg1=action_id) -> ret0=err
    // Sends a 16-byte WIN_MSG_ACTION request (e.g., aux=1 -> open Activity Monitor) to the desktop compositor.
    align 4
    win_send_action:
        do
            let chan @ abi.s0, act @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(hdr: u8[wmsg.WinMsgHeader.SIZE]), align 16
                chan := a0
                act := a1
                addr_stack @t0, frame.hdr
                t1 = wmsg.WIN_MSG_ACTION
                mem16[t0 + wmsg.WinMsgHeader.kind] = t1
                t1 = 0
                mem16[t0 + wmsg.WinMsgHeader.flags] = t1
                t1 = wmsg.WinMsgHeader.SIZE
                mem32[t0 + wmsg.WinMsgHeader.size] = t1:32
                t1 = 0
                mem32[t0 + wmsg.WinMsgHeader.serial] = t1:32
                mem32[t0 + wmsg.WinMsgHeader.aux] = act:32
                a0 := chan
                a1 := t0
                a2 = wmsg.WinMsgHeader.SIZE
                a3 = 0
                invoke win_send_raw
            end
            ret
        end

    // win_show_drawing(arg0=win_h, arg1=msg_buf_with_16B_hdr_reserved, arg2=draw_bytes, arg3=serial) -> ret0=err
    // Caller writes draw ops starting at msg_buf + 16; this stamps the 16B WinMsgHeader and sends!
    align 4
    win_show_drawing:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, wmsg.WIN_MAX_DRAW_BYTES
            if a2 >u t0 then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, align 16
                t0 = wmsg.WIN_MSG_SHOW_DRAWING
                mem16[a1 + wmsg.WinMsgHeader.kind] = t0
                t0 = 0
                mem16[a1 + wmsg.WinMsgHeader.flags] = t0
                t1 := a2
                t1 += wmsg.WinMsgHeader.SIZE
                mem32[a1 + wmsg.WinMsgHeader.size] = t1:32
                mem32[a1 + wmsg.WinMsgHeader.serial] = a3:32
                mem32[a1 + wmsg.WinMsgHeader.aux] = t0:32
                a2 := t1
                a3 = 0
                invoke win_send_raw
            end
            ret
        end

    // win_recv_event(arg0=win_h, arg1=out_buf, arg2=cap) -> (ret0=bytes_read, ret1=err)
    align 4
    win_recv_event:
        do
            let h @ abi.s0, bptr @ abi.s1, cap @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(desc: u8[ipc.ChanMsgDesc.SIZE]), align 16
                h = a0
                bptr = a1
                cap = a2
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = bptr
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = cap:32
                a0 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32
                a0 = sc.SYS_CHAN_RECV
                a1 := h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, 0xffffffff
                r0 &= t0
            end
            ret
        end
end
