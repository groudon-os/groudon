// user/kahlua/gex_smoke.asm — Dual-Arch GEX1 Smoke Binary importing user/kahlua/kahlua_lib.asm

import "user/kahlua/kahlua_lib.asm" as kahlua

if_arch x86
    bits 64
end

export _start

region rodata, alloc, align=8
    smoke_src: byte "print(1 + 2)", 0
    smoke_len = 12
    emit kahlua.rodata
end

region bss, write, nobits, align=16
    smoke_vm:   reserve u8[kahlua.KAHLUA_VM_SIZE]
    smoke_heap: reserve u8[65536]
    smoke_out:  reserve u8[256]
end

region text, exec, align=16
_start:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        frame save abi.lr, align 16
            addr @a0, smoke_vm
            addr @a1, smoke_heap
            movi @a2, 65536
            invoke kahlua.kahlua_init

            addr @a0, smoke_vm
            addr @a1, smoke_src
            movi @a2, smoke_len
            movi @a3, 10000
            addr @a4, smoke_out
            movi @a5, 256
            invoke kahlua.kahlua_eval
        end
        ret
    end
    emit kahlua.text
end
