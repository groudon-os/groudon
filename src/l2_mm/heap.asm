// src/l2_mm/heap.asm — L2 MM: Kernel Arena (std/arena.asm) & Pin-Safe Fixed-Size Slab Pools
// Spec: docs/spec/03-memory-and-vmm.md §4, 08-kyogre-toolchain-and-gaps.md §4
// Note: Reuses freestanding std/arena.asm directly; fixed-size slab pools avoid abi.s5 (r15 pin)
//       pending sharkkhq/kyogre#38 for std/slab.asm.

import "std/types.asm" as stypes
import "std/arena.asm" as arena
import "l0/errors.asm" as err

if_arch x86
    bits 64
end

KSLAB_POOL_COUNT = 4                        // 0=64B, 1=256B, 2=1024B, 3=2048B

struct KSlabPool, layout=c
    base:      u64
    endp:      u64
    freelist:  u64
    slot_size: u64
    free_cnt:  u64
    cap_cnt:   u64
end
assert KSlabPool.SIZE == 48

region bss, nobits, align=16
    kern_arena_hdr: reserve u8[stypes.Arena.SIZE]
    kern_slabs:     reserve u8[KSLAB_POOL_COUNT * KSlabPool.SIZE]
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

    // kslab_init(arg0=pool_idx, arg1=slot_size, arg2=buf_va, arg3=buf_bytes) -> ret0=OK(0) or ERR_INVAL
    align 4
    contract kslab_init
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    kslab_init:
        do
            let idx @ abi.arg0, ssz @ abi.arg1, buf @ abi.arg2, blen @ abi.arg3
            let pool @ abi.arg4, cur @ abi.arg5, endp @ abi.t0, cnt @ abi.t1, r0 @ abi.ret0

            if idx >=u KSLAB_POOL_COUNT then
                r0 = err.ERR_INVAL
                ret
            end
            if ssz <u 16 then
                r0 = err.ERR_INVAL
                ret
            end
            if buf == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if blen <u ssz then
                r0 = err.ERR_INVAL
                ret
            end

            // pool = &kern_slabs[idx]
            addr @pool, kern_slabs
            cnt = KSlabPool.SIZE
            cnt *= idx
            pool += cnt

            endp = buf
            endp += blen
            mem64[pool + KSlabPool.base] = buf
            mem64[pool + KSlabPool.endp] = endp
            mem64[pool + KSlabPool.slot_size] = ssz

            // Link intrusive freelist through all complete slots [buf .. endp)
            cur = buf
            cnt = 0
            r0 = 0
            while cur <u endp do
                idx = cur
                idx += ssz
                if idx >u endp then
                    break
                end
                mem64[cur] = r0                         // slot->next = prev_head
                r0 := cur
                cur := idx
                cnt += 1
            end
            mem64[pool + KSlabPool.freelist] = r0
            mem64[pool + KSlabPool.free_cnt] = cnt
            mem64[pool + KSlabPool.cap_cnt] = cnt
            r0 = err.OK
            ret
        end

    // kslab_alloc(arg0=pool_idx) -> (ret0=ptr, ret1=err)
    align 4
    contract kslab_alloc
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    kslab_alloc:
        do
            let idx @ abi.arg0, pool @ abi.arg1, head @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if idx >=u KSLAB_POOL_COUNT then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            addr @pool, kern_slabs
            t0 = KSlabPool.SIZE
            t0 *= idx
            pool += t0

            head = mem64[pool + KSlabPool.freelist]
            if head == 0 then
                r0 = 0
                r1 = err.ERR_OOM
                ret
            end
            t0 = mem64[head]
            mem64[pool + KSlabPool.freelist] = t0
            t0 = mem64[pool + KSlabPool.free_cnt]
            t0 -= 1
            mem64[pool + KSlabPool.free_cnt] = t0
            r0 := head
            r1 = err.OK
            ret
        end

    // kslab_free(arg0=pool_idx, arg1=ptr) -> ret0=OK(0) or ERR_INVAL
    align 4
    contract kslab_free
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    kslab_free:
        do
            let idx @ abi.arg0, ptr @ abi.arg1, pool @ abi.arg2, base_v @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            if idx >=u KSLAB_POOL_COUNT then
                r0 = err.ERR_INVAL
                ret
            end
            addr @pool, kern_slabs
            t0 = KSlabPool.SIZE
            t0 *= idx
            pool += t0

            base_v = mem64[pool + KSlabPool.base]
            if ptr <u base_v then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[pool + KSlabPool.endp]
            if ptr >=u t0 then
                r0 = err.ERR_INVAL
                ret
            end
            // Verify natural power-of-2 slot alignment: ((ptr - base) & (slot_size - 1)) == 0
            t0 = mem64[pool + KSlabPool.slot_size]
            t0 -= 1
            base_v = mem64[pool + KSlabPool.base]
            r0 = ptr
            r0 -= base_v
            r0 &= t0
            if r0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end

            t0 = mem64[pool + KSlabPool.freelist]
            mem64[ptr] = t0
            mem64[pool + KSlabPool.freelist] = ptr
            t0 = mem64[pool + KSlabPool.free_cnt]
            t0 += 1
            mem64[pool + KSlabPool.free_cnt] = t0
            r0 = err.OK
            ret
        end
end
