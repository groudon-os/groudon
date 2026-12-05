// src/l2_mm/heap.asm — L2 MM: Kernel Arena (std/arena.asm) & Lock-Free Slab Pools (std/slab.asm)
// Spec: docs/spec/03-memory-and-vmm.md §4, 08-kyogre-toolchain-and-gaps.md §4
// Note: Emits ONLY slab.text + atom.text + arena.text (NEVER slab.linux).

import "std/types.asm" as stypes
import "std/arena.asm" as arena
import "std/slab.asm" as slab
import "l0/errors.asm" as err

if_arch x86
    bits 64
end

KSLAB_POOL_COUNT = 4                        // 0=64B, 1=256B, 2=1024B, 3=2048B

region bss, nobits, align=16
    kern_arena_hdr: reserve u8[stypes.Arena.SIZE]
    kern_slabs:     reserve u8[KSLAB_POOL_COUNT * slab.SlabPool.SIZE]
end

region text
    // karena_init(arg0=buf_va, arg1=size_bytes)
    align 4
    contract karena_init
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 16
        stack_net 0
    end
    karena_init:
        do
            let in_buf @ abi.arg0, in_sz @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            frame save abi.lr, align 16
                a2 := in_sz
                a1 := in_buf
                addr @a0, kern_arena_hdr
                invoke arena.init
            end
            ret
        end

    // karena_alloc(arg0=size_bytes, arg1=align_pow2) -> (ret0=ptr, ret1=err)
    align 4
if_arch aarch64
    contract karena_alloc
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
elseif_arch x86
    contract karena_alloc
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
end
    karena_alloc:
        do
            let in_sz @ abi.arg0, in_al @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, align 16
                a2 := in_al
                a1 := in_sz
                addr @a0, kern_arena_hdr
                invoke arena.alloc
                if r1 == 0 then
                    r0 = 0
                    r1 = err.ERR_OOM
                else
                    r1 = err.OK
                end
            end
            ret
        end

    // kslab_init(arg0=pool_idx, arg1=slot_size, arg2=slot_count, arg3=buf_va, arg4=buf_bytes) -> ret0=OK(0) or ERR_INVAL
    align 4
    contract kslab_init
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    kslab_init:
        do
            let idx @ abi.arg0, ssz @ abi.arg1, scnt @ abi.arg2, buf @ abi.arg3, blen @ abi.arg4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let s_ssz @ abi.s0, s_cnt @ abi.s1, s_buf @ abi.s2, s_len @ abi.s3, s_pool @ abi.s4
            let r0 @ abi.ret0, t0 @ abi.t0

            if idx >=u KSLAB_POOL_COUNT then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                s_ssz = ssz
                s_cnt = scnt
                s_buf = buf
                s_len = blen
                addr @s_pool, kern_slabs
                t0 = slab.SlabPool.SIZE
                t0 *= idx
                s_pool += t0

                // slab_init_buf(pool, buf, buf_len, slot_size, slot_count, flags=0)
                a0 := s_pool
                a1 := s_buf
                a2 := s_len
                a3 := s_ssz
                a4 := s_cnt
                a5 = 0
                invoke slab.slab_init_buf
                if r0 ~= slab.SLAB_OK then
                    r0 = err.ERR_INVAL
                else
                    r0 = err.OK
                end
            end
            ret
        end

    // kslab_alloc(arg0=pool_idx) -> (ret0=ptr, ret1=err)
    align 4
    contract kslab_alloc
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    kslab_alloc:
        do
            let idx @ abi.arg0, pool @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if idx >=u KSLAB_POOL_COUNT then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, align 16
                t0 = slab.SlabPool.SIZE
                t0 *= idx
                addr @pool, kern_slabs
                pool += t0
                invoke slab.slab_alloc
                if r1 ~= slab.SLAB_OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                else
                    r1 = err.OK
                end
            end
            ret
        end

    // kslab_free(arg0=pool_idx, arg1=ptr) -> ret0=OK(0) or ERR_INVAL
    align 4
    contract kslab_free
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    kslab_free:
        do
            let idx @ abi.arg0, ptr @ abi.arg1, pool @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if idx >=u KSLAB_POOL_COUNT then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, align 16
                t0 = slab.SlabPool.SIZE
                t0 *= idx
                addr @pool, kern_slabs
                pool += t0
                invoke slab.slab_free
                if r0 ~= slab.SLAB_OK then
                    r0 = err.ERR_INVAL
                else
                    r0 = err.OK
                end
            end
            ret
        end
end
