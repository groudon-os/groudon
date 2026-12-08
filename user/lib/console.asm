// user/lib/console.asm — Shared Dual-Arch Pane Console I/O & Formatting Library (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X
//
// Emit via `emit ucon.text` alongside `emit uuser.text` (which also emits `usys.text`).

import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/console_messages.asm" as pcon

if_arch x86
    bits 64
end

CON_WRITE_CHUNK_MAX = 4096
CON_WRITE_MAX_RETRY = 1024
CON_CSTR_MAX_LEN    = 4095

region text, exec, align=16

    // con_write_all(arg0=ptr, arg1=len)
    // Writes up to CON_WRITE_CHUNK_MAX bytes per syscall to H_PANE_CONSOLE with bounded ERR_AGAIN retries.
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
                    movi @t0, CON_WRITE_CHUNK_MAX
                    if chunk >u t0 then
                        chunk := t0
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
                        retries = 0
                    else
                        t0 = err.ERR_AGAIN
                        if r1 == t0 then
                            retries += 1
                            movi @t0, CON_WRITE_MAX_RETRY
                            if retries >u t0 then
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
            let s @ abi.arg0, p @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            p := s
            r0 = 0
            movi @t1, CON_CSTR_MAX_LEN
            while r0 <u t1 do
                t0 = mem8[p + r0]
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
                    a1 := r0
                    a0 := s
                    invoke con_write_all
                end
            end
            ret
        end

    // u64_to_dec(arg0=val, arg1=dst) -> ret0=len (writes ASCII digits, no NUL; stack-local reversal)
    align 4
    u64_to_dec:
        do
            let val @ abi.s0, dst @ abi.s1, cnt @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(rev: u8[32]), align 16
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
                    addr_stack @t0, frame.rev
                    mem8[t0 + cnt] = r0
                    cnt += 1
                    a0 := val
                    a1 = 10
                    invoke uuser.g_udiv_u64
                    val = r0
                end
                i = 0
                while i <u cnt do
                    addr_stack @t0, frame.rev
                    t1 := cnt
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

    // close_rx_handles(arg0=arr_ptr, arg1=count)
    align 4
    close_rx_handles:
        do
            let arr @ abi.s0, idx @ abi.s1, lim @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                arr = a0
                lim = a1
                idx = 0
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
end
