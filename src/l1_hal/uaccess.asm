// src/l1_hal/uaccess.asm — L1 HAL: audited user-memory copies & static sorted ExFixupTable[]
// Spec: docs/spec/03-memory-and-vmm.md §5, 08-kyogre-toolchain-and-gaps.md §1

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/trap_types.asm" as tt

if_arch x86
    bits 64
end

USER_READ_END = 0x0000800000000000

region text
    // copy_from_user(arg0=dst, arg1=uaddr, arg2=len) -> ret0=OK(0) or ERR_FAULT(-17)
    align 4
    contract copy_from_user
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    copy_from_user:
        do
            let dst @ abi.arg0, uaddr @ abi.arg1, len @ abi.arg2
            let end_u @ abi.arg3, r0 @ abi.ret0, lim @ abi.t0

            movi @lim, typ.USER_NULL_GUARD_END
            if uaddr <u lim then
                r0 = err.ERR_FAULT
                ret
            end
            end_u = uaddr
            end_u += len
            if end_u <u uaddr then
                r0 = err.ERR_FAULT
                ret
            end
            movi @lim, USER_READ_END
            if end_u >u lim then
                r0 = err.ERR_FAULT
                ret
            end
            if len == 0 then
                r0 = err.OK
                ret
            end
            tail_invoke uaccess_cfu_raw
        end

    // copy_to_user(arg0=uaddr, arg1=src, arg2=len) -> ret0=OK(0) or ERR_FAULT(-17)
    align 4
    contract copy_to_user
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    copy_to_user:
        do
            let uaddr @ abi.arg0, src @ abi.arg1, len @ abi.arg2
            let end_u @ abi.arg3, r0 @ abi.ret0, lim @ abi.t0

            movi @lim, typ.USER_NULL_GUARD_END
            if uaddr <u lim then
                r0 = err.ERR_FAULT
                ret
            end
            end_u = uaddr
            end_u += len
            if end_u <u uaddr then
                r0 = err.ERR_FAULT
                ret
            end
            movi @lim, typ.USER_SPACE_END
            if end_u >u lim then
                r0 = err.ERR_FAULT
                ret
            end
            if len == 0 then
                r0 = err.OK
                ret
            end
            tail_invoke uaccess_ctu_raw
        end

    // ---- Audited Hardware User-Access Leaves (exact faulting PCs registered in ExFixupTable[]) ----
    align 4
    contract uaccess_cfu_raw
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    uaccess_cfu_raw:
if_arch x86
        stac
    uaccess_cfu_load:
        mov al, byte [rsi]
        mov byte [rdi], al
        inc rsi
        inc rdi
        dec rdx
        jnz uaccess_cfu_load
        clac
        xor eax, eax
        ret
    uaccess_cfu_fixup:
        clac
        mov rax, err.ERR_FAULT
        ret
elseif_arch aarch64
    uaccess_cfu_load:
        ldtrb w3, [x1]
        strb w3, [x0], 1
        add x1, x1, 1
        subs x2, x2, 1
        b.ne uaccess_cfu_load
        mov x0, 0
        ret
    uaccess_cfu_fixup:
        mov x0, err.ERR_FAULT
        ret
end

    align 4
    contract uaccess_ctu_raw
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    uaccess_ctu_raw:
if_arch x86
        stac
    uaccess_ctu_loop:
        mov al, byte [rsi]
    uaccess_ctu_store:
        mov byte [rdi], al
        inc rsi
        inc rdi
        dec rdx
        jnz uaccess_ctu_loop
        clac
        xor eax, eax
        ret
    uaccess_ctu_fixup:
        clac
        mov rax, err.ERR_FAULT
        ret
elseif_arch aarch64
    uaccess_ctu_loop:
        ldrb w3, [x1], 1
    uaccess_ctu_store:
        sttrb w3, [x0]
        add x0, x0, 1
        subs x2, x2, 1
        b.ne uaccess_ctu_loop
        mov x0, 0
        ret
    uaccess_ctu_fixup:
        mov x0, err.ERR_FAULT
        ret
end

    // uaccess_probe_read64(arg0=va) -> ret0=OK(0) if mapped readable, ERR_FAULT(-17) if faulted
    align 4
    contract uaccess_probe_read64
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    uaccess_probe_read64:
if_arch x86
    uaccess_probe_load:
        mov rax, qword [rdi]
        xor eax, eax
        ret
    uaccess_probe_fixup:
        mov rax, err.ERR_FAULT
        ret
elseif_arch aarch64
    uaccess_probe_load:
        ldr x0, [x0]
        mov x0, 0
        ret
    uaccess_probe_fixup:
        mov x0, err.ERR_FAULT
        ret
end

    // uaccess_read_u32(arg0=user_va) -> (ret0=val_u32, ret1=OK(0) or ERR_FAULT)
    // Single atomic 32-bit user load protected by ExFixupTable[] (for futex compare-and-park).
    align 4
    contract uaccess_read_u32
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    uaccess_read_u32:
if_arch x86
        test rdi, 3
        jnz uaccess_ru32_inval
        mov r10, typ.USER_SPACE_END
        cmp rdi, r10
        jae uaccess_ru32_fault
        stac
    uaccess_ru32_load:
        mov eax, dword [rdi]
        clac
        xor edx, edx
        ret
    uaccess_ru32_fixup:
        clac
    uaccess_ru32_fault:
        xor eax, eax
        mov rdx, err.ERR_FAULT
        ret
    uaccess_ru32_inval:
        xor eax, eax
        mov rdx, err.ERR_INVAL
        ret
elseif_arch aarch64
        tst x0, 3
        b.ne uaccess_ru32_inval
        mov x9, 0x00007fffffffffff
        and x9, x9, -65536
        cmp x0, x9
        b.hs uaccess_ru32_fault
    uaccess_ru32_load:
        ldtr w0, [x0]
        mov x1, 0
        ret
    uaccess_ru32_fixup:
    uaccess_ru32_fault:
        mov x0, 0
        mov x1, err.ERR_FAULT
        ret
    uaccess_ru32_inval:
        mov x0, 0
        mov x1, err.ERR_INVAL
        ret
end

    // uaccess_fixup_info() -> (ret0=&ExFixupTable, ret1=EX_FIXUP_COUNT)
    align 4
    contract uaccess_fixup_info
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.ret0, abi.ret1
        stack_max 0
        stack_net 0
    end
    uaccess_fixup_info:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1
            addr @r0, ExFixupTable
            r1 = EX_FIXUP_COUNT
            ret
        end
end

// ---- Static Sorted ExFixupTable[] in immutable .rodata (zero linker-section magic) ----
EX_FIXUP_COUNT = 4

region rodata
    align 8
ExFixupTable:
    qword uaccess_cfu_load,   uaccess_cfu_fixup
    qword uaccess_ctu_store,  uaccess_ctu_fixup
    qword uaccess_probe_load, uaccess_probe_fixup
    qword uaccess_ru32_load,  uaccess_ru32_fixup

assert uaccess_ctu_store > uaccess_cfu_load
assert uaccess_probe_load > uaccess_ctu_store
assert uaccess_ru32_load > uaccess_probe_load
assert ($ - ExFixupTable) == EX_FIXUP_COUNT * tt.ExFixupEntry.SIZE
end
