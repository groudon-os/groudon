// user/agent/agent.asm — Groudon Isolated AI Agent Harness (GEX_KIND_USER, 100% PIC, Dual-Arch)
// Pure Single-Port Non-Blocking Network State Machine (ZERO busy yield-polling!)
// Strict Capability Isolation:
//   - Holds ZERO physical console handles and ZERO writable workspace handles!
//   - Pre-wired handle slots (user/lib/proto_con.asm):
//       Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Bounded Agent Job,
//       Slot 3 = H_AGENT_SHELL (ChannelEnd speaking user/lib/proto_agent.asm v2),
//       Slot 4 = optional H_AGENT_NETD (ChannelEnd speaking user/lib/proto_netd.asm v2)

import "l0/types.asm" as typ
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys
import "user/lib/proto_con.asm" as pcon
import "user/lib/proto_agent.asm" as pag
import "user/lib/proto_netd.asm" as pnet
import "user/agent/sse.asm" as sse
import "user/agent/agent_core.asm" as core

if_arch x86
    bits 64
end

export _start

// Single-Port correlation keys
KEY_SHELL = 1
KEY_NETD  = 2
KEY_TCP   = 3
KEY_TIMER = 4

// Non-blocking network lifecycle states
NET_ST_IDLE    = 0
NET_ST_DNS     = 1
NET_ST_CONNECT = 2
NET_ST_SEND    = 3
NET_ST_READ    = 4

HTTP_IDLE_TIMEOUT_MS = 30000

region bss, write, nobits, align=16
    port_h:              reserve u64
    has_netd_v:          reserve u64
    tcp_stream_h:        reserve u64
    active_timer_req_id: reserve u64
    net_state:           reserve u32
    shell_tx_blocked:    reserve u32
    net_req_seq:         reserve u32
    cur_net_req_id:      reserve u32
    resolved_ip:         reserve u32
    pad_net:             reserve u32
    http_tx_off:         reserve u64
    http_tx_len:         reserve u64
    tcp_rx_pos:          reserve u64
    tcp_rx_len:          reserve u64

    ev_buf:              reserve u8[ipc.PortEvent.SIZE]
    chan_desc:           reserve u8[ipc.ChanMsgDesc.SIZE]
    chan_h_rx:           reserve u64[8]
    rx_frame:            reserve u8[4096]
    net_rx_buf:          reserve u8[2048]
    net_req_buf:         reserve u8[256]
    net_resp_buf:        reserve u8[64]
    sse_consumed:        reserve u64
    sse_out_len:         reserve u64

    agent_st:            reserve u8[core.AgentState.SIZE]
    sse_st:              reserve u8[sse.SseParser.SIZE]
    ctx_entries:         reserve u8[512]
    ctx_arena:           reserve u8[65536]
    tx_slots:            reserve u8[32768]
    tx_lens:             reserve u64[8]
    http_req_buf:        reserve u8[16384]
    scratch_buf:         reserve u8[4096]

    sse_hdr_buf:         reserve u8[256]
    sse_line_buf:        reserve u8[4096]
    sse_data_buf:        reserve u8[4096]
    sse_out_buf:         reserve u8[4096]
    sse_tool_buf:        reserve u8[2176]
end

region text, exec, align=16

    // close_handles_range(a0=arr_ptr, a1=start_idx, a2=end_idx)
    // Immediately SYS_HANDLE_CLOSE every non-zero handle in arr[start_idx..end_idx).
    align 4
    close_handles_range:
        do
            let arr @ abi.s0, idx @ abi.s1, lim @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                arr = a0
                idx = a1
                lim = a2
                while idx <u lim do
                    t0 := idx
                    t0 <<= 3
                    t0 += arr
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        a0 = 0
                        mem64[t0] = a0
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := t1
                        invoke usys.u_syscall5
                    end
                    idx += 1
                end
            end
            ret
        end

    // cancel_active_timer() — cancels armed port timer if active
    align 4
    cancel_active_timer:
        do
            let rid @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, active_timer_req_id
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

    // arm_timer_ms(a0=ms) — cancels previous timer and arms new KEY_TIMER deadline
    align 4
    arm_timer_ms:
        do
            let ms @ abi.s0, deadline @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                ms = a0
                invoke cancel_active_timer
                invoke usys.u_clock_monotonic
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
                    addr @t0, active_timer_req_id
                    mem64[t0] = r0
                end
            end
            ret
        end

    // send_netd_cancel(a0=target_req_id) — sends 24 B NETD_OP_CANCEL on H_AGENT_NETD
    align 4
    send_netd_cancel:
        do
            let target_id @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                target_id = a0
                if target_id == 0 then
                    goto .done
                end
                addr @t0, has_netd_v
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

                // Increment sequence for cancel request
                addr @t0, net_req_seq
                t1 = mem32[t0]
                t1 += 1
                mem32[t0] = t1:32

                // Build 24 B NetReqHdr(NETD_OP_CANCEL, arg0=target_req_id)
                addr @t0, net_req_buf
                mem32[t0 + pnet.NetReqHdr.req_id] = t1:32
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetReqHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetReqHdr.version] = t1
                t1 = pnet.NETD_OP_CANCEL
                mem16[t0 + pnet.NetReqHdr.op] = t1
                t1 = 0
                mem16[t0 + pnet.NetReqHdr.port] = t1
                mem16[t0 + pnet.NetReqHdr.flags] = t1
                mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                mem32[t0 + pnet.NetReqHdr.arg0] = target_id:32

                addr @t0, chan_desc
                addr @t1, net_req_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = pnet.NetReqHdr.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_AGENT_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    // abort_net_lifecycle() — closes tcp_stream (if open), cancels in-flight DNS/CONNECT, resets state to IDLE
    align 4
    abort_net_lifecycle:
        do
            let sh @ abi.s0, st @ abi.s1, old_rid @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                // 1. Close active TCP ByteStream if open
                addr @t0, tcp_stream_h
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

                // 2. If in NET_ST_DNS or NET_ST_CONNECT, send NETD_OP_CANCEL for cur_net_req_id
                addr @t0, net_state
                st = mem32[t0]
                addr @t0, cur_net_req_id
                old_rid = mem32[t0]
                t1 = 0
                mem32[t0] = t1:32

                if st == NET_ST_DNS then
                    a0 := old_rid
                    invoke send_netd_cancel
                elseif st == NET_ST_CONNECT then
                    a0 := old_rid
                    invoke send_netd_cancel
                end

                // 3. Reset all network state machine fields
                t1 = NET_ST_IDLE
                addr @t0, net_state
                mem32[t0] = t1:32
                t1 = 0
                addr @t0, http_tx_off
                mem64[t0] = t1
                addr @t0, http_tx_len
                mem64[t0] = t1
                addr @t0, tcp_rx_pos
                mem64[t0] = t1
                addr @t0, tcp_rx_len
                mem64[t0] = t1
            end
            ret
        end

    // send_netd_dns() -> ret0 = 1 if NETD_OP_DNS_A sent, 0 on failure
    align 4
    send_netd_dns:
        do
            let hlen @ abi.s0, rid @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, agent_st
                hlen = mem32[t0 + core.AgentState.host_len]
                if hlen == 0 then
                    r0 = 0
                    goto .done
                end
                if hlen >u 128 then
                    r0 = 0
                    goto .done
                end

                // Next req_id
                addr @t0, net_req_seq
                rid = mem32[t0]
                rid += 1
                mem32[t0] = rid:32

                // Build 24 B NetReqHdr(NETD_OP_DNS_A)
                addr @t0, net_req_buf
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetReqHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetReqHdr.version] = t1
                t1 = pnet.NETD_OP_DNS_A
                mem16[t0 + pnet.NetReqHdr.op] = t1
                mem32[t0 + pnet.NetReqHdr.req_id] = rid:32
                t1 = 0
                mem16[t0 + pnet.NetReqHdr.port] = t1
                mem16[t0 + pnet.NetReqHdr.flags] = t1
                mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                mem32[t0 + pnet.NetReqHdr.arg0] = t1:32

                // Copy hostname bytes immediately after 24 B header
                addr @a0, net_req_buf
                a0 += pnet.NetReqHdr.SIZE
                addr @a1, scratch_buf
                a1 += core.SCR_HOST_OFF
                a2 := hlen
                invoke core.ac_memcpy

                // Send on H_AGENT_NETD
                addr @t0, chan_desc
                addr @t1, net_req_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 := hlen
                t1 += pnet.NetReqHdr.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_AGENT_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr @t0, cur_net_req_id
                mem32[t0] = rid:32
                t1 = NET_ST_DNS
                addr @t0, net_state
                mem32[t0] = t1:32
                r0 = 1
            .done:
            end
            ret
        end

    // send_netd_connect(a0=ipv4_be) -> ret0 = 1 if NETD_OP_CONNECT sent, 0 on failure
    align 4
    send_netd_connect:
        do
            let ip_be @ abi.s0, rid @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                ip_be = a0
                addr @t0, resolved_ip
                mem32[t0] = ip_be:32

                // Next req_id
                addr @t0, net_req_seq
                rid = mem32[t0]
                rid += 1
                mem32[t0] = rid:32

                // Build 24 B NetReqHdr(NETD_OP_CONNECT, port=cfg_port, ipv4_be=resolved_ip)
                addr @t0, net_req_buf
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetReqHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetReqHdr.version] = t1
                t1 = pnet.NETD_OP_CONNECT
                mem16[t0 + pnet.NetReqHdr.op] = t1
                mem32[t0 + pnet.NetReqHdr.req_id] = rid:32
                addr @a0, agent_st
                t1 = mem32[a0 + core.AgentState.http_port]
                mem16[t0 + pnet.NetReqHdr.port] = t1
                t1 = 0
                mem16[t0 + pnet.NetReqHdr.flags] = t1
                mem32[t0 + pnet.NetReqHdr.ipv4_be] = ip_be:32
                mem32[t0 + pnet.NetReqHdr.arg0] = t1:32

                addr @t0, chan_desc
                addr @t1, net_req_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = pnet.NetReqHdr.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_AGENT_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr @t0, cur_net_req_id
                mem32[t0] = rid:32
                t1 = NET_ST_CONNECT
                addr @t0, net_state
                mem32[t0] = t1:32
                r0 = 1
            .done:
            end
            ret
        end

    // start_net_request() — kicks off non-blocking DNS or direct CONNECT (if dotted-quad IPv4)
    align 4
    start_net_request:
        do
            let ip_be @ abi.s0
            let a0 @ abi.arg0
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                invoke abort_net_lifecycle

                addr @t0, agent_st
                ip_be = mem32[t0 + core.AgentState.http_ipv4_be]
                if ip_be ~= 0 then
                    // Dotted-quad IPv4 literal: skip DNS and go directly to NET_ST_CONNECT!
                    a0 := ip_be
                    invoke send_netd_connect
                    if r0 == 0 then
                        addr @a0, agent_st
                        invoke core.agent_on_net_connect_err
                    end
                else
                    // Hostname: start NET_ST_DNS via NETD_OP_DNS_A
                    invoke send_netd_dns
                    if r0 == 0 then
                        addr @a0, agent_st
                        invoke core.agent_on_net_dns_err
                    end
                end
            end
            ret
        end

    // flush_tx_queue() — Backpressure-safe peek-before-pop TX flush to H_AGENT_SHELL
    // Peeks head frame without popping; ONLY commits pop when SYS_CHAN_SEND returns OK!
    // On ERR_AGAIN: sets shell_tx_blocked=1 (which pauses TCP reads until KEY_SHELL SIG_WRITABLE).
    align 4
    flush_tx_queue:
        do
            let ptr @ abi.s0, flen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
            .lp:
                addr @a0, agent_st
                invoke core.agent_peek_tx_frame
                if r0 == 0 then
                    t1 = 0
                    addr @t0, shell_tx_blocked
                    mem32[t0] = t1:32
                    goto .done
                end
                ptr := r0
                flen := r1

                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = ptr
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = flen:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_AGENT_SHELL
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @a0, agent_st
                    invoke core.agent_commit_tx_pop
                    goto .lp
                end
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    // Backpressure: keep head frame queued & pause TCP reads until SIG_WRITABLE!
                    t1 = 1
                    addr @t0, shell_tx_blocked
                    mem32[t0] = t1:32
                end
            .done:
            end
            ret
        end

    // flush_actions() — executes all pending side-effects requested by agent_core
    align 4
    flush_actions:
        do
            let ms @ abi.s0
            let a0 @ abi.arg0
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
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
                    invoke abort_net_lifecycle
                end

                // Flush queued outbound frames with peek-before-pop backpressure
                invoke flush_tx_queue

                // Kick off non-blocking DNS / CONNECT if requested
                addr @t0, agent_st
                t1 = mem32[t0 + core.AgentState.want_net_connect]
                if t1 ~= 0 then
                    t1 = 0
                    mem32[t0 + core.AgentState.want_net_connect] = t1:32
                    invoke start_net_request
                    goto .again
                end

                // Arm port timer if requested
                addr @t0, agent_st
                ms = mem64[t0 + core.AgentState.want_timer_ms]
                if ms ~= 0 then
                    t1 = 0
                    mem64[t0 + core.AgentState.want_timer_ms] = t1
                    a0 := ms
                    invoke arm_timer_ms
                end
            end
            ret
        end

    // try_tcp_send() — NET_ST_SEND: writes http_req_buf[http_tx_off..http_tx_len) without blocking
    // On ERR_AGAIN: stops immediately and waits for next KEY_TCP SIG_WRITABLE.
    // Once http_tx_off == http_tx_len: transitions to NET_ST_READ and resets 30s idle timer!
    align 4
    try_tcp_send:
        do
            let sh @ abi.s0, woff @ abi.s1, wtot @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, net_state
                t1 = mem32[t0]
                if t1 ~= NET_ST_SEND then
                    goto .done
                end
                addr @t0, tcp_stream_h
                sh = mem64[t0]
                if sh == 0 then
                    goto .done
                end
                addr @t0, http_tx_off
                woff = mem64[t0]
                addr @t0, http_tx_len
                wtot = mem64[t0]

            .wr_lp:
                if woff >=u wtot then
                    // Finished sending HTTP/1.1 POST request -> transition to NET_ST_READ!
                    addr @t0, http_tx_off
                    mem64[t0] = woff
                    t1 = NET_ST_READ
                    addr @t0, net_state
                    mem32[t0] = t1:32
                    movi @a0, HTTP_IDLE_TIMEOUT_MS
                    invoke arm_timer_ms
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
                    addr @t0, http_tx_off
                    mem64[t0] = woff
                    goto .done
                end
                if r1 ~= err.OK then
                    invoke abort_net_lifecycle
                    addr @a0, agent_st
                    invoke core.agent_on_net_connect_err
                    invoke flush_actions
                    goto .done
                end
                if r0 == 0 then
                    addr @t0, http_tx_off
                    mem64[t0] = woff
                    goto .done
                end
                woff += r0
                goto .wr_lp
            .done:
            end
            ret
        end

    // drain_tcp_read() — NET_ST_READ: reads chunks from tcp_stream, feeds sse_step, resets 30s timer
    // Pauses immediately whenever shell_tx_blocked != 0 (or TX ring is near full) for end-to-end backpressure!
    align 4
    drain_tcp_read:
        do
            let sh @ abi.s0, pos @ abi.s1, nread @ abi.s2, ev @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, tcp_rx_pos
                pos = mem64[t0]
                addr @t0, tcp_rx_len
                nread = mem64[t0]
                if pos <u nread then
                    goto .sse_lp
                end

            .rd_lp:
                addr @t0, net_state
                t1 = mem32[t0]
                if t1 ~= NET_ST_READ then
                    goto .done
                end
                addr @t0, tcp_stream_h
                sh = mem64[t0]
                if sh == 0 then
                    goto .done
                end
                // End-to-end backpressure: pause reading TCP if H_AGENT_SHELL is blocked or TX ring nearly full!
                addr @t0, shell_tx_blocked
                t1 = mem32[t0]
                if t1 ~= 0 then
                    goto .done
                end
                addr @t0, agent_st
                t1 = mem32[t0 + core.AgentState.tx_count]
                if t1 >=u 7 then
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
                    invoke abort_net_lifecycle
                    addr @a0, agent_st
                    invoke core.agent_on_net_eof
                    invoke flush_actions
                    goto .done
                end
                nread := r0
                if nread == 0 then
                    invoke abort_net_lifecycle
                    addr @a0, agent_st
                    invoke core.agent_on_net_eof
                    invoke flush_actions
                    goto .done
                end

                pos = 0
                addr @t0, tcp_rx_pos
                mem64[t0] = pos
                addr @t0, tcp_rx_len
                mem64[t0] = nread

                // Reset 30 s idle timer on every received TCP chunk!
                movi @a0, HTTP_IDLE_TIMEOUT_MS
                invoke arm_timer_ms

            .sse_lp:
                if pos >=u nread then
                    t1 = 0
                    addr @t0, tcp_rx_pos
                    mem64[t0] = t1
                    addr @t0, tcp_rx_len
                    mem64[t0] = t1
                    goto .rd_lp
                end
                addr @t0, net_state
                t1 = mem32[t0]
                if t1 ~= NET_ST_READ then
                    goto .done
                end
                addr @t0, shell_tx_blocked
                t1 = mem32[t0]
                if t1 ~= 0 then
                    addr @t0, tcp_rx_pos
                    mem64[t0] = pos
                    addr @t0, tcp_rx_len
                    mem64[t0] = nread
                    goto .done
                end
                addr @t0, agent_st
                t1 = mem32[t0 + core.AgentState.tx_count]
                if t1 >=u 7 then
                    addr @t0, tcp_rx_pos
                    mem64[t0] = pos
                    addr @t0, tcp_rx_len
                    mem64[t0] = nread
                    goto .done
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
                addr @t0, tcp_rx_pos
                mem64[t0] = pos

                if ev ~= sse.SSE_EV_NEED_MORE then
                    addr @a0, agent_st
                    a1 := ev
                    addr @a2, sse_out_buf
                    addr @t0, sse_out_len
                    a3 = mem64[t0]
                    invoke core.agent_on_sse_event
                    invoke flush_actions
                    addr @t0, net_state
                    t1 = mem32[t0]
                    if t1 ~= NET_ST_READ then
                        goto .done
                    end
                    addr @t0, tcp_stream_h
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

    // drain_netd() — KEY_NETD handler: processes v2 NetRespHdr replies for DNS_A and CONNECT
    // Immediately SYS_HANDLE_CLOSEs any handles on stale/canceled/unexpected replies!
    align 4
    drain_netd:
        do
            let bgot @ abi.s0, hgot @ abi.s1, st @ abi.s2, sh @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, has_netd_v
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

            .lp:
                addr @t0, chan_h_rx
                t1 = 0
                mem64[t0] = t1

                addr @t0, chan_desc
                addr @t1, net_resp_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = 64
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, chan_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_AGENT_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    goto .done
                end
                if r1 ~= err.OK then
                    addr @t0, net_state
                    st = mem32[t0]
                    if st == NET_ST_DNS then
                        invoke abort_net_lifecycle
                        addr @a0, agent_st
                        invoke core.agent_on_net_dns_err
                        invoke flush_actions
                    elseif st == NET_ST_CONNECT then
                        invoke abort_net_lifecycle
                        addr @a0, agent_st
                        invoke core.agent_on_net_connect_err
                        invoke flush_actions
                    end
                    goto .done
                end

                // Unpack ret0 = bytes_got | (handles_got << 32)
                movi @t1, 0xFFFFFFFF
                bgot := r0
                bgot &= t1
                hgot := r0
                hgot >>= 32

                // Validate 24 B NetRespHdr magic, version, and matching active req_id
                if bgot <u pnet.NetRespHdr.SIZE then
                    goto .discard_all
                end
                addr @t0, net_resp_buf
                t1 = mem32[t0 + pnet.NetRespHdr.magic]
                movi @a0, pnet.NETD_PROTO_MAGIC
                if t1 ~= a0 then
                    goto .discard_all
                end
                t1 = mem16[t0 + pnet.NetRespHdr.version]
                if t1 ~= pnet.NETD_PROTO_VERSION then
                    goto .discard_all
                end
                addr @a0, cur_net_req_id
                a1 = mem32[a0]
                if a1 == 0 then
                    goto .discard_all
                end
                t1 = mem32[t0 + pnet.NetRespHdr.req_id]
                if t1 ~= a1 then
                    // Stale or canceled req_id -> MUST close any moved stream handle!
                    goto .discard_all
                end

                addr @a0, net_state
                st = mem32[a0]
                t1 = mem16[t0 + pnet.NetRespHdr.op]

                // ---- Handle NET_ST_DNS reply ----
                if st == NET_ST_DNS then
                    if t1 ~= pnet.NETD_OP_DNS_A then
                        goto .discard_all
                    end
                    if hgot ~= 0 then
                        addr @a0, chan_h_rx
                        a1 = 0
                        a2 := hgot
                        invoke close_handles_range
                    end
                    t1 = 0
                    addr @a0, cur_net_req_id
                    mem32[a0] = t1:32

                    addr @t0, net_resp_buf
                    t1 = mem32[t0 + pnet.NetRespHdr.status]
                    if t1 ~= 0 then
                        t1 = NET_ST_IDLE
                        addr @a0, net_state
                        mem32[a0] = t1:32
                        addr @a0, agent_st
                        invoke core.agent_on_net_dns_err
                        invoke flush_actions
                        goto .lp
                    end
                    // Resolved IPv4 in aux0 (lower 32 bits, network byte order)
                    a0 = mem64[t0 + pnet.NetRespHdr.aux0]
                    movi @t1, 0xFFFFFFFF
                    a0 &= t1
                    if a0 == 0 then
                        t1 = NET_ST_IDLE
                        addr @a0, net_state
                        mem32[a0] = t1:32
                        addr @a0, agent_st
                        invoke core.agent_on_net_dns_err
                        invoke flush_actions
                        goto .lp
                    end
                    invoke send_netd_connect
                    if r0 == 0 then
                        t1 = NET_ST_IDLE
                        addr @a0, net_state
                        mem32[a0] = t1:32
                        addr @a0, agent_st
                        invoke core.agent_on_net_connect_err
                        invoke flush_actions
                    else
                        movi @a0, HTTP_IDLE_TIMEOUT_MS
                        invoke arm_timer_ms
                    end
                    goto .lp
                end

                // ---- Handle NET_ST_CONNECT reply ----
                if st == NET_ST_CONNECT then
                    if t1 ~= pnet.NETD_OP_CONNECT then
                        goto .discard_all
                    end
                    t1 = 0
                    addr @a0, cur_net_req_id
                    mem32[a0] = t1:32

                    addr @t0, net_resp_buf
                    t1 = mem32[t0 + pnet.NetRespHdr.status]
                    if t1 ~= 0 then
                        if hgot ~= 0 then
                            addr @a0, chan_h_rx
                            a1 = 0
                            a2 := hgot
                            invoke close_handles_range
                        end
                        t1 = NET_ST_IDLE
                        addr @a0, net_state
                        mem32[a0] = t1:32
                        addr @a0, agent_st
                        invoke core.agent_on_net_connect_err
                        invoke flush_actions
                        goto .lp
                    end
                    if hgot == 0 then
                        t1 = NET_ST_IDLE
                        addr @a0, net_state
                        mem32[a0] = t1:32
                        addr @a0, agent_st
                        invoke core.agent_on_net_connect_err
                        invoke flush_actions
                        goto .lp
                    end

                    addr @t0, chan_h_rx
                    sh = mem64[t0]
                    // Close any unexpected extra handles beyond chan_h_rx[0]
                    if hgot >u 1 then
                        addr @a0, chan_h_rx
                        a1 = 1
                        a2 := hgot
                        invoke close_handles_range
                    end
                    if sh == 0 then
                        t1 = NET_ST_IDLE
                        addr @a0, net_state
                        mem32[a0] = t1:32
                        addr @a0, agent_st
                        invoke core.agent_on_net_connect_err
                        invoke flush_actions
                        goto .lp
                    end

                    addr @t0, tcp_stream_h
                    mem64[t0] = sh

                    // Bind tcp_stream to single Port (KEY_TCP, SIG_READABLE | SIG_WRITABLE | SIG_PEER_CLOSED)
                    a0 = sc.SYS_PORT_BIND
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 := sh
                    a3 = ipc.SIG_READABLE | ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_TCP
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

                    // Prepare NET_ST_SEND state for pre-built HTTP/1.1 POST request
                    t1 = 0
                    addr @t0, http_tx_off
                    mem64[t0] = t1
                    addr @t0, tcp_rx_pos
                    mem64[t0] = t1
                    addr @t0, tcp_rx_len
                    mem64[t0] = t1
                    addr @t0, agent_st
                    t1 = mem64[t0 + core.AgentState.http_req_len]
                    addr @t0, http_tx_len
                    mem64[t0] = t1
                    t1 = NET_ST_SEND
                    addr @t0, net_state
                    mem32[t0] = t1:32

                    movi @a0, HTTP_IDLE_TIMEOUT_MS
                    invoke arm_timer_ms

                    // Immediately write non-blocking as much as tcp_stream accepts
                    invoke try_tcp_send
                    addr @t0, net_state
                    t1 = mem32[t0]
                    if t1 == NET_ST_READ then
                        invoke drain_tcp_read
                    end
                    goto .lp
                end

            .discard_all:
                if hgot ~= 0 then
                    addr @a0, chan_h_rx
                    a1 = 0
                    a2 := hgot
                    invoke close_handles_range
                end
                goto .lp
            .done:
            end
            ret
        end

    // drain_shell() — drains all available 4096 B frames from H_AGENT_SHELL until ERR_AGAIN
    // Immediately SYS_HANDLE_CLOSEs any unexpected handles!
    align 4
    drain_shell:
        do
            let bgot @ abi.s0, hgot @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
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
                movi @a1, pcon.H_AGENT_SHELL
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                // Unpack ret0 = bytes_got | (handles_got << 32)
                movi @t1, 0xFFFFFFFF
                bgot := r0
                bgot &= t1
                hgot := r0
                hgot >>= 32

                // Close any unexpected handles immediately!
                if hgot ~= 0 then
                    addr @a0, chan_h_rx
                    a1 = 0
                    a2 := hgot
                    invoke close_handles_range
                end

                addr @a0, agent_st
                addr @a1, rx_frame
                a2 := bgot
                invoke core.agent_on_shell_frame
                invoke flush_actions
                goto .lp
            .done:
            end
            ret
        end

_start:
    do
        let has_netd @ abi.s0, ev_kind @ abi.s1, ev_key @ abi.s2, ev_sig @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        // 1. Create single event Port
        a0 = sc.SYS_PORT_CREATE
        movi @a1, pcon.H_SLOT_SELF_JOB
        a2 = 32
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        // 2. Bind H_AGENT_SHELL (Slot 3) to Port (persistent: READABLE | WRITABLE | PEER_CLOSED)
        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, pcon.H_AGENT_SHELL
        a3 = ipc.SIG_READABLE | ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
        a4 = KEY_SHELL
        a5 = 0
        invoke usys.u_syscall5

        // 3. Probe optional H_AGENT_NETD (Slot 4) via SYS_HANDLE_INSPECT and bind KEY_NETD
        has_netd = 0
        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_AGENT_NETD
        a2 = 0
        invoke usys.u_syscall5
        if r1 == err.OK then
            has_netd = 1
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_AGENT_NETD
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_NETD
            a5 = 0
            invoke usys.u_syscall5
        end
        addr @t0, has_netd_v
        mem64[t0] = has_netd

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

        // 5. Pure Single-Port Event Loop (0% CPU idle in SYS_PORT_WAIT)
    .main_loop:
        invoke drain_shell
        invoke drain_netd
        invoke flush_tx_queue

        addr @t0, net_state
        t1 = mem32[t0]
        if t1 == NET_ST_SEND then
            invoke try_tcp_send
        end
        addr @t0, net_state
        t1 = mem32[t0]
        if t1 == NET_ST_READ then
            invoke drain_tcp_read
        end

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
        ev_key  = mem64[t0 + ipc.PortEvent.user_key]
        ev_sig  = mem64[t0 + ipc.PortEvent.result0]

        // ---- Timer Event (strict timer hygiene: status == 0 AND req_id == active_timer_req_id) ----
        if ev_kind == ipc.PORT_EV_TIMER then
            addr @t0, ev_buf
            t1 = mem32[t0 + ipc.PortEvent.status]
            if t1 ~= 0 then
                // Ignore ERR_CANCELED or non-zero status timer completions!
                goto .main_loop
            end
            a0 = mem64[t0 + ipc.PortEvent.req_id]
            addr @t0, active_timer_req_id
            t1 = mem64[t0]
            if t1 == 0 then
                goto .main_loop
            end
            if a0 ~= t1 then
                // Stale timer req_id -> ignore!
                goto .main_loop
            end
            t1 = 0
            mem64[t0] = t1
            addr @a0, agent_st
            invoke core.agent_on_timer
            invoke flush_actions
            goto .main_loop
        end

        // ---- KEY_SHELL: Shell IPC Channel ----
        if ev_key == KEY_SHELL then
            t1 := ev_sig
            t1 &= ipc.SIG_WRITABLE
            if t1 ~= 0 then
                t0 = 0
                addr @a0, shell_tx_blocked
                mem32[a0] = t0:32
                invoke flush_tx_queue
            end
            invoke drain_shell
            t1 := ev_sig
            t1 &= ipc.SIG_PEER_CLOSED
            if t1 ~= 0 then
                invoke cancel_active_timer
                invoke abort_net_lifecycle
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            goto .main_loop
        end

        // ---- KEY_NETD: netd v2 Control Channel ----
        if ev_key == KEY_NETD then
            invoke drain_netd
            goto .main_loop
        end

        // ---- KEY_TCP: Active TCP ByteStream ----
        if ev_key == KEY_TCP then
            addr @t0, net_state
            t1 = mem32[t0]
            if t1 == NET_ST_SEND then
                invoke try_tcp_send
            end
            addr @t0, net_state
            t1 = mem32[t0]
            if t1 == NET_ST_READ then
                invoke drain_tcp_read
            end
            t1 := ev_sig
            t1 &= ipc.SIG_PEER_CLOSED
            if t1 ~= 0 then
                addr @t0, net_state
                t1 = mem32[t0]
                if t1 == NET_ST_SEND then
                    invoke abort_net_lifecycle
                    addr @a0, agent_st
                    invoke core.agent_on_net_connect_err
                    invoke flush_actions
                end
            end
            goto .main_loop
        end

        goto .main_loop
    end

emit usys.text
emit sse.text
emit core.text
end
