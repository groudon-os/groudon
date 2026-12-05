// user/kahlua/kahlua_lib.asm — Kahlua Lua 5.5 VM Public Embedding API
// Zero-byte-on-import (`region rodata` + `region text`).
// Directly importable by Groudon userspace binaries (e.g. `shell.gex`) and Linux host tests!

import "user/kahlua/kahlua_rt.asm" as rt
import "user/kahlua/kahlua_core.asm" as core
import "user/kahlua/kahlua_std.asm" as std
import "user/kahlua/kahlua_comp.asm" as comp
import "user/kahlua/kahlua_vm.asm" as vm

if_arch x86
    bits 64
end

KAHLUA_VM_SIZE    = 256
KAHLUA_ERR_OK     = 0
KAHLUA_ERR_COMP   = 1
KAHLUA_ERR_RT     = 2
KAHLUA_ERR_FUEL   = 3
KAHLUA_ERR_OOM    = 4

region rodata
    emit rt.rodata
end

region text
    // kahlua_init(a0=vm_ptr, a1=heap_ptr, a2=heap_bytes) -> r0=0 on ok, <0 on err
    align 4
    kahlua_init:
        do
            frame save abi.lr, align 16
                invoke vm.kahlua_vm_init
            end
            ret
        end

    // kahlua_eval(a0=vm_ptr, a1=src_ptr, a2=src_len, a3=fuel, a4=out_buf, a5=out_cap) -> (r0=out_len, r1=err)
    align 4
    kahlua_eval:
        do
            frame save abi.lr, align 16
                invoke vm.kahlua_vm_eval
            end
            ret
        end

    // kahlua_register_native(a0=vm_ptr, a1=name_ptr, a2=name_len, a3=native_id) -> r0=0 on ok
    align 4
    kahlua_register_native:
        do
            frame save abi.lr, align 16
                invoke vm.kahlua_vm_register_native
            end
            ret
        end

    // kahlua_set_host_dispatch(a0=vm_ptr, a1=dispatch_fn)
    align 4
    kahlua_set_host_dispatch:
        do
            frame save abi.lr, align 16
                invoke vm.kahlua_vm_set_host_dispatch
            end
            ret
        end

    // kahlua_new_ext_str(a0=vm_ptr, a1=ptr, a2=len) -> r0=kstr_ptr (0 on OOM)
    align 4
    kahlua_new_ext_str:
        do
            frame save abi.lr, align 16
                invoke vm.kahlua_vm_new_ext_str
            end
            ret
        end

    // kahlua_set_global_str(a0=vm_ptr, a1=name_ptr, a2=name_len, a3=kstr_ptr) -> r0=0 on ok
    align 4
    kahlua_set_global_str:
        do
            frame save abi.lr, align 16
                invoke vm.kahlua_vm_set_global_str
            end
            ret
        end

    emit vm.text
    emit comp.text
    emit std.text
    emit core.text
    emit rt.text
end
