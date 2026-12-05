// user/shell/shell.asm — Groudon Interactive Console Groundwork Shell (GEX_KIND_USER, 100% PIC)
// Pre-wired handles granted by PID 1 overseer:
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Bounded Session Job (16 MiB),
//   Slot 3 = overseer Control ChannelEnd (plain-English Spec 12 verbs),
//   Slot 4 = Full-Duplex Console ByteStream (event-driven via Port SIG_READABLE!)

import "l0/types.asm" as typ
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys

if_arch x86
    bits 64
end

export _start

H_SELF_PROC  = (1 << 16) | 0
H_SELF_SPACE = (1 << 16) | 1
H_SELF_JOB   = (1 << 16) | 2
H_OVERSEER_CTL = (1 << 16) | 3
H_CONSOLE    = (1 << 16) | 4

region rodata, alloc, align=8
    msg_banner:  byte "\nGroudon bare-metal console ready. Type 'help' for commands.\n", 0
    msg_prompt:  byte "groudon> ", 0
    msg_help:    byte "Commands: help, status, crash, halt\n", 0
    msg_unknown: byte "Unknown command (try: help, status, crash, halt)\n", 0
    msg_bs:      byte 8, 32, 8, 0
    msg_nl:      byte "\n", 0
    verb_status: byte "status", 0
    verb_poff:   byte "power off", 0
end

region bss, write, nobits, align=16
    port_h:      reserve u64
    ev_buf:      reserve u8[ipc.PortEvent.SIZE]
    rx_chunk:    reserve u8[32]
    line_buf:    reserve u8[128]
    line_len:    reserve u64
    chan_desc:   reserve u8[ipc.ChanMsgDesc.SIZE]
    ctl_reply:   reserve u8[128]
    ctl_h_rx:    reserve u64[8]
end

region text, exec, align=16
    // write_cstr(arg0=cstr) — write NUL-terminated string to Console ByteStream (Slot 4)
    align 4
    write_cstr:
        do
            let s @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                s = a0
                n = 0
                while n <u 240 do
                    t0 = mem8[s + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                if n ~= 0 then
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, H_CONSOLE
                    a2 := s
                    a3 := n
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // ask_overseer(arg0=verb_cstr) — sends plain-English verb on Slot 3 ChannelEnd & prints overseer reply!
    align 4
    ask_overseer:
        do
            let s @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                s = a0
                n = 0
                while n <u 120 do
                    t0 = mem8[s + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = s
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = n:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, H_OVERSEER_CTL
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                // Wait for overseer's reply on our Port (key=2 = H_OVERSEER_CTL SIG_READABLE)
            .wait_rep:
                addr @t0, chan_desc
                addr @t1, ctl_reply
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = 120
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, ctl_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, H_OVERSEER_CTL
                addr @a2, chan_desc
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_PORT_WAIT
                    addr @t0, port_h
                    a1 = mem64[t0]
                    addr @a2, ev_buf
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    goto .wait_rep
                end
                if r1 == err.OK then
                    n := r0                             // SYS_CHAN_RECV returns actual byte count in r0!
                    addr @a0, ctl_reply
                    t1 = 0
                    mem8[a0 + n] = t1
                    invoke write_cstr
                end
            .done:
            end
            ret
        end

    // dispatch_line() — executes line_buf[0..line_len)
    align 4
    dispatch_line:
        do
            let n @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, line_len
                n = mem64[t0]
                if n == 0 then
                    goto .done
                end
                addr @t0, line_buf
                t1 = 0
                mem8[t0 + n] = t1

                // Match groundwork commands: "help", "status", "crash", "halt" / "power off"
                t1 = mem8[t0 + 0]
                if t1 == 'h' then
                    t1 = mem8[t0 + 1]
                    if t1 == 'e' then
                        addr @a0, msg_help
                        invoke write_cstr
                        goto .done
                    elseif t1 == 'a' then
                        addr @a0, verb_poff
                        invoke ask_overseer
                        a0 = sc.SYS_PROC_EXIT
                        a1 = 0
                        invoke usys.u_syscall5
                    end
                elseif t1 == 'p' then
                    addr @a0, verb_poff
                    invoke ask_overseer
                    a0 = sc.SYS_PROC_EXIT
                    a1 = 0
                    invoke usys.u_syscall5
                elseif t1 == 's' then
                    addr @a0, verb_status
                    invoke ask_overseer
                    goto .done
                elseif t1 == 'c' then
                    // Deliberate NULL dereference -> verifies FaultRecord & overseer auto-respawn!
                    t0 = 0
                    t1 = mem64[t0]
                    goto .done
                end

                addr @a0, msg_unknown
                invoke write_cstr
            .done:
            end
            ret
        end

_start:
    do
        let nread @ abi.s0, idx @ abi.s1, bch @ abi.s2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        // 1. Create single event Port & bind Console RX (key=1) + overseer control ChannelEnd (key=2)!
        a0 = sc.SYS_PORT_CREATE
        movi @a1, H_SELF_JOB
        a2 = 16
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, H_CONSOLE
        a3 = ipc.SIG_READABLE
        a4 = 1
        a5 = 0
        invoke usys.u_syscall5

        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, H_OVERSEER_CTL
        a3 = ipc.SIG_READABLE
        a4 = 2
        a5 = 0
        invoke usys.u_syscall5

        addr @t0, line_len
        t1 = 0
        mem64[t0] = t1

        addr @a0, msg_banner
        invoke write_cstr
        addr @a0, msg_prompt
        invoke write_cstr

        // 2. Event-driven interactive console loop (0% CPU idle in port_wait!)
    .main_loop:
        a0 = sc.SYS_STREAM_READ
        movi @a1, H_CONSOLE
        addr @a2, rx_chunk
        a3 = 32
        invoke usys.u_syscall5
        t1 = err.ERR_AGAIN
        if r1 == t1 then
            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 1
            a4 = 0
            invoke usys.u_syscall5
            goto .main_loop
        end
        if r1 ~= err.OK then
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
            invoke usys.u_syscall5
        end
        nread := r0
        idx = 0
        while idx <u nread do
            addr @t0, rx_chunk
            bch = mem8[t0 + idx]
            if bch == 13 then
                // CR -> execute line
                addr @a0, msg_nl
                invoke write_cstr
                invoke dispatch_line
                addr @t0, line_len
                t1 = 0
                mem64[t0] = t1
                addr @a0, msg_prompt
                invoke write_cstr
            elseif bch == 10 then
                // LF -> execute line
                addr @a0, msg_nl
                invoke write_cstr
                invoke dispatch_line
                addr @t0, line_len
                t1 = 0
                mem64[t0] = t1
                addr @a0, msg_prompt
                invoke write_cstr
            elseif bch == 8 then
                // BS
                addr @t0, line_len
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t1 -= 1
                    mem64[t0] = t1
                    addr @a0, msg_bs
                    invoke write_cstr
                end
            elseif bch == 127 then
                // DEL (backspace on modern terminals)
                addr @t0, line_len
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t1 -= 1
                    mem64[t0] = t1
                    addr @a0, msg_bs
                    invoke write_cstr
                end
            elseif bch >=u 32 then
                addr @t0, line_len
                t1 = mem64[t0]
                if t1 <u 120 then
                    addr @a0, line_buf
                    mem8[a0 + t1] = bch
                    t1 += 1
                    mem64[t0] = t1
                    // Echo single printable char
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, H_CONSOLE
                    addr @a2, rx_chunk
                    a2 += idx
                    a3 = 1
                    invoke usys.u_syscall5
                end
            end
            idx += 1
        end
        goto .main_loop
    end

emit usys.text
end
