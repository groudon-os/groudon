// user/tools/gcheck/tests/test_io.asm — Test-Only Dual-Arch Linux Fixture Helpers for gcheck_host_test
// 0 bytes emitted on import, contract-proven on sysv_x64 & aapcs64.

import "std/abi/linux.asm" as sys

if_arch aarch64
    SYS_MKNODAT   = 33
    SYS_SYMLINKAT = 36
elseif_arch x86
    SYS_MKNODAT   = 259
    SYS_SYMLINKAT = 266
else
    assert 0
end

S_IFIFO = 0x1000

// hydro: function mkdir_one(path: *const u8): i64
contract mkdir_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function write_file(path: *const u8, src: *const u8, len: u64): i64
contract write_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

// hydro: function symlink_one(target: *const u8, linkpath: *const u8): i64
contract symlink_one
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function mkfifo_one(path: *const u8): i64
contract mkfifo_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function unlink_one(path: *const u8): i64
contract unlink_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function rmdir_one(path: *const u8): i64
contract rmdir_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

region text, align=16

    align 4
    mkdir_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            a1 := a0
            a0 = sys.AT_FDCWD
            a2 = 0x1ED  // 0755
            sys_trap sys.SYS_MKDIRAT
            t0 = -sys.EEXIST
            if r0 == t0 then
                r0 = 0
            end
            ret
        end

    align 4
    write_file:
        do
            let fd @ abi.s0, cur @ abi.s1, rem @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.s0, abi.s1, abi.s2, align 16
                cur := a1
                rem := a2
                a1 := a0
                a0 = sys.AT_FDCWD
                movi @a2, sys.O_WRCREAT | sys.O_CLOEXEC
                a3 = 0x1A4  // 0644
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap sys.SYS_OPENAT
                if r0 <s 0 then
                    goto .done
                end
                fd := r0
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
                        goto .close_err
                    else
                        t0 = -sys.EINTR
                        if r0 ~= t0 then
                            goto .close_err
                        end
                    end
                end
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = 0
                goto .done
            .close_err:
                cur := r0
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 := cur
            .done:
            end
            ret
        end

    align 4
    symlink_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a2 := a1
            a1 = sys.AT_FDCWD
            sys_trap SYS_SYMLINKAT
            ret
        end

    align 4
    mkfifo_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            a1 := a0
            a0 = sys.AT_FDCWD
            movi @a2, S_IFIFO | 0x180  // S_IFIFO | 0600
            a3 = 0
            if_arch x86
                mov r10, @a3
            elseif_arch aarch64
            end
            sys_trap SYS_MKNODAT
            ret
        end

    align 4
    unlink_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a1 := a0
            a0 = sys.AT_FDCWD
            a2 = 0
            sys_trap sys.SYS_UNLINKAT
            ret
        end

    align 4
    rmdir_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a1 := a0
            a0 = sys.AT_FDCWD
            a2 = sys.AT_REMOVEDIR
            sys_trap sys.SYS_UNLINKAT
            ret
        end
end
