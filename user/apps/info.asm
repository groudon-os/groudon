// user/apps/info.asm — Standalone Disk-Backed System Info App (100% PIC, Dual-Arch)
// NOT bundled in initrd! Executed from disk via `run /apps/info.gex`.
// Confined strictly to Slot 4 (pane console) and Slot 5 (pane control) inside a 4 MiB Job.

import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/console_messages.asm" as pcon

if_arch x86
    bits 64
end

export _start

region rodata, alloc, align=8
    if_arch x86
        msg_hdr:  byte "Groudon 0.1.0\nArchitecture: x86_64\nUptime: ", 0
    elseif_arch aarch64
        msg_hdr:  byte "Groudon 0.1.0\nArchitecture: aarch64\nUptime: ", 0
    end
    msg_tail:     byte " ms\nIsolation: 4 MiB memory limit (no disk or device access)\n", 0
end

region bss, write, nobits, align=16
    dec_rev:      reserve u8[32]
    num_buf:      reserve u8[32]
end

region text, exec, align=16

    // con_write_all(arg0=ptr, arg1=len)
    align 4
    con_write_all:
        do
            let ptr @ abi.s0, rem @ abi.s1, chunk @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ptr = a0
                rem = a1
                while rem ~= 0 do
                    chunk = rem
                    if chunk >u 240 then
                        chunk = 240
                    end
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, pcon.H_PANE_CONSOLE
                    a2 := ptr
                    a3 := chunk
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 == 0 then
                            break
                        end
                        ptr += r0
                        rem -= r0
                    else
                        t0 = err.ERR_AGAIN
                        if r1 ~= t0 then
                            break
                        end
                        a0 = sc.SYS_THREAD_YIELD
                        invoke usys.u_syscall5
                    end
                end
            end
            ret
        end

    // con_write_cstr(arg0=cstr)
    align 4
    con_write_cstr:
        do
            let p @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                p = a0
                n = 0
                while n <u 256 do
                    t0 = mem8[p + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                a0 := p
                a1 := n
                invoke con_write_all
            end
            ret
        end

    align 4
    _start:
        do
            let val @ abi.s0, cnt @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // 1. Print header
            addr @a0, msg_hdr
            invoke con_write_cstr

            // 2. Read monotonic clock & format milliseconds
            a0 = sc.SYS_CLOCK_MONOTONIC
            invoke usys.u_syscall5
            a0 := r0
            movi @a1, 1000000
            invoke uuser.g_udiv_u64
            val = r0

            if val == 0 then
                addr @t0, num_buf
                t1 = '0'
                mem8[t0] = t1
                a0 := t0
                a1 = 1
                invoke con_write_all
            else
                cnt = 0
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
                    addr @a0, num_buf
                    mem8[a0 + i] = t0
                    i += 1
                end
                addr @a0, num_buf
                a1 := cnt
                invoke con_write_all
            end

            // 3. Print tail & exit cleanly
            addr @a0, msg_tail
            invoke con_write_cstr

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            goto .spin
        end

    emit uuser.text
end
