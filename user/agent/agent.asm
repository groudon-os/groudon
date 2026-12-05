// user/agent/agent.asm — Groudon Isolated AI Agent Harness (GEX_KIND_USER, 100% PIC, Dual-Arch)
// Strict Capability Isolation:
//   - Holds ZERO physical console handles and ZERO writable workspace handles!
//   - Pre-wired handle slots:
//       Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Bounded Agent Job,
//       Slot 3 = H_SHELL_CHAN (ChannelEnd speaking user/lib/proto_agent.asm),
//       Slot 4 = optional H_NETD_CHAN (ChannelEnd speaking user/lib/proto_netd.asm)

import "l0/types.asm" as typ
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys
import "user/lib/proto_agent.asm" as pag
import "user/lib/proto_netd.asm" as pnet
import "user/agent/sse.asm" as sse
import "user/agent/agent_core.asm" as core

if_arch x86
    bits 64
end

export _start

H_SELF_PROC  = (1 << 16) | 0
H_SELF_SPACE = (1 << 16) | 1
H_SELF_JOB   = (1 << 16) | 2
H_SHELL_CHAN = (1 << 16) | 3
H_NETD_CHAN  = (1 << 16) | 4

KEY_SHELL      = 1
KEY_NET_STREAM = 2
KEY_TIMER      = 3
KEY_NETD       = 4

region bss, write, nobits, align=16
    port_h:        reserve u64
    net_stream_h:  reserve u64
    timer_req_id:  reserve u64
    net_req_seq:   reserve u64
    ev_buf:        reserve u8[ipc.PortEvent.SIZE]
    chan_desc:     reserve u8[ipc.ChanMsgDesc.SIZE]
    chan_h_rx:     reserve u64[8]
    rx_frame:      reserve u8[4096]
    net_rx_buf:    reserve u8[2048]
    net_req:       reserve u8[pnet.NetReqHdr.SIZE]
    net_resp:      reserve u8[pnet.NetRespHdr.SIZE]
    sse_consumed:  reserve u64
    sse_out_len:   reserve u64

    agent_st:      reserve u8[core.AgentState.SIZE]
    sse_st:        reserve u8[sse.SseParser.SIZE]
    ctx_entries:   reserve u8[512]
    ctx_arena:     reserve u8[65536]
    tx_slots:      reserve u8[32768]
    tx_lens:       reserve u64[8]
    http_req_buf:  reserve u8[16384]
    scratch_buf:   reserve u8[4096]

    sse_hdr_buf:   reserve u8[256]
    sse_line_buf:  reserve u8[4096]
    sse_data_buf:  reserve u8[4096]
    sse_out_buf:   reserve u8[4096]
    sse_tool_buf:  reserve u8[2176]
end

region text, exec, align=16

    // abort_net_stream() — aborts & closes active TCP ByteStream if open
    align 4
    abort_net_stream:
        do
            let sh @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, net_stream_h
                sh = mem64[t0]
                if sh ~= 0 then
                    t1 = 0
                    mem64[t0] = t1
                    a0 = sc.SYS_STREAM_HALF_CLOSE
                    a1 := sh
                    a2 = ipc.STREAM_ABORT
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := sh
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // cancel_active_timer() — cancels armed port_timer if active
    align 4
    cancel_active_timer:
        do
            let rid @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, timer_req_id
                rid = mem64[t0]
                if rid ~= 0 then
                    t1 = 0
                    mem64[t0] = t1
                    a0 = sc.SYS_PORT_CANCEL
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 := rid
                    a3 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // send_shell_frame(a0=ptr, a1=len) — sends framed AgentFrameHdr+payload on H_SHELL_CHAN
    align 4
    send_shell_frame:
        do
            let ptr @ abi.s0, flen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                ptr = a0
                flen = a1
                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = ptr
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = flen:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, H_SHELL_CHAN
                addr @a2, chan_desc
                invoke usys.u_syscall5
            end
            ret
        end

    // netd_connect_and_send() — sends NETD_OP_CONNECT on Slot 4, binds ByteStream, writes HTTP POST
    align 4
    netd_connect_and_send:
        do
            let sh @ abi.s0, woff @ abi.s1, wtot @ abi.s2, tries @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                invoke abort_net_stream

                // Build NetReqHdr (16 B)
                addr @t0, net_req
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetReqHdr.magic] = t1:32
                t1 = pnet.NETD_OP_CONNECT
                mem16[t0 + pnet.NetReqHdr.op] = t1
                addr @a0, agent_st
                t1 = mem32[a0 + core.AgentState.http_port]
                mem16[t0 + pnet.NetReqHdr.port] = t1
                t1 = mem32[a0 + core.AgentState.http_ipv4_be]
                mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                addr @a1, net_req_seq
                t1 = mem64[a1]
                t1 += 1
                mem64[a1] = t1
                mem32[t0 + pnet.NetReqHdr.req_id] = t1:32

                // Send NetReqHdr on H_NETD_CHAN
                addr @t0, chan_desc
                addr @t1, net_req
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = pnet.NetReqHdr.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, H_NETD_CHAN
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .conn_err
                end

                // Wait for NetRespHdr + moved ByteStream handle
                tries = 0
            .wait_netd:
                addr @t0, chan_h_rx
                t1 = 0
                mem64[t0] = t1
                addr @t0, chan_desc
                addr @t1, net_resp
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = pnet.NetRespHdr.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, chan_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, H_NETD_CHAN
                addr @a2, chan_desc
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    tries += 1
                    movi @t1, 5000
                    if tries >=u t1 then
                        goto .conn_err
                    end
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .wait_netd
                end
                if r1 ~= err.OK then
                    goto .conn_err
                end

                // Verify NetRespHdr.status == 0 and handle != 0
                addr @t0, net_resp
                t1 = mem32[t0 + pnet.NetRespHdr.status]
                if t1 ~= 0 then
                    goto .conn_err
                end
                addr @t0, chan_h_rx
                sh = mem64[t0]
                if sh == 0 then
                    goto .conn_err
                end

                addr @t0, net_stream_h
                mem64[t0] = sh

                // Bind TCP ByteStream to single Port (SIG_READABLE | SIG_PEER_CLOSED, key=KEY_NET_STREAM)
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                a2 := sh
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_NET_STREAM
                a5 = 0
                invoke usys.u_syscall5

                // Initialize incremental HTTP + Chunked + SSE parser
                addr @a0, sse_st
                addr @a1, sse_hdr_buf
                addr @a2, sse_line_buf
                addr @a3, sse_data_buf
                addr @a4, sse_out_buf
                addr @a5, sse_tool_buf
                invoke sse.sse_init

                // Write full HTTP/1.1 POST request into TCP ByteStream
                addr @t0, agent_st
                wtot = mem64[t0 + core.AgentState.http_req_len]
                woff = 0
            .wr_lp:
                if woff >=u wtot then
                    goto .done
                end
                a0 = sc.SYS_STREAM_WRITE
                a1 := sh
                addr @a2, http_req_buf
                a2 += woff
                a3 := wtot
                a3 -= woff
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .wr_lp
                end
                if r1 ~= err.OK then
                    invoke abort_net_stream
                    goto .conn_err
                end
                woff += r0
                goto .wr_lp

            .conn_err:
                addr @a0, agent_st
                invoke core.agent_on_net_connect_err
            .done:
            end
            ret
        end

    // flush_actions() — executes all pending side-effects requested by agent_core
    align 4
    flush_actions:
        do
            let ms @ abi.s0, deadline @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
            .again:
                addr @t0, agent_st
                t1 = mem32[t0 + core.AgentState.want_timer_cancel]
                if t1 ~= 0 then
                    t1 = 0
                    mem32[t0 + core.AgentState.want_timer_cancel] = t1:32
                    invoke cancel_active_timer
                end

                addr @t0, agent_st
                t1 = mem32[t0 + core.AgentState.want_net_abort]
                if t1 ~= 0 then
                    t1 = 0
                    mem32[t0 + core.AgentState.want_net_abort] = t1:32
                    invoke abort_net_stream
                end

                // Drain all queued outbound AgentFrameHdr frames to H_SHELL_CHAN
            .tx_lp:
                addr @a0, agent_st
                invoke core.agent_pop_tx_frame
                if r0 ~= 0 then
                    a0 := r0
                    a1 := r1
                    invoke send_shell_frame
                    goto .tx_lp
                end

                // Initiate NETD_OP_CONNECT if requested
                addr @t0, agent_st
                t1 = mem32[t0 + core.AgentState.want_net_connect]
                if t1 ~= 0 then
                    t1 = 0
                    mem32[t0 + core.AgentState.want_net_connect] = t1:32
                    invoke netd_connect_and_send
                    goto .again
                end

                // Arm port_timer if requested
                addr @t0, agent_st
                ms = mem64[t0 + core.AgentState.want_timer_ms]
                if ms ~= 0 then
                    t1 = 0
                    mem64[t0 + core.AgentState.want_timer_ms] = t1
                    invoke cancel_active_timer
                    invoke usys.u_clock_monotonic
                    // deadline = now + ms * 1_000_000
                    movi @t1, 1000000
                    ms *= t1
                    deadline := r0
                    deadline += ms
                    a0 = sc.SYS_PORT_TIMER
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 := deadline
                    a3 = KEY_TIMER
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, timer_req_id
                        mem64[t0] = r0
                    end
                end
            end
            ret
        end

    // drain_shell() — reads all available frames from H_SHELL_CHAN
    align 4
    drain_shell:
        do
            let n @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
            .lp:
                addr @t0, chan_desc
                addr @t1, rx_frame
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                movi @t1, 4096
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, chan_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, H_SHELL_CHAN
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                n := r0
                addr @a0, agent_st
                addr @a1, rx_frame
                a2 := n
                invoke core.agent_on_shell_frame
                invoke flush_actions
                goto .lp
            .done:
            end
            ret
        end

    // drain_net_stream() — reads incoming HTTP/SSE bytes and feeds sse_step -> agent_on_sse_event
    align 4
    drain_net_stream:
        do
            let sh @ abi.s0, nread @ abi.s1, pos @ abi.s2, ev @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            .rd_lp:
                addr @t0, net_stream_h
                sh = mem64[t0]
                if sh == 0 then
                    goto .done
                end
                a0 = sc.SYS_STREAM_READ
                a1 := sh
                addr @a2, net_rx_buf
                movi @a3, 2048
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    goto .done
                end
                if r1 ~= err.OK then
                    addr @a0, agent_st
                    invoke core.agent_on_net_eof
                    invoke flush_actions
                    goto .done
                end
                nread := r0
                if nread == 0 then
                    addr @a0, agent_st
                    invoke core.agent_on_net_eof
                    invoke flush_actions
                    goto .done
                end

                pos = 0
            .sse_lp:
                if pos >=u nread then
                    goto .rd_lp
                end
                addr @a0, sse_st
                addr @a1, net_rx_buf
                a1 += pos
                a2 := nread
                a2 -= pos
                addr @a3, sse_consumed
                addr @a4, sse_out_len
                invoke sse.sse_step
                ev := r0

                addr @t0, sse_consumed
                t1 = mem64[t0]
                pos += t1

                if ev ~= sse.SSE_EV_NEED_MORE then
                    addr @a0, agent_st
                    a1 := ev
                    addr @a2, sse_out_buf
                    addr @t0, sse_out_len
                    a3 = mem64[t0]
                    invoke core.agent_on_sse_event
                    invoke flush_actions
                    // If stream was closed by tool call / done / err, stop reading
                    addr @t0, net_stream_h
                    t1 = mem64[t0]
                    if t1 == 0 then
                        goto .done
                    end
                    goto .sse_lp
                end
                goto .rd_lp
            .done:
            end
            ret
        end

_start:
    do
        let has_netd @ abi.s0, ev_kind @ abi.s1, ev_key @ abi.s2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        // 1. Create single event Port
        a0 = sc.SYS_PORT_CREATE
        movi @a1, H_SELF_JOB
        a2 = 32
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        // 2. Bind H_SHELL_CHAN (Slot 3) to Port
        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, H_SHELL_CHAN
        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
        a4 = KEY_SHELL
        a5 = 0
        invoke usys.u_syscall5

        // 3. Probe optional H_NETD_CHAN (Slot 4) via SYS_HANDLE_INSPECT
        has_netd = 0
        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, H_NETD_CHAN
        invoke usys.u_syscall5
        if r1 == err.OK then
            has_netd = 1
        end

        // 4. Initialize AgentState in BSS
        addr @a0, agent_st
        a1 := has_netd
        addr @a2, ctx_entries
        addr @a3, ctx_arena
        addr @a4, tx_slots
        addr @a5, tx_lens
        invoke core.agent_init

        addr @a0, agent_st
        addr @a1, http_req_buf
        addr @a2, scratch_buf
        invoke core.agent_init_bufs

        // 5. Single Port Event Loop (0% CPU idle in SYS_PORT_WAIT)
    .main_loop:
        invoke drain_shell
        invoke drain_net_stream

        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            goto .main_loop
        end

        addr @t0, ev_buf
        ev_kind = mem16[t0 + ipc.PortEvent.kind]
        ev_key = mem64[t0 + ipc.PortEvent.user_key]

        if ev_kind == ipc.PORT_EV_TIMER then
            addr @t0, timer_req_id
            t1 = 0
            mem64[t0] = t1
            addr @a0, agent_st
            invoke core.agent_on_timer
            invoke flush_actions
            goto .main_loop
        end

        if ev_key == KEY_SHELL then
            invoke drain_shell
            addr @t0, ev_buf
            t1 = mem64[t0 + ipc.PortEvent.result0]
            t1 &= ipc.SIG_PEER_CLOSED
            if t1 ~= 0 then
                invoke abort_net_stream
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            goto .main_loop
        end

        goto .main_loop
    end

emit usys.text
emit sse.text
emit core.text
end
