// user/shell/shell.asm — Groudon Multi-Pane Serial Multiplexer & Interactive Shell (GEX_KIND_USER, 100% PIC)
// Single non-blocking Port event loop (capacity 32, ZERO nested PORT_WAIT calls).
// Pre-wired handles granted by PID 1 overseer (user/lib/proto_con.asm):
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Bounded Session Job (16 MiB),
//   Slot 3 = overseer Control ChannelEnd (H_SHELL_OVERSEER),
//   Slot 4 = Full-Duplex Console ByteStream (H_SHELL_CONSOLE),
//   Slot 5 = Optional agent.gex ChannelEnd (H_SHELL_AGENT),
//   Slot 6 = Optional netd.gex ChannelEnd (H_SHELL_NETD).

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys
import "user/lib/groudon_user.asm" as uuser
import "user/lib/proto_con.asm" as pcon
import "user/lib/proto_agent.asm" as pagent
import "user/lib/proto_netd.asm" as pnet
import "std/tui/vt.asm" as vt
import "std/tui/ansi.asm" as ansi
import "user/shell/mux_core.asm" as mux
import "kahlua/kahlua_lib.asm" as klua

if_arch x86
    bits 64
end

export _start

// ---- Single-Port Correlation Keys ----
KEY_CONSOLE        = 1
KEY_OVERSEER       = 2
KEY_AGENT          = 3
KEY_TIMER_DRAW     = 4
KEY_TIMER_ESC      = 5
KEY_NETD           = 6
KEY_PANE_IO_BASE   = 10
KEY_PANE_CTL_BASE  = 20
KEY_PANE_PROC_BASE = 30

DRAW_COALESCE_NS   = 33000000       // 33 ms (~30 FPS dirty-diff coalescing)
ESC_DISAMBIG_NS    = 25000000       // 25 ms ESC vs CSI disambiguation

region rodata, alloc, align=8
    msg_banner:     byte "\nGroudon bare-metal console ready. Type 'help' for commands.\n", 0
    str_nat_mcnt:   byte "mux_count", 0
    str_nat_mspl:   byte "mux_split", 0
    str_nat_up:     byte "sys_uptime", 0
    msg_lua_err:    byte "[kahlua error] ", 0
    msg_lua_fuel:   byte "[kahlua] fuel limit exceeded\n", 0
    msg_brk_tc:     byte "[broker] tool_call: ", 0
    str_tr_id_pre:  byte "{\"id\":\"", 0
    str_tr_mid:     byte "\",\"ok\":true,\"output\":\"", 0
    str_tr_suf:     byte "\"}", 0
    str_cfg_http1:  byte "{\"mode\":\"http\",\"url\":\"", 0
    str_cfg_http2:  byte "\",\"model\":\"", 0
    str_cfg_http3:  byte "\",\"key\":\"", 0
    str_cfg_mock:   byte "{\"mode\":\"mock\"}", 0
    str_ai_redact:  byte "ai config <redacted>", 0
    emit klua.rodata
    msg_prompt:     byte "groudon> ", 0
    msg_help:       byte "Commands: help, status, uptime, ask <rng>, history, size <c> <r>,\n"
                    byte "          mux [split v|h | list | focus <id> | close | snap <id> | off],\n"
                    byte "          net <status | dns <host> | time [ip] [port]>, lua <expr>,\n"
                    byte "          ai <config <url> <model> [key] | mock | cancel | <prompt>>,\n"
                    byte "          crash, halt (or power off)\n"
                    byte "Mux keys: Ctrl-A v/h (split), n/p (focus), a (AI), x (close), m (toggle), q (line)\n", 0
    msg_mux_keys:   byte "[mux] Keys: Ctrl-A v=vsplit h=hsplit n=next p=prev a=AI x=close m=toggle q=line\n", 0
    msg_unknown:    byte "Unknown command (try: help, status, uptime, mux, net, lua, ai, size, ask, history, crash, halt)\n", 0
    msg_bs:         byte 8, 32, 8, 0
    msg_nl:         byte "\n", 0
    msg_ctrl_c:     byte "^C\n", 0
    msg_mux_off:    byte "\n[mux] returned to line-console mode\n", 0
    msg_mux_full:   byte "[mux] max 4 panes active\n", 0
    msg_mux_opened: byte "[mux] opened pane #", 0
    msg_mux_vsp:    byte " (vsplit)\n", 0
    msg_mux_hsp:    byte " (hsplit)\n", 0
    msg_mux_foc:    byte "[mux] focused pane #", 0
    msg_mux_badid:  byte "[mux] invalid pane id\n", 0
    msg_mux_closed: byte "[mux] closed pane #", 0
    msg_mux_last:   byte "[mux] cannot close last pane\n", 0
    msg_mux_exited: byte "[mux] child pane exited\n", 0
    msg_mux_size:   byte "[mux] resized to ", 0
    msg_mux_usage:  byte "Usage: mux [split v|h | list | focus <id> | close | snap <id> | off]\n", 0
    msg_size_usage: byte "Usage: size <cols> <rows> (20..120 x 6..40)\n", 0
    msg_ask_usage:  byte "Usage: ask <rng>\n", 0
    msg_snap_hdr:   byte "--- snap #", 0
    msg_snap_hdr2:  byte " ---\n", 0
    msg_snap_end:   byte "--- end snap ---\n", 0
    msg_uptime_pre: byte "uptime: ", 0
    msg_pane_pre:   byte "pane #", 0
    msg_kind_repl:  byte " [REPL] ", 0
    msg_kind_ai:    byte " [AI]   ", 0
    msg_kind_proc:  byte " [PROC] ", 0
    msg_st_active:  byte "active ", 0
    msg_st_bg:      byte "bg     ", 0
    msg_gen_pre:    byte " gen=", 0
    msg_hist_empty: byte "(history empty)\n", 0
    msg_lua_hook:   byte "[kahlua] Wave-2 hook ready: ", 0
    msg_ai_hook:    byte "[ai] Wave-2 agent hook ready: ", 0
    msg_ai_sent:    byte "[ai] prompt dispatched to agent.gex\n", 0
    msg_ai_pre:     byte "[ai] ", 0
    msg_ai_err:     byte "[ai error] ", 0
    msg_ai_cfg_snt: byte "[ai] config sent\n", 0
    msg_ai_can_snt: byte "[ai] cancel sent\n", 0
    msg_ai_unavail: byte "[ai] agent unavailable\n", 0
    msg_ai_usage:   byte "Usage: ai <prompt | config <url> <model> [key] | mock | cancel>\n", 0
    msg_ai_cfg_use: byte "Usage: ai config <url> <model> [key]\n", 0
    msg_net_unav:   byte "[net] netd unavailable\n", 0
    msg_net_usage:  byte "Usage: net <status | dns <hostname> | time [ip] [port]>\n", 0
    msg_net_dns_u:  byte "Usage: net dns <hostname>\n", 0
    msg_net_tm_u:   byte "Usage: net time [ip] [port]\n", 0
    msg_net_tx_err: byte "[net] request send failed\n", 0
    str_net_lnk_up: byte "[net] link=up mac=", 0
    str_net_lnk_dn: byte "[net] link=down mac=", 0
    str_net_ip:     byte " ip=", 0
    str_net_gw:     byte " gw=", 0
    str_net_tcp:    byte " tcp=", 0
    str_net_st_err: byte "[net] status error ", 0
    str_net_dns_ok: byte "[net] dns ", 0
    str_net_dns_er: byte "[net] dns error ", 0
    str_net_sntp_k: byte "[net] sntp epoch=", 0
    str_net_sntp_e: byte "[net] sntp error ", 0
    verb_status:    byte "status", 0
    verb_poff:      byte "power off", 0
    cmd_help:       byte "help", 0
    cmd_status:     byte "status", 0
    cmd_crash:      byte "crash", 0
    cmd_halt:       byte "halt", 0
    cmd_poff:       byte "power off", 0
    cmd_uptime:     byte "uptime", 0
    cmd_history:    byte "history", 0
    cmd_mux:        byte "mux", 0
    cmd_size:       byte "size", 0
    cmd_ask:        byte "ask", 0
    cmd_lua:        byte "lua", 0
    cmd_ai:         byte "ai", 0
    cmd_net:        byte "net", 0
    sub_split:      byte "split", 0
    sub_list:       byte "list", 0
    sub_focus:      byte "focus", 0
    sub_close:      byte "close", 0
    sub_snap:       byte "snap", 0
    sub_off:        byte "off", 0
    sub_on:         byte "on", 0
    sub_config:     byte "config", 0
    sub_mock:       byte "mock", 0
    sub_cancel:     byte "cancel", 0
    sub_status:     byte "status", 0
    sub_dns:        byte "dns", 0
    sub_time:       byte "time", 0
end

region bss, write, nobits, align=16
    port_h:           reserve u64
    has_agent:        reserve u64
    netd_ok:          reserve u64
    ctrl_a_pending:   reserve u64
    esc_state:        reserve u64
    esc_timer_req:    reserve u64
    draw_timer_armed: reserve u64
    overseer_pending: reserve u64
    overseer_pane:    reserve u64
    cancel_seq:       reserve u64
    agent_turn_id:    reserve u64
    agent_last_ch:    reserve u64
    net_req_id:       reserve u64
    net_req_pane:     reserve u64

    ev_buf:           reserve u8[8 * ipc.PortEvent.SIZE]
    rx_chunk:         reserve u8[64]
    pane_rx_chunk:    reserve u8[128]
    chan_desc:        reserve u8[ipc.ChanMsgDesc.SIZE]
    ctl_reply:        reserve u8[256]
    ctl_h_rx:         reserve u64[8]
    rx_handles:       reserve u64[8]
    con_ctrl_tx:      reserve u8[pcon.ConCtrlFrame.SIZE]
    con_ctrl_rx:      reserve u8[pcon.ConCtrlFrame.SIZE]
    agent_tx_buf:     reserve u8[4096]
    agent_rx_buf:     reserve u8[4096]
    tool_id_buf:      reserve u8[64]
    net_tx_buf:       reserve u8[304]
    net_rx_buf:       reserve u8[256]
    tmp_buf:          reserve u8[512]
    dec_rev:          reserve u8[24]
    one_byte:         reserve u8[8]
    snap_buf:         reserve u8[8192]
    render_buf:       reserve u8[16384]

    // 4-Pane Multiplexer backing buffers (~115 KiB total)
    mux_ctx:          reserve u8[mux.MuxCtx.SIZE]
    mux_panes:        reserve u8[4 * mux.Pane.SIZE]
    mux_cells:        reserve u8[4 * 4800 * 2]
    mux_scroll:       reserve u8[4 * 64 * 120]
    mux_vts:          reserve u8[4 * 320]
    mux_front:        reserve u8[4800 * 2]
    mux_back:         reserve u8[4800 * 2]
    mux_lines:        reserve u8[4 * 256]
    mux_hists:        reserve u8[4 * 16 * 256]
    // Kahlua Lua 5.5 VM state & output capture buffer (heap backed by 256 KiB VmObj!)
    kahlua_vm:        reserve u8[klua.KAHLUA_VM_SIZE]
    kahlua_ready:     reserve u64
    kahlua_out:       reserve u8[1024]
end

region text, exec, align=16

    // ========================================================================
    // Chunked Console TX (<= 240B per SYS_STREAM_WRITE, zero dropped bytes/NULs)
    // ========================================================================

    // con_write_all(arg0=ptr, arg1=len)
    align 4
    con_write_all:
        do
            let ptr @ abi.s0, rem @ abi.s1, retries @ abi.s2, chunk @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                ptr = a0
                rem = a1
                retries = 0
                while rem ~= 0 do
                    chunk = rem
                    if chunk >u 240 then
                        chunk = 240
                    end
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, pcon.H_SHELL_CONSOLE
                    a2 := ptr
                    a3 := chunk
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 == 0 then
                            break
                        end
                        ptr += r0
                        rem -= r0
                        retries = 0
                    else
                        t0 = err.ERR_AGAIN
                        if r1 == t0 then
                            retries += 1
                            if retries >u 256 then
                                break
                            end
                            a0 = sc.SYS_THREAD_YIELD
                            invoke usys.u_syscall5
                        else
                            break
                        end
                    end
                end
            end
            ret
        end

    // cstr_len(arg0=cstr) -> ret0=len (capped at 4095)
    align 4
    cstr_len:
        do
            let s @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            r0 = 0
            while r0 <u 4095 do
                t0 = mem8[s + r0]
                if t0 == 0 then
                    break
                end
                r0 += 1
            end
            ret
        end

    // con_write_cstr(arg0=cstr)
    align 4
    con_write_cstr:
        do
            let s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                s = a0
                invoke cstr_len
                if r0 ~= 0 then
                    a0 := s
                    a1 := r0
                    invoke con_write_all
                end
            end
            ret
        end

    // ========================================================================
    // Multiplexer Render & Pane Output Helpers
    // ========================================================================

    // arm_draw_timer() — arms 33 ms coalescing timer if mux_mode==1 and not armed
    align 4
    arm_draw_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, draw_timer_armed
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end
                invoke uuser.g_clock_mono
                movi @t1, DRAW_COALESCE_NS
                r0 += t1
                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a2 := r0
                a3 = KEY_TIMER_DRAW
                a4 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, draw_timer_armed
                    t1 = 1
                    mem64[t0] = t1
                end
            .done:
            end
            ret
        end

    // flush_mux_frame() — composes & writes dirty-diff ANSI frame immediately
    align 4
    flush_mux_frame:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                if t1 == 0 then
                    goto .done
                end
                t1:32 = mem32[t0 + mux.MuxCtx.dirty]
                if t1 == 0 then
                    goto .done
                end
                addr @a0, mux_ctx
                addr @a1, render_buf
                movi @a2, 16384
                invoke mux.mux_compose_and_diff
                if r0 ~= 0 then
                    addr @a0, render_buf
                    a1 := r0
                    invoke con_write_all
                end
            .done:
            end
            ret
        end

    // pane_out_bytes(arg0=pane_id, arg1=ptr, arg2=len)
    // Feeds pane's VT500 screen; mirrors directly to H_SHELL_CONSOLE in line mode, or arms 33ms draw timer in mux mode!
    align 4
    pane_out_bytes:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                ptr = a1
                n = a2
                if n == 0 then
                    goto .done
                end
                addr @a0, mux_ctx
                a1 := pid
                a2 := ptr
                a3 := n
                invoke mux.pane_feed

                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                if t1 == 0 then
                    t1:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    if pid == t1 then
                        a0 := ptr
                        a1 := n
                        invoke con_write_all
                    end
                else
                    invoke arm_draw_timer
                end
            .done:
            end
            ret
        end

    // pane_out_cstr(arg0=pane_id, arg1=cstr)
    align 4
    pane_out_cstr:
        do
            let pid @ abi.s0, s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a0
                s = a1
                a0 := s
                invoke cstr_len
                if r0 ~= 0 then
                    a0 := pid
                    a1 := s
                    a2 := r0
                    invoke pane_out_bytes
                end
            end
            ret
        end

    // emit_prompt(arg0=pane_id)
    align 4
    emit_prompt:
        do
            let a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a1, msg_prompt
                invoke pane_out_cstr
            end
            ret
        end

    // ========================================================================
    // Formatting & Parsing Helpers
    // ========================================================================

    // u64_to_dec(arg0=val, arg1=dst) -> ret0=len (writes ASCII digits, no NUL)
    align 4
    u64_to_dec:
        do
            let val @ abi.s0, dst @ abi.s1, cnt @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                val = a0
                dst = a1
                cnt = 0
                if val == 0 then
                    t0 = '0'
                    mem8[dst] = t0
                    r0 = 1
                    goto .done
                end
                while val ~= 0 do
                    a0 := val
                    a1 = 10
                    invoke uuser.g_umod_u64
                    r0 += '0'
                    addr @t0, dec_rev
                    mem8[t0 + cnt] = r0
                    cnt += 1
                    a0 := val
                    a1 = 10
                    invoke uuser.g_udiv_u64
                    val = r0
                end
                i = 0
                while i <u cnt do
                    addr @t0, dec_rev
                    t1 = cnt
                    t1 -= 1
                    t1 -= i
                    t0 = mem8[t0 + t1]
                    mem8[dst + i] = t0
                    i += 1
                end
                r0 := cnt
            .done:
            end
            ret
        end

    // parse_u32(arg0=ptr, arg1=len) -> (ret0=val, ret1=consumed)
    align 4
    parse_u32:
        do
            let p @ abi.arg0, n @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            r0 = 0
            r1 = 0
            while r1 <u n do
                t0 = mem8[p + r1]
                if t0 <u '0' then
                    break
                end
                if t0 >u '9' then
                    break
                end
                t1 = r0
                r0 <<= 3
                t1 <<= 1
                r0 += t1
                t0 -= '0'
                r0 += t0
                r1 += 1
            end
            ret
        end

    // skip_spaces(arg0=ptr, arg1=len, arg2=pos) -> ret0=new_pos
    align 4
    skip_spaces:
        do
            let p @ abi.arg0, n @ abi.arg1, pos @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            r0 := pos
            while r0 <u n do
                t0 = mem8[p + r0]
                if t0 ~= ' ' then
                    break
                end
                r0 += 1
            end
            ret
        end

    // match_word(arg0=line, arg1=len, arg2=word_cstr) -> ret0=1 if line starts with word followed by NUL/space/end
    align 4
    match_word:
        do
            let line @ abi.arg0, n @ abi.arg1, wstr @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, i @ abi.arg3
            i = 0
            while i <u 128 do
                t0 = mem8[wstr + i]
                if t0 == 0 then
                    // End of word: line must end or have space at i
                    if i == n then
                        r0 = 1
                        ret
                    end
                    t1 = mem8[line + i]
                    if t1 == ' ' then
                        r0 = 1
                        ret
                    end
                    r0 = 0
                    ret
                end
                if i >=u n then
                    r0 = 0
                    ret
                end
                t1 = mem8[line + i]
                if t1 ~= t0 then
                    r0 = 0
                    ret
                end
                i += 1
            end
            r0 = 0
            ret
        end

    // close_rx_handles(arg0=handles_ptr, arg1=nhand) — immediately closes every received handle
    align 4
    close_rx_handles:
        do
            let hptr @ abi.s0, nh @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                hptr = a0
                nh = a1
                if nh >u 8 then
                    nh = 8
                end
                i = 0
                while i <u nh do
                    t0 = i
                    t0 <<= 3
                    a1 = mem64[hptr + t0]
                    t1 = 0
                    mem64[hptr + t0] = t1
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                    i += 1
                end
            end
            ret
        end

    // i32_to_dec(arg0=val_i32, arg1=dst) -> ret0=len (signed 32-bit decimal)
    align 4
    i32_to_dec:
        do
            let dst @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                dst = a1
                a0:32 := a0:32
                movi @t0, 0x80000000
                t1 = a0
                t1 &= t0
                if t1 ~= 0 then
                    t0 = '-'
                    mem8[dst] = t0
                    t0 = 0
                    t0 -= a0
                    t0:32 := t0:32
                    a0 := t0
                    a1 := dst
                    a1 += 1
                    invoke u64_to_dec
                    r0 += 1
                else
                    invoke u64_to_dec
                end
            end
            ret
        end

    // u8_to_hex2(arg0=byte_val, arg1=dst) — writes 2 lowercase hex digits
    align 4
    u8_to_hex2:
        do
            let v @ abi.arg0, dst @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            t0 = v
            t0 >>= 4
            t0 &= 15
            if t0 <u 10 then
                t0 += '0'
            else
                t0 += 87
            end
            mem8[dst] = t0
            t1 = v
            t1 &= 15
            if t1 <u 10 then
                t1 += '0'
            else
                t1 += 87
            end
            mem8[dst + 1] = t1
            ret
        end

    // ipv4_nbo_to_str(arg0=ip_nbo_u32, arg1=dst) -> ret0=len ("A.B.C.D")
    align 4
    ipv4_nbo_to_str:
        do
            let ip @ abi.s0, dst @ abi.s1, wpos @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ip = a0
                dst = a1
                wpos = 0

                a0 = ip
                a0 &= 255
                a1 := dst
                invoke u64_to_dec
                wpos += r0
                t0 = '.'
                mem8[dst + wpos] = t0
                wpos += 1

                a0 = ip
                a0 >>= 8
                a0 &= 255
                a1 := dst
                a1 += wpos
                invoke u64_to_dec
                wpos += r0
                t0 = '.'
                mem8[dst + wpos] = t0
                wpos += 1

                a0 = ip
                a0 >>= 16
                a0 &= 255
                a1 := dst
                a1 += wpos
                invoke u64_to_dec
                wpos += r0
                t0 = '.'
                mem8[dst + wpos] = t0
                wpos += 1

                a0 = ip
                a0 >>= 24
                a0 &= 255
                a1 := dst
                a1 += wpos
                invoke u64_to_dec
                wpos += r0
                r0 := wpos
            end
            ret
        end

    // parse_ipv4_nbo(arg0=ptr, arg1=len) -> (ret0=ip_nbo_u32, ret1=consumed or 0 on fail)
    align 4
    parse_ipv4_nbo:
        do
            let p @ abi.s0, n @ abi.s1, pos @ abi.s2, res @ abi.s3, oct @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                p = a0
                n = a1
                pos = 0
                res = 0
                oct = 0
                while oct <u 4 do
                    if pos >=u n then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                    a0 := p
                    a0 += pos
                    a1 := n
                    a1 -= pos
                    invoke parse_u32
                    if r1 == 0 then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                    if r0 >u 255 then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                    if oct == 1 then
                        r0 <<= 8
                    elseif oct == 2 then
                        r0 <<= 16
                    elseif oct == 3 then
                        r0 <<= 24
                    end
                    res |= r0
                    pos += r1
                    if oct <u 3 then
                        if pos >=u n then
                            r0 = 0
                            r1 = 0
                            goto .done
                        end
                        t0 = mem8[p + pos]
                        if t0 ~= '.' then
                            r0 = 0
                            r1 = 0
                            goto .done
                        end
                        pos += 1
                    end
                    oct += 1
                end
                if pos <u n then
                    t0 = mem8[p + pos]
                    if t0 ~= ' ' then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                end
                r0 := res
                r1 := pos
            .done:
            end
            ret
        end

    // next_token(arg0=ptr, arg1=len, arg2=pos) -> (ret0=tok_start, ret1=tok_len)
    align 4
    next_token:
        do
            let p @ abi.arg0, n @ abi.arg1, pos @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            r0 := pos
            while r0 <u n do
                t0 = mem8[p + r0]
                if t0 ~= ' ' then
                    break
                end
                r0 += 1
            end
            r1 = r0
            while r1 <u n do
                t0 = mem8[p + r1]
                if t0 == ' ' then
                    break
                end
                r1 += 1
            end
            r1 -= r0
            ret
        end

    // buf_append_cstr(arg0=dst, arg1=wpos, arg2=cap, arg3=cstr) -> ret0=new_wpos
    align 4
    buf_append_cstr:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, s @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            r0 := wpos
            t1 = 0
            while r0 <u cap do
                t0 = mem8[s + t1]
                if t0 == 0 then
                    break
                end
                mem8[dst + r0] = t0
                r0 += 1
                t1 += 1
            end
            ret
        end

    // buf_append_json_esc(arg0=dst, arg1=wpos, arg2=cap, arg3=src, arg4=slen) -> ret0=new_wpos
    // Escapes " -> \", \ -> \\, \n -> \n, other control/non-ASCII chars -> space (0x20)
    align 4
    buf_append_json_esc:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, src @ abi.arg3, slen @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, i @ abi.arg5
            r0 := wpos
            i = 0
            while i <u slen do
                t0 = mem8[src + i]
                if t0 == 34 then
                    t1 = r0
                    t1 += 2
                    if t1 >u cap then
                        break
                    end
                    t1 = 92
                    mem8[dst + r0] = t1
                    r0 += 1
                    t1 = 34
                    mem8[dst + r0] = t1
                    r0 += 1
                elseif t0 == 92 then
                    t1 = r0
                    t1 += 2
                    if t1 >u cap then
                        break
                    end
                    t1 = 92
                    mem8[dst + r0] = t1
                    r0 += 1
                    mem8[dst + r0] = t1
                    r0 += 1
                elseif t0 == 10 then
                    t1 = r0
                    t1 += 2
                    if t1 >u cap then
                        break
                    end
                    t1 = 92
                    mem8[dst + r0] = t1
                    r0 += 1
                    t1 = 'n'
                    mem8[dst + r0] = t1
                    r0 += 1
                else
                    if r0 >=u cap then
                        break
                    end
                    if t0 <u 32 then
                        t0 = 32
                    elseif t0 >=u 127 then
                        t0 = 32
                    end
                    mem8[dst + r0] = t0
                    r0 += 1
                end
                i += 1
            end
            ret
        end

    // json_extract_id(arg0=jptr, arg1=jlen, arg2=dst, arg3=cap) -> ret0=len (fallback "t1")
    align 4
    json_extract_id:
        do
            let jp @ abi.s0, jn @ abi.s1, dst @ abi.s2, cap @ abi.s3
            let i @ abi.s4, j @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                jp = a0
                jn = a1
                dst = a2
                cap = a3
                if jn <u 4 then
                    goto .fallback
                end
                i = 0
                while i <u jn do
                    t1 = i
                    t1 += 4
                    if t1 >u jn then
                        break
                    end
                    a0 := jp
                    a0 += i
                    t0 = mem8[a0 + 0]
                    if t0 == 34 then
                        t0 = mem8[a0 + 1]
                        if t0 == 'i' then
                            t0 = mem8[a0 + 2]
                            if t0 == 'd' then
                                t0 = mem8[a0 + 3]
                                if t0 == 34 then
                                    j = i
                                    j += 4
                                    while j <u jn do
                                        t0 = mem8[jp + j]
                                        if t0 == ' ' then
                                            j += 1
                                        elseif t0 == 9 then
                                            j += 1
                                        else
                                            break
                                        end
                                    end
                                    if j <u jn then
                                        t0 = mem8[jp + j]
                                        if t0 == ':' then
                                            j += 1
                                            while j <u jn do
                                                t0 = mem8[jp + j]
                                                if t0 == ' ' then
                                                    j += 1
                                                elseif t0 == 9 then
                                                    j += 1
                                                else
                                                    break
                                                end
                                            end
                                            if j <u jn then
                                                t0 = mem8[jp + j]
                                                if t0 == 34 then
                                                    j += 1
                                                    r0 = 0
                                                    while j <u jn do
                                                        t0 = mem8[jp + j]
                                                        if t0 == 34 then
                                                            break
                                                        end
                                                        if t0 == 92 then
                                                            t1 = j
                                                            t1 += 1
                                                            if t1 <u jn then
                                                                j = t1
                                                                t0 = mem8[jp + j]
                                                            end
                                                        end
                                                        if r0 <u cap then
                                                            mem8[dst + r0] = t0
                                                            r0 += 1
                                                        end
                                                        j += 1
                                                    end
                                                    if r0 ~= 0 then
                                                        goto .done
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end
            .fallback:
                // Fallback "t1"
                if cap >=u 2 then
                    t0 = 't'
                    mem8[dst] = t0
                    t0 = '1'
                    mem8[dst + 1] = t0
                    r0 = 2
                else
                    r0 = 0
                end
            .done:
            end
            ret
        end

    // json_extract_pane(arg0=jptr, arg1=jlen) -> ret0=pane_id (0..3, default 0)
    align 4
    json_extract_pane:
        do
            let jp @ abi.s0, jn @ abi.s1, i @ abi.s2, j @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                jp = a0
                jn = a1
                if jn <u 6 then
                    r0 = 0
                    goto .done
                end
                i = 0
                while i <u jn do
                    t1 = i
                    t1 += 6
                    if t1 >u jn then
                        break
                    end
                    a0 := jp
                    a0 += i
                    t0 = mem8[a0 + 0]
                    if t0 == 34 then
                        t0 = mem8[a0 + 1]
                        if t0 == 'p' then
                            t0 = mem8[a0 + 2]
                            if t0 == 'a' then
                                t0 = mem8[a0 + 3]
                                if t0 == 'n' then
                                    t0 = mem8[a0 + 4]
                                    if t0 == 'e' then
                                        t0 = mem8[a0 + 5]
                                        if t0 == 34 then
                                            j = i
                                            j += 6
                                            while j <u jn do
                                                t0 = mem8[jp + j]
                                                if t0 == ' ' then
                                                    j += 1
                                                elseif t0 == 9 then
                                                    j += 1
                                                else
                                                    break
                                                end
                                            end
                                            if j <u jn then
                                                t0 = mem8[jp + j]
                                                if t0 == ':' then
                                                    j += 1
                                                    while j <u jn do
                                                        t0 = mem8[jp + j]
                                                        if t0 == ' ' then
                                                            j += 1
                                                        elseif t0 == 9 then
                                                            j += 1
                                                        else
                                                            break
                                                        end
                                                    end
                                                    if j <u jn then
                                                        a0 := jp
                                                        a0 += j
                                                        a1 := jn
                                                        a1 -= j
                                                        invoke parse_u32
                                                        if r1 ~= 0 then
                                                            if r0 <u 4 then
                                                                goto .done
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
                    end
                    i += 1
                end
                r0 = 0
            .done:
            end
            ret
        end

    // ========================================================================
    // Child Pane Control Frames & Async Overseer / Agent IPC
    // ========================================================================

    // send_pane_ctrl(arg0=pane_id, arg1=kind, arg2=a16, arg3=b16, arg4=c32)
    align 4
    send_pane_ctrl:
        do
            let pid @ abi.s0, hctl @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a0
                t0 = pid
                t0 <<= 7                            // sizeof(Pane) == 128
                addr @t1, mux_panes
                t1 += t0
                hctl = mem64[t1 + mux.Pane.h_ctl]
                if hctl == 0 then
                    goto .done
                end
                addr @t0, con_ctrl_tx
                mem32[t0 + pcon.ConCtrlFrame.kind] = a1:32
                mem16[t0 + pcon.ConCtrlFrame.a16]  = a2
                mem16[t0 + pcon.ConCtrlFrame.b16]  = a3
                mem32[t0 + pcon.ConCtrlFrame.c32]  = a4:32
                t1 = 0
                mem32[t0 + pcon.ConCtrlFrame.d32]  = t1:32

                addr @t1, chan_desc
                mem64[t1 + ipc.ChanMsgDesc.bytes_ptr]   = t0
                t0 = pcon.ConCtrlFrame.SIZE
                mem32[t1 + ipc.ChanMsgDesc.bytes_len]   = t0:32
                t0 = 0
                mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = t0
                mem32[t1 + ipc.ChanMsgDesc.handles_len] = t0:32
                mem32[t1 + ipc.ChanMsgDesc.flags]       = t0:32
                mem32[t1 + ipc.ChanMsgDesc.pad]         = t0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := hctl
                a2 := t1
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    // broadcast_resize() — sends CON_OP_RESIZE to all active child panes with h_ctl
    align 4
    broadcast_resize:
        do
            let i @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                i = 0
                while i <u 4 do
                    t0 = i
                    t0 <<= 7
                    addr @t1, mux_panes
                    t1 += t0
                    t0:32 = mem32[t1 + mux.Pane.active]
                    if t0 ~= 0 then
                        t0 = mem64[t1 + mux.Pane.h_ctl]
                        if t0 ~= 0 then
                            a0 := i
                            a1 = pcon.CON_OP_RESIZE
                            a2:32 = mem32[t1 + mux.Pane.cols]
                            a3:32 = mem32[t1 + mux.Pane.rows]
                            a4 = 0
                            invoke send_pane_ctrl
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // send_overseer_verb(arg0=ptr, arg1=len, arg2=pane_id, arg3=is_halt)
    // 100% NON-BLOCKING: sends ChannelEnd message and returns to single Port event loop!
    align 4
    send_overseer_verb:
        do
            let pid @ abi.s0, is_halt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a2
                is_halt = a3
                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = a0
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = a1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_SHELL_OVERSEER
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, overseer_pane
                    mem64[t0] = pid
                    addr @t0, overseer_pending
                    if is_halt ~= 0 then
                        t1 = 2
                    else
                        t1 = 1
                    end
                    mem64[t0] = t1
                end
            end
            ret
        end

    // drain_overseer() — non-blocking drain of H_SHELL_OVERSEER replies
    align 4
    drain_overseer:
        do
            let nbytes @ abi.s0, nhand @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            .loop:
                addr @t0, chan_desc
                addr @t1, ctl_reply
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = 240
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, ctl_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_SHELL_OVERSEER
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                nbytes:32 := r0:32
                nhand = r0
                nhand >>= 32
                // Close any brokered test handles received from `ask <rng>` cleanly
                if nhand ~= 0 then
                    addr @a0, ctl_h_rx
                    a1 := nhand
                    invoke close_rx_handles
                end

                addr @t0, overseer_pane
                a0 = mem64[t0]
                addr @a1, ctl_reply
                a2 := nbytes
                invoke pane_out_bytes

                addr @t0, overseer_pending
                t1 = mem64[t0]
                if t1 == 1 then
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, overseer_pane
                    a0 = mem64[t0]
                    invoke emit_prompt
                end
                goto .loop
            .done:
            end
            ret
        end

    // drain_agent() — non-blocking drain of ALL queued H_SHELL_AGENT frames (4096 B max, closes unexpected handles!)
    align 4
    drain_agent:
        do
            let nbytes @ abi.s0, ai_pid @ abi.s1, kind @ abi.s2, id_len @ abi.s3, snap_len @ abi.s4, wpos @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @t0, has_agent
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
            .loop:
                addr @t0, chan_desc
                addr @t1, agent_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                movi @t1, 4096
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_SHELL_AGENT
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                nbytes:32 := r0:32
                a1 = r0
                a1 >>= 32
                if a1 ~= 0 then
                    addr @a0, rx_handles
                    invoke close_rx_handles
                end
                if nbytes <u pagent.AgentFrameHdr.SIZE then
                    goto .loop
                end
                addr @t0, agent_rx_buf
                t1:32 = mem32[t0 + pagent.AgentFrameHdr.magic]
                movi @a0, pagent.AGENT_PROTO_MAGIC
                if t1 ~= a0 then
                    goto .loop
                end
                nbytes -= pagent.AgentFrameHdr.SIZE
                kind = mem16[t0 + pagent.AgentFrameHdr.kind]

                if kind == pagent.AGENT_MSG_TEXT_DELTA then
                    addr @a0, mux_ctx
                    invoke mux.mux_find_or_open_ai
                    if r0 <s 0 then
                        addr @t0, mux_ctx
                        ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    else
                        ai_pid = r0
                    end
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        addr @t0, agent_last_ch
                        mem64[t0] = t1
                    end
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_TOOL_CALL then
                    addr @a0, mux_ctx
                    invoke mux.mux_find_or_open_ai
                    if r0 <s 0 then
                        addr @t0, mux_ctx
                        ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    else
                        ai_pid = r0
                    end
                    // Trusted Tool Broker: print proposal, parse real id & pane, run pane.snapshot, JSON-escape & reply!
                    a0 := ai_pid
                    addr @a1, msg_brk_tc
                    invoke pane_out_cstr
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                    end
                    a0 := ai_pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    addr @t0, agent_last_ch
                    t1 = 10
                    mem64[t0] = t1

                    // Extract real "id" (fallback "t1") & "pane" integer arg (default 0)
                    addr @a0, agent_rx_buf
                    a0 += pagent.AgentFrameHdr.SIZE
                    a1 := nbytes
                    addr @a2, tool_id_buf
                    a3 = 48
                    invoke json_extract_id
                    id_len = r0

                    addr @a0, agent_rx_buf
                    a0 += pagent.AgentFrameHdr.SIZE
                    a1 := nbytes
                    invoke json_extract_pane
                    a1 := r0

                    // Run live pane.snapshot on requested pane (up to 1024 B -> fits escaped in 4096 B frame!)
                    addr @a0, mux_ctx
                    addr @a2, snap_buf
                    movi @a3, 1024
                    invoke mux.pane_snapshot
                    snap_len = r0

                    // Build AGENT_MSG_TOOL_RESULT header in agent_tx_buf
                    addr @t0, agent_rx_buf
                    a2:32 = mem32[t0 + pagent.AgentFrameHdr.turn_id]
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_TOOL_RESULT
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = a2:32
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    // Build JSON {"id":"<id>","ok":true,"output":"<escaped>"} (reserve 2B for `"}`)
                    addr @a0, agent_tx_buf
                    a1 = pagent.AgentFrameHdr.SIZE
                    movi @a2, 4094
                    addr @a3, str_tr_id_pre
                    invoke buf_append_cstr
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4094
                    addr @a3, tool_id_buf
                    a4 := id_len
                    invoke buf_append_json_esc
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4094
                    addr @a3, str_tr_mid
                    invoke buf_append_cstr
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4094
                    addr @a3, snap_buf
                    a4 := snap_len
                    invoke buf_append_json_esc
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4096
                    addr @a3, str_tr_suf
                    invoke buf_append_cstr
                    wpos = r0

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = wpos:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32
                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_TURN_DONE then
                    addr @a0, mux_ctx
                    invoke mux.mux_find_or_open_ai
                    if r0 <s 0 then
                        addr @t0, mux_ctx
                        ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    else
                        ai_pid = r0
                    end
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        addr @t0, agent_last_ch
                        mem64[t0] = t1
                    end
                    addr @t0, agent_last_ch
                    t1 = mem64[t0]
                    if t1 ~= 10 then
                        t1 = 10
                        mem64[t0] = t1
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    a0 := ai_pid
                    invoke emit_prompt
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_ERROR then
                    addr @t0, mux_ctx
                    ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    addr @t0, agent_last_ch
                    t1 = mem64[t0]
                    if t1 ~= 10 then
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    a0 := ai_pid
                    addr @a1, msg_ai_err
                    invoke pane_out_cstr
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        if t1 ~= 10 then
                            a0 := ai_pid
                            addr @a1, msg_nl
                            invoke pane_out_cstr
                        end
                    else
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    addr @t0, agent_last_ch
                    t1 = 10
                    mem64[t0] = t1
                    a0 := ai_pid
                    invoke emit_prompt
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_CONFIG_ACK then
                    addr @t0, mux_ctx
                    ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    addr @t0, agent_last_ch
                    t1 = mem64[t0]
                    if t1 ~= 10 then
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    a0 := ai_pid
                    addr @a1, msg_ai_pre
                    invoke pane_out_cstr
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        if t1 ~= 10 then
                            a0 := ai_pid
                            addr @a1, msg_nl
                            invoke pane_out_cstr
                        end
                    else
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    addr @t0, agent_last_ch
                    t1 = 10
                    mem64[t0] = t1
                    a0 := ai_pid
                    invoke emit_prompt
                    goto .loop
                end

                goto .loop
            .done:
            end
            ret
        end

    // drain_netd() — non-blocking drain of ALL queued H_SHELL_NETD replies (closes unexpected handles!)
    align 4
    drain_netd:
        do
            let nbytes @ abi.s0, pid @ abi.s1, op @ abi.s2, st @ abi.s3, wpos @ abi.s4, idx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @t0, netd_ok
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
            .loop:
                addr @t0, chan_desc
                addr @t1, net_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = 256
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_SHELL_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        addr @t0, netd_ok
                        t1 = 0
                        mem64[t0] = t1
                    end
                    goto .done
                end
                nbytes:32 := r0:32
                a1 = r0
                a1 >>= 32
                if a1 ~= 0 then
                    addr @a0, rx_handles
                    invoke close_rx_handles
                end
                if nbytes <u pnet.NetRespHdr.SIZE then
                    goto .loop
                end
                addr @t0, net_rx_buf
                t1:32 = mem32[t0 + pnet.NetRespHdr.magic]
                movi @a0, pnet.NETD_PROTO_MAGIC
                if t1 ~= a0 then
                    goto .loop
                end

                // Pick target pane (net_req_pane if still active, else active_pane)
                addr @t0, net_req_pane
                pid = mem64[t0]
                if pid >=u 4 then
                    addr @t0, mux_ctx
                    pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                else
                    t0 = pid
                    t0 <<= 7
                    addr @t1, mux_panes
                    t1 += t0
                    t0:32 = mem32[t1 + mux.Pane.active]
                    if t0 == 0 then
                        addr @t0, mux_ctx
                        pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    end
                end

                addr @t0, net_rx_buf
                op = mem16[t0 + pnet.NetRespHdr.op]
                st:32 = mem32[t0 + pnet.NetRespHdr.status]

                if op == pnet.NETD_OP_STATUS then
                    t1 = pnet.NetRespHdr.SIZE
                    t1 += pnet.NetStatusPayload.SIZE
                    if st ~= 0 then
                        goto .st_err
                    end
                    if nbytes <u t1 then
                    .st_err:
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_st_err
                        invoke buf_append_cstr
                        wpos = r0
                        a0 := st
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke i32_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = 10
                        mem8[t0 + wpos] = t1
                        wpos += 1
                    else
                        // Format "[net] link=up mac=XX:XX:XX:XX:XX:XX ip=A.B.C.D gw=A.B.C.D tcp=<N>\n"
                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        t1 = mem8[t0 + pnet.NetStatusPayload.link_up]
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        if t1 ~= 0 then
                            addr @a3, str_net_lnk_up
                        else
                            addr @a3, str_net_lnk_dn
                        end
                        invoke buf_append_cstr
                        wpos = r0

                        idx = 0
                        while idx <u 6 do
                            if idx ~= 0 then
                                addr @t0, tmp_buf
                                t1 = ':'
                                mem8[t0 + wpos] = t1
                                wpos += 1
                            end
                            addr @t0, net_rx_buf
                            t0 += pnet.NetRespHdr.SIZE
                            a0 = mem8[t0 + idx]
                            addr @a1, tmp_buf
                            a1 += wpos
                            invoke u8_to_hex2
                            wpos += 2
                            idx += 1
                        end

                        addr @a0, tmp_buf
                        a1 := wpos
                        movi @a2, 500
                        addr @a3, str_net_ip
                        invoke buf_append_cstr
                        wpos = r0

                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        a0:32 = mem32[t0 + pnet.NetStatusPayload.local_ip]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ipv4_nbo_to_str
                        wpos += r0

                        addr @a0, tmp_buf
                        a1 := wpos
                        movi @a2, 500
                        addr @a3, str_net_gw
                        invoke buf_append_cstr
                        wpos = r0

                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        a0:32 = mem32[t0 + pnet.NetStatusPayload.gw_ip]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ipv4_nbo_to_str
                        wpos += r0

                        addr @a0, tmp_buf
                        a1 := wpos
                        movi @a2, 500
                        addr @a3, str_net_tcp
                        invoke buf_append_cstr
                        wpos = r0

                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        a0 = mem8[t0 + pnet.NetStatusPayload.active_tcp]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke u64_to_dec
                        wpos += r0

                        addr @t0, tmp_buf
                        t1 = 10
                        mem8[t0 + wpos] = t1
                        wpos += 1
                    end
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := wpos
                    invoke pane_out_bytes
                    a0 := pid
                    invoke emit_prompt
                    goto .loop
                end

                if op == pnet.NETD_OP_DNS_A then
                    if st == 0 then
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_dns_ok
                        invoke buf_append_cstr
                        wpos = r0
                        addr @t0, net_rx_buf
                        a0:32 = mem32[t0 + pnet.NetRespHdr.aux0]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ipv4_nbo_to_str
                        wpos += r0
                    else
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_dns_er
                        invoke buf_append_cstr
                        wpos = r0
                        a0 := st
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke i32_to_dec
                        wpos += r0
                    end
                    addr @t0, tmp_buf
                    t1 = 10
                    mem8[t0 + wpos] = t1
                    wpos += 1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := wpos
                    invoke pane_out_bytes
                    a0 := pid
                    invoke emit_prompt
                    goto .loop
                end

                if op == pnet.NETD_OP_SNTP_TIME then
                    if st == 0 then
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_sntp_k
                        invoke buf_append_cstr
                        wpos = r0
                        addr @t0, net_rx_buf
                        a0 = mem64[t0 + pnet.NetRespHdr.aux0]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke u64_to_dec
                        wpos += r0
                    else
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_sntp_e
                        invoke buf_append_cstr
                        wpos = r0
                        a0 := st
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke i32_to_dec
                        wpos += r0
                    end
                    addr @t0, tmp_buf
                    t1 = 10
                    mem8[t0 + wpos] = t1
                    wpos += 1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := wpos
                    invoke pane_out_bytes
                    a0 := pid
                    invoke emit_prompt
                    goto .loop
                end

                goto .loop
            .done:
            end
            ret
        end

    // drain_child_pane_io(arg0=pane_id)
    align 4
    drain_child_pane_io:
        do
            let pid @ abi.s0, hio @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a0
                if pid >=u 4 then
                    goto .done
                end
                t0 = pid
                t0 <<= 7
                addr @t1, mux_panes
                t1 += t0
                hio = mem64[t1 + mux.Pane.h_io]
                if hio == 0 then
                    goto .done
                end
            .loop:
                a0 = sc.SYS_STREAM_READ
                a1 := hio
                addr @a2, pane_rx_chunk
                a3 = 128
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end
                a0 := pid
                addr @a1, pane_rx_chunk
                a2 := r0
                invoke pane_out_bytes
                goto .loop
            .done:
            end
            ret
        end

    // drain_child_pane_ctl(arg0=pane_id)
    align 4
    drain_child_pane_ctl:
        do
            let pid @ abi.s0, hctl @ abi.s1, nbytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                if pid >=u 4 then
                    goto .done
                end
                t0 = pid
                t0 <<= 7
                addr @t1, mux_panes
                t1 += t0
                hctl = mem64[t1 + mux.Pane.h_ctl]
                if hctl == 0 then
                    goto .done
                end
            .loop:
                addr @t0, chan_desc
                addr @t1, con_ctrl_rx
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = pcon.ConCtrlFrame.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := hctl
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                nbytes:32 := r0:32
                a1 = r0
                a1 >>= 32
                if a1 ~= 0 then
                    addr @a0, rx_handles
                    invoke close_rx_handles
                end
                if nbytes >=u pcon.ConCtrlFrame.SIZE then
                    addr @t0, con_ctrl_rx
                    t1:32 = mem32[t0 + pcon.ConCtrlFrame.kind]
                    if t1 == pcon.CON_OP_MODE then
                        t1:32 = mem32[t0 + pcon.ConCtrlFrame.c32]
                        t0 = pid
                        t0 <<= 7
                        addr @a0, mux_panes
                        a0 += t0
                        mem32[a0 + mux.Pane.con_mode] = t1:32
                    end
                end
                goto .loop
            .done:
            end
            ret
        end

    // close_active_pane_action() -> ret0=closed_id or -1
    // Sends CON_OP_HANGUP & SYS_JOB_KILL if closing a child process pane!
    align 4
    close_active_pane_action:
        do
            let pid @ abi.s0, hjob @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.pane_count]
                if t1 <=u 1 then
                    r0 = -1
                    goto .done
                end
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                t0 = pid
                t0 <<= 7
                addr @t1, mux_panes
                t1 += t0
                hjob = mem64[t1 + mux.Pane.h_job]
                t0 = mem64[t1 + mux.Pane.h_ctl]
                if t0 ~= 0 then
                    a0 := pid
                    a1 = pcon.CON_OP_HANGUP
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    invoke send_pane_ctrl
                end
                if hjob ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := hjob
                    invoke usys.u_syscall5
                end
                addr @a0, mux_ctx
                invoke mux.mux_close_active
                if r0 >=s 0 then
                    // Preserve closed id across broadcast_resize
                    pid = r0
                    invoke broadcast_resize
                    r0 := pid
                end
            .done:
            end
            ret
        end

    // ========================================================================
    // Kahlua Lua 5.5 Host Native Dispatcher & Live Eval + AI Agent Broker
    // ========================================================================

    // shell_kahlua_host_dispatch(a0=vm_ptr, a1=native_id, a2=nargs) -> r0=1 (or -1 on err)
    // Native IDs: 100 = mux_count(), 101 = mux_split(dir), 102 = sys_uptime()
    align 4
    shell_kahlua_host_dispatch:
        do
            let vm @ abi.s0, nid @ abi.s1, slot @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vm = a0
                nid = a1
                // Compute result slot = vm.stack + ((vm.stack_top - nargs) << 4)
                t0:32 = mem32[vm + 136]                 // vm.stack_top
                t0 -= a2                                // base = stack_top - nargs
                t0 <<= 4                                // * 16 (KVal.SIZE)
                slot = mem64[vm + 56]                   // vm.stack
                slot += t0

                if nid == 100 then
                    // mux_count() -> active pane count
                    addr @t0, mux_ctx
                    r0:32 = mem32[t0 + mux.MuxCtx.pane_count]
                    t0 = 2                              // KVAL_INT
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                elseif nid == 101 then
                    // mux_split(is_horiz: 0=v, 1=h) -> new pane_id
                    a2 = 0
                    if a2 >=u 0 then
                        t0:32 = mem32[slot + 0]
                        if t0:32 == 2 then
                            a2 = mem64[slot + 8]
                        end
                    end
                    addr @a0, mux_ctx
                    a1 = 0                              // PANE_REPL
                    invoke mux.mux_split
                    t0 = 2
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                elseif nid == 102 then
                    // sys_uptime() -> monotonic ms
                    invoke uuser.g_clock_mono
                    a0 := r0
                    movi @a1, 1000000
                    invoke uuser.g_udiv_u64
                    t0 = 2
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                else
                    r0 = -1
                end
            end
            ret
        end

    // shell_eval_kahlua(arg0=pane_id, arg1=expr_ptr, arg2=expr_len)
    align 4
    shell_eval_kahlua:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2, out_n @ abi.s3, kerr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                ptr = a1
                n = a2
                if n == 0 then
                    goto .done
                end
                addr @t0, kahlua_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_lua_err
                    invoke pane_out_cstr
                    goto .done
                end
                addr @a0, kahlua_vm
                a1 := ptr
                a2 := n
                movi @a3, 200000                        // 200k instruction fuel budget!
                addr @a4, kahlua_out
                movi @a5, 1020
                invoke klua.kahlua_eval
                out_n := r0
                kerr := r1
                // Refresh pid to current active_pane in case Lua called mux_split/focus!
                addr @t0, mux_ctx
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                if kerr == klua.KAHLUA_ERR_FUEL then
                    a0 := pid
                    addr @a1, msg_lua_fuel
                    invoke pane_out_cstr
                    goto .done
                end
                if kerr ~= klua.KAHLUA_ERR_OK then
                    a0 := pid
                    addr @a1, msg_lua_err
                    invoke pane_out_cstr
                end
                if out_n ~= 0 then
                    a0 := pid
                    addr @a1, kahlua_out
                    a2 := out_n
                    invoke pane_out_bytes
                    // Ensure trailing newline if Kahlua output didn't end with LF
                    addr @t0, kahlua_out
                    t0 += out_n
                    t0 -= 1
                    t0 = mem8[t0]
                    if t0 ~= 10 then
                        a0 := pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                elseif kerr ~= klua.KAHLUA_ERR_OK then
                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                end
            .done:
            end
            ret
        end

    // shell_send_ai(arg0=pane_id, arg1=prompt_ptr, arg2=prompt_len)
    align 4
    shell_send_ai:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2, ai_pid @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                ptr = a1
                n = a2
                addr @a0, mux_ctx
                invoke mux.mux_find_or_open_ai
                if r0 <s 0 then
                    a0 := pid
                    addr @a1, msg_mux_full
                    invoke pane_out_cstr
                    goto .done
                end
                ai_pid = r0
                addr @t0, has_agent
                t1 = mem64[t0]
                if t1 ~= 0 then
                    // Frame AgentFrameHdr + prompt payload and send over H_SHELL_AGENT
                    movi @t0, pagent.AGENT_MAX_PAYLOAD
                    if n >u t0 then
                        n := t0
                    end
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic] = t1:32
                    t1 = pagent.AGENT_MSG_PROMPT
                    mem16[t0 + pagent.AgentFrameHdr.kind]  = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags] = t1
                    addr @a0, agent_turn_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    t1 = 0
                    mem32[t0 + pagent.AgentFrameHdr.seq] = t1:32

                    a0 := t0
                    a0 += pagent.AgentFrameHdr.SIZE
                    a1 := ptr
                    a2 := n
                    invoke uuser.g_memcpy

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = n
                    t1 += pagent.AgentFrameHdr.SIZE
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    a0 := ai_pid
                    addr @a1, msg_ai_sent
                    invoke pane_out_cstr
                else
                    a0 := ai_pid
                    addr @a1, msg_ai_hook
                    invoke pane_out_cstr
                    if n ~= 0 then
                        a0 := ai_pid
                        a1 := ptr
                        a2 := n
                        invoke pane_out_bytes
                    end
                    a0 := ai_pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                end
            .done:
            end
            ret
        end

    // cmd_do_ai(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    // Supports: `ai config <url> <model> [key]`, `ai mock`, `ai cancel`, `ai <prompt>`
    align 4
    cmd_do_ai:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, wpos @ abi.s3, pos @ abi.s4, tok_len @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pid = a0
                ap = a1
                alen = a2
                if alen == 0 then
                    a0 := pid
                    addr @a1, msg_ai_usage
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 1. `ai config <url> <model> [key]` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_config
                invoke match_word
                if r0 ~= 0 then
                    // Token 1: <url>
                    a0 := ap
                    a1 := alen
                    a2 = 6
                    invoke next_token
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_cfg_use
                        invoke pane_out_cstr
                        goto .done
                    end
                    pos = r0
                    tok_len = r1

                    // Check agent availability
                    addr @t0, has_agent
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_unavail
                        invoke pane_out_cstr
                        goto .done
                    end

                    // Build AGENT_MSG_SET_CONFIG header (turn_id = 0)
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_SET_CONFIG
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    // {"mode":"http","url":"<url>","model":"<model>","key":"<key>"}
                    addr @a0, agent_tx_buf
                    a1 = pagent.AgentFrameHdr.SIZE
                    movi @a2, 4000
                    addr @a3, str_cfg_http1
                    invoke buf_append_cstr
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    a3 := ap
                    a3 += pos
                    a4 := tok_len
                    invoke buf_append_json_esc
                    wpos = r0

                    // Token 2: <model> (required)
                    a0 := ap
                    a1 := alen
                    a2 := pos
                    a2 += tok_len
                    invoke next_token
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_cfg_use
                        invoke pane_out_cstr
                        goto .done
                    end
                    pos = r0
                    tok_len = r1

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    addr @a3, str_cfg_http2
                    invoke buf_append_cstr
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    a3 := ap
                    a3 += pos
                    a4 := tok_len
                    invoke buf_append_json_esc
                    wpos = r0

                    // Token 3: [key] (optional)
                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    addr @a3, str_cfg_http3
                    invoke buf_append_cstr
                    wpos = r0

                    a0 := ap
                    a1 := alen
                    a2 := pos
                    a2 += tok_len
                    invoke next_token
                    if r1 ~= 0 then
                        pos = r0
                        tok_len = r1
                        addr @a0, agent_tx_buf
                        a1 := wpos
                        movi @a2, 4094
                        a3 := ap
                        a3 += pos
                        a4 := tok_len
                        invoke buf_append_json_esc
                        wpos = r0
                    end

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4096
                    addr @a3, str_tr_suf
                    invoke buf_append_cstr
                    wpos = r0

                    // Send AGENT_MSG_SET_CONFIG to H_SHELL_AGENT
                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = wpos:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    // Scrub key bytes from agent_tx_buf & pane input line buffer!
                    addr @a0, agent_tx_buf
                    a1 = 0
                    a2 := wpos
                    invoke uuser.g_memset
                    t0 = pid
                    t0 <<= 8
                    addr @a0, mux_lines
                    a0 += t0
                    a1 = 0
                    a2 = 256
                    invoke uuser.g_memset

                    a0 := pid
                    addr @a1, msg_ai_cfg_snt
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 2. `ai mock` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_mock
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, has_agent
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_unavail
                        invoke pane_out_cstr
                        goto .done
                    end
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_SET_CONFIG
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    addr @a0, agent_tx_buf
                    a1 = pagent.AgentFrameHdr.SIZE
                    movi @a2, 4096
                    addr @a3, str_cfg_mock
                    invoke buf_append_cstr
                    wpos = r0

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = wpos:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    a0 := pid
                    addr @a1, msg_ai_cfg_snt
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 3. `ai cancel` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_cancel
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, has_agent
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_unavail
                        invoke pane_out_cstr
                        goto .done
                    end
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_CANCEL
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    addr @a0, agent_turn_id
                    t1 = mem64[a0]
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    t1 = 0
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    t1 = pagent.AgentFrameHdr.SIZE
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    a0 := pid
                    addr @a1, msg_ai_can_snt
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 4. `ai <prompt>` ----
                a0 := pid
                a1 := ap
                a2 := alen
                invoke shell_send_ai
            .done:
            end
            ret
        end

    // cmd_do_net(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) -> ret0=suppress_prompt
    // Non-blocking netd v2 client commands: `net status`, `net dns <hostname>`, `net time [ip] [port]`
    align 4
    cmd_do_net:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, ip_v @ abi.s3, port_v @ abi.s4, pay_n @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pid = a0
                ap = a1
                alen = a2

                addr @t0, netd_ok
                t1 = mem64[t0]
                if t1 == 0 then
                    a0 := pid
                    addr @a1, msg_net_unav
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                if alen == 0 then
                    a0 := pid
                    addr @a1, msg_net_usage
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // ---- 1. `net status` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_status
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, net_tx_buf
                    movi @t1, pnet.NETD_PROTO_MAGIC
                    mem32[t0 + pnet.NetReqHdr.magic]   = t1:32
                    t1 = pnet.NETD_PROTO_VERSION
                    mem16[t0 + pnet.NetReqHdr.version] = t1
                    t1 = pnet.NETD_OP_STATUS
                    mem16[t0 + pnet.NetReqHdr.op]      = t1
                    addr @a0, net_req_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pnet.NetReqHdr.req_id]  = t1:32
                    t1 = 0
                    mem16[t0 + pnet.NetReqHdr.port]    = t1
                    mem16[t0 + pnet.NetReqHdr.flags]   = t1
                    mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                    mem32[t0 + pnet.NetReqHdr.arg0]    = t1:32
                    pay_n = pnet.NetReqHdr.SIZE
                    goto .do_send
                end

                // ---- 2. `net dns <hostname>` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_dns
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 3
                    invoke next_token
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_net_dns_u
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    if r1 >u 253 then
                        a0 := pid
                        addr @a1, msg_net_dns_u
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    ip_v = r0                       // token start offset
                    pay_n = r1                      // hostname length

                    addr @t0, net_tx_buf
                    movi @t1, pnet.NETD_PROTO_MAGIC
                    mem32[t0 + pnet.NetReqHdr.magic]   = t1:32
                    t1 = pnet.NETD_PROTO_VERSION
                    mem16[t0 + pnet.NetReqHdr.version] = t1
                    t1 = pnet.NETD_OP_DNS_A
                    mem16[t0 + pnet.NetReqHdr.op]      = t1
                    addr @a0, net_req_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pnet.NetReqHdr.req_id]  = t1:32
                    t1 = 0
                    mem16[t0 + pnet.NetReqHdr.port]    = t1
                    mem16[t0 + pnet.NetReqHdr.flags]   = t1
                    mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                    mem32[t0 + pnet.NetReqHdr.arg0]    = t1:32

                    addr @a0, net_tx_buf
                    a0 += pnet.NetReqHdr.SIZE
                    a1 := ap
                    a1 += ip_v
                    a2 := pay_n
                    invoke uuser.g_memcpy
                    pay_n += pnet.NetReqHdr.SIZE
                    goto .do_send
                end

                // ---- 3. `net time [ip] [port]` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_time
                invoke match_word
                if r0 ~= 0 then
                    ip_v = 0
                    port_v = 0
                    a0 := ap
                    a1 := alen
                    a2 = 4
                    invoke skip_spaces
                    if r0 <u alen then
                        // Parse optional IPv4 dotted quad
                        pay_n = r0
                        a0 := ap
                        a0 += pay_n
                        a1 := alen
                        a1 -= pay_n
                        invoke parse_ipv4_nbo
                        if r1 == 0 then
                            a0 := pid
                            addr @a1, msg_net_tm_u
                            invoke pane_out_cstr
                            r0 = 0
                            goto .done
                        end
                        ip_v = r0
                        pay_n += r1
                        // Parse optional port
                        a0 := ap
                        a1 := alen
                        a2 := pay_n
                        invoke skip_spaces
                        if r0 <u alen then
                            pay_n = r0
                            a0 := ap
                            a0 += pay_n
                            a1 := alen
                            a1 -= pay_n
                            invoke parse_u32
                            if r1 == 0 then
                                a0 := pid
                                addr @a1, msg_net_tm_u
                                invoke pane_out_cstr
                                r0 = 0
                                goto .done
                            end
                            if r0 == 0 then
                                a0 := pid
                                addr @a1, msg_net_tm_u
                                invoke pane_out_cstr
                                r0 = 0
                                goto .done
                            end
                            movi @t0, 65535
                            if r0 >u t0 then
                                a0 := pid
                                addr @a1, msg_net_tm_u
                                invoke pane_out_cstr
                                r0 = 0
                                goto .done
                            end
                            port_v = r0
                        end
                    end

                    addr @t0, net_tx_buf
                    movi @t1, pnet.NETD_PROTO_MAGIC
                    mem32[t0 + pnet.NetReqHdr.magic]   = t1:32
                    t1 = pnet.NETD_PROTO_VERSION
                    mem16[t0 + pnet.NetReqHdr.version] = t1
                    t1 = pnet.NETD_OP_SNTP_TIME
                    mem16[t0 + pnet.NetReqHdr.op]      = t1
                    addr @a0, net_req_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pnet.NetReqHdr.req_id]  = t1:32
                    mem16[t0 + pnet.NetReqHdr.port]    = port_v
                    t1 = 0
                    mem16[t0 + pnet.NetReqHdr.flags]   = t1
                    mem32[t0 + pnet.NetReqHdr.ipv4_be] = ip_v:32
                    mem32[t0 + pnet.NetReqHdr.arg0]    = t1:32
                    pay_n = pnet.NetReqHdr.SIZE
                    goto .do_send
                end

                a0 := pid
                addr @a1, msg_net_usage
                invoke pane_out_cstr
                r0 = 0
                goto .done

            .do_send:
                addr @t0, chan_desc
                addr @t1, net_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = pay_n:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_SHELL_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 := pid
                    addr @a1, msg_net_tx_err
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                addr @t0, net_req_pane
                mem64[t0] = pid
                r0 = 1
            .done:
            end
            ret
        end

    // ========================================================================
    // Built-in Command Implementations
    // ========================================================================

    // cmd_do_uptime(arg0=pane_id)
    align 4
    cmd_do_uptime:
        do
            let pid @ abi.s0, ns @ abi.s1, secs @ abi.s2, ms @ abi.s3, wpos @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                invoke uuser.g_clock_mono
                ns = r0
                a0 := ns
                movi @a1, 1000000000
                invoke uuser.g_udiv_u64
                secs = r0
                a0 := ns
                movi @a1, 1000000000
                invoke uuser.g_umod_u64
                a0 := r0
                movi @a1, 1000000
                invoke uuser.g_udiv_u64
                ms = r0

                a0 := pid
                addr @a1, msg_uptime_pre
                invoke pane_out_cstr

                // Format "<secs>.<3-digit-ms>s\n" in tmp_buf
                a0 := secs
                addr @a1, tmp_buf
                invoke u64_to_dec
                wpos = r0
                addr @t0, tmp_buf
                t1 = '.'
                mem8[t0 + wpos] = t1
                wpos += 1

                // Hundreds, tens, ones of ms
                a0 := ms
                a1 = 100
                invoke uuser.g_udiv_u64
                r0 += '0'
                addr @t0, tmp_buf
                mem8[t0 + wpos] = r0
                wpos += 1

                a0 := ms
                a1 = 100
                invoke uuser.g_umod_u64
                a0 := r0
                a1 = 10
                invoke uuser.g_udiv_u64
                r0 += '0'
                addr @t0, tmp_buf
                mem8[t0 + wpos] = r0
                wpos += 1

                a0 := ms
                a1 = 10
                invoke uuser.g_umod_u64
                r0 += '0'
                addr @t0, tmp_buf
                mem8[t0 + wpos] = r0
                wpos += 1

                t1 = 's'
                mem8[t0 + wpos] = t1
                wpos += 1
                t1 = 10
                mem8[t0 + wpos] = t1
                wpos += 1

                a0 := pid
                addr @a1, tmp_buf
                a2 := wpos
                invoke pane_out_bytes
            end
            ret
        end

    // cmd_do_history(arg0=pane_id)
    align 4
    cmd_do_history:
        do
            let pid @ abi.s0, cnt @ abi.s1, head @ abi.s2, idx @ abi.s3, start @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                t0 = pid
                t0 <<= 7
                addr @t1, mux_panes
                t1 += t0
                cnt:32 = mem32[t1 + mux.Pane.hist_count]
                head:32 = mem32[t1 + mux.Pane.hist_head]
                if cnt == 0 then
                    a0 := pid
                    addr @a1, msg_hist_empty
                    invoke pane_out_cstr
                    goto .done
                end
                start = head
                start += 16
                start -= cnt
                start &= 15
                idx = 0
                while idx <u cnt do
                    // Print "<idx+1>: <entry>\n"
                    a0 := idx
                    a0 += 1
                    addr @a1, tmp_buf
                    invoke u64_to_dec
                    addr @t0, tmp_buf
                    t1 = ':'
                    mem8[t0 + r0] = t1
                    r0 += 1
                    t1 = ' '
                    mem8[t0 + r0] = t1
                    r0 += 1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := r0
                    invoke pane_out_bytes

                    // Compute slot = (start + idx) & 15; offset = (pid*16 + slot)*256
                    t0 = start
                    t0 += idx
                    t0 &= 15
                    t1 = pid
                    t1 <<= 4
                    t1 += t0
                    t1 <<= 8
                    addr @a1, mux_hists
                    a1 += t1
                    a0 := pid
                    invoke pane_out_cstr

                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    idx += 1
                end
            .done:
            end
            ret
        end

    // cmd_do_mux_list(arg0=pane_id)
    align 4
    cmd_do_mux_list:
        do
            let out_pid @ abi.s0, i @ abi.s1, p_ptr @ abi.s2, wpos @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                out_pid = a0
                i = 0
                while i <u 4 do
                    t0 = i
                    t0 <<= 7
                    addr @p_ptr, mux_panes
                    p_ptr += t0
                    t0:32 = mem32[p_ptr + mux.Pane.active]
                    if t0 ~= 0 then
                        a0 := out_pid
                        addr @a1, msg_pane_pre
                        invoke pane_out_cstr

                        // digit i
                        addr @t0, tmp_buf
                        t1 = i
                        t1 += '0'
                        mem8[t0] = t1
                        a0 := out_pid
                        addr @a1, tmp_buf
                        a2 = 1
                        invoke pane_out_bytes

                        // kind
                        t0:32 = mem32[p_ptr + mux.Pane.kind]
                        if t0 == mux.PANE_AI then
                            addr @a1, msg_kind_ai
                        elseif t0 == mux.PANE_PROC then
                            addr @a1, msg_kind_proc
                        else
                            addr @a1, msg_kind_repl
                        end
                        a0 := out_pid
                        invoke pane_out_cstr

                        // active vs bg
                        addr @t0, mux_ctx
                        t1:32 = mem32[t0 + mux.MuxCtx.active_pane]
                        if i == t1 then
                            addr @a1, msg_st_active
                        else
                            addr @a1, msg_st_bg
                        end
                        a0 := out_pid
                        invoke pane_out_cstr

                        // "<cols>x<rows> (<x>,<y>) gen=<gen>\n"
                        a0:32 = mem32[p_ptr + mux.Pane.cols]
                        addr @a1, tmp_buf
                        invoke u64_to_dec
                        wpos = r0
                        addr @t0, tmp_buf
                        t1 = 'x'
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0:32 = mem32[p_ptr + mux.Pane.rows]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke u64_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = ' '
                        mem8[t0 + wpos] = t1
                        wpos += 1
                        t1 = '('
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0:32 = mem32[p_ptr + mux.Pane.x]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke u64_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = ','
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0:32 = mem32[p_ptr + mux.Pane.y]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke u64_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = ')'
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0 := out_pid
                        addr @a1, tmp_buf
                        a2 := wpos
                        invoke pane_out_bytes

                        a0 := out_pid
                        addr @a1, msg_gen_pre
                        invoke pane_out_cstr

                        a0:32 = mem32[p_ptr + mux.Pane.gen]
                        addr @a1, tmp_buf
                        invoke u64_to_dec
                        addr @t0, tmp_buf
                        t1 = 10
                        mem8[t0 + r0] = t1
                        r0 += 1
                        a0 := out_pid
                        addr @a1, tmp_buf
                        a2 := r0
                        invoke pane_out_bytes
                    end
                    i += 1
                end
            end
            ret
        end

    // cmd_do_mux(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) -> ret0=suppress_prompt
    align 4
    cmd_do_mux:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, sub_id @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                ap = a1
                alen = a2

                // No args or "on" -> enter ANSI mux TUI mode
                if alen == 0 then
                    goto .enter_mux
                end
                a0 := ap
                a1 := alen
                addr @a2, sub_on
                invoke match_word
                if r0 ~= 0 then
                .enter_mux:
                    addr @t0, mux_ctx
                    t1 = 1
                    mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                    mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                    mem32[t0 + mux.MuxCtx.force_full] = t1:32
                    invoke flush_mux_frame
                    r0 = 0
                    goto .done
                end

                // "off" -> return to clean line-console mode
                a0 := ap
                a1 := alen
                addr @a2, sub_off
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, mux_ctx
                    t1 = 0
                    mem32[t0 + mux.MuxCtx.mux_mode] = t1:32
                    addr @a0, msg_mux_off
                    invoke con_write_cstr
                    r0 = 0
                    goto .done
                end

                // "list"
                a0 := ap
                a1 := alen
                addr @a2, sub_list
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    invoke cmd_do_mux_list
                    r0 = 0
                    goto .done
                end

                // "split v" / "split h"
                a0 := ap
                a1 := alen
                addr @a2, sub_split
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 5
                    invoke skip_spaces
                    t1 = 0
                    if r0 <u alen then
                        t0 = mem8[ap + r0]
                        if t0 == 'h' then
                            t1 = 1
                        end
                    end
                    sub_id = t1
                    addr @a0, mux_ctx
                    a1 = mux.PANE_REPL
                    a2 := sub_id
                    invoke mux.mux_split
                    if r0 <s 0 then
                        a0 := pid
                        addr @a1, msg_mux_full
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    // New pane is now active! Report on new active pane (and print banner/prompt)
                    pid = r0
                    invoke broadcast_resize
                    a0 := pid
                    addr @a1, msg_mux_opened
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = pid
                    t1 += '0'
                    mem8[t0] = t1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 = 1
                    invoke pane_out_bytes
                    a0 := pid
                    if sub_id ~= 0 then
                        addr @a1, msg_mux_hsp
                    else
                        addr @a1, msg_mux_vsp
                    end
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // "focus <id>"
                a0 := ap
                a1 := alen
                addr @a2, sub_focus
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 5
                    invoke skip_spaces
                    if r0 >=u alen then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    a0 := ap
                    a0 += r0
                    a1 := alen
                    a1 -= r0
                    invoke parse_u32
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    sub_id = r0
                    addr @a0, mux_ctx
                    a1 := sub_id
                    invoke mux.mux_focus_id
                    if r0 <s 0 then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    a0 := sub_id
                    addr @a1, msg_mux_foc
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = sub_id
                    t1 += '0'
                    mem8[t0] = t1
                    t1 = 10
                    mem8[t0 + 1] = t1
                    a0 := sub_id
                    addr @a1, tmp_buf
                    a2 = 2
                    invoke pane_out_bytes
                    r0 = 0
                    goto .done
                end

                // "close"
                a0 := ap
                a1 := alen
                addr @a2, sub_close
                invoke match_word
                if r0 ~= 0 then
                    invoke close_active_pane_action
                    if r0 <s 0 then
                        a0 := pid
                        addr @a1, msg_mux_last
                        invoke pane_out_cstr
                    else
                        sub_id = r0
                        addr @t0, mux_ctx
                        pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                        a0 := pid
                        addr @a1, msg_mux_closed
                        invoke pane_out_cstr
                        addr @t0, tmp_buf
                        t1 = sub_id
                        t1 += '0'
                        mem8[t0] = t1
                        t1 = 10
                        mem8[t0 + 1] = t1
                        a0 := pid
                        addr @a1, tmp_buf
                        a2 = 2
                        invoke pane_out_bytes
                    end
                    r0 = 0
                    goto .done
                end

                // "snap <id>"
                a0 := ap
                a1 := alen
                addr @a2, sub_snap
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 4
                    invoke skip_spaces
                    if r0 >=u alen then
                        sub_id = pid
                    else
                        a0 := ap
                        a0 += r0
                        a1 := alen
                        a1 -= r0
                        invoke parse_u32
                        if r1 == 0 then
                            a0 := pid
                            addr @a1, msg_mux_badid
                            invoke pane_out_cstr
                            r0 = 0
                            goto .done
                        end
                        sub_id = r0
                    end
                    if sub_id >=u 4 then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    a0 := pid
                    addr @a1, msg_snap_hdr
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = sub_id
                    t1 += '0'
                    mem8[t0] = t1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 = 1
                    invoke pane_out_bytes
                    a0 := pid
                    addr @a1, msg_snap_hdr2
                    invoke pane_out_cstr

                    addr @a0, mux_ctx
                    a1 := sub_id
                    addr @a2, snap_buf
                    movi @a3, 8192
                    invoke mux.pane_snapshot
                    if r0 ~= 0 then
                        a0 := pid
                        addr @a1, snap_buf
                        a2 := r0
                        invoke pane_out_bytes
                    end
                    a0 := pid
                    addr @a1, msg_snap_end
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                a0 := pid
                addr @a1, msg_mux_usage
                invoke pane_out_cstr
                r0 = 0
            .done:
            end
            ret
        end

    // cmd_do_size(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_size:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, cols @ abi.s3, rows @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                ap = a1
                alen = a2
                a0 := ap
                a1 := alen
                invoke parse_u32
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_size_usage
                    invoke pane_out_cstr
                    goto .done
                end
                cols = r0
                a0 := ap
                a1 := alen
                a2 := r1
                invoke skip_spaces
                if r0 >=u alen then
                    a0 := pid
                    addr @a1, msg_size_usage
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := ap
                a0 += r0
                a1 := alen
                a1 -= r0
                invoke parse_u32
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_size_usage
                    invoke pane_out_cstr
                    goto .done
                end
                rows = r0

                addr @a0, mux_ctx
                a1 := cols
                a2 := rows
                invoke mux.mux_resize
                invoke broadcast_resize

                // Print clamped actual size
                a0 := pid
                addr @a1, msg_mux_size
                invoke pane_out_cstr
                addr @t0, mux_ctx
                a0:32 = mem32[t0 + mux.MuxCtx.host_cols]
                addr @a1, tmp_buf
                invoke u64_to_dec
                cols = r0
                addr @t0, tmp_buf
                t1 = 'x'
                mem8[t0 + cols] = t1
                cols += 1
                addr @t0, mux_ctx
                a0:32 = mem32[t0 + mux.MuxCtx.host_rows]
                addr @a1, tmp_buf
                a1 += cols
                invoke u64_to_dec
                cols += r0
                addr @t0, tmp_buf
                t1 = 10
                mem8[t0 + cols] = t1
                cols += 1
                a0 := pid
                addr @a1, tmp_buf
                a2 := cols
                invoke pane_out_bytes
            .done:
            end
            ret
        end

    // ========================================================================
    // Command Dispatcher
    // ========================================================================

    // dispatch_line(arg0=pane_id) -> ret0 = suppress_prompt (0 or 1)
    align 4
    dispatch_line:
        do
            let pid @ abi.s0, lbuf @ abi.s1, llen @ abi.s2, off @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                t0 = pid
                t0 <<= 7
                addr @t1, mux_panes
                t1 += t0
                llen:32 = mem32[t1 + mux.Pane.line_len]
                t0 = pid
                t0 <<= 8
                addr @lbuf, mux_lines
                lbuf += t0
                if llen == 0 then
                    r0 = 0
                    goto .done
                end
                t1 = 0
                mem8[lbuf + llen] = t1

                // Skip leading spaces
                a0 := lbuf
                a1 := llen
                a2 = 0
                invoke skip_spaces
                if r0 >=u llen then
                    r0 = 0
                    goto .done
                end
                lbuf += r0
                llen -= r0

                // Push into per-pane command history ring (SCRUB secrets for `ai config ...`!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ai
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    if r0 <u llen then
                        off = r0
                        a0 := lbuf
                        a0 += off
                        a1 := llen
                        a1 -= off
                        addr @a2, sub_config
                        invoke match_word
                        if r0 ~= 0 then
                            addr @a0, mux_ctx
                            a1 := pid
                            addr @a2, str_ai_redact
                            a3 = 20
                            invoke mux.mux_hist_push
                            goto .hist_done
                        end
                    end
                end
                addr @a0, mux_ctx
                a1 := pid
                a2 := lbuf
                a3 := llen
                invoke mux.mux_hist_push
            .hist_done:

                // 1. help
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_help
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_help
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // 2. status (async non-blocking round-trip to PID 1 overseer!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_status
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_status
                    a1 = 6
                    a2 := pid
                    a3 = 0
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 3. crash (deliberate NULL dereference -> FaultRecord & auto-respawn!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_crash
                invoke match_word
                if r0 ~= 0 then
                    t0 = 0
                    t1 = mem64[t0]
                    r0 = 0
                    goto .done
                end

                // 4. halt / power off (async power off -> overseer shuts down VM cleanly rc=33)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_halt
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_poff
                    a1 = 9
                    a2 := pid
                    a3 = 1
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_poff
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_poff
                    a1 = 9
                    a2 := pid
                    a3 = 1
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 5. uptime
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_uptime
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    invoke cmd_do_uptime
                    r0 = 0
                    goto .done
                end

                // 6. history
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_history
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    invoke cmd_do_history
                    r0 = 0
                    goto .done
                end

                // 7. ask <rng|blk> (async live capability brokering with overseer!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ask
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    if r0 >=u llen then
                        a0 := pid
                        addr @a1, msg_ask_usage
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    a0 := lbuf
                    a1 := llen
                    a2 := pid
                    a3 = 0
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 8. mux [...]
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_mux
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_mux
                    goto .done
                end

                // 9. size <cols> <rows>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_size
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 4
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_size
                    r0 = 0
                    goto .done
                end

                // 10. lua <expr> (Wave-2 Kahlua hook)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_lua
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke shell_eval_kahlua
                    r0 = 0
                    goto .done
                end

                // 11. ai <config | mock | cancel | prompt>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ai
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_ai
                    r0 = 0
                    goto .done
                end

                // 12. net <status | dns <host> | time [ip] [port]> (non-blocking netd v2 IPC)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_net
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_net
                    goto .done
                end

                a0 := pid
                addr @a1, msg_unknown
                invoke pane_out_cstr
                r0 = 0
            .done:
            end
            ret
        end

    // ========================================================================
    // Input State Machine (Ctrl-A prefix, Ctrl-C, 25 ms ESC disambiguation)
    // ========================================================================

    // handle_input_byte(arg0=bch)
    align 4
    handle_input_byte:
        do
            let bch @ abi.s0, pid @ abi.s1, p_ptr @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                bch = a0
                addr @t0, mux_ctx
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]

                // ---- 1. Ctrl-A prefix dispatch ----
                addr @t0, ctrl_a_pending
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t1 = 0
                    mem64[t0] = t1
                    if bch == 'v' then
                        addr @a0, mux_ctx
                        a1 = mux.PANE_REPL
                        a2 = 0
                        invoke mux.mux_split
                        if r0 >=s 0 then
                            pid = r0
                            invoke broadcast_resize
                            a0 := pid
                            invoke emit_prompt
                        end
                        addr @t0, mux_ctx
                        t1 = 1
                        mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                        mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                        mem32[t0 + mux.MuxCtx.force_full] = t1:32
                        invoke flush_mux_frame
                        goto .done
                    elseif bch == 'h' then
                        addr @a0, mux_ctx
                        a1 = mux.PANE_REPL
                        a2 = 1
                        invoke mux.mux_split
                        if r0 >=s 0 then
                            pid = r0
                            invoke broadcast_resize
                            a0 := pid
                            invoke emit_prompt
                        end
                        addr @t0, mux_ctx
                        t1 = 1
                        mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                        mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                        mem32[t0 + mux.MuxCtx.force_full] = t1:32
                        invoke flush_mux_frame
                        goto .done
                    elseif bch == 'm' then
                        addr @t0, mux_ctx
                        t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                        if t1 == 0 then
                            t1 = 1
                            mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                            mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                            mem32[t0 + mux.MuxCtx.force_full] = t1:32
                            invoke flush_mux_frame
                        else
                            t1 = 0
                            mem32[t0 + mux.MuxCtx.mux_mode] = t1:32
                            addr @a0, msg_mux_off
                            invoke con_write_cstr
                            addr @a0, msg_prompt
                            invoke con_write_cstr
                        end
                        goto .done
                    elseif bch == 'q' then
                        addr @t0, mux_ctx
                        t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                        if t1 ~= 0 then
                            t1 = 0
                            mem32[t0 + mux.MuxCtx.mux_mode] = t1:32
                            addr @a0, msg_mux_off
                            invoke con_write_cstr
                            addr @a0, msg_prompt
                            invoke con_write_cstr
                        end
                        goto .done
                    elseif bch == 'n' then
                        addr @a0, mux_ctx
                        a1 = 1
                        invoke mux.mux_focus_cycle
                        invoke arm_draw_timer
                        goto .done
                    elseif bch == 'p' then
                        addr @a0, mux_ctx
                        a1 = -1
                        invoke mux.mux_focus_cycle
                        invoke arm_draw_timer
                        goto .done
                    elseif bch == 'a' then
                        addr @a0, mux_ctx
                        invoke mux.mux_find_or_open_ai
                        invoke arm_draw_timer
                        goto .done
                    elseif bch == 'x' then
                        invoke close_active_pane_action
                        invoke flush_mux_frame
                        goto .done
                    elseif bch == '?' then
                        a0 := pid
                        addr @a1, msg_mux_keys
                        invoke pane_out_cstr
                        goto .done
                    elseif bch == 1 then
                        // Ctrl-A Ctrl-A -> send literal 0x01 to focused pane!
                        goto .forward_pane
                    else
                        goto .done
                    end
                end

                // ---- 2. ESC / CSI disambiguation (25 ms timer) ----
                addr @t0, esc_state
                t1 = mem64[t0]
                if t1 == 1 then
                    // Cancel pending 25 ms ESC timer
                    addr @a0, esc_timer_req
                    a2 = mem64[a0]
                    if a2 ~= 0 then
                        t1 = 0
                        mem64[a0] = t1
                        a0 = sc.SYS_PORT_CANCEL
                        addr @t0, port_h
                        a1 = mem64[t0]
                        invoke usys.u_syscall5
                    end
                    addr @t0, esc_state
                    if bch == '[' then
                        t1 = 2
                        mem64[t0] = t1
                        goto .done
                    else
                        t1 = 0
                        mem64[t0] = t1
                    end
                elseif t1 == 2 then
                    // Consume CSI params until final byte 0x40..0x7E
                    if bch >=u 0x40 then
                        if bch <=u 0x7e then
                            t1 = 0
                            mem64[t0] = t1
                        end
                    end
                    goto .done
                end

                // ---- 3. Global control keys ----
                if bch == 1 then
                    // Ctrl-A prefix!
                    addr @t0, ctrl_a_pending
                    t1 = 1
                    mem64[t0] = t1
                    goto .done
                elseif bch == 3 then
                    // Ctrl-C: CON_OP_CANCEL to child proc, or cancel current line
                    t0 = pid
                    t0 <<= 7
                    addr @p_ptr, mux_panes
                    p_ptr += t0
                    t0 = mem64[p_ptr + mux.Pane.h_ctl]
                    if t0 ~= 0 then
                        addr @t0, cancel_seq
                        t1 = mem64[t0]
                        t1 += 1
                        mem64[t0] = t1
                        a0 := pid
                        a1 = pcon.CON_OP_CANCEL
                        a2 = 0
                        a3 = 0
                        a4 := t1
                        invoke send_pane_ctrl
                    else
                        t1 = 0
                        mem32[p_ptr + mux.Pane.line_len] = t1:32
                        a0 := pid
                        addr @a1, msg_ctrl_c
                        invoke pane_out_cstr
                        a0 := pid
                        invoke emit_prompt
                    end
                    goto .done
                elseif bch == 27 then
                    // Bare ESC: arm 25 ms disambiguation timer
                    addr @t0, esc_state
                    t1 = 1
                    mem64[t0] = t1
                    invoke uuser.g_clock_mono
                    movi @t1, ESC_DISAMBIG_NS
                    r0 += t1
                    a0 = sc.SYS_PORT_TIMER
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 := r0
                    a3 = KEY_TIMER_ESC
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, esc_timer_req
                        mem64[t0] = r0
                    end
                    goto .done
                end

                // ---- 4. Forward raw bytes to child PANE_PROC if attached ----
            .forward_pane:
                t0 = pid
                t0 <<= 7
                addr @p_ptr, mux_panes
                p_ptr += t0
                t0 = mem64[p_ptr + mux.Pane.h_io]
                if t0 ~= 0 then
                    addr @a2, one_byte
                    mem8[a2] = bch
                    a0 = sc.SYS_STREAM_WRITE
                    a1 = mem64[p_ptr + mux.Pane.h_io]
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    goto .done
                end

                // ---- 5. Interactive line editing for built-in REPL / AI pane ----
                if bch == 13 then
                    goto .do_enter
                elseif bch == 10 then
                .do_enter:
                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    a0 := pid
                    invoke dispatch_line
                    // Reset line_len of the pane that ran the command
                    t1 = 0
                    mem32[p_ptr + mux.Pane.line_len] = t1:32
                    if r0 == 0 then
                        addr @t0, mux_ctx
                        a0:32 = mem32[t0 + mux.MuxCtx.active_pane]
                        invoke emit_prompt
                    end
                elseif bch == 8 then
                    goto .do_bs
                elseif bch == 127 then
                .do_bs:
                    t1:32 = mem32[p_ptr + mux.Pane.line_len]
                    if t1 ~= 0 then
                        t1 -= 1
                        mem32[p_ptr + mux.Pane.line_len] = t1:32
                        a0 := pid
                        addr @a1, msg_bs
                        invoke pane_out_cstr
                    end
                elseif bch >=u 32 then
                    if bch <=u 126 then
                        t1:32 = mem32[p_ptr + mux.Pane.line_len]
                        if t1 <u 255 then
                            t0 = pid
                            t0 <<= 8
                            addr @a0, mux_lines
                            a0 += t0
                            mem8[a0 + t1] = bch
                            t1 += 1
                            mem32[p_ptr + mux.Pane.line_len] = t1:32
                            addr @a1, one_byte
                            mem8[a1] = bch
                            a0 := pid
                            a2 = 1
                            invoke pane_out_bytes
                        end
                    end
                end
            .done:
            end
            ret
        end

    // drain_console() — non-blocking drain of H_SHELL_CONSOLE RX
    align 4
    drain_console:
        do
            let nread @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, pcon.H_SHELL_CONSOLE
                addr @a2, rx_chunk
                a3 = 64
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    a0 = sc.SYS_PROC_EXIT
                    a1 = 1
                    invoke usys.u_syscall5
                end
                nread = r0
                idx = 0
                while idx <u nread do
                    addr @t0, rx_chunk
                    a0 = mem8[t0 + idx]
                    invoke handle_input_byte
                    idx += 1
                end
                goto .loop
            .done:
            end
            ret
        end

    // ========================================================================
    // Entry Point & Single Non-Blocking Port Event Loop
    // ========================================================================

_start:
    do
        let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, key @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        // 0. Probe optional pre-wired H_SHELL_AGENT (Slot 5) & H_SHELL_NETD (Slot 6) BEFORE creating our Port!
        addr @t0, agent_last_ch
        t1 = 10
        mem64[t0] = t1

        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_SHELL_AGENT
        a2 = 0
        invoke usys.u_syscall5
        addr @t0, has_agent
        if r1 == err.OK then
            t1 = 1
        else
            t1 = 0
        end
        mem64[t0] = t1

        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_SHELL_NETD
        a2 = 0
        invoke usys.u_syscall5
        addr @t0, netd_ok
        if r1 == err.OK then
            t1 = 1
        else
            t1 = 0
        end
        mem64[t0] = t1

        // 1. Create single event Port (capacity 32)
        a0 = sc.SYS_PORT_CREATE
        movi @a1, pcon.H_SLOT_SELF_JOB
        a2 = 32
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        // 2. Bind H_SHELL_CONSOLE (SIG_READABLE, key=1)
        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, pcon.H_SHELL_CONSOLE
        a3 = ipc.SIG_READABLE
        a4 = KEY_CONSOLE
        a5 = 0
        invoke usys.u_syscall5

        // 3. Bind H_SHELL_OVERSEER (SIG_READABLE, key=2)
        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, pcon.H_SHELL_OVERSEER
        a3 = ipc.SIG_READABLE
        a4 = KEY_OVERSEER
        a5 = 0
        invoke usys.u_syscall5

        // 4. Bind optional H_SHELL_AGENT (SIG_READABLE, key=3) only if pre-wired
        addr @t0, has_agent
        t1 = mem64[t0]
        if t1 ~= 0 then
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_SHELL_AGENT
            a3 = ipc.SIG_READABLE
            a4 = KEY_AGENT
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                addr @t0, has_agent
                t1 = 0
                mem64[t0] = t1
            end
        end

        // 4b. Bind optional H_SHELL_NETD (SIG_READABLE | SIG_PEER_CLOSED, key=6) only if pre-wired
        addr @t0, netd_ok
        t1 = mem64[t0]
        if t1 ~= 0 then
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_SHELL_NETD
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_NETD
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                addr @t0, netd_ok
                t1 = 0
                mem64[t0] = t1
            end
        end

        // 5b. Initialize Kahlua Lua 5.5 VM backed by a 256 KiB VmObj heap!
        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, pcon.H_SLOT_SELF_JOB
        movi @a2, 262144
        a3 = 0
        invoke usys.u_syscall5
        if r1 == err.OK then
            movi @a0, pcon.H_SLOT_SELF_SPACE
            a1 = 0
            a2 := r0
            a3 = 0
            movi @a4, 262144
            a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
            invoke usys.u_sys_vm_map
            if r1 == err.OK then
                addr @a0, kahlua_vm
                a1 := r0
                movi @a2, 262144
                invoke klua.kahlua_init
                if r0 == 0 then
                    addr @a0, kahlua_vm
                    addr @a1, shell_kahlua_host_dispatch
                    invoke klua.kahlua_set_host_dispatch
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_mcnt
                    a2 = 9
                    a3 = 100
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_mspl
                    a2 = 9
                    a3 = 101
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_up
                    a2 = 10
                    a3 = 102
                    invoke klua.kahlua_register_native
                    addr @t0, kahlua_ready
                    t1 = 1
                    mem64[t0] = t1
                end
            end
        end

        // 5. Wire MuxCtx pointers & initialize 4-pane multiplexer (starts in clean line mode!)
        addr @t0, mux_ctx
        addr @t1, mux_panes
        mem64[t0 + mux.MuxCtx.panes]     = t1
        addr @t1, mux_cells
        mem64[t0 + mux.MuxCtx.cells]     = t1
        addr @t1, mux_scroll
        mem64[t0 + mux.MuxCtx.scroll]    = t1
        addr @t1, mux_vts
        mem64[t0 + mux.MuxCtx.vts]       = t1
        addr @t1, mux_front
        mem64[t0 + mux.MuxCtx.front_buf] = t1
        addr @t1, mux_back
        mem64[t0 + mux.MuxCtx.back_buf]  = t1
        addr @t1, mux_lines
        mem64[t0 + mux.MuxCtx.lines]     = t1
        addr @t1, mux_hists
        mem64[t0 + mux.MuxCtx.hists]     = t1

        addr @a0, mux_ctx
        invoke mux.mux_init

        // 6. Print initial banner & prompt to pane #0 (clean line-console mode -> zero ANSI!)
        a0 = 0
        addr @a1, msg_banner
        invoke pane_out_cstr
        a0 = 0
        invoke emit_prompt

        // 7. Single Non-Blocking Port Event Loop (0% CPU idle in SYS_PORT_WAIT!)
    .event_loop:
        invoke drain_console
        invoke drain_overseer
        invoke drain_agent
        invoke drain_netd

        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 8
        a4 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            goto .event_loop
        end
        drained = r0
        i = 0
        while i <u drained do
            ev_ptr = i
            ev_ptr <<= 6                            // PortEvent.SIZE == 64
            addr @t0, ev_buf
            ev_ptr += t0
            key = mem64[ev_ptr + ipc.PortEvent.user_key]

            if key == KEY_CONSOLE then
                invoke drain_console
            elseif key == KEY_OVERSEER then
                invoke drain_overseer
            elseif key == KEY_AGENT then
                invoke drain_agent
            elseif key == KEY_NETD then
                invoke drain_netd
            elseif key == KEY_TIMER_DRAW then
                addr @t0, draw_timer_armed
                t1 = 0
                mem64[t0] = t1
                invoke flush_mux_frame
            elseif key == KEY_TIMER_ESC then
                addr @t0, esc_timer_req
                t1 = 0
                mem64[t0] = t1
                addr @t0, esc_state
                t1 = mem64[t0]
                if t1 == 1 then
                    t1 = 0
                    mem64[t0] = t1
                end
            elseif key >=u KEY_PANE_IO_BASE then
                if key <u KEY_PANE_CTL_BASE then
                    a0 = key
                    a0 -= KEY_PANE_IO_BASE
                    invoke drain_child_pane_io
                elseif key <u KEY_PANE_PROC_BASE then
                    a0 = key
                    a0 -= KEY_PANE_CTL_BASE
                    invoke drain_child_pane_ctl
                else
                    a0 = key
                    a0 -= KEY_PANE_PROC_BASE
                    if a0 <u 4 then
                        addr @a1, msg_mux_exited
                        invoke pane_out_cstr
                    end
                end
            end
            i += 1
        end
        goto .event_loop
    end

emit uuser.text
emit vt.text
emit ansi.text
emit mux.text
emit klua.text
end
