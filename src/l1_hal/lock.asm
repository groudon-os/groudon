// src/l1_hal/lock.asm — L1 HAL: Fair Ticket SpinLock with IRQ Save/Restore & Lock-Order Verifier
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §5.1, 09-bringup-milestones-and-verification.md §1 (G4)
// Plain-English API: lock_init, lock_take, lock_release, lock_try_take, lock_order_violations

import "std/atomic.asm" as atom
import "l0/errors.asm" as err
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt

// Cache-line-isolated per-CPU lock-order state (64 bytes, eliminates SMP false sharing)
struct CpuLockOrder, layout=c
    depth: u32                                  // +0x00  total currently held ranked locks
    pad0:  u32                                  // +0x04
    ranks: u8[lt.LOCK_ORDER_MAX_DEPTH]          // +0x08..+0x17
    pad1:  u8[40]                               // +0x18..+0x3F
end
assert CpuLockOrder.SIZE == 64

region bss, nobits, align=64
    // Per-CPU debug lock-order stack (outside frozen CpuLocal offsets; 64 B/CPU stride)
    lock_order_percpu:   reserve u8[tt.MAX_CPUS * CpuLockOrder.SIZE]
    lock_violations:     reserve u64
end

region text
    // lock_init(arg0=lock_ptr) — initialize a ticket lock to unlocked state
    align 4
    contract lock_init
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    lock_init:
        do
            let lp @ abi.arg0, z @ abi.t0
            z = 0
            mem64[lp] = z
            ret
        end

    // lock_order_check_and_push(arg0=rank, cpu) -> ret0=OK(0) or ERR_BUSY (order inversion recorded)
    // Always increments depth on ranked acquisition (even on inversion or overflow) so lock_order_pop never
    // pops an outer lock's rank!
    align 4
    contract lock_order_check_and_push
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    lock_order_check_and_push:
        do
            let rank @ abi.arg0, cid @ abi.arg1, dp @ abi.arg2, dep @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if rank == lt.LOCK_RANK_NONE then
                r0 = err.OK
                ret
            end
            cid:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            if cid >=u tt.MAX_CPUS then
                r0 = err.OK
                ret
            end
            addr @dp, lock_order_percpu
            t0 = cid
            t0 <<= 6                                // * CpuLockOrder.SIZE (64)
            dp += t0
            dep:32 = mem32[dp + CpuLockOrder.depth]
            t1 = err.OK
            if dep ~= 0 then
                t0 = dep
                if t0 >u lt.LOCK_ORDER_MAX_DEPTH then
                    t0 = lt.LOCK_ORDER_MAX_DEPTH
                end
                t0 -= 1
                t0 += CpuLockOrder.ranks
                t0 = mem8[dp + t0]
                if rank <=u t0 then
                    // Inversion or recursive acquisition of same/lower rank detected!
                    if_arch x86
                        lea @t0, [rel lock_violations]
                        lock inc qword [@t0]
                    elseif_arch aarch64
                        adrp @cid, lock_violations
                        add @cid, @cid, (lock_violations & 0xfff)
                    .viol_retry:
                        ldaxr @t0, [@cid]
                        add @t0, @t0, 1
                        stlxr @t1:32, @t0, [@cid]
                        cbnz @t1:32, .viol_retry
                    end
                    t1 = err.ERR_BUSY
                end
            end
            if dep <u lt.LOCK_ORDER_MAX_DEPTH then
                t0 = dep
                t0 += CpuLockOrder.ranks
                mem8[dp + t0] = rank
            end
            dep += 1
            mem32[dp + CpuLockOrder.depth] = dep:32
            r0 := t1
            ret
        end

    // lock_order_pop(cpu) — pop top rank from current CPU's lock-order stack
    align 4
    contract lock_order_pop
        inputs    cpu
        outputs   none
        clobbers  abi.arg1, abi.arg2, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    lock_order_pop:
        do
            let cid @ abi.arg1, dp @ abi.arg2, dep @ abi.t0
            cid:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            if cid >=u tt.MAX_CPUS then
                ret
            end
            addr @dp, lock_order_percpu
            cid <<= 6                               // * CpuLockOrder.SIZE (64)
            dp += cid
            dep:32 = mem32[dp + CpuLockOrder.depth]
            if dep ~= 0 then
                dep -= 1
                mem32[dp + CpuLockOrder.depth] = dep:32
            end
            ret
        end

    // lock_take(arg0=lock_ptr, arg1=rank, cpu) -> ret0=saved_irq_flags
    // Masks local IRQs, bumps preempt_count, checks rank order, acquires fair ticket.
    align 4
    contract lock_take
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    lock_take:
        do
            let in_lp @ abi.arg0, in_rank @ abi.arg1
            let lp @ abi.s0, saved @ abi.s1, my_tkt @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                lp = in_lp
                a0 := in_rank

                // 1. Save & mask local IRQs (only IRQ bit on aarch64 so SErrors/Debug stay visible!)
                if_arch x86
                    pushfq
                    pop @saved
                    cli
                elseif_arch aarch64
                    mrs @saved, daif
                    msr daifset, 2
                end

                // 2. Increment preempt_count
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32

                // 3. Verify strict lock-order hierarchy BEFORE taking a ticket
                invoke lock_order_check_and_push

                // 4. Atomically draw ticket from lock.next
                a0 := lp
                a1 = 1
                invoke atom.fetch_add_u32
                my_tkt := r0

                // 5. Spin politely until lock.serving == my_tkt (acquire ordering)
            .spin:
                a0 = lp
                a0 += lt.SpinLock.serving
                invoke atom.load_acquire_u32
                if r0:32 ~= my_tkt:32 then
                    invoke atom.spin_hint
                    goto .spin
                end

                r0 := saved
            end
            ret
        end

    // lock_release(arg0=lock_ptr, arg1=saved_irq_flags, arg2=rank, cpu)
    // Pops debug rank (if rank != 0), advances serving with release ordering, restores preempt_count & IRQs.
    align 4
    contract lock_release
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    lock_release:
        do
            let in_lp @ abi.arg0, in_saved @ abi.arg1, in_rank @ abi.arg2
            let saved @ abi.s0, rank @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                saved = in_saved
                rank = in_rank

                // 1. Release-store serving + 1
                a1:32 = mem32[in_lp + lt.SpinLock.serving]
                a1:32 += 1
                a0 += lt.SpinLock.serving
                invoke atom.store_release_u32

                // 2. Pop debug rank stack (if ranked)
                if rank ~= lt.LOCK_RANK_NONE then
                    invoke lock_order_pop
                end

                // 3. Decrement preempt_count
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                if t0:32 ~= 0 then
                    t0:32 -= 1
                    mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
                end

                // 4. Restore caller's exact IRQ mask state
                if_arch x86
                    test @saved, (1 << 9)           // RFLAGS.IF
                    jz .keep_masked
                    sti
                .keep_masked:
                elseif_arch aarch64
                    msr daif, @saved
                end
            end
            ret
        end

    // lock_take_preempt(arg0=lock_ptr, cpu) — ticket lock keeping IRQs ENABLED (for TLB shootdown sender!)
    // Prevents AB-BA deadlock where a spinning sender with IF=0 cannot service a peer's TLB_SHOOTDOWN IPI.
    align 4
    contract lock_take_preempt
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    lock_take_preempt:
        do
            let in_lp @ abi.arg0, lp @ abi.s0, my_tkt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                lp = in_lp
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32

                a0 := lp
                a1 = 1
                invoke atom.fetch_add_u32
                my_tkt := r0

            .spin_p:
                a0 = lp
                a0 += lt.SpinLock.serving
                invoke atom.load_acquire_u32
                if r0:32 ~= my_tkt:32 then
                    invoke atom.spin_hint
                    goto .spin_p
                end
            end
            ret
        end

    // lock_release_preempt(arg0=lock_ptr, cpu) — release preemption-only ticket lock
    align 4
    contract lock_release_preempt
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    lock_release_preempt:
        do
            let in_lp @ abi.arg0, a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                a1:32 = mem32[in_lp + lt.SpinLock.serving]
                a1:32 += 1
                a0 += lt.SpinLock.serving
                invoke atom.store_release_u32

                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                if t0:32 ~= 0 then
                    t0:32 -= 1
                    mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
                end
            end
            ret
        end

    // lock_check_order_only(arg0=rank, cpu) -> ret0=OK(0) or ERR_BUSY (non-mutating dry-run check)
    align 4
    contract lock_check_order_only
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    lock_check_order_only:
        do
            let rank @ abi.arg0, cid @ abi.arg1, dp @ abi.arg2, dep @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if rank == lt.LOCK_RANK_NONE then
                r0 = err.OK
                ret
            end
            cid:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            if cid >=u tt.MAX_CPUS then
                r0 = err.OK
                ret
            end
            addr @dp, lock_order_percpu
            t0 = cid
            t0 <<= 6                                // * CpuLockOrder.SIZE (64)
            dp += t0
            dep:32 = mem32[dp + CpuLockOrder.depth]
            if dep == 0 then
                r0 = err.OK
                ret
            end
            t0 = dep
            if t0 >u lt.LOCK_ORDER_MAX_DEPTH then
                t0 = lt.LOCK_ORDER_MAX_DEPTH
            end
            t0 -= 1
            t0 += CpuLockOrder.ranks
            t0 = mem8[dp + t0]
            if rank <=u t0 then
                r0 = err.ERR_BUSY
                ret
            end
            r0 = err.OK
            ret
        end

    // lock_get_violations() -> ret0=total recorded lock-order inversions
    align 4
    contract lock_get_violations
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    lock_get_violations:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, lock_violations
            r0 = mem64[p]
            ret
        end
end
