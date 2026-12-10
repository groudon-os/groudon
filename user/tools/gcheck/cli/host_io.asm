// user/tools/gcheck/cli/host_io.asm — Dual-Arch Zero-Libc Linux Syscall I/O & Subprocess Adapter for gcheck
// 0 bytes emitted on import, contract-proven on sysv_x64 & aapcs64.

import "std/abi/linux.asm" as sys

// hydro: function write_fd(fd: u64, ptr: *const u8, len: u64): i64
contract write_fd
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function read_entire_file(path: *const u8, dst: *u8, cap: u64): i64
contract read_entire_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function read_file_at(dirfd: i64, name: *const u8, dst: *u8, cap: u64): i64
contract read_file_at
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function open_dir_at(dirfd: i64, path: *const u8, nofollow: u64): i64
contract open_dir_at
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function getdents64(dirfd: i64, buf: *u8, cap: u64): i64
contract getdents64
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function close_fd(fd: i64)
contract close_fd
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function spawn_capture(exe: *const u8, argv: *const u64, envp: *const u64, dst: *u8, cap: u64, out_wstatus: *i32): i64
contract spawn_capture
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

// hydro: function clock_monotonic_ns(): u64
contract clock_monotonic_ns
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract exit_process
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 0
    noreturn
end

region text, align=16

    align 4
    write_fd:
        do
            let fd @ abi.s0, cur @ abi.s1, rem @ abi.s2, tot @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.s0, abi.s1, abi.s2, abi.s3, align 16
                fd := a0
                cur := a1
                rem := a2
                tot := a2
                while rem ~= 0 do
                    a0 := fd
                    a1 := cur
                    a2 := rem
                    sys_trap sys.SYS_WRITE
                    if r0 >s 0 then
                        cur += r0
                        rem -= r0
                    elseif r0 == 0 then
                        r0 = -sys.EIO
                        goto .done
                    else
                        t0 = -sys.EINTR
                        if r0 ~= t0 then
                            goto .done
                        end
                    end
                end
                r0 := tot
            .done:
            end
            ret
        end

    // read_entire_file(path, dst, cap) -> bytes read, or -1 on error / non-regular / truncation
    // Opens with O_RDONLY | O_NONBLOCK | O_CLOEXEC and enforces fstat S_IFREG so FIFOs/devices fail immediately.
    // Always probes 1 byte after filling `cap` so oversized files fail instead of silently truncating.
    align 4
    read_entire_file:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[sys.LinuxStat.SIZE], probe: u8), align 16
                dst := a1
                cap := a2
                a1 := a0
                a0 = sys.AT_FDCWD
                movi @a2, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC
                a3 = 0
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap sys.SYS_OPENAT
                if r0 <s 0 then
                    r0 = -1
                    goto .done
                end
                fd := r0

                a0 := fd
                addr_stack @a1, frame.st
                sys_trap sys.SYS_FSTAT
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1:32 = mem32[t0 + sys.LinuxStat.st_mode]
                movi @t0, sys.S_IFMT
                t1 &= t0
                movi @t0, sys.S_IFREG
                if t1 ~= t0 then
                    goto .close_err
                end

                total = 0

                while total <u cap do
                    a0 := fd
                    a1 := dst
                    a1 += total
                    a2 := cap
                    a2 -= total
                    sys_trap sys.SYS_READ
                    if r0 <s 0 then
                        t0 = -sys.EINTR
                        if r0 ~= t0 then
                            goto .close_err
                        end
                    elseif r0 == 0 then
                        goto .close_ok
                    else
                        total += r0
                    end
                end

            .probe:
                a0 := fd
                addr_stack @a1, frame.probe
                a2 = 1
                sys_trap sys.SYS_READ
                if r0 == 0 then
                    goto .close_ok
                elseif r0 >s 0 then
                    goto .close_err
                else
                    t0 = -sys.EINTR
                    if r0 == t0 then
                        goto .probe
                    end
                    goto .close_err
                end

            .close_err:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = -1
                goto .done

            .close_ok:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 := total
            .done:
            end
            ret
        end

    // read_file_at(dirfd, name, dst, cap) -> bytes read, or -1 on error / non-regular / truncation
    // Opens with O_RDONLY | O_NONBLOCK | O_CLOEXEC (follows regular-file symlinks) and enforces fstat S_IFREG.
    align 4
    read_file_at:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[sys.LinuxStat.SIZE], probe: u8), align 16
                dst := a2
                cap := a3
                movi @a2, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC
                a3 = 0
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap sys.SYS_OPENAT
                if r0 <s 0 then
                    r0 = -1
                    goto .done
                end
                fd := r0

                a0 := fd
                addr_stack @a1, frame.st
                sys_trap sys.SYS_FSTAT
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1:32 = mem32[t0 + sys.LinuxStat.st_mode]
                movi @t0, sys.S_IFMT
                t1 &= t0
                movi @t0, sys.S_IFREG
                if t1 ~= t0 then
                    goto .close_err
                end

                total = 0
                while total <u cap do
                    a0 := fd
                    a1 := dst
                    a1 += total
                    a2 := cap
                    a2 -= total
                    sys_trap sys.SYS_READ
                    if r0 <s 0 then
                        t0 = -sys.EINTR
                        if r0 ~= t0 then
                            goto .close_err
                        end
                    elseif r0 == 0 then
                        goto .close_ok
                    else
                        total += r0
                    end
                end

            .probe:
                a0 := fd
                addr_stack @a1, frame.probe
                a2 = 1
                sys_trap sys.SYS_READ
                if r0 == 0 then
                    goto .close_ok
                elseif r0 >s 0 then
                    goto .close_err
                else
                    t0 = -sys.EINTR
                    if r0 == t0 then
                        goto .probe
                    end
                    goto .close_err
                end

            .close_err:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = -1
                goto .done

            .close_ok:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 := total
            .done:
            end
            ret
        end

    // open_dir_at(dirfd, path, nofollow) -> fd >= 0 or negative errno
    // Always sets O_RDONLY | O_DIRECTORY | O_CLOEXEC; sets O_NOFOLLOW when nofollow != 0.
    align 4
    open_dir_at:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0
            t0 := a2
            movi @a2, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC
            if t0 ~= 0 then
                movi @t0, sys.O_NOFOLLOW
                a2 |= t0
            end
            a3 = 0
            if_arch x86
                mov r10, @a3
            elseif_arch aarch64
            end
            sys_trap sys.SYS_OPENAT
            ret
        end

    align 4
    getdents64:
        do
            sys_trap sys.SYS_GETDENTS64
            ret
        end

    align 4
    close_fd:
        do
            let a0 @ abi.arg0
            if a0 >=s 0 then
                sys_trap sys.SYS_CLOSE
            end
            ret
        end

    // spawn_capture(exe, argv, envp, dst, cap, out_wstatus) -> bytes_captured or negative errno
    // Spawns child via SYS_PIPE2 + SYS_CLONE(SIGCHLD) + SYS_DUP3 + SYS_EXECVE + SYS_WAIT4.
    // Captures stdout into dst[0..cap) (returns -E2BIG if output exceeds cap, never silently truncates);
    // child stderr inherits parent stderr so toolchain diagnostics surface directly.
    align 4
    spawn_capture:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let res @ abi.ret0
            let t0 @ abi.t0, t1 @ abi.t1
            let buf_s @ abi.s0, cap_s @ abi.s1, total @ abi.s2, pipe_r @ abi.s3, pid @ abi.s4, read_err @ abi.s5

            if a4 <s 0 then
                res = -sys.EINVAL
                ret
            end

            frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(exe_p: u64, argv_p: u64, envp_p: u64, wstat_out_p: u64, null_env: u64, pipefds: i32[2], wstat: i32, drain: u8[256]), align 16
                mem64[stack + frame.exe_p] = a0
                mem64[stack + frame.argv_p] = a1
                t0 = 0
                mem64[stack + frame.null_env] = t0
                if a2 == 0 then
                    addr_stack @a2, frame.null_env
                end
                mem64[stack + frame.envp_p] = a2
                buf_s := a3
                cap_s := a4
                mem64[stack + frame.wstat_out_p] = a5

                addr_stack @a0, frame.pipefds
                movi @a1, sys.O_CLOEXEC
                sys_trap sys.SYS_PIPE2
                if res <s 0 then
                    goto .done
                end

                pipe_r:32 = mem32[stack + frame.pipefds]
                total:32 = mem32[stack + frame.pipefds + 4]

                // Fork child via SYS_CLONE(SIGCHLD, 0, 0, 0, 0)
                if_arch x86
                    mov edi, sys.SIGCHLD
                    xor esi, esi
                    xor edx, edx
                    xor r10d, r10d
                    xor r8d, r8d
                    sys_trap sys.SYS_CLONE
                elseif_arch aarch64
                    mov x0, sys.SIGCHLD
                    mov x1, 0
                    mov x2, 0
                    mov x3, 0
                    mov x4, 0
                    sys_trap sys.SYS_CLONE
                end

                if res <s 0 then
                    read_err := res
                    a0 := pipe_r
                    sys_trap sys.SYS_CLOSE
                    a0 := total
                    sys_trap sys.SYS_CLOSE
                    res := read_err
                    goto .done
                elseif res == 0 then
                    // ---- Child process ----
                    a0 := pipe_r
                    sys_trap sys.SYS_CLOSE

                    if total == sys.STDOUT then
                        a0 = sys.STDOUT
                        a1 = sys.F_SETFD
                        a2 = 0
                        sys_trap sys.SYS_FCNTL
                        if res <s 0 then
                            a0 = 127
                            sys_trap sys.SYS_EXIT_GROUP
                        end
                    else
                        a0 := total
                        a1 = sys.STDOUT
                        a2 = 0
                        sys_trap sys.SYS_DUP3
                        if res <s 0 then
                            a0 = 127
                            sys_trap sys.SYS_EXIT_GROUP
                        end
                        a0 := total
                        sys_trap sys.SYS_CLOSE
                    end

                    a0 = mem64[stack + frame.exe_p]
                    a1 = mem64[stack + frame.argv_p]
                    a2 = mem64[stack + frame.envp_p]
                    sys_trap sys.SYS_EXECVE

                    a0 = 127
                    sys_trap sys.SYS_EXIT_GROUP
                else
                    // ---- Parent process ----
                    pid := res
                    a0 := total
                    sys_trap sys.SYS_CLOSE

                    total = 0
                    read_err = 0

                    while total <u cap_s do
                        a0 := pipe_r
                        a1 := buf_s
                        a1 += total
                        a2 := cap_s
                        a2 -= total
                        sys_trap sys.SYS_READ
                        if res >s 0 then
                            total += res
                        elseif res == 0 then
                            goto .close_pipe
                        else
                            movi @t0, -sys.EINTR
                            if res ~= t0 then
                                read_err := res
                                goto .close_pipe
                            end
                        end
                    end

                    // Probe + drain any excess bytes beyond cap_s (fail with -E2BIG instead of truncating)
                .drain_loop:
                    a0 := pipe_r
                    addr_stack @a1, frame.drain
                    a2 = 256
                    sys_trap sys.SYS_READ
                    if res >s 0 then
                        movi @read_err, -sys.E2BIG
                        goto .drain_loop
                    elseif res <s 0 then
                        movi @t0, -sys.EINTR
                        if res == t0 then
                            goto .drain_loop
                        end
                        if read_err == 0 then
                            read_err := res
                        end
                    end

                .close_pipe:
                    a0 := pipe_r
                    sys_trap sys.SYS_CLOSE

                    // Reap child via SYS_WAIT4(pid, &wstat, 0, 0), retrying on -EINTR
                    t0 = 0
                    mem32[stack + frame.wstat] = t0:32
                .wait_loop:
                    a0 := pid
                    addr_stack @a1, frame.wstat
                    a2 = 0
                    if_arch x86
                        xor r10d, r10d
                    elseif_arch aarch64
                        mov x3, 0
                    end
                    sys_trap sys.SYS_WAIT4
                    movi @t0, -sys.EINTR
                    if res == t0 then
                        goto .wait_loop
                    end

                    if res >=s 0 then
                        t0 = mem64[stack + frame.wstat_out_p]
                        if t0 ~= 0 then
                            t1:32 = mem32[stack + frame.wstat]
                            mem32[t0] = t1:32
                        end
                    end

                    if read_err <s 0 then
                        res := read_err
                    elseif res >=s 0 then
                        res := total
                    end
                end
            .done:
            end
            ret
        end

    align 4
    clock_monotonic_ns:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame locals(ts_sec: u64, ts_nsec: u64), align 16
                a0 = sys.CLOCK_MONOTONIC
                addr_stack @a1, frame.ts_sec
                sys_trap sys.SYS_CLOCK_GETTIME
                if r0 <s 0 then
                    r0 = 0
                else
                    t0 = mem64[stack + frame.ts_sec]
                    movi @t1, 1000000000
                    t0 *= t1
                    t1 = mem64[stack + frame.ts_nsec]
                    t0 += t1
                    r0 := t0
                end
            end
            ret
        end

    align 4
    exit_process:
        do
            sys_trap sys.SYS_EXIT_GROUP
        end
end
